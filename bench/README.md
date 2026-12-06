# Which Kubernetes distribution uses the fewest resources?

An automated re-run of the method in [Which Kubernetes is the
smallest?](https://www.siderolabs.com/blog/which-kubernetes-is-the-smallest):
identical VMs, one Kubernetes version, each distro installed from factory state,
then left idle for an hour and measured with `node_exporter` scraped by
Prometheus.

```
distro     kubernetes   memory        cpu       disk i/o      network       disk used
kubeadm    v1.37.3      1.1 GiB       1.83%     1.2 GiB       480 MiB       8.1 GiB
talos      v1.37.3      1.0 GiB (-6%) 1.9% (+4%) 620 MiB (-48%) ...
```

## What is measured

The blog's five metrics, averaged or totalled over the idle window, with disk
split into two columns (see below), all from `bench/collect.sh`:

| Column | PromQL source |
|---|---|
| Memory | `avg_over_time(MemTotal) − avg_over_time(MemFree) − avg_over_time(Buffers) − avg_over_time(Cached)` — the blog's definition of "in use" |
| CPU | `sum(increase(node_cpu_seconds_total{mode=~"system\|user"}[W])) / sum(increase(node_cpu_seconds_total[W])) × 100`, averaged over the window |
| Disk I/O | `sum(increase(node_disk_read_bytes_total[W]) + increase(node_disk_written_bytes_total[W]))` |
| Network | the same for `node_network_{receive,transmit}_bytes_total`, with `NET_DEV` excluding `lo`, veth, CNI and tap interfaces so pod traffic is not counted as node traffic |
| Disk used | `sum(node_filesystem_size_bytes − node_filesystem_avail_bytes)` over the mounts an install occupies |
| Filesystem | `sum(node_filesystem_size_bytes)` over those same mounts |

Both disk columns are reported because they answer different questions and only
one of them is the blog's: bytes actually occupied, versus the size of the
partition the distro carved out. On an immutable base the second can dwarf the
first — Kairos reports 124 GB of filesystem for a 6.4 GB install — and the blog
itself was bitten by summing the wrong mounts, so `FS_MOUNTS` in `collect.sh` is
an explicit allowlist of mounts (`/`, `/var`, `/oem`, `/system/state`, …) with
pseudo-filesystems (`tmpfs`, `overlay`, `squashfs`, `erofs`, …) excluded. Grafana
renders the identical selectors, and `bench/check-queries.py` fails if the two
ever drift apart.

Plus continuity checks the blog could not make, which are enforced rather than
merely printed: if `node_boot_time_seconds` changes inside the window the node
rebooted and `collect.sh` refuses to average across two boots
(`BENCH_ALLOW_REBOOTED_WINDOW=1` overrides); `up` coverage below 95% is a warning
in a sequential run and fatal in `--parallel`, where a missing scrape usually
means the host is oversubscribed rather than the distro being quiet
(`BENCH_ALLOW_BLIND_WINDOW=1` overrides).

**Inclusion rule (same as the blog):** only distros that can grow to a real
cluster — control plane and etcd on the node, worker nodes possible. Single-node
builds (KinD, minikube, k3s-with-sqlite, KubeSolo) are excluded because they make
different trade-offs; k3s is run with `--cluster-init` for embedded etcd for
that reason.

That rule and "install it exactly the way you would" disagree for two of the
seven, so this harness publishes both answers. See the next section.

| Distro | Runs on | Kubernetes version source | Datastore it ships with | `--datastore=etcd` |
|---|---|---|---|---|
| `kubeadm` (baseline) | Ubuntu 24.04 | `pkgs.k8s.io` pool for `K8S_MINOR` | etcd, stacked static pod | unchanged |
| `talos` | Talos Linux | `machine.kubelet.image` in the machine config | etcd, appliance service | unchanged |
| `k3s` | Ubuntu 24.04 | `INSTALL_K3S_VERSION` | **etcd as its own process** — pinned etcd binary on `bench-etcd.service`, k3s connects over loopback TLS via `datastore-endpoint`; never k3s's embedded etcd (see the ruling below) | unchanged — the standalone etcd runs in both modes |
| `k0s` | Ubuntu 24.04 | `K0S_VERSION`, `k0s install controller --single` | **SQLite behind Kine** — measured: the API server runs on `unix:/run/k0s/kine/kine.sock:2379`, despite `spec.storage.type` defaulting to etcd | `/etc/k0s/k0s.yaml` with `storage.type: etcd`, before the first start |
| `rke2` | Ubuntu 24.04 | `INSTALL_RKE2_VERSION` | etcd, standalone process (`/var/lib/rancher/rke2/server/db/etcd`), which is what `rke2 server` with no config gives you | unchanged — `cluster-init` would swap in the *embedded* etcd, i.e. a different thing under test |
| `canonical` | Ubuntu 24.04 | `k8s` snap channel `$(K8S_MINOR)/stable` | etcd (its `k8s-dqlite` backend was removed in 1.36) | unchanged |
| `kairos` | Kairos on **Hadron** (the Kairos team's from-scratch musl+systemd base, since v4.4.0 the only one shipped) + bundled k3s | fixed by the ISO chosen at resolve time | **SQLite behind Kine** (bundled k3s) | the standalone etcd of the k3s leg (`bench-etcd.service`) against the bundled k3s; an `/etc/k0s/k0s.yaml` with `storage.type: etcd` where the image bundles k0s |

## Datastores: two tables, because there are two fair questions

The blog's criteria are explicit — "control plane and etcd—or embedded etcd—on
each node" — and it says outright that "K3s with SQLite" was not tested because
that is a different product. Installing each distro the easy way does not always
obey that: `k0s install controller --single` runs the API server on SQLite behind
Kine, and so does the k3s Kairos bundles, which means the two ways of reading
"fair" come apart. (RKE2 does obey it: a flagless `rke2 server` starts its own
standalone etcd, as the blog says — the datastore docs said otherwise and the node
disagreed with them.)

And one ruling shapes what "on etcd" means here: **embedded etcd appears nowhere
in the etcd table.** The k3s legs used to answer this with `--cluster-init`, but
embedded means the etcd threads live inside the k3s process — its memory, its
disk I/O, and "what does this node run" all stop being comparable against every
row where etcd is a process of its own. The blog permits "or embedded etcd"; this
harness declines the permission. The k3s and Kairos legs run a version-pinned
etcd binary (`ETCD_VERSION`, pinned like the observers, checksummed from the
lock) as its own `bench-etcd.service` with TLS on loopback — what kubeadm pays,
so k3s is not the one row measured for free — and k3s connects to it as to any
external datastore. The row carries the proof, not the claim: the probe sees the
second binary (`ETCD_PROC`/`ETCD_BIN`), which classifies as plain `etcd`; an
embedded one is a lone 2379 listener and classifies as `etcd (embedded)`; and if
k3s came up on SQLite anyway, the legs' database guards die before collecting and
`--require-datastore` refuses the table after. The rows measured while k3s ran
`--cluster-init` (run 20261205-071059's k3s row and run 20261205-160906's k3s and
kairos rows) are archived under `bench/results/archive/` — kept, not averaged in.

| question | run it with | what you get |
|---|---|---|
| "what does installing each distro the easy way actually cost?" | `make bench-suite` | every distro on its own default backend, two of them on SQLite (k3s included: it is never left on sqlite, and never gets embedded etcd) |
| "what does each control plane cost?" | `make bench-suite-etcd` | every node on etcd as its own process, which is the blog's comparison with its one permission declined |

Only the `k0s` and `kairos` legs differ — RKE2's default is already a standalone
etcd — so after a defaults run the second table is one short command away rather than
nine more hours:

```bash
bench/run.sh --distros=k0s,kairos --datastore=etcd   # five legs are already etcd
make bench-report            # everything, datastore column included
make bench-report-etcd       # etcd rows only, and fails if any row is not etcd
```

Three things this is built to prevent rather than merely describe:

- **The label comes from the node, not from the flag.** `provision.sh` probes each
  Ready node for a SQLite database file, an etcd manifest, an etcd process and a
  listening 2379, and records what it *saw* (`bench/results/*.json` →
  `datastore.detail` keeps the evidence). If that disagrees with what the mode
  asked for, the run warns, and `report.py` says which rows did not match.
- **Rows are keyed on (distro, datastore), not distro.** An averaged "RKE2" row
  built from one SQLite run and one etcd run would describe a cluster that has
  never existed, and nothing else in the pipeline would notice. `make
  bench-selftest` asserts the split and asserts that `--require-datastore etcd`
  refuses a mixed table.
- **A probe that sees nothing is reported as unknown, not guessed as sqlite.**
  Absence of a file is not evidence — paths move between releases.

The normalisation only goes one way. Talos compiles etcd into its own binary and
has no Kine path, and Canonical deleted the `k8s-dqlite` datastore in 1.36 so etcd
is the only thing its snap can use, so a SQLite-normalised table is not available
from this harness at all — there is nothing to ask those two to do.

## Variants: measuring something that is not the pinned configuration

Sometimes the interesting question is a deviation: does Talos's local dashboard —
the one thing Sidero turn off in their own run — actually move the numbers? What
does an unreleased Talos cost or save? Those rows are useful, and they are also a
trap: a `talos` row averaged over a dashboard-on run, a dashboard-off run and a beta
describes a machine that has never existed, which is the same mistake as averaging
SQLite with etcd. So a row carries a third key alongside distro and datastore:

* **what provisioning observed**, not what was requested. Talos records the kernel
  arguments its installer carried, reads `/proc/cmdline` back over the machine API
  (`talosctl read`, no shell needed), and derives `dashboard on|off` from that. The
  version comes from `talosctl version` on the node, then the request, then the lock.
* **the overrides in effect**. `BENCH_OVERRIDE_<KEY>=value` beats
  `versions.lock.json` for one process and never writes to it, so an exploratory row
  cannot rewrite the published pin. Only keys that exist in the lock may be
  overridden — unrestricted indirection in `require_versions` would happily overwrite
  `PATH`. Both the pinned value and the used value land in the row's `provenance`.

```bash
# what does the dashboard cost?
BENCH_TALOS_EXTRA_KERNEL_ARGS=console=ttyS0 bench/run.sh --distros=talos
# what does an unreleased Talos do, keeping Kubernetes at the pinned 1.37?
BENCH_OVERRIDE_TALOS_VERSION=v1.15.0-beta.0 bench/run.sh --distros=talos
# Kairos bundling k0s instead of k3s (same Hadron base, same Kubernetes minor)
BENCH_OVERRIDE_KAIROS_ISO_NAME=kairos-hadron-v0.6.3-standard-amd64-generic-v4.8.0-k0sv1.37.2+k0s.1.iso \
  bench/run.sh --distros=kairos
```

Those become `talos·dashboard-on`, `talos·talos-v1.15.0-beta.0` and
`kairos·hadron-v0.6.3-k0s` rows, with a footnote quoting the kernel arguments the node
reported.

Kairos is the row where this matters most, because "Kairos" names a wrapper rather than
an operating system: the base OS and the bundled Kubernetes are read out of the image
name (both the v4.x and the older v3.x naming shapes), recorded in the row, and then
confirmed against `/etc/os-release` on the node — if the image claims Hadron and the node
says something else, the leg warns and believes the node. The published row says
`hadron v0.6.3`, because every amd64 ISO upstream ships since v4.4.0 is Hadron-based,
which is not the Alpine-era Kairos with k3s 1.30-1.32 that the Sidero post measured.
A `core` image (no bundled Kubernetes at all, so it fails the blog's criteria outright)
labels itself `kairos-core` rather than passing for a standard row. Publish the pinned
comparison with `bench/report.py --variant default`; drop the flag to see the
variants alongside. `make bench-selftest` asserts that two runs of the *same*
variant still average, that different variants never merge, and that a row written
before variants existed reads as `default` rather than disappearing.

The datastore label is probed the same way: the API server's own `--etcd-servers`
outranks any artefact, because a SQLite file outlives a cluster that was moved to
etcd, and for Talos the etcd appliance's member directory is read through
`talosctl ls` so its label is an observation like everyone else's — unless the API
gives nothing, in which case the row says `unknown` and is marked unprobed.

## The load table: what a cluster costs while it is being used

The idle columns answer "what does this cluster cost while nobody uses it".
`bench/run.sh --load-only` (or `make bench-load-suite`) answers "what does it
cost while everybody does": the same VMs, the same observers, the same queries —
only the window changes. Each leg settles, schedules a crowd of bare pods, and
measures ten minutes with the cluster occupied:

```bash
make bench-load-suite                 # all seven, ~3.5h
bench/run.sh --distros=k3s --load     # idle window AND a load window
bench/load.sh talos --out bench/results/talos-<run>-r1-load.json   # one cluster, already provisioned
bench/report.py --load                # the table; baseline and caveats as usual
```

The workload has to be identical everywhere or the table stops being a
comparison, so the rules are deliberately simple:

- **one payload**: the pinned `PAUSE_IMAGE` (`PAUSE_VERSION` in
  `versions.conf`, resolved from the registry's own tag list — the observers'
  rule again: the thing that produces a number is never `latest`). Each row
  then records the `imageID` digest its *own node* pulled, and the report
  states whether every row ran the same bytes — if the digests differ, the
  footnote says plainly that the table is not one comparison.
- **one burst**: pods go in in a single `kubectl apply` after a warmup pod has
  already gone Ready, so the one-time image pull sits outside the timed path
  and the clock measures scheduling and CNI, not a registry.
- **the window starts at the LAST pod's Ready transition**, not at the apply —
  an early pod banking its distro's quiet minutes while a late pod is still
  queueing would reward the slowest scheduler.
- **latencies from node-side timestamps only** (`creationTimestamp` vs the
  Ready condition's `lastTransitionTime`): one clock per cluster, host clocks
  excluded. The table's own columns are how long the crowd took to be fully
  scheduled and the p95 pod-ready time — on a single node those are the
  schedulability measurement, and the resource columns are its cost.
- **the API is polled on the same schedule everywhere** (a pod and node list
  every 10 s during the window): an occupied cluster is also a cluster whose
  API is being read, and that is control-plane work this harness can bill.
- **tolerations for the control-plane taints**, so bare pods land on the one
  node of every distro alike, whatever each distro calls its master.

Tuning: `BENCH_LOAD_PODS` (default 50 — the honest saturation point for 2 vCPU;
at 200 every node queues for the same sandbox budget and the table flattens)
and `BENCH_LOAD_WINDOW` (default 600 s).

A distro that cannot get its pods Ready in time **does not get a silent zero**:
the row records `timed_out` with the count that made it, the table names the
row among "never fully scheduled", and its percentages honestly describe a
cluster stuck short of the target. Phase is part of the row (`"phase":
"load"`), and load rows and idle rows never share a table — they are different
questions about the same machine, and averaging them would invent a machine
that is neither. The `make bench-selftest` fixtures assert exactly that: no
load row leaks into the idle table, the latency columns read the load block,
a timed-out row admits it, and a digest disagreement voids the comparison
claim.

## Running it

```bash
make deps                      # is the host ready?
make versions-refresh          # resolve every version from versions.conf
make bench-observe             # Prometheus :9090, Grafana :3000
make bench-images              # golden base images into images/

make bench-provision DISTRO=k3s   # one distro, start to measured-ready
make bench-status                 # what is running
make bench-report                 # the table
make bench-selftest               # metrics path with no VMs (~3 min) — run this first

make bench-quick                  # 5m settle + 15m idle — proves the plumbing
make bench-suite                  # the real thing: 10m settle + 60m idle x 7 distros
```

`bench-selftest` is worth running before anything expensive: it serves a synthetic
`node_exporter`, registers it as a scrape target, waits for Prometheus to actually
scrape it, collects over a real window and prints the report — so a broken query,
a wrong port or an unreachable container shows up in three minutes instead of
after a nine-hour suite.

A full sequential suite is roughly 9–10 hours (provisioning plus a measured hour
per distro); `--quick` is around 3–4. Use
`bench/run.sh --distros=kubeadm,talos` for a slice, or
`--parallel` to idle them together — but only if the host really has
`distros × VM_CPUS` vCPU and `distros × VM_MEMORY` MB free, otherwise host
contention becomes what you are measuring.

Results land in `bench/results/<distro>-<runid>.json`; `bench/report.py` renders
text / `--format markdown` / `--format html` / `--format json`, with
`--baseline kubeadm` (or `--baseline talos`).

## Versions

One file: [`../versions.conf`](../versions.conf). Channels and pins only, no
URLs and no hardcoded tags anywhere else in the repo.

```bash
make versions           # what is resolved, and whether it came from upstream or a pin
make versions-refresh   # re-query every upstream
make versions-check     # fail if anything moved since the lock (run this before a suite)
```

`bench/resolve-versions.sh` writes `versions.env` (make **and** shell syntax, so
the Makefile and the scripts share one file) and `versions.lock.json` (provenance
per value: `resolved live`, `pinned in versions.conf`, or `cached`). Set any
value to an exact version instead of `auto` to freeze a run — pinned values are
used verbatim and never queried, which is how you re-measure last month's numbers.

Rolling images (Ubuntu cloud, MicroOS Tumbleweed) have no version to pin, so
their identity is the build date plus the sha256 actually downloaded, recorded in
the lock. Kairos pins whatever Kubernetes is baked into the ISO it selects, and
the harness reads that version back out of the asset name rather than assuming
parity; if a distro ends up on a different minor than `K8S_MINOR`, the run warns
and the report shows the version each node actually ran.

The instruments are pinned by the same mechanism: `PROMETHEUS_VERSION`,
`GRAFANA_VERSION` and `NODE_EXPORTER_VERSION` resolve to concrete tags, so
Prometheus is never `latest` moving underneath the comparison. If an upstream is
unreachable, the resolver falls back to the cached lock, then to a documented
default, and the table labels which one was used.

## Why the harness is separate from `make <distro>-start`

The interactive targets are fine for poking at an OS and were kept, but four
properties of them make them unusable for measurement:

* **TCG fallback.** They pass `accel=kvm:tcg`. If KVM is unavailable QEMU
  silently emulates the CPU, and the CPU column becomes fiction. `bench/vm.sh`
  asserts `/dev/kvm` and uses `accel=kvm` with no fallback, so it fails loudly.
* **Foreground, no pidfile.** `-nographic -serial mon:stdio` blocks on a human.
  A script cannot start, wait, measure and stop it. `vm.sh` detaches with
  `-daemonize -pidfile`, keeps the serial log for post-mortems, and only ever
  kills the pid its own pidfile points at.
* **`-snapshot` throws away the install.** With snapshots, the cluster can only
  exist in the same session as the measurement, so the install lands inside the
  idle window. Here every VM boots from its own overlay of a golden image, and
  the measured window starts from a `ready` marker written *after* provisioning
  plus a settle period.
* **Fixed ports.** 2222–2227 plus Talos grabbing 50000/6443 means only one of
  anything at a time. Each distro now owns a port block (SSH `2230+i`,
  node-exporter `9110+i`, API `6450+i`, Talos API `50000+i`).

Two outright bugs were fixed on the way, both in the pre-existing manual lab
targets that still live in the Makefile: `microos-start` created a copy-on-write
overlay and then booted the *base* image with `-snapshot`, so MicroOS always
reverted to factory (and opened a VNC display the other targets do not); and
`flatcar-start` delegated to upstream's own launch script, which hardcodes `-smp`
to the **host's** CPU count — Flatcar would have been measured on a different
machine than everyone else. Those targets are inert in a fresh clone (see
[../README.md](../README.md)), but the shape they use comes from the same
`versions.conf`, so the two can never disagree.

## Fairness rules baked in

* One Kubernetes minor version for all seven (`K8S_MINOR`); every VM is
  `VM_CPUS`/`VM_MEMORY`/`VM_DISK`, identical in the manual targets too.
* The same `node_exporter` DaemonSet manifest and version on every distro
  (`bench/observe/node-exporter.yaml`), ready before the window opens — if the
  exporter is not ready, `collect.sh` refuses to produce a row.
* Ubuntu base disables `unattended-upgrades`, the `apt-daily*` timers and
  `motd-news`, and removes the swapfile. Those fire on their own and would show
  up as CPU/disk/memory on one row only. `provision.sh` verifies they stayed off
  and warns if not.
* `kubeadm` gets its control-plane taint removed, otherwise `node_exporter`
  cannot schedule on the only node and the baseline row comes back empty.
* Nothing SSHes into a VM during the idle window. The scrape is the only
  outside traffic, and it is identical for every distro.
* Defaults are kept, as in the blog — no `--disable=traefik`, no tuning. The one
  deliberate deviation is Talos's local dashboard disabled, which Sidero note in
  their own run. Since Talos 1.14 kernel arguments belong to the *installer
  image*, not the machine config, so the harness asks [Image
  Factory](https://factory.talos.dev) for a schematic carrying
  `console=ttyS0,talos.dashboard.disabled=1` and installs from
  `factory.talos.dev/installer/<schematic>:$(TALOS_VERSION)` — the same pinned
  Talos, with the two arguments the blog's run had. It also means an unbootable
  Talos node is diagnosable: those args put the console on the serial log.

## Known limits (read before publishing numbers)

* **Network numbers are not comparable to other labs.** All VMs use QEMU user-mode
  (slirp) networking, so absolute throughput includes the emulation path. Rows are
  comparable to each other because every distro shares the same path. For
  publishable network figures, move to a tap/bridge and re-run everything.
* **Immutable OS disk accounting is a trap.** The blog found Kairos reporting
  124 GB for a 6.4 GB install because parts of root are remounted read-only and
  into RAM disks. This lab is *mostly* immutable OSes, so the disk query sums an
  explicit allowlist of the mounts that hold an install (`FS_MOUNTS` in
  `bench/collect.sh`: `/`, `/var`, `/oem`, `/usr/local`,
  `/run/initramfs/cos-state`, `/system/state`, `/boot`, …) and excludes the
  pseudo-filesystems (`tmpfs`, `overlay`, `squashfs`, `erofs`, …) that would bill
  RAM as disk. Talos has no `/` series at all, so a naive query on `/` returns
  nothing for it. Sanity-check a row against `df` inside the guest
  (`bench/vm.sh ssh <distro> df -h`) before publishing it, and remember
  `bench/check-queries.py` keeps the Grafana panels on the same allowlist.
* **CNIs differ**, because each distro's default is kept: Flannel for kubeadm and
  Talos, kube-router for k0s, Canal for RKE2, k3s's own for k3s/Kairos, the snap's
  for Canonical. That is part of what "this distribution" means, but it is also a
  real variable — say so when quoting CPU/network deltas.
* **One idle hour is not reproducible to the decimal**, on any host. The blog says
  the same. Use `--runs=3` and read the averaged row; the report shows how many
  runs went into it.
* **Shared hosts distort CPU.** Do not run a suite while compiling, building
  containers, or running another suite.
* `canonical` recommends 8 GB of RAM; the lab keeps 4096 MB for comparability, so
  that leg is the likeliest to need `VM_MEMORY` raised — if it does, every row has
  to be re-run at the new shape.
* **Canonical can lag a whole minor.** The `k8s` snap publishes tracks as
  `<minor>-classic`, and a given minor may exist only on candidate/edge: when this
  was written, 1.37 had no stable channel, so the harness measures
  `1.36-classic/stable` and says so. The row prints the version the node actually
  ran, and `make versions` prints where the channel came from. Measuring
  `<minor>-classic/candidate` is one line in `versions.conf`
  (`CANONICAL_K8S_RISK=candidate`), but it changes what "its own defaults" means.
* `k0s` usually trails by one patch release; the report prints the version each
  node actually reported rather than the one requested.

## Layout

```
bench/
  lib.sh                 shared helpers, distro registry, port allocation
  resolve-versions.sh    versions.conf -> versions.env + versions.lock.json
  fetch-images.sh        golden base images into images/ (size/sha verified)
  vm.sh                  detached VM lifecycle: up/down/reset/status/wait-ssh/ssh/logs
  provision.sh           orchestrator: pre -> install -> ready -> observe
  provision/             per-distro installers + the shared Ubuntu base
  collect.sh             PromQL over one window (idle or load) -> bench/results/*.json
  load.sh                the occupied-cluster window: pod burst, then collect --phase load
  report.py              the comparison table (+ percentages vs baseline)
  run.sh                 the whole suite
  check-deps.sh          host tool check
  observe/               docker-compose (Prometheus + Grafana), prometheus.yml,
                         node-exporter.yaml, grafana dashboard + provisioning
  .state/<distro>/       overlay disk, pidfile, serial.log, meta.json, ready
  results/               one JSON per distro per run
```

## Troubleshooting

| Symptom | Where to look |
|---|---|
| `accel=kvm` refused, VM will not start | `/dev/kvm` missing or not writable by you — add yourself to the `kvm` group |
| `QEMU exited` a few seconds after boot | `bench/vm.sh logs <distro>` — one command, tails QEMU's stderr, the serial log and `apply-config.log` |
| A distro never reaches Ready | `bench/vm.sh logs <distro>`, then `bench/vm.sh console <distro>`; on Talos also `talosctl logs --nodes 127.0.0.1 --endpoints 127.0.0.1:50015 --talosconfig bench/.state/talos/config/talosconfig` (authenticated calls want a bare address in `--nodes` and the port only in `--endpoints`) |
| `the API rejected the machine config` (Talos) | the exact schema error is printed and kept in `bench/.state/talos/apply-config.log`; Talos validates each of the ~28 config documents separately, so patch config with `gen config` flags, never with yq over the whole file |
| `no data for mem_bytes` | exporter not running or wrong port: `make bench-status`, and Prometheus targets at `:9090/targets` |
| `up` coverage low over the window | VM was rebooting or paused — re-run that distro |
| `the node rebooted inside the window` | true positive, not a bug: the average would span two boots. Re-run the leg (`bench/provision.sh <distro>` then `bench/collect.sh <distro>`), or keep it with `BENCH_ALLOW_REBOOTED_WINDOW=1` |
| `only NN% of scrapes landed` (parallel runs) | the host is oversubscribed — the VMs are stealing the time the scrape needs. Give the host `n × VM_CPUS` cores and `n × VM_MEMORY` MB for `--parallel n`, or run sequentially |
| SSH never comes up | first boot does `apt-get upgrade`; raise `BENCH_SSH_TIMEOUT` |
| Kairos install seems stuck | `BENCH_KAIROS_INSTALL_TIMEOUT`, and `bench/vm.sh logs kairos` |
| Version resolution rate-limited | export `GITHUB_TOKEN`, or install `gh` and authenticate |
| `permission denied` writing `bench/observe/targets/` | Docker created it as root; `rm -rf bench/observe/targets` then `make bench-observe` (the target now creates it as you) |
| Every target `DOWN` in Prometheus | the container cannot reach the host — check `extra_hosts` in the compose file, or set `BENCH_PROM_TARGET_HOST=127.0.0.1` if Prometheus runs outside Docker |

Serial output is only as good as the guest's console config: the Talos **live
ISO** prints nothing at all (it has no `console=ttyS0`), which is why the machine
config adds it and why the Talos leg is diagnosed through its API rather than the
serial log.
