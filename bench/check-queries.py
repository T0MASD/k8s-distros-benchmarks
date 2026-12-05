#!/usr/bin/env python3
"""Keep the table and the dashboards asking the same questions.

collect.sh produces bench/results/*.json and Grafana renders the same series from
Prometheus. Both filter the raw node_exporter output — which filesystems count as
"the install", which interfaces count as "network" — and if those two filters drift
apart the report and the dashboard quietly describe different measurements, which
is the kind of bug nobody notices until someone quotes a number from the wrong one.

So the selectors live in collect.sh (the thing that produces the published
numbers) and this script asserts the dashboard contains them verbatim. Run from
CI and from bench/selftest.sh.
"""
from __future__ import annotations

import json
import pathlib
import re
import sys

HERE = pathlib.Path(__file__).resolve().parent
COLLECT = HERE / "collect.sh"
PROM_CONFIG = HERE / "observe" / "prometheus.yml"
DASHBOARDS = list((HERE / "observe" / "grafana" / "dashboards").glob("*.json"))


def queried_metrics() -> set[str]:
    """Metric names collect.sh asks Prometheus for (comments stripped, so the
    prose about why node_boot_time_seconds matters does not become a query)."""
    lines = [l for l in COLLECT.read_text().splitlines() if not l.lstrip().startswith("#")]
    return set(re.findall(r"\bnode_[a-z0-9_]+\b", "\n".join(lines)))


def dropped_name_patterns() -> list[str]:
    """Regexes prometheus.yml drops by __name__.

    Parsed rather than yaml-loaded because the harness requires no yaml module: the
    file is small, the shape is fixed, and a parse that quietly returns [] would
    make this check useless in exactly the way it exists to catch — so an
    unparseable drop rule is an error, not a skip.
    """
    text = PROM_CONFIG.read_text()
    rules = re.split(r"\n\s*- ", text)
    patterns: list[str] = []
    for block in rules:
        if "action: drop" not in block:
            continue
        if not re.search(r"source_labels:\s*\[\s*__name__\s*\]", block):
            continue
        m = re.search(r"regex:\s*['\"]?([^'\"\n]+)['\"]?", block)
        if not m:
            raise SystemExit(f"{PROM_CONFIG.name}: a drop rule on __name__ with no regex — "
                             "this check cannot see what it drops")
        patterns.append(m.group(1).strip())
    return patterns


def selector(source: str, name: str) -> str:
    m = re.search(rf"^{name}='(.*)'$", source, re.M)
    if not m:
        raise SystemExit(f"collect.sh: no {name}='...' assignment — where did the filter go?")
    return m.group(1)


def main() -> int:
    src = COLLECT.read_text()
    fs = selector(src, "FS_MOUNTS")
    net = selector(src, "NET_DEV")
    if not DASHBOARDS:
        print("no dashboards found — nothing to compare", file=sys.stderr)
        return 1

    problems: list[str] = []
    for path in DASHBOARDS:
        dash = json.loads(path.read_text())
        exprs = [t.get("expr", "") for p in dash.get("panels", []) for t in p.get("targets", [])]
        disk = [e for e in exprs if "node_filesystem_size_bytes" in e]
        netq = [e for e in exprs if "node_network_receive_bytes_total" in e]
        if not disk:
            problems.append(f"{path.name}: no filesystem-size panel")
        elif not any(fs in e for e in disk):
            problems.append(f"{path.name}: filesystem panel does not use collect.sh's FS_MOUNTS\n    want: {fs}")
        if not netq:
            problems.append(f"{path.name}: no network panel")
        elif not any(net in e for e in netq):
            problems.append(f"{path.name}: network panel does not use collect.sh's NET_DEV\n    want: {net}")

    # A metric dropped in prometheus.yml is invisible to collect.sh, and an empty
    # result there does not look like an error — it looks like a very idle node.
    # This rule has already bitten once (node_exporter_build_info was dropped as
    # "collector bookkeeping" while collect.sh had started reading it for provenance).
    queried = queried_metrics()
    drops = dropped_name_patterns()
    for pat in drops:
        hit = sorted(m for m in queried if re.fullmatch(pat, m))
        if hit:
            problems.append(
                f"{PROM_CONFIG.name} drops metrics collect.sh queries (regex: {pat}): {', '.join(hit)} — "
                "those queries return nothing, which reads as an idle node rather than as a bug")

    if problems:
        for p in problems:
            print(f"query drift: {p}", file=sys.stderr)
        if any("panel" in p for p in problems):
            print("\nFix the dashboard to match bench/collect.sh (collect.sh is the source of truth "
                  "because it produces bench/results/*.json).", file=sys.stderr)
        else:
            print("\nFix bench/observe/prometheus.yml: a metric collect.sh queries has to survive the "
                  "scrape config, otherwise the row silently reports it as zero.", file=sys.stderr)
        return 1
    print(f"dashboard selectors match collect.sh ({DASHBOARDS[0].name}: FS_MOUNTS and NET_DEV identical; "
          f"{len(queried)} queried metrics clear of {len(drops)} drop rules)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
