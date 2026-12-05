#!/usr/bin/env python3
"""A stand-in node_exporter for testing the measurement path without a VM.

Serves the same metric names the real collector does, with counters that move,
so collect.sh's increase()/avg_over_time() queries return something real. Used
by bench/selftest.sh to prove that provisioning -> scrape -> collect -> report
works end to end on a machine where booting seven VMs would take all day.

    bench/observe/fake-exporter.py --port 9110 --distro k3s --seed 3

Deliberately NOT shipped with real numbers: every value here is synthetic.
"""
from __future__ import annotations

import argparse
import random
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

START = time.time()


class Handler(BaseHTTPRequestHandler):
    distro = "fake"
    rng = random.Random(0)

    def log_message(self, *a):  # keep the test output readable
        pass

    def do_GET(self):  # noqa: N802
        if self.path.split("?")[0] not in ("/metrics", "/"):
            self.send_error(404)
            return
        t = time.time() - START
        r = self.rng
        lines: list[str] = []

        def emit(name: str, value: float, labels: dict[str, str] | None = None) -> None:
            lbl = {"job": "node-exporter", **(labels or {})}
            s = ",".join(f'{k}="{v}"' for k, v in lbl.items())
            lines.append(f"{name}{{{s}}} {value!r}")

        # cpu: four modes per core, counters that advance at different rates
        for cpu in range(4):
            for mode, rate in (("user", 0.35), ("system", 0.12), ("idle", 3.4), ("iowait", 0.01)):
                emit("node_cpu_seconds_total", t * rate + r.random(),
                     {"cpu": str(cpu), "mode": mode, "distro": self.distro})
        # memory: 4 GiB total, ~1.1 GiB in use
        emit("node_memory_MemTotal_bytes", 4 * 1024**3, {"distro": self.distro})
        emit("node_memory_MemFree_bytes", 1.4 * 1024**3, {"distro": self.distro})
        emit("node_memory_Buffers_bytes", 0.2 * 1024**3, {"distro": self.distro})
        emit("node_memory_Cached_bytes", 1.3 * 1024**3, {"distro": self.distro})
        # disk io: counters
        emit("node_disk_read_bytes_total", t * 2.4 * 1024**2, {"device": "vda", "distro": self.distro})
        emit("node_disk_written_bytes_total", t * 0.7 * 1024**2, {"device": "vda", "distro": self.distro})
        # network
        emit("node_network_receive_bytes_total", t * 60 * 1024, {"device": "eth0", "distro": self.distro})
        emit("node_network_transmit_bytes_total", t * 25 * 1024, {"device": "eth0", "distro": self.distro})
        # filesystem: an 8 GiB install on a 20 GiB disk. The tmpfs and overlay
        # series are here on purpose — collect.sh's disk queries must exclude
        # them, and if that allowlist ever breaks the selftest's disk numbers
        # change, which is the only way anyone notices.
        emit("node_filesystem_size_bytes", 20 * 1024**3,
             {"device": "/dev/vda1", "mountpoint": "/", "fstype": "ext4", "distro": self.distro})
        emit("node_filesystem_avail_bytes", 12 * 1024**3,
             {"device": "/dev/vda1", "mountpoint": "/", "fstype": "ext4", "distro": self.distro})
        emit("node_filesystem_size_bytes", 4 * 1024**3,
             {"device": "/dev/vda6", "mountpoint": "/var", "fstype": "xfs", "distro": self.distro})
        emit("node_filesystem_avail_bytes", 3 * 1024**3,
             {"device": "/dev/vda6", "mountpoint": "/var", "fstype": "xfs", "distro": self.distro})
        emit("node_filesystem_size_bytes", 2 * 1024**3,
             {"device": "tmpfs", "mountpoint": "/run", "fstype": "tmpfs", "distro": self.distro})
        emit("node_filesystem_size_bytes", 1024**3,
             {"device": "overlay", "mountpoint": "/var/lib/containerd", "fstype": "overlay",
              "distro": self.distro})
        emit("node_load1", 0.08 + 0.02 * r.random(), {"distro": self.distro})
        emit("node_boot_time_seconds", START, {"distro": self.distro})
        emit("node_uname_info", 1,
             {"nodename": self.distro, "release": "6.12.0-fake", "sysname": "Linux",
              "machine": "x86_64", "distro": self.distro})
        # Real exporters emit this, and collect.sh now records which node_exporter
        # built the row — the metric names, and so every column, are its choice. The
        # fake one has to serve it or the selftest would only ever exercise the
        # "unknown" branch of that recording.
        emit("node_exporter_build_info", 1,
             {"version": "1.13.1-fake", "branch": "selftest", "goarch": "amd64",
              "goos": "linux", "distro": self.distro})

        body = ("\n".join(lines) + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=9110)
    ap.add_argument("--distro", default="fake")
    ap.add_argument("--seed", type=int, default=0)
    args = ap.parse_args()
    Handler.distro = args.distro
    Handler.rng = random.Random(args.seed)
    srv = ThreadingHTTPServer(("0.0.0.0", args.port), Handler)
    print(f"fake node_exporter for {args.distro} on :{args.port}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
