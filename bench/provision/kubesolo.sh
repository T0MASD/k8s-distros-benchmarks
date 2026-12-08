# shellcheck shell=bash
# KubeSolo (Portainer) — Kubernetes built for exactly one node. Compared with the
# main seven it removes, rather than disables, what only a cluster needs:
#   * no kube-scheduler: a "nodesetter" admission webhook writes the node name
#   * no etcd: Kine on SQLite, always (/var/lib/kubesolo/kine/state.db)
#   * no overlay network: a plain bridge CNI, no leader election, no HA
# It keeps the apiserver, controller-manager, kubelet, kube-proxy, containerd and
# CoreDNS, and enables local-path storage and a node-IP load balancer by default.
#
# It can never add a second node, so it fails the main comparison's inclusion
# rule and is measured only for its own table (SOLO_DISTROS in bench/lib.sh).
# KubeSolo versions itself and bundles its own Kubernetes minor, which may trail
# K8S_MINOR; the row records what the node actually ran.
#
# Installed exactly as upstream documents it (get.kubesolo.io), on its defaults.
# KubeSolo ships no kubectl, so the harness adds the upstream kubectl binary
# (version skew of one minor is supported) to drive the node like the others.

guest_kubectl() { printf 'sudo KUBECONFIG=/var/lib/kubesolo/pki/admin/admin.kubeconfig /usr/local/bin/kubectl'; }

phase_pre() {
  [ -n "${KUBESOLO_VERSION:-}" ] || die "KUBESOLO_VERSION unresolved — run: make versions-refresh"
  [ -n "${K8S_VERSION:-}" ] || die "K8S_VERSION unresolved"
}

phase_install() {
  local d=kubesolo
  vm_run "$d" "set -e
    curl -sfL https://get.kubesolo.io -o /tmp/kubesolo-install.sh
    sudo env KUBESOLO_VERSION=${KUBESOLO_VERSION} KUBESOLO_INSTALL_PREREQS=true sh /tmp/kubesolo-install.sh
    systemctl is-active --quiet kubesolo
    curl -sfLo /tmp/kubectl https://dl.k8s.io/release/${K8S_VERSION}/bin/linux/amd64/kubectl
    curl -sfLo /tmp/kubectl.sha256 https://dl.k8s.io/release/${K8S_VERSION}/bin/linux/amd64/kubectl.sha256
    echo \"\$(cat /tmp/kubectl.sha256)  /tmp/kubectl\" | sha256sum -c --quiet
    sudo install -m 0755 /tmp/kubectl /usr/local/bin/kubectl
  " || die "$d: KubeSolo install failed ($(state_dir "$d")/serial.log)"
}

phase_ready_check() {
  local d=kubesolo
  # The admin kubeconfig appears once the apiserver has its PKI; before that every
  # kubectl call fails, which wait_node_ready already treats as not-ready.
  wait_node_ready "$d" || return 1
  record_installed_versions "$d" "${KUBESOLO_VERSION}" "$(guest_version "$d")"
}
