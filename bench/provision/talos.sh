# shellcheck shell=bash
# Talos Linux — driven from the host with talosctl instead of SSH: everything the
# harness does (install, bootstrap, kubeconfig, apply node-exporter) is part of
# its API. Kubernetes version parity comes from --kubernetes-version.
#
# Same single-node rules as the blog: defaults, plus the local dashboard
# disabled, the one deviation Sidero call out in their own run. Cluster
# discovery is off — it phones home, which would be network I/O on this row only.
#
# Never patch the generated machine config as YAML: since v1.14 it is ~28
# separately validated documents, and a wholesale patch stamps machine:/cluster:
# keys onto the wrong ones. Everything goes through `gen config` flags.

# Derived from the state dir, not set during provisioning: load.sh sources this
# file in its own process and needs the same paths.
CFG_DIR="$(state_dir talos)/config"
SECRETS_FILE="$(state_dir talos)/secrets.yaml"
EP="127.0.0.1:$(distro_port talos talos)"

host_kubectl_prefix() { printf 'kubectl --kubeconfig=%s' "$CFG_DIR/kubeconfig"; }

# The two talosctl modes want --nodes shaped differently; getting it wrong shows
# up as "invalid target" or a refused connection against a working forward.
tl() { # authenticated API: a bare address in --nodes, the port only in --endpoints
  talosctl "$@" --nodes "${EP%%:*}" --endpoints "$EP" --talosconfig "$CFG_DIR/talosconfig"
}
tl_maint() { # maintenance mode (no auth): the port has to ride on --nodes too
  talosctl "$@" --nodes "$EP" --endpoints "$EP" --insecure
}

talos_server_version() { # the tag the node reports for itself, e.g. v1.14.7
  # no -o json: the first Tag: after the Server: header is the node's own version
  tl version 2>/dev/null | awk '/^Server:/{s=1} s && /Tag:/{print $2; exit}'
}

# Kernel arguments for a metal install live in the *installer image*, built from
# an Image Factory schematic (since 1.14 not in the machine config). console=ttyS0
# makes an unbootable node diagnosable. The dashboard stays on in the default
# idle suite (that is how Talos ships) and is disabled in the etcd and load-only
# suites; because it costs memory its state is recorded, not assumed.
talos_kernel_args() {
  local args=console=ttyS0
  if [ "$DATASTORE" = etcd ] || [ "${BENCH_LOAD_ONLY:-0}" = 1 ]; then
    args+=,talos.dashboard.disabled=1
  fi
  printf '%s' "${BENCH_TALOS_EXTRA_KERNEL_ARGS:-$args}"
}

talos_dashboard_state() { # kernel args (comma- or space-separated) -> on|off
  case " ${1//,/ } " in
    *" talos.dashboard.disabled=1 "*) printf 'off' ;;
    *)                                printf 'on' ;;
  esac
}

talos_schematic_installer() { # -> the Image Factory installer image for our kernel args
  local json id
  json="$(talos_kernel_args | tr ',' '\n' | jq -R 'select(length>0)' \
          | jq -s '{customization:{extraKernelArgs:.}}')" || return 1
  id="$(curl -fsS --max-time "${BENCH_TALOS_FACTORY_TIMEOUT:-45}" \
          -X POST https://factory.talos.dev/schematics \
          -H 'Content-Type: application/json' -d "$json" 2>/dev/null \
        | jq -r '.id // empty')" || return 1
  [[ "$id" =~ ^[a-fA-F0-9]{6,}$ ]] || return 1
  printf 'factory.talos.dev/installer/%s:%s' "$id" "${TALOS_VERSION}"
}

phase_pre() {
  need_cmd talosctl kubectl jq curl
  [ -n "${TALOS_VERSION:-}" ] || die "TALOS_VERSION unresolved"
  rm -rf "$CFG_DIR"; mkdir -p "$CFG_DIR"
}

