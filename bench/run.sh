#!/usr/bin/env bash
# ==============================================================================
# run.sh — the whole comparison: images up, distros provisioned, each left idle
# for the measured window, metrics collected, report printed.
#
#   bench/run.sh                            # all seven distros, 10m settle + 60m idle
#   bench/run.sh --distros=kubeadm,talos    # a slice
#   bench/run.sh --quick                    # 5m settle + 15m idle, to prove the plumbing
#   bench/run.sh --parallel                 # idle them together (needs host CPU/RAM to spare)
#   bench/run.sh --runs=3                   # average each distro over 3 idle windows
#   bench/run.sh --no-teardown              # leave the VMs up for inspection
#
# Wall clock, honestly: sequential is one provision (~10-20m) plus the idle
# window per distro, so a full default run is on the order of 9-10 hours and
# --quick is around 3-4. Plan for it, or run a slice with --distros=.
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
    -h|--help) awk 'NR>2{ if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown argument: $a" ;;
  esac
done

for d in "${SELECTED[@]}"; do valid_distro "$d" || die "unknown distro '$d' (want: ${DISTROS[*]})"; done

RUN_ID="$(runid)"
export BENCH_RUN_ID="$RUN_ID"
mkdir -p "$RESULTS_DIR" "$TARGETS_DIR"

log "run $RUN_ID: ${#SELECTED[@]} distros (${SELECTED[*]}), Kubernetes $(lock_get K8S_MINOR)"
log "VM shape: ${VM_CPUS} vCPU / ${VM_MEMORY} MB / ${VM_DISK} disk; settle ${SETTLE_MINUTES}m + idle ${IDLE_MINUTES}m"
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
if [ "$CHECK_PROM" = 1 ] && command -v docker >/dev/null 2>&1 \
   && docker inspect bench-prometheus >/dev/null 2>&1; then
  log "recreating the observer stack (fresh target mount, empty TSDB for this run)"
  (cd "$BENCH_DIR/observe" && docker compose up -d --force-recreate prometheus grafana >/dev/null 2>&1) \
    || warn "could not recreate the observers — reusing the running ones"
  for _ in $(seq 1 30); do
    curl -fsS --max-time 3 "${BENCH_PROM_URL:-http://127.0.0.1:9090}/-/ready" >/dev/null 2>&1 && break
    sleep 1
  done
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

idle_and_collect() {
  local d="$1" run_n="$2"
  local state; state="$(state_dir "$d")"
  [ -f "$state/ready" ] || die "$d: no ready marker"
  local ready_at settle
  ready_at="$(jq -r .ready_at "$state/ready")"
  settle="$(jq -r .settle_minutes "$state/ready")"
  local start=$(( $(python3 -c 'import sys,datetime;print(int(datetime.datetime.fromisoformat(sys.argv[1].replace("Z","+00:00")).timestamp()))' "$ready_at") + settle * 60 ))
  local end=$(( start + IDLE_MINUTES * 60 ))
  local now left
  now="$(date +%s)"
  left=$(( end - now ))
  if [ "$left" -gt 0 ]; then
    log "$d: idle window — ${left}s of quiet ahead (no ssh, no API calls, nothing but the scrape)"
    sleep "$left"
  fi
  BENCH_RESULTS_DIR="$RESULTS_DIR" "$BENCH_DIR/collect.sh" "$d" \
    --out "$RESULTS_DIR/$d-$RUN_ID-r$run_n.json" >/dev/null
  log "$d: collected run $run_n"
}

# ---------------------------------------------------------------------------
# the suite
# ---------------------------------------------------------------------------
started=$SECONDS
for run_n in $(seq 1 "$RUNS"); do
  if [ "$PARALLEL" = 1 ]; then
    for d in "${SELECTED[@]}"; do provision_one "$d"; done
    pids=()
    for d in "${SELECTED[@]}"; do idle_and_collect "$d" "$run_n" & pids+=("$!"); done
    for p in "${pids[@]}"; do wait "$p" || die "a parallel collect failed"; done
  else
    for d in "${SELECTED[@]}"; do
      provision_one "$d"
      idle_and_collect "$d" "$run_n"
      [ "$TEARDOWN" = 1 ] && "$BENCH_DIR/vm.sh" down "$d"
    done
  fi
done

if [ "$TEARDOWN" = 1 ] && [ "$PARALLEL" = 1 ]; then
  "$BENCH_DIR/vm.sh" down --all
fi

log "suite finished in $(dur "$((SECONDS - started))")"
echo
"$BENCH_DIR/report.py" --results "$RESULTS_DIR" --run-id "$RUN_ID" --baseline kubeadm
echo
log "markdown version: bench/report.py --format markdown"
