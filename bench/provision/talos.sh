# shellcheck shell=bash
# Talos Linux — driven from the host with talosctl instead of SSH. Talos has no
# shell to log into unless it carries the sshd system extension, and it does not
# need one: everything the harness does (install, bootstrap, kubeconfig, apply
# node-exporter) is part of its API. Kubernetes version parity comes from
# --kubernetes-version, not from an installer flag.
#
# Two things about talosctl that cost real debugging time and are easy to get
# wrong again:
#   * --nodes/--endpoints/--insecure are *subcommand* flags, and their shape
#     depends on the mode: maintenance wants the port on both (--insecure), the
#     authenticated API wants a bare address in --nodes with the port only in
#     --endpoints. tl_maint() and tl() below encode that; getting it wrong shows
#     up as "unknown flag" or a "connection refused" against a working forward.
#   * Talos v1.14 generates the machine config as ~28 documents (the classic
#     v1alpha1 Config plus KubeletConfig, KubeAPIServerConfig,
#     UnattendedInstallConfig, VolumeConfig, ...). The API validates each one
#     separately, so never patch this YAML wholesale — a naive multi-document
#     patch stamps machine:/cluster: keys onto extension documents and the node
#     rejects them. Everything below goes through `gen config` flags instead.
#
# Same single-node rules as the blog: defaults, plus the local dashboard
# disabled, which Sidero recommend for single-node and edge installs and called
# out as the one deviation in their own run. Cluster discovery is off — it phones
# home to a Sidero service, which would be network I/O on this row and no other.

CFG_DIR=""
EP=""
SECRETS_FILE=""
TALOS_IMG_USED=""

host_kubectl_prefix() { # derive the path here, never from CFG_DIR: that is filled during
  # provisioning, and load.sh sources this file in its own process — with CFG_DIR still
  # "" it printed "kubectl --kubeconfig=/kubeconfig" and the whole talos load phase died
  # at the namespace
  printf 'kubectl --kubeconfig=%s' "$(state_dir talos)/config/kubeconfig"; }

tl() { # talosctl <verb> [flags...] — authenticated API (needs the machine CA)
  # In authenticated mode --nodes must be a bare address and --endpoints the
  # host:port to dial; passing the port in --nodes fails with "invalid target".
  talosctl "$@" --nodes "${EP%%:*}" --endpoints "$EP" --talosconfig "$CFG_DIR/talosconfig"
}

tl_maint() { # talosctl <verb> [flags...] — maintenance-mode API (no auth)
  # In maintenance mode --endpoints alone is ignored: the port has to ride on
  # --nodes too, or talosctl dials 127.0.0.1:50000 and reports a refused
  # connection against a forward that is working fine.
  talosctl "$@" --nodes "$EP" --endpoints "$EP" --insecure
}

talos_server_version() { # the tag the node reports for itself, e.g. v1.14.7
  # `talosctl version` has no -o json, so read the Server section: the first
  # Tag: after the Server: header is the node's own version.
  tl version 2>/dev/null | awk '/^Server:/{s=1} s && /Tag:/{print $2; exit}'
}

# Kernel command line for a metal install lives in the *installer image*, built
# from an Image Factory schematic — not in the machine config (since 1.14 the two
# are mutually exclusive). console=ttyS0 makes an unbootable node diagnosable,
# talos.dashboard.disabled=1 is the deviation Sidero themselves make, and it is the
# one that costs memory, so it is measured rather than assumed (see talos_dashboard).
talos_kernel_args() { printf '%s' "${BENCH_TALOS_EXTRA_KERNEL_ARGS:-console=ttyS0,talos.dashboard.disabled=1}"; }

talos_schematic_installer() {
  local args; args="$(talos_kernel_args)"
  local json
  json="$(printf '%s' "$args" | tr ',' '\n' | jq -R 'select(length>0)' \
          | jq -s '{customization:{extraKernelArgs:.}}')" || return 1
  local id
  id="$(curl -fsS --max-time "${BENCH_TALOS_FACTORY_TIMEOUT:-45}" \
          -X POST https://factory.talos.dev/schematics \
          -H 'Content-Type: application/json' -d "$json" 2>/dev/null \
        | jq -r '.id // empty')" || return 1
  case "$id" in
    *[!a-fA-F0-9]*|'') return 1 ;;
    [a-fA-F0-9][a-fA-F0-9][a-fA-F0-9][a-fA-F0-9][a-fA-F0-9][a-fA-F0-9]*) ;;
    *) return 1 ;;
  esac
  printf 'factory.talos.dev/installer/%s:%s' "$id" "${TALOS_VERSION}"
}

phase_pre() {
  need_cmd talosctl kubectl jq curl
  CFG_DIR="$(state_dir talos)/config"
  rm -rf "$CFG_DIR"; mkdir -p "$CFG_DIR"
  # The secrets bundle IS the cluster's PKI. Without pinning it, every run would
  # mint a new CA and admin client, and an already-installed node (bench/provision.sh
  # talos --no-reset) would then reject the fresh talosconfig with an auth error
  # that looks like a dead node. `vm.sh reset` clears the state dir, so a fresh
  # install still gets fresh secrets.
  SECRETS_FILE="$(state_dir talos)/secrets.yaml"
  ensure_state_dir talos >/dev/null
  [ -n "${TALOS_VERSION:-}" ] || die "TALOS_VERSION unresolved"
  EP="127.0.0.1:$(distro_port talos talos)"
}

