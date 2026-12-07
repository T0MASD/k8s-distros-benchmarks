# shellcheck shell=bash
# Kairos — a meta-distribution: an immutable base OS plus a bundled Kubernetes, both
# baked into the ISO upstream ships (…-standard-amd64-generic-vX-k3sv1.37.y+k3s1.iso),
# so the Kubernetes version is fixed by which ISO we fetched, not by us; it is read
# from the asset name and then checked against the node.
#
# The base is Hadron — the Kairos team's own musl+systemd distribution, and since
# v4.4.0 the only one on the standard amd64 ISOs. The Sidero post measured Kairos in
# July 2025, when releases shipped Alpine/Ubuntu/Debian bases with k3s 1.30-1.32:
# that row and this one are not the same operating system.
#
# Boot flow: live ISO → kairos-agent manual-install to disk → reboot into the
# installed system. Measuring the live ISO would be wrong: it runs from a RAM
# overlay, skewing memory and disk and leaving k3s writing to tmpfs.
#
# Learned on v4.8:
#   * an `install:` stanza in cloud-config installs nothing — the ISO waits for a
#     human at kairos-interactive.service; `kairos-agent manual-install` is the way
#   * the install config needs the user in Kairos' own schema (`groups: [admin]`),
#     or it aborts with "no users found … part of the 'admin' group"
#   * /etc/rancher/k3s/k3s.yaml is 0600 root, so every k3s call goes through sudo
# In etcd mode the bundled k3s joins the harness's own standalone etcd rather than
# --cluster-init: bench/provision/standalone-etcd.sh.
. "$BENCH_DIR/provision/standalone-etcd.sh"

guest_kubectl() {
  # Follows the unit the installed system actually runs (recorded by
  # phase_install), not the flavour the ISO name promised.
  case "$(meta_get kairos kairos_service || true)" in
    k0scontroller.service|k0sservice.service) printf 'sudo k0s kubectl' ;;
    *) printf 'sudo k3s kubectl' ;;
  esac
}

# What the ISO's own name claims about it. Two naming shapes exist upstream:
#   kairos-hadron-v0.6.3-standard-amd64-generic-v4.8.0-k3sv1.37.2+k3s1.iso   (v4.x)
#   kairos-alpine-3.21-standard-amd64-generic-v3.4.1k3s1.32.3-k3s1.iso       (v3.x)
# Parsed rather than assumed: these are the words the published table uses, and an
# overridden KAIROS_ISO_NAME has to show up in the row.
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
    # The Kubernetes baked into the image, e.g. v1.37.2+k3s1 or v1.37.2+k0s.1 — from
    # the name, because the lock's KAIROS_BUNDLED_K8S describes only the locked image.
    bundled_k8s)  printf '%s' "$(printf '%s' "${name%.iso}" | sed -n 's/.*-generic-v[0-9][0-9.]*-//p' | sed 's/^k[30]s//')" ;;
  esac
}

# Overrides variant_suffix already describes, so lib.sh does not also append a raw
# KEY=value part for them.
# shellcheck disable=SC2034  # read by lib.sh:variant_parts
VARIANT_COVERS=(KAIROS_ISO_NAME KAIROS_ISO_URL KAIROS_VERSION)

variant_suffix() { # see lib.sh:variant_parts. An overridden image is named after
  # what ran — hadron-v0.6.3-k0s, alpine-3.21 — not after versions.conf.
  local used part flav bver v
  used="$(lock_get KAIROS_ISO_NAME)"
  if [ "$used" != "$(lock_declared KAIROS_ISO_NAME)" ] || [ "$(lock_get KAIROS_VERSION)" != "$(lock_declared KAIROS_VERSION)" ] \
     || [ "$(lock_get KAIROS_ISO_URL)" != "$(lock_declared KAIROS_ISO_URL)" ]; then
    part="$(kairos_iso_field base)"; flav="$(kairos_iso_field flavour)"
    bver="$(kairos_iso_field base_version)"
    if [ -n "$part" ]; then
      [ -n "$bver" ] && part="$part-$bver"
      [ -n "$flav" ] && [ "$flav" != k3s ] && part="$part-$flav"
    else
      part="$(basename "$used" .iso)"   # upstream renamed its assets; say what we can
    fi
    printf '%s\n' "$part"
  fi
  # A core image ships no Kubernetes at all (it fails the blog's criteria), so it
  # must never blend into the standard rows.
  v="$(kairos_iso_field variant)"
  [ -n "$v" ] && [ "$v" != standard ] && printf 'kairos-%s\n' "$v"
  return 0
}

# Users-only cidata seed: its whole job is to let us SSH into the live ISO. The
# installed system gets its user from the install config instead, so nothing here
# can trigger a reinstall on a later boot.
kairos_seed_iso() {
  local state seed_dir
  state="$(state_dir kairos)"
  seed_dir="$state/seed"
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
      - $(ssh_pubkey)
EOF
  make_seed_iso "$state"
}

# The config `kairos-agent manual-install` takes: where to write, and who gets in
# afterwards. `groups: [admin]` is the part that is easy to get wrong.
kairos_install_config() {
  local out; out="$(ensure_state_dir kairos)/install.yaml"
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
      - $(ssh_pubkey)
EOF
  printf '%s' "$out"
}

