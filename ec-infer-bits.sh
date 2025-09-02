#!/usr/bin/env bash
set -euo pipefail

# ec-infer-bits.sh — infer candidate bit roles from charge-probe CSV
# Usage: ec-infer-bits.sh <charge-probe.csv>

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <charge-probe.csv>" >&2
  exit 2
fi

CSV="$1"
[[ -f "$CSV" ]] || { echo "Missing $CSV" >&2; exit 1; }

header=$(head -n1 "$CSV")
echo "From: $CSV"
echo "Columns: $header" | sed 's/,/, /g'

echo
echo "By label: majority bit patterns for EC[0x2F] (b7..b0) and ranges for power_now:" 

awk -F, 'NR>1{lab=$2; v=$3; b7=$4;b6=$5;b5=$6;b4=$7;b3=$8;b2=$9;b1=$10;b0=$11; p=$13; 
  c[lab]++; s7[lab]+=b7; s6[lab]+=b6; s5[lab]+=b5; s4[lab]+=b4; s3[lab]+=b3; s2[lab]+=b2; s1[lab]+=b1; s0[lab]+=b0;
  if(!(lab in pmin) || p<pmin[lab]) pmin[lab]=p; if(!(lab in pmax) || p>pmax[lab]) pmax[lab]=p }
END{ for(l in c){
  printf("- %s: b7..b0 majority = %d%d%d%d%d%d%d%d, power_now=[%d..%d] uW\n", l,
    (s7[l]>=c[l]/2),(s6[l]>=c[l]/2),(s5[l]>=c[l]/2),(s4[l]>=c[l]/2),(s3[l]>=c[l]/2),(s2[l]>=c[l]/2),(s1[l]>=c[l]/2),(s0[l]>=c[l]/2), pmin[l], pmax[l]);
}}' "$CSV" | sort

echo
echo "Heurystyki (kandydaty):"
echo "- b0 ≈ przepływ ≠ 0 (1 gdy power_now>0 przy ładowaniu lub force)"
echo "- b2 ≈ ścieżka ładowarki/EC aktywna"
echo "- b1 ≈ stan przejściowy (zapala się incydentalnie)"
