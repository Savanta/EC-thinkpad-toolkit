#!/usr/bin/env bash
set -euo pipefail

# ec-offset-csv.sh — dump first N EC bytes (from ec_ec0_io.hex) to one CSV row
# Usage: ec-offset-csv.sh <dump_dir> <label> [N]

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <dump_dir> <label> [N]" >&2
  exit 2
fi

D="$1"; shift
LABEL="$1"; shift
N=${1:-256}

io="$D/ec_ec0_io.hex"
[[ -f "$io" ]] || { echo "ec_ec0_io.hex not found in $D" >&2; exit 1; }

# flatten to byte-per-line
mapfile -t bytes < <(tr -s ' ' '\n' < "$io" | grep -E '^[0-9a-f]{2}$')

# header
printf 'label'
for ((i=0; i<N; i++)); do printf ',b%02x' "$i"; done
printf '\n'

# row
printf '%s' "$LABEL"
for ((i=0; i<N; i++)); do v="${bytes[$i]:-00}"; printf ',%s' "$v"; done
printf '\n'
