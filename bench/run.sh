#!/usr/bin/env bash
# ==============================================================================
# run.sh — the whole comparison: images up, distros provisioned, each left idle
# for the measured window, metrics collected, report printed.
#
#   bench/run.sh                            # all seven, 10m settle + 60m idle (~8.5h)
#   bench/run.sh --distros=kubeadm,talos    # a slice
#   bench/run.sh --quick                    # 5m settle + 15m idle, to prove the plumbing
#   bench/run.sh --parallel                 # idle them together (needs host CPU/RAM to spare)
#   bench/run.sh --runs=3                   # average each distro over 3 idle windows
#   bench/run.sh --datastore=etcd           # normalise every distro that can choose onto
#                                           #   etcd (the blog's criteria); k0s and Kairos
#                                           #   are the rows this changes, RKE2 already
#                                           #   ships a standalone etcd
#   bench/run.sh --load                     # also measure a load window after the idle one
#   bench/run.sh --load-only                # skip the idle window (BENCH_LOAD_PODS=50,
#                                           #   BENCH_LOAD_WINDOW=600)
#   bench/run.sh --no-teardown              # leave the VMs up for inspection
#
# Exploratory rows come from the environment, never from the lock, so they cannot
# rewrite a published pin; each records a variant label and report.py keeps them
# apart (publish with --variant default):
#
#   BENCH_OVERRIDE_TALOS_VERSION=v1.15.0-beta.0 bench/run.sh --distros=talos
#   BENCH_TALOS_EXTRA_KERNEL_ARGS=console=ttyS0 bench/run.sh --distros=talos
#
# Method, fairness rules and known limits: bench/README.md.
# ==============================================================================
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

require_versions
require_kvm
need_cmd docker jq

SELECTED=("${DISTROS[@]}")
PARALLEL=0
TEARDOWN=1
FETCH=1
CHECK_PROM=1
RUNS=1
LOAD=0                              # 1 = also measure a load window (bench/load.sh)
LOAD_PODS="${BENCH_LOAD_PODS:-50}"   # pods total; one is the untimed warmup
LOAD_WINDOW="${BENCH_LOAD_WINDOW:-600}"   # seconds measured, starting at last-pod-Ready

for a in "$@"; do
  case "$a" in
    --distros=*) IFS=, read -r -a SELECTED <<< "${a#*=}" ;;
    --parallel) PARALLEL=1 ;;
    --no-teardown) TEARDOWN=0 ;;
    --no-fetch) FETCH=0 ;;
    --no-observe) CHECK_PROM=0 ;;   # Prometheus is already managed somewhere else
    --runs=*) RUNS="${a#*=}" ;;
    --idle=*) IDLE_MINUTES="${a#*=}" ;;
    --settle=*) SETTLE_MINUTES="${a#*=}" ;;
    --quick) SETTLE_MINUTES=5; IDLE_MINUTES=15 ;;   # short windows, same plumbing
    --datastore=*) DATASTORE="${a#*=}" ;;
    --load) LOAD=1 ;;
    --load-only) LOAD=1; IDLE_MINUTES=0 ;;   # settle, then measure the load window only
    -h|--help) awk 'NR>2{ if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown argument: $a" ;;
  esac
done

for d in "${SELECTED[@]}"; do valid_distro "$d" || die "unknown distro '$d' (want: ${DISTROS[*]})"; done

# --datastore overrides what lib.sh read out of the environment before the flags
# were parsed, so validate it again here and export it: provision.sh and collect.sh
# source lib.sh again in their own processes, and if they disagreed with the suite
# the leg would install one datastore while the row reported another.
case "$DATASTORE" in
  default|etcd) ;;
  *) die "--datastore must be default or etcd, got '$DATASTORE'" ;;
esac
export BENCH_DATASTORE="$DATASTORE"

RUN_ID="$(runid)"
export BENCH_RUN_ID="$RUN_ID"
mkdir -p "$RESULTS_DIR" "$TARGETS_DIR"

