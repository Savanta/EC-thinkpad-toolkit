#!/usr/bin/env python3
"""
ec-analyze.py — analyze scenario CSVs and surface candidate EC offsets/bits

Inputs: a CSV produced by ec-scenarios.sh + ec-extract.sh
Assumptions:
  - There is a column named 'label' containing tags like: ac-1, bat-2, ac-usbc-1,
    ac-barrel-2, ac-port0-1, ac-port1-2, auto-1, inhibit-2, force-3.
  - EC byte columns are numeric (hex like 0x1a or decimal). Non-numeric columns
    are ignored automatically.

What it reports:
  - For AC present: bits whose 0/1 frequency differs most between ac* and bat*.
  - For source (USBC vs BARREL): bits differing between ac-usbc* and ac-barrel*.
  - For port index: bits differing between ac-port0* and ac-port1*.
    - For charge modes: bits differing across auto/inhibit/force (pairwise).
    - For fan levels: bits/values correlating with fan-0/3/5/7 vs fan-auto.

Usage:
    ec-analyze.py <csv> [--top N] [--only ac|source|port|charge|load|fan] [--summary] [--min-delta 0.75] [--emit-masks PATH]

Tip: Run it directly on the CSV you just produced, it will auto-detect which
label groups are present and only run available analyses if --only is omitted.
"""

from __future__ import annotations

import argparse
import csv
import math
import os
import re
import sys
from collections import defaultdict, Counter
from typing import Dict, List, Tuple
import random


def is_ec_field(name: str) -> bool:
    n = name.lower()
    return n.startswith("ec") or n.startswith("d_ec")


def parse_num(s: str) -> int | None:
    if s is None:
        return None
    t = s.strip()
    if t == "":
        return None
    try:
        if t.lower().startswith("0x"):
            return int(t, 16)
        return int(float(t))  # tolerate decimals in sysfs-derived fields
    except Exception:
        return None


def load_csv(path: str) -> Tuple[List[Dict[str, str]], List[str]]:
    with open(path, newline="") as f:
        r = csv.DictReader(f)
        rows = list(r)
        headers = list(r.fieldnames or [])
    return rows, headers


def detect_label_col(headers: List[str]) -> str:
    for c in ("label", "tag", "state"):
        if c in headers:
            return c
    # Fallback: first column
    return headers[0] if headers else "label"


