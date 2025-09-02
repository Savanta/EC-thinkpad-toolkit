#!/usr/bin/env bash
set -euo pipefail

# ec-variance.sh — find varying EC byte offsets across multiple dumps
# Usage: ec-variance.sh <dump_dir_or_list> [more dump_dir_or_list...]
# Accepts: dump directories or files containing lists of dump directories (one per line)

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <dump_dir_or_list> [...]" >&2
  exit 2
fi

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

collect() {
  local arg="$1"
  if [[ -d "$arg" ]]; then
    echo "$arg"
  elif [[ -f "$arg" ]]; then
    cat "$arg" | sed 's/\r$//' | grep -E '^/' || true
  fi
}

rows=()
for a in "$@"; do
  while read -r d; do
    [[ -d "$d" ]] || continue
    rows+=("$d")
  done < <(collect "$a")
done

if [[ ${#rows[@]} -eq 0 ]]; then
  echo "No dump directories found" >&2
  exit 1
fi

OUTCSV="$TMPDIR/all_bytes.csv"
HEADER_WRITTEN=0
for d in "${rows[@]}"; do
  lbl=$(basename "$d")
  if (( HEADER_WRITTEN == 0 )); then
    "$HOME/.config/ec-offset-csv.sh" "$d" "$lbl" 256 > "$OUTCSV"
    HEADER_WRITTEN=1
  else
    "$HOME/.config/ec-offset-csv.sh" "$d" "$lbl" 256 | tail -n +2 >> "$OUTCSV"
  fi
done

echo "Input rows: ${#rows[@]}"

# Compute variance per column and print offsets with >1 unique value
awk -F, 'NR==1{for(i=2;i<=NF;i++) hdr[i]=$i; next}
{
  lab=$1; labs[NR]=lab; for(i=2;i<=NF;i++){ col=i; val=$i; seen[col][val]=1; vals[lab,col]=val; }
}
END{
  for(i=2;i<=length(hdr)+1;i++){
    n=0; for(v in seen[i]) n++;
    if(n>1){
      off=hdr[i];
      printf("%s varies across dumps (unique=%d)\n", off,n);
      c=0; for(r in vals){ } # noop to appease awk
    }
  }
  print "\nSample per-label values for first 20 varying offsets:";
  shown=0;
  for(i=2;i<=length(hdr)+1;i++){
    n=0; for(v in seen[i]) n++;
    if(n>1){
      off=hdr[i]; printf("\n[%s]\n", off);
      for(r=2;r<=NR;r++){
        lab=labs[r]; if(lab!=""){ printf("  %s: %s\n", lab, vals[lab,i]); }
      }
      shown++;
      if(shown>=20) break;
    }
  }
}' "$OUTCSV"
