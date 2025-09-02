#!/usr/bin/env bash
set -euo pipefail

# ec-extract.sh — emit one CSV line from an ec-dump dir
# Usage: ec-extract.sh <dump_dir> <label> [--header]

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <dump_dir> <label> [--header]" >&2
  exit 2
fi

D="$1"; shift
LABEL="$1"; shift
PRINT_HEADER=0
[[ "${1:-}" == "--header" ]] && PRINT_HEADER=1

io="$D/ec_ec0_io.hex"
bat="$D/power_BAT1.txt"
ts="$(basename "$D" | sed 's/[^0-9T]//g' | head -c 15)"

# find mains power_supply file within dump dir (type: Mains)
find_mains_file() {
  local f
  for f in "$D"/power_*.txt; do
    [[ -f "$f" ]] || continue
    if grep -qE '^type: Mains$' "$f" 2>/dev/null; then
      echo "$f"; return 0
    fi
  done
  return 1
}

MAINSTXT="$(find_mains_file || true)"
# discover UCSI PD source power_supply snapshots within dump dir (up to 2)
mapfile -t UCSI_LIST < <(ls "$D"/power_ucsi-source-psy-* 2>/dev/null | head -n 2 || true)
FANINFO="$D/proc_acpi_ibm_fan.txt"
THERMALS="$D/thermal_zones.txt"

hexb() {
  local file="$1"; local off_hex="$2"
  tr -s ' ' '\n' < "$file" | grep -E '^[0-9a-f]{2}$' | nl -v0 -w1 -s: | awk -F: -v o=$((16#${off_hex})) '$1==o{print $2; exit}'
}
kv() { awk -F': ' 'NR==1{print $2}' 2>/dev/null; }

ec2f="" ec37="" b0= b1= b2= b3= b4= b5= b6= b7=
# extra EC offsets for mapping
ec7b="" ec78="" ec79="" ec46="" ec49="" ec21="" ec22="" ec27="" ec39="" ec3a="" ecaa="" ecab="" ec_volt_mV=""
rpm="" status="" cap="" pwr="" volt="" mains_online="" fan_level="" tz_max_mC="" tz_avg_mC=""
# PD fields
pd1_online="" pd1_ivl_uV="" pd1_icl_uA="" pd2_online="" pd2_ivl_uV="" pd2_icl_uA=""

if [[ -f "$io" ]]; then
  ec2f=$(hexb "$io" 2f)
  ec37=$(hexb "$io" 37)
  ec7b=$(hexb "$io" 7b || true)
  ec78=$(hexb "$io" 78 || true)
  ec79=$(hexb "$io" 79 || true)
  ec46=$(hexb "$io" 46 || true)
  ec49=$(hexb "$io" 49 || true)
  ec21=$(hexb "$io" 21 || true)
  ec22=$(hexb "$io" 22 || true)
  ec27=$(hexb "$io" 27 || true)
  ec39=$(hexb "$io" 39 || true)
  ec3a=$(hexb "$io" 3a || true)
  ecaa=$(hexb "$io" aa || true)
  ecab=$(hexb "$io" ab || true)
  # bits
  if [[ -n "$ec2f" ]]; then
    val=$((16#$ec2f))
    b0=$(( (val>>0) & 1 ))
    b1=$(( (val>>1) & 1 ))
    b2=$(( (val>>2) & 1 ))
    b3=$(( (val>>3) & 1 ))
    b4=$(( (val>>4) & 1 ))
    b5=$(( (val>>5) & 1 ))
    b6=$(( (val>>6) & 1 ))
    b7=$(( (val>>7) & 1 ))
  fi
  b94=$(hexb "$io" 94 || true); b95=$(hexb "$io" 95 || true)
  if [[ -n "${b94:-}${b95:-}" ]]; then
    rpm=$((16#${b95:-0}*256 + 16#${b94:-0}))
  fi
  if [[ -n "${ecaa:-}${ecab:-}" ]]; then
    ec_volt_mV=$((16#${ecab:-0}*256 + 16#${ecaa:-0}))
  fi
fi

if [[ -f "$bat" ]]; then
  status=$(grep -E '^status:' "$bat" | kv || true)
  cap=$(grep -E '^capacity:' "$bat" | kv || true)
  pwr=$(grep -E '^power_now:' "$bat" | kv || true)
  volt=$(grep -E '^voltage_now:' "$bat" | kv || true)
fi

# mains online flag if present
if [[ -n "$MAINSTXT" && -f "$MAINSTXT" ]]; then
  mains_online=$(grep -E '^online:' "$MAINSTXT" | kv || true)
fi

# PD (UCSI) sources if present
if (( ${#UCSI_LIST[@]} > 0 )); then
  idx=1
  for f in "${UCSI_LIST[@]}"; do
    # online, input_voltage_limit, input_current_limit
    o=$(grep -E '^online:' "$f" | kv || true)
    ivl=$(grep -E '^input_voltage_limit:' "$f" | kv || true)
    icl=$(grep -E '^input_current_limit:' "$f" | kv || true)
    if (( idx == 1 )); then
      pd1_online="$o"; pd1_ivl_uV="$ivl"; pd1_icl_uA="$icl"
    elif (( idx == 2 )); then
      pd2_online="$o"; pd2_ivl_uV="$ivl"; pd2_icl_uA="$icl"
    fi
    idx=$((idx+1))
  done
fi

# fan level text if present
if [[ -f "$FANINFO" ]]; then
  fan_level=$(grep -E '^level:' "$FANINFO" | tail -n1 | awk -F': ' '{print $2}' 2>/dev/null || true)
fi

# thermal zones: compute max and avg in mC
if [[ -f "$THERMALS" ]]; then
  tz_max_mC=$(awk '{ if (match($0, /([0-9]+) mC$/, a)) { v=a[1]+0; if (v>m) m=v; s+=v; n++ } } END { if(n) printf "%d", m }' "$THERMALS" 2>/dev/null || true)
  tz_avg_mC=$(awk '{ if (match($0, /([0-9]+) mC$/, a)) { v=a[1]+0; s+=v; n++ } } END { if(n) printf "%d", s/n }' "$THERMALS" 2>/dev/null || true)
fi

if (( PRINT_HEADER == 1 )); then
  echo "ts,label,ec2f_hex,ec37_hex,ec7b_hex,ec78_hex,ec79_hex,ec46_hex,ec49_hex,ec21_hex,ec22_hex,ec27_hex,ec39_hex,ec3a_hex,ec_volt_mV,b7,b6,b5,b4,b3,b2,b1,b0,fan_rpm,fan_level,mains_online,pd1_online,pd1_ivl_uV,pd1_icl_uA,pd2_online,pd2_ivl_uV,pd2_icl_uA,power_now_uW,voltage_uV,capacity,thermal_max_mC,thermal_avg_mC,status"
fi

echo "$ts,$LABEL,$ec2f,$ec37,$ec7b,$ec78,$ec79,$ec46,$ec49,$ec21,$ec22,$ec27,$ec39,$ec3a,${ec_volt_mV:-},$b7,$b6,$b5,$b4,$b3,$b2,$b1,$b0,${rpm:-},${fan_level:-},${mains_online:-},${pd1_online:-},${pd1_ivl_uV:-},${pd1_icl_uA:-},${pd2_online:-},${pd2_ivl_uV:-},${pd2_icl_uA:-},${pwr:-},${volt:-},${cap:-},${tz_max_mC:-},${tz_avg_mC:-},${status:-}"