log "run $RUN_ID: ${#SELECTED[@]} distros (${SELECTED[*]}), Kubernetes $(lock_get K8S_MINOR)"
log "VM shape: ${VM_CPUS} vCPU / ${VM_MEMORY} MB / ${VM_DISK} disk; settle ${SETTLE_MINUTES}m + idle ${IDLE_MINUTES}m"
if [ "$DATASTORE" = etcd ]; then
  log "datastore: etcd everywhere it can be — this is the blog's comparison; Kairos and k0s switch, the rest already run it (RKE2 ships a standalone etcd, so its etcd mode is a no-op)"
else
  log "datastore: each distro's own default, which for k0s and Kairos means SQLite behind Kine (report.py --datastore etcd for the like-for-like table)"
fi
if [ -n "$(active_overrides)" ]; then
  log "WARN overrides: $(active_overrides | paste -sd' ' -) — these rows are variants, not the pinned configuration"
  log "       versions.lock.json is untouched; report.py keeps them apart (publish with --variant default)"
fi
if [ "$PARALLEL" = 1 ]; then
  log "parallel idle: ${#SELECTED[@]} VMs at once — only fair if the host has $((${#SELECTED[@]} * VM_CPUS)) vCPU and $((${#SELECTED[@]} * VM_MEMORY)) MB free, otherwise host contention becomes the measurement"
  export BENCH_PARALLEL=1 BENCH_PARALLEL_N="${#SELECTED[@]}"
fi

# ---------------------------------------------------------------------------
# prep
# ---------------------------------------------------------------------------
if [ "$CHECK_PROM" = 1 ] && ! curl -fsS --max-time 5 "${BENCH_PROM_URL:-http://127.0.0.1:9090}/-/ready" >/dev/null 2>&1; then
  die "Prometheus is not answering on ${BENCH_PROM_URL:-http://127.0.0.1:9090} — run: make bench-observe"
fi

# Recreate the observers rather than reusing whatever is up. Two reasons, both of
# which bit during development: the bind mount of bench/observe/targets is pinned
# to the directory that existed when the container was created (delete and
# recreate that directory and the running Prometheus is reading a directory no
# longer on disk), and the TSDB carries series from earlier runs, so a row could
# quietly be averaged over samples from a different VM. Recreating costs a few
# seconds and guarantees every sample in a row came from this run's windows.
#
# The observers are part of the measurement, so they are pinned like everything
# else, and the tags are handed to compose *here* rather than only in the Makefile:
# this block recreates the stack, and a compose call without the tags used to fall
# back to :latest. It happened — a whole suite was scraped by an unpinned Prometheus
# while every row recorded the pinned version from the lock file. docker-compose.yaml
# now refuses to render without them, which is the same failure with a message
# instead of a quiet substitution.
PROM_IMAGE="$(lock_get PROMETHEUS_IMAGE)"
GRAF_IMAGE="$(lock_get GRAFANA_IMAGE)"
{ [ -n "$PROM_IMAGE" ] && [ -n "$GRAF_IMAGE" ]; } \
  || die "versions.lock.json has no PROMETHEUS_IMAGE/GRAFANA_IMAGE — run: make versions-refresh"
export PROMETHEUS_IMAGE="$PROM_IMAGE" GRAFANA_IMAGE="$GRAF_IMAGE"
log "observers pinned: prometheus=$PROM_IMAGE grafana=$GRAF_IMAGE node_exporter=$(lock_get NODE_EXPORTER_IMAGE)"

if [ "$CHECK_PROM" = 1 ] && command -v docker >/dev/null 2>&1 \
   && (cd "$BENCH_DIR/observe" && docker compose ps --status running --services 2>/dev/null) \
        | grep -qx prometheus; then
  # (asked compose, not `docker inspect bench-prometheus`: compose names the
  # container after the project — immutable-bench-prometheus — so the name check
  # was never true and this whole block silently never ran.)
  log "recreating the observer stack (fresh target mount, empty TSDB for this run)"
  (cd "$BENCH_DIR/observe" && docker compose up -d --force-recreate prometheus grafana >/dev/null 2>&1) \
    || warn "could not recreate the observers — reusing the running ones"
  for _ in $(seq 1 30); do
    curl -fsS --max-time 3 "${BENCH_PROM_URL:-http://127.0.0.1:9090}/-/ready" >/dev/null 2>&1 && break
    sleep 1
  done
  # Pinned on paper is not pinned in the container, and the row is worthless if the
  # collector drifted: ask compose what is actually running and say so.
  prom_cid="$(cd "$BENCH_DIR/observe" && docker compose ps -q prometheus 2>/dev/null | head -1)"
  if [ -n "$prom_cid" ]; then
    prom_run="$(docker inspect --format '{{.Config.Image}}' "$prom_cid" 2>/dev/null || true)"
    [ "$prom_run" = "$PROM_IMAGE" ] \
      || warn "Prometheus is running '${prom_run:-nothing}', not the pinned $PROM_IMAGE — the measurement stack must not float between runs (docker compose up -d --force-recreate prometheus)"
  fi
