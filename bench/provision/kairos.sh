# shellcheck shell=bash
# Kairos — a meta-distribution: an immutable base OS plus a bundled Kubernetes, both
# baked into the ISO upstream ships (…-standard-amd64-generic-vX-k3sv1.37.y+k3s1.iso),
# so the Kubernetes version is fixed by which ISO we fetched, not by us; it is recorded
# from the asset name and then checked against the node.
#
# The base OS is Hadron, and that is worth stating because it changed recently enough
# to matter when comparing against anyone's numbers: Hadron is the Kairos team's own
# from-scratch distribution (musl + systemd, vanilla kernel, no package manager), not a
# repackaged Ubuntu or Alpine, and since v4.4.0 every standard amd64 ISO in the release
# is a Hadron one — there is no other base to choose. The Sidero post measured Kairos in
# July 2025, when a release shipped ~90 ISOs across Alpine/Ubuntu/Debian/etc with k3s
# 1.30-1.32, so its Kairos row and this one are not the same operating system.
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
# In etcd mode the bundled k3s runs against the harness's own standalone etcd,
# not --cluster-init: bench/provision/standalone-etcd.sh explains the ruling.
. "$BENCH_DIR/provision/standalone-etcd.sh"

guest_kubectl() {
  # Which CLI to drive the node with depends on what the image bundled, and that is
  # taken from what the installed system actually runs (recorded by phase_install), not
  # from the ISO name we hoped to boot. The name decides what to look for; the unit
  # decides what to say.
  case "$(meta_get kairos kairos_service || true)" in
    k0scontroller.service|k0sservice.service) printf 'sudo k0s kubectl' ;;
    *) printf 'sudo k3s kubectl' ;;
  esac
}

# What the ISO's own name claims about it. Two naming shapes exist upstream:
#   kairos-hadron-v0.6.3-standard-amd64-generic-v4.8.0-k3sv1.37.2+k3s1.iso   (v4.x)
#   kairos-alpine-3.21-standard-amd64-generic-v3.4.1k3s1.32.3-k3s1.iso       (v3.x)
# Parsed rather than assumed, because these are the words the published table uses, and
# because an override of KAIROS_ISO_NAME (a different flavour or base, say) has to show
# up in the row rather than be described by whatever versions.conf says.
kairos_iso_field() { # field
  local name="${KAIROS_ISO_NAME:-}"
  case "$1" in
    base_raw)     printf '%s' "$(printf '%s' "$name" | sed -n 's/^kairos-\(.*\)-\(standard\|core\)-amd64-.*$/\1/p')" ;;
    variant)      printf '%s' "$(printf '%s' "$name" | sed -n 's/^kairos-.*-\(standard\|core\)-amd64-.*$/\1/p')" ;;
    base)         kairos_iso_field base_raw | sed -n 's/^\([a-z][a-z0-9]*\).*/\1/p' ;;
    base_version) kairos_iso_field base_raw | sed -n 's/^[a-z][a-z0-9]*-\{0,1\}\(v\{0,1\}[0-9][0-9.]*\).*/\1/p' ;;
    kairos_version) printf '%s' "$(printf '%s' "$name" | sed -n 's/.*-generic-\(v\{0,1\}[0-9][0-9.]*\).*/\1/p' | sed 's/\.*$//')" ;;
    # Two shapes: -k3sv1.37.2+k3s1 (v4.x) and -k3s1.32.3-k3s1 (v3.x).
    flavour)      printf '%s' "$(printf '%s' "$name" | sed -n 's/.*-\(k3s\|k0s\)v\{0,1\}[0-9].*/\1/p' || true)" ;;
    # The Kubernetes baked into the image, e.g. v1.37.2+k3s1 or v1.37.2+k0s.1. Read from
    # the name, because the lock's KAIROS_BUNDLED_K8S describes the *locked* image and an
    # overridden ISO (a k0s flavour, say) would otherwise be recorded with k3s's version.
    bundled_k8s)  printf '%s' "$(printf '%s' "${name%.iso}" | sed -n 's/.*-generic-v[0-9][0-9.]*-//p' | sed 's/^k[30]s//')" ;;
  esac
}

