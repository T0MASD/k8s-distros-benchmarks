# shellcheck shell=bash
# kubeadm — the blog's baseline: plain upstream Kubernetes on Ubuntu, packages
# from the Kubernetes-owned pkgs.k8s.io pool, Flannel CNI, defaults everywhere.
# Also the row every other distro's percentages are computed against.
guest_kubectl() { printf 'export KUBECONFIG=/etc/kubernetes/admin.conf; kubectl'; }

phase_pre() {
  [ -n "${K8S_VERSION:-}" ] || die "K8S_VERSION unresolved"
}

phase_install() {
  local d=kubeadm aptver="${K8S_VERSION#v}" repo="${KUBE_APT_REPO%/}/"

  # Kernel modules and sysctls kubeadm's own prerequisites list. The Ubuntu cloud
  # image does not load br_netfilter, and without it flannel's agent exits at
  # "Failed to check br_netfilter: /proc/sys/net/bridge/bridge-nf-call-iptables: no
  # such file or directory" — a CrashLooping CNI that the idle rows never showed,
  # because node-exporter runs with hostNetwork and needs no sandbox. The first load
  # run is what found it: every pod stayed in ContainerCreating, /run/flannel/subnet.env
  # never appeared, and the node still reported Ready.
  vm_run "$d" "set -e
    printf '%s\n' br_netfilter overlay nf_conntrack ip_tables iptable_nat > /etc/modules-load.d/kubernetes.conf
    for m in br_netfilter overlay nf_conntrack ip_tables iptable_nat; do modprobe \$m || true; done
    printf '%s\n' \
      'net.bridge.bridge-nf-call-iptables = 1' \
      'net.bridge.bridge-nf-call-ip6tables = 1' \
      'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-kubernetes.conf
    sysctl --system > /dev/null 2>&1 || true
    [ -e /proc/sys/net/bridge/bridge-nf-call-iptables ] \\
      || { echo 'br_netfilter did not load — flannel will crash-loop' >&2; exit 1; }
  " || die "$d: kernel prerequisites (br_netfilter/overlay/sysctls) not in place"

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
  # The node says Ready before the CNI works, and a row from a cluster that cannot
  # schedule a pod is not a baseline — it is a different experiment. So ask the
  # DaemonSet, and print the agent's own words when it is not up.
  local waited=0 want got
  want="$(run_kubectl kubeadm 'get ds kube-flannel-ds -n kube-flannel -o jsonpath={.status.desiredNumberScheduled}' 2>/dev/null || echo 1)"
  while [ "$waited" -lt 180 ]; do
    got="$(run_kubectl kubeadm 'get ds kube-flannel-ds -n kube-flannel -o jsonpath={.status.numberReady}' 2>/dev/null || echo 0)"
    if [ -n "$got" ] && [ "$got" = "$want" ]; then
      log "kubeadm: CNI up ($got/$want flannel pods ready)"
      break
    fi
    sleep 10; waited=$((waited + 10))
  done
  if [ "${got:-0}" != "$want" ]; then
    run_kubectl kubeadm 'logs -n kube-flannel --tail=15 -l app=flannel --all-containers' 2>&1 | tail -15 >&2 || true
    die "kubeadm: flannel never reached Ready ($got/$want after 3m) — a node that cannot give a pod a sandbox is not a measured cluster"
  fi
  record_installed_versions kubeadm \
    "$(vm_run kubeadm 'kubeadm version -o json' | jq -r '.clientVersion.gitVersion // .gitVersion // empty')" \
    "$(guest_version kubeadm)"
}
