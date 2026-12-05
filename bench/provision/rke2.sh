# shellcheck shell=bash
# RKE2 — the "hardened, default-everything" distro. Canal CNI by default, which is
# part of why it carries the heaviest idle footprint.
#
# Datastore, because this one is easy to get wrong: with no flags RKE2 runs
# **embedded SQLite behind Kine** (/var/lib/rancher/rke2/db/db), not etcd. etcd
# needs `cluster-init: true`, which is what BENCH_DATASTORE=etcd adds below. The
# blog's own inclusion rule ("must be able to grow an HA control plane") argues
# for etcd — a sqlite RKE2 cannot add a second server — but the defaults table
# measures what `curl | sh` actually gives you, so the flag stays optional and
# record_datastore writes down which one really ran.
guest_kubectl() {
  printf 'export KUBECONFIG=/etc/rancher/rke2/rke2.yaml PATH=$PATH:/var/lib/rancher/rke2/bin; kubectl'
}

phase_pre() {
  [ -n "${RKE2_VERSION:-}" ] || die "RKE2_VERSION unresolved"
}

phase_install() {
  local d=rke2 pre_start=""
  if [ "$DATASTORE" = etcd ]; then
    # Written before the service's first start, and that ordering is the entire
    # point: RKE2 chooses its datastore when the cluster is created and refuses to
    # change it afterwards, so a config.yaml dropped in after the first boot is a
    # no-op that still *reads* like etcd if anyone looks at the file.
    pre_start='install -d /etc/rancher/rke2
    printf "cluster-init: true\n" > /etc/rancher/rke2/config.yaml'
  fi
  vm_run "$d" "set -e
    curl -sfL https://get.rke2.io -o /tmp/rke2-install.sh
    INSTALL_RKE2_VERSION=${RKE2_VERSION} sh /tmp/rke2-install.sh
    $pre_start
    systemctl enable rke2-server.service
    systemctl start rke2-server.service
  " || die "$d: rke2 install failed ($(state_dir "$d")/serial.log)"
}

phase_ready_check() {
  wait_node_ready rke2 || return 1
  record_installed_versions rke2 "${RKE2_VERSION}" "$(guest_version rke2)"
}
