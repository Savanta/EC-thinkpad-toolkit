#!/usr/bin/env bash
set -euo pipefail
# ec-correlate.sh — compute simple Pearson correlations between EC hex fields and telemetry
# Usage: ec-correlate.sh <csv>

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <csv>" >&2
  exit 2
fi
CSV="$1"

awk -F',' '
function h2d(x){ if(x==""||x=="NA") return ""; return strtonum("0x" x) }
function add(name, x, y){ if(x==""||y=="") return; n[name]++; sx[name]+=x; sy[name]+=y; sxx[name]+=x*x; syy[name]+=y*y; sxy[name]+=x*y }
function corr(name,    num,denx,deny){ if(n[name]<2) return "NA"; num = (n[name]*sxy[name]) - (sx[name]*sy[name]); denx = (n[name]*sxx[name]) - (sx[name]*sx[name]); deny = (n[name]*syy[name]) - (sy[name]*sy[name]); if(denx<=0 || deny<=0) return "NA"; return num/sqrt(denx*deny) }
function add_mae(name, x, y){ if(x==""||y=="") return; nm[name]++; mae[name]+= (x>y? x-y : y-x) }
NR==1{
  for(i=1;i<=NF;i++) idx[$i]=i
  next
}
{
  rpm = ($0==""?"":$(idx["fan_rpm"]))+0
  tmax = $(idx["thermal_max_mC"])+0
  tavg = $(idx["thermal_avg_mC"])+0
  mains = $(idx["mains_online"])+0
  pwr = $(idx["power_now_uW"])+0
  e2f=h2d($(idx["ec2f_hex"]))
  e7b=h2d($(idx["ec7b_hex"]))
  e78=h2d($(idx["ec78_hex"]))
  e79=h2d($(idx["ec79_hex"]))
  e46=h2d($(idx["ec46_hex"]))
  e49=h2d($(idx["ec49_hex"]))
  e21=h2d($(idx["ec21_hex"]))
  e22=h2d($(idx["ec22_hex"]))
  e27=h2d($(idx["ec27_hex"]))
  e39=h2d($(idx["ec39_hex"]))
  e3a=h2d($(idx["ec3a_hex"]))
  ecvm=$(idx["ec_volt_mV"])+0
  voltu=$(idx["voltage_uV"])+0
  voltm=(voltu>0? voltu/1000.0 : "")
  add("ec2f:rpm", e2f, rpm)
  add("ec2f:tmax", e2f, tmax)
  add("ec2f:tavg", e2f, tavg)
  add("ec2f:mains", e2f, mains)
  add("ec2f:pwr", e2f, pwr)
  for (k in idx) {}
  add("ec78:tmax", e78, tmax)
  add("ec79:tmax", e79, tmax)
  add("ec78:tavg", e78, tavg)
  add("ec79:tavg", e79, tavg)
  add("ec46:rpm", e46, rpm)
  add("ec49:rpm", e49, rpm)
  add("ec7b:mains", e7b, mains)
  add("ec21:mains", e21, mains)
  add("ec22:mains", e22, mains)
  add("ec27:pwr", e27, pwr)
  add("ec39:pwr", e39, pwr)
  add("ec3a:pwr", e3a, pwr)
  add("ecvm:voltm", ecvm, voltm)
  add_mae("ecvm_mae", ecvm, voltm)

  # ec2f bits vs boolean states
  b0=$(idx["b0"]?$(idx["b0"]):"")
  b1=$(idx["b1"]?$(idx["b1"]):"")
  b2=$(idx["b2"]?$(idx["b2"]):"")
  b3=$(idx["b3"]?$(idx["b3"]):"")
  b4=$(idx["b4"]?$(idx["b4"]):"")
  b5=$(idx["b5"]?$(idx["b5"]):"")
  b6=$(idx["b6"]?$(idx["b6"]):"")
  b7=$(idx["b7"]?$(idx["b7"]):"")
  # normalize blanks
  if(b0=="") b0=0; if(b1=="") b1=0; if(b2=="") b2=0; if(b3=="") b3=0; if(b4=="") b4=0; if(b5=="") b5=0; if(b6=="") b6=0; if(b7=="") b7=0;
  # boolean states from status
  stat=$(idx["status"]?$(idx["status"]):"")
  is_dis=(stat=="Discharging"?1:0)
  is_chg=(stat=="Charging"?1:0)
  add("b0:mains", b0, mains); add("b1:mains", b1, mains); add("b2:mains", b2, mains); add("b3:mains", b3, mains)
  add("b4:mains", b4, mains); add("b5:mains", b5, mains); add("b6:mains", b6, mains); add("b7:mains", b7, mains)
  add("b0:dis", b0, is_dis); add("b1:dis", b1, is_dis); add("b2:dis", b2, is_dis); add("b3:dis", b3, is_dis)
  add("b4:dis", b4, is_dis); add("b5:dis", b5, is_dis); add("b6:dis", b6, is_dis); add("b7:dis", b7, is_dis)
}
END{
  printf("pair,pearson_r\n")
  keys[1]="ec78:tmax"; keys[2]="ec79:tmax"; keys[3]="ec78:tavg"; keys[4]="ec79:tavg";
  keys[5]="ec49:rpm"; keys[6]="ec46:rpm"; keys[7]="ec7b:mains"; keys[8]="ec21:mains"; keys[9]="ec22:mains"; keys[10]="ec27:pwr"; keys[11]="ec39:pwr"; keys[12]="ec3a:pwr"; keys[13]="ec2f:tmax"; keys[14]="ec2f:pwr";
  for(i=1;i<=14;i++){ k=keys[i]; if(n[k]>0){ c=corr(k); if(c=="NA") printf("%s,NA\n", k); else printf("%s,%.4f\n", k, c) } }
  if(n["ecvm:voltm"]>0){ c=corr("ecvm:voltm"); if(c=="NA") printf("%s,NA\n", "ec_volt_mV:voltage_mV"); else printf("%s,%.4f\n", "ec_volt_mV:voltage_mV", c) }
  if(nm["ecvm_mae"]>0){ printf("%s,%.1f\n", "ec_volt_mV:mean_abs_error_mV", mae["ecvm_mae"]/nm["ecvm_mae"]) }
  # bit correlations summary
  bits[1]="b0"; bits[2]="b1"; bits[3]="b2"; bits[4]="b3"; bits[5]="b4"; bits[6]="b5"; bits[7]="b6"; bits[8]="b7";
  for(i=1;i<=8;i++){ b=bits[i]; km=b ":mains"; kd=b ":dis"; if(n[km]>0){ c=corr(km); if(c=="NA") printf("%s,NA\n", km); else printf("%s,%.4f\n", km, c) } if(n[kd]>0){ c2=corr(kd); if(c2=="NA") printf("%s,NA\n", kd); else printf("%s,%.4f\n", kd, c2) } }
}
' "$CSV"
