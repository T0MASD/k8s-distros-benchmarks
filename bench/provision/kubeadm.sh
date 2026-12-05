# shellcheck shell=bash
# kubeadm — the blog's baseline: plain upstream Kubernetes on Ubuntu, packages
# from the Kubernetes-owned pkgs.k8s.io pool, Flannel CNI, defaults everywhere.
# Also the row every other distro's percentages are computed against.
guest_kubectl() { printf 'export KUBECONFIG=/etc/kubernetes/admin.conf; kubectl'; }

phase_pre() {
  SEED_ISO="$(ubuntu_seed_iso kubeadm)"
  [ -n "${K8S_VERSION:-}" ] || die "K8S_VERSION unresolved"
}

phase_install() {
  local d=kubeadm aptver="${K8S_VERSION#v}" repo="${KUBE_APT_REPO%/}/"
  vm_run "$d" "set -e
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL ${repo}Release.key | gpg --dearmor -o /etc/apt/keyrings/kubernetes.gpg
    echo 'deb [signed-by=/etc/apt/keyrings/kubernetes.gpg] ${repo} /' > /etc/apt/sources.list.d/kubernetes.list
    apt-get update -qq
    apt-get install -y -qq kubelet=${aptver}-* kubectl=${aptver}-* kubeadm=${aptver}-* containerd
    apt-mark hold kubelet kubectl kubeadm
    mkdir -p /etc/containerd
    containerd config default > /etc/containerd/config.toml
    sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
    systemctl restart containerd
  " || die "$d: package install failed"

  vm_run "$d" "set -e
    IP=\$(hostname -I | awk '{print \$1}')
    kubeadm init --kubernetes-version=${K8S_VERSION} \
      --pod-network-cidr=10.244.0.0/16 \
      --control-plane-endpoint=\$IP:6443 \
      --apiserver-cert-extra-sans=127.0.0.1,10.0.2.15 \
      --upload-certs
    mkdir -p /root/.kube
    cp -f /etc/kubernetes/admin.conf /root/.kube/config
  " || die "$d: kubeadm init failed ($(state_dir "$d")/serial.log)"

  # single node: without this the ControlPlane taint keeps node-exporter off the
  # only node we are measuring, and the baseline row comes back empty
  vm_run "$d" "set -e
    export KUBECONFIG=/etc/kubernetes/admin.conf
    kubectl taint nodes --all node-role.kubernetes.io/control-plane- 2>/dev/null || true
    kubectl apply -f https://github.com/flannel-io/flannel/releases/download/${FLANNEL_VERSION}/kube-flannel.yml
  " || die "$d: CNI apply failed"
}

phase_ready_check() {
  wait_node_ready kubeadm || return 1
  record_installed_versions kubeadm \
    "$(vm_run kubeadm 'kubeadm version -o json' | jq -r .clientVersion)" \
    "$(guest_version kubeadm)"
}