# The overrides this leg's variant_suffix already describes, so lib.sh does not also
# paste a raw KEY=value for them. Without this the label reads
# 'hadron-v0.6.3+kairos_iso_name=kairos-hadron-v0.6.3-standard-…-k3sv1.37.2+k3s1.iso'.
VARIANT_COVERS=(KAIROS_ISO_NAME KAIROS_ISO_URL KAIROS_VERSION)

variant_suffix() { # distro — see lib.sh:variant_parts. Named after the image that
  # actually ran (lock_get honours BENCH_OVERRIDE_), so an exploratory Kairos row is
  # labelled hadron-v0.6.3-k0s or alpine-3.21-k3s rather than after versions.conf.
  local used declared part flav
  used="$(lock_get KAIROS_ISO_NAME)"; declared="$(lock_declared KAIROS_ISO_NAME)"
  if [ "$used" != "$declared" ] || [ "$(lock_get KAIROS_VERSION)" != "$(lock_declared KAIROS_VERSION)" ] \
     || [ "$(lock_get KAIROS_ISO_URL)" != "$(lock_declared KAIROS_ISO_URL)" ]; then
    part="$(kairos_iso_field base)"; flav="$(kairos_iso_field flavour)"
    local bver; bver="$(kairos_iso_field base_version)"
    if [ -n "$part" ]; then
      [ -n "$bver" ] && part="$part-$bver"
      [ -n "$flav" ] && [ "$flav" != k3s ] && part="$part-$flav"
    else
      part="$(basename "$used" .iso)"   # upstream renamed its assets; say what we can
    fi
    printf '%s\n' "$part"
  fi
  # A core image ships no Kubernetes at all, which fails the blog's criteria outright —
  # it must never blend into the standard rows.
  local v; v="$(kairos_iso_field variant)"
  [ -n "$v" ] && [ "$v" != standard ] && printf 'kairos-%s\n' "$v"
  return 0
}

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