fi

if [ "$FETCH" = 1 ]; then
  "$BENCH_DIR/fetch-images.sh"
else
  for d in "${SELECTED[@]}"; do require_base_image "$(distro_os "$d")" >/dev/null; done
fi

# stale targets from an earlier run would be scraped alongside this one
rm -f "$TARGETS_DIR"/*.json 2>/dev/null || true

provision_one() {
  local d="$1"
  log "=== $d: provisioning ==="
  BENCH_SETTLE="$SETTLE_MINUTES" BENCH_IDLE="$IDLE_MINUTES" "$BENCH_DIR/provision.sh" "$d"
}

# Both windows are measured from the same instant: provisioning's ready marker plus
# the settle period. One derivation, so the idle and load rows of a leg cannot
# quietly disagree about where their window begins.
window_start() { # distro -> epoch seconds
  local d="$1" state; state="$(state_dir "$d")"
  [ -f "$state/ready" ] || die "$d: no ready marker"
  local ready_at settle
  ready_at="$(jq -r .ready_at "$state/ready")"
  settle="$(jq -r .settle_minutes "$state/ready")"
  echo $(( $(python3 -c 'import sys,datetime;print(int(datetime.datetime.fromisoformat(sys.argv[1].replace("Z","+00:00")).timestamp()))' "$ready_at") + settle * 60 ))
}

idle_and_collect() {
  local d="$1" run_n="$2" out="$RESULTS_DIR/$d-$RUN_ID-r$run_n.json"
  local left=$(( $(window_start "$d") + IDLE_MINUTES * 60 - $(date +%s) ))
  if [ "$left" -gt 0 ]; then
    log "$d: idle window — ${left}s of quiet ahead (no ssh, no API calls, nothing but the scrape)"
    sleep "$left"
  fi
  BENCH_RESULTS_DIR="$RESULTS_DIR" "$BENCH_DIR/collect.sh" "$d" --phase idle \
    --out "$out" >/dev/null || return 1
  row_ok "$d" "$out" || return 1
  log "$d: collected run $run_n"
}

row_ok() { # distro row.json — a leg counts as measured only if its row exists and parses.
  # The talos load leg exposed the alternative: load.sh died at the namespace, but the
  # collector function's last command was the happy "collected" log, so the leg exited
  # 0 and run.sh announced "all distros measured" with no row on disk. A leg that
  # produced nothing is never "measured", whatever its exit code claims.
  local d="$1" out="$2"
  if [ ! -s "$out" ]; then
    err "$d: the collector exited cleanly but wrote no row ($out) — not measured; bench/vm.sh logs $d"
    return 1
  fi
  if ! jq -e '.distro and .metrics' "$out" >/dev/null 2>&1; then
    err "$d: row $out is not a valid measurement — not measured"
    return 1
  fi
}

load_and_collect() { # the occupied-cluster table: bench/load.sh explains the fairness rules
  local d="$1" run_n="$2" out="$RESULTS_DIR/$d-$RUN_ID-r$run_n-load.json"
  local left=$(( $(window_start "$d") - $(date +%s) ))
  if [ "$left" -gt 0 ]; then
    log "$d: settling ${left}s before the load phase"
    sleep "$left"
  fi
  BENCH_LOAD_PODS="$LOAD_PODS" BENCH_LOAD_WINDOW="$LOAD_WINDOW" \
    "$BENCH_DIR/load.sh" "$d" --out "$out" || return 1
  row_ok "$d" "$out" || return 1
  log "$d: collected load run $run_n"
}

collect_all() { # what one provisioned leg produces: load first (the idle rows then
  # measure an untouched cluster, and the burst's etcd compaction cannot leak into them)
  local d="$1" run_n="$2"
  if [ "$LOAD" = 1 ] && ! load_and_collect "$d" "$run_n"; then return 1; fi
  if [ "$IDLE_MINUTES" -gt 0 ] && ! idle_and_collect "$d" "$run_n"; then return 1; fi
  if [ "$LOAD" != 1 ] && [ "$IDLE_MINUTES" -le 0 ]; then
    err "$d: nothing to collect — idle is 0 and --load was not given"
    return 1
  fi
}

# ---------------------------------------------------------------------------
# the suite
# ---------------------------------------------------------------------------
started=$SECONDS
ok=()
failed=()
for run_n in $(seq 1 "$RUNS"); do
  if [ "$PARALLEL" = 1 ]; then
    provisioned=()
    for d in "${SELECTED[@]}"; do
      if provision_one "$d"; then provisioned+=("$d"); else failed+=("run $run_n: $d (provision)"); fi
    done
    declare -A legpid=()
    for d in "${provisioned[@]}"; do
      collect_all "$d" "$run_n" & legpid["$d"]=$!
    done
    for d in "${!legpid[@]}"; do
      # wait on each leg by pid so the failure names the distro rather than
      # reporting that some background job died
      if wait "${legpid[$d]}"; then ok+=("$d"); else failed+=("run $run_n: $d (collect)"); fi
    done
    unset legpid
  else
    for d in "${SELECTED[@]}"; do
      # One distro failing must not cost the whole night. A leg that cannot install
      # is a finding about that distro; abandoning the suite throws away the rows of
      # every distro that was fine, and the fix is usually minutes while the lost
      # measurements are hours. Failures are recorded, reported at the end, and
      # reflected in the exit status.
      if provision_one "$d" && collect_all "$d" "$run_n"; then
        ok+=("$d")
      else
        failed+=("run $run_n: $d")
        err "$d: leg failed (run $run_n) — continuing; the reason is in the log above, and bench/vm.sh logs $d has the VM's side"
        "$BENCH_DIR/vm.sh" down "$d" >/dev/null 2>&1 || true
      fi
      [ "$TEARDOWN" = 1 ] && "$BENCH_DIR/vm.sh" down "$d"
    done
  fi
done

if [ "$TEARDOWN" = 1 ] && [ "$PARALLEL" = 1 ]; then
  "$BENCH_DIR/vm.sh" down --all
fi

log "suite finished in $(dur "$((SECONDS - started))")"
echo
# Print the table this suite actually produced. A --load-only run has no idle rows,
# and asking for the idle table there printed "no results" and exited 1 — which read
# as the legs having failed when they had not. Leg failures are tracked in ${failed[*]},
# so the report's own exit status is not what should decide the suite's.
if [ "$LOAD" = 1 ] && [ "$IDLE_MINUTES" -le 0 ]; then
  "$BENCH_DIR/report.py" --results "$RESULTS_DIR" --run-id "$RUN_ID" --baseline kubeadm --load || true
else
  "$BENCH_DIR/report.py" --results "$RESULTS_DIR" --run-id "$RUN_ID" --baseline kubeadm || true
fi
echo

if [ "${#failed[@]}" -gt 0 ]; then
  err "${#failed[@]} leg(s) produced no row: ${failed[*]}"
  # the point of naming them is to make the retry a copy-paste
  retry="$(printf '%s\n' "${failed[@]}" | sed 's/^run [0-9]*: //' | sort -u | paste -sd, -)"
  extra=""
  [ "$DATASTORE" = etcd ] && extra=" --datastore=etcd"   # or the retry quietly measures sqlite rows
  log "retry just those: bench/run.sh --distros=$retry$extra"
  exit 1
fi
log "all ${#SELECTED[@]} distros measured (${#ok[@]} leg(s) across $RUNS run(s))"
log "markdown version: bench/report.py --format markdown"
