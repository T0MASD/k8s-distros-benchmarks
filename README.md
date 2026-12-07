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

All three tables run on identical 2 vCPU / 4 GB VMs, percentages against kubeadm,
prometheus `v3.16.0` / node_exporter `1.13.1`; idle rows average 240 samples, load rows
40, `up` coverage 1 on every row. Every `datastore` cell is what the node was **probed**
running, not what a flag asked for. The smallest number in each column carries 🏆 and
bold — `report.py` marks those itself and names the winners under every table; it does
not rank Filesystem (a partition size, not consumption) or the load table's Pods (the
burst it asked for).

**Re-measured baseline (2026-12-07).** The kubeadm rows below are new. The old ones were
taken while flannel was crash-looping — the Ubuntu image never loads `br_netfilter`, so
coredns and every ordinary pod sat in `ContainerCreating` behind a node that still
reported Ready, and the crash-loop retries were being banked as idle cost. The healthy
baseline moved: memory 816.5 → 842.9 MiB, CPU 1.42 → 1.52 %, disk I/O 358.2 → 112.9 MiB.
That moves every percentage against kubeadm — k3s's disk I/O flips from −33 % to +113 %,
k0s from −46 % to +70 %, Kairos's −70 % becomes a wash — while the shape (Talos smallest
on memory and disk) holds. Every leg now runs a CNI canary; the six idle rows still taken
on 20261205 (talos, k3s, k0s, rke2, canonical, kairos) carry their load legs' 49/49
scheduled pods as direct proof those clusters could run pods.

**As shipped** — each distro on its own defaults (`make bench-report`). Run ids
`20261205-071059`, plus `20261206-071118` (k3s) and `20261206-210703` (re-measured kubeadm).

| distro | kubernetes | datastore | Memory | CPU | Disk I/O | Network | Disk used |
|---|---|---|---|---|---|---|---|
| kubeadm | v1.37.3 | etcd (static pod) | 842.9 MiB | 1.52% | 112.9 MiB | 🏆 **3.4 MiB** | 3.8 GiB |
| talos | v1.37.3 | etcd (appliance service) | 🏆 **753.8 MiB** (−11%) | 2.09% (+38%) | 121.7 MiB (+8%) | 4.3 MiB (+27%) | 🏆 **1.3 GiB** (−67%) |
| k3s | v1.37.3+k3s1 | etcd | 1.1 GiB (+33%) | 1.61% (+6%) | 240.7 MiB (+113%) | 3.7 MiB (+9%) | 3.7 GiB (−4%) |
| k0s | v1.37.2+k0s | sqlite (kine) | 848.6 MiB (+1%) | 1.70% (+12%) | 192.5 MiB (+70%) | 13.6 MiB (+296%) | 3.7 GiB (−4%) |
| kairos | v1.37.2+k3s1 | sqlite (kine) | 890.3 MiB (+6%) | 🏆 **1.13%** (−26%) | 🏆 **106.7 MiB** (−6%) | 4.2 MiB (+23%) | 3.9 GiB (+3%) |
| rke2 | v1.37.3+rke2r1 | etcd | 1.4 GiB (+68%) | 4.07% (+168%) | 352.8 MiB (+212%) | 5.8 MiB (+71%) | 7.0 GiB (+83%) |
| canonical | v1.36.6 | etcd | 1.4 GiB (+71%) | 2.78% (+83%) | 390.7 MiB (+246%) | 16.5 MiB (+381%) | 6.0 GiB (+58%) |

*smallest in each column: Memory talos · CPU kairos · Disk I/O kairos · Network kubeadm · Disk used talos*

**On etcd everywhere** — the blog's comparison (`make bench-report-etcd`, which fails if
any row is not on etcd). Run ids `20261205-160906`, `20261206-012306` (k0s),
`20261206-071118` (k3s), `20261206-154108` (Kairos), `20261206-221909` (re-measured kubeadm).

| distro | kubernetes | datastore | Memory | CPU | Disk I/O | Network | Disk used |
|---|---|---|---|---|---|---|---|
| kubeadm | v1.37.3 | etcd (static pod) | 853.4 MiB | 1.52% | 124.2 MiB | 🏆 **3.4 MiB** | 3.8 GiB |
| talos | v1.37.3 | etcd (appliance service) | 🏆 **756.1 MiB** (−11%) | 2.05% (+35%) | 158.6 MiB (+28%) | 4.3 MiB (+27%) | 🏆 **1.3 GiB** (−67%) |
| k3s | v1.37.3+k3s1 | etcd | 1.1 GiB (+32%) | 1.61% (+6%) | 240.7 MiB (+94%) | 3.7 MiB (+9%) | 3.7 GiB (−4%) |
| k0s | v1.37.2+k0s | etcd | 897.6 MiB (+5%) | 1.74% (+15%) | 207.1 MiB (+67%) | 13.6 MiB (+296%) | 3.8 GiB (−2%) |
| kairos | v1.37.2+k3s1 | etcd | 948.9 MiB (+11%) | 🏆 **1.40%** (−8%) | 🏆 **8.7 MiB** (−93%) | 4.0 MiB (+18%) | 3.9 GiB (+2%) |
| rke2 | v1.37.3+rke2r1 | etcd | 1.4 GiB (+67%) | 4.52% (+197%) | 339.6 MiB (+173%) | 5.7 MiB (+66%) | 7.0 GiB (+83%) |
| canonical | v1.36.6 | etcd | 1.4 GiB (+73%) | 2.96% (+95%) | 365.1 MiB (+194%) | 16.5 MiB (+382%) | 6.0 GiB (+58%) |