phase_install() {
  # The secrets bundle IS the cluster's PKI, so it is kept across --no-reset
  # re-runs: a node installed with the old CA would reject a freshly minted
  # talosconfig with an auth error that looks like a dead node.
  if [ ! -s "$SECRETS_FILE" ]; then
    talosctl gen secrets --output-file "$SECRETS_FILE" >/dev/null \
      || die "talos: talosctl gen secrets failed"
    log "talos: generated a new secrets bundle (the cluster PKI) at $(basename "$SECRETS_FILE")"
  fi

  TALOS_IMG_USED="${TALOS_INSTALLER_IMAGE}"
  TALOS_ARGS_USED=""
  if [ "${BENCH_TALOS_USE_FACTORY:-1}" = 1 ]; then
    if factory_img="$(talos_schematic_installer)"; then
      TALOS_IMG_USED="$factory_img"
      TALOS_ARGS_USED="$(talos_kernel_args)"
      log "talos: installing via Image Factory schematic (kernel args: $TALOS_ARGS_USED)"
    else
      warn "talos: Image Factory unreachable — installing from ${TALOS_INSTALLER_IMAGE}, so the local dashboard stays enabled and there is no serial output. The report will still be correct, but this row deviates from Sidero's own run."
    fi
  else
    warn "talos: Image Factory skipped (BENCH_TALOS_USE_FACTORY=0) — installing from ${TALOS_INSTALLER_IMAGE}, so the local dashboard stays enabled and there is no serial output."
  fi
  # Recorded from the installer actually used (the factory fallback is where
  # "asked for" and "got" come apart); variant_suffix reads this record back.
  record_meta talos "$(jq -n --arg a "$TALOS_ARGS_USED" --arg i "$TALOS_IMG_USED" \
        --arg d "$(talos_dashboard_state "$TALOS_ARGS_USED")" --arg v "$(lock_get TALOS_VERSION)" \
    '{talos_extra_kernel_args:$a, installer_image:$i, talos_dashboard:$d, talos_version_used:$v}')"

  log "talos: generating machine config (Kubernetes ${K8S_VERSION}, Talos ${TALOS_VERSION})"
  # slirp gives the guest 10.0.2.15; 127.0.0.1 has to be a SAN because every
  # access from this host goes through a port forward.
  talosctl gen config bench "https://10.0.2.15:6443" \
    --output-dir "$CFG_DIR" --output-types controlplane,talosconfig \
    --with-examples=false --with-cluster-discovery=false \
    --install-disk /dev/vda \
    --install-image "${TALOS_IMG_USED}" \
    --kubernetes-version "${K8S_VERSION}" \
    --additional-sans "127.0.0.1,10.0.2.15" >/dev/null \
    || die "talos: talosctl gen config failed"
  [ -s "$CFG_DIR/controlplane.yaml" ] || die "talos: gen config wrote no controlplane.yaml"

  # Validate offline first: a rejected config otherwise looks like a very slow install.
  local vout
  if ! vout="$(talosctl validate --config "$CFG_DIR/controlplane.yaml" --mode metal 2>&1)"; then
    printf '%s\n' "$vout" | sed 's/^/  /' >&2
    die "talos: the generated machine config is not valid for metal — this is a harness bug, see bench/provision/talos.sh"
  fi

  # cheap assertions, so a gen-config flag that stops existing upstream fails here
  grep -qF "${TALOS_KUBELET_IMAGE}" "$CFG_DIR/controlplane.yaml" \
    || die "talos: ${TALOS_KUBELET_IMAGE} is not in the config — Kubernetes parity would be lost"
  grep -qF "${TALOS_IMG_USED}" "$CFG_DIR/controlplane.yaml" \
    || die "talos: ${TALOS_IMG_USED} is not in the config"
  grep -q "Flannel" "$CFG_DIR/controlplane.yaml" \
    || warn "talos: the default CNI is no longer Flannel — update the README's CNI table"

  # A fresh overlay boots the live ISO; a disk that already carries Talos boots
  # straight into the installed system (recorded in the state, not guessed).
  if [ "$(meta_get talos installed || true)" = true ]; then
    "$BENCH_DIR/vm.sh" up talos
  else
    "$BENCH_DIR/vm.sh" up talos --iso
  fi

  log "talos: waiting for machined on $EP"
  local waited=0
  until tl_maint version >/dev/null 2>&1 || tl version >/dev/null 2>&1; do
    vm_running talos || die "talos: QEMU exited before machined answered — bench/vm.sh logs talos"
    [ "$waited" -lt "${BENCH_TALOS_API_TIMEOUT:-420}" ] || die "talos: machined never answered on $EP"
    sleep 10; waited=$((waited + 10))
  done

  if tl_maint version >/dev/null 2>&1; then
    log "talos: maintenance mode after ${waited}s — applying config"
    # apply-config returns as soon as the config is accepted; the install then
    # runs inside the guest for minutes. Nothing here may touch QEMU meanwhile —
    # killing the VM mid-install leaves a half-written disk.
    local apply_log; apply_log="$(state_dir talos)/apply-config.log"
    if ! tl_maint apply-config --file "$CFG_DIR/controlplane.yaml" >"$apply_log" 2>&1; then
      if grep -qE "unknown keys|error decoding document|validation|InvalidArgument" "$apply_log"; then
        sed -n '1,20p' "$apply_log" | sed 's/^/  /' >&2
        die "talos: the API rejected the machine config (see $apply_log)"
      fi
      warn "talos: apply-config returned non-zero (see $apply_log); waiting anyway to see if the install proceeds"
      sed -n '1,5p' "$apply_log" | sed 's/^/  /'
    fi

    # Done when the authenticated API answers: machined serves it only on the
    # installed system. If maintenance answers again, the node rebooted into the
    # live ISO (boot order is firmware-dependent): boot the installed disk instead.
    log "talos: waiting for the install to finish (installer image is pulled inside the guest)"
    local fell_back=0
    waited=0
    until tl version >/dev/null 2>&1; do
      vm_running talos || die "talos: QEMU exited during the install — bench/vm.sh logs talos"
      [ "$waited" -lt "${BENCH_TALOS_INSTALL_TIMEOUT:-900}" ] \
        || die "talos: installed Talos never answered on $EP after $(dur "$waited") — bench/vm.sh logs talos"
      if [ "$fell_back" = 0 ] && tl_maint version >/dev/null 2>&1; then
        log "talos: node rebooted into the live ISO — restarting on the installed disk"
        "$BENCH_DIR/vm.sh" down talos
        "$BENCH_DIR/vm.sh" up talos
        fell_back=1
      fi
      sleep 15; waited=$((waited + 15))
    done
    record_meta talos '{"installed":true}'
    log "talos: installed system up after $(dur "$waited")"
  else
    log "talos: disk already carries an installed Talos, skipping apply-config (${waited}s to boot)"
  fi

  log "talos: bootstrapping the control plane"
  # an already-populated etcd means a previous run bootstrapped this disk
  # "bootstrap is not available yet" means machined has not finished applying the
  # config: retry for a while instead of leaving etcd unbootstrapped for good.
  local bout tries=0
  until bout="$(tl bootstrap 2>&1)"; do
    case "$bout" in
      *"not empty"*|*AlreadyExists*) log "talos: etcd already bootstrapped, continuing"; break ;;
      *"not available yet"*)
        tries=$((tries + 1))
        [ "$tries" -lt 30 ] || { warn "talos: bootstrap still not available after $((tries * 5))s"; break; }
        sleep 5 ;;
      *) warn "talos: bootstrap returned non-zero: $(printf '%s' "$bout" | tail -1)"; break ;;
    esac
  done

  tl kubeconfig "$CFG_DIR/kubeconfig" --force --merge=false >/dev/null 2>&1 \
    || die "talos: could not fetch kubeconfig"
  # it points at 10.0.2.15, which only exists inside the guest: repoint it at the forward
  local api cluster
  api="$(distro_port talos api)"
  cluster="$(kubectl --kubeconfig="$CFG_DIR/kubeconfig" config view -o jsonpath='{.clusters[0].name}' 2>/dev/null)"
  [ -n "$cluster" ] || die "talos: kubeconfig has no cluster to rewrite"
  kubectl --kubeconfig="$CFG_DIR/kubeconfig" config set-cluster "$cluster" \
    --server="https://127.0.0.1:$api" >/dev/null \
    || die "talos: could not repoint the kubeconfig at 127.0.0.1:$api"
}

