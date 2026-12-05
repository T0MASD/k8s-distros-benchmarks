#!/usr/bin/env bash
# ==============================================================================
# provision.sh — bring up ONE distribution from factory state to a measured-
# ready single-node cluster with node-exporter running.
#
#   bench/provision.sh k3s
#   bench/provision.sh talos --no-reset
#   bench/provision.sh --list
#
# Phases, in order:
#   pre           build seeds / configs locally
#   install       boot the VM and create the cluster (distro-specific path,
#                 including the live-ISO-then-installed-disk dance for
#                 Talos and Kairos)
#   ready         wait for the node to report Ready
#   datastore     probe what actually backs the API server (etcd, or SQLite
#                 behind Kine) and record it next to the version row
#   observe       apply the identical node-exporter DaemonSet, publish the
#                 Prometheus scrape target, write the ready marker
#
# The ready marker's timestamp is what collect.sh measures from, so the install
# never lands inside the idle window — that separation is the whole reason this
# script exists next to the interactive make targets.
#
# Tunables (environment):
#   BENCH_SETTLE=10            minutes to let the install quiesce before T0
#   BENCH_IDLE=60              minutes of idle to measure
#   BENCH_DATASTORE=default    default | etcd — leave every distro on its own
#                              datastore, or normalise the ones that can choose
#                              onto etcd (see datastore_expect in lib.sh)
#   BENCH_SSH_TIMEOUT=300      seconds to wait for SSH on first boot
#   BENCH_KAIROS_INSTALL_TIMEOUT=900   live-ISO install step
#   BENCH_PROM_URL=http://127.0.0.1:9090
#   BENCH_PROM_TARGET_HOST=host.docker.internal   how Prometheus reaches the VM
#   BENCH_TALOS_EXTRA_KERNEL_ARGS=console=ttyS0,talos.dashboard.disabled=1
#   BENCH_TALOS_USE_FACTORY=1  0 installs from ghcr.io instead of an Image
#                              Factory schematic — then the local dashboard
#                              stays on and there is no serial output
#   BENCH_TALOS_API_TIMEOUT=420 / BENCH_TALOS_INSTALL_TIMEOUT=600
# ==============================================================================
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

require_versions
need_cmd jq ssh scp mkisofs

usage() { awk 'NR>2{ if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 2; }

DO_RESET=1
DISTRO=""
for a in "$@"; do
  case "$a" in
    --list) printf '%s\n' "${DISTROS[@]}"; exit 0 ;;
    --no-reset) DO_RESET=0 ;;
    -h|--help) usage ;;
    -*) usage ;;
    *) DISTRO="$a" ;;
  esac
done
valid_distro "$DISTRO" || usage

if [ -n "$(active_overrides)" ]; then
  warn "$DISTRO: version overrides active: $(active_overrides | paste -sd' ' -)"
  warn "  versions.lock.json is untouched; the row records lock vs used, and report.py keeps it as its own variant row"
fi

RUN_ID="${BENCH_RUN_ID:-$(runid)}"
log "provisioning $DISTRO (run $RUN_ID)"

# shellcheck source=/dev/null
. "$BENCH_DIR/provision/ubuntu-base.sh"
# shellcheck source=/dev/null
. "$BENCH_DIR/provision/$DISTRO.sh"

# ---------------------------------------------------------------------------
# kubectl routing: distros that are driven from the guest, and Talos from here
# ---------------------------------------------------------------------------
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

wait_node_ready() { # distro [timeout]
  local d="$1" timeout="${2:-$(( ${BENCH_READY_TIMEOUT:-420} ))}" waited=0 out
  while [ "$waited" -lt "$timeout" ]; do
    out="$(run_kubectl "$d" 'get nodes -o json' 2>/dev/null || true)"
    if printf '%s' "$out" | jq -e '.items[0].status.conditions[]? | select(.type=="Ready" and .status=="True")' >/dev/null 2>&1; then
      log "$d: node Ready after $(dur "$waited")"
      return 0
    fi
    sleep 10; waited=$((waited + 10))
  done
  warn "$d: node never became Ready within $(dur "$timeout")"
  return 1
}

guest_version() { run_kubectl "$1" 'get nodes -o jsonpath={.items[0].status.nodeInfo.kubeletVersion}' 2>/dev/null || true; }

