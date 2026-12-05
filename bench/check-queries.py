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
DASHBOARDS = list((HERE / "observe" / "grafana" / "dashboards").glob("*.json"))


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

    if problems:
        for p in problems:
            print(f"query drift: {p}", file=sys.stderr)
        print("\nFix the dashboard to match bench/collect.sh (collect.sh is the source of truth "
              "because it produces bench/results/*.json).", file=sys.stderr)
        return 1
    print(f"dashboard selectors match collect.sh ({DASHBOARDS[0].name}: FS_MOUNTS and NET_DEV identical)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
