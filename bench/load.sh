#!/usr/bin/env bash
# ==============================================================================
# load.sh — put one measured cluster under load and collect the numbers.
#
#   bench/load.sh k3s --out bench/results/k3s-<run>-r1-load.json
#
# The idle tables say what a cluster costs while nobody uses it; this says what
# it costs while everybody does, on the same 2 vCPU / 4 GB shape with the same
# observer stack. The workload is deliberately the same everywhere, or the
# table stops being a comparison:
#
#   * payload: the pinned pause image (PAUSE_IMAGE in the lock). Its digest is
#     recorded from each node's own containerStatuses afterwards, so a reader
#     can verify every row ran the same bytes — a claim, checked at the node.
#   * LOAD_PODS bare pods applied in one kubectl call, after a single warmup
#     pod has gone Ready: the warmup takes the one-time image pull out of the
#     timed path, so the clock measures scheduling and CNI, not a registry.
#   * the measured window starts at the LAST pod Ready, not at the apply — an
#     early pod measuring its distro's quiet minutes while a late pod is still
#     queueing would reward the slowest scheduler.
#   * during the window the API sees the same light polling everywhere (a list
#     of pods and nodes every 10s): an occupied cluster is also a cluster whose
#     API is being read, and that is control-plane work this harness can bill.
#   * pod latencies come from node-side timestamps only (creationTimestamp vs
#     the Ready condition's lastTransitionTime — one clock per cluster).
#   * tolerations for the control-plane taints, so bare pods land on the one
#     node of every distro alike.
#
# A distro that cannot get all pods Ready within BENCH_LOAD_READY_TIMEOUT does
# not get a silent zero: the row records timed_out with the count that made it,
# the report prints the caveat, and the percentages then honestly describe a
# cluster stuck short of the target.
# ==============================================================================
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

require_versions
need_cmd curl jq python3

DISTRO="" OUT=""
PODS="${BENCH_LOAD_PODS:-50}"
WINDOW="${BENCH_LOAD_WINDOW:-600}"            # seconds of measured load
READY_TIMEOUT="${BENCH_LOAD_READY_TIMEOUT:-300}"
NS=bench-load

usage() { awk 'NR>2{ if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift ;;
    --pods) PODS="$2"; shift ;;
    --window) WINDOW="$2"; shift ;;
    --ready-timeout) READY_TIMEOUT="$2"; shift ;;
    -h|--help) usage ;;
    -*) usage ;;
    *) DISTRO="$1" ;;
  esac
  shift
done
valid_distro "$DISTRO" || usage
[ "$PODS" -ge 2 ] || die "load needs at least 2 pods — one is the warmup, the table needs a crowd"
[ -n "$OUT" ] || die "load.sh needs --out <row.json> — the load row is a row, not a side effect"

state="$(state_dir "$DISTRO")"
[ -f "$state/ready" ] || die "$DISTRO has no ready marker — run: bench/provision.sh $DISTRO"

# the distro's own kubectl access: guest over ssh, or the host kubeconfig (Talos)
[ -f "$BENCH_DIR/provision/$DISTRO.sh" ] || die "no provisioning script for $DISTRO"
. "$BENCH_DIR/provision/ubuntu-base.sh" 2>/dev/null || true
. "$BENCH_DIR/provision/$DISTRO.sh"
if ! declare -F host_kubectl_prefix >/dev/null 2>&1 && ! declare -F guest_kubectl >/dev/null 2>&1; then
  die "$DISTRO defines neither guest_kubectl nor host_kubectl_prefix — nothing to drive it with"
fi

PAUSE_IMAGE="$(lock_get PAUSE_IMAGE)"
[ -n "$PAUSE_IMAGE" ] || die "PAUSE_IMAGE unresolved — make versions-refresh"

