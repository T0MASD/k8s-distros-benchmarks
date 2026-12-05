#!/usr/bin/env bash
# ==============================================================================
# lib.sh — shared helpers for the benchmark harness. Source it, don't run it.
#
# Every bench/* script shares: the resolved versions, the distro registry, the
# per-distro port allocation, SSH helpers, and the state directory layout.
#
#   bench/.state/<distro>/disk.qcow2     copy-on-write overlay over the golden
#   bench/.state/<distro>/vm.pid         QEMU pid (from -pidfile)
#   bench/.state/<distro>/serial.log     guest console, for post-mortems
#   bench/.state/<distro>/ready          written when a cluster is measured-ready
#   bench/.state/<distro>/meta.json      ports, images and versions for this run
#
# A run's artifacts live outside .state so they survive teardown:
#   bench/results/<distro>-<runid>.json
# ==============================================================================
# shellcheck disable=SC2034
set -euo pipefail

BENCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$BENCH_DIR/.." && pwd)"
STATE_DIR="${BENCH_STATE_DIR:-$ROOT_DIR/bench/.state}"
RESULTS_DIR="${BENCH_RESULTS_DIR:-$ROOT_DIR/bench/results}"
IMAGES_DIR="${BENCH_IMAGES_DIR:-$ROOT_DIR/images}"
TARGETS_DIR="$BENCH_DIR/observe/targets"
LOCK_FILE="$ROOT_DIR/versions.lock.json"
ENV_FILE="$ROOT_DIR/versions.env"

# The distros under test. Each runs on one OS base; all are multi-node-capable,
# which is the blog's inclusion rule (no KinD/minikube/single-node-only builds).
DISTROS=(kubeadm k3s k0s rke2 canonical talos kairos)

# Port bases. Each distro gets its own block so any number of them can run
# side by side — the old fixed 2222-2227 + 50000/6443 setup could not.
SSH_PORT_BASE="${BENCH_SSH_PORT_BASE:-2230}"
NODE_PORT_BASE="${BENCH_NODE_PORT_BASE:-9110}"
API_PORT_BASE="${BENCH_API_PORT_BASE:-6450}"
TALOS_API_PORT_BASE="${BENCH_TALOS_API_PORT_BASE:-50010}"

# How Prometheus should reach a VM's forwarded node-exporter port. The forward
# lives on the HOST's loopback, so a Prometheus running in a container must NOT
# be pointed at 127.0.0.1 — that is its own loopback, and every target would
# silently fail. host.docker.internal is mapped to the host gateway in
# bench/observe/docker-compose.yaml. If you run Prometheus on the host instead
# (nix prometheus, a static binary), set BENCH_PROM_TARGET_HOST=127.0.0.1.
PROM_TARGET_HOST="${BENCH_PROM_TARGET_HOST:-host.docker.internal}"

# Measurement defaults; override with env or the flags in bench/run.sh.
SETTLE_MINUTES="${BENCH_SETTLE:-10}"   # let the install quiesce before T0
IDLE_MINUTES="${BENCH_IDLE:-60}"       # the window being measured, per the blog
SSH_USER_UBUNTU=ubuntu
SSH_USER_TALOS=root
SSH_USER_KAIROS=kairos

# Which datastore the distros are asked to run.
#
#   default — every distro keeps what it ships. That is the blog's rule ("install
#             it the way you would"), but it means the table mixes backends: RKE2
#             and Kairos sit on SQLite behind Kine while the other five run etcd,
#             so a memory gap between two rows is partly a datastore gap.
#   etcd    — normalise the distros that get to choose, so the rows are
#             control plane against control plane.
#
# The door only opens one way: Talos is etcd-only (etcd is compiled into the Talos
# binary, there is no Kine build), and Canonical removed the k8s-dqlite datastore
# in 1.36 so etcd is the only thing its snap can use. A sqlite-normalised table is
# therefore not available, and report.py's footer says which backends a table
# actually contains rather than letting a reader assume.
DATASTORE="${BENCH_DATASTORE:-default}"
case "$DATASTORE" in
  default|etcd) ;;
  # die()/warn() are defined below this block and lib.sh is sourced, not executed,
  # so the validation prints and exits with builtins only.
  *) printf '[%s] error: BENCH_DATASTORE must be default or etcd, got %s\n' \
        "$(date +%H:%M:%S)" "$DATASTORE" >&2; exit 1 ;;
