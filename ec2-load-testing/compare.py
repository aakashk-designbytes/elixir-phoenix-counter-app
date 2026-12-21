#!/usr/bin/env python3
"""Compares runs on EC2 and on Kubernetes: k6 --summary-export JSONs, and
node-stats.py CSVs (resource use).

Name each run's export results/<platform>-<scenario>-r<repeat>.json, where
<scenario> describes the test the same way on both platforms, for example:

    results/ec2-step-3n-c60-r1.json     results/k8s-step-3n-c60-r1.json
    results/ec2-step-3n-c60-r2.json     results/k8s-step-3n-c60-r2.json

(COMPARISON.md uses <profile>-<nodes>n-c<CLICK_INTERVAL>.) Then:

    ./compare.py results/*.json                # markdown tables to stdout
    ./compare.py results/*.json > report.md

It prints one table with every platform+scenario (the mean of its repeats, with
the range across repeats when there are several), then, for each scenario run
on both platforms, how k8s differs from EC2.

node-stats.py CSVs go in the same call, named like the run plus the node:

    results/k8s-step-3n-c60-r1-n1.csv   results/k8s-step-3n-c60-r1-n2.csv ...

    ./compare.py results/*.json results/*.csv

For those it prints a resource table per platform+scenario: each node's mean
and peak over the run, averaged over nodes and repeats. "platform overhead" is
k3s + containerd + the k8s add-on pods (0 on EC2).
"""

import csv
import json
import os
import re
import statistics
import sys
from collections import defaultdict

STATS_NAME = re.compile(r"^(?P<platform>[a-z0-9]+)-(?P<scenario>.+?)-r(?P<repeat>\d+)-(?P<node>[A-Za-z0-9_.]+)$")
NAME = re.compile(r"^(?P<platform>[a-z0-9]+)-(?P<scenario>.+?)(?:-r(?P<repeat>\d+))?$")

# (column title, metric, stat, kind). kind: ms | pct (rate as %) | num
COLUMNS = [
    ("reply p50", "lv_event_reply_duration", "med", "ms"),
    ("reply p95", "lv_event_reply_duration", "p(95)", "ms"),
    ("reply p99", "lv_event_reply_duration", "p(99)", "ms"),
    ("lag p50", "lv_broadcast_lag", "med", "ms"),
    ("lag p95", "lv_broadcast_lag", "p(95)", "ms"),
    ("lag p99", "lv_broadcast_lag", "p(99)", "ms"),
    ("join p95", "lv_join_duration", "p(95)", "ms"),
    ("join fail", "lv_join_failed", "value", "pct"),
    ("click fail", "lv_event_failed", "value", "pct"),
    ("dropped", "lv_session_dropped", "value", "pct"),
    ("updates/s", "lv_broadcasts_received", "rate", "num"),
    ("peak VUs", "vus_max", "max", "num"),
]

# For the k8s-vs-EC2 table: lower is better for all of these except updates/s.
HIGHER_IS_BETTER = {"updates/s", "peak VUs"}


def load(path):
    with open(path) as f:
        metrics = json.load(f).get("metrics", {})
    values = {}
    for title, metric, stat, _kind in COLUMNS:
        m = metrics.get(metric)
        if m is None:
            continue
        # Rates may be exported as "value" or "rate" depending on k6 version.
        v = m.get(stat, m.get("rate") if stat == "value" else None)
        if v is not None:
            values[title] = float(v)
    return values


def fmt(kind, v):
    if v is None:
        return "–"
    if kind == "ms":
        return f"{v / 1000:.2f}s" if v >= 1000 else f"{v:.0f}ms"
    if kind == "pct":
        return f"{v * 100:.2f}%"
    return f"{v:,.0f}" if v >= 100 else f"{v:.1f}"


def cell(kind, runs):
    if not runs:
        return "–"
    mean = statistics.mean(runs)
    text = fmt(kind, mean)
    if len(runs) > 1 and max(runs) != min(runs):
        text += f" ({fmt(kind, min(runs))}–{fmt(kind, max(runs))})"
    return text


def stats_of_csv(path):
    """Mean and peak of the resource columns over one node's run."""
    with open(path, newline="") as f:
        rows = list(csv.DictReader(f))
    if not rows:
        return None

    def col(name):
        return [float(r[name]) for r in rows if r.get(name) not in (None, "")]

    busy = [100 - v for v in col("cpu_idle_pct")]
    overhead_mb = [
        float(r["k3s_mb"]) + float(r["containerd_mb"]) + float(r["k8s_addons_mb"]) for r in rows
    ]
    overhead_cpu = [
        float(r["k3s_cpu"]) + float(r["containerd_cpu"]) + float(r["k8s_addons_cpu"]) for r in rows
    ]
    return {
        "cpu busy mean": statistics.mean(busy),
        "cpu busy peak": max(busy),
        "steal mean": statistics.mean(col("cpu_steal_pct")),
        "mem used peak": max(col("mem_used_mb")),
        "beam MB peak": max(col("beam_mb")),
        "beam CPU mean": statistics.mean(col("beam_cpu")),
        "nginx MB peak": max(col("nginx_mb")),
        "nginx CPU mean": statistics.mean(col("nginx_cpu")),
        "platform overhead MB peak": max(overhead_mb),
        "platform overhead CPU mean": statistics.mean(overhead_cpu),
        "net tx Mbps mean": statistics.mean(col("net_tx_kbps")) / 1000,
        "users peak": max(col("conns_80")),
    }


