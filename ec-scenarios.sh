#!/usr/bin/env bash
set -euo pipefail

# ec-scenarios.sh — run safe scenarios and capture EC dumps via ec-dump.sh
# Default scenarios (best-effort; steps are skipped if interface missing):
#  - ac-baseline
#  - ac-inhibit-charge (then restore auto)
#  - ac-force-discharge (then restore auto)
#  - fan0, fan7, fan-auto
#
# Modes:
#  --charge-only   Only run charge_behaviour sequence with fan kept in auto:
#                  ac-auto1 → ac-inhibit → ac-auto2 → ac-force → ac-auto3
#  --charge-probe  Repeat stabilized sequence (each state 3 samples with 3s gap)
#                  and emit CSV using ec-extract.sh
#  --ac-toggle-probe  Wait for AC unplug then plug-in, capture 3 samples each side to CSV

BAT=${BAT:-BAT1}
# Consolidated base directory for all EC tooling and outputs
EC_BASE=${EC_BASE:-$HOME/.config/ec-analysis}
DUMPS_DIR=${DUMPS_DIR:-$EC_BASE/dumps}
mkdir -p "$DUMPS_DIR" 2>/dev/null || true
OUTLIST="$DUMPS_DIR/scenario_$(date +%Y%m%dT%H%M%S).list"

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
batf() { echo "/sys/class/power_supply/${BAT}/$1"; }
# Verbose logging via EC_VERBOSE=1 (or EC_LOG=1)
VERBOSE=${EC_VERBOSE:-${EC_LOG:-0}}
vlog() { if [[ "${VERBOSE}" -eq 1 ]]; then log "$@"; fi }

# CSV retention (prune old scenario CSVs)
CSV_OUTDIR="${CSV_OUTDIR:-$DUMPS_DIR}"
CSV_PRUNE=${CSV_PRUNE:-1}
CSV_KEEP_DAYS=${CSV_KEEP_DAYS:-21}
CSV_KEEP_MAX=${CSV_KEEP_MAX:-300}

# Per-sample dump retention within scenarios (0=delete after extracting to CSV, 1=keep)
SCENARIO_KEEP_DUMPS=${SCENARIO_KEEP_DUMPS:-0}
# Scenario-specific pruning hints for ec-dump.sh (tighter than global defaults)
SCENARIO_ECDUMP_KEEP_MAX=${SCENARIO_ECDUMP_KEEP_MAX:-120}
SCENARIO_ECDUMP_KEEP_DAYS=${SCENARIO_ECDUMP_KEEP_DAYS:-14}
# Control sudo caching behavior (1=enable, 0=skip). EC_NONINTERACTIVE=1 also forces skip.
SCENARIO_SUDO_CACHE=${SCENARIO_SUDO_CACHE:-1}


# Optional mapping of Type‑C port index -> friendly label (e.g., TB3 vs USBC)
# File format (examples):
#   0=TB3
#   1=USBC
# or: port0=left-TB3, port1=right-USBC
TYPEC_PORT_MAP_FILE=${TYPEC_PORT_MAP_FILE:-$EC_BASE/typec-ports.map}

