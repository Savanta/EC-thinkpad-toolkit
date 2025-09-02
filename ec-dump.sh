#!/usr/bin/env bash
set -euo pipefail

# ec-dump.sh — Safe, read-only EC and power snapshot for ThinkPad T480 (and similar)
#
# What it does (read-only):
# - Ensures an output directory exists (default: ~/.config/t480-ec/dumps)
# - Tries to read EC debugfs nodes if available (no writes!)
# - Captures ThinkPad/ACPI fan, battery, USB-C PD, and upower snapshots
# - Produces hex dumps (od/xxd) for binary-ish EC nodes and a summary index file
#
# Usage examples:
#   ./ec-dump.sh                        # dump to default folder with timestamp
#   ./ec-dump.sh --tag AC               # add a tag to filename (e.g., AC/USB/fan-level)
#   ./ec-dump.sh --sweep-ec             # deep scan: dump all readable EC nodes as hex/raw
#   ./ec-dump.sh --include-acpi         # also dump ACPI/DMI tables in hex
#   sudo ./ec-dump.sh                   # if EC debugfs requires root on your kernel
#
# Notes:
# - Reading /sys/kernel/debug/ec usually requires the debugfs to be mounted and root.
# - This script won't make any writes to the EC or ACPI interfaces.

# Helper must exist before any early use
have_cmd() { command -v "$1" >/dev/null 2>&1; }
VERBOSE=${EC_VERBOSE:-${EC_LOG:-0}}
vlog() { if [[ "${VERBOSE}" -eq 1 ]]; then log "$@"; fi }

RUNNER_USER="${RUNNER_USER:-${SUDO_USER:-$USER}}"
# Try to resolve runner's home even when running under sudo
if [[ -n "${RUNNER_HOME:-}" ]]; then
  :
elif have_cmd getent; then
  RUNNER_HOME="$(getent passwd "$RUNNER_USER" | cut -d: -f6)"
  [[ -z "$RUNNER_HOME" ]] && RUNNER_HOME="$HOME"
else
  # Fallback: expand ~user if possible
  RUNNER_HOME="$(eval echo ~"$RUNNER_USER" 2>/dev/null || echo "$HOME")"
fi

# Consolidated default output directory for all dumps
OUTDIR="${OUTDIR:-${RUNNER_HOME}/.config/ec-analysis/dumps}"
TAG=""
AUTO_ELEVATE=1
# Prefer sudo by default to leverage cached timestamps; pkexec can still be enabled via env/flag
PREFER_PKEXEC=${PREFER_PKEXEC:-0}
ECDUMP_ELEVATED="${ECDUMP_ELEVATED:-}"
SWEEP_EC=0
INCLUDE_ACPI=0
MAX_BYTES=${MAX_BYTES:-1048576}
# Pruning/retention settings: enable pruning, keep by age and count
ECDUMP_PRUNE=${ECDUMP_PRUNE:-1}
ECDUMP_KEEP_DAYS=${ECDUMP_KEEP_DAYS:-21}
ECDUMP_KEEP_MAX=${ECDUMP_KEEP_MAX:-300}
PRUNE_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --outdir)
      OUTDIR=${2:?}
      shift 2
      ;;
    --tag)
      TAG=${2:?}
      shift 2
      ;;
    --sweep-ec)
      SWEEP_EC=1
      shift 1
      ;;
    --include-acpi)
      INCLUDE_ACPI=1
      shift 1
      ;;
    --max-bytes)
      MAX_BYTES=${2:?}
      shift 2
      ;;
    --prune-only)
      PRUNE_ONLY=1
      shift 1
      ;;
    --no-elevate)
      AUTO_ELEVATE=0
      shift 1
      ;;
    --use-pkexec)
      PREFER_PKEXEC=1
      shift 1
      ;;
    --runner-user)
      RUNNER_USER=${2:?}
      shift 2
      ;;
    -h|--help)
  echo "Usage: $0 [--outdir DIR] [--tag NAME] [--sweep-ec] [--include-acpi] [--max-bytes N] [--no-elevate] [--use-pkexec]" >&2
      exit 0
      ;;
    *)
      echo "Unknown arg: $1" >&2
      exit 2
      ;;
  esac
done

mkdir -p "$OUTDIR"
ts=$(date +%Y%m%dT%H%M%S)
base="ecdump_${ts}"
[[ -n "$TAG" ]] && base="${base}_${TAG}"
dump_dir="${OUTDIR}/${base}"
mkdir -p "$dump_dir"

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
save() { # save command output to file and also tee to a consolidated log
  local path="$1"; shift
  {
    echo "# $ $*"
    "$@"
  } >"$path" 2>&1 || true
}