to_iso() { python3 -c 'import datetime,sys;print(datetime.datetime.fromtimestamp(int(sys.argv[1]),datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$1"; }

pod_doc() { # name group — one bare pause pod as a YAML document
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $NS
  labels:
    app: bench-load
    bench-load-group: $2
spec:
  tolerations:
    - key: node-role.kubernetes.io/control-plane
      operator: Exists
      effect: NoSchedule
    - key: node-role.kubernetes.io/master
      operator: Exists
      effect: NoSchedule
  containers:
    - name: pause
      image: $PAUSE_IMAGE
      imagePullPolicy: IfNotPresent
EOF
}

# wait_group_ready <group> <timeout> <jsonfile> -> 0 all Ready, 1 timed out.
# Leaves the last listing in <jsonfile> either way — a timeout's evidence.
wait_group_ready() {
  local group="$1" timeout="$2" jsonfile="$3" waited=0 n total want
  if [ "$group" = warmup ]; then want=1; else want="$PODS"; want=$((want - 1)); fi
  while [ "$waited" -lt "$timeout" ]; do
    if run_kubectl "$DISTRO" "get pods -n $NS -l bench-load-group=$group -o json" > "$jsonfile" 2>/dev/null; then
      n="$(jq -r '[.items[] | select(.status.conditions[]? | select(.type=="Ready" and .status=="True"))] | length' "$jsonfile" 2>/dev/null || echo 0)"
      total="$(jq -r '.items | length' "$jsonfile" 2>/dev/null || echo 0)"
      if [ "$n" = "$want" ] && [ "$total" = "$want" ]; then return 0; fi
    fi
    sleep 5; waited=$((waited + 5))
  done
  return 1
}

log "$DISTRO: load — $((PODS - 1)) pods of $PAUSE_IMAGE, ${WINDOW}s window (warmup pod first, image pull untimed)"

# Fresh namespace per leg (the disk is fresh anyway; this covers re-runs of one disk).
nsfile="$(mktemp)"
printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n' "$NS" > "$nsfile"
run_kubectl "$DISTRO" "apply -f -" "$nsfile" >/dev/null \
  || die "$DISTRO: could not create namespace $NS — is the API up? bench/vm.sh logs $DISTRO"

# 1. warmup, untimed, so the registry round-trip is nobody's measurement.
warmfile="$(mktemp)"; pod_doc bench-warmup warmup > "$warmfile"
run_kubectl "$DISTRO" "apply -f -" "$warmfile" >/dev/null || die "$DISTRO: warmup pod would not apply"
if ! wait_group_ready warmup 180 "$state/load_warmup.json"; then
  warn "$DISTRO: warmup pod never went Ready — the timed pods may pay the image pull; the row will show that as latency, not hide it"
fi

# 2. the timed burst: all pods in ONE apply, one clock start.
burstfile="$(mktemp)"
: > "$burstfile"
for i in $(seq 1 $((PODS - 1))); do printf -- '---\n' >> "$burstfile"; pod_doc "bench-pod-$i" timed >> "$burstfile"; done
apply_ts="$(date +%s)"
run_kubectl "$DISTRO" "apply -f -" "$burstfile" >/dev/null \
  || die "$DISTRO: the burst would not apply — bench/vm.sh logs $DISTRO has the API's side"

timed_out=false
if wait_group_ready timed "$READY_TIMEOUT" "$state/load_pods.json"; then
  window_start="$(date +%s)"          # the window starts at the LAST pod Ready
else
  timed_out=true
  window_start="$(date +%s)"
  warn "$DISTRO: not all pods Ready within ${READY_TIMEOUT}s — recording timed_out; that is a finding about $DISTRO, not a rounding error"
fi

# 3. hold the cluster occupied for the window, with the same light API polling
#    everywhere: an occupied cluster is also an API being read.
window_end=$((window_start + WINDOW))
polls=0
while [ "$(date +%s)" -lt "$window_end" ]; do
  run_kubectl "$DISTRO" "get pods -A -o json" >/dev/null 2>&1 || true
  run_kubectl "$DISTRO" "get nodes -o json"   >/dev/null 2>&1 || true
  polls=$((polls + 1))
  sleep 10
done
log "$DISTRO: load window closed after ${polls} API polls"

# 4. metrics for the window, through the same collect.sh the idle rows use —
#    same queries, same Prometheus, same observers; --phase keeps this row out
#    of the idle tables.
BENCH_MIN_WINDOW=5 "$BENCH_DIR/collect.sh" "$DISTRO" \
  --from "$(to_iso "$window_start")" --to "$(to_iso "$window_end")" \
  --phase load --out "$OUT" >/dev/null

# 5. the pod-latency block, from node-side timestamps only, merged into the row.
python3 - "$state/load_pods.json" "$OUT" "$timed_out" "$WINDOW" \
         "$(to_iso "$window_start")" "$(to_iso "$window_end")" "$PAUSE_IMAGE" "$apply_ts" <<'PY'
import json, sys, math, datetime
pods_path, out_path, timed_out, window, start, end, image, apply_ts = sys.argv[1:9]
timed_out = timed_out == "true"
def epoch(s):
    if not s:
        return None
    s = s.replace("Z", "+00:00")
    if "." in s:                      # drop sub-second noise: this table is in seconds
        s = s.split(".")[0] + "+00:00"
    return datetime.datetime.fromisoformat(s).timestamp()
items = json.load(open(pods_path)).get("items", [])
timed = [p for p in items if ((p.get("metadata") or {}).get("labels") or {}).get("bench-load-group") == "timed"]
lat, readies = [], []
for p in timed:
    c = epoch((p.get("metadata") or {}).get("creationTimestamp"))
    r = next((epoch(x.get("lastTransitionTime")) for x in (p.get("status") or {}).get("conditions", [])
              if x.get("type") == "Ready" and x.get("status") == "True"), None)
    if c and r:
        lat.append(r - c); readies.append(r)
lat.sort()
def pct(q):
    if not lat:
        return None
    return round(lat[min(len(lat) - 1, max(0, math.ceil(q * len(lat)) - 1))], 2)
digests = sorted({cs[0].get("imageID") for p in timed
                  for cs in [(p.get("status") or {}).get("containerStatuses") or []] if cs})
row = json.load(open(out_path))
row["load"] = {
    "pods": len(timed),
    "pods_ready": len(lat),
    "timed_out": timed_out,
    "apply_to_last_ready_seconds": (round(max(readies) - int(apply_ts), 1) if (readies and not timed_out) else None),
    "window_seconds": int(window), "window_from": start, "window_to": end,
    "image": image, "image_digests": digests,
    "pod_ready_seconds": {"min": round(lat[0], 2) if lat else None, "median": pct(0.5),
                          "p95": pct(0.95), "max": round(lat[-1], 2) if lat else None},
}
json.dump(row, open(out_path, "w"), indent=1)
PY
log "$DISTRO: load row written — $OUT"

# 6. tidy: any idle rows taken from the same disk afterwards must measure an
#    untouched cluster.
run_kubectl "$DISTRO" "delete namespace $NS --ignore-not-found --wait=false" >/dev/null 2>&1 || true
log "$DISTRO: load namespace deleted"
