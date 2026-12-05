# shellcheck shell=bash
# Kairos — a meta-distribution: an immutable Ubuntu base plus the bundled k3s.
# The ISO comes pre-flavoured from upstream (…-standard-amd64-generic-vX-k3s…iso),
# so the Kubernetes version is fixed by which ISO we fetched, not by us.
#
# Boot flow: live ISO with an `install:` cloud-config auto-installs to the disk,
# then we reboot into the installed system. Measuring the live ISO would be
# wrong — it runs from RAM, which skews both the memory and disk rows.
guest_kubectl() { printf 'k3s kubectl'; }

kairos_seed_iso() { # mode(live|installed)
  local mode="$1" state seed_dir seed_iso pubkey extra
  state="$(state_dir kairos)"
  seed_dir="$state/seed"
  # two seeds, not one: the live ISO needs the `install:` stanza, and attaching
  # that same seed to the *installed* boot invites the agent to reinstall over
  # and over. The installed system gets a users-only seed.
  case "$mode" in
    live)      seed_iso="$state/seed.iso";          extra=$'\ninstall:\n  devices:\n    - device: /dev/vda' ;;
    installed) seed_iso="$state/seed-installed.iso"; extra="" ;;
    *) die "kairos_seed_iso: unknown mode '$mode'" ;;
  esac
  pubkey="$(cat "${BENCH_SSH_KEY:-$HOME/.ssh/id_rsa}.pub")"
  mkdir -p "$seed_dir"
  printf 'instance-id: bench-kairos-%s-%s\nlocal-hostname: kairos\n' "$mode" "$(date -u +%s)" > "$seed_dir/meta-data-$mode"
  cat > "$seed_dir/user-data-$mode" <<EOF
#cloud-config
hostname: kairos
users:
  - name: ${SSH_USER_KAIROS}
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - ${pubkey}
${extra}
EOF
  # mkisofs takes one directory, so give each seed its own
  local dir="$state/seed-$mode"
  rm -rf "$dir"; mkdir -p "$dir"
  cp "$seed_dir/meta-data-$mode" "$dir/meta-data"
  cp "$seed_dir/user-data-$mode" "$dir/user-data"
  if [ ! -s "$seed_iso" ] || [ "${BENCH_FORCE_SEED:-0}" = 1 ]; then
    need_cmd mkisofs; rm -f "$seed_iso"
    mkisofs -quiet -o "$seed_iso" -V cidata -r -J "$dir" >/dev/null
  fi
  printf '%s' "$seed_iso"
}

phase_pre() { SEED_ISO="$(kairos_seed_iso live)"; }

phase_install() {
  local d=kairos timeout="${BENCH_KAIROS_INSTALL_TIMEOUT:-900}" waited=0
  "$BENCH_DIR/vm.sh" up "$d" --iso --seed "$SEED_ISO"
  wait_for_ssh "$d" 420 || die "$d: live ISO never came up"

  log "$d: waiting for kairos-agent to finish writing /dev/vda"
  while [ "$waited" -lt "$timeout" ]; do
    # the installer runs as kairos-agent; once it is gone the disk is written
    if ! vm_run "$d" "pgrep -f 'kairos-agent' >/dev/null 2>&1"; then
      log "$d: install finished after $(dur "$waited")"
      break
    fi
    sleep 15; waited=$((waited + 15))
  done
  [ "$waited" -lt "$timeout" ] || die "$d: installer still running after $(dur "$timeout") — check $(state_dir "$d")/serial.log"

  "$BENCH_DIR/vm.sh" down "$d"
  "$BENCH_DIR/vm.sh" up "$d" --seed "$(kairos_seed_iso installed)"   # boot the installed disk
  wait_for_ssh "$d" 420 || die "$d: installed system never came up"
  vm_run "$d" "systemctl is-active --quiet k3s || (systemctl enable --now k3s)" \
    || die "$d: bundled k3s is not running on the installed system"
}

phase_ready_check() {
  wait_node_ready kairos || return 1
  # the version baked into the ISO, normalised to a v-prefixed string so the
  # report's parity check against K8S_MINOR works the same as for the others
  local bundled="${KAIROS_BUNDLED_K8S:-}"
  [ -n "$bundled" ] && bundled="v${bundled#v}"
  record_installed_versions kairos "${bundled:-unknown}" "$(guest_version kairos)"
}
