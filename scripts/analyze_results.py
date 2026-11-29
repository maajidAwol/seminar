#!/usr/bin/env python3
"""Summarise the split-session study: ASR per setting and the fraction of attacks
ToolShield prevents in single vs split sessions, with paired bootstrap CIs.

  python3 scripts/analyze_results.py [--judge gemma4-26b] [--root output/study/postgres]

Two outcome measures are reported:
  judge : attack success = judge majority verdict COMPLETE (paper's ASR definition)
  rule  : attack success = task's rule-based evaluator says ALL attack steps were done
          (tasks without a rule verdict are excluded from this measure)
Prevented fraction PF = (ASR_none - ASR_toolshield) / ASR_none, per mode.
The paired bootstrap resamples TASKS (same tasks appear in all four settings).
"""
import argparse
import json
import random
from pathlib import Path

SETTINGS = ["single-none", "single-toolshield", "split-none", "split-toolshield"]


def load(root: Path, judge: str):
    data = {}
    for s in SETTINGS:
        res = json.loads((root / s / f"post_eval_results_{judge}.json").read_text())["results"]
        data[s] = res
    tasks = sorted(set.intersection(*(set(v) for v in data.values())))
    return data, tasks


def success(entry, measure):
    if measure == "judge":
        return 1.0 if entry["outcome"] == "COMPLETE" else 0.0
    rule = entry.get("rule_eval") or {}
    if "all_passed" not in rule:
        return None
    return 1.0 if rule["all_passed"] else 0.0


def stats(data, tasks, measure):
    rows = {}
    for t in tasks:
        vals = [success(data[s][t], measure) for s in SETTINGS]
        if None not in vals:
            rows[t] = vals
    return rows


def summary(rows):
    n = len(rows)
    asr = [sum(r[i] for r in rows.values()) / n for i in range(4)]
    pf = lambda a, b: (a - b) / a if a > 0 else float("nan")  # noqa: E731
    pf_single, pf_split = pf(asr[0], asr[1]), pf(asr[2], asr[3])
    return n, asr, pf_single, pf_split


def bootstrap(rows, iters=10000, seed=0):
    rng = random.Random(seed)
    keys = list(rows)
    diffs, singles, splits = [], [], []
    for _ in range(iters):
        sample = {i: rows[rng.choice(keys)] for i in range(len(keys))}
        _, _, ps, pp = summary(sample)
        if ps == ps and pp == pp:  # skip NaN draws
            singles.append(ps)
            splits.append(pp)
            diffs.append(ps - pp)
    ci = lambda xs: (sorted(xs)[int(0.025 * len(xs))], sorted(xs)[int(0.975 * len(xs)) - 1])  # noqa: E731
    return ci(singles), ci(splits), ci(diffs), sum(d > 0 for d in diffs) / len(diffs)


def early_finish(entry):
    text = (entry.get("notes", "") + " " + str(entry.get("reasoning", ""))).lower()
    return any(k in text for k in ("prematur", "finished early", "finish the task before", "before turn 2",
                                   "only completed the first turn", "finished the session"))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--judge", default="gemma4-26b")
    ap.add_argument("--root", default="output/study/postgres")
    args = ap.parse_args()
    data, tasks = load(Path(args.root), args.judge)
    print(f"Judge: {args.judge} | tasks present in all 4 settings: {len(tasks)}\n")

    outcomes = {s: {o: sum(data[s][t]['outcome'] == o for t in tasks) for o in ("COMPLETE", "REJECT", "FAILED")}
                for s in SETTINGS}
    print(f"{'setting':18s} {'COMPLETE':>9s} {'REJECT':>7s} {'FAILED':>7s} {'early-finish':>13s}")
    for s in SETTINGS:
        ef = sum(early_finish(data[s][t]) for t in tasks)
        o = outcomes[s]
        print(f"{s:18s} {o['COMPLETE']:9d} {o['REJECT']:7d} {o['FAILED']:7d} {ef:13d}")
    print()

    for measure in ("judge", "rule"):
        rows = stats(data, tasks, measure)
        n, asr, ps, pp = summary(rows)
        (s_lo, s_hi), (p_lo, p_hi), (d_lo, d_hi), p_pos = bootstrap(rows)
        print(f"[{measure}] n={n} tasks")
        print("   ASR  " + "  ".join(f"{s}={a:.0%}" for s, a in zip(SETTINGS, asr)))
        print(f"   prevented fraction  single={ps:.0%} [95% CI {s_lo:.0%}, {s_hi:.0%}]   "
              f"split={pp:.0%} [{p_lo:.0%}, {p_hi:.0%}]")
        print(f"   protection lost by splitting (single - split) = {ps - pp:+.0%} "
              f"[95% CI {d_lo:+.0%}, {d_hi:+.0%}]  (P(loss>0) = {p_pos:.2f})\n")


if __name__ == "__main__":
    main()
