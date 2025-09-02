#!/usr/bin/env bash
set -euo pipefail

# ac-which.sh — print current AC source (barrel vs USB‑C/PD) and map to Type‑C port

have() { command -v "$1" >/dev/null 2>&1; }
rl() { readlink -f -- "$1" 2>/dev/null || realpath "$1" 2>/dev/null || echo "$1"; }

echo "== power_supply (online only) =="
declare -A PS_DEV
ONLINE_PD=0
MAIN_ON=0; MAIN_NAME=""

for d in /sys/class/power_supply/*; do
  [[ -d "$d" ]] || continue
  n=${d##*/}
  on=$(cat "$d/online" 2>/dev/null || echo "")
  [[ "$on" == "1" ]] || continue
  t=$(cat "$d/type" 2>/dev/null || echo "-")
  v=$(cat "$d/voltage_now" 2>/dev/null || echo "-")
  c=$(cat "$d/current_now" 2>/dev/null || echo "-")
  ivl=$(cat "$d/input_voltage_limit" 2>/dev/null || echo "-")
  icl=$(cat "$d/input_current_limit" 2>/dev/null || echo "-")
  dev=""; [[ -L "$d/device" ]] && dev=$(rl "$d/device") || true
  printf -- "- %s type=%s vnow=%s cnow=%s ivl=%s icl=%s device=%s\n" "$n" "$t" "$v" "$c" "$ivl" "$icl" "${dev:-}"
  # track PD-like supplies
  case "$t" in
    USB*|USB_C|USB_PD) ONLINE_PD=1 ;;
    *) [[ "$n" == ucsi* ]] && ONLINE_PD=1 ;;
  esac
  PS_DEV["$n"]="$dev"
done

# Detect mains
for f in /sys/class/power_supply/*/type; do
  [[ -f "$f" ]] || continue
  if [[ "$(cat "$f")" == "Mains" ]]; then
    d=${f%/type}; MAIN_NAME=${d##*/}; MAIN_ON=$(cat "$d/online" 2>/dev/null || echo 0); break
  fi
done
printf "\nMains: %s online=%s\n" "${MAIN_NAME:-none}" "$MAIN_ON"

echo "\n== typec ports =="
declare -A PORT_DEV
declare -A PORT_FRIENDLY
MAP_FILE="$HOME/.config/ac-ports.map"
if [[ -f "$MAP_FILE" ]]; then
  while IFS='=' read -r k v; do
    [[ -n "${k:-}" ]] || continue
    PORT_FRIENDLY["$k"]="$v"
  done < "$MAP_FILE"
fi
for p in /sys/class/typec/port*; do
  [[ -d "$p" ]] || continue
  bn=${p##*/}
  [[ "$bn" =~ ^port[0-9]+$ ]] || continue
  pr=$(cat "$p/power_role" 2>/dev/null || echo "-")
  dr=$(cat "$p/data_role" 2>/dev/null || echo "-")
  or=$(cat "$p/orientation" 2>/dev/null || echo "-")
  pt=$(cat "$p/port_type" 2>/dev/null || echo "-")
  pd=$(cat "$p/usb_power_delivery" 2>/dev/null || echo "-")
  partner="no"; [[ -d "$p/partner" ]] && partner="yes"
  dev=$(rl "$p/device" 2>/dev/null || true)
  PORT_DEV["$bn"]="$dev"
  fname="${PORT_FRIENDLY[$bn]:-}"
  [[ -n "$fname" ]] && fname=" [$fname]"
  echo "- $bn$fname port_type=$pt power_role=$pr data_role=$dr pd=$pd orient=$or partner=$partner device=$dev"
  if [[ -d "$p/partner" ]]; then
    for k in "$p"/partner/*; do [[ -f "$k" ]] || continue; kk=${k##*/}; val=$(cat "$k" 2>/dev/null || true); echo "  partner.$kk=$val"; done
  fi
done

# Try to correlate an online PD power_supply device path with a Type-C port device path
match_port=""; match_ps=""
if (( MAIN_ON==1 && ONLINE_PD==1 )); then
  # Prefer deterministic UCSI suffix mapping: ucsi-source-psy-...:001 -> port0, :002 -> port1, ...
  for n in "${!PS_DEV[@]}"; do
    if [[ "$n" =~ ^ucsi-source-psy-[^:]+:([0-9]{3})$ ]]; then
      suf="${BASH_REMATCH[1]}"; idx=$((10#${suf} - 1))
      cand="port${idx}"
      if [[ -n "${PORT_DEV[$cand]:-}" ]]; then match_port="$cand"; match_ps="$n"; break; fi
    fi
  done
  # Fallback: correlate by sysfs device path prefix
  if [[ -z "$match_port" ]]; then
    for n in "${!PS_DEV[@]}"; do
      case "$n" in ucsi*|USB*|usb*) ;; *) continue;; esac
      psd=${PS_DEV[$n]}
      [[ -n "$psd" ]] || continue
      for pn in "${!PORT_DEV[@]}"; do
        pdev=${PORT_DEV[$pn]}
        [[ -n "$pdev" ]] || continue
        if [[ "$psd" == "$pdev"* || "$pdev" == "$psd"* ]]; then
          match_port="$pn"; match_ps="$n"; break
        fi
      done
      [[ -n "$match_port" ]] && break
    done
  fi
fi

echo
if [[ "$MAIN_ON" == "1" ]]; then
  if [[ "$ONLINE_PD" == "1" ]]; then
    if [[ -n "$match_port" ]]; then
      fname="${PORT_FRIENDLY[$match_port]:-}"
      [[ -n "$fname" ]] && fname=" [$fname]"
      echo "Summary: AC via USB-C/PD on $match_port$fname (power_supply=$match_ps)"
    else
      echo "Summary: AC via USB-C/PD (port could not be matched; see details above)"
    fi
  else
    echo "Summary: AC via barrel"
  fi
else
  echo "Summary: On battery"
fi