phase_install() {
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
  # Whether the dashboard runs is recorded, not inferred: it is a live process, it is
  # the deviation Sidero call out, and "did we ask for it" is not the same question as
  # "did the node get it" — the factory fallback above is exactly the case where the
  # two come apart.
  case ",${TALOS_ARGS_USED// /}," in
    *,talos.dashboard.disabled=1,*) TALOS_DASHBOARD=off ;;
    *)                              TALOS_DASHBOARD=on ;;
  esac

  # variant_suffix below reads these back from the record rather than re-deriving them,
  # so the label cannot drift away from the node that was measured.
  record_meta talos "$(jq -n --arg a "$TALOS_ARGS_USED" --arg i "$TALOS_IMG_USED" \
        --arg d "$TALOS_DASHBOARD" --arg v "$(lock_get TALOS_VERSION)" \
    '{talos_extra_kernel_args:$a, installer_image:$i, talos_dashboard:$d, talos_version_used:$v}')"

  log "talos: generating machine config (Kubernetes ${K8S_VERSION}, Talos ${TALOS_VERSION})"
  # slirp gives the guest 10.0.2.15; the API server must advertise an address the
  # node itself can serve, and 127.0.0.1 has to be a SAN because every access from
  # this host goes through a port forward.
  talosctl gen config bench "https://10.0.2.15:6443" \
    --output-dir "$CFG_DIR" --output-types controlplane,talosconfig \
    --with-examples=false --with-cluster-discovery=false \
    --install-disk /dev/vda \
    --install-image "${TALOS_IMG_USED}" \
    --kubernetes-version "${K8S_VERSION}" \
    --additional-sans "127.0.0.1,10.0.2.15" >/dev/null \
    || die "talos: talosctl gen config failed"
  [ -s "$CFG_DIR/controlplane.yaml" ] || die "talos: gen config wrote no controlplane.yaml"

  # Validate offline before handing anything to the node: a rejected config used
  # to look like a very slow install, because apply-config just kept waiting for
  # a reboot that could never happen.
  local vout
  if ! vout="$(talosctl validate --config "$CFG_DIR/controlplane.yaml" --mode metal 2>&1)"; then
    printf '%s\n' "$vout" | sed 's/^/  /' >&2
    die "talos: the generated machine config is not valid for metal — this is a harness bug, see bench/provision/talos.sh"
  fi

  # cheap assertions, so a gen-config flag that silently stops existing upstream
  # fails here rather than as a version nobody noticed measuring
  grep -qF "${TALOS_KUBELET_IMAGE}" "$CFG_DIR/controlplane.yaml" \
    || die "talos: ${TALOS_KUBELET_IMAGE} is not in the config — Kubernetes parity would be lost"
  grep -qF "${TALOS_IMG_USED}" "$CFG_DIR/controlplane.yaml" \
    || die "talos: ${TALOS_IMG_USED} is not in the config"
  # the blog compares each distro with its own default CNI; for Talos that is
  # Flannel and the README says so — shout if upstream ever changes the default
  grep -q "Flannel" "$CFG_DIR/controlplane.yaml" \
    || warn "talos: the default CNI is no longer Flannel — update the README's CNI table"

  record_meta talos "$(jq -n --arg i "${TALOS_IMG_USED}" '{installer_image:$i}')"

  # A fresh overlay boots the live ISO and installs once the config is applied; a
  # disk that already carries Talos boots straight into the installed system.
  # Which one we booted is taken from the state instead of guessed, because
  # waiting for the maintenance API on an installed node waits forever.
  local installed; installed="$(meta_get talos installed || true)"
  if [ "$installed" = true ]; then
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
    # apply-config in maintenance mode returns as soon as the config is accepted
    # ("Applied configuration without a reboot"); the install then runs inside the
    # guest, pulling the installer image over slirp NAT. It takes minutes, and
    # nothing here touches QEMU while it does — killing the VM mid-install leaves
    # a half-written disk that boots nothing.
    local apply_log; apply_log="$(state_dir talos)/apply-config.log"
    if ! tl_maint apply-config --file "$CFG_DIR/controlplane.yaml" >"$apply_log" 2>&1; then
      if grep -qE "unknown keys|error decoding document|validation|InvalidArgument" "$apply_log"; then
        sed -n '1,20p' "$apply_log" | sed 's/^/  /' >&2
        die "talos: the API rejected the machine config (see $apply_log)"
      fi
      warn "talos: apply-config returned non-zero (see $apply_log); waiting anyway to see if the install proceeds"
      sed -n '1,5p' "$apply_log" | sed 's/^/  /'
    fi

    # The completion signal is the authenticated API answering: machined serves
    # it only on the installed system. If maintenance answers instead, the node
    # rebooted into the live ISO again (boot order is firmware-dependent), so drop
    # the ISO and boot the installed disk.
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
  local bout; bout="$(tl bootstrap 2>&1)" || {
    case "$bout" in
      *"not empty"*|*AlreadyExists*) log "talos: etcd already bootstrapped, continuing" ;;
      *) warn "talos: bootstrap returned non-zero: $(printf '%s' "$bout" | tail -1)" ;;
    esac
  }

  talosctl kubeconfig "$CFG_DIR/kubeconfig" --nodes "${EP%%:*}" --endpoints "$EP" \
    --talosconfig "$CFG_DIR/talosconfig" --force --merge=false >/dev/null 2>&1 \
    || die "talos: could not fetch kubeconfig"
  # it points at 10.0.2.15, which only exists inside the guest; everything from
  # this host goes through the forwarded API port
  local api cluster
  api="$(distro_port talos api)"
  cluster="$(kubectl --kubeconfig="$CFG_DIR/kubeconfig" config view -o jsonpath='{.clusters[0].name}' 2>/dev/null)"
  [ -n "$cluster" ] || die "talos: kubeconfig has no cluster to rewrite"
  kubectl --kubeconfig="$CFG_DIR/kubeconfig" config set-cluster "$cluster" \
    --server="https://127.0.0.1:$api" >/dev/null \
    || die "talos: could not repoint the kubeconfig at 127.0.0.1:$api"
}

