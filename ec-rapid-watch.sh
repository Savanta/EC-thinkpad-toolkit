#!/usr/bin/env bash
set -euo pipefail

# ec-rapid-watch.sh — live read EC byte and infer rapid-charge flag
# Default maps to ec49_hex bit 2 with orientation rapid_when=0 (from analysis)
# Usage: ec-rapid-watch.sh [--col ec49_hex] [--bit 2] [--rapid-when 0|1] [--interval 1] [--count 0]

COL="ec49_hex"
BIT=2
RAPID_WHEN=0
INTERVAL=1
COUNT=0
MODE="auto" # auto|live|dump
EC_BASE=${EC_BASE:-$HOME/.config/ec-analysis}
BAT=${BAT:-BAT1}

have() { command -v "$1" >/dev/null 2>&1; }
warn() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

as_root() {
  if [[ $EUID -eq 0 ]]; then "$@"; return $?; fi
  if have sudo; then sudo -n "$@" 2>/dev/null || sudo "$@"; return $?; fi
  if have pkexec; then pkexec --disable-internal-agent "$@"; return $?; fi
  if have doas; then doas "$@"; return $?; fi
  return 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --col) COL=${2:?}; shift 2 ;;
    --bit) BIT=${2:?}; shift 2 ;;
    --rapid-when) RAPID_WHEN=${2:?}; shift 2 ;;
    --interval) INTERVAL=${2:?}; shift 2 ;;
  --count) COUNT=${2:?}; shift 2 ;;
  --mode) MODE=${2:?}; shift 2 ;;
    -h|--help)
      cat <<EOF
Usage: $0 [--col ec49_hex] [--bit 2] [--rapid-when 0|1] [--interval 1] [--count 0]
Reads /sys/kernel/debug/ec/ec0/io and prints the chosen EC bit and rapid inference.
Default assumes rapid_when=0 for ec49_hex:2.
EOF
      exit 0 ;;
    *) warn "Unknown arg: $1"; exit 2 ;;
  esac
done

# Map ecXX_hex to offset
if [[ ! "$COL" =~ ^ec([0-9a-fA-F]{2})_hex$ ]]; then
  warn "COL must look like ecXX_hex (got: $COL)"; exit 2