phase_pre() {
  ensure_state_dir kairos >/dev/null
  # Record what the image says it is — base OS, its version, flavour — before anything boots.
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

# On Kairos /var is a RAM-backed overlay; only listed paths (/var/lib/rancher,
# /usr/local, …) reach the disk. Left there, etcd writes to memory and the row
# shows almost no disk I/O. Bind the etcd directory onto the persistent partition.
kairos_persist_etcd_dir() { # distro
  vm_run "$1" "set -e
    sudo mkdir -p /usr/local/bench-etcd $ETCD_DIR
    sudo mount --bind /usr/local/bench-etcd $ETCD_DIR
    [ \"\$(sudo findmnt -n -o FSTYPE -T $ETCD_DIR)\" != overlay ]
  " || die "$1: could not put $ETCD_DIR on the persistent partition — etcd would write to RAM"
}

phase_install() {
  local d=kairos cfg timeout="${BENCH_KAIROS_INSTALL_TIMEOUT:-900}"
  cfg="$(kairos_install_config)"

  "$BENCH_DIR/vm.sh" up "$d" --iso --seed "$(kairos_seed_iso)"
  wait_for_ssh "$d" 420 || die "$d: live ISO never came up on ssh — bench/vm.sh logs $d"

  vm_scp "$d" "$cfg" /tmp/kairos-install.yaml

  # The installer is run explicitly and its exit status is the completion signal;
  # never infer completion from the absence of a process.
  log "$d: installing to /dev/vda (kairos-agent manual-install)"
  local apply_log; apply_log="$(state_dir "$d")/install.log"
  if ! vm_run "$d" "sudo timeout $timeout kairos-agent manual-install /tmp/kairos-install.yaml" \
        >"$apply_log" 2>&1; then
    sed -n '1,25p' "$apply_log" | sed 's/^/  /' >&2
    die "$d: kairos-agent manual-install failed — full output in $apply_log"
  fi

  # Verify positively, from two sides: the host-side overlay has grown (an empty
  # one is ~200 KB), and the guest's blkid reports the ext4 filesystems Kairos
  # formats. blkid, not lsblk: busybox lsblk prints no FSTYPE column.
  local written parts
  written="$(stat -c%s "$(state_dir "$d")/disk.qcow2" 2>/dev/null || echo 0)"
  parts="$(vm_run "$d" "sudo blkid 2>/dev/null | grep -c 'TYPE=\"ext4\"'" || true)"
  { [ "${parts:-0}" -ge 3 ] && [ "$written" -gt 100000000 ]; } \
    || die "$d: installer returned success but the disk looks empty (${parts:-0} ext4 filesystems, $written bytes in the overlay) — that is not an installed system, see $apply_log"
  log "$d: installed ($parts ext4 filesystems on /dev/vda, $(numfmt --to=iec "$written" 2>/dev/null || echo "${written} bytes") in the overlay)"

  "$BENCH_DIR/vm.sh" down "$d"
  "$BENCH_DIR/vm.sh" up "$d"          # the installed disk: no ISO, no seed
  wait_for_ssh "$d" 420 || die "$d: installed system never came up on ssh — bench/vm.sh logs $d"

  # What did the image actually bundle? The ISO name is a claim; the unit list on
  # the node is the authority, and guest_kubectl reads the recorded unit back.
  local flav unit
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
    # Both bundled options ship on SQLite behind Kine and fix their datastore when
    # the cluster is created. The config can go in first because Kairos leaves the
    # bundled unit inactive on the installed system until we enable it.
    case "$unit" in
      k3s.service) kairos_persist_etcd_dir "$d"
                   etcd_standalone_install "$d"; k3s_use_standalone_etcd "$d" ;;
      *)           k0s_use_etcd "$d" ;;
    esac
  fi

  # Start whatever the image bundled. For k0s that means `k0s install controller
  # --single` (as in the plain k0s leg): the preset k0scontroller.service is a
  # controller with no worker, so enabling it alone never registers a node. The
  # /etc/k0s/k0s.yaml written above is read at this moment.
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
  # the same gate the k3s leg runs: an ignored datastore config leaves SQLite on disk
  if [ "$DATASTORE" = etcd ] \
     && [ "$(meta_get kairos kairos_service || true)" = "k3s.service" ]; then
    etcd_standalone_gate kairos /var/lib/rancher/k3s/server/db/state.db
  fi
  # the version baked into the ISO, v-prefixed like every other distro's
  local bundled osr pretty id name version claim
  bundled="$(kairos_iso_field bundled_k8s)"; [ -n "$bundled" ] || bundled="${KAIROS_BUNDLED_K8S:-}"
  [ -n "$bundled" ] && bundled="v${bundled#v}"
  # What the node says it is, from /etc/os-release: the ISO's filename is a
  # claim, this is the observation, and the report prints it.
  osr="$(vm_run kairos 'cat /etc/os-release 2>/dev/null' || true)"
  osr_field() { printf '%s\n' "$osr" | sed -n "s/^$1=//p" | head -1 | tr -d '"'; }
  pretty="$(osr_field PRETTY_NAME)"; id="$(osr_field ID)"
  name="$(osr_field NAME)"; version="$(osr_field VERSION_ID)"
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