# Overrides this leg's variant_suffix already names (see lib.sh:variant_parts).
# shellcheck disable=SC2034  # read by lib.sh:variant_parts
VARIANT_COVERS=(TALOS_VERSION)

variant_suffix() { # see lib.sh:variant_parts
  # Read back what was recorded about this node, so the label describes the
  # machine, not the request; with no record, fall back to what this process
  # would ask for.
  local dash seen
  dash="$(meta_get talos talos_dashboard)"
  [ -n "$dash" ] || dash="$(talos_dashboard_state "$(talos_kernel_args)")"
  if [ "$dash" = on ]; then printf 'dashboard-on\n'; fi
  # Version: what the node reports beats what this run asked for, which beats the lock.
  seen="$(meta_get talos talos_version)"
  [ -n "$seen" ] || seen="$(meta_get talos talos_version_used)"
  [ -n "$seen" ] || seen="$(lock_get TALOS_VERSION)"
  if [ "$seen" != "$(lock_declared TALOS_VERSION)" ]; then printf 'talos-%s\n' "$seen"; fi
}

# provision.sh's datastore probe hook. There is no shell, but the machine API
# reads files: the etcd appliance keeps a real member directory, and the image
# carries no Kine at all. Empty output means "could not tell".
distro_datastore_probe() {
  if tl ls /var/lib/etcd/member/snap >/dev/null 2>&1; then
    printf 'ETCD_APPLIANCE\n'
    printf 'ETCD_MEMBER_DIR:/var/lib/etcd/member/snap\n'
  fi
}

phase_ready_check() {
  wait_node_ready talos || return 1
  # Ask the node what it booted with: a disk re-measured with --no-reset carries
  # the kernel arguments of whoever installed it, and the dashboard changes the numbers.
  local cmdline dash asked
  if cmdline="$(tl read /proc/cmdline 2>/dev/null)" && [ -n "$cmdline" ]; then
    dash="$(talos_dashboard_state "$cmdline")"
    asked="$(meta_get talos talos_dashboard)"
    if [ -n "$asked" ] && [ "$asked" != "$dash" ]; then
      warn "talos: the node reports dashboard=$dash but this run asked for $asked — believing the node (cmdline: $cmdline)"
      record_meta talos "$(jq -n --arg d "$dash" '{talos_dashboard:$d}')"
    fi
    record_meta talos "$(jq -n --arg c "$cmdline" '{talos_cmdline:$c}')"
  else
    warn "talos: could not read /proc/cmdline over the API — the dashboard state stays as recorded at install time"
  fi
  # two different facts: `talosctl version` reports Talos, the kubelet reports Kubernetes
  record_meta talos "$(jq -n --arg v "$(talos_server_version)" '{talos_version:$v}')"
  record_installed_versions talos \
    "talos $(lock_get TALOS_VERSION)" "$(guest_version talos)"
}