esac

# ---------------------------------------------------------------------------
# output
# ---------------------------------------------------------------------------
log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[%s] warn: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
# err is for something that failed but does not end the run — a distro whose leg
# died, say. die is fatal, err is loud and keeps going; keeping them distinct is
# what lets a suite report "4 of 7 measured" instead of pretending nothing broke.
err()  { printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { printf '[%s] error: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }

need_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "missing required command: $c"
  done
}

# ---------------------------------------------------------------------------
# versions
# ---------------------------------------------------------------------------
require_versions() {
  [ -f "$ROOT_DIR/versions.conf" ] || die "versions.conf missing"
  [ -f "$ENV_FILE" ] || die "versions.env missing — run: make versions-refresh"
  [ -f "$LOCK_FILE" ] || die "versions.lock.json missing — run: make versions-refresh"
  # versions.conf carries intent + VM shape (memory/cpus/disk), versions.env the
  # resolved artifact versions; the generated file wins on collisions.
  # shellcheck source=/dev/null
  . "$ROOT_DIR/versions.conf"
  # shellcheck source=/dev/null
  . "$ENV_FILE"
}

# lock_get KEY -> resolved version string
lock_get() {
  jq -r --arg k "$1" '.values[$k].value // empty' "$LOCK_FILE" 2>/dev/null
}

require_kvm() {
  [ -e /dev/kvm ] || die "/dev/kvm not present — the whole comparison collapses if QEMU silently falls back to TCG emulation, which inflates CPU usage by an order of magnitude"
  [ -r /dev/kvm ] && [ -w /dev/kvm ] || die "/dev/kvm is not readable/writable for $(id -un) — add yourself to the kvm group"
}

# ---------------------------------------------------------------------------
# distro registry
# ---------------------------------------------------------------------------
distro_index() {
  local d want="$1" i=0
  for d in "${DISTROS[@]}"; do
    [ "$d" = "$want" ] && { printf '%s' "$i"; return 0; }
    i=$((i + 1))
  done
  return 1
}

valid_distro() { distro_index "$1" >/dev/null; }

# OS base each distro is measured on. Ubuntu is the common substrate for the
# non-Talos distros, exactly as in the blog, so OS differences do not leak into
# the comparison except where the distro IS the OS (Talos, Kairos).
distro_os() {
  case "$1" in
    kubeadm|k3s|k0s|rke2|canonical) printf 'ubuntu' ;;
    talos)  printf 'talos' ;;
    kairos) printf 'kairos' ;;
    *) return 1 ;;
  esac
}

distro_ssh_user() {
  case "$(distro_os "$1")" in
    ubuntu) printf '%s' "$SSH_USER_UBUNTU" ;;
    talos)  printf '%s' "$SSH_USER_TALOS" ;;
    kairos) printf '%s' "$SSH_USER_KAIROS" ;;
  esac
}

# ---------------------------------------------------------------------------
# ports
# ---------------------------------------------------------------------------
distro_port() { # distro ssh|node|api|talos
  local d="$1" role="$2" idx base
  idx="$(distro_index "$d")" || die "unknown distro: $d"
  case "$role" in
    ssh)   base=$SSH_PORT_BASE ;;
    node)  base=$NODE_PORT_BASE ;;
    api)   base=$API_PORT_BASE ;;
    talos) base=$TALOS_API_PORT_BASE ;;
    *) die "unknown port role: $role" ;;
  esac
  printf '%s' "$((base + idx))"
}