prune_csvs() {
  local keep_file="$1" outdir="$CSV_OUTDIR"
  [[ "$CSV_PRUNE" -eq 1 ]] || return 0
  [[ -d "$outdir" ]] || return 0

  # Age-based pruning
  if [[ "$CSV_KEEP_DAYS" =~ ^[0-9]+$ ]] && (( CSV_KEEP_DAYS > 0 )); then
    local removed_age=0
    while IFS= read -r -d '' f; do
      [[ -n "$keep_file" && "$f" == "$keep_file" ]] && continue
      rm -f -- "$f" 2>/dev/null || true
      removed_age=$((removed_age+1))
    done < <(find "$outdir" -maxdepth 1 -type f -name '*.csv' -mtime +"$CSV_KEEP_DAYS" -print0 2>/dev/null)
    vlog "CSV prune(age>${CSV_KEEP_DAYS}d): removed $removed_age from $outdir"
  fi

  # Count-based pruning: keep newest N CSVs
  if [[ "$CSV_KEEP_MAX" =~ ^[0-9]+$ ]] && (( CSV_KEEP_MAX > 0 )); then
    mapfile -t all < <(ls -1t -- "$outdir"/*.csv 2>/dev/null | sed 's#//#/#g')
    local total=${#all[@]}
    if (( total > CSV_KEEP_MAX )); then
      local removed_cnt=0
      for ((i=CSV_KEEP_MAX; i<total; i++)); do
        local f="${all[$i]}"
        [[ -n "$f" ]] || continue
        [[ -n "$keep_file" && "$f" == "$keep_file" ]] && continue
        rm -f -- "$f" 2>/dev/null || true
        removed_cnt=$((removed_cnt+1))
      done
      vlog "CSV prune(count>${CSV_KEEP_MAX}): removed $removed_cnt from $outdir"
    fi
  fi
}

# Optionally delete the most recent dump directory recorded in OUTLIST
delete_last_dump_if_configured() {
  if [[ "${SCENARIO_KEEP_DUMPS:-0}" -ne 0 ]]; then return 0; fi
  local d
  d=$(tail -n1 "$OUTLIST" 2>/dev/null || true)
  [[ -n "$d" && -d "$d" ]] || return 0
  rm -rf -- "$d" 2>/dev/null || true
  vlog "Deleted dump dir: $d"
}

# Detect AC presence via power_supply Mains online flag
mains_online() {
  # Prefer conventional AC node if present
  if [[ -r /sys/class/power_supply/AC/online ]]; then
    cat /sys/class/power_supply/AC/online 2>/dev/null; return 0
  fi
  local f
  for f in /sys/class/power_supply/*/type; do
    [[ -f "$f" ]] || continue
    if [[ "$(cat "$f" 2>/dev/null)" == "Mains" ]]; then
      local d=${f%/type}
      cat "$d/online" 2>/dev/null; return 0
    fi
  done
  echo 0
}

as_root() { # run a command as root using pkexec/sudo/doas if available
  if [[ $EUID -eq 0 ]]; then "$@"; return $?; fi
  if have sudo; then sudo -n "$@" 2>/dev/null || sudo "$@"; return $?; fi
  if have pkexec; then pkexec --disable-internal-agent "$@"; return $?; fi
  if have doas; then doas "$@"; return $?; fi
  return 1
}

ensure_sudo_cached() {
  if [[ $EUID -ne 0 ]] && have sudo; then sudo -v || true; fi
}

# Keep sudo ticket alive during long-running probes (no prompt spam)
keep_sudo_alive() {
  if [[ $EUID -ne 0 ]] && have sudo; then
    # Run in background but tie to this PID
    (
      while true; do
        sleep 55
        sudo -n true 2>/dev/null || exit 0
      done
    ) &
    SUDO_KEEPALIVE_PID=$!
    trap '[[ -n "${SUDO_KEEPALIVE_PID:-}" ]] && kill ${SUDO_KEEPALIVE_PID} 2>/dev/null || true' EXIT
  fi
}

dump() {
  local tag="$1"; shift || true
  local d
  # Prefer running ec-dump under sudo with no elevation prompts, reusing cached timestamp
  if [[ $EUID -ne 0 ]] && have sudo && sudo -n true 2>/dev/null; then
    sudo -n -E env EC_VERBOSE="$VERBOSE" ECDUMP_KEEP_MAX="$SCENARIO_ECDUMP_KEEP_MAX" ECDUMP_KEEP_DAYS="$SCENARIO_ECDUMP_KEEP_DAYS" ECDUMP_PRUNE=1 \
      "$EC_BASE/ec-dump.sh" --no-elevate --tag "$tag" "$@" || true
  else
    env EC_VERBOSE="$VERBOSE" ECDUMP_KEEP_MAX="$SCENARIO_ECDUMP_KEEP_MAX" ECDUMP_KEEP_DAYS="$SCENARIO_ECDUMP_KEEP_DAYS" ECDUMP_PRUNE=1 \
      "$EC_BASE/ec-dump.sh" --tag "$tag" "$@" || true
  fi
  # Read the most recent dump directory from marker written by ec-dump.sh
  d=$(cat "$DUMPS_DIR/.latest" 2>/dev/null || true)
  # Fallback: search latest dir
  if [[ -z "$d" || ! -d "$d" ]]; then
  d=$(ls -td ${DUMPS_DIR}/ecdump_* 2>/dev/null | head -n1 || true)
  fi
  echo "$d" | tee -a "$OUTLIST" >/dev/null
  log "Dumped: $tag -> $d"
  [[ -n "$d" && -f "$d/SUMMARY.txt" ]] && vlog "SUMMARY present for $d"
}

set_charge_behaviour() {
  local mode="$1"
  local f; f=$(batf charge_behaviour)
  if [[ -w "$f" ]]; then
    echo "$mode" > "$f" 2>/dev/null || true
  else
    as_root /bin/sh -c "echo $mode > $f" 2>/dev/null || log "charge_behaviour not writable (no root), skipping $mode"
  fi
}

fan_cmd() {
  local cmd="$1"
  local f="/proc/acpi/ibm/fan"
  if [[ -w "$f" ]]; then
    echo "$cmd" > "$f" 2>/dev/null || true
  else
    as_root /bin/sh -c "echo $cmd > $f" 2>/dev/null || log "fan control not available (no root)"
  fi
}

main() {
  local mode="default"
  case "${1:-}" in
    --charge-only) mode="charge-only"; shift ;;
    --charge-probe) mode="charge-probe"; shift ;;
  --ac-toggle-probe) mode="ac-toggle-probe"; shift ;;
  --fan-probe) mode="fan-probe"; shift ;;
  --load-probe) mode="load-probe"; shift ;;
  --ac-multi-toggle) mode="ac-multi-toggle"; shift ;;
  --ac-usbc-ports-probe) mode="ac-usbc-ports-probe"; shift ;;
  --rapid-probe) mode="rapid-probe"; shift ;;
  esac

  # Prime sudo cache once to minimize prompts
  if [[ "${EC_NONINTERACTIVE:-0}" -ne 1 && "${SCENARIO_SUDO_CACHE:-1}" -eq 1 ]]; then
  ensure_sudo_cached || true
  keep_sudo_alive || true
  fi

  if [[ "$mode" == "rapid-probe" ]]; then
    # Auto-only sampling to help isolate rapid vs slow charge states
    local csv="$DUMPS_DIR/rapid-probe_$(date +%Y%m%dT%H%M%S).csv"
    vlog "EC_BASE=$EC_BASE DUMPS_DIR=$DUMPS_DIR OUTLIST=$OUTLIST CSV_OUT=$csv"
    mkdir -p "$DUMPS_DIR"
    fan_cmd "level auto" || true
    sleep 1
    # ensure auto charge behavior
    set_charge_behaviour auto || true
    sleep 1
    # helpers
    sample() { # label, n
      local label="$1"; local n="$2"; shift 2
      for i in $(seq 1 "$n"); do
        dump "$label-$i"
        d=$(tail -n1 "$OUTLIST" 2>/dev/null || true)
        if [[ -d "$d" ]]; then
          if [[ ! -s "$csv" ]]; then "$EC_BASE/ec-extract.sh" "$d" "$label-$i" --header > "$csv"; fi
          "$EC_BASE/ec-extract.sh" "$d" "$label-$i" >> "$csv"
          [[ -s "$csv" ]] && vlog "Appended $(wc -l < "$csv" | tr -d ' ') lines to $(basename "$csv")"
          if [[ "${SCENARIO_KEEP_DUMPS:-0}" -eq 0 ]]; then rm -rf -- "$d" 2>/dev/null || true; fi
        fi
        sleep 2
      done
    }
    local n=${RAPID_SAMPLES:-24}
    log "Rapid-probe: sampling auto ($n samples)"
    sample auto "$n"
    if [[ -x "$EC_BASE/ec-delta.sh" ]]; then
      local dcsv="${csv%.csv}-delta.csv"
      "$EC_BASE/ec-delta.sh" "$csv" > "$dcsv" || true
      [[ -s "$dcsv" ]] && vlog "Delta CSV rows: $(wc -l < "$dcsv" | tr -d ' ') -> $(basename "$dcsv")"
      log "Delta CSV: $dcsv"
    fi
    log "CSV: $csv"
    echo "$csv"
    prune_csvs "$csv" || true
    return 0
  fi

  if [[ "$mode" == "ac-toggle-probe" ]]; then
  local csv="$DUMPS_DIR/ac-toggle_$(date +%Y%m%dT%H%M%S).csv"
  vlog "EC_BASE=$EC_BASE DUMPS_DIR=$DUMPS_DIR OUTLIST=$OUTLIST CSV_OUT=$csv"
  mkdir -p "$DUMPS_DIR"
    fan_cmd "level auto" || true
    sleep 1
  # helper to detect AC presence quickly
  is_on_ac() { [[ "$(mains_online)" == "1" ]]; }
  # sample N lines with label
    sampler() {
      local label="$1"; local n="$2"; shift 2
      for i in $(seq 1 "$n"); do
        dump "$label-$i"
        d=$(tail -n1 "$OUTLIST" 2>/dev/null || true)
        if [[ -d "$d" ]]; then
          if [[ ! -s "$csv" ]]; then "$EC_BASE/ec-extract.sh" "$d" "$label-$i" --header > "$csv"; fi
          "$EC_BASE/ec-extract.sh" "$d" "$label-$i" >> "$csv"
          [[ -s "$csv" ]] && vlog "Appended $(wc -l < "$csv" | tr -d ' ') lines to $(basename "$csv")"
      if [[ "${SCENARIO_KEEP_DUMPS:-0}" -eq 0 ]]; then rm -rf -- "$d" 2>/dev/null || true; fi
        fi
        sleep 2
      done
    }

  log "AC-toggle: waiting for UNPLUG (up to 120s)"
  t=0; while is_on_ac; do sleep 2; t=$((t+2)); if (( t>=120 )); then log "Timeout waiting UNPLUG"; break; fi; done
  if ! is_on_ac; then
      log "Detected on BAT"
      sampler bat 3
    fi

    log "AC-toggle: waiting for PLUG-IN (up to 180s)"
  t=0; until is_on_ac; do sleep 2; t=$((t+2)); if (( t>=180 )); then log "Timeout waiting PLUG-IN"; break; fi; done
  if is_on_ac; then
      log "Detected on AC"
      sampler ac 3
    fi

    if [[ -x "$EC_BASE/ec-delta.sh" ]]; then
      local dcsv="${csv%.csv}-delta.csv"
      "$EC_BASE/ec-delta.sh" "$csv" > "$dcsv" || true
      [[ -s "$dcsv" ]] && vlog "Delta CSV rows: $(wc -l < "$dcsv" | tr -d ' ') -> $(basename "$dcsv")"
      log "Delta CSV: $dcsv"
    fi
  log "CSV: $csv"
  echo "$csv"
  prune_csvs "$csv" || true
    return 0
  fi

  if [[ "$mode" == "fan-probe" ]]; then
  local csv="$DUMPS_DIR/fan-probe_$(date +%Y%m%dT%H%M%S).csv"
  vlog "EC_BASE=$EC_BASE DUMPS_DIR=$DUMPS_DIR OUTLIST=$OUTLIST CSV_OUT=$csv"
  mkdir -p "$DUMPS_DIR"
  # helper to sample N times
    sample() {
      local label="$1"; local n="$2"; shift 2
      for i in $(seq 1 "$n"); do
        dump "$label-$i"
        d=$(tail -n1 "$OUTLIST" 2>/dev/null || true)
        if [[ -d "$d" ]]; then
          if [[ ! -s "$csv" ]]; then "$EC_BASE/ec-extract.sh" "$d" "$label-$i" --header > "$csv"; fi
          "$EC_BASE/ec-extract.sh" "$d" "$label-$i" >> "$csv"
          [[ -s "$csv" ]] && vlog "Appended $(wc -l < "$csv" | tr -d ' ') lines to $(basename "$csv")"
      if [[ "${SCENARIO_KEEP_DUMPS:-0}" -eq 0 ]]; then rm -rf -- "$d" 2>/dev/null || true; fi
        fi
        sleep 2
      done
    }

    # sequence of fan levels
    for lvl in auto 0 3 5 7 auto; do
      log "Fan-probe: level $lvl"
      fan_cmd "level $lvl" || true
      sleep 2
      sample "fan-${lvl}" 3
    done

    if [[ -x "$EC_BASE/ec-delta.sh" ]]; then
      local dcsv="${csv%.csv}-delta.csv"
      "$EC_BASE/ec-delta.sh" "$csv" > "$dcsv" || true
      [[ -s "$dcsv" ]] && vlog "Delta CSV rows: $(wc -l < "$dcsv" | tr -d ' ') -> $(basename "$dcsv")"
      log "Delta CSV: $dcsv"
    fi
  log "CSV: $csv"
  echo "$csv"
  prune_csvs "$csv" || true
    return 0
  fi

  if [[ "$mode" == "load-probe" ]]; then
  local csv="$DUMPS_DIR/load-probe_$(date +%Y%m%dT%H%M%S).csv"
  vlog "EC_BASE=$EC_BASE DUMPS_DIR=$DUMPS_DIR OUTLIST=$OUTLIST CSV_OUT=$csv"
  mkdir -p "$DUMPS_DIR"
    fan_cmd "level auto" || true
    sleep 1

    # helpers
  sample() { # label, n
      local label="$1"; local n="$2"; shift 2
      for i in $(seq 1 "$n"); do
        dump "$label-$i"
        d=$(tail -n1 "$OUTLIST" 2>/dev/null || true)
        if [[ -d "$d" ]]; then
          if [[ ! -s "$csv" ]]; then "$EC_BASE/ec-extract.sh" "$d" "$label-$i" --header > "$csv"; fi
          "$EC_BASE/ec-extract.sh" "$d" "$label-$i" >> "$csv"
          [[ -s "$csv" ]] && vlog "Appended $(wc -l < "$csv" | tr -d ' ') lines to $(basename "$csv")"
      if [[ "${SCENARIO_KEEP_DUMPS:-0}" -eq 0 ]]; then rm -rf -- "$d" 2>/dev/null || true; fi
        fi
        sleep 3
      done
    }

    mains_online() {
      local f
      for f in /sys/class/power_supply/*/type; do
        [[ -f "$f" ]] || continue
        if [[ "$(cat "$f" 2>/dev/null)" == "Mains" ]]; then
          local d=${f%/type}
          cat "$d/online" 2>/dev/null; return 0
        fi
      done
      echo 0
    }

    # lightweight CPU load using yes(1)
    LOAD_PROCS=${LOAD_PROCS:-2}
    declare -a LOAD_PIDS=()
    spawn_load() {
      local n="${1:-$LOAD_PROCS}"
      LOAD_PIDS=()
      for _ in $(seq 1 "$n"); do
        (yes > /dev/null 2>&1 & echo $! >&3) 3> >(read pid; echo "$pid") | while read -r pid; do LOAD_PIDS+=("$pid"); done
      done
    }
    stop_load() {
      for p in "${LOAD_PIDS[@]:-}"; do kill "$p" 2>/dev/null || true; done
      LOAD_PIDS=()
    }
    trap 'stop_load; set_charge_behaviour auto || true' EXIT

    log "Load-probe: idle baseline"
    sample idle 3

    # Force discharge during load if on AC
    if [[ "$(mains_online)" == "1" ]]; then
      log "Load-probe: force-discharge ON (AC detected)"
      set_charge_behaviour force-discharge || true
      sleep 2
    fi

    log "Load-probe: start load ($LOAD_PROCS procs)"
    spawn_load "$LOAD_PROCS"
    sleep 2
    sample load 6

    log "Load-probe: stop load"
    stop_load
    sleep 2

    log "Load-probe: restore charge auto"
    set_charge_behaviour auto || true
    sleep 2

    log "Load-probe: cool-down"
    sample cool 3

    trap - EXIT
    if [[ -x "$EC_BASE/ec-delta.sh" ]]; then
      local dcsv="${csv%.csv}-delta.csv"
      "$EC_BASE/ec-delta.sh" "$csv" > "$dcsv" || true
      [[ -s "$dcsv" ]] && vlog "Delta CSV rows: $(wc -l < "$dcsv" | tr -d ' ') -> $(basename "$dcsv")"
      log "Delta CSV: $dcsv"
    fi
  log "CSV: $csv"
  echo "$csv"
  prune_csvs "$csv" || true
    return 0
  fi

  if [[ "$mode" == "ac-multi-toggle" ]]; then
  local csv="$DUMPS_DIR/ac-multi-toggle_$(date +%Y%m%dT%H%M%S).csv"
  vlog "EC_BASE=$EC_BASE DUMPS_DIR=$DUMPS_DIR OUTLIST=$OUTLIST CSV_OUT=$csv"
  mkdir -p "$DUMPS_DIR"
    fan_cmd "level auto" || true
    sleep 1
  is_on_ac() { [[ "$(mains_online)" == "1" ]] ; }
  sampler() { # label, n
      local label="$1"; local n="$2"; shift 2
      for i in $(seq 1 "$n"); do
        dump "$label-$i"
        d=$(tail -n1 "$OUTLIST" 2>/dev/null || true)
        if [[ -d "$d" ]]; then
          if [[ ! -s "$csv" ]]; then "$EC_BASE/ec-extract.sh" "$d" "$label-$i" --header > "$csv"; fi
          "$EC_BASE/ec-extract.sh" "$d" "$label-$i" >> "$csv"
          [[ -s "$csv" ]] && vlog "Appended $(wc -l < "$csv" | tr -d ' ') lines to $(basename "$csv")"
      if [[ "${SCENARIO_KEEP_DUMPS:-0}" -eq 0 ]]; then rm -rf -- "$d" 2>/dev/null || true; fi
        fi
        sleep 2
      done
    }

    # Optional settle delay (seconds) after each plug/unplug before sampling
    local settle=${AC_SETTLE_SEC:-4}

    local cycles=${AC_CYCLES:-2}
    local timeout=${AC_WAIT_TIMEOUT:-180}
    local t
    for c in $(seq 1 "$cycles"); do
  log "AC multi-toggle: cycle $c — wait for UNPLUG (<=${timeout}s)"
  t=0; while is_on_ac; do sleep 2; t=$((t+2)); if (( t>=timeout )); then log "Timeout waiting UNPLUG (cycle $c)"; break; fi; done
  if ! is_on_ac; then
        if (( settle>0 )); then log "Settle on BAT for ${settle}s"; sleep "$settle"; fi
        sampler bat 3
      fi
  log "AC multi-toggle: cycle $c — wait for PLUG-IN (<=${timeout}s)"
  t=0; until is_on_ac; do sleep 2; t=$((t+2)); if (( t>=timeout )); then log "Timeout waiting PLUG-IN (cycle $c)"; break; fi; done
  if is_on_ac; then
        if (( settle>0 )); then log "Settle on AC for ${settle}s"; sleep "$settle"; fi
        sampler ac 3
      fi
    done

    # optional delta CSV for easier edge/flip detection
    if [[ -x "$EC_BASE/ec-delta.sh" ]]; then
      local dcsv="${csv%.csv}-delta.csv"
      "$EC_BASE/ec-delta.sh" "$csv" > "$dcsv" || true
      [[ -s "$dcsv" ]] && vlog "Delta CSV rows: $(wc -l < "$dcsv" | tr -d ' ') -> $(basename "$dcsv")"
      log "Delta CSV: $dcsv"
    fi

  log "CSV: $csv"
  echo "$csv"
  prune_csvs "$csv" || true
    return 0
  fi

  

  if [[ "$mode" == "ac-usbc-ports-probe" ]]; then
    # Compare two USB-C power ports (e.g., regular vs Thunderbolt) — no barrel required
  local csv="$DUMPS_DIR/ac-usbc-ports-probe_$(date +%Y%m%dT%H%M%S).csv"
  vlog "EC_BASE=$EC_BASE DUMPS_DIR=$DUMPS_DIR OUTLIST=$OUTLIST CSV_OUT=$csv"
  mkdir -p "$DUMPS_DIR"
    fan_cmd "level auto" || true
    sleep 1
    # helpers
    is_on_ac() { [[ "$(mains_online)" == "1" ]] ; }
    online_ucsi_ps() {
      local d
      for d in /sys/class/power_supply/ucsi-* /sys/class/power_supply/ucsi*; do
        [[ -d "$d" && -f "$d/online" ]] || continue
        if [[ "$(cat "$d/online" 2>/dev/null)" == "1" ]]; then basename "$d"; return 0; fi
      done
      return 1
    }
    ucsi_to_port() {
      local name="$1"
      if [[ "$name" =~ ^ucsi-source-psy-[^:]+:([0-9]{3})$ ]]; then
        local suf="${BASH_REMATCH[1]}"; echo $((10#${suf} - 1)); return 0
      fi
      echo -1
    }
    port_label() { # idx -> label from map file or fallback to port{idx}
      local idx="$1" raw key val
      [[ -r "$TYPEC_PORT_MAP_FILE" ]] || { echo "port${idx}"; return; }
      while IFS= read -r raw; do
        [[ -z "$raw" || "$raw" =~ ^# ]] && continue
        # Allow both "0=TB3" and "port0=TB3"
        if [[ "$raw" =~ ^port?([0-9]+)=(.+)$ ]]; then
          key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}";
          if [[ "$key" == "$idx" ]]; then
            # normalize common names
            local low="${val,,}"; low="${low// /}"; low="${low//-/}";
            case "$low" in
              tb|tb3|thunderbolt|thunderbolt3) echo "TB3"; return ;;
              usb|usbc|regular|port|std|stdusbc) echo "USBC"; return ;;
              lefttb3|left-tb3) echo "TB3-left"; return ;;
              righttb3|right-tb3) echo "TB3-right"; return ;;
            esac
            echo "$val"; return
          fi
        fi
      done < "$TYPEC_PORT_MAP_FILE"
      echo "port${idx}"
    }
  sample() { # label, n
      local label="$1"; local n="$2"; shift 2
      for i in $(seq 1 "$n"); do
        dump "$label-$i"
        d=$(tail -n1 "$OUTLIST" 2>/dev/null || true)
        if [[ -d "$d" ]]; then
          if [[ ! -s "$csv" ]]; then "$EC_BASE/ec-extract.sh" "$d" "$label-$i" --header > "$csv"; fi
          "$EC_BASE/ec-extract.sh" "$d" "$label-$i" >> "$csv"
          [[ -s "$csv" ]] && vlog "Appended $(wc -l < "$csv" | tr -d ' ') lines to $(basename "$csv")"
      if [[ "${SCENARIO_KEEP_DUMPS:-0}" -eq 0 ]]; then rm -rf -- "$d" 2>/dev/null || true; fi
        fi
        sleep 2
      done
    }
    local settle=${AC_SETTLE_SEC:-5}
    local timeout=${AC_WAIT_TIMEOUT:-300}
    log "USBC-ports: ensure AC with PD online (<=${timeout}s)"
    local t=0; until { is_on_ac && online_ucsi_ps >/dev/null; }; do sleep 2; t=$((t+2)); if (( t>=timeout )); then log "Timeout waiting for AC+PD"; break; fi; done
    local ps cur_idx other_idx cur_label other_label
    ps=$(online_ucsi_ps || true)
    if [[ -z "$ps" ]]; then log "No UCSI PD source online; abort"; echo "$csv"; return 1; fi
    cur_idx=$(ucsi_to_port "$ps")
    if (( cur_idx < 0 )); then cur_idx=0; fi
    other_idx=$(( cur_idx ^ 1 ))
  # Label ports using map if provided (e.g., TB3 vs USBC); fallback to port{n}
  local cur_tag other_tag
  cur_tag=$(port_label "$cur_idx")
  other_tag=$(port_label "$other_idx")
  # Avoid duplication like ac-portport1 when map returns "port1"
  if [[ "$cur_tag" =~ ^port([0-9]+)$ ]]; then cur_label="ac-port${BASH_REMATCH[1]}"; else cur_label="ac-port${cur_tag,,}"; fi
  if [[ "$other_tag" =~ ^port([0-9]+)$ ]]; then other_label="ac-port${BASH_REMATCH[1]}"; else other_label="ac-port${other_tag,,}"; fi
    log "Detected USB-C source: $ps -> port${cur_idx} — sampling $cur_label"
    (( settle>0 )) && { log "Settle ${settle}s"; sleep "$settle"; }
    sample "$cur_label" 3
    log "Switch to the other USB-C port now: port${other_idx} (<=${timeout}s)"
    t=0
    # wait until online UCSI source maps to other_idx while still on AC
    while true; do
      sleep 2; t=$((t+2)); if (( t>=timeout )); then log "Timeout waiting for other USB-C port"; break; fi
      is_on_ac || continue
      ps=$(online_ucsi_ps || true)
      [[ -n "$ps" ]] || continue
      cur_idx=$(ucsi_to_port "$ps")
      if (( cur_idx == other_idx )); then break; fi
    done
    log "Now on port${other_idx} — sampling $other_label"
    (( settle>0 )) && { log "Settle ${settle}s"; sleep "$settle"; }
    sample "$other_label" 3

    if [[ -x "$EC_BASE/ec-delta.sh" ]]; then
      local dcsv="${csv%.csv}-delta.csv"
      "$EC_BASE/ec-delta.sh" "$csv" > "$dcsv" || true
      [[ -s "$dcsv" ]] && vlog "Delta CSV rows: $(wc -l < "$dcsv" | tr -d ' ') -> $(basename "$dcsv")"
      log "Delta CSV: $dcsv"
    fi
    log "CSV: $csv"
    echo "$csv"
  prune_csvs "$csv" || true
    return 0
  fi
  log "Scenario: ac-baseline"
  dump "ac-baseline"
  delete_last_dump_if_configured || true

  log "Scenario: ac-inhibit-charge"
  set_charge_behaviour inhibit-charge || true
  sleep 1
  dump "ac-inhibit"
  set_charge_behaviour auto || true
  delete_last_dump_if_configured || true

  log "Scenario: ac-force-discharge"
  set_charge_behaviour force-discharge || true
  sleep 1
  dump "ac-force"
  set_charge_behaviour auto || true
  delete_last_dump_if_configured || true

  log "Scenario: fan0"
  fan_cmd "level 0" || true
  sleep 1
  dump "fan0"
  delete_last_dump_if_configured || true

  log "Scenario: fan7"
  fan_cmd "level 7" || true
  sleep 1
  dump "fan7"
  delete_last_dump_if_configured || true

  log "Scenario: fan-auto"
  fan_cmd "level auto" || true
  sleep 1
  dump "fan-auto"
  delete_last_dump_if_configured || true

  log "List saved: $OUTLIST"
}

main "$@"
