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
  apply_overrides
}

# apply_overrides — restate BENCH_OVERRIDE_<KEY> as the variable itself, so a leg
# script reading ${TALOS_VERSION} and a path built with lock_get TALOS_VERSION cannot
# end up on different versions. Only keys that exist in the lock may be overridden:
# an unrestricted indirection here would happily overwrite PATH.
apply_overrides() {
  local kv key
  for kv in "${!BENCH_OVERRIDE_@}"; do
    key="${kv#BENCH_OVERRIDE_}"
    if [ -z "$(lock_declared "$key")" ]; then
      warn "ignoring BENCH_OVERRIDE_$key: '$key' is not a key in versions.lock.json"
      unset "$kv"
      continue
    fi
    printf -v "$key" '%s' "${!kv}"
    log "override: $key=${!key} (lock has $(lock_declared "$key"))"
  done
}

# lock_get KEY -> resolved version string
# lock_get <KEY> — the resolved artifact version a run should use.
#
# BENCH_OVERRIDE_<KEY>=value beats the lock for the current process and never writes
# to versions.lock.json. That is how you measure an exploratory row (an unreleased
# Talos beta, say) without rewriting the published pin underneath every other row. The
# override is recorded in the row itself, and it feeds the variant label below, so an
# overridden number is visible instead of looking like the pinned one.
lock_get() {
  local key="$1" ov="BENCH_OVERRIDE_$1"
  if [ -n "${!ov:-}" ]; then printf '%s' "${!ov}"; return 0; fi
  jq -r --arg k "$key" '.values[$k].value // empty' "$LOCK_FILE" 2>/dev/null
}

# active_overrides — the overrides in effect, as KEY=value lines, sorted.
active_overrides() {
  local kv
  for kv in "${!BENCH_OVERRIDE_@}"; do
    printf '%s=%s\n' "${kv#BENCH_OVERRIDE_}" "${!kv}"
  done | sort
}

# lock_declared <KEY> — what versions.lock.json says, ignoring any override. Provenance
# needs both halves: what was pinned, and what this row actually used.
lock_declared() {
  jq -r --arg k "$1" '.values[$k].value // empty' "$LOCK_FILE" 2>/dev/null
}

# ---------------------------------------------------------------------------
# kubectl, wherever it lives
# ---------------------------------------------------------------------------
# Most distros take instructions over ssh and run their own kubectl; Talos has no
# ssh at all, so it ships a host_kubectl_prefix and the host's kubectl talks to the
# forwarded API. Everyone above this line (provision's Ready check, load's pod
# driver) speaks through this one function, so the load phase measures Talos the
# same way it measures the rest.
run_kubectl() { # distro "kubectl args as one string" [stdin-file]
  local d="$1" args="$2" stdin="${3:-}"
  if declare -F host_kubectl_prefix >/dev/null 2>&1; then
    local pre; pre="$(host_kubectl_prefix)"
    if [ -n "$stdin" ]; then bash -c "$pre $args" < "$stdin"
    else bash -c "$pre $args"; fi
  else
    local pre; pre="$(guest_kubectl)"
    if [ -n "$stdin" ]; then vm_run "$d" "$pre $args" < "$stdin"
    else vm_run "$d" "$pre $args"; fi
  fi
}