# ---------------------------------------------------------------------------
# golden images
# ---------------------------------------------------------------------------
# One immutable base per OS, downloaded once; every measured VM boots from its
# own throwaway overlay. That is what makes runs repeatable, and it is why the
# old "-snapshot" targets could not be used for measurement — an installed
# cluster vanished with the VM, so the install landed inside the measured window.
base_image() {
  case "$1" in
    ubuntu) printf '%s/ubuntu-%s.img' "$IMAGES_DIR" "$(lock_get UBUNTU_SERIES)" ;;
    fcos)   printf '%s/fcos-%s.qcow2' "$IMAGES_DIR" "$(lock_get FCOS_VERSION)" ;;
    microos) printf '%s/microos-%s.qcow2' "$IMAGES_DIR" "$(lock_get MICROOS_VERSION)" ;;
    flatcar) printf '%s/flatcar-%s.iso' "$IMAGES_DIR" "$(lock_get FLATCAR_VERSION)" ;;
    talos)  printf '%s/talos-%s-metal.iso' "$IMAGES_DIR" "$(lock_get TALOS_VERSION)" ;;
    kairos) printf '%s/%s' "$IMAGES_DIR" "$(lock_get KAIROS_ISO_NAME)" ;;
    *) return 1 ;;
  esac
}

require_base_image() {
  local os="$1" img
  img="$(base_image "$os")" || die "unknown OS: $os"
  [ -s "$img" ] || die "missing base image $img — run: make bench-images"
  printf '%s' "$img"
}

# ---------------------------------------------------------------------------
# state
# ---------------------------------------------------------------------------
state_dir() { printf '%s/%s' "$STATE_DIR" "$1"; }

vm_pid() {
  local d="$1" pf
  pf="$(state_dir "$d")/vm.pid"
  [ -f "$pf" ] || return 1
  local pid; pid="$(cat "$pf" 2>/dev/null)"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 1
  printf '%s' "$pid"
}

vm_running() { vm_pid "$1" >/dev/null 2>&1; }

ensure_state_dir() {
  local d; d="$(state_dir "$1")"
  mkdir -p "$d"
  printf '%s' "$d"
}

# record_meta distro json — merge into <state>/meta.json
record_meta() {
  local d="$1" frag="$2" f
  f="$(state_dir "$d")/meta.json"
  [ -f "$f" ] || echo '{}' > "$f"
  jq -s '.[0] * .[1]' "$f" <(printf '%s' "$frag") > "$f.tmp" && mv "$f.tmp" "$f"
}

meta_get() {
  local d="$1" key="$2" f
  f="$(state_dir "$d")/meta.json"
  [ -f "$f" ] || return 1
  jq -r --arg k "$key" '.[$k] // empty' "$f"
}

# ---------------------------------------------------------------------------
# ssh
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# datastores
# ---------------------------------------------------------------------------
# What a distro is *expected* to run in the current mode. The harness still probes
# the guest and records what it actually found (record_datastore in
# provision.sh); this is the thing the probe is compared against, so a project
# that quietly changes its default shows up as a mismatch in the log instead of an
# unexplained gap between two rows of the table.
datastore_expect() { # distro -> short label
  local d="$1"
  case "$d" in
    # These two follow whichever mode we are in: SQLite really is their default,
    # and both ship etcd behind the same cluster-init switch.
    rke2|kairos)
      if [ "$DATASTORE" = etcd ]; then printf 'etcd (embedded)'; else printf 'sqlite (kine)'; fi ;;
    # k3s is etcd in both tables: the blog's inclusion rule is "could grow an HA
    # control plane", and a sqlite k3s cannot, so --cluster-init is not a knob.
    k3s)       printf 'etcd (embedded)' ;;
    k0s)       printf 'etcd (k0s-managed)' ;;
    kubeadm)   printf 'etcd (static pod)' ;;
    talos)     printf 'etcd (appliance service)' ;;
    canonical) printf 'etcd (snap)' ;;
    *)         printf 'unknown' ;;
  esac
}

# classify_datastore <probe output> — turn the probe's tokens into the short
# label. A pure function of a string, so bench/selftest.sh can assert every branch
# with fixtures and no VM.
#
# The order is deliberate: a SQLite file beats a listening 2379. A node that was
# once initialised on SQLite keeps the file even after someone points it at etcd,
# and that is precisely the row nobody would notice.
classify_datastore() {
  local probe="$1"
  case "$probe" in
    *SQLITE:*)   printf 'sqlite (kine)' ;;
    *ETCD_POD*)  printf 'etcd (static pod)' ;;
    *ETCD_PROC*) printf 'etcd' ;;
    *ETCD_PORT*) printf 'etcd (embedded)' ;;
    *)           printf 'unknown' ;;
  esac
}

