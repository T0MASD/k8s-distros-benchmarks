# shellcheck shell=bash
# k3s — measured with embedded etcd (--cluster-init), because the blog only
# counts distros that could grow an HA control plane, which rules out the
# default sqlite datastore. Otherwise stock defaults, as in the blog.
#
# That makes this leg identical in both datastore tables on purpose: --datastore=
# default does not mean "whatever k3s does when you install it", it means "the
# distro's own defaults once it satisfies the inclusion rule". A sqlite k3s is a
# different product from the one being compared, and it is not single-node-
# comparable with the rest either — it cannot add a second server.
guest_kubectl() { printf 'export KUBECONFIG=/etc/rancher/k3s/k3s.yaml; k3s kubectl'; }

phase_pre() {
  [ -n "${K3S_VERSION:-}" ] || die "K3S_VERSION unresolved"
}

phase_install() {
  local d=k3s
  vm_run "$d" "set -e
    curl -sfL https://get.k3s.io -o /tmp/install.sh
    INSTALL_K3S_VERSION=${K3S_VERSION} \
    INSTALL_K3S_EXEC='--cluster-init' \
    sh /tmp/install.sh
    systemctl is-active --quiet k3s
  " || die "$d: k3s install failed ($(state_dir "$d")/serial.log)"
}

phase_ready_check() {
  wait_node_ready k3s || return 1
  record_installed_versions k3s "${K3S_VERSION}" "$(guest_version k3s)"
}
