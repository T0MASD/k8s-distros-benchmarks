# shellcheck shell=bash
# k0s — single-node controller that is also the worker, embedded etcd, default
# kube-router CNI. Note k0s usually trails k3s by one patch release; the report
# prints the version each distro actually ran so that stays visible.
guest_kubectl() { printf 'k0s kubectl'; }

phase_pre() {
  SEED_ISO="$(ubuntu_seed_iso k0s)"
  [ -n "${K0S_VERSION:-}" ] || die "K0S_VERSION unresolved"
}

phase_install() {
  local d=k0s
  vm_run "$d" "set -e
    curl -sL https://get.k0s.sh -o /tmp/k0s-install.sh
    K0S_VERSION=${K0S_VERSION} sh /tmp/k0s-install.sh
    k0s install controller --single
    k0s start
  " || die "$d: k0s install failed ($(state_dir "$d")/serial.log)"
}

phase_ready_check() {
  wait_node_ready k0s || return 1
  record_installed_versions k0s "${K0S_VERSION}" "$(guest_version k0s)"
}
