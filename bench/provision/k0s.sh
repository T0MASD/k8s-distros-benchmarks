# shellcheck shell=bash
# k0s — single-node controller that is also the worker, k0s-managed etcd, default
# kube-router CNI. The etcd part is k0s' own default, not something we ask for:
# spec.storage.type defaults to "etcd" (pkg/apis/k0s/v1beta1/storage.go), and k0s
# then supervises a single-member etcd as a naked process. k0s can also run Kine
# against SQLite (spec.storage.type: kine), which is why it appears in both tables
# unchanged — a sqlite-only k0s could not grow an HA control plane, so the blog's
# inclusion rule keeps it on etcd.
# Note k0s usually trails k3s by one patch release; the report prints the version
# each distro actually ran so that stays visible.
guest_kubectl() { printf 'k0s kubectl'; }

phase_pre() {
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
