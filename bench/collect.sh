#!/usr/bin/env bash
# ==============================================================================
# collect.sh — pull the five blog metrics out of Prometheus for one distro's
# idle window and write bench/results/<distro>-<runid>.json.
#
#   bench/collect.sh k3s                       # window from its ready marker
#   bench/collect.sh k3s --window 60           # explicit length, ends at now
#   bench/collect.sh k3s --from 2026-12-04T13:00:00Z --to 2026-12-04T14:00:00Z
#
# The window is taken from the ready marker, so it starts after provisioning and
# the settle period. Nothing here SSHes into the VM: the numbers come from
# Prometheus only, exactly like the blog's node_exporter + Grafana setup.
# ==============================================================================
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

require_versions
need_cmd curl jq python3

PROM_URL="${BENCH_PROM_URL:-http://127.0.0.1:9090}"
DISTRO="" WINDOW="" FROM="" TO="" OUT="" PHASE=""

usage() { awk 'NR>2{ if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --window) WINDOW="$2"; shift ;;
    --from) FROM="$2"; shift ;;
    --to) TO="$2"; shift ;;
    --out) OUT="$2"; shift ;;
    --phase) PHASE="$2"; shift ;;
    --prom) PROM_URL="$2"; shift ;;
    -h|--help) usage ;;
    -*) usage ;;
    *) DISTRO="$1" ;;
  esac
  shift
done
valid_distro "$DISTRO" || usage
# Which question this row answers. An idle row and a load row come from the same
# distro through the same queries — only the window and the phase differ — and a
# table that mixed them would average a quiet cluster with a busy one and call it
# one machine. Rows without a phase (written before this existed) are idle rows.
case "$PHASE" in ""|idle|load) ;; *) die "--phase must be idle or load, got '$PHASE'" ;; esac
PHASE="${PHASE:-idle}"

state="$(state_dir "$DISTRO")"
[ -f "$state/ready" ] || die "$DISTRO has no ready marker — run: bench/provision.sh $DISTRO"