phase_pre() {
  ensure_state_dir kairos >/dev/null
  # Say what the image is, in the row's own words, before anything boots: the base OS,
  # its version, the flavour and the Kubernetes baked in. "Kairos" alone hides the fact
  # that since v4.4.0 the base is Hadron — the Kairos team's own musl+systemd
  # distribution — which is not the operating system the Sidero post measured.
  local base bver kvar flav iso url
  base="$(kairos_iso_field base)"; bver="$(kairos_iso_field base_version)"
  kvar="$(kairos_iso_field kairos_version)"; flav="$(kairos_iso_field flavour)"
  iso="$(lock_get KAIROS_ISO_NAME)"
  url="$(kairos_iso_url)"   # keeps the URL honest with an overridden ISO name
  record_meta kairos "$(jq -n \
    --arg iso "$iso" --arg url "$url" \
    --arg base "$base" --arg bver "$bver" --arg kver "$kvar" --arg flav "$flav" \
    --arg declared "$(lock_declared KAIROS_ISO_NAME)" \
    '{kairos_iso:$iso, kairos_iso_url:$url, kairos_base_os:$base, kairos_base_version:$bver,
      kairos_release:$kver, kairos_flavour:$flav, kairos_iso_declared:$declared}')"
  [ -n "$base" ] || warn "kairos: could not read a base OS out of the ISO name '$iso' — upstream may have renamed its assets; the row will not claim a base"
  log "kairos: image $iso (base: ${base:-unknown} ${bver:-?}, release ${kvar:-?}, flavour ${flav:-generic})"
}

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

  # What did the image actually bundle? The ISO name says what we fetched; the unit list
  # says what is installed, and the node is the authority. A k0s-flavour row driven with
  # `k3s kubectl` would sit waiting for a Ready that can never arrive, so the discovered
  # unit is recorded and guest_kubectl reads it back.
  local flav unit expect
  flav="$(kairos_iso_field flavour)"
  unit="$(vm_run "$d" "systemctl list-unit-files --no-legend 2>/dev/null | awk '\$1==\"k3s.service\"||\$1==\"k0scontroller.service\"||\$1==\"k0sservice.service\"{print \$1; exit}'" || true)"
  [ -n "$unit" ] \
    || die "$d: neither k3s nor a k0s unit is installed (the ISO's name claims flavour '${flav:-generic}') — the image is not what its filename says; bench/vm.sh logs $d has the boot"
  record_meta kairos "$(jq -n --arg u "$unit" --arg f "$flav" '{kairos_service:$u, kairos_flavour_installed:$f}')"
  case "${flav:-?}:$unit" in
    k3s:k3s.service|k0s:k0scontroller.service|k0s:k0sservice.service) ;;
    *) warn "kairos: the ISO name claims flavour '$flav' but the node runs '$unit' — driving '$unit' and labelling the row from the node" ;;
  esac
  log "$d: bundled Kubernetes on the installed system is $unit"

  if [ "$DATASTORE" = etcd ]; then
    # Both bundled options ship on SQLite behind Kine, and both fix their datastore when
    # the cluster is created, so the config has to be in place before anything writes a
    # database. That is possible here because Kairos does not start the bundled cluster on
    # the installed system until we enable it (checked: inactive).
    case "$unit" in
      k3s.service)
        # The same standalone etcd the k3s leg uses — never --cluster-init, which
        # would hide etcd inside the bundled k3s process (see standalone-etcd.sh).
        # Safe ordering: the bundled unit is still inactive here, so etcd is up
        # and healthy before anything could write a database.
        etcd_standalone_install "$d"
        local k3cfg; k3cfg="$(state_dir "$d")/k3s-etcd.yaml"
        cat > "$k3cfg" <<YAML
datastore-endpoint: https://127.0.0.1:2379
datastore-cafile: $ETCD_DIR/tls/ca.crt
datastore-certfile: $ETCD_DIR/tls/client.crt
datastore-keyfile: $ETCD_DIR/tls/client.key
YAML
        vm_scp "$d" "$k3cfg" /tmp/k3s-etcd.yaml \
          || die "$d: could not copy the k3s datastore config in"
        vm_run "$d" "sudo install -d /etc/rancher/k3s \
          && sudo install -m 0644 /tmp/k3s-etcd.yaml /etc/rancher/k3s/config.yaml" \
          || die "$d: could not install /etc/rancher/k3s/config.yaml"
        if vm_run "$d" "sudo test -e /var/lib/rancher/k3s/server/db/state.db" 2>/dev/null; then
          die "$d: k3s already has a SQLite database — a cluster created on SQLite cannot move to etcd; bench/vm.sh reset $d and re-run"
        fi
        ;;
      k0scontroller.service|k0sservice.service)
        local k0cfg; k0cfg="$(state_dir "$d")/k0s-etcd.yaml"
        cat > "$k0cfg" <<'YAML'
apiVersion: kube.k0sproject.io/v1beta1
kind: ClusterConfig
metadata:
  name: k0s
spec:
  storage:
    type: etcd
