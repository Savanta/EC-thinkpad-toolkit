#!/usr/bin/env bash
set -euo pipefail
# ec-delta.sh — add delta columns for selected EC bytes to an existing probe CSV
# Usage: ec-delta.sh <in.csv> > out.csv

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <in.csv>" >&2
  exit 2
fi
CSV="$1"

awk -F',' '
function h2d(x){ return (x==""||x=="NA"? "" : strtonum("0x" x)) }
NR==1{
  for(i=1;i<=NF;i++) h[$i]=i
  # print header + new columns
  OFS=","; print $0, "ec27_dec","ec39_dec","d_ec27","d_ec39","flip_ec7b","flip_ec21","flip_ec22"
  next
}
{
  # current values
  e27=h2d($(h["ec27_hex"])); e39=h2d($(h["ec39_hex"])); e7b=h2d($(h["ec7b_hex"])); e21=h2d($(h["ec21_hex"])); e22=h2d($(h["ec22_hex"]))
  # deltas vs previous row (global order)
  d27=(NR>2 && p27!="" && e27!=""? e27-p27 : "")
  d39=(NR>2 && p39!="" && e39!=""? e39-p39 : "")
  f7b=(NR>2 && p7b!="" && e7b!=""? (e7b!=p7b?1:0) : "")
  f21=(NR>2 && p21!="" && e21!=""? (e21!=p21?1:0) : "")
  f22=(NR>2 && p22!="" && e22!=""? (e22!=p22?1:0) : "")
  OFS=","; print $0, (e27==""?"":e27), (e39==""?"":e39), d27, d39, f7b, f21, f22
  p27=e27; p39=e39; p7b=e7b; p21=e21; p22=e22
}
' "$CSV"