# kairos_iso_url — the URL to fetch the current KAIROS_ISO_NAME from. The name and the
# URL are separate lock keys, so BENCH_OVERRIDE_KAIROS_ISO_NAME alone would leave the
# URL pointing at the locked image and the leg would measure the wrong ISO while the row
# claimed the other one. The asset has exactly one home upstream, so derive it, and warn
# when we do.
kairos_iso_url() {
  local iso url
  iso="$(lock_get KAIROS_ISO_NAME)"; url="$(lock_get KAIROS_ISO_URL)"
  case "$url" in
    */"$iso") printf '%s' "$url" ;;
    *)
      local old; old="$url"
      url="https://github.com/kairos-io/kairos/releases/download/$(lock_get KAIROS_VERSION)/$iso"
      warn "kairos: KAIROS_ISO_URL ('$(basename "${old:-<empty>}")') does not match KAIROS_ISO_NAME ('$iso') — fetching $url instead"
      printf '%s' "$url" ;;
  esac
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
# The four cases that are not obvious were each measured on the node we measure,
# because the documentation and the blog both got two of them wrong:
#
#   rke2 — a plain `rke2 server` with no config.yaml spawns its own
#          `etcd --config-file=/var/lib/rancher/rke2/server/db/etcd/config` with a
#          real member directory, and /var/lib/rancher/rke2/db (the Kine/SQLite
#          location) does not exist. So RKE2's default *is* etcd, as a standalone
#          process — which is what the Sidero post said and the RKE2 datastore docs
#          led me to doubt. Nothing to normalise, so --datastore=etcd leaves it
#          alone; asking for cluster-init would swap a standalone etcd for an
#          embedded one and change the thing under test.
#   k0s  — `k0s install controller --single` runs
#          /var/lib/k0s/bin/kine --endpoint=sqlite://file:/var/lib/k0s/db/state.db,
#          with no /var/lib/k0s/etcd at all. spec.storage.type's kubebuilder default
#          says etcd, but single-node mode does not honour it, and the blog's "K0s
#          also uses embedded etcd" is not what this command produces. So k0s is the
#          distro that genuinely needs --datastore=etcd, via a config file.
#   kairos — bundled k3s with no cluster-init: SQLite behind Kine.
#   canonical — an etcd process on 2379 (k8s-dqlite was removed in 1.36).
datastore_expect() { # distro -> short label
  local d="$1"
  case "$d" in
    rke2)      printf 'etcd' ;;
    kairos)
      # etcd mode moves the bundled k3s onto the harness's own standalone etcd —
      # plain 'etcd', because the probe sees the separate binary (ETCD_PROC/
      # ETCD_BIN); see bench/provision/standalone-etcd.sh.
      if [ "$DATASTORE" = etcd ]; then printf 'etcd'; else printf 'sqlite (kine)'; fi ;;
    # k3s is etcd in both tables, and never the embedded flavour: the blog's
    # inclusion rule ("could grow an HA control plane") rules out sqlite, and the
    # ruling that etcd be its own process rules out --cluster-init. A label of
    # 'etcd (embedded)' on this leg would mean k3s came up embedded anyway —
    # the probe distinguishes them, and k3s's leg gate should have died first.
    k3s)       printf 'etcd' ;;
    k0s)
      if [ "$DATASTORE" = etcd ]; then printf 'etcd (k0s-managed)'; else printf 'sqlite (kine)'; fi ;;
    kubeadm)   printf 'etcd (static pod)' ;;
    talos)     printf 'etcd (appliance service)' ;;
    canonical) printf 'etcd' ;;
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
# Matching is per line and anchored, not a substring test over the whole blob: the
# ETCD_BIN evidence line carries a path that can contain "etcd" (on RKE2 it is
# literally ".../server/db/etcd/config"), and a loose test would let one line answer
# for another.
classify_datastore() {
  local probe="$1" line
  local sqlite=0 pod=0 proc=0 port=0 appl=0 apisrv=""
  while IFS= read -r line; do
    case "$line" in
      SQLITE:*)       sqlite=1 ;;
      ETCD_POD)       pod=1 ;;
      ETCD_PROC)      proc=1 ;;
      ETCD_PORT)      port=1 ;;
      ETCD_APPLIANCE) appl=1 ;;
      APISERVER_DS:*) apisrv="${line#APISERVER_DS:}" ;;
    esac
  done <<<"$probe"

  # The apiserver's own endpoint is the strongest evidence there is: it says what the
  # API server is talking to *right now*. A SQLite file can be stale left-over from a
  # cluster that was moved to etcd, and an etcd process can be an unrelated one, so
  # when the apiserver speaks, it answers first.
  if [ -n "$apisrv" ]; then
    case "$apisrv" in
      *kine*) printf 'sqlite (kine)'; return ;;
    esac
    if [ "$appl" = 1 ]; then printf 'etcd (appliance service)'
    elif [ "$pod" = 1 ]; then printf 'etcd (static pod)'
    elif [ "$proc" = 1 ]; then printf 'etcd'
    else printf 'etcd (embedded)'
    fi
    return
  fi

  # No apiserver visible (the Talos layout, or the probe could not read the process):
  # fall back to the artefacts, SQLite still beating a listening 2379.
  if [ "$sqlite" = 1 ]; then printf 'sqlite (kine)'
  elif [ "$appl" = 1 ]; then printf 'etcd (appliance service)'
  elif [ "$pod" = 1 ]; then printf 'etcd (static pod)'
  elif [ "$proc" = 1 ]; then printf 'etcd'
  elif [ "$port" = 1 ]; then printf 'etcd (embedded)'
  else printf 'unknown'
  fi
}

