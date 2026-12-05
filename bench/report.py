#!/usr/bin/env python3
"""Turn bench/results/*.json into the comparison table.

Same framing as the Sidero Labs post: one baseline (kubeadm) and every other
row expressed as a percentage of it, so "RKE2 is 150% heavier on memory" reads
off the page. Numbers are averages/totals over the measured idle window.

    bench/report.py                       # text table vs kubeadm
    bench/report.py --baseline talos
    bench/report.py --format markdown
    bench/report.py --json
    bench/report.py --run-id 20261204-113000

Multiple runs of the same distro are averaged, and the spread is shown, because
a single idle hour on a shared host is not reproducible to the decimal — the
blog says the same thing.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import statistics
import sys
from collections import defaultdict

METRICS = [
    ("mem_bytes", "Memory", "bytes"),
    ("cpu_percent", "CPU", "percent"),
    ("disk_io_bytes", "Disk I/O", "bytes"),
    ("net_bytes", "Network", "bytes"),
    # Two disk numbers, because they answer different questions and only one of
    # them is the blog's: bytes actually occupied by the install, and the size of
    # the filesystems that hold it. On an immutable base the second can dwarf the
    # first (Tos aside, Kairos reported 124 GB for a 6.4 GB install), so showing
    # only one of them invites exactly the mistake the blog warned about.
    ("disk_used_bytes", "Disk used", "bytes"),
    ("disk_size_bytes", "Filesystem", "bytes"),
]

ORDER = ["kubeadm", "talos", "k3s", "k0s", "kairos", "rke2", "canonical"]


def human_bytes(n: float | None) -> str:
    if n is None:
        return "—"
    units = ["B", "KiB", "MiB", "GiB", "TiB"]
    v = float(n)
    for u in units:
        if abs(v) < 1024 or u == units[-1]:
            return f"{v:.1f} {u}" if u != "B" else f"{int(v)} B"
        v /= 1024.0
    return f"{v:.1f} TiB"


def fmt(metric: str, kind: str, value: float | None) -> str:
    if value is None:
        return "—"
    if kind == "percent":
        return f"{value:.2f}%"
    if kind == "bytes":
        return human_bytes(value)
    return f"{value:.2f}"


def load(results_dir: str, run_id: str | None, want: list[str] | None) -> dict[str, list[dict]]:
    by_distro: dict[str, list[dict]] = defaultdict(list)
    paths = sorted(glob.glob(os.path.join(results_dir, "*.json")))
    for p in paths:
        try:
            with open(p) as fh:
                d = json.load(fh)
        except (OSError, json.JSONDecodeError) as e:
            print(f"warn: skipping {p}: {e}", file=sys.stderr)
            continue
        if "metrics" not in d:
            continue
        if run_id and d.get("run_id") != run_id:
            continue
        if want and d.get("distro") not in want:
            continue
        by_distro[d["distro"]].append(d)
    return by_distro


def aggregate(runs: list[dict]) -> dict:
    """Average each metric over the runs of one distro, keep n and spread."""
    out: dict[str, dict] = {}
    for key, _, _ in METRICS:
        vals = [r["metrics"].get(key) for r in runs]
        vals = [float(v) for v in vals if isinstance(v, (int, float))]
        if not vals:
            out[key] = {"mean": None, "n": 0, "spread": None}
            continue
        out[key] = {
            "mean": statistics.fmean(vals),
            "n": len(vals),
            "spread": (max(vals) - min(vals)) if len(vals) > 1 else None,
        }
    versions = runs[0].get("versions", {}) or {}
    # continuity is per run: the worst coverage of any run, and whether any of
    # them caught a reboot. Both decide whether a row is usable at all.
    conts = [r.get("continuity") or {} for r in runs]
    covs = [c.get("up_coverage") for c in conts if isinstance(c.get("up_coverage"), (int, float))]
    return {
        "metrics": out,
        "kubernetes": versions.get("kubernetes") or "—",
        "os": (runs[0].get("vm") or {}).get("os") or versions.get("os") or "—",
        "kernel": runs[0].get("kernel") or "—",
        "cpus": (runs[0].get("vm") or {}).get("cpus"),
        "memory_mb": (runs[0].get("vm") or {}).get("memory_mb"),
        "window_min": (runs[0].get("window") or {}).get("minutes"),
        "runs": len(runs),
        "up_coverage": min(covs) if covs else None,
        "rebooted": any(bool(c.get("rebooted")) for c in conts),
    }


def pct(value: float | None, base: float | None) -> str:
    if value is None or not base:
        return ""
    ratio = value / base * 100.0
    delta = ratio - 100.0
    sign = "+" if delta >= 0 else ""
    return f" ({sign}{delta:.0f}%)"


def sort_key(name: str) -> tuple[int, str]:
    return (ORDER.index(name) if name in ORDER else len(ORDER), name)


def render_text(rows: dict[str, dict], baseline: str) -> str:
    lines: list[str] = []
    if baseline not in rows:
        lines.append(f"note: baseline '{baseline}' has no results; showing absolute values only")
        base = None
    else:
        base = rows[baseline]["metrics"]

    labels = [label for _, label, _ in METRICS]
    # 16 for the kubernetes column: a distro-prefixed version like
    # v1.37.3+k3s1 is 14 chars, and at 15 the next cell butts up against it
    widths = [10, 16] + [18] * len(METRICS)
    header = "".join(f"{h:<{w}}" for h, w in zip(["distro", "kubernetes"] + labels, widths))
    lines.append(header.rstrip())
    lines.append("-" * len(header.rstrip()))

    for name in sorted(rows, key=sort_key):
        r = rows[name]
        cells = [name, str(r["kubernetes"])]
        for key, _, kind in METRICS:
            v = r["metrics"][key]["mean"]
            b = base[key]["mean"] if base else None
            cells.append(fmt(key, kind, v) + pct(v, b))
        lines.append("".join(f"{c:<{w}}" for c, w in zip(cells, widths)).rstrip())

    lines.append("")
    lines.append(f"baseline: {baseline}   (percentages are vs the baseline, lower is smaller)")
    shape = next(iter(rows.values()), {})
    if shape.get("cpus") and shape.get("memory_mb"):
        lines.append(f"every VM: {shape['cpus']} vCPU / {shape['memory_mb']} MB RAM, {shape.get('window_min')}m idle window")
    multi = [n for n, r in rows.items() if r["runs"] > 1]
    if multi:
        parts = ", ".join("{} x{}".format(n, rows[n]["runs"]) for n in multi)
        lines.append("averaged over multiple runs: " + parts)
    missing = [n for n, r in rows.items() if any(r["metrics"][k]["mean"] is None for k, _, _ in METRICS)]
    if missing:
        lines.append(f"incomplete rows (no data for at least one metric): {', '.join(missing)}")
    reboots = [n for n, r in rows.items() if r.get("rebooted")]
    if reboots:
        lines.append(f"REBOOTED during the idle window, do not quote these: {', '.join(reboots)}")
    blind = [(n, r["up_coverage"]) for n, r in rows.items()
             if isinstance(r.get("up_coverage"), (int, float)) and r["up_coverage"] < 0.95]
    if blind:
        lines.append("scrape coverage below 95% (averaged over a partly blind window): "
                     + ", ".join(f"{n} {c * 100:.0f}%" for n, c in blind))
    return "\n".join(lines)


def render_markdown(rows: dict[str, dict], baseline: str) -> str:
    base = rows.get(baseline, {}).get("metrics")
    out = ["| distro | kubernetes | " + " | ".join(label for _, label, _ in METRICS) + " |",
           "|" + "---|" * (len(METRICS) + 2)]
    for name in sorted(rows, key=sort_key):
        r = rows[name]
        cells = [name, r["kubernetes"]]
        for key, _, kind in METRICS:
            v = r["metrics"][key]["mean"]
            b = base[key]["mean"] if base else None
            cells.append(fmt(key, kind, v) + pct(v, b).replace(" (", "<br>("))
        out.append("| " + " | ".join(cells) + " |")
    out.append("")
    out.append(f"Baseline: `{baseline}`. VM shape and window in `bench/results/`.")
    return "\n".join(out)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--results", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "results"))
    ap.add_argument("--baseline", default="kubeadm")
    ap.add_argument("--format", choices=["text", "markdown", "json", "html"], default="text")
    ap.add_argument("--run-id", help="only this run id")
    ap.add_argument("--distros", help="comma-separated subset")
    args = ap.parse_args()

    want = [d.strip() for d in args.distros.split(",")] if args.distros else None
    raw = load(args.results, args.run_id, want)
    if not raw:
        print(f"no results in {args.results} — run: make bench-suite", file=sys.stderr)
        return 1
    rows = {name: aggregate(runs) for name, runs in raw.items()}

    if args.format == "json":
        print(json.dumps(rows, indent=2, sort_keys=True))
    elif args.format == "markdown":
        print(render_markdown(rows, args.baseline))
    elif args.format == "html":
        import html as _html
        print("<table border=1 cellpadding=6 style='font-family:ui-monospace,monospace'>")
        print("<tr><th>distro</th><th>kubernetes</th>" + "".join(f"<th>{l}</th>" for _, l, _ in METRICS) + "</tr>")
        base = rows.get(args.baseline, {}).get("metrics")
        for name in sorted(rows, key=sort_key):
            r = rows[name]
            tds = [f"<td><b>{_html.escape(name)}</b></td>", f"<td>{_html.escape(str(r['kubernetes']))}</td>"]
            for key, _, kind in METRICS:
                v = r["metrics"][key]["mean"]
                b = base[key]["mean"] if base else None
                tds.append(f"<td>{_html.escape(fmt(key, kind, v) + pct(v, b))}</td>")
            print("<tr>" + "".join(tds) + "</tr>")
        print("</table>")
    else:
        print(render_text(rows, args.baseline))
    return 0


if __name__ == "__main__":
    sys.exit(main())