YAML
        vm_scp "$d" "$k0cfg" /tmp/k0s-etcd.yaml
        vm_run "$d" "sudo install -d /etc/k0s \
          && sudo install -m 0644 /tmp/k0s-etcd.yaml /etc/k0s/k0s.yaml \
          && sudo k0s config validate --config /etc/k0s/k0s.yaml" \
          || die "$d: /etc/k0s/k0s.yaml (storage.type=etcd) was rejected — not starting a cluster whose datastore we cannot trust"
        if vm_run "$d" "sudo test -e /var/lib/k0s/db/state.db" 2>/dev/null; then
          die "$d: k0s already has a SQLite database at /var/lib/k0s/db/state.db — reset the disk and re-run"
        fi
        ;;
    esac
  fi

  # Start whatever the image bundled — but on k0s's own terms, not the image's.
  # Measured: the preset k0scontroller.service is a plain `k0s controller` with no
  # --enable-worker (the image keeps the worker in a separate k0sworker.service),
  # so enabling it alone leaves the node with no kubelet and no registration —
  # seven minutes of waiting for a Ready that could never arrive. `k0s install
  # controller --single`, the flow the plain k0s leg proves on Ubuntu, rewrites
  # the unit as controller+worker; the /etc/k0s/k0s.yaml the etcd branch wrote
  # above is read at this moment, which is exactly when the datastore is decided.
  case "$unit" in
    k3s.service)
      vm_run "$d" "systemctl is-active --quiet k3s || sudo systemctl enable --now k3s" \
        || die "$d: bundled k3s is not running on the installed system"
      ;;
    k0scontroller.service|k0sservice.service)
      vm_run "$d" "set -e
        sudo k0s install controller --single
        systemctl is-active --quiet k0scontroller || sudo systemctl restart k0scontroller
      " || die "$d: 'k0s install controller --single' failed — bench/vm.sh logs $d has the k0s side"
      ;;
  esac
}

phase_ready_check() {
  wait_node_ready kairos || return 1
  # The same double gate the k3s leg runs: if the datastore config was ignored,
  # the bundled cluster made SQLite anyway and this row is not what the table
  # claims. The probe would catch it at label time; dying here saves the idle window.
  if [ "$DATASTORE" = etcd ] \
     && [ "$(meta_get kairos kairos_service || true)" = "k3s.service" ]; then
    etcd_standalone_gate kairos /var/lib/rancher/k3s/server/db/state.db
  fi
  # the version baked into the ISO, normalised to a v-prefixed string so the
  # report's parity check against K8S_MINOR works the same as for the others
  local bundled
  bundled="$(kairos_iso_field bundled_k8s)"; [ -n "$bundled" ] || bundled="${KAIROS_BUNDLED_K8S:-}"
  [ -n "$bundled" ] && bundled="v${bundled#v}"
  # What the node itself says it is, from /etc/os-release on the installed system. The
  # ISO's filename is a claim; this is the observation, and the report prints both so a
  # row described as "Kairos" can be checked against the base it really booted.
  local osr pretty id name version claim
  osr="$(vm_run kairos 'cat /etc/os-release 2>/dev/null' || true)"
  pretty="$(printf '%s\n' "$osr" | sed -n 's/^PRETTY_NAME=//p' | head -1 | tr -d '"')"
  id="$(printf '%s\n' "$osr" | sed -n 's/^ID=//p' | head -1 | tr -d '"')"
  name="$(printf '%s\n' "$osr" | sed -n 's/^NAME=//p' | head -1 | tr -d '"')"
  version="$(printf '%s\n' "$osr" | sed -n 's/^VERSION_ID=//p' | head -1 | tr -d '"')"
  record_meta kairos "$(jq -n --arg id "$id" --arg n "$name" --arg v "$version" --arg p "$pretty" \
    '{os_release_id:$id, os_release_name:$n, os_release_version:$v, os_release_pretty:$p}')"
  claim="$(meta_get kairos kairos_base_os)"
  if [ -n "$claim" ] && [ -n "$id" ]; then
    case "$(printf '%s' "$id$version" | tr '[:upper:]' '[:lower:]')" in
      *"$claim"*) log "kairos: node confirms the base — /etc/os-release says ${pretty:-$id} (ISO claimed $claim $(meta_get kairos kairos_base_version))" ;;
      *) warn "kairos: the ISO name claims base '$claim' but the node's /etc/os-release says '${pretty:-$id}' — believing the node; check what image was actually fetched" ;;
    esac
  fi
  record_installed_versions kairos "${bundled:-unknown}" "$(guest_version kairos)"
}
