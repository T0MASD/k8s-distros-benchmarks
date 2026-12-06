# Kubernetes distro resource benchmark

Which Kubernetes distribution uses the fewest resources? This repository
automates the comparison from the [Sidero Labs blog
post](https://www.siderolabs.com/blog/which-kubernetes-is-the-smallest): every
distro gets an identical VM, its own defaults, one hour of sitting idle, and the
same `node_exporter` + Prometheus measurements — CPU, memory, disk I/O, network
I/O and disk usage.

Seven distros, one pinned Kubernetes version:

| distro | how it is installed | OS under it |
|---|---|---|
| `kubeadm` | `kubeadm init` + Flannel (its documented CNI) | Ubuntu 24.04 |
| `talos` | metal ISO from an Image Factory schematic, `talosctl apply-config`, `bootstrap` | Talos (dashboard disabled — the one deviation Sidero also make) |
| `k3s` | official script, pointed at the harness's own standalone etcd on the node (`bench-etcd.service`, pinned `ETCD_VERSION`) | Ubuntu 24.04 |
| `k0s` | official script | Ubuntu 24.04 |
| `rke2` | official script | Ubuntu 24.04 |
| `canonical` | `snap install kubelet --channel=…` | Ubuntu 24.04 |
| `kairos` | live ISO → `kairos-agent manual-install`, k3s bundled | Hadron (Kairos' own musl+systemd base since v4.4.0) |

All are single-node-capable — that is the blog's inclusion rule — and every one
runs the same Kubernetes minor, so the rows are comparable.

## What you need

A Linux host with KVM (`/dev/kvm`), 4 GB of free RAM per VM (the VMs are 2 vCPU /
4096 MB and run one at a time), about 1.5 GB for the downloaded base images and
room for ~25 GB of VM disks — `bench/.state/*/disk.qcow2` declares 20 GB each and
is thin-provisioned, so what it costs is what each distro actually writes: measured
at 1.0 GB (Talos) to 6.0 GB (RKE2), 23 GB for all seven together. `make deps`
checks the tools and tells you what to install:

- required: `qemu-system-x86_64`, `curl`, `jq`, `python3`, `make`
- for the benchmark: `docker` (Prometheus + Grafana), `ssh`/`scp`, `talosctl`,
  `mkisofs`/`genisoimage` (cloud-init and Ignition seed ISOs)

On NixOS, `nix develop` gives you a shell with all of it (`flake.nix`).

## Run it

```bash
make deps                # host tool check, with install hints
make versions-refresh    # resolve every version from versions.conf
make bench-observe       # Prometheus :9090 + Grafana :3000
make bench-images        # golden base images (size + sha verified)
make bench-selftest      # no VMs: proves scrape -> query -> collect -> report
make bench-quick         # short windows: proves the real path, ~3-4h
make bench-suite         # the comparison as shipped, 60 idle minutes each, ~9-10h
make bench-suite-etcd    # the blog's comparison: every node on etcd
make bench-load-suite    # the same clusters under load: 50 pinned pause pods, 10 min each, ~3.5h
make bench-report        # the table, as percentages vs kubeadm
make bench-report-etcd   # that table, and fail if any row is not on etcd
make bench-report-load   # the load table (bench/report.py --load)
make bench-teardown      # stop the VMs and the observers
make bench-clean         # reclaim ~25 GB of thin VM disks (results are kept)
```

`make bench-quick` first. It runs the whole thing with 5 minutes of settle and
15 of idle per distro, so you find out in an afternoon whether your host is
ready for the real 10+60 minute run — and a measurement window is only valid if
nothing else was using the machine during it, so schedule it accordingly.

Individual legs run too, which is how you debug one distro:

```bash
bench/provision.sh k3s          # install + wait for Ready + deploy the exporter
bench/collect.sh k3s --window 15
bench/report.py --baseline kubeadm
bench/vm.sh logs k3s            # qemu.log + serial.log + install logs
```

Grafana is at http://localhost:3000 (admin/admin) with a comparison dashboard
already provisioned; `bench/results/<distro>-<run>.json` is the machine-readable
record of every window, including how much of that window Prometheus was
actually able to see.

## Two tables, because there are two fair questions

The blog measures "control plane and etcd—or embedded etcd—on each node" and says
SQLite builds were not tested. Installing each distro the easy way does not always
obey that: `k0s install controller --single` runs its API server on SQLite behind
Kine, and so does the k3s Kairos bundles. RKE2 does obey it — a flagless
`rke2 server` starts its own standalone etcd, which is what the blog says and not
what the RKE2 datastore docs led this harness to claim first. And the harness
declines one permission the blog grants: **no row runs embedded etcd.** The k3s
legs (both tables) and the Kairos etcd leg run a version-pinned etcd binary as
its own `bench-etcd.service` and connect k3s to it over loopback TLS — embedded
etcd hides the datastore inside the k3s process, which breaks memory, disk-I/O
and "what does this node run" accounting against every row where etcd stands
alone (`bench/provision/standalone-etcd.sh`; the rows measured with
`--cluster-init` are kept under `bench/results/archive/`, not averaged in).
So the harness can answer both questions instead of picking one and letting you guess which you got:

| | |
|---|---|
| `make bench-suite` → `make bench-report` | each distro on its own default backend — what `curl \| sh` costs you |
| `make bench-suite-etcd` → `make bench-report-etcd` | every node on etcd — the blog's comparison, and the report step fails if any row is not |

Every row carries the datastore its node was **observed** running — a probe of the
node for a SQLite file, an etcd manifest, an etcd process and a listening 2379,
not a guess from the flag that was passed — and rows are keyed on distro *and*
datastore, so a SQLite run and an etcd run of the same distro are two rows and are
never averaged together. Only `k0s` and `kairos` change between the modes (RKE2 ships a
standalone etcd already), so if you have the first table, the second is
`bench/run.sh --distros=k0s,kairos --datastore=etcd` away (~2.5h), not another nine
hours.

There is no SQLite-normalised table on offer: Talos compiles etcd into its own
binary with no Kine path, and Canonical removed the `k8s-dqlite` backend in 1.36.
[bench/README.md](bench/README.md#datastores-two-tables-because-there-are-two-fair-questions)
has the per-distro detail.

## Keeping the versions current

Everything version-shaped lives in one file, [`versions.conf`](versions.conf),
and nothing else in the tree hardcodes a tag.

```bash
make versions           # what is resolved right now, live or pinned
make versions-refresh   # re-query every upstream
make versions-check     # fail if any upstream moved since the lock file
```

A value of `auto` is resolved from the distro's own release metadata on every
refresh; putting an exact version there pins it, verbatim and without a network
call, which is how you reproduce an old run. `K8S_MINOR` is the one knob that
matters most: it is the Kubernetes minor every distro is asked to run, and the
version each node *actually* reports is recorded in the result and printed in the
report — so a distro that trails the pin is visible rather than silently
compared. The measurement stack is pinned the same way (`PROMETHEUS_VERSION`,
`GRAFANA_VERSION`, `NODE_EXPORTER_VERSION`) because a collector that changes
between runs changes the numbers.

`versions.env` and `versions.lock.json` are generated from it. Commit
`versions.conf`, not those.

## Layout

```
versions.conf            every version + URL intent: the only version file
Makefile                 versions, deps, VM lab targets, bench-* targets
flake.nix                nix develop shell
bench/
  README.md              criteria, fairness rules, known limits — read this
  resolve-versions.sh    versions.conf -> versions.env + versions.lock.json
  check-deps.sh          host tool check
  fetch-images.sh        golden base images into images/
  vm.sh                  detached QEMU lifecycle: up/down/reset/status/logs
  provision.sh           per-distro phases: pre -> install -> ready -> observe
  provision/             one installer per distro, plus the shared Ubuntu base
  collect.sh             Prometheus queries for one window -> results/*.json
  load.sh                the occupied-cluster window: pod burst, then a load-phase row
  report.py              the comparison table (text, markdown, html, json)
  run.sh                 whole suite, sequential or parallel, N runs, --load
  selftest.sh            the measurement path with fake exporters, no VMs
  observe/               Prometheus, Grafana, the node-exporter manifest
```

`images/`, `bench/.state/`, `bench/results/` and the generated version files are
gitignored: they are rebuildable and large.

## Before you publish numbers from this

Read [bench/README.md](bench/README.md). It states the fairness rules (one CPU
and memory shape for all seven, the same exporter manifest everywhere, no SSH
during the idle window, apt timers and unattended-upgrades masked on the Ubuntu
base) and the limits that are not fixable by scripting — QEMU user-mode networking
makes the network column comparable only within a run, `canonical` wants 8 GB of
RAM and gets 4 like everyone else, and a single idle hour on a shared host is a
noisy measurement. Three runs and the spread column are the honest way to quote
it.

## Origin

Grew out of a Makefile-based QEMU lab for booting immutable distros one at a
time. That lab (the `flatcar-*`, `fcos-*`, `kairos-*`, `nix-*`, `talos-*` and
`microos-*` targets) is still in the Makefile but its ISOs, Ignition seeds and
SSH keys are deliberately not in this repository, so those targets are inert
here — see [.gitignore](.gitignore). The benchmark does not touch any of it.

Method and metric selection follow Sidero Labs' published comparison; the
numbers this harness produces are its own and are not affiliated with or
endorsed by them.
