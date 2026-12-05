# shellcheck shell=bash
# Kairos — a meta-distribution: an immutable Ubuntu-derived base (Hadron) plus the
# bundled k3s. The ISO comes pre-flavoured from upstream
# (…-standard-amd64-generic-vX-k3sv1.37.y+k3s1.iso), so the Kubernetes version is
# fixed by which ISO we fetched, not by us; it is recorded from the asset name.
#
# Boot flow: live ISO → explicit install to disk → reboot into the installed
# system. Measuring the live ISO would be flat wrong — it runs from a RAM overlay,
# which skews the memory and disk rows and leaves k3s writing to tmpfs.
#
# Two things this leg learned the hard way, on Kairos v4.8 ("hadron"):
#
#   * An `install:` stanza in the cidata cloud-config does not auto-install
#     anything. The ISO boots `kairos-interactive.service` instead and simply waits
#     for a human. What installs is `kairos-agent manual-install <config.yaml>`,
#     driven by us, over SSH.
#   * That config needs the user in Kairos' own schema — `groups: [admin]`, not
#     `group:` and not cloud-init's `sudo: ALL=(ALL) NOPASSWD:ALL`. The installer
#     aborts with "no users found in any stage that are part of the 'admin' group"
#     otherwise, which reads like a partitioning error but is about the user block.
#
# k3s's kubeconfig on the installed system is 0600 root-owned (the agent warns
# "Unable to read /etc/rancher/k3s/k3s.yaml" and kubectl then tries
# localhost:8080), so every k3s call on Kairos goes through sudo. Verified with
# sudo, the node is Ready; without it the leg waits for a Ready that it cannot see.
guest_kubectl() { printf 'sudo k3s kubectl'; }

# Users-only cidata seed: its whole job is to let us SSH into the live ISO. The
# installed system gets its user from the install config instead, so nothing here
# can trigger a reinstall on a later boot.
kairos_seed_iso() {
  local state seed_dir seed_iso pubkey
  state="$(state_dir kairos)"
  seed_dir="$state/seed"
  seed_iso="$state/seed.iso"
  pubkey="$(cat "${BENCH_SSH_KEY:-$HOME/.ssh/id_rsa}.pub")"

  mkdir -p "$seed_dir"
  printf 'instance-id: bench-kairos-live-%s\nlocal-hostname: kairos\n' "$(date -u +%s)" > "$seed_dir/meta-data"
  cat > "$seed_dir/user-data" <<EOF
#cloud-config
hostname: kairos
users:
  - name: ${SSH_USER_KAIROS}
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - ${pubkey}
EOF
  if [ ! -s "$seed_iso" ] || [ "${BENCH_FORCE_SEED:-0}" = 1 ]; then
    need_cmd mkisofs; rm -f "$seed_iso"
    mkisofs -quiet -o "$seed_iso" -V cidata -r -J "$seed_dir" >/dev/null
  fi
  printf '%s' "$seed_iso"
}

# The config `kairos-agent manual-install` takes: where to write, and who gets in
# afterwards. `groups: [admin]` is the part that is easy to get wrong.
kairos_install_config() {
  local state out pubkey
  state="$(state_dir kairos)"
  mkdir -p "$state"          # the state dir is wiped by `vm.sh reset`; this helper runs before any boot
  out="$state/install.yaml"
  pubkey="$(cat "${BENCH_SSH_KEY:-$HOME/.ssh/id_rsa}.pub")"
  cat > "$out" <<EOF
#cloud-config
install:
  devices:
    - device: /dev/vda
users:
  - name: ${SSH_USER_KAIROS}
    groups: [admin]
    shell: /bin/bash
    ssh_authorized_keys:
      - ${pubkey}
EOF
  printf '%s' "$out"
}

phase_pre() { ensure_state_dir kairos >/dev/null; }

