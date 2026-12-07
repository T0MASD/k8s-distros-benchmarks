# shellcheck shell=bash
# RKE2 — the "hardened, default-everything" distro. Canal CNI by default, which is
# part of why it carries the heaviest idle footprint.
#
# Datastore, measured on the node: a plain `rke2 server` spawns its own
# `etcd --config-file=/var/lib/rancher/rke2/server/db/etcd/config`, and the Kine
# location /var/lib/rancher/rke2/db does not exist. So RKE2's default already is
# a standalone etcd and --datastore=etcd changes nothing here. `cluster-init:
# true` would swap in the *embedded* datastore — a different thing under test.
guest_kubectl() {
  printf 'export KUBECONFIG=/etc/rancher/rke2/rke2.yaml PATH=$PATH:/var/lib/rancher/rke2/bin; kubectl'
}

phase_pre() {
  [ -n "${RKE2_VERSION:-}" ] || die "RKE2_VERSION unresolved"
}

phase_install() {
  local d=rke2
  [ "$DATASTORE" != etcd ] || log "rke2: default datastore is already a stand-alone etcd -- nothing to normalise"
  vm_run "$d" "set -e
    curl -sfL https://get.rke2.io -o /tmp/rke2-install.sh
    INSTALL_RKE2_VERSION=${RKE2_VERSION} sh /tmp/rke2-install.sh
    systemctl enable rke2-server.service
    systemctl start rke2-server.service
  " || die "$d: rke2 install failed ($(state_dir "$d")/serial.log)"
}

phase_ready_check() {
  wait_node_ready rke2 || return 1
  record_installed_versions rke2 "${RKE2_VERSION}" "$(guest_version rke2)"
}
