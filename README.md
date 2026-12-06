# Kubernetes distro resource benchmark

Which Kubernetes distribution uses the fewest resources? This repository automates
the comparison from the [Sidero Labs blog
post](https://www.siderolabs.com/blog/which-kubernetes-is-the-smallest): identical
2 vCPU / 4 GB / 20 GB VMs, distro defaults, one pinned Kubernetes minor, measured by
`node_exporter` + Prometheus while idle — and, with `--load`, while occupied.

| distro | installed by | on |
|---|---|---|
| `kubeadm` | `kubeadm init` + Flannel | Ubuntu 24.04 |
| `talos` | Image Factory installer, `talosctl apply-config`, `bootstrap` | Talos (dashboard off — Sidero's own deviation) |
| `k3s` | official script, on the harness's own standalone etcd (`bench-etcd.service`) | Ubuntu 24.04 |
| `k0s` | official script | Ubuntu 24.04 |
| `rke2` | official script | Ubuntu 24.04 |
| `canonical` | `snap install k8s --channel=…` | Ubuntu 24.04 |
| `kairos` | live ISO → `kairos-agent manual-install`, k3s bundled | Hadron (Kairos' musl+systemd base since v4.4.0) |

All single-node-capable (the blog's inclusion rule), all on one Kubernetes minor.

## The numbers

Both tables are 60 idle minutes per distro on identical 2 vCPU / 4 GB VMs, percentages
against kubeadm, 240 samples per row, `up` coverage 1, prometheus `v3.16.0` /
node_exporter `1.13.1`. Every `datastore` cell is what the node was **probed** running,
not what a flag asked for. In each column the smallest number is bold — `report.py`
marks those itself, and does not rank Filesystem (a partition size, not consumption)
or the load table's Pods (the burst it asked for).

**Being re-measured (2026-12-06):** the kubeadm rows below were taken before the harness
loaded `br_netfilter`, which flannel needs — its agent was crash-looping, and coredns and
every ordinary pod sat in `ContainerCreating` behind a node that still reported Ready.
The exporter is host-networked, so the idle numbers looked healthy and were not. Each
leg now runs a CNI canary (one ordinary pod must reach Ready before the window opens),
the row records the answer, and the table names any row that failed it. Numbers from the
re-run will replace these; the shape of the comparison is not expected to change, but
kubeadm's absolute values may rise, which moves every percentage against it.

**As shipped** — each distro on its own default backend (`make bench-report`). Run ids
`20261205-071059`, plus `20261206-071118` for k3s.


| distro | kubernetes | datastore | Memory | CPU | Disk I/O | Network | Disk used |
|---|---|---|---|---|---|---|---|
| kubeadm | v1.37.3 | etcd (static pod) | 816.5 MiB | 1.42% | 358.2 MiB | **3.2 MiB** | 3.8 GiB |
| talos | v1.37.3 | etcd (appliance service) | **753.8 MiB** (−8%) | 2.09% (+47%) | 121.7 MiB (−66%) | 4.3 MiB | **1.3 GiB** (−67%) |
| k3s | v1.37.3+k3s1 | etcd | 1.1 GiB (+38%) | 1.61% (+13%) | 240.7 MiB (−33%) | 3.7 MiB | 3.7 GiB |
| k0s | v1.37.2+k0s | sqlite (kine) | 848.6 MiB (+4%) | 1.70% (+19%) | 192.5 MiB (−46%) | 13.6 MiB (+326%) | 3.7 GiB |
| kairos | v1.37.2+k3s1 | sqlite (kine) | 890.3 MiB (+9%) | **1.13%** (−21%) | **106.7 MiB** (−70%) | 4.2 MiB | 3.9 GiB |
| rke2 | v1.37.3+rke2r1 | etcd | 1.4 GiB (+73%) | 4.07% (+186%) | 352.8 MiB (−2%) | 5.8 MiB | 7.0 GiB (+82%) |
| canonical | v1.36.6 | etcd | 1.4 GiB (+77%) | 2.78% (+96%) | 390.7 MiB (+9%) | 16.5 MiB (+417%) | 6.0 GiB |

**On etcd everywhere** — the blog's comparison (`make bench-report-etcd`, which fails if
any row is not on etcd). Run ids `20261205-160906`, `20261206-012306` (k0s),
`20261206-071118` (k3s), `20261206-154108` (Kairos).

| distro | kubernetes | datastore | Memory | CPU | Disk I/O | Network | Disk used |
|---|---|---|---|---|---|---|---|
| kubeadm | v1.37.3 | etcd (static pod) | 808.6 MiB | 1.94% | 352.6 MiB | **3.2 MiB** | 3.8 GiB |
| talos | v1.37.3 | etcd (appliance service) | **756.1 MiB** (−6%) | 2.05% (+5%) | 158.6 MiB (−55%) | 4.3 MiB (+36%) | **1.3 GiB** (−67%) |
| k3s | v1.37.3+k3s1 | etcd | 1.1 GiB (+39%) | 1.61% (−17%) | 240.7 MiB (−32%) | 3.7 MiB (+17%) | 3.7 GiB (−4%) |
| k0s | v1.37.2+k0s | etcd | 897.6 MiB (+11%) | 1.74% (−10%) | 207.1 MiB (−41%) | 13.6 MiB (+326%) | 3.8 GiB (−2%) |
| kairos | v1.37.2+k3s1 | etcd | 948.9 MiB (+17%) | **1.40%** (−28%) | **8.7 MiB** (−98%) | 4.0 MiB (+27%) | 3.9 GiB (+2%) |
| rke2 | v1.37.3+rke2r1 | etcd | 1.4 GiB (+76%) | 4.52% (+132%) | 339.6 MiB (−4%) | 5.7 MiB (+79%) | 7.0 GiB (+82%) |
| canonical | v1.36.6 | etcd | 1.4 GiB (+83%) | 2.96% (+52%) | 365.1 MiB (+4%) | 16.5 MiB (+418%) | 6.0 GiB (+58%) |

Talos is the smallest on the two columns that matter for edge nodes — resident memory
and disk — and roughly ties kubeadm on CPU once its dashboard is off. RKE2 is the
heaviest on every column. Kairos's 8.7 MiB of idle disk I/O is the node's own block
counter (`vda`, ~8.9 MB written, 0 read in the hour): the same ISO on its default
SQLite/Kine reported 106.7 MiB, so pointing the bundled k3s at a standalone etcd cut
idle writes about twelvefold.

Read [bench/README.md](bench/README.md) before quoting any of it. Limits scripting
cannot fix: Canonical runs v1.36.6 because the snap store has no 1.37 stable track, and
gets 4 GB though it recommends 8; k0s and Kairos trail one patch because upstream has
not published 1.37.3; QEMU user-mode networking makes the network column comparable
only within this harness; and each distro keeps its own default CNI, which is a real
variable in the CPU and network columns.

One deliberate deviation from the blog: **no row runs embedded etcd.** The blog permits
"or embedded etcd"; k3s and Kairos instead run a pinned etcd binary as its own service,
because an etcd inside the k3s process is not comparable with the rows where etcd
stands alone. The measured price of that choice (k3s, default mode): about +32 MiB RAM,
+13% disk I/O and +45 MiB on disk, with CPU ~0.2 pt lower. The `--cluster-init` rows are
kept in `bench/results/archive/`, never averaged.


## Run it

```bash
make deps                # host tool check (needs /dev/kvm, docker, ~25 GB for VM disks)
make versions-refresh    # resolve every version from versions.conf
make bench-observe       # Prometheus :9090 + Grafana :3000 (admin/admin)
make bench-images        # golden base images, size + sha verified
make bench-selftest      # no VMs: proves scrape -> query -> collect -> report
make bench-quick         # short windows, ~3-4h
make bench-suite         # as shipped, 60 idle minutes each, ~9-10h
make bench-suite-etcd    # the blog's comparison: every node on etcd
make bench-load-suite    # under load: 50 pinned pause pods, 10 min each, ~3.5h
make bench-report        # the table, as percentages vs kubeadm
make bench-report-etcd   # that table, and fail if any row is not on etcd
make bench-report-load   # the load table
make bench-teardown  make bench-clean
```

`make bench-quick` first — a window is only valid if nothing else touched the host.
One leg at a time when debugging:

```bash
bench/provision.sh k3s;  bench/collect.sh k3s --window 15;  bench/report.py
bench/vm.sh logs k3s
```

`bench/results/<distro>-<run>.json` is the machine-readable record of every window,
including how much of it Prometheus could actually see.

## Versions

Everything version-shaped is in [`versions.conf`](versions.conf); nothing else
hardcodes a tag. `auto` resolves from upstream on every `make versions-refresh`; an
exact value pins it verbatim, which is how you re-measure an old run. `K8S_MINOR` is
the knob that matters most, and each row prints the version its node really reported.
The instruments are pinned the same way, because a collector that changes between
runs changes the numbers. `versions.env` and `versions.lock.json` are generated —
commit `versions.conf`, not those.

## Layout

```
versions.conf            every version + URL intent
Makefile                 versions, deps, VM lab, bench-* targets
bench/README.md          criteria, fairness rules, known limits — read this
bench/                   lib.sh  vm.sh  provision.sh + provision/  collect.sh  load.sh
                         report.py  run.sh  selftest.sh  observe/  results/
```

`images/`, `bench/.state/`, `bench/results/` and the generated version files are
gitignored.

## Origin

Grew out of a Makefile-based QEMU lab for booting immutable distros; that lab
(`flatcar-*`, `fcos-*`, `kairos-*`, `nix-*`, `talos-*`, `microos-*`) is still in the
Makefile, but its ISOs, Ignition seeds and SSH keys are deliberately not here, so
those targets are inert in a fresh clone. The benchmark does not touch them. Method
and metric selection follow Sidero Labs' published comparison; the numbers here are
this harness's own and are not affiliated with or endorsed by them.