# datastore_kind <label> — collapse a label to what matters for a comparison.
# Labels carry prose no probe can reproduce: "(static pod)", "(embedded)" and
# "(appliance service)" describe how the distro supervises etcd, which the node does
# not tell us. Comparing the strings would warn on every kubeadm, Talos and k0s run,
# and a warning that always fires is a warning nobody reads. So expectations are
# checked as etcd vs sqlite, and only a genuine engine mismatch is a warning.
datastore_kind() {
  case "$1" in
    sqlite*) printf 'sqlite' ;;
    etcd*)   printf 'etcd' ;;
    *)       printf 'unknown' ;;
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
# What the API server is actually talking to. This is the only token that answers the
# question instead of hinting at it: k0s points kube-apiserver at
# unix:/run/k0s/kine/kine.sock:2379 while its own CLI still prints "type: etcd" as the
# default, so config files and kubebuilder defaults are both weaker evidence.
for p in $(pgrep -f 'kube-apiserver' 2>/dev/null); do
  v=$(tr '\0' '\n' < "/proc/$p/cmdline" 2>/dev/null | grep -m1 '^--etcd-servers=')
  [ -n "$v" ] || continue
  echo "APISERVER_DS:${v#--etcd-servers=}"
  break
done
[ -e /etc/kubernetes/manifests/etcd.yaml ] && echo ETCD_POD
for p in $(pgrep -x etcd 2>/dev/null); do
  echo ETCD_PROC
  # No sudo needed: vm_run already elevates (sudo on Ubuntu, a root-capable shell
  # elsewhere), and /proc/<pid>/exe is only readable by root.
  echo "ETCD_BIN:$(readlink /proc/$p/exe 2>/dev/null || echo unknown)"
  break
done
awk 'NR > 1 && $4 == "0A" && $2 ~ /:094B$/ {found = 1}
     END {if (found) print "ETCD_PORT"}' /proc/net/tcp /proc/net/tcp6 2>/dev/null
true
PROBE
}

# ---------------------------------------------------------------------------
# variants — the second axis a row is keyed on
# ---------------------------------------------------------------------------
# A row describes one configuration, and the datastore is only one axis of that. For
# Talos the version and the local dashboard move the numbers too: a Talos beta is a
# different system, and the dashboard is a running process that costs memory and CPU.
# Averaging those with the default row would be the same mistake as averaging SQLite
# with etcd, so provisioning writes a short variant label into the row and report.py
# puts it in the key. "default" is what versions.conf plus distro defaults produce, so
# the published tables are unchanged by this mechanism.
#
# Keep the derivation in the distro's own script (variant_suffix) and derive it from
# what the run actually did: a label that says what was *requested* can disagree with
# the node, which is how the datastore comments ended up wrong in the first place.
VARIANT_DEFAULT=default

# variant_suffix <distro> — a distro script may define this to emit one label part per
# line; provision.sh joins the parts with '+' and falls back to "default".
variant_parts() { # distro
  local d="$1" part parts=()
  if declare -F variant_suffix >/dev/null 2>&1; then
    while IFS= read -r part; do [ -n "$part" ] && parts+=("$part"); done < <(variant_suffix "$d")
  fi
  # An override is a variant whether or not the distro noticed it: measuring something
  # that is not what the lock pins is exactly the case that must not look ordinary. A
  # distro can claim keys it already names itself (VARIANT_COVERS) to keep the label
  # readable, and a value already present in a part is not repeated.
  local kv key val seen c
  while IFS= read -r kv; do
    [ -n "$kv" ] || continue
    key="${kv%%=*}"; val="${kv#*=}"; seen=0
    [ -n "$val" ] || continue
    for c in "${VARIANT_COVERS[@]+"${VARIANT_COVERS[@]}"}"; do
      [ "$c" = "$key" ] && seen=1
    done
    for part in "${parts[@]+"${parts[@]}"}"; do
      case "$part" in *"$(printf '%s' "$val" | tr -d ' ')"*) seen=1 ;; esac
    done
    [ "$seen" = 1 ] && continue
    parts+=("$(printf '%s=%s' "$key" "$val" | tr '[:upper:]' '[:lower:]' | tr -d ' ')")
  done < <(active_overrides)
  [ ${#parts[@]} -gt 0 ] && printf '%s\n' "${parts[@]}"
  return 0
}

variant_label() { # distro -> 'default' or 'part+part'
  local parts; parts="$(variant_parts "$1" | sort -u | paste -sd+ -)"
  printf '%s' "${parts:-$VARIANT_DEFAULT}"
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