*smallest in each column: Memory talos · CPU kairos · Disk I/O kairos · Network kubeadm · Disk used talos*

The shape held, the numbers did not: against the healthy baseline Talos is still smallest
on memory and disk, but its CPU tie with kubeadm was an artifact — kubeadm's old row was
measured while flannel crash-looped, which inflated every kubeadm column. Disk I/O now
reads honestly: Kairos's 8.7 MiB on etcd is the node's own block counter (~8.9 MB written,
0 read in the hour) and genuinely twelvefold below its own SQLite/Kine default; k3s, k0s,
RKE2 and Canonical all write more than kubeadm, not less.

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

**Occupied cluster** — `make bench-report-load`. The question this table answers: how
each distro's **own default backend** absorbs one identical pinned payload — 49 pods of
`registry.k8s.io/pause:3.10.2` (digest `f548e0e8…`, the same bytes on every node) applied
at once after an untimed warmup pull, measured for 10 minutes starting at the LAST pod's
Ready transition. Seven separate runs, `20261206-182755` through `20261207-001405`; no
row timed out, all seven scheduled 49/49.

| distro | kubernetes | datastore | Memory | CPU | Disk I/O | Network | Disk used | Load avg | All Ready | p95 pod-ready | Pods |
|---|---|---|---|---|---|---|---|---|---|---|---|
| kubeadm | v1.37.3 | etcd (static pod) | 1.2 GiB | 🏆 **4.09%** | 72.5 MiB | 36.9 MiB | 3.8 GiB | 🏆 **0.10** | 🏆 **5.0 s** | 🏆 **4.0 s** | 49 |
| talos | v1.37.3 | etcd (appliance service) | 🏆 **1.2 GiB** (−2%) | 4.78% (+17%) | 🏆 **27.0 MiB** (−63%) | 🏆 **4.4 MiB** (−88%) | 🏆 **1.3 GiB** (−67%) | 0.43 (+321%) | 6.0 s (+20%) | 5.0 s (+25%) | 49 |
| k3s | v1.37.3+k3s1 | etcd | 1.5 GiB (+24%) | 5.80% (+42%) | 89.3 MiB (+23%) | 38.1 MiB (+3%) | 3.7 GiB (−4%) | 0.28 (+175%) | 🏆 **5.0 s** (+0%) | 🏆 **4.0 s** (+0%) | 49 |
| k0s | v1.37.2+k0s | sqlite (kine) | 1.3 GiB (+4%) | 5.39% (+32%) | 71.4 MiB (−1%) | 35.5 MiB (−4%) | 3.7 GiB (−5%) | 1.24 (+1104%) | 6.0 s (+20%) | 🏆 **4.0 s** (+0%) | 49 |
| kairos | v1.37.2+k3s1 | sqlite (kine) | 1.3 GiB (+9%) | 5.53% (+35%) | 102.6 MiB (+42%) | 38.0 MiB (+3%) | 3.9 GiB (+3%) | 0.83 (+703%) | 6.0 s (+20%) | 5.0 s (+25%) | 49 |
| rke2 | v1.37.3+rke2r1 | etcd | 1.8 GiB (+48%) | 7.67% (+87%) | 101.9 MiB (+41%) | 58.7 MiB (+59%) | 7.0 GiB (+82%) | 0.65 (+533%) | 8.0 s (+60%) | 8.0 s (+100%) | 49 |
| canonical | v1.36.6 | etcd | 1.9 GiB (+56%) | 7.33% (+79%) | 105.6 MiB (+46%) | 42.5 MiB (+15%) | 6.0 GiB (+57%) | 0.82 (+692%) | 10.0 s (+100%) | 9.0 s (+125%) | 49 |

*smallest in each column: Memory talos · CPU kubeadm · Disk I/O talos · Network talos ·
Disk used talos · Load avg kubeadm · All Ready k3s, kubeadm · p95 pod-ready k0s, k3s, kubeadm*

kubeadm and k3s bring the crowd up in 5 s, Talos/k0s/Kairos in 6, RKE2 in 8, Canonical in
10 — two thirds of a 20 GB VM's worth of scheduler, not the same product. Under load
Talos stays the quietest node by far (a quarter of kubeadm's disk I/O, an eighth of its
network); k0s carries the highest load average, a Kine-polling signature. RKE2 and
Canonical pay for the burst in RAM and CPU. Every idle row also has a variant view:
`bench/report.py --distros=talos` shows the dashboard row (+36 MiB, +0.5 CPU pt over the
dashboard-off pin) and the `v1.15.0-beta.0` row (−8 MiB, exploratory, never averaged).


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