record_installed_versions() { # distro installer-version running-kubelet-version
  local d="$1" want="$2" got="$3"
  record_meta "$d" "$(jq -n --arg w "$want" --arg g "$got" --arg minor "${K8S_MINOR}" \
    '{installer_version:$w, running_kubelet:$g, target_k8s_minor:$minor}')"
  log "$d: running ${got:-unknown} (installed via ${want:-unknown})"
  local got_minor
  got_minor="$(printf '%s' "${got:-}" | sed -n 's/^v\{0,1\}\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')"
  if [ -n "$got_minor" ] && [ "${got_minor}" != "${K8S_MINOR}" ]; then
    warn "$d: running Kubernetes ${got}, not ${K8S_MINOR} which the comparison is pinned to — visible in the report"
  fi
}

# ---------------------------------------------------------------------------
# datastore
# ---------------------------------------------------------------------------
# Record which datastore the node is *actually* running, alongside the Kubernetes
# version it actually reports. Same philosophy as record_installed_versions: the
# harness asks for something, the distro does what it does, and the difference
# belongs in the record and on the page, not in a comment in a script that may or
# may not still be true (two of those comments were wrong when this was written).
record_datastore() { # distro
  local d="$1" expect probe="" label detail mismatch=false probed=true script
  expect="$(datastore_expect "$d")"
  script="$(datastore_probe_cmd)"

  if declare -F distro_datastore_probe >/dev/null 2>&1; then
    # A distro with no ssh (Talos) can still answer through its own API; see
    # bench/provision/talos.sh. Same tokens, same classifier.
    probe="$(distro_datastore_probe 2>/dev/null || true)"
  else
    # vm_run elevates on Ubuntu only; Kairos needs its own sudo for the root-owned
    # database files, otherwise the probe cannot see them and says nothing.
    case "$(distro_os "$d")" in
      ubuntu) probe="$(vm_run "$d" "$script" 2>/dev/null || true)" ;;
      *)      probe="$(vm_run "$d" "sudo -n bash -c $(printf '%q' "$script")" 2>/dev/null || true)" ;;
    esac
  fi
  label="$(classify_datastore "$probe")"
  # Reuse the probe we already ran — a second round-trip to re-collect the same
  # evidence would also risk seeing a different answer if the node changed under us.
  detail="$(printf '%s\n' "$probe" | grep -v '^[[:space:]]*$' | tr '\n' ' ' | sed 's/ *$//')"
  [ -n "$detail" ] || detail="probe found no positive evidence"
  if [ "$label" = unknown ]; then
    # Stay unknown. Writing down the expectation here would put a datastore in the
    # table that nobody observed, and "etcd" is exactly the word a reader skims.
    mismatch=true; probed=false
    warn "$d: could not tell what datastore is running — recording 'unknown' (expected '$expect')"
  elif [ "$(datastore_kind "$label")" != "$(datastore_kind "$expect")" ]; then
    # Only engine disagreements warn; the parenthetical prose in a label is not
    # something the probe can confirm (see datastore_kind).
    mismatch=true
    warn "$d: datastore is '$label' but '$expect' was expected in '$DATASTORE' mode — probe said: $detail"
  fi

  record_meta "$d" "$(jq -n --arg l "$label" --arg x "$detail" --arg e "$expect" --arg m "$DATASTORE" \
        --argjson v "$mismatch" --argjson p "$probed" \
    '{datastore_label:$l, datastore_detail:$x, datastore_expected:$e,
      datastore_mode:$m, datastore_mismatch:$v, datastore_probed:$p}')"
  log "$d: datastore $label (mode: $DATASTORE)$([ "$probed" = true ] || printf ', not probed')"
}

record_variant() { # distro
  local d="$1" label
  label="$(variant_label "$d")"
  record_meta "$d" "$(jq -n --arg v "$label" '{variant:$v}')"
  if [ "$label" != "$VARIANT_DEFAULT" ]; then
    log "  $d: variant '$label' — report.py keeps this a separate row, never averaged with the default one"
    while IFS= read -r kv; do
      [ -n "$kv" ] || continue
      log "  $d: override ${kv%%=*}: lock says '$(lock_declared "${kv%%=*}")', this row uses '${kv#*=}'"
    done < <(active_overrides)
  fi
}