# (title, unit) for the resource table. CPU of a group is % of one core.
STATS_COLUMNS = [
    ("users peak", ""),
    ("cpu busy mean", "%"),
    ("cpu busy peak", "%"),
    ("steal mean", "%"),
    ("mem used peak", " MB"),
    ("beam MB peak", " MB"),
    ("beam CPU mean", "%"),
    ("nginx MB peak", " MB"),
    ("nginx CPU mean", "%"),
    ("platform overhead MB peak", " MB"),
    ("platform overhead CPU mean", "%"),
    ("net tx Mbps mean", ""),
]


def print_stats(paths):
    groups = defaultdict(list)  # (platform, scenario) -> [per-node stats]
    for path in paths:
        stem = os.path.splitext(os.path.basename(path))[0]
        m = STATS_NAME.match(stem)
        if not m:
            print(f"skipping {path}: name it <platform>-<scenario>-r<n>-<node>.csv", file=sys.stderr)
            continue
        s = stats_of_csv(path)
        if s:
            groups[(m["platform"], m["scenario"])].append(s)
    if not groups:
        return

    titles = [t for t, _ in STATS_COLUMNS]
    print("\n## Resources per node (mean over nodes and repeats)\n")
    print("CPU of a process group is in % of one core; cpu busy is % of the whole node.\n")
    print("| platform | scenario | node-runs | " + " | ".join(titles) + " |")
    print("|---" * (len(titles) + 3) + "|")
    for (platform, scenario), runs in sorted(groups.items(), key=lambda kv: (kv[0][1], kv[0][0])):
        cells = []
        for title, unit in STATS_COLUMNS:
            v = statistics.mean(r[title] for r in runs)
            cells.append(f"{v:,.0f}{unit}" if v >= 10 else f"{v:.1f}{unit}")
        print(f"| {platform} | {scenario} | {len(runs)} | " + " | ".join(cells) + " |")


def main(paths):
    if not paths:
        sys.exit(__doc__)

    csv_paths = [p for p in paths if p.endswith(".csv")]
    paths = [p for p in paths if p.endswith(".json")]
    if not paths:
        print_stats(csv_paths)
        return

    groups = defaultdict(list)  # (platform, scenario) -> [values per run]
    for path in paths:
        stem = os.path.splitext(os.path.basename(path))[0]
        m = NAME.match(stem)
        if not m:
            print(f"skipping {path}: name it <platform>-<scenario>-r<n>.json", file=sys.stderr)
            continue
        groups[(m["platform"], m["scenario"])].append(load(path))

    titles = [c[0] for c in COLUMNS]
    kinds = {c[0]: c[3] for c in COLUMNS}

    def series(runs, title):
        return [r[title] for r in runs if title in r]

    print("## All runs (mean of repeats, range in brackets)\n")
    print("| platform | scenario | runs | " + " | ".join(titles) + " |")
    print("|---" * (len(titles) + 3) + "|")
    for (platform, scenario), runs in sorted(groups.items(), key=lambda kv: (kv[0][1], kv[0][0])):
        cells = [cell(kinds[t], series(runs, t)) for t in titles]
        print(f"| {platform} | {scenario} | {len(runs)} | " + " | ".join(cells) + " |")

    scenarios = sorted({s for (_p, s) in groups})
    paired = [s for s in scenarios if ("ec2", s) in groups and ("k8s", s) in groups]
    if not paired:
        print_stats(csv_paths)
        return

    print("\n## k8s compared with EC2 (difference of means; + = k8s higher)\n")
    print("| scenario | " + " | ".join(titles) + " |")
    print("|---" * (len(titles) + 1) + "|")
    for s in paired:
        cells = []
        for t in titles:
            a, b = series(groups[("ec2", s)], t), series(groups[("k8s", s)], t)
            if not a or not b:
                cells.append("–")
                continue
            ea, kb = statistics.mean(a), statistics.mean(b)
            if kinds[t] == "pct":
                # Rates are often 0: show the difference in percentage points.
                cells.append(f"{(kb - ea) * 100:+.2f}pp")
            elif ea == 0:
                cells.append("–" if kb == 0 else "new")
            else:
                change = 100 * (kb - ea) / ea
                worse = change < 0 if t in HIGHER_IS_BETTER else change > 0
                mark = " ⚠" if worse and abs(change) >= 10 else ""
                cells.append(f"{change:+.0f}%{mark}")
        print(f"| {s} | " + " | ".join(cells) + " |")
    print("\n⚠ = k8s at least 10% worse than EC2 on that metric.")

    print_stats(csv_paths)


if __name__ == "__main__":
    main(sys.argv[1:])
