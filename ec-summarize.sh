#!/usr/bin/env bash
set -euo pipefail
# ec-summarize.sh — produce a compact mapping summary next to a probe CSV
# Usage: ec-summarize.sh <csv>

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <csv>" >&2
  exit 2
fi
CSV="$1"
OUT="${CSV%.csv}.summary.txt"

awk -F',' -v OFS=',' '
function h2d(x){ return (x==""||x=="NA"? "" : strtonum("0x" x)) }
NR==1{
  for(i=1;i<=NF;i++) h[$i]=i
  next
}
{
  rows++
  lbl=$(h["label"]?$(h["label"]):"")
  if(lbl!="") labels[lbl]++
  # collect fields
  mains += ($(h["mains_online"])+0)
  e7b = h2d($(h["ec7b_hex"]))
  if(e7b!=""){ sum_e7b += e7b; cnt_e7b++ }
  # agreement: treat e7b==1 ~ mains_online==1
  mo = ($(h["mains_online"])+0)
  if(e7b!="") { agree += ((e7b>0 && mo==1) || (e7b==0 && mo==0))?1:0; cmp++ }

  # correlations (incremental sums)
  tavg = ($(h["thermal_avg_mC"])+0)
  e78 = h2d($(h["ec78_hex"]))
  e79 = h2d($(h["ec79_hex"]))
  pwr = ($(h["power_now_uW"])+0)
  e27 = h2d($(h["ec27_hex"]))
  e39 = h2d($(h["ec39_hex"]))
  e2f = h2d($(h["ec2f_hex"]))
  stat = (h["status"]?$(h["status"]):"")
  is_dis = (stat=="Discharging"?1:0)

  # helper macro
  add("e78:tavg", e78, tavg)
  add("e79:tavg", e79, tavg)
  add("e27:pwr", e27, pwr)
  add("e39:pwr", e39, pwr)

  # ec2f bit tallies
  if(e2f!=""){
    for(b=0;b<8;b++){ bits[b]+= ((and(e2f, lshift(1,b))>0)?1:0); }
    # store unique hex values
    u[e2f]++
  }

  # remember first few samples per unique e2f
  if(e2f!="" && seen[e2f]<3){ seen[e2f]++; samp[e2f,seen[e2f]]=lbl }

  next
}
function add(name, x, y){ if(x==""||y=="") return; n[name]++; sx[name]+=x; sy[name]+=y; sxx[name]+=x*x; syy[name]+=y*y; sxy[name]+=x*y }
function corr(name,    num,denx,deny){ if(n[name]<2) return "NA"; num = (n[name]*sxy[name]) - (sx[name]*sy[name]); denx = (n[name]*sxx[name]) - (sx[name]*sx[name]); deny = (n[name]*syy[name]) - (sy[name]*sy[name]); if(denx<=0 || deny<=0) return "NA"; return num/sqrt(denx*deny) }
END{
  print "Summary for:", ARGV[1]
  print "rows:", rows
  # labels
  printf "labels:"; c=0; for (k in labels){ printf(" %s(%d)", k, labels[k]); c++ } printf("\n")
  # AC flag agreement
  if(cmp>0){ printf("ec7b vs mains_online agreement: %.1f%% (%d/%d)\n", (agree*100.0)/cmp, agree, cmp) }
  # correlations
  c1=corr("e78:tavg"); c2=corr("e79:tavg"); c3=corr("e27:pwr"); c4=corr("e39:pwr");
  printf("corr e78~thermal_avg: %s\n", (c1=="NA"?"NA":sprintf("%.4f",c1)))
  printf("corr e79~thermal_avg: %s\n", (c2=="NA"?"NA":sprintf("%.4f",c2)))
  printf("corr e27~power_now:   %s\n", (c3=="NA"?"NA":sprintf("%.4f",c3)))
  printf("corr e39~power_now:   %s\n", (c4=="NA"?"NA":sprintf("%.4f",c4)))
  # ec2f unique values
  printf("ec2f unique hex values: ")
  first=1
  for (k in u){ if(!first) printf(", "); printf("0x%x", k); first=0 }
  printf("\n")
  # sample labels per unique ec2f
  for (k in u){ printf("  0x%x samples:", k); for(i=1;i<=seen[k];i++){ printf(" %s", samp[k,i]) } printf("\n") }
}
' "$CSV" > "$OUT"

printf "%s\n" "$OUT"
