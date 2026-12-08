#!/usr/bin/env bash
# ==============================================================================
# load.sh — put one measured cluster under load and collect the numbers.
#
#   bench/load.sh k3s --out bench/results/k3s-<run>-r1-load.json
#   bench/load.sh k3s --out row.json --pods 50 --window 600 --ready-timeout 300
#
# Same VM, same observers, same queries as the idle rows; only the window
# changes. What keeps the rows comparable (the reasons are in bench/README.md):
#   * one payload: the pinned PAUSE_IMAGE; each node's own reported imageID
#     digest proves every row ran the same bytes
#   * one apply for the burst, after a warmup pod is Ready (pull untimed)
#   * window starts at the LAST pod's Ready; API polled identically everywhere
#   * latencies from node-side timestamps only
#   * a distro that misses the deadline records timed_out with the count that
#     made it — no flattering zeros
# ==============================================================================
set -euo pipefail
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

require_versions
need_cmd curl jq python3

DISTRO="" OUT=""
PODS="${BENCH_LOAD_PODS:-50}"                  # total; one of them is the warmup
WINDOW="${BENCH_LOAD_WINDOW:-600}"             # seconds of measured load
READY_TIMEOUT="${BENCH_LOAD_READY_TIMEOUT:-300}"
NS=bench-load

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift ;;
    --pods) PODS="$2"; shift ;;
    --window) WINDOW="$2"; shift ;;
    --ready-timeout) READY_TIMEOUT="$2"; shift ;;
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

# the distro's own kubectl access: guest_kubectl over ssh, or host_kubectl_prefix (Talos)
# shellcheck source=/dev/null
. "$BENCH_DIR/provision/$DISTRO.sh"

PAUSE_IMAGE="$(lock_get PAUSE_IMAGE)"
[ -n "$PAUSE_IMAGE" ] || die "PAUSE_IMAGE unresolved — make versions-refresh"

kc() { run_kubectl "$DISTRO" "$@"; }

pod_doc() { # name group — one bare pause pod as a YAML document
  cat <<EOF
---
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

# group_ready GROUP WANT FILE — are exactly WANT pods of the group Ready? The
# listing is left in FILE either way: on a timeout it is the evidence.
group_ready() {
  kc "get pods -n $NS -l bench-load-group=$1 -o json" > "$3" 2>/dev/null || return 1
  jq -e --argjson want "$2" '
    (.items | length) == $want and
    ([.items[] | select(.status.conditions[]? | select(.type=="Ready" and .status=="True"))] | length) == $want
  ' "$3" >/dev/null 2>&1
}

log "$DISTRO: load — $((PODS - 1)) pods of $PAUSE_IMAGE, ${WINDOW}s window (warmup pod first, image pull untimed)"
manifest="$(mktemp)"
trap 'rm -f "$manifest"' EXIT

printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n' "$NS" > "$manifest"
kc "apply -f -" "$manifest" >/dev/null \
  || die "$DISTRO: could not create namespace $NS — is the API up? bench/vm.sh logs $DISTRO"

# 1. warmup, untimed, so the registry round-trip is nobody's measurement.
pod_doc bench-warmup warmup > "$manifest"
kc "apply -f -" "$manifest" >/dev/null || die "$DISTRO: warmup pod would not apply"
wait_until 180 5 group_ready warmup 1 "$state/load_warmup.json" \
  || warn "$DISTRO: warmup pod never went Ready — the timed pods may pay the image pull; the row will show that as latency, not hide it"

# 2. the timed burst: all pods in ONE apply, one clock start.
for i in $(seq 1 $((PODS - 1))); do pod_doc "bench-pod-$i" timed; done > "$manifest"
apply_ts="$(date +%s)"
kc "apply -f -" "$manifest" >/dev/null \
  || die "$DISTRO: the burst would not apply — bench/vm.sh logs $DISTRO has the API's side"

timed_out=false
if ! wait_until "$READY_TIMEOUT" 5 group_ready timed "$((PODS - 1))" "$state/load_pods.json"; then
  timed_out=true
  warn "$DISTRO: not all pods Ready within ${READY_TIMEOUT}s — recording timed_out; that is a finding about $DISTRO, not a rounding error"
fi
window_start="$(date +%s)"            # the window starts at the LAST pod Ready
window_end=$((window_start + WINDOW))

# 3. hold the cluster occupied for the window, with the same light API polling
#    everywhere: an occupied cluster is also an API being read.
polls=0
while [ "$(date +%s)" -lt "$window_end" ]; do
  # Output is dropped where kubectl runs: sent back over ssh, ~0.5 MB of JSON per
  # poll crossed the guest's network card and was counted as the distro's traffic.
  kc "get pods -A -o json >/dev/null 2>&1" || true
  kc "get nodes -o json >/dev/null 2>&1"   || true
  polls=$((polls + 1))
  sleep 10
done
log "$DISTRO: load window closed after ${polls} API polls"

# 4. metrics for the window through the same collect.sh the idle rows use;
#    --phase keeps this row out of the idle tables.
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
    """An API timestamp as epoch seconds; sub-second noise dropped, the table is in seconds."""
    if not s:
        return None
    s = s.replace("Z", "+00:00")
    if "." in s:
        s = s.split(".")[0] + "+00:00"
    return datetime.datetime.fromisoformat(s).timestamp()

def pct(q):
    if not lat:
        return None
    return round(lat[min(len(lat) - 1, max(0, math.ceil(q * len(lat)) - 1))], 2)

items = json.load(open(pods_path)).get("items", [])
timed = [p for p in items if ((p.get("metadata") or {}).get("labels") or {}).get("bench-load-group") == "timed"]
lat, readies = [], []
for p in timed:
    created = epoch((p.get("metadata") or {}).get("creationTimestamp"))
    ready = next((epoch(c.get("lastTransitionTime")) for c in (p.get("status") or {}).get("conditions", [])
                  if c.get("type") == "Ready" and c.get("status") == "True"), None)
    if created and ready:
        lat.append(ready - created)
        readies.append(ready)
lat.sort()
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

# 6. tidy: any idle row taken from the same disk afterwards must measure an
#    untouched cluster.
kc "delete namespace $NS --ignore-not-found --wait=false" >/dev/null 2>&1 || true
log "$DISTRO: load namespace deleted"