fi
off_hex=${BASH_REMATCH[1],,}
off_dec=$((16#$off_hex))

node="/sys/kernel/debug/ec/ec0/io"
ensure_live_access() {
  if [[ -r "$node" ]]; then return 0; fi
  warn "EC node not readable ($node); trying to ensure ec_sys + debugfs"
  as_root bash -lc 'modprobe ec_sys 2>/dev/null || true; mount | grep -q " on /sys/kernel/debug " || mount -t debugfs debugfs /sys/kernel/debug' || true
  [[ -r "$node" ]]
}

read_byte_live() {
  # prints two-digit hex (lowercase)
  as_root bash -lc 'od -An -t x1 -v /sys/kernel/debug/ec/ec0/io' 2>/dev/null \
    | tr -s ' ' '\n' | nl -v0 -w1 -s: \
    | awk -F: -v o="$off_dec" '$1==o{print tolower($2); exit}'
}

read_byte_dump() {
  # invoke ec-dump.sh and read from its ec_ec0_io.hex
  local d val
  d=$(cat "$EC_BASE/dumps/.latest" 2>/dev/null || true)
  # Helper to parse a byte from a given dump dir using hex or raw
  _parse_from_dir() {
    local dir="$1" out=""
    if [[ -r "$dir/ec_ec0_io.hex" ]]; then
      out=$(tr -s ' ' '\n' < "$dir/ec_ec0_io.hex" \
        | grep -E '^[0-9a-fA-F]{2}$' \
        | nl -v0 -w1 -s: \
        | awk -F: -v o="$off_dec" '$1==o{print tolower($2); exit}')
      [[ -n "$out" ]] && { echo "$out"; return 0; }
    fi
    if [[ -r "$dir/ec_ec0_io.raw" ]]; then
      out=$(od -An -t x1 -v "$dir/ec_ec0_io.raw" 2>/dev/null \
        | tr -s ' ' '\n' \
        | grep -E '^[0-9a-fA-F]{2}$' \
        | nl -v0 -w1 -s: \
        | awk -F: -v o="$off_dec" '$1==o{print tolower($2); exit}')
      [[ -n "$out" ]] && { echo "$out"; return 0; }
    fi
    return 1
  }
  # Try current/latest dump first (without creating a new one)
  if [[ -n "$d" && -d "$d" ]]; then
    val=$(_parse_from_dir "$d" || true)
    if [[ -n "$val" ]]; then echo "$val"; return 0; fi
  fi
  # Try to create a fresh dump without elevation (avoid interactive prompts)
  AUTO_ELEVATE=0 ECDUMP_KEEP_MAX=50 ECDUMP_KEEP_DAYS=7 ECDUMP_PRUNE=1 "$EC_BASE/ec-dump.sh" --tag "rapid-watch" >/dev/null 2>&1 || true
  d=$(cat "$EC_BASE/dumps/.latest" 2>/dev/null || true)
  if [[ -n "$d" && -d "$d" ]]; then
    val=$(_parse_from_dir "$d" || true)
    if [[ -n "$val" ]]; then echo "$val"; return 0; fi
  fi
  # Fallback: search previous dumps for a readable EC snapshot (stale)
  local cand
  while IFS= read -r cand; do
    [[ -d "$cand" ]] || continue
    val=$(_parse_from_dir "$cand" || true)
    if [[ -n "$val" ]]; then
      warn "Using previous dump for EC byte (stale): ${cand##*/}"
      echo "$val"
      return 0
    fi
  done < <(ls -1td -- "$EC_BASE"/dumps/ecdump_* 2>/dev/null | tail -n +2)
  return 1
}

read_ps_val() {
  local f="$1"; [[ -r "$f" ]] || { echo ""; return 0; }
  cat "$f" 2>/dev/null || true
}

iter=0
printf "ts,ec_byte,bit,val,rapid,power_now_uW,voltage_uV,pd_online\n"
while :; do
  byte_hex=""
  if [[ "$MODE" == "live" || "$MODE" == "auto" ]]; then
    if ensure_live_access; then
      byte_hex=$(read_byte_live || true)
    fi
  fi
  if [[ -z "$byte_hex" && ( "$MODE" == "dump" || "$MODE" == "auto" ) ]]; then
    byte_hex=$(read_byte_dump || true)
  fi
  if [[ -z "${byte_hex:-}" || ! "$byte_hex" =~ ^[0-9a-f]{2}$ ]]; then
    warn "Failed to read EC byte at 0x$off_hex"; byte_hex=""; bitv=""; rapid="";
  else
    val_dec=$((16#$byte_hex))
    bitv=$(( (val_dec >> BIT) & 1 ))
    if [[ "$RAPID_WHEN" == "0" ]]; then rapid=$(( bitv ^ 1 )); else rapid=$bitv; fi
  fi
  pwr=$(read_ps_val "/sys/class/power_supply/$BAT/power_now" | tr -d '\r' | tr -d ' ')
  volt=$(read_ps_val "/sys/class/power_supply/$BAT/voltage_now" | tr -d '\r' | tr -d ' ')
  # any UCSI PD online?
  pd=0; for d in /sys/class/power_supply/ucsi-* /sys/class/power_supply/ucsi*; do
    [[ -r "$d/online" ]] || continue; if [[ "$(cat "$d/online" 2>/dev/null)" == "1" ]]; then pd=1; break; fi
  done
  printf "%s,0x%s,%d,%s,%s,%s,%s,%d\n" "$(date +%H:%M:%S)" "${byte_hex:-}" "$BIT" "${bitv:-}" "${rapid:-}" "${pwr:-}" "${volt:-}" "$pd"
  iter=$((iter+1))
  if (( COUNT>0 && iter>=COUNT )); then break; fi
  sleep "$INTERVAL"
done