# Overrides this leg's variant_suffix already names (see lib.sh:variant_parts).
VARIANT_COVERS=(TALOS_VERSION)

variant_suffix() { # distro — see lib.sh:variant_parts
  # Read back what was recorded about this node, so the label describes the machine
  # and not the request. An absent record (a --no-reset re-measure of an old state
  # dir) falls back to what this process would have asked for.
  local dash; dash="$(meta_get talos talos_dashboard)"
  if [ -z "$dash" ]; then
    case ",$(talos_kernel_args)," in
      *,talos.dashboard.disabled=1,*) dash=off ;;
      *)                              dash=on ;;
    esac
  fi
  if [ "$dash" = on ]; then printf 'dashboard-on\n'; fi
  # Version, from the node outward: what it reports about itself beats what this run
  # asked for, which beats what the lock pins. A row labelled as a beta because a flag
  # said so, while the machine is actually the pinned release, is the same lie in the
  # other direction as a stale ISO symlink.
  local seen declared
  seen="$(meta_get talos talos_version)"                      # talosctl version, from the node
  [ -n "$seen" ] || seen="$(meta_get talos talos_version_used)"
  [ -n "$seen" ] || seen="$(lock_get TALOS_VERSION)"
  declared="$(lock_declared TALOS_VERSION)"
  if [ "$seen" != "$declared" ]; then printf 'talos-%s\n' "$seen"; fi
}

# There is no shell to ssh into, but the machine API reads files, which is enough to
# answer the datastore question instead of asserting it: the etcd appliance keeps a
# real member directory, and the image carries no Kine binary at all, so there is no
# SQLite path that could be confused with it. Empty output means "could not tell", and
# record_datastore then records unknown/probed=false rather than the expected label.
# provision.sh calls this through the distro_datastore_probe hook when a leg defines it.
distro_datastore_probe() {
  if tl ls /var/lib/etcd/member/snap >/dev/null 2>&1; then
    printf 'ETCD_APPLIANCE\n'
    printf 'ETCD_MEMBER_DIR:/var/lib/etcd/member/snap\n'
  fi
}

phase_ready_check() {
  wait_node_ready talos || return 1
  # Ask the node what it booted with. A disk re-measured with --no-reset carries the
  # kernel arguments of whoever installed it, which may not be what this run asked
  # for, and the dashboard being on or off is worth getting right precisely because
  # it changes the numbers.
  local cmdline dash
  if cmdline="$(tl read /proc/cmdline 2>/dev/null)" && [ -n "$cmdline" ]; then
    case " $cmdline " in
      *" talos.dashboard.disabled=1 "*) dash=off ;;
      *)                               dash=on ;;
    esac
    if [ -n "$(meta_get talos talos_dashboard)" ] && [ "$(meta_get talos talos_dashboard)" != "$dash" ]; then
      warn "talos: the node reports dashboard=$dash but this run asked for $(meta_get talos talos_dashboard) — believing the node (cmdline: $cmdline)"
      record_meta talos "$(jq -n --arg d "$dash" '{talos_dashboard:$d}')"
    fi
    record_meta talos "$(jq -n --arg c "$cmdline" '{talos_cmdline:$c}')"
  else
    warn "talos: could not read /proc/cmdline over the API — the dashboard state stays as recorded at install time"
  fi
  # the OS version and the Kubernetes version are different facts: `talosctl
  # version` reports Talos itself, the kubelet reports Kubernetes. Recording the
  # first in the second slot makes the parity check compare v1.14.7 against the
  # pinned 1.37 and warn about a mismatch that does not exist.
  record_meta talos "$(jq -n --arg v "$(talos_server_version)" '{talos_version:$v}')"
  record_installed_versions talos \
    "talos $(lock_get TALOS_VERSION)" "$(guest_version talos)"
}