def detect_numeric_cols(rows: List[Dict[str, str]], headers: List[str], exclude: List[str]) -> List[str]:
    cols: List[str] = []
    for h in headers:
        if h in exclude:
            continue
        # Require that at least half of rows have a parseable integer
        total = len(rows)
        if total == 0:
            continue
        ok = 0
        for row in rows:
            v = parse_num(row.get(h, ""))
            if v is not None:
                ok += 1
        if ok >= max(1, total // 2):
            cols.append(h)
    return cols


def group_rows(rows: List[Dict[str, str]], label_col: str) -> Dict[str, List[Dict[str, str]]]:
    g: Dict[str, List[Dict[str, str]]] = defaultdict(list)
    for row in rows:
        label = (row.get(label_col) or "").strip().lower()
        g[label].append(row)
    return g


def select_groups(groups: Dict[str, List[Dict[str, str]]], prefix: str) -> List[str]:
    return sorted([k for k in groups.keys() if k.startswith(prefix)])


def bit_freq(rows: List[Dict[str, str]], col: str) -> List[float]:
    # Return fraction of ones for bits 0..7 in the column over the provided rows
    n = 0
    ones = [0] * 8
    for row in rows:
        v = parse_num(row.get(col, ""))
        if v is None:
            continue
        n += 1
        b = v & 0xFF
        for i in range(8):
            if (b >> i) & 1:
                ones[i] += 1
    if n == 0:
        return [0.0] * 8
    return [o / n for o in ones]


def mean_val(rows: List[Dict[str, str]], col: str) -> float:
    # For EC byte columns, average the low byte; for sysfs/native fields, use full value
    vals: List[int] = []
    for row in rows:
        v = parse_num(row.get(col, ""))
        if v is None:
            continue
        if is_ec_field(col):
            vals.append(v & 0xFF)
        else:
            vals.append(v)
    if not vals:
        return float("nan")
    return sum(vals) / len(vals)


def score_bits(group_a: List[Dict[str, str]], group_b: List[Dict[str, str]], cols: List[str]) -> List[Tuple[str, int, float, float, float]]:
    # Returns list of (col, bit, pA, pB, delta) sorted by |delta| desc
    out: List[Tuple[str, int, float, float, float]] = []
    for col in cols:
        # Only consider EC fields for bit frequency to avoid noisy sysfs columns
        if not is_ec_field(col):
            continue
        fa = bit_freq(group_a, col)
        fb = bit_freq(group_b, col)
        for i in range(8):
            da = fa[i]
            db = fb[i]
            out.append((col, i, da, db, da - db))
    out.sort(key=lambda x: abs(x[4]), reverse=True)
    return out


def score_means(group_a: List[Dict[str, str]], group_b: List[Dict[str, str]], cols: List[str]) -> List[Tuple[str, float, float, float]]:
    # Returns list of (col, meanA, meanB, delta) sorted by |delta| desc
    out: List[Tuple[str, float, float, float]] = []
    for col in cols:
        ma = mean_val(group_a, col)
        mb = mean_val(group_b, col)
        if math.isnan(ma) or math.isnan(mb):
            continue
        out.append((col, ma, mb, ma - mb))
    out.sort(key=lambda x: abs(x[3]), reverse=True)
    return out


def quantile(values: List[float], q: float) -> float:
    if not values:
        return float("nan")
    vs = sorted(values)
    q = min(max(q, 0.0), 1.0)
    pos = (len(vs) - 1) * q
    lo = int(math.floor(pos))
    hi = int(math.ceil(pos))
    if lo == hi:
        return vs[lo]
    return vs[lo] + (vs[hi] - vs[lo]) * (pos - lo)


def get_bit_value(v: int, bit: int) -> int:
    if v is None:
        return 0
    return (int(v) >> int(bit)) & 1


def parse_mask_spec(spec: str) -> List[Tuple[str, int]]:
    out: List[Tuple[str, int]] = []
    parts = [s.strip() for s in (spec or "").split(",") if s.strip()]
    for p in parts:
        if ":" not in p:
            continue
        col, b = p.split(":", 1)
        try:
            out.append((col.strip(), int(b.strip())))
        except Exception:
            pass
    return out


def eval_rapid_mask(rows: List[Dict[str, str]], label_col: str, headers: List[str], args: argparse.Namespace) -> None:
    # Build ground truth from rapid_col + rapid_quantile, restricted by optional label prefix
    rapid_col = args.rapid_col or detect_rapid_col(headers) or "power_now_uW"
    # Optional filters: require mains_online==1 and/or any pd*_online==1
    pd_cols = [h for h in headers if re.match(r"^pd\d+_online$", h)]
    data_rows: List[Dict[str, str]] = []
    for r in rows:
        lab = (r.get(label_col) or "").strip().lower()
        if args.rapid_label_prefix and not lab.startswith(args.rapid_label_prefix.strip().lower()):
            continue
        if getattr(args, "rapid_require_ac", False):
            mo = (r.get("mains_online") or "0").strip()
            try:
                if int(float(mo)) != 1:
                    continue
            except Exception:
                continue
        if getattr(args, "rapid_require_pd", False) and pd_cols:
            any_pd = False
            for c in pd_cols:
                try:
                    if int(float((r.get(c) or "0").strip())) == 1:
                        any_pd = True
                        break
                except Exception:
                    pass
            if not any_pd:
                continue
        v = parse_num(r.get(rapid_col, ""))
        if v is None:
            continue
        data_rows.append(r)
    vals = [float(parse_num(r.get(rapid_col, "")) or 0) for r in data_rows]
    if not vals:
        print("[rapid-validate] no values for rapid column; skip")
        return
    thr = quantile(vals, args.rapid_quantile)
    y_true = [1 if float(parse_num(r.get(rapid_col, "") or 0)) >= thr else 0 for r in data_rows]

    specs = parse_mask_spec(args.rapid_validate_mask or "")
    if not specs:
        print("[rapid-validate] no valid mask spec provided")
        return
    # For now evaluate only the first spec for directional metrics
    col, bit = specs[0]
    # Collect bit values (LSB orientation)
    x = []
    for r in data_rows:
        v = parse_num(r.get(col, ""))
        if v is None:
            x.append(None)
        else:
            # Limit to low byte for EC fields
            v = (v & 0xFF) if is_ec_field(col) else v
            x.append(get_bit_value(v, bit))

    # Filter to indices where bit is known
    idx = [i for i, v in enumerate(x) if v is not None]
    if not idx:
        print(f"[rapid-validate] no samples with bit for {col}:{bit}")
        return
    y = [y_true[i] for i in idx]
    xb = [x[i] for i in idx]

    def metrics(pred: List[int], truth: List[int]) -> Tuple[float, float, float, Tuple[int,int,int,int]]:
        tp = sum(1 for p,t in zip(pred, truth) if p==1 and t==1)
        tn = sum(1 for p,t in zip(pred, truth) if p==0 and t==0)
        fp = sum(1 for p,t in zip(pred, truth) if p==1 and t==0)
        fn = sum(1 for p,t in zip(pred, truth) if p==0 and t==1)
        acc = (tp+tn)/max(1,(tp+tn+fp+fn))
        prec = tp/max(1,(tp+fp))
        rec = tp/max(1,(tp+fn))
        return acc, prec, rec, (tp, fp, fn, tn)

    # Try both orientations: bit==1 => rapid, or inverted
    acc1, p1, r1, c1 = metrics(xb, y)
    inv = [1-b for b in xb]
    acc2, p2, r2, c2 = metrics(inv, y)
    if acc2 > acc1:
        orient = "bit==0 => rapid"
        acc, pr, rc, conf = acc2, p2, r2, c2
    else:
        orient = "bit==1 => rapid"
        acc, pr, rc, conf = acc1, p1, r1, c1
    tp, fp, fn, tn = conf
    print(f"\n-- Rapid mask validation: {col}[{bit}] --")
    print(f"orientation: {orient}")
    print(f"samples: {len(y)}  accuracy: {acc:.3f}  precision: {pr:.3f}  recall: {rc:.3f}")
    print(f"confusion: TP={tp} FP={fp} FN={fn} TN={tn}")


def detect_rapid_col(headers: List[str]) -> str | None:
    candidates = [
        "current_now_uA",
        "charge_current_max_uA",
        "charge_full_design_uAh",
        "power_now_uW",
    ]
    for c in candidates:
        if c in headers:
            return c
    return None


def run_rapid(rows: List[Dict[str, str]], groups: Dict[str, List[Dict[str, str]]], cols: List[str], headers: List[str], label_col: str, args: argparse.Namespace, accum: Dict[str, Dict[str, int]]):
    # Split samples into two buckets by a high quantile of a power/current column.
    rapid_col = args.rapid_col or detect_rapid_col(headers) or "power_now_uW"
    if args.verbose:
        print(f"[rapid] using column: {rapid_col} (quantile={args.rapid_quantile:.2f})")

    # Optionally restrict to labels starting with a prefix (e.g., 'auto' to avoid confounding with force/inhibit)
    if args.rapid_label_prefix:
        pref = args.rapid_label_prefix.strip().lower()
        filtered: List[Dict[str, str]] = []
        for r in rows:
            lab = (r.get(label_col) or "").strip().lower()
            if lab.startswith(pref):
                filtered.append(r)
        if args.verbose:
            print(f"[rapid] label prefix filter: '{pref}' -> kept {len(filtered)}/{len(rows)} rows")
        rows = filtered

    # Optional filters: require mains_online==1 and/or any pd*_online==1
    pd_cols = [h for h in headers if re.match(r"^pd\d+_online$", h)]
    if getattr(args, "rapid_require_ac", False) or getattr(args, "rapid_require_pd", False):
        filtered2: List[Dict[str, str]] = []
        for r in rows:
            if getattr(args, "rapid_require_ac", False):
                mo = (r.get("mains_online") or "0").strip()
                try:
                    if int(float(mo)) != 1:
                        continue
                except Exception:
                    continue
            if getattr(args, "rapid_require_pd", False) and pd_cols:
                any_pd = False
                for c in pd_cols:
                    try:
                        if int(float((r.get(c) or "0").strip())) == 1:
                            any_pd = True
                            break
                    except Exception:
                        pass
                if not any_pd:
                    continue
            filtered2.append(r)
        if args.verbose:
            print(f"[rapid] ac/pd filter -> kept {len(filtered2)}/{len(rows)} rows")
        rows = filtered2

    vals: List[float] = []
    for r in rows:
        v = parse_num(r.get(rapid_col, ""))
        if v is not None:
            vals.append(float(v))
    if not vals:
        if args.verbose:
            print("[rapid] no numeric values for rapid column; skipping")
        return False

    thr = quantile(vals, args.rapid_quantile)
    if args.verbose:
        print(f"[rapid] threshold value: {thr}")

    rapid_rows: List[Dict[str, str]] = []
    slow_rows: List[Dict[str, str]] = []
    for r in rows:
        v = parse_num(r.get(rapid_col, ""))
        if v is None:
            continue
        if float(v) >= thr:
            rapid_rows.append(r)
        else:
            slow_rows.append(r)

    # Require at least a small number of samples in each group
    if len(rapid_rows) < 3 or len(slow_rows) < 3:
        if args.verbose:
            print(f"[rapid] insufficient groups: rapid={len(rapid_rows)} slow={len(slow_rows)}")
        return False

    scored = score_bits(rapid_rows, slow_rows, cols)
    print_top_bits("Rapid charge (rapid vs slow)", scored, args.top)
    if args.summary:
        summarize_bit_candidates("Rapid charge", scored, args.min_delta)
        accum["rapid"] = masks_from_scored(scored, args.min_delta)
    print_top_means("Rapid charge (means)", score_means(rapid_rows, slow_rows, cols), args.top)

    # Optional bootstrap stability check for rapid candidates
    if getattr(args, "rapid_bootstrap", 0) and args.rapid_bootstrap > 0:
        iters = int(args.rapid_bootstrap)
        keep_frac = 0.7
        counts: Dict[Tuple[str, int], int] = defaultdict(int)
        # Pre-filter rows with numeric rapid_col
        usable = [r for r in rows if parse_num(r.get(rapid_col, "")) is not None]
        if len(usable) < 6:
            if args.verbose:
                print("[rapid] bootstrap skipped: not enough usable rows")
        else:
            rng = random.Random(42)
            for it in range(iters):
                sample_n = max(6, int(len(usable) * keep_frac))
                sample_rows = [rng.choice(usable) for _ in range(sample_n)]
                # compute threshold on the sample
                vals = [float(parse_num(r.get(rapid_col, "")) or 0) for r in sample_rows]
                thr_i = quantile(vals, args.rapid_quantile)
                r_fast: List[Dict[str, str]] = []
                r_slow: List[Dict[str, str]] = []
                for r in sample_rows:
                    v = parse_num(r.get(rapid_col, ""))
                    if v is None:
                        continue
                    if float(v) >= thr_i:
                        r_fast.append(r)
                    else:
                        r_slow.append(r)
                if len(r_fast) < 3 or len(r_slow) < 3:
                    continue
                scored_i = score_bits(r_fast, r_slow, cols)
                for col, bit, pa, pb, d in scored_i:
                    if abs(d) >= args.min_delta:
                        counts[(col, bit)] += 1
            if counts:
                # Summarize stability
                print("\n-- Rapid candidates stability (bootstrap) --")
                total = iters
                items = sorted(counts.items(), key=lambda kv: kv[1], reverse=True)
                for (col, bit), cnt in items[:args.top]:
                    print(f"{col}[{bit}]: {cnt}/{total}")
                # Emit stable-only mask if summary requested
                if args.summary:
                    stable: Dict[str, List[int]] = defaultdict(list)
                    # require >=60% of iterations
                    thr_cnt = max(1, int(0.6 * total))
                    for (col, bit), cnt in items:
                        if cnt >= thr_cnt:
                            stable[col].append(bit)
                    if stable:
                        accum["rapid_stable"] = {c: bit_list_to_mask(sorted(set(bs))) for c, bs in stable.items()}
                        if args.verbose:
                            print(f"[rapid] stable candidates (>=60% of {total}): {sorted(stable.keys())}")
    return True


def print_top_bits(title: str, scored: List[Tuple[str, int, float, float, float]], top: int):
    print(f"\n== {title} (top {top}) ==")
    print("col,bit,p(groupA),p(groupB),delta")
    for i, (col, bit, pa, pb, d) in enumerate(scored[:top], 1):
        print(f"{col},{bit},{pa:.3f},{pb:.3f},{d:+.3f}")


def print_top_means(title: str, scored: List[Tuple[str, float, float, float]], top: int):
    print(f"\n== {title} (top {top}) ==")
    print("col,mean(groupA),mean(groupB),delta")
    for i, (col, ma, mb, d) in enumerate(scored[:top], 1):
        print(f"{col},{ma:.3f},{mb:.3f},{d:+.3f}")


def summarize_bit_candidates(title: str, scored: List[Tuple[str, int, float, float, float]], min_delta: float) -> None:
    # Aggregate by column, keep bits whose |delta| >= min_delta
    by_col: Dict[str, List[int]] = defaultdict(list)
    for col, bit, pa, pb, d in scored:
        if abs(d) >= min_delta:
            by_col[col].append(bit)
    if not by_col:
        return
    print(f"\n-- Candidates: {title} (|delta| >= {min_delta}) --")
    for col in sorted(by_col.keys()):
        bits = ",".join(str(b) for b in sorted(set(by_col[col])))
        print(f"{col}: bits [{bits}]")


def bit_list_to_mask(bits: List[int]) -> int:
    m = 0
    for b in bits:
        if 0 <= b <= 7:
            m |= (1 << b)
    return m


def masks_from_scored(scored: List[Tuple[str, int, float, float, float]], min_delta: float) -> Dict[str, int]:
    by_col: Dict[str, List[int]] = defaultdict(list)
    for col, bit, pa, pb, d in scored:
        if abs(d) >= min_delta:
            by_col[col].append(bit)
    masks: Dict[str, int] = {}
    for col, bits in by_col.items():
        masks[col] = bit_list_to_mask(sorted(set(bits)))
    return masks


def run_ac_present(groups: Dict[str, List[Dict[str, str]]], cols: List[str], top: int, summary: bool, min_delta: float, accum: Dict[str, Dict[str, int]]):
    ac = []
    bat = []
    for k, v in groups.items():
        if k.startswith("ac"):
            ac += v
        if k.startswith("bat"):
            bat += v
    if not ac or not bat:
        return False
    scored = score_bits(ac, bat, cols)
    print_top_bits("AC present (ac* vs bat*)", scored, top)
    if summary:
        summarize_bit_candidates("AC present", scored, min_delta)
        accum["ac"] = masks_from_scored(scored, min_delta)
    print_top_means("AC present (mean values)", score_means(ac, bat, cols), top)
    return True


def run_source(groups: Dict[str, List[Dict[str, str]]], cols: List[str], top: int, summary: bool, min_delta: float, accum: Dict[str, Dict[str, int]]):
    usbc = []
    barrel = []
    for k, v in groups.items():
        if k.startswith("ac-usbc"):
            usbc += v
        if k.startswith("ac-barrel"):
            barrel += v
    if not usbc or not barrel:
        return False
    scored = score_bits(usbc, barrel, cols)
    print_top_bits("Source (ac-usbc vs ac-barrel)", scored, top)
    if summary:
        summarize_bit_candidates("Source (USBC vs BARREL)", scored, min_delta)
        accum["source"] = masks_from_scored(scored, min_delta)
    print_top_means("Source (mean values)", score_means(usbc, barrel, cols), top)
    return True


def run_port(groups: Dict[str, List[Dict[str, str]]], cols: List[str], top: int, summary: bool, min_delta: float, accum: Dict[str, Dict[str, int]]):
    # Accept a variety of suffixes: ac-port0/1, ac-portport0/1, ac-porttb3/usbc, left/right
    p0 = []
    p1 = []
    for k, v in groups.items():
        if not k.startswith("ac-port"):
            continue
        suf = k[len("ac-port"):]
        if suf.startswith("port"):
            suf = suf[4:]
        # Normalize common alternatives
        ks = suf.strip().lower()
        # Drop trailing sample suffix like '-1' or '_2'
        if '-' in ks:
            ks = ks.split('-', 1)[0]
        if '_' in ks:
            ks = ks.split('_', 1)[0]
        if ks in ("0", "tb3", "left", "l"):
            p0 += v
        elif ks in ("1", "usbc", "right", "r"):
            p1 += v
    if not p0 or not p1:
        return False
    scored = score_bits(p0, p1, cols)
    print_top_bits("USB-C port (port0 vs port1)", scored, top)
    if summary:
        summarize_bit_candidates("USB-C port", scored, min_delta)
        accum["port"] = masks_from_scored(scored, min_delta)
    print_top_means("USB-C port (mean values)", score_means(p0, p1, cols), top)
    return True


def run_charge(groups: Dict[str, List[Dict[str, str]]], cols: List[str], top: int, summary: bool, min_delta: float, accum: Dict[str, Dict[str, int]]):
    auto = []
    inhibit = []
    force = []
    for k, v in groups.items():
        if k.startswith("auto"):
            auto += v
        if k.startswith("inhibit"):
            inhibit += v
        if k.startswith("force"):
            force += v
    ok = False
    if auto and inhibit:
        scored = score_bits(auto, inhibit, cols)
        print_top_bits("Charge: auto vs inhibit", scored, top)
        if summary:
            summarize_bit_candidates("Charge (auto vs inhibit)", scored, min_delta)
        accum["charge_auto_vs_inhibit"] = masks_from_scored(scored, min_delta)
        print_top_means("Charge: auto vs inhibit (means)", score_means(auto, inhibit, cols), top)
        ok = True
    if auto and force:
        scored = score_bits(auto, force, cols)
        print_top_bits("Charge: auto vs force", scored, top)
        if summary:
            summarize_bit_candidates("Charge (auto vs force)", scored, min_delta)
        accum["charge_auto_vs_force"] = masks_from_scored(scored, min_delta)
        print_top_means("Charge: auto vs force (means)", score_means(auto, force, cols), top)
        ok = True
    if inhibit and force:
        scored = score_bits(inhibit, force, cols)
        print_top_bits("Charge: inhibit vs force", scored, top)
        if summary:
            summarize_bit_candidates("Charge (inhibit vs force)", scored, min_delta)
        accum["charge_inhibit_vs_force"] = masks_from_scored(scored, min_delta)
        print_top_means("Charge: inhibit vs force (means)", score_means(inhibit, force, cols), top)
        ok = True
    return ok


def run_load(groups: Dict[str, List[Dict[str, str]]], cols: List[str], top: int, summary: bool, min_delta: float, accum: Dict[str, Dict[str, int]]):
    # Compare load vs idle (and cool if present)
    idle: List[Dict[str, str]] = []
    load: List[Dict[str, str]] = []
    cool: List[Dict[str, str]] = []
    for k, v in groups.items():
        if k.startswith("idle"):
            idle += v
        if k.startswith("load"):
            load += v
        if k.startswith("cool"):
            cool += v
    ok = False
    if load and idle:
        scored = score_bits(load, idle, cols)
        print_top_bits("Load: load vs idle", scored, top)
        if summary:
            summarize_bit_candidates("Load (load vs idle)", scored, min_delta)
        accum["load_load_vs_idle"] = masks_from_scored(scored, min_delta)
        print_top_means("Load: load vs idle (means)", score_means(load, idle, cols), top)
        ok = True
    if load and cool:
        scored = score_bits(load, cool, cols)
        print_top_bits("Load: load vs cool", scored, top)
        if summary:
            summarize_bit_candidates("Load (load vs cool)", scored, min_delta)
        accum["load_load_vs_cool"] = masks_from_scored(scored, min_delta)
        print_top_means("Load: load vs cool (means)", score_means(load, cool, cols), top)
        ok = True
    return ok


def run_fan(groups: Dict[str, List[Dict[str, str]]], cols: List[str], top: int, summary: bool, min_delta: float, accum: Dict[str, Dict[str, int]]):
    # Compare fixed levels vs auto: (7|5|3|0) against auto
    auto: List[Dict[str, str]] = []
    lvls = {"0": [], "3": [], "5": [], "7": []}
    for k, v in groups.items():
        if k.startswith("fan-auto"):
            auto += v
        for lvl in list(lvls.keys()):
            if k.startswith(f"fan-{lvl}"):
                lvls[lvl] += v
    ok = False
    for lvl, rows in lvls.items():
        if rows and auto:
            scored = score_bits(rows, auto, cols)
            print_top_bits(f"Fan: {lvl} vs auto", scored, top)
            if summary:
                summarize_bit_candidates(f"Fan ({lvl} vs auto)", scored, min_delta)
                accum[f"fan_{lvl}_vs_auto"] = masks_from_scored(scored, min_delta)
            print_top_means(f"Fan: {lvl} vs auto (means)", score_means(rows, auto, cols), top)
            ok = True
    return ok


def main(argv: List[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("csv", nargs="+", help="Path(s) to scenario CSV(s). Globs allowed if shell expands them.")
    ap.add_argument("--top", type=int, default=20, help="Show top N candidates per test")
    ap.add_argument("--only", choices=["ac", "source", "port", "charge", "load", "fan", "rapid"], help="Run only one test")
    ap.add_argument("--summary", action="store_true", help="Print compact candidate bit masks per analysis")
    ap.add_argument("--min-delta", type=float, default=0.75, help="Minimum |delta| for a bit to be considered a candidate (default: 0.75)")
    ap.add_argument("--emit-masks", help="Write candidate masks as JSON to this path (valid with --summary)")
    ap.add_argument("--verbose", action="store_true", help="Verbose progress output")
    # Rapid-charge specific knobs
    ap.add_argument("--rapid-col", default=None, help="Numeric column to use for rapid/slow split (default: auto-detect: current_now_uA, else power_now_uW)")
    ap.add_argument("--rapid-quantile", type=float, default=0.75, help="Quantile threshold for RAPID high group; low group uses 1-quantile (default: 0.75)")
    ap.add_argument("--rapid-label-prefix", default=None, help="Only consider rows whose label starts with this prefix for rapid analysis (e.g., 'auto')")
    ap.add_argument("--rapid-bootstrap", type=int, default=0, help="If >0, run N bootstrap iterations to score candidate stability and emit rapid_stable mask")
    ap.add_argument("--rapid-validate-mask", default=None, help="Validate a candidate bit against rapid truth, format: ecXX_hex:bit[,ecYY_hex:bit]")
    ap.add_argument("--rapid-require-ac", action="store_true", help="Filter to rows with mains_online==1 for rapid analysis/validation")
    ap.add_argument("--rapid-require-pd", action="store_true", help="Filter to rows with any pd*_online==1 for rapid analysis/validation")
    args = ap.parse_args(argv)

    # Load and merge rows from one or more CSVs (assume compatible headers)
    all_rows: List[Dict[str, str]] = []
    headers: List[str] = []
    for p in args.csv:
        if args.verbose:
            print(f"[analyze] Loading CSV: {p}")
        r, h = load_csv(p)
        if not r:
            continue
        if not headers:
            headers = h
        all_rows.extend(r)
    rows = all_rows
    if not rows:
        print("No rows in CSV", file=sys.stderr)
        return 2
    label_col = detect_label_col(headers)
    if args.verbose:
        print(f"[analyze] Detected label column: {label_col}")
    groups = group_rows(rows, label_col)
    if args.verbose:
        print(f"[analyze] Group keys: {sorted(groups.keys())}")

    # Detect numeric columns and drop obvious non-EC fields
    exclude = {label_col, "timestamp", "time", "date"}
    num_cols = detect_numeric_cols(rows, headers, list(exclude))
    if args.verbose:
        print(f"[analyze] Numeric columns detected: {len(num_cols)}")
    if not num_cols:
        print("No numeric columns detected", file=sys.stderr)
        return 3

    ran_any = False
    masks_accum: Dict[str, Dict[str, int]] = {}
    if args.only is None or args.only == "ac":
        if args.verbose:
            print("[analyze] Running AC-present analysis")
        ran_any |= run_ac_present(groups, num_cols, args.top, args.summary, args.min_delta, masks_accum)
    if args.only is None or args.only == "source":
        if args.verbose:
            print("[analyze] Running source (USBC vs BARREL) analysis")
        ran_any |= run_source(groups, num_cols, args.top, args.summary, args.min_delta, masks_accum)
    if args.only is None or args.only == "port":
        if args.verbose:
            print("[analyze] Running USB-C port analysis")
        ran_any |= run_port(groups, num_cols, args.top, args.summary, args.min_delta, masks_accum)
    if args.only is None or args.only == "charge":
        if args.verbose:
            print("[analyze] Running charge-mode analysis")
        ran_any |= run_charge(groups, num_cols, args.top, args.summary, args.min_delta, masks_accum)
    if args.only is None or args.only == "load":
        if args.verbose:
            print("[analyze] Running load analysis")
        ran_any |= run_load(groups, num_cols, args.top, args.summary, args.min_delta, masks_accum)
    if args.only is None or args.only == "fan":
        if args.verbose:
            print("[analyze] Running fan analysis")
        ran_any |= run_fan(groups, num_cols, args.top, args.summary, args.min_delta, masks_accum)
    if args.only == "rapid":
        if args.verbose:
            print("[analyze] Running rapid-charge analysis")
        ran_any |= run_rapid(rows, groups, num_cols, headers, label_col, args, masks_accum)
        if args.rapid_validate_mask:
            eval_rapid_mask(rows, label_col, headers, args)

    if args.summary and args.emit_masks:
        try:
            import json
            with open(args.emit_masks, "w") as f:
                json.dump(masks_accum, f, indent=2, sort_keys=True)
            print(f"\n[analyze] Wrote masks JSON -> {args.emit_masks}")
        except Exception as e:
            print(f"Failed to write masks JSON: {e}", file=sys.stderr)

    if not ran_any:
        print("No matching label groups found in the CSV for the requested analyses.")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