# datastore_probe_cmd — one ssh round-trip, read-only, one token per thing it saw.
# Positive evidence only: a missing file proves nothing (paths move between
# releases), so an empty probe classifies as unknown rather than as sqlite.
#
# The port check reads /proc/net/tcp rather than ss/netstat: Kairos ships busybox,
# and a check that silently fails to run is worse than one that looks fussy. 2379
# is 094B, and st == 0A is LISTEN.
datastore_probe_cmd() {
  cat <<'PROBE'
for f in /var/lib/rancher/k3s/server/db/state.db \
         /var/lib/rancher/rke2/db/db \
         /var/lib/k0s/db/state.db; do
  [ -e "$f" ] && echo "SQLITE:$f"
done
[ -e /etc/kubernetes/manifests/etcd.yaml ] && echo ETCD_POD
pgrep -x etcd >/dev/null 2>&1 && echo ETCD_PROC
awk 'NR > 1 && $4 == "0A" && $2 ~ /:094B$/ {found = 1}
     END {if (found) print "ETCD_PORT"}' /proc/net/tcp /proc/net/tcp6 2>/dev/null
true
PROBE
}

_ssh_opts() {
  printf '%s\n' -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
                -o LogLevel=ERROR -o ConnectTimeout=10 -o BatchMode=yes \
                -i "${BENCH_SSH_KEY:-$HOME/.ssh/id_rsa}"
}

vm_ssh() { # distro command...
  local d="$1"; shift
  local port user
  port="$(distro_port "$d" ssh)"
  user="$(distro_ssh_user "$d")"
  # shellcheck disable=SC2046
  ssh $(_ssh_opts) -p "$port" "$user@127.0.0.1" "$@"
}

vm_scp() { # distro src dest
  local d="$1" src="$2" dest="$3"
  local port user
  port="$(distro_port "$d" ssh)"
  user="$(distro_ssh_user "$d")"
  # shellcheck disable=SC2046
  scp $(_ssh_opts) -P "$port" -q "$src" "$user@127.0.0.1:$dest"
}

ssh_ready() { vm_ssh "$1" true >/dev/null 2>&1; }

wait_for_ssh() { # distro [timeout_seconds]
  local d="$1" timeout="${2:-300}" waited=0
  while [ "$waited" -lt "$timeout" ]; do
    ssh_ready "$d" && { log "$d: ssh up on :$(distro_port "$d" ssh) after ${waited}s"; return 0; }
    vm_running "$d" || { warn "$d: QEMU exited while waiting for ssh — bench/vm.sh logs $d"; return 1; }
    sleep 5; waited=$((waited + 5))
  done
  warn "$d: ssh not up after ${timeout}s — bench/vm.sh logs $d"
  return 1
}

# rootish sudo wrapper: Ubuntu needs sudo, Talos/Kairos are already privileged
vm_run() { # distro command...
  local d="$1"; shift
  case "$(distro_os "$d")" in
    ubuntu) vm_ssh "$d" "sudo -n bash -c $(printf '%q' "$*")" ;;
    *)      vm_ssh "$d" "bash -c $(printf '%q' "$*")" ;;
  esac
}

# push_file distro local remote — scp then chown to the login user
push_file() {
  local d="$1" local_file="$2" remote="$3" user tmp
  user="$(distro_ssh_user "$d")"
  tmp="/tmp/$(basename "$local_file")"
  vm_scp "$d" "$local_file" "$tmp"
  case "$(distro_os "$d")" in
    ubuntu) vm_run "$d" "install -m 0644 -o $user -g $user $tmp ${remote#"$HOME/"}" ;;
    *) vm_run "$d" "install -m 0644 $tmp '$remote'" ;;
  esac
}

# ---------------------------------------------------------------------------
# misc
# ---------------------------------------------------------------------------
runid() { printf '%s' "$(date -u +%Y%m%d-%H%M%S)"; }

# human-readable duration for logs
dur() { local s="$1"; printf '%dm%02ds' "$((s / 60))" "$((s % 60))"; }
