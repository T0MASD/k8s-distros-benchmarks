# shellcheck shell=bash
# RKE2 — the "hardened, default-everything" distro. Canal CNI by default, which is
# part of why it carries the heaviest idle footprint.
#
# Datastore, because this one is easy to get wrong: a plain `rke2 server` spawns its
# own `etcd --config-file=/var/lib/rancher/rke2/server/db/etcd/config` with a real
# member directory, and /var/lib/rancher/rke2/db — where Kine would keep SQLite —
# does not exist. Measured on the node, twice, after the RKE2 datastore docs made me
# doubt it. So RKE2's default is a **stand-alone etcd**, exactly what the Sidero post
# says it tests for, and --datastore=etcd has nothing to change here. `cluster-init:
# true` would swap this for the *embedded* datastore: same engine, different process,
# i.e. a different thing under test, so we leave the default alone. record_datastore
# still probes and writes down what actually ran.
guest_kubectl() {
  printf 'export KUBECONFIG=/etc/rancher/rke2/rke2.yaml PATH=$PATH:/var/lib/rancher/rke2/bin; kubectl'
}

phase_pre() {
  [ -n "${RKE2_VERSION:-}" ] || die "RKE2_VERSION unresolved"
}

phase_install() {
  local d=rke2
  if [ "$DATASTORE" = etcd ]; then
    # Deliberately no changes (see the header): the default already gives a
    # stand-alone etcd, and cluster-init would replace it with the embedded one.
    log "rke2: default datastore is already a stand-alone etcd -- nothing to normalise"
  fi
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