resolve_script() {
  local s="$0"
  if [[ "$s" != /* ]]; then
    if have_cmd readlink; then s="$(readlink -f "$s" 2>/dev/null || true)"; fi
    if [[ -z "$s" || ! -e "$s" ]]; then
      if have_cmd realpath; then s="$(realpath "$0" 2>/dev/null || true)"; fi
    fi
    [[ -z "$s" ]] && s="$0"
  fi
  echo "$s"
}

prepare_debugfs_if_root() {
  # Only perform privileged operations when root
  if [[ $EUID -ne 0 ]]; then return 1; fi
  # Load ec_sys if not present
  if ! lsmod | grep -q '^ec_sys'; then
    modprobe ec_sys 2>/dev/null || true
  fi
  # Mount debugfs if not mounted
  if ! mount | grep -q ' on /sys/kernel/debug '; then
    mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null || true
  fi
}

maybe_self_elevate() {
  local script_path; script_path="$(resolve_script)"
  local ec_root="/sys/kernel/debug/ec"
  # If EC already visible or we're root, no need to elevate.
  if [[ -d "$ec_root" || $EUID -eq 0 ]]; then return 0; fi
  [[ "$AUTO_ELEVATE" -eq 0 ]] && return 0
  # Prevent loops
  if [[ -n "$ECDUMP_ELEVATED" ]]; then return 0; fi
  export ECDUMP_ELEVATED=1
  export RUNNER_USER OUTDIR RUNNER_HOME
  # Prefer sudo if available and timestamp is cached (no prompt)
  if have_cmd sudo && sudo -n true 2>/dev/null; then
    exec sudo -E bash -lc 'exec "$0" "$@"' "$script_path" "$@"
  elif (( PREFER_PKEXEC == 1 )) && have_cmd pkexec; then
    exec pkexec env ECDUMP_ELEVATED=1 RUNNER_USER="$RUNNER_USER" RUNNER_HOME="$RUNNER_HOME" OUTDIR="$OUTDIR" bash -lc 'exec "$0" "$@"' "$script_path" "$@"
  elif have_cmd sudo; then
    exec sudo -E bash -lc 'exec "$0" "$@"' "$script_path" "$@"
  elif have_cmd doas; then
    exec doas -E bash -lc 'exec "$0" "$@"' "$script_path" "$@"
  else
    return 0
  fi
}

# Try to elevate if needed before proceeding
vlog "OUTDIR=$OUTDIR TAG=$TAG SWEEP_EC=$SWEEP_EC INCLUDE_ACPI=$INCLUDE_ACPI ECDUMP_PRUNE=$ECDUMP_PRUNE KEEP_DAYS=$ECDUMP_KEEP_DAYS KEEP_MAX=$ECDUMP_KEEP_MAX"
maybe_self_elevate || true
prepare_debugfs_if_root || true

# 1) System basics
log "Collecting system identity"
save "$dump_dir/uname.txt" uname -a
save "$dump_dir/dmi.product_name.txt" bash -lc 'cat /sys/class/dmi/id/product_name 2>/dev/null'
save "$dump_dir/dmi.product_version.txt" bash -lc 'cat /sys/class/dmi/id/product_version 2>/dev/null'
save "$dump_dir/lsmod.txt" lsmod

# 2) Power and battery snapshots
log "Capturing battery and power_supply snapshot"
save "$dump_dir/power_supplies.txt" bash -lc 'ls -l /sys/class/power_supply || true'
for ps in /sys/class/power_supply/*; do
  [[ -e "$ps" ]] || continue
  name=$(basename "$ps")
  save "$dump_dir/power_${name}.txt" bash -lc 'for f in "$0"/*; do [[ -f "$f" ]] && printf "%s: %s\n" "$(basename "$f")" "$(cat "$f" 2>/dev/null)"; done' "$ps"
done

log "Capturing upower snapshot (if available)"
if have_cmd upower; then
  save "$dump_dir/upower_devices.txt" upower -e
  # Try common battery device
  batpath="$(upower -e 2>/dev/null | grep -E "/battery_" | head -n1 || true)"
  if [[ -n "$batpath" ]]; then
    save "$dump_dir/upower_battery.txt" upower -i "$batpath"
  fi
else
  echo "upower not found" > "$dump_dir/upower_devices.txt"
fi

# 3) ThinkPad ACPI fan/bios/platform details (read-only)
log "Capturing thinkpad_acpi fan/platform info"
save "$dump_dir/proc_acpi_ibm_fan.txt" bash -lc 'cat /proc/acpi/ibm/fan 2>/dev/null || true'
save "$dump_dir/platform_profile.txt" bash -lc 'cat /sys/firmware/acpi/platform_profile 2>/dev/null || true'
save "$dump_dir/thermal_zones.txt" bash -lc 'for z in /sys/class/thermal/thermal_zone*; do [[ -f "$z/temp" ]] && printf "%s: %s mC\n" "$(basename "$z")" "$(cat "$z/temp" 2>/dev/null)"; done'

# Optional: ACPI/DMI tables (read-only) in hex form
if (( INCLUDE_ACPI == 1 )); then
  log "Dumping ACPI/DMI tables (capped to ${MAX_BYTES}B each)"
  acpi_out="$dump_dir/acpi"
  mkdir -p "$acpi_out"
  hex_tool="od"; if have_cmd xxd; then hex_tool="xxd"; fi
  for f in /sys/firmware/acpi/tables/* /sys/firmware/dmi/tables/*; do
    [[ -r "$f" && -f "$f" ]] || continue
    bn=$(basename "$f")
    if [[ "$hex_tool" == xxd ]]; then
      head -c "$MAX_BYTES" "$f" | xxd -g1 > "$acpi_out/${bn}.hex" 2>&1 || true
    else
      head -c "$MAX_BYTES" "$f" | od -An -t x1 -v > "$acpi_out/${bn}.hex" 2>&1 || true
    fi
    head -c "$MAX_BYTES" "$f" > "$acpi_out/${bn}.raw" 2>/dev/null || true
  done
fi


  # Centralized pruning function (can be used standalone with --prune-only)
  ecdump_prune_old_dumps() {
    local dir="$OUTDIR" keep_days="$ECDUMP_KEEP_DAYS" keep_max="$ECDUMP_KEEP_MAX"
    [[ "$ECDUMP_PRUNE" -eq 1 ]] || return 0
    [[ -d "$dir" ]] || return 0
    # Age-based pruning first
    if [[ "$keep_days" =~ ^[0-9]+$ ]] && (( keep_days > 0 )); then
      local removed=0
      while IFS= read -r -d '' d; do
        [[ -d "$d" ]] || continue
        log "Prune (age>${keep_days}d): $d"
        rm -rf -- "$d" 2>/dev/null || true
        removed=$((removed+1))
      done < <(find "$dir" -mindepth 1 -maxdepth 1 -type d -name 'ecdump_*' -mtime +"$keep_days" -print0 2>/dev/null)
      vlog "Pruned by age: $removed directories"
    fi
    # Count-based pruning: keep newest N
    if [[ "$keep_max" =~ ^[0-9]+$ ]] && (( keep_max > 0 )); then
      mapfile -t all < <(ls -1td -- "$dir"/ecdump_* 2>/dev/null | sed 's#//#/#g')
      local total=${#all[@]}
      if (( total > keep_max )); then
        local removed=0
        for ((i=keep_max; i<total; i++)); do
          local d="${all[$i]}"
          [[ -n "$d" && -d "$d" ]] || continue
          log "Prune (count>${keep_max}): $d"
          rm -rf -- "$d" 2>/dev/null || true
          removed=$((removed+1))
        done
        vlog "Pruned by count: removed $removed, kept newest $keep_max"
      fi
    fi
  }

  # If only pruning was requested, perform and exit
  if (( PRUNE_ONLY == 1 )); then
    log "Pruning old ecdump directories in $OUTDIR"
    ecdump_prune_old_dumps || true
    exit 0
  fi
# 4) EC debugfs snapshot (if accessible)
log "Checking EC debugfs"
save "$dump_dir/debugfs_mounts.txt" bash -lc 'mount | grep -E " on /sys/kernel/debug " || true'

ec_root="/sys/kernel/debug/ec"
if [[ ! -d "$ec_root" ]]; then
  log "EC debugfs directory not found: $ec_root"
  {
    echo "EC debugfs (${ec_root}) not present."
    echo "If your kernel supports it, mount debugfs (root required):"
    echo "  sudo mount -t debugfs debugfs /sys/kernel/debug"
    echo "  sudo modprobe ec_sys" 
  } > "$dump_dir/EC_README.txt"
else
  log "Dumping EC debugfs files"
  echo "EC path present: $ec_root" > "$dump_dir/EC_PRESENT.txt"
  # Try a set of known candidate files; many are text, some binary-ish.
  candidates=(
    "ec0/ram" "ec0/dump" "ec0/io" "ec0/ec" "embedded_controller" "ec0/embedded_controller" "ec0/registers" "ec0/mem"
  )
  hex_tool="od"
  if have_cmd xxd; then hex_tool="xxd"; fi

  for rel in "${candidates[@]}"; do
    node="${ec_root}/${rel}"
    if [[ -r "$node" ]]; then
      # Save raw (if small) and hex dump
      bn=$(echo "$rel" | tr '/' '_')
      # Some nodes are binary; use od/xxd to make a portable hex view.
      if [[ "$hex_tool" == xxd ]]; then
        xxd -g1 "$node" > "$dump_dir/ec_${bn}.hex" 2>&1 || true
      else
        od -An -t x1 -v "$node" > "$dump_dir/ec_${bn}.hex" 2>&1 || true
      fi
      # Also try to capture textual content
      head -c 262144 "$node" > "$dump_dir/ec_${bn}.raw" 2>/dev/null || true
    fi
  done

  if (( SWEEP_EC == 1 )); then
    log "Sweeping all readable EC nodes under $ec_root (cap ${MAX_BYTES}B)"
    while IFS= read -r -d '' node; do
      rel="${node#${ec_root}/}"
      bn=$(echo "$rel" | tr '/' '_')
      # Hex dump with cap
      if [[ "$hex_tool" == xxd ]]; then
        head -c "$MAX_BYTES" "$node" | xxd -g1 > "$dump_dir/ec_sweep_${bn}.hex" 2>&1 || true
      else
        head -c "$MAX_BYTES" "$node" | od -An -t x1 -v > "$dump_dir/ec_sweep_${bn}.hex" 2>&1 || true
      fi
      head -c "$MAX_BYTES" "$node" > "$dump_dir/ec_sweep_${bn}.raw" 2>/dev/null || true
    done < <(find "$ec_root" -type f -readable -print0 2>/dev/null)
  fi

  # Index what we captured
  {
    echo "Captured EC nodes under $ec_root:"
    ls -1 "$dump_dir"/ec_*.hex 2>/dev/null || true
    if (( SWEEP_EC == 1 )); then
      echo
      echo "Sweep files:"
      ls -1 "$dump_dir"/ec_sweep_*.hex 2>/dev/null || true
    fi
  } > "$dump_dir/ec_index.txt"
fi

# 5) Compact summary
log "Writing summary"
{
  echo "Dump directory: $dump_dir"
  echo "Timestamp: $ts"
  echo "Host: $(uname -n)"
  echo "Product: $(cat /sys/class/dmi/id/product_name 2>/dev/null || echo unknown)"
  echo "Power supplies:"
  ls -1 /sys/class/power_supply 2>/dev/null || true
  echo
  echo "Tips:"
  echo "- For EC debugfs, you may need: sudo modprobe ec_sys && sudo mount -t debugfs debugfs /sys/kernel/debug"
  echo "- Consider taking two dumps (e.g., AC plugged vs unplugged) and compare *.hex files."
} > "$dump_dir/SUMMARY.txt"

log "Done. Files saved under: $dump_dir"
echo "$dump_dir" > "$OUTDIR/.latest"
# Print the dump directory path on stdout for callers that consume the last line
echo "$dump_dir"

# Ensure results are owned by the invoking (runner) user when executed as root
if [[ $EUID -eq 0 && -n "$RUNNER_USER" && "$RUNNER_USER" != "root" ]]; then
  chown -R "$RUNNER_USER":"$RUNNER_USER" "$dump_dir" 2>/dev/null || true
fi

# 6) Optional pruning of old dumps under OUTDIR (skip the current one)
(
  cur="$dump_dir"
  # Temporarily adjust function to skip current dir
  ecdump_prune_old_dumps_skip_cur() {
    local dir="$OUTDIR" keep_days="$ECDUMP_KEEP_DAYS" keep_max="$ECDUMP_KEEP_MAX"
    [[ "$ECDUMP_PRUNE" -eq 1 ]] || return 0
    [[ -d "$dir" ]] || return 0
    if [[ "$keep_days" =~ ^[0-9]+$ ]] && (( keep_days > 0 )); then
      while IFS= read -r -d '' d; do
        [[ "$d" == "$cur" ]] && continue
        log "Prune (age>${keep_days}d): $d"
        rm -rf -- "$d" 2>/dev/null || true
      done < <(find "$dir" -mindepth 1 -maxdepth 1 -type d -name 'ecdump_*' -mtime +"$keep_days" -print0 2>/dev/null)
    fi
    if [[ "$keep_max" =~ ^[0-9]+$ ]] && (( keep_max > 0 )); then
      mapfile -t all < <(ls -1td -- "$dir"/ecdump_* 2>/dev/null | sed 's#//#/#g')
      local total=${#all[@]}
      if (( total > keep_max )); then
        for ((i=keep_max; i<total; i++)); do
          local d="${all[$i]}"
          [[ -n "$d" && -d "$d" ]] || continue
          [[ "$d" == "$cur" ]] && continue
          log "Prune (count>${keep_max}): $d"
          rm -rf -- "$d" 2>/dev/null || true
        done
      fi
    fi
  }
  ecdump_prune_old_dumps_skip_cur
) || true
