#!/usr/bin/env python3
"""
ec-merge-masks.py — merge individual mask JSONs into one consolidated file.

Reads known per-feature mask files from ~/.config and writes ~/.config/ec-analysis/ec-masks.json
if any inputs exist. Missing files are skipped.

Usage: just run it; optional --out to change output path.
"""
from __future__ import annotations
import argparse
import json
import os
from pathlib import Path

DEFAULTS = {
    "source": str(Path.home() / ".config/ec-analysis/ec-masks_source.json"),
    "port": str(Path.home() / ".config/ec-analysis/ec-masks_ports.json"),
    "load": str(Path.home() / ".config/ec-analysis/ec-masks_load.json"),
    "fan": str(Path.home() / ".config/ec-analysis/ec-masks_fan.json"),
    "charge": str(Path.home() / ".config/ec-analysis/ec-masks_charge.json"),
    "rapid": str(Path.home() / ".config/ec-analysis/ec-masks_rapid.json"),
}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(Path.home() / ".config/ec-analysis/ec-masks.json"), help="Output merged masks path")
    ap.add_argument("--verbose", action="store_true", help="Verbose logging")
    args = ap.parse_args()

    merged: dict[str, dict] = {}
    for key, path in DEFAULTS.items():
        try:
            if os.path.exists(path):
                if args.verbose:
                    print(f"[merge] reading {key} from {path}")
                with open(path) as f:
                    data = json.load(f)
                # If the file contains keys for this feature (e.g., rapid and rapid_stable), keep the whole dict under the feature key
                if isinstance(data, dict):
                    if key in data or any(k == key or k.startswith(key + "_") for k in data.keys()):
                        merged[key] = data
                    else:
                        merged[key] = data
                else:
                    merged[key] = data
        except Exception as e:
            # Skip malformed files
            if args.verbose:
                print(f"[merge] skip {path}: {e}")
            continue

    if not merged:
        print("No input mask files found; nothing to merge.")
        return 1

    out_path = args.out
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path, "w") as f:
        json.dump(merged, f, indent=2, sort_keys=True)
    print(f"Wrote merged masks -> {out_path}")
    if args.verbose:
        print(f"[merge] keys: {sorted(merged.keys())}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
