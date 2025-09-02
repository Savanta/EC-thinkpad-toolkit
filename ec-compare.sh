#!/usr/bin/env bash
set -euo pipefail

# ec-compare.sh — compare two ec-dump.sh outputs (AC vs Battery)
# Usage: ec-compare.sh <DIR_AC> <DIR_BAT> [--out FILE]

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <DIR_AC> <DIR_BAT> [--out FILE]" >&2
  exit 2
fi

AC="$1"; shift
BAT="$1"; shift
OUT=""
if [[ "${1:-}" == "--out" ]]; then OUT="${2:-}"; shift 2; fi

ts=$(date +%Y%m%dT%H%M%S)
report_dir="${HOME}/.config/ec-dumps/compare_${ts}"
mkdir -p "$report_dir"
report="$report_dir/report.txt"

log() { printf '%s\n' "$*" | tee -a "$report" >/dev/null; }
kv() { # key: value -> print value
  awk -F': ' 'NR==1{print $2}' 2>/dev/null
}

find_first() { ls "$1" 2>/dev/null | head -n1 || true; }

echo "AC_DIR=$AC" > "$report_dir/meta.env"
echo "BAT_DIR=$BAT" >> "$report_dir/meta.env"

log "== Inputs =="
log "AC:  $AC"
log "BAT: $BAT"

# Power BAT* key fields
log "\n== Power supply: BAT* key fields =="
AC_BAT_FILE=$(find_first "$AC/power_BAT"*".txt") || true
BAT_BAT_FILE=$(find_first "$BAT/power_BAT"*".txt") || true
fields=(status capacity energy_now energy_full power_now current_now voltage_now time_to_full_now time_to_empty_now)
for fld in "${fields[@]}"; do
  acv=$(grep -E "^${fld}:" "$AC_BAT_FILE" 2>/dev/null | kv || true)
  btv=$(grep -E "^${fld}:" "$BAT_BAT_FILE" 2>/dev/null | kv || true)
  if [[ -n "$acv$btv" ]]; then
    log "- $fld\n  AC: ${acv:-} \n  BAT:${btv:+ } ${btv:-}"
  fi
done

# Mains state
log "\n== Mains/AC online =="
for dir in "$AC" "$BAT"; do
  m=$(find_first "$dir/power_Mains.txt") || true
  if [[ -n "$m" ]]; then
    on=$(grep -E '^online:' "$m" | kv || true)
    log "$(basename "$dir"): online=${on:-}"
  else
    log "$(basename "$dir"): (no Mains info)"
  fi
done

# upower summary
log "\n== upower: state/percentage/energy-rate/ETA =="
for dir in "$AC" "$BAT"; do
  u="$dir/upower_battery.txt"
  if [[ -f "$u" ]]; then
    state=$(grep -E "^\s*state:" "$u" | kv || true)
    perc=$(grep -E "^\s*percentage:" "$u" | kv || true)
    rate=$(grep -E "^\s*energy-rate:" "$u" | kv || true)
    ttf=$(grep -E "^\s*time to full:" "$u" | kv || true)
    tte=$(grep -E "^\s*time to empty:" "$u" | kv || true)
    log "$(basename "$dir"): state=${state:-} perc=${perc:-} rate=${rate:-} ttf=${ttf:-} tte=${tte:-}"
  else
    log "$(basename "$dir"): upower_battery.txt missing"
  fi
done

# EC file intersection + hash compare
log "\n== EC hex files: hash comparison =="
ls "$AC"/ec_*.hex 2>/dev/null | sed 's#.*/##' | sort > "$report_dir/ac.list" || true
ls "$BAT"/ec_*.hex 2>/dev/null | sed 's#.*/##' | sort > "$report_dir/bat.list" || true
comm -12 "$report_dir/ac.list" "$report_dir/bat.list" > "$report_dir/common.list" || true

changed=0; same=0; total=0
> "$report_dir/ec_changed.list"
> "$report_dir/ec_same.list"
while read -r f; do
  [[ -n "$f" ]] || continue
  total=$((total+1))
  ha=$(sha256sum "$AC/$f" | awk '{print $1}')
  hb=$(sha256sum "$BAT/$f" | awk '{print $1}')
  if [[ "$ha" != "$hb" ]]; then
    changed=$((changed+1))
    printf '%s\n' "$f" >> "$report_dir/ec_changed.list"
  else
    same=$((same+1))
    printf '%s\n' "$f" >> "$report_dir/ec_same.list"
  fi
done < "$report_dir/common.list"

log "Common EC files: $total (changed: $changed, same: $same)"
if [[ -s "$report_dir/ec_changed.list" ]]; then
  log "Sample diffs (first 2 files):"
  i=0
  while read -r f; do
    [[ -n "$f" ]] || continue
    i=$((i+1)); [[ $i -gt 2 ]] && break
    log "-- $f (unified diff, first 120 lines) --"
    diff -u "$AC/$f" "$BAT/$f" | sed -n '1,120p' | tee -a "$report" >/dev/null || true
  done < "$report_dir/ec_changed.list"
fi

echo "$report" > "$report_dir/.latest"
[[ -n "$OUT" ]] && cp "$report" "$OUT" 2>/dev/null || true

echo "$report"