# ---------------------------------------------------------------------------
# window
# ---------------------------------------------------------------------------
to_epoch() { python3 -c 'import sys,time,datetime;d=sys.argv[1];print(int(datetime.datetime.fromisoformat(d.replace("Z","+00:00")).timestamp()))' "$1"; }
to_iso()   { python3 -c 'import datetime,sys;print(datetime.datetime.fromtimestamp(int(sys.argv[1]),datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$1"; }

READY_AT="$(jq -r .ready_at "$state/ready")"
RUN_ID="$(jq -r .run_id "$state/ready")"
SETTLE="$(jq -r .settle_minutes "$state/ready")"
IDLE="$(jq -r .idle_minutes "$state/ready")"

# Three ways to say what to measure. --window N means "the last N minutes, ending
# now" (that is what it reads like, and what a spot check needs); --from/--to are
# exact; with neither, the window is the one provision.sh planned: settle after
# the ready marker, then the idle length. Deriving --window from the ready marker
# instead would happily query the future and report "no data".
if [ -n "$TO" ]; then
  end="$(to_epoch "$TO")"
elif [ -n "$WINDOW" ]; then
  end="$(date +%s)"
else
  end=$(( $(to_epoch "$READY_AT") + SETTLE * 60 + IDLE * 60 ))
fi

if [ -n "$FROM" ]; then
  start="$(to_epoch "$FROM")"
elif [ -n "$WINDOW" ]; then
  start=$(( end - WINDOW * 60 ))
else
  start=$(( $(to_epoch "$READY_AT") + SETTLE * 60 ))
fi

mins=$(( (end - start) / 60 ))
now="$(date +%s)"
if [ "$end" -gt "$now" ]; then
  die "$DISTRO: that window ends in $(( end - now ))s — the idle period has not finished yet, and averaging the future returns nothing. Wait for it, or pass --window N to measure the last N minutes."
fi
[ "$mins" -ge "${BENCH_MIN_WINDOW:-5}" ] || die "window is only ${mins}m — too short for a stable average (BENCH_MIN_WINDOW to override)"

log "$DISTRO: collecting $(to_iso "$start") .. $(to_iso "$end") (${mins}m)"

# ---------------------------------------------------------------------------
# queries — same expressions as the Grafana dashboard and the blog's panels
# ---------------------------------------------------------------------------
W="${mins}m"
q() { # name expr -> "name<TAB>value"
  local name="$1" expr="$2" resp val
  resp="$(curl -fsSL --max-time 60 -X POST --data-urlencode "query=$expr" --data "time=$end" \
            "$PROM_URL/api/v1/query" 2>/dev/null || true)"
  val="$(printf '%s' "$resp" | jq -r '.data.result[0].value[1] // empty' 2>/dev/null || true)"
  if [ -z "$val" ] || [ "$val" = "NaN" ]; then
    printf '%s\t%s\n' "$name" "null"
    warn "$DISTRO: no data for $name — was node-exporter up during the window?"
  else
    printf '%s\t%s\n' "$name" "$val"
  fi
}

NET_DEV='device!~"lo|veth.*|cni.*|flannel.*|tap.*|cali.*|flannel.1|dummy"'
# "Disk usage" in the blog means the filesystems the install actually lives on,
# and that is where immutable bases bite: Talos has no `/` series at all (its root
# is a read-only image) and keeps everything writable under /var and /system/
# state; Kairos/COS puts state on /oem and /run/initramfs/cos-state, and sums to
# a nonsense 124 GB for a 6.4 GB install if you pick the wrong mounts — which is
# exactly what the blog caught. So: an explicit list of the mounts that hold an
# install, with pseudo-filesystems excluded. tmpfs/overlay would count RAM, and
# the read-only root image would bill every distro its compressed OS size instead
# of what the cluster actually uses. Keep this identical to the disk panels in
# observe/grafana/dashboards/distro-comparison.json.
FS_MOUNTS='mountpoint=~"/|/var|/var/lib|/oem|/usr/local|/run/initramfs/cos-state|/system/state|/system/overlay|/sysroot|/boot|/boot/efi", fstype!~"tmpfs|overlay|squashfs|erofs|ramfs|devtmpfs|cgroup2?"'

results_file="$RESULTS_DIR/$DISTRO-$RUN_ID.json"
[ -n "$OUT" ] && results_file="$OUT"
mkdir -p "$(dirname "$results_file")"

{
  q mem_bytes          "avg_over_time(node_memory_MemTotal_bytes{distro=\"$DISTRO\"}[$W]) - avg_over_time(node_memory_MemFree_bytes{distro=\"$DISTRO\"}[$W]) - avg_over_time(node_memory_Buffers_bytes{distro=\"$DISTRO\"}[$W]) - avg_over_time(node_memory_Cached_bytes{distro=\"$DISTRO\"}[$W])"
  q cpu_percent        "sum(increase(node_cpu_seconds_total{distro=\"$DISTRO\", mode=~\"system|user\"}[$W])) / sum(increase(node_cpu_seconds_total{distro=\"$DISTRO\"}[$W])) * 100"
  q disk_io_bytes      "sum(increase(node_disk_read_bytes_total{distro=\"$DISTRO\"}[$W])) + sum(increase(node_disk_written_bytes_total{distro=\"$DISTRO\"}[$W]))"
  q net_bytes          "sum(increase(node_network_receive_bytes_total{distro=\"$DISTRO\", $NET_DEV}[$W])) + sum(increase(node_network_transmit_bytes_total{distro=\"$DISTRO\", $NET_DEV}[$W]))"
  q disk_size_bytes    "sum(node_filesystem_size_bytes{distro=\"$DISTRO\", $FS_MOUNTS})"
  q disk_used_bytes    "sum(node_filesystem_size_bytes{distro=\"$DISTRO\", $FS_MOUNTS} - node_filesystem_avail_bytes{distro=\"$DISTRO\", $FS_MOUNTS})"
  q load1_avg          "avg_over_time(node_load1{distro=\"$DISTRO\"}[$W])"
  # boot time, not uptime: if the node rebooted inside the window the minimum and
  # maximum differ, and an average that spans a reboot is not an idle measurement
  q boot_time_min      "min_over_time(node_boot_time_seconds{distro=\"$DISTRO\"}[$W])"
  q boot_time_max      "max_over_time(node_boot_time_seconds{distro=\"$DISTRO\"}[$W])"
  q scrape_coverage    "avg_over_time(up{distro=\"$DISTRO\"}[$W])"
  q scrape_samples     "count_over_time(up{distro=\"$DISTRO\"}[$W])"
} > "$state/metrics.tsv"

metrics_tsv="$state/metrics.tsv"
metrics_json="$state/metrics.json"
jq -Rn '[inputs | select(length > 0) | split("\t") as $f
         | {($f[0]): ($f[1] | if . == "null" then null else (tonumber? // .) end)}]
         | add // {}' "$metrics_tsv" > "$metrics_json"

# kernel comes back as a label, not a number. Note the field is `.metric` in an
# instant query's result — `.labels` is empty and would silently yield nothing.
kernel="$(curl -fsSL --max-time 30 --data-urlencode 'query=node_uname_info{distro="'"$DISTRO"'"}' --data "time=$end" \
          "$PROM_URL/api/v1/query" 2>/dev/null | jq -r '.data.result[0].metric.release // empty')"

# Which observer build actually produced this row. The measurement stack is pinned
# in versions.conf, but a stack started by hand can be anything at all — and one
# suite here was scraped by a `:latest` Prometheus while the lock file said v3.16.0.
# A row should say what scraped it instead of assuming the pin was honoured.
obs_image() { # service -> image as run, or unknown
  local id
  command -v docker >/dev/null 2>&1 || { printf 'unknown'; return; }
  # the tags come from the lock: docker-compose.yaml refuses to render without them
  id="$(cd "$BENCH_DIR/observe" \
        && PROMETHEUS_IMAGE="$(lock_get PROMETHEUS_IMAGE)" GRAFANA_IMAGE="$(lock_get GRAFANA_IMAGE)" \
           docker compose ps -q "$1" 2>/dev/null | head -1)"
  if [ -n "$id" ]; then docker inspect --format '{{.Config.Image}}' "$id" 2>/dev/null || printf 'unknown'
  else printf 'unknown'; fi
}
prom_running="$(obs_image prometheus)"
grafana_running="$(obs_image grafana)"
# Which node_exporter built these numbers matters more than it looks: the metric
# names, and therefore every column, are its choice. Asked of Prometheus rather
# than the node, so this stays a read-only act.
ne_running="$(curl -fsSL --max-time 30 --data-urlencode 'query=node_exporter_build_info{distro="'"$DISTRO"'"}' --data "time=$end" \
              "$PROM_URL/api/v1/query" 2>/dev/null | jq -r '.data.result[0].metric.version // empty')"
[ -n "$ne_running" ] || ne_running=unknown

coverage="$(awk -F'\t' '$1=="scrape_coverage"{print $2}' "$metrics_tsv")"
# Overrides are part of the row, not just the log: a number measured on an overridden
# artifact has to say so where it is read.
overrides_json="$(active_overrides | jq -R -s 'split("\n") | map(select(length > 0))')"

case "${coverage:-}" in
  ""|null) die "$DISTRO: Prometheus never saw node-exporter during the window — check 'make bench-observe' and $(state_dir "$DISTRO")/serial.log" ;;
esac
awk -v c="${coverage:-0}" 'BEGIN{ exit !(c+0 >= 0.95) }' || warn "$DISTRO: only $(printf '%.0f' "$(awk -v c="$coverage" 'BEGIN{print c*100}')")% of scrapes succeeded during the window — averages are over a partly blind period"

# Two conditions make a row unusable rather than merely noisy, and neither shows
# up in an average: the node rebooted inside the window (node_boot_time_seconds
# changes, so the "one hour idle" is really two shorter boots), or Prometheus was
# blind for a chunk of it. In sequential mode a blind window means something is
# wrong here and the warning above is enough; in --parallel it usually means the
# host is oversubscribed, which is a finding about the run rather than about the
# distro, so it must be a decision rather than a silently published number.
bt_min="$(awk -F'\t' '$1=="boot_time_min"{print $2}' "$metrics_tsv")"
bt_max="$(awk -F'\t' '$1=="boot_time_max"{print $2}' "$metrics_tsv")"
if [ -n "${bt_min:-}" ] && [ "$bt_min" != null ] && [ "$bt_min" != "$bt_max" ]; then
  [ "${BENCH_ALLOW_REBOOTED_WINDOW:-0}" = 1 ] \
    || die "$DISTRO: the node rebooted inside the window (boot time $bt_min -> $bt_max), so this is not an idle measurement. Re-run the leg, or set BENCH_ALLOW_REBOOTED_WINDOW=1 to keep it anyway."
fi
if [ "${BENCH_PARALLEL:-0}" = 1 ]; then
  if ! awk -v c="${coverage:-0}" 'BEGIN{ exit !(c+0 >= 0.95) }'; then
    [ "${BENCH_ALLOW_BLIND_WINDOW:-0}" = 1 ] \
      || die "$DISTRO: only $(printf '%.0f' "$(awk -v c="${coverage:-0}" 'BEGIN{print c*100}')")% of scrapes landed while ${BENCH_PARALLEL_N:-several} VMs ran at once — that is normally host contention, not the distro being quiet. Give the host enough cores/RAM for every VM, or set BENCH_ALLOW_BLIND_WINDOW=1."
  fi
fi

jq -n \
  --arg distro "$DISTRO" --arg run_id "$RUN_ID" --arg phase "$PHASE" \
  --arg start "$(to_iso "$start")" --arg end "$(to_iso "$end")" --argjson minutes "$mins" \
  --argjson end_epoch "$end" \
  --slurpfile m "$metrics_json" \
  --slurpfile meta "$state/meta.json" \
  --slurpfile lock "$LOCK_FILE" \
  --arg kernel "$kernel" \
  --arg prom_running "$prom_running" --arg grafana_running "$grafana_running" \
  --arg ne_running "$ne_running" \
  --argjson overrides "$overrides_json" \
  '{
     distro: $distro,
     run_id: $run_id,
     phase: $phase,
     # report.py keys on (distro, datastore, variant). Two Talos rows — dashboard on and
     # dashboard off, or 1.14 and a beta — are two systems, and one averaged row built
     # from both would describe neither.
     variant: ($meta[0].variant // "default"),
     provenance: { overrides: $overrides, lock_resolved_at: ($lock[0].resolved_at // null) },
     window: {start: $start, end: $end, minutes: $minutes},
     metrics: $m[0],
     kernel: $kernel,
     observers: {
       prometheus_as_run: $prom_running,
       grafana_as_run: $grafana_running,
       node_exporter_as_run: $ne_running
     },
     continuity: {
       up_coverage: $m[0].scrape_coverage,
       samples: $m[0].scrape_samples,
       boot_time_min: $m[0].boot_time_min,
       boot_time_max: $m[0].boot_time_max,
       rebooted: ($m[0].boot_time_min != null and $m[0].boot_time_max != null
                  and $m[0].boot_time_min != $m[0].boot_time_max),
       uptime_seconds: ($end_epoch - $m[0].boot_time_min)
     },
     # Did an ordinary pod (not hostNetwork) ever reach Ready on this node? A node
     # reports Ready before the CNI works, and node-exporter cannot tell because it
     # needs no sandbox at all. Recorded by the provision.sh canary; printed here.
     cni: ($meta[0].cni_canary // "unknown"),
     vm: {memory_mb: $meta[0].memory_mb, cpus: $meta[0].cpus, boot: $meta[0].boot}
         # What the Talos node actually ran, only for the row that is Talos: the
         # dashboard state we read back from its own kernel command line, and the
         # installer it came from. This is what the variant label is built from, so
         # the table can show the evidence rather than just the label.
         + (if ($meta[0].talos_dashboard // null) != null then {talos: {
              dashboard: $meta[0].talos_dashboard,
              cmdline: ($meta[0].talos_cmdline // null),
              version: ($meta[0].talos_version // $meta[0].talos_version_used // null),
              version_requested: ($meta[0].talos_version_used // null),
              installer_image: ($meta[0].installer_image // null),
              extra_kernel_args: ($meta[0].talos_extra_kernel_args // null)
            }} else {} end),
     # Copied straight out of what provisioning observed. report.py keys rows on
     # this, so a distro measured on SQLite and the same distro measured on etcd
     # cannot be averaged into one row by accident.
     datastore: {
       label: ($meta[0].datastore_label // "unknown"),
       detail: ($meta[0].datastore_detail // null),
       expected: ($meta[0].datastore_expected // null),
       mode: ($meta[0].datastore_mode // "default"),
       mismatch: ($meta[0].datastore_mismatch // false),
       # false only for Talos, where there is no shell to probe: the label there is a
       # statement about the image, not an observation, and the report says so.
       probed: ($meta[0].datastore_probed // true)
     },
     versions: {
       kubernetes: ($meta[0].running_kubelet // null),
       installer: ($meta[0].installer_version // null),
       target_minor: ($meta[0].target_k8s_minor // null),
       # The base OS as the node reports it, not as the image filename claims. Only
       # Kairos records it today; it is what lets a reader see that this Kairos row is
       # Hadron and the one in the Sidero post was not.
       os_release: ($meta[0].os_release_pretty // null),
       os_id: ($meta[0].os_release_id // null),
       # The pinned etcd binary on the rows that run their own (k3s, Kairos etcd
       # mode) — recorded by bench/provision/standalone-etcd.sh from `etcd --version`
       # on the node, not from the lock. The lock says what we meant to run; this
       # says what answered the health check.
       etcd: ($meta[0].etcd_version // null),
       base_os: (if ($meta[0].kairos_base_os // null) != null
                 then ([$meta[0].kairos_base_os, $meta[0].kairos_base_version]
                       | map(select(. != null and . != "")) | join(" "))
                 else null end),
       base_image: ($meta[0].kairos_iso // null),
       os: ($meta[0].os // null),
       resolved: {
         talos: $lock[0].values.TALOS_VERSION.value,
         k3s: $lock[0].values.K3S_VERSION.value,
         k0s: $lock[0].values.K0S_VERSION.value,
         rke2: $lock[0].values.RKE2_VERSION.value,
         canonical: $lock[0].values.CANONICAL_K8S_CHANNEL.value,
         kairos: $lock[0].values.KAIROS_VERSION.value,
         ubuntu: $lock[0].values.UBUNTU_IMAGE_VERSION.value,
         node_exporter: $lock[0].values.NODE_EXPORTER_VERSION.value
       }
     },
     collected_at: now | todate
   }' > "$results_file"

log "$DISTRO: wrote $results_file"
printf '%s\n' "$results_file"
