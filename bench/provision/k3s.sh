# shellcheck shell=bash
# k3s — measured on an etcd that is its own process, never k3s's embedded one:
# a pinned etcd runs as bench-etcd.service and k3s connects to it over TLS on
# loopback (the why is in bench/provision/standalone-etcd.sh).
#
# This leg is the same in both datastore tables on purpose. "default" means the
# distro's own defaults once it satisfies the blog's inclusion rule, and a
# sqlite k3s is a different product that cannot add a second server.
# --cluster-init satisfies "etcd on the node" but not "etcd as its own process".
. "$BENCH_DIR/provision/standalone-etcd.sh"

guest_kubectl() { printf 'export KUBECONFIG=/etc/rancher/k3s/k3s.yaml; k3s kubectl'; }

phase_pre() {
  [ -n "${K3S_VERSION:-}" ] || die "K3S_VERSION unresolved"
}

phase_install() {
  local d=k3s
  # etcd and the datastore config first: a k3s started without an endpoint
  # creates a SQLite database that no later config can undo. SKIP_START keeps
  # the installer from starting the unit itself.
  etcd_standalone_install "$d"
  k3s_use_standalone_etcd "$d"
  vm_run "$d" "set -e
    curl -sfL https://get.k3s.io -o /tmp/install.sh
    INSTALL_K3S_VERSION=${K3S_VERSION} INSTALL_K3S_SKIP_START=true sh /tmp/install.sh
    sudo systemctl enable --now k3s
    systemctl is-active --quiet k3s
  " || die "$d: k3s install failed ($(state_dir "$d")/serial.log)"
}

phase_ready_check() {
  local d=k3s
  wait_node_ready "$d" || return 1
  etcd_standalone_gate "$d" /var/lib/rancher/k3s/server/db/state.db
  record_installed_versions "$d" "${K3S_VERSION}" "$(guest_version "$d")"
}
