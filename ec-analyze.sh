#!/usr/bin/env bash
set -euo pipefail

# ec-analyze.sh — extract key fields from ec-dump dirs
# Usage: ec-analyze.sh <dump_dir> [<dump_dir> ...]

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <dump_dir> [<dump_dir> ...]" >&2
  exit 2
fi

hexb() { # print byte at offset (hex) from ec_ec0_io.hex
  local file="$1"; local off_hex="$2"
  # Using xxd output-like format, transform to single line of bytes
  tr -s ' ' '\n' < "$file" | grep -E '^[0-9a-f]{2}$' | nl -v0 -w1 -s: | awk -F: -v o=$((16#${off_hex})) '$1==o{print $2; exit}'
}

kv() { awk -F': ' 'NR==1{print $2}' 2>/dev/null; }

for d in "$@"; do
  [[ -d "$d" ]] || continue
  io="$d/ec_ec0_io.hex"
  bat="$d/power_BAT1.txt"
  up="$d/upower_battery.txt"
  printf "\n== %s ==\n" "$(basename "$d")"
  if [[ -f "$io" ]]; then
    b2f=$(hexb "$io" 2f)
    b37=$(hexb "$io" 37)
    printf "EC[0x2F]=%s EC[0x37]=%s\n" "${b2f:-??}" "${b37:-??}"
    # fan rpm at 0x94–0x95 LE
    # Reconstruct from hex bytes
    b94=$(hexb "$io" 94); b95=$(hexb "$io" 95)
    if [[ -n "$b94$b95" ]]; then
      rpm=$((16#${b95}*256 + 16#${b94}))
      echo "fan_rpm=${rpm}"
    fi
  fi
  if [[ -f "$bat" ]]; then
    st=$(grep -E '^status:' "$bat" | kv)
    cap=$(grep -E '^capacity:' "$bat" | kv)
    pw=$(grep -E '^power_now:' "$bat" | kv)
    vn=$(grep -E '^voltage_now:' "$bat" | kv)
    echo "status=$st capacity=${cap}% power_now=$pw voltage_now=$vn"
  fi
  if [[ -f "$up" ]]; then
    state=$(grep -E '^\s*state:' "$up" | kv)
    rate=$(grep -E '^\s*energy-rate:' "$up" | kv)
    echo "upower_state=$state upower_rate=$rate"
  fi
done