# ---------------------------------------------------------------------------
# observation
# ---------------------------------------------------------------------------
apply_node_exporter() {
  local d="$1" manifest
  manifest="$(state_dir "$d")/node-exporter.yaml"
  sed "s#__NODE_EXPORTER_IMAGE__#$(lock_get NODE_EXPORTER_IMAGE)#" \
    "$BENCH_DIR/observe/node-exporter.yaml" > "$manifest"
  run_kubectl "$d" 'apply -f -' "$manifest" >/dev/null \
    || die "$d: could not apply node-exporter"
  # the exporter must be up before the idle window starts, or the first minutes
  # of the measurement are missing and the averages are a fiction
  local waited=0 out
  while [ "$waited" -lt 240 ]; do
    out="$(run_kubectl "$d" 'get pods -n bench-monitoring -l app=node-exporter -o json' 2>/dev/null || true)"
    if printf '%s' "$out" | jq -e '.items[0].status.containerStatuses[0].ready == true' >/dev/null 2>&1; then
      log "$d: node-exporter ready"; return 0
    fi
    sleep 10; waited=$((waited + 10))
  done
  # say *why*: a DaemonSet that never produces a Ready pod is usually admission
  # (PodSecurity), an undeliverable image, or a node that will not schedule it,
  # and each of those looks the same from the outside
  printf '%s\n' "$(run_kubectl "$d" 'get pods -n bench-monitoring -o wide 2>&1 | head -8' || true)" | sed 's/^/  /'
  printf '%s\n' "$(run_kubectl "$d" 'get events -A --field-selector reason=FailedCreate,reason=FailedScheduling,reason=ErrImagePull 2>&1 | tail -6' || true)" | sed 's/^/  /'
  die "$d: node-exporter never became ready after 240s — nothing to measure"
}

publish_target() { # distro — Prometheus file_sd entry, keyed by hostname label
  local d="$1" port dir
  port="$(distro_port "$d" node)"
  dir="$TARGETS_DIR"; mkdir -p "$dir"
  jq -n --arg t "${PROM_TARGET_HOST}:$port" --arg d "$d" --arg r "$RUN_ID" \
    '[{targets:[$t], labels:{distro:$d, hostname:$d, run_id:$r}}]' > "$dir/$d.json"
  log "$d: scrape target ${PROM_TARGET_HOST}:$port"
}

mark_ready() {
  local d="$1" state; state="$(state_dir "$d")"
  jq -n --arg d "$d" --arg r "$RUN_ID" --arg at "$(date -u +%FT%TZ)" \
        --argjson settle "$SETTLE_MINUTES" --argjson idle "$IDLE_MINUTES" \
    '{distro:$d, run_id:$r, ready_at:$at, settle_minutes:$settle, idle_minutes:$idle}' \
    > "$state/ready"
  log "$d: ready — idle window starts after ${SETTLE_MINUTES}m settle"
}

# ---------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------
[ "$DO_RESET" = 1 ] && "$BENCH_DIR/vm.sh" reset "$DISTRO"

phase_pre

case "$(distro_os "$DISTRO")" in
  ubuntu)
    # Every Ubuntu leg uses the same cloud-init seed shape, so it is built here
    # instead of in each leg; a leg can still set SEED_ISO itself to change it.
    [ -n "${SEED_ISO:-}" ] || SEED_ISO="$(ubuntu_seed_iso "$DISTRO")"
    "$BENCH_DIR/vm.sh" up "$DISTRO" --seed "$SEED_ISO"
    wait_for_ssh "$DISTRO" "${BENCH_SSH_TIMEOUT:-600}" || die "$DISTRO: VM never answered ssh"
    ubuntu_base_prep "$DISTRO"
    phase_install
    ;;
  *)
    # talos and kairos boot their own live ISO inside phase_install, because
    # they have to install to disk before there is anything to measure
    phase_install
    ;;
esac

phase_ready_check || die "$DISTRO: never reached Ready"
record_datastore "$DISTRO"
record_variant "$DISTRO"
apply_node_exporter "$DISTRO"
publish_target "$DISTRO"
mark_ready "$DISTRO"
log "$DISTRO: provisioned in $(dur "${SECONDS:-0}")"
