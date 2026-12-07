#!/usr/bin/env python3
"""Turn bench/results/*.json into the comparison table.

Same framing as the Sidero Labs post: one baseline (kubeadm) and every other
row expressed as a percentage of it, so "RKE2 is 150% heavier on memory" reads
off the page. Numbers are averages/totals over the measured idle window. The
smallest number in every measured column is bold: the table exists to answer
"which distro is the smallest", so it says.

    bench/report.py                       # text table vs kubeadm
    bench/report.py --baseline talos
    bench/report.py --datastore etcd      # only the etcd-backed rows
    bench/report.py --format markdown
    bench/report.py --json
    bench/report.py --run-id 20261204-113000

Multiple runs of the same distro are averaged, and the spread is shown, because
a single idle hour on a shared host is not reproducible to the decimal — the
blog says the same thing. Rows are keyed by distro *and* datastore, on purpose.

Why the datastore is a column
-----------------------------
The blog's criteria are "control plane and etcd—or embedded etcd—on each node",
and it says outright that "K3s with SQLite" was not tested because that is a
different product with different trade-offs. Two of these distros do not meet
that as shipped: k0s runs its API server against Kine over a SQLite file (its own
config still prints "type: etcd"), and the k3s Kairos bundles has no
--cluster-init. Rather than pick one framing and let the reader assume the other,
every row carries what its node was actually observed running
(bench/provision.sh probes it; the label is not inferred from a flag), and:

    bench/report.py --datastore etcd    -> the blog-faithful table
    bench/report.py                     -> everything, mixed, and says so
    bench/report.py --variant default   -> the pinned configuration only

If a distro shows up twice — Kairos on SQLite and Kairos on etcd — both rows are
printed. Averaging across them would be the one genuinely wrong thing to do.

Variants are the same idea one level up: a Talos measured with the local dashboard
running, or an overridden (unreleased) version, is a different machine from the one
the lock pins. Those rows carry a variant label, appear as `talos·dashboard-on`, and
are keyed separately so they can never be averaged with the pinned row. Publish with
--variant default. bench/run.sh BENCH_OVERRIDE_<KEY>=... produces them.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import statistics
import sys
from collections import defaultdict

IDLE_METRICS = [
    ("mem_bytes", "Memory", "bytes"),
    ("cpu_percent", "CPU", "percent"),
    ("disk_io_bytes", "Disk I/O", "bytes"),
    ("net_bytes", "Network", "bytes"),
    # Two disk numbers, because they answer different questions and only one of
    # them is the blog's: bytes actually occupied by the install, and the size of
    # the filesystems that hold it. On an immutable base the second can dwarf the
    # first (Kairos reported 124 GB for a 6.4 GB install), so showing only one of
    # them invites exactly the mistake the blog warned about.
    ("disk_used_bytes", "Disk used", "bytes"),
    ("disk_size_bytes", "Filesystem", "bytes"),
]

# The load table (bench/load.sh). Same Prometheus, same node_exporter, same
# queries — only the window changes: from the last pod's Ready transition for
# LOAD_WINDOW seconds, every distro alike. Filesystem size has no place here:
# it is the idle table's "how much disk does a cluster take", and the load
# window does not change it. The two latency columns are what a schedulable
# cluster is actually judged on — how long the crowd took, and how long its
# slowest tolerated member waited.
LOAD_METRICS = [
    ("mem_bytes", "Memory", "bytes"),
    ("cpu_percent", "CPU", "percent"),
    ("disk_io_bytes", "Disk I/O", "bytes"),
    ("net_bytes", "Network", "bytes"),
    ("disk_used_bytes", "Disk used", "bytes"),
    ("load1_avg", "Load avg", "raw"),
    ("apply_to_last_ready_seconds", "All Ready", "seconds"),
    ("p95_pod_ready_seconds", "p95 pod-ready", "seconds"),
    ("pods", "Pods", "count"),
]

# Which set the module renders; main() switches it for --load. HEADERS/WIDTHS
# are built from this at import, so keep the switch before main's first render.
METRICS = IDLE_METRICS

ORDER = ["kubeadm", "talos", "k3s", "k0s", "kairos", "rke2", "canonical"]

# Which table main() asked for; footer_notes reads it to append the load notes.
LOAD_MODE = False

def human_seconds(n: float | None) -> str:
    if n is None:
        return "—"
    n = float(n)
    if n < 1:
        return f"{n * 1000:.0f} ms"
    if n < 120:
        return f"{n:.1f} s"
    return f"{n / 60:.1f} min"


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


def row_datastore(d: dict) -> str:
    """The datastore label collect.sh copied out of the provisioning record."""
    ds = d.get("datastore") or {}
    return str(ds.get("label") or "unknown")


def row_variant(d: dict) -> str:
    """What else about this node differs from the pinned default configuration.

    Rows written before variants existed have no field and are the default
    configuration, which is the truth for them: no override was in effect.
    """
    return str(d.get("variant") or "default")


def row_overrides(d: dict) -> list:
    prov = d.get("provenance") or {}
    ov = prov.get("overrides")
    return ov if isinstance(ov, list) else []


def load(results_dir: str, run_id: str | None, want: list[str] | None,
         datastore: str, variant: str, phase: str = "idle") -> dict[tuple[str, str, str], list[dict]]:
    """Group result files by (distro, datastore, variant).

    Two keys, not one, because two things get a distro into two rows: what backs the
    API (SQLite vs etcd) and everything else that makes it a different machine (the
    dashboard running or not, an overridden version). One averaged "talos" row built
    from a dashboard-on and a dashboard-off run would describe a machine that has
    never existed, exactly like averaging SQLite with etcd.
    """
    by_key: dict[tuple[str, str, str], list[dict]] = defaultdict(list)
    # Comma-separated because a published table can legitimately span suites: when
    # k3s and Kairos were re-measured on a standalone etcd, the honest blog-faithful
    # table is the old one *plus* those two new rows, and pinning a single run id
    # would silently drop them. Same discipline still applies: --require-datastore
    # gates the whole result, and the footer names every run id that contributed.
    run_ids = [s.strip() for s in run_id.split(",")] if run_id else None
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
        # A phase is a different question about the same machine, not a variant of
        # it: idle rows and load rows share key and columns and must never share a
        # table. Rows written before phases existed are idle rows.
        if d.get("phase", "idle") != phase:
            continue
        if run_ids and d.get("run_id") not in run_ids:
            continue
        if want and d.get("distro") not in want:
            continue
        label = row_datastore(d)
        if datastore != "any" and not label.startswith(datastore):
            continue
        vt = row_variant(d)
        if variant == "default" and vt != "default":
            continue
        if variant not in ("any", "default") and vt != variant:
            continue
        by_key[(d["distro"], label, vt)].append(d)
    return by_key


def _cni_status(runs: list[dict]) -> str:
    """Can this node run an ordinary pod? Two kinds of evidence, strongest first: a
    load window that scheduled its whole burst *is* the demonstration, and it outranks
    the canary — whose first version asked kubectl a question it could not answer and
    returned "failed" on nodes that went on to schedule 49 pods in 5s. Only a row with
    no yes from either source is called out."""
    def scheduled(r: dict) -> bool:
        ld = r.get("load") or {}
        return bool(ld.get("pods")) and ld.get("pods_ready") == ld.get("pods") and not ld.get("timed_out")

    if any(scheduled(r) for r in runs):
        return "ready"
    canary = [(r.get("cni") or "") for r in runs]
    if "failed" in canary:
        return "failed"
    if canary and all(c == "ready" for c in canary):
        return "ready"
    return "unknown"


def aggregate(runs: list[dict]) -> dict:
    """Average each metric over the runs of one distro+datastore, keep n and spread."""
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
    # The load columns live in each row's load block, not its metrics block. Fill their
    # means from there, averaged across runs like everything else, so --format json and
    # the completeness check do not call a value missing that the node reported and the
    # table already prints.
    for key, vals in (
        ("apply_to_last_ready_seconds", [(r.get("load") or {}).get("apply_to_last_ready_seconds") for r in runs]),
        ("p95_pod_ready_seconds", [((r.get("load") or {}).get("pod_ready_seconds") or {}).get("p95") for r in runs]),
        ("pods", [(r.get("load") or {}).get("pods") for r in runs]),
    ):
        nums = [float(v) for v in vals if isinstance(v, (int, float))]
        out[key] = ({"mean": statistics.fmean(nums), "n": len(nums),
                     "spread": (max(nums) - min(nums)) if len(nums) > 1 else None}
                    if nums else {"mean": None, "n": 0, "spread": None})
    versions = runs[0].get("versions", {}) or {}
    # continuity is per run: the worst coverage of any run, and whether any of
    # them caught a reboot. Both decide whether a row is usable at all.
    conts = [r.get("continuity") or {} for r in runs]
    covs = [c.get("up_coverage") for c in conts if isinstance(c.get("up_coverage"), (int, float))]
    ds = runs[0].get("datastore") or {}
    obs = runs[0].get("observers") or {}
    # One row is one distro+datastore, so every run inside it should agree; if it
    # does not, something re-ran a leg under a different mode and the pair key
    # above has already failed to catch it. Say so instead of averaging quietly.
    labels = {row_datastore(r) for r in runs}
    return {
        "metrics": out,
        "distro": runs[0].get("distro") or "?",
        "kubernetes": versions.get("kubernetes") or "—",
        "datastore": sorted(labels)[0] if labels else "unknown",
        "observers": obs,
        "datastore_detail": ds.get("detail"),
        "datastore_mode": ds.get("mode") or "default",
        # unverified = the probe could not see anything and the label is only what
        # the harness expected, which is a claim, not an observation
        "datastore_verified": bool(ds) and not ds.get("mismatch") and ds.get("probed", True) is not False,
        "datastore_probed": ds.get("probed", True) is not False,
        "datastore_mismatch": bool(ds.get("mismatch")),
        # Everything a reader needs to know to call this row a different machine from
        # the plain one: the variant label, and the artifact overrides behind it.
        "variant": row_variant(runs[0]),
        "overrides": sorted({o for r in runs for o in row_overrides(r)}),
        "talos": (runs[0].get("vm") or {}).get("talos"),
        "os": (runs[0].get("vm") or {}).get("os") or versions.get("os") or "—",
        "os_release": versions.get("os_release"),
        "base_os": versions.get("base_os"),
        "base_image": versions.get("base_image"),
        "etcd_version": versions.get("etcd"),
        "kernel": runs[0].get("kernel") or "—",
        # Did this node ever run an ordinary pod? Two sources, strongest first: a load
        # window that scheduled its whole burst IS the demonstration, and it outranks
        # the canary — whose first version asked kubectl a question it could not answer
        # and reported "failed" on nodes that then scheduled 49 pods without trouble.
        # Only when neither says yes is the row called out.
        "cni": _cni_status(runs),
        # the load block, for the load table's extra columns and footnotes
        "load": (runs[0].get("load") or {}),
        "cpus": (runs[0].get("vm") or {}).get("cpus"),
        "memory_mb": (runs[0].get("vm") or {}).get("memory_mb"),
        "window_min": (runs[0].get("window") or {}).get("minutes"),
        "run_ids": sorted({str(r.get("run_id")) for r in runs if r.get("run_id")}),
        "runs": len(runs),
        "up_coverage": min(covs) if covs else None,
        "rebooted": any(bool(c.get("rebooted")) for c in conts),
        "mixed_datastores": sorted(labels) if len(labels) > 1 else None,
    }


def pct(value: float | None, base: float | None) -> str:
    if value is None or not base:
        return ""
    ratio = value / base * 100.0
    delta = ratio - 100.0
    sign = "+" if delta >= 0 else ""
    return f" ({sign}{delta:.0f}%)"


def row_sort_key(r: dict) -> tuple[int, str, str, str]:
    d = r["distro"]
    # default first, then variants alphabetically: the published table leads with the
    # pinned configuration and the exploratory rows follow it.
    return (ORDER.index(d) if d in ORDER else len(ORDER), d,
            r["variant"] != "default", r["variant"])


def row_label(r: dict) -> str:
    """What goes in the distro cell: the distro, plus the variant if it is not the
    pinned configuration. A variant row must never look like the ordinary one."""
    if r.get("variant", "default") == "default":
        return r["distro"]
    return f"{r['distro']}·{r['variant']}"


def baseline_row(rows: dict[str, dict], baseline: str) -> dict | None:
    """The row percentages are taken against, picked so it cannot depend on the
    order files happened to sort in when a distro has several rows: the pinned
    configuration first (default variant, most runs, etcd), never an exploratory
    variant row."""
    cands = [r for r in rows.values() if r["distro"] == baseline]
    if not cands:
        return None
    cands.sort(key=lambda r: (r.get("variant", "default") != "default", -r["runs"],
                              not r["datastore"].startswith("etcd"), r["datastore"]))
    return cands[0]


def footer_notes(rows: dict[str, dict], baseline: str, base: dict | None,
                 datastore_filter: str | None = None, marked: bool = True) -> list[str]:
    lines: list[str] = []
    if base:
        on = f" on {base['datastore']}" if base["datastore"] != "unknown" else ""
        lines.append(f"baseline: {row_label(base)}{on}   (percentages are vs the baseline, lower is smaller)")
    else:
        lines.append(f"incomplete rows: baseline '{baseline}' has no results; showing absolute values only")

    # Say what the highlighting means, and name the winners outright: font weight is
    # the decoration, the tally line is the answer — it survives any renderer.
    wins = column_winners(rows)
    if wins:
        labels = {k: lbl for k, lbl, _ in METRICS}
        if marked:
            lines.append("bold = the smallest number in its column; Filesystem and Pods are not ranked "
                         "(a partition size and the requested burst are not results)")
        lines.append("smallest in each column: " + " · ".join(
            f"{labels[k]} {', '.join(sorted(w))}" for k, w in wins.items()))

    shape = next(iter(rows.values()), {})
    if shape.get("cpus") and shape.get("memory_mb"):
        lines.append(f"every VM: {shape['cpus']} vCPU / {shape['memory_mb']} MB RAM, "
                     f"{shape.get('window_min')}m {'load' if LOAD_MODE else 'idle'} window")

    # The datastore line is the one that decides whether this table is the blog's
    # comparison or something looser, so it is stated even when it is tidy.
    counts: dict[str, int] = defaultdict(int)
    for r in rows.values():
        counts[r["datastore"]] += 1
    summary = " · ".join(f"{k} ×{v}" for k, v in sorted(counts.items()))
    lines.append(f"datastores observed: {summary}")
    sqlite_distros = sorted({row_label(r) for r in rows.values() if r["datastore"].startswith("sqlite")})
    if sqlite_distros:
        lines.append(f"  the {', '.join(sqlite_distros)} row(s) run that distro's own default backend, which the "
                     "blog's criteria exclude — it ran \"control plane and etcd—or embedded etcd—on each node\" and "
                     "says SQLite builds were not tested. The like-for-like table is: "
                     "bench/report.py --datastore etcd")
    if "unknown" in counts:
        lines.append(f"  {counts['unknown']} row(s) have no observed datastore: written before the probe existed, "
                     "or the probe saw nothing. Do not quote the datastore column for them.")
    if datastore_filter == "etcd":
        have = {r["distro"] for r in rows.values()}
        absent = [d for d in ORDER if d not in have] + sorted(d for d in have - set(ORDER))
        if absent:
            lines.append("  no etcd-backed row measured yet for: " + ", ".join(absent)
                         + f" — get one with: bench/run.sh --distros={','.join(absent)} --datastore=etcd")
    # Talos is the row whose datastore may not be an observation: no shell, and the
    # machine API only tells us as much as it exposes. Say so rather than let it look
    # like the other six.
    unprobed = sorted({row_label(r) for r in rows.values() if not r.get("datastore_probed", True)})
    if unprobed:
        lines.append("datastore declared, not probed (no shell into the node): " + ", ".join(unprobed)
                     + " — Talos compiles etcd in and ships no Kine, so that label describes the image")
    mismatched = [row_label(r) for r in rows.values() if r.get("datastore_mismatch")]
    if mismatched:
        lines.append("datastore differed from what this mode asked for, or could not be determined: "
                     + ", ".join(sorted(set(mismatched))))
    mixed = [row_label(r) for r in rows.values() if r.get("mixed_datastores")]
    if mixed:
        lines.append("ONE distro averaged over two datastores, do not quote these: "
                     + ", ".join(sorted(set(mixed))))

    # Variants: rows that are not the pinned configuration. They belong in the table
    # (that is the point of measuring them) but never among the ordinary rows, and
    # never averaged with them.
    variants = [r for r in rows.values() if r.get("variant", "default") != "default"]
    if variants:
        lines.append("variant rows, not the pinned configuration — their own rows, never averaged with the default:")
        for r in sorted(variants, key=row_sort_key):
            why = []
            t = r.get("talos") or {}
            if r["distro"] == "talos" and t.get("dashboard"):
                why.append("dashboard " + t["dashboard"]
                           + (f", kernel args: {t['extra_kernel_args']}"
                              if t.get("extra_kernel_args") else ""))
            if r.get("overrides"):
                why.append("overrides " + ", ".join(r["overrides"]))
            if t.get("version"):
                why.append("talos " + t["version"]
                           + (f" (asked for {t['version_requested']})"
                              if t.get("version_requested") and t["version_requested"] != t["version"] else ""))
            lines.append(f"  {row_label(r)}" + (f" ({'; '.join(why)})" if why else ""))
        lines.append("  publish the pinned comparison alone with: bench/report.py --variant default")

    # Say what scraped the data. The stack is pinned, but a hand-started observer
    # is a real possibility and a node_exporter change moves metric names, which
    # moves columns — two rows measured by two different collectors are not one
    # comparison, and the table should admit that rather than hide it.
    if LOAD_MODE:
        digests = sorted({d for r in rows.values() for d in ((r.get("load") or {}).get("image_digests") or [])})
        images = sorted({(r.get("load") or {}).get("image") for r in rows.values() if (r.get("load") or {}).get("image")})
        lines.append("load table: pods applied at once after an untimed warmup pod; the window starts at the "
                     "LAST pod's Ready transition so the slowest scheduler cannot bank quiet minutes; "
                     "API polled every 10s during it; latencies from node-side timestamps only")
        if images:
            lines.append("load image: " + ", ".join(images))
        if digests:
            # Compare the content, not the spelling of where it came from: k0s mirrors
            # pause through its own registry, so its node reports the same sha256 under
            # a different prefix (docker.io/rancher/mirrored-pause vs registry.k8s.io/pause).
            # That is one payload; only a differing sha256 means the rows ran different bytes.
            ids = sorted({d.rsplit("@", 1)[-1] for d in digests})
            same = len(ids) == 1
            lines.append("image digests reported by the nodes: " + ", ".join(digests)
                         + (" — every row ran the same bytes" if same
                            else " — NOT identical across rows: the digests above differ; this is not one comparison")
                         + ("" if same or len(ids) == len(digests)
                            else " (same sha256, different registry mirror — still one payload)"))
        late = sorted({row_label(r) for r in rows.values() if (r.get("load") or {}).get("timed_out")})
        if late:
            lines.append("never fully scheduled — these rows' percentages describe a cluster stuck short of its "
                         "target, and their latencies are floors, not ceilings: " + ", ".join(late))

    broken = sorted({row_label(r) for r in rows.values() if (r.get("cni") or "") == "failed"})
    if broken:
        lines.append("CNI canary FAILED — a plain (non-hostNetwork) pod never reached Ready on these nodes, so these "
                     "numbers describe a control plane that cannot schedule work, not a working cluster: "
                     + ", ".join(broken))

    proms = sorted({str((r.get("observers") or {}).get("prometheus_as_run") or "—") for r in rows.values()})
    nes = sorted({str((r.get("observers") or {}).get("node_exporter_as_run") or "—") for r in rows.values()})
    if proms != ["—"] or nes != ["—"]:
        lines.append("observers: prometheus " + ", ".join(proms) + " · node_exporter " + ", ".join(nes))
        if len(proms) > 1 or len(nes) > 1:
            lines.append("  more than one observer build appears in this table — these rows are not one comparison")

    # Name the base OS where a row has one, from the node's own /etc/os-release. This
    # is the row a reader is most likely to assume about: "Kairos" is a wrapper, and the
    # operating system underneath it has changed since the post being compared to.
    bases = sorted({row_label(r) + " = " + (r.get("base_os") or r.get("os_release"))
                    for r in rows.values() if r.get("base_os") or r.get("os_release")})
    if bases:
        lines.append("base OS as the node reported it: " + ", ".join(bases))
        if any(r["distro"] == "kairos" for r in rows.values()):
            lines.append("  Kairos is a wrapper around a base OS plus a bundled Kubernetes; this row's base is Hadron, "
                         "the Kairos team's own musl+systemd distribution, which every amd64 ISO from v4.4.0 onward "
                         "ships. The Sidero post measured Kairos in July 2025, when releases offered ~90 ISOs across "
                         "Alpine/Ubuntu/Debian with k3s 1.30-1.32 — so its Kairos row is a different operating system, "
                         "not a different version of the same one.")

    # The harness-pinned etcd those rows answered the health check with, named
    # like the observers are: two rows whose etcd binaries differ are not one
    # comparison, and anyone matching these rows against the Sidero post (k3s
    # with --cluster-init) or against an earlier table needs to see what ran.
    ets = sorted({row_label(r) + " on etcd " + r["etcd_version"]
                  for r in rows.values() if r.get("etcd_version")})
    if ets:
        lines.append("standalone etcd (pinned binary, own process): " + ", ".join(ets))

    multi = [r for r in rows.values() if r["runs"] > 1]
    if multi:
        lines.append("averaged over multiple runs: "
                     + ", ".join(f"{row_label(r)} on {r['datastore']} x{r['runs']}" for r in multi))
    run_ids = {rid for r in rows.values() for rid in r["run_ids"]}
    if len(run_ids) > 1:
        lines.append(f"rows come from {len(run_ids)} different runs ({', '.join(sorted(run_ids))}) — "
                     "same host and pinned versions, but not the same hour")
    missing = [row_label(r) for r in rows.values() if any(r["metrics"][k]["mean"] is None for k, _, _ in METRICS)]
    if missing:
        lines.append(f"incomplete rows (no data for at least one metric): {', '.join(sorted(set(missing)))}")
    reboots = [row_label(r) for r in rows.values() if r.get("rebooted")]
    if reboots:
        lines.append("REBOOTED during the idle window, do not quote these: " + ", ".join(sorted(set(reboots))))
    blind = [(row_label(r), r["datastore"], r["up_coverage"]) for r in rows.values()
             if isinstance(r.get("up_coverage"), (int, float)) and r["up_coverage"] < 0.95]
    if blind:
        lines.append("scrape coverage below 95% (averaged over a partly blind window): "
                     + ", ".join(f"{d} on {ds} {c * 100:.0f}%" for d, ds, c in blind))
    return lines


# Highlighting. The question this whole harness exists to answer is "which distro
# is the smallest", so the table answers it itself: the smallest number in every
# measured column is wrapped in markers, and each renderer turns that into bold
# for its format. Two columns are deliberately not ranked — Filesystem records the
# partition the installer happened to make, not something the distro consumes
# (Kairos once reported 124 GB for a 6.4 GB install), and Pods is the burst size
# the harness asked for, identical by design. A "winner" in either would be an
# artifact of the harness, not a result.
MARK_ON, MARK_OFF = "\x01", "\x02"          # renderers translate; they never print
HIGHLIGHT_SKIP = {"disk_size_bytes", "pods"}
LATENCY_KEYS = ("apply_to_last_ready_seconds", "p95_pod_ready_seconds")


def column_winners(rows: dict[str, dict]) -> dict[str, set[str]]:
    """metric key -> the row labels holding the smallest value in that column.

    Only rows with a number can win, ties all win, and a column where every row
    ties is not highlighted at all — bold on every row says nothing. A row that
    never scheduled its burst is excluded from the latency columns: its number is
    a floor, not a latency, and letting it win would crown the failure the
    footer already names."""
    wins: dict[str, set[str]] = {}
    for key, _, _ in METRICS:
        if key in HIGHLIGHT_SKIP:
            continue
        vals: dict[str, float] = {}
        for r in rows.values():
            if key in LATENCY_KEYS and (r.get("load") or {}).get("timed_out"):
                continue
            v = (r.get("metrics") or {}).get(key, {}).get("mean")
            if isinstance(v, (int, float)):
                vals[row_label(r)] = float(v)
        if len(vals) < 2:
            continue
        best = min(vals.values())
        top = {lbl for lbl, v in vals.items() if v == best}
        if len(top) < len(vals):        # a uniform column has no story to tell
            wins[key] = top
    return wins


def _marked(text: str) -> str:
    return MARK_ON + text + MARK_OFF


def cells(r: dict, base: dict | None, sep: str = " ", wins: dict[str, set[str]] | None = None) -> list[str]:
    wins = wins or {}
    label = row_label(r)
    out = [label, str(r["kubernetes"]), r["datastore"]]
    for key, _, kind in METRICS:
        if key in LATENCY_KEYS + ("pods",):
            out.append(load_cell(r, key, base, win=label in wins.get(key, ())))
            continue
        v = r["metrics"][key]["mean"]
        b = base["metrics"][key]["mean"] if base else None
        txt = fmt(key, kind, v)
        if label in wins.get(key, ()):
            txt = _marked(txt)
        out.append(txt + pct(v, b).replace(" (", sep + "("))
    return out


HEADERS = ["distro", "kubernetes", "datastore"] + [label for _, label, _ in METRICS]
# 16 for kubernetes: v1.37.3+k3s1 is 14 chars and at 15 the next cell butts up
# against it. 20 for datastore: "etcd (k0s-managed)" is 18.
WIDTHS = [10, 16, 20] + [18] * len(METRICS)


def load_metric_value(r: dict, key: str):
    ld = r.get("load") or {}
    pr = ld.get("pod_ready_seconds") or {}
    if key == "apply_to_last_ready_seconds":
        return ld.get("apply_to_last_ready_seconds")
    if key == "p95_pod_ready_seconds":
        return pr.get("p95")
    if key == "pods":
        return ld.get("pods")
    return None


def load_cell(r: dict, key: str, base: dict | None, win: bool = False) -> str:
    """The three latency/count columns. Percentages against a baseline that timed
    out would compare two failures, so they are refused, not computed."""
    v = load_metric_value(r, key)
    b = load_metric_value(base, key) if base else None
    if key == "pods":
        ready = (r.get("load") or {}).get("pods_ready")
        txt = "—" if v is None else (f"{v}/{ready}" if ready != v else str(v))
        return txt + (" (timed out)" if (r.get("load") or {}).get("timed_out") else "")
    txt = human_seconds(v) if isinstance(v, (int, float)) else "—"
    if (r.get("load") or {}).get("timed_out"):
        return txt + " (timed out)"
    if win and txt != "—":
        txt = _marked(txt)
    if isinstance(v, (int, float)) and isinstance(b, (int, float)) and b > 0:
        pct = (v - b) / b * 100.0
        sign = "+" if pct >= 0 else ""
        txt += f"<br>({sign}{pct:.0f}%)"
    return txt


def table_rows(rows: dict[str, dict], baseline: str, sep: str) -> tuple[list[str], list[list[str]], dict | None]:
    """(headers, body, baseline) shared by every format: one sort, one cells(), one
    baseline, one set of column winners — three renderers disagreeing about ordering
    or about which cell is the smallest would be a silent bug."""
    base = baseline_row(rows, baseline)
    wins = column_winners(rows)
    body = [cells(r, base, sep=sep, wins=wins) for r in sorted(rows.values(), key=row_sort_key)]
    return HEADERS, body, base


def render_text(rows: dict[str, dict], baseline: str, datastore_filter: str | None = None) -> str:
    headers, body, base = table_rows(rows, baseline, " ")
    # ANSI bold only on a terminal: a table captured into a log file must not be
    # scattered with escape codes. Off a tty the winners are named in a footer line
    # instead (footer_notes does that when marked is false), so the answer is
    # present either way — styled on screen, spelled out in the log.
    marked = sys.stdout.isatty()

    def pad(cell: str, w: int) -> str:
        plain = cell.replace(MARK_ON, "").replace(MARK_OFF, "")
        shown = (cell.replace(MARK_ON, "\033[1m").replace(MARK_OFF, "\033[0m")
                 if marked else plain)
        return shown + " " * max(0, w - len(plain))

    lines = ["".join(pad(h, w) for h, w in zip(headers, WIDTHS)).rstrip(), "-" * 80]
    lines += ["".join(pad(c, w) for c, w in zip(row, WIDTHS)).rstrip() for row in body]
    lines.append("")
    lines += footer_notes(rows, baseline, base, datastore_filter, marked=marked)
    return "\n".join(lines)


def render_markdown(rows: dict[str, dict], baseline: str, datastore_filter: str | None = None) -> str:
    headers, body, base = table_rows(rows, baseline, "<br>")
    # A trophy, not just font weight: bold inside a dense markdown table is nearly
    # invisible (dark themes, percent suffixes crowding the cell), and "which is the
    # smallest" is the whole point of the page. The footer also spells the winners out
    # per column, so the answer survives even renderers that eat emoji or bold.
    out = ["| " + " | ".join(headers) + " |", "|" + "---|" * len(headers)]
    out += ["| " + " | ".join(c.replace(MARK_ON, "\U0001F3C6 **").replace(MARK_OFF, "**") for c in row) + " |"
            for row in body]
    out.append("")
    out += footer_notes(rows, baseline, base, datastore_filter)
    return "\n".join(out)


def render_html(rows: dict[str, dict], baseline: str, datastore_filter: str | None = None) -> str:
    import html as _html

    headers, body, base = table_rows(rows, baseline, " ")   # " " keeps cells plain text under escape()
    esc = _html.escape

    def cell(c: str) -> str:
        # escape() leaves the \x01/\x02 markers untouched, so the tags go in after
        # escaping and cannot be smuggled through a cell's own text
        return esc(c).replace(MARK_ON, "<b>").replace(MARK_OFF, "</b>")

    out = ["<table border=1 cellpadding=6 style='font-family:ui-monospace,monospace'>",
           "<tr>" + "".join(f"<th>{esc(h)}</th>" for h in headers) + "</tr>"]
    out += ["<tr>" + "".join(f"<td style='font-weight:600'>{cell(c)}</td>" if i == 0 else f"<td>{cell(c)}</td>"
                             for i, c in enumerate(row)) + "</tr>" for row in body]
    out.append("</table>")
    out.append("<p>" + "<br>".join(esc(l) for l in footer_notes(rows, baseline, base, datastore_filter)) + "</p>")
    return "\n".join(out)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--results", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "results"))
    ap.add_argument("--baseline", default="kubeadm")
    ap.add_argument("--format", choices=["text", "markdown", "json", "html"], default="text")
    ap.add_argument("--run-id", help="only these run ids (comma-separated; a table may span suites)")
    ap.add_argument("--distros", help="comma-separated subset")
    ap.add_argument("--datastore", choices=["any", "etcd", "sqlite"], default="any",
                    help="only rows whose node was observed running this backend "
                         "('etcd' is the blog's comparison)")
    ap.add_argument("--require-datastore", choices=["etcd", "sqlite"],
                    help="fail if any row in the table runs something else — use it before "
                         "publishing a table that claims to be like-for-like")
    ap.add_argument("--load", action="store_true",
                    help="the load table (bench/load.sh): same queries, window measured while the "
                         "cluster is occupied — plus all-Ready and p95 pod-latency columns")
    ap.add_argument("--variant", default="any",
                    help="'default' for the pinned configuration only (what you publish), 'any' (default) to "
                         "also show variant rows, or an exact variant label")
    args = ap.parse_args()

    global METRICS, HEADERS, WIDTHS
    global LOAD_MODE
    if args.load:
        LOAD_MODE = True
        METRICS = LOAD_METRICS
        HEADERS = ["distro", "kubernetes", "datastore"] + [label for _, label, _ in LOAD_METRICS]
        WIDTHS = [10, 16, 20] + [18] * len(LOAD_METRICS)

    want = [d.strip() for d in args.distros.split(",")] if args.distros else None
    raw = load(args.results, args.run_id, want, args.datastore, args.variant,
               phase="load" if args.load else "idle")
    if not raw:
        hint = f" in {args.results}"
        if args.datastore != "any":
            hint += f" with a {args.datastore}-backed datastore"
        if args.variant not in ("any",):
            hint += f" as variant '{args.variant}'"
        print(f"no results{hint} — run: make bench-suite"
              + (" (or bench/run.sh --load-only for load rows)" if args.load else ""), file=sys.stderr)
        return 1
    # Key includes the variant: two rows of one distro must stay addressable apart.
    rows = {f"{k[0]}|{k[1]}|{k[2]}": aggregate(runs) for k, runs in raw.items()}

    if args.require_datastore:
        bad = sorted({f"{row_label(r)} on {r['datastore']}" for r in rows.values()
                      if not r["datastore"].startswith(args.require_datastore)})
        if bad:
            print(f"--require-datastore {args.require_datastore}: these rows are not {args.require_datastore}: "
                  + ", ".join(bad), file=sys.stderr)
            return 1

    if args.format == "json":
        print(json.dumps(rows, indent=2, sort_keys=True))
    elif args.format == "markdown":
        print(render_markdown(rows, args.baseline, args.datastore))
    elif args.format == "html":
        print(render_html(rows, args.baseline, args.datastore))
    else:
        print(render_text(rows, args.baseline, args.datastore))
    return 0


if __name__ == "__main__":
    sys.exit(main())