phase_install() {
  local d=kairos cfg timeout="${BENCH_KAIROS_INSTALL_TIMEOUT:-900}"
  cfg="$(kairos_install_config)"

  "$BENCH_DIR/vm.sh" up "$d" --iso --seed "$(kairos_seed_iso)"
  wait_for_ssh "$d" 420 || die "$d: live ISO never came up on ssh — bench/vm.sh logs $d"

  push_file "$d" "$cfg" "/tmp/kairos-install.yaml"

  # Explicit installer, and its exit status is the completion signal. The previous
  # version polled for a live `kairos-agent` process — but the agent unit is
  # *inactive* on this ISO (the interactive installer unit is what runs), so pgrep
  # returned nothing, the harness logged "install finished after 0m00s", and it
  # rebooted onto a 196 KB disk with nothing on it. Never infer completion from the
  # absence of a process you guessed the name of.
  log "$d: installing to /dev/vda (kairos-agent manual-install)"
  local apply_log; apply_log="$(state_dir "$d")/install.log"
  if ! vm_run "$d" "sudo timeout $timeout kairos-agent manual-install /tmp/kairos-install.yaml" \
        >"$apply_log" 2>&1; then
    sed -n '1,25p' "$apply_log" | sed 's/^/  /' >&2
    die "$d: kairos-agent manual-install failed — full output in $apply_log"
  fi

  # Say it out loud, because an installer that "succeeded" in seconds is the exact
  # shape of the bug above. Verification is positive and comes from two sides: the
  # host-side overlay has to have grown (an empty one is ~200 KB), and inside the
  # guest blkid has to report the ext4 filesystems Kairos formats — bios/oem/
  # recovery/state/persistent. Ask blkid, not lsblk: busybox lsblk on the live ISO
  # prints no FSTYPE column at all, so an lsblk-based check reports "0 filesystems"
  # on a perfectly installed disk.
  local written parts
  written="$(stat -c%s "$(state_dir "$d")/disk.qcow2" 2>/dev/null || echo 0)"
  parts="$(vm_run "$d" "sudo blkid 2>/dev/null | grep -c 'TYPE=\"ext4\"'" || true)"
  { [ "${parts:-0}" -ge 3 ] && [ "$written" -gt 100000000 ]; } \
    || die "$d: installer returned success but the disk looks empty (${parts:-0} ext4 filesystems, $written bytes in the overlay) — that is not an installed system, see $apply_log"
  log "$d: installed ($parts ext4 filesystems on /dev/vda, $(numfmt --to=iec "$written" 2>/dev/null || echo "${written} bytes") in the overlay)"

  "$BENCH_DIR/vm.sh" down "$d"
  "$BENCH_DIR/vm.sh" up "$d"          # the installed disk: no ISO, no seed
  wait_for_ssh "$d" 420 || die "$d: installed system never came up on ssh — bench/vm.sh logs $d"

  if [ "$DATASTORE" = etcd ]; then
    # Kairos ships k3s, and k3s ships on SQLite behind Kine, so this is the row
    # that needs the switch. Same first-start rule as RKE2: the datastore is
    # chosen when the cluster is created and never revisited. That is only
    # possible here because k3s does *not* start itself on the installed system
    # (checked: inactive until we enable it), so the config can be in place before
    # anything has written a database.
    local cfg; cfg="$(state_dir "$d")/k3s-cluster-init.yaml"
    printf 'cluster-init: true\n' > "$cfg"
    vm_scp "$d" "$cfg" /tmp/k3s-cluster-init.yaml
    vm_run "$d" "sudo install -d /etc/rancher/k3s \
      && sudo install -m 0644 /tmp/k3s-cluster-init.yaml /etc/rancher/k3s/config.yaml" \
      || die "$d: could not install /etc/rancher/k3s/config.yaml"
    # Refuse loudly here instead of mysteriously later: k3s will not move a cluster
    # that already has a SQLite database, and the failure shows up as a node that
    # never goes Ready, ten minutes and one unhelpful log from now.
    if vm_run "$d" "sudo test -e /var/lib/rancher/k3s/server/db/state.db" 2>/dev/null; then
      die "$d: k3s already has a SQLite database — a cluster created on SQLite cannot move to etcd; bench/vm.sh reset $d and re-run"
    fi
  fi

  vm_run "$d" "systemctl is-active --quiet k3s || sudo systemctl enable --now k3s" \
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
