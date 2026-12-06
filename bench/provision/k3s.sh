# shellcheck shell=bash
# k3s — measured as a control plane on an etcd that is its own process, never
# k3s's embedded one: a pinned etcd binary runs as bench-etcd.service and k3s
# connects to it over TLS on loopback (see bench/provision/standalone-etcd.sh
# for the why — embedded etcd hides etcd inside the k3s process and breaks
# cross-row accounting — the blog's "or embedded etcd" allowance, declined on
# purpose).
#
# That makes this leg identical in both datastore tables on purpose: --datastore=
# default does not mean "whatever k3s does when you install it", it means "the
# distro's own defaults once it satisfies the inclusion rule" — and a sqlite k3s
# is a different product from the one being compared (the blog says so outright)
# and cannot add a second server. --cluster-init used to be the answer here; it
# satisfies "etcd on the node" but not "etcd as its own process", so it is gone
# from both modes. The rows measured with it are archived under
# bench/results/archive/, not quietly averaged with these.
#
# Two guards, because k3s picks its datastore when the cluster is created and
# never revisits: no database may exist before the first start, and no SQLite
# file may exist after the node is Ready.
. "$BENCH_DIR/provision/standalone-etcd.sh"

guest_kubectl() { printf 'export KUBECONFIG=/etc/rancher/k3s/k3s.yaml; k3s kubectl'; }

phase_pre() {
  [ -n "${K3S_VERSION:-}" ] || die "K3S_VERSION unresolved"
}

phase_install() {
  local d=k3s cfg
  # etcd first, always: start k3s with no datastore endpoint and it creates a
  # SQLite database the moment it boots, which no later config can undo.
  etcd_standalone_install "$d"
  cfg="$(state_dir "$d")/k3s-etcd.yaml"
  cat > "$cfg" <<YAML
datastore-endpoint: https://127.0.0.1:2379
datastore-cafile: $ETCD_DIR/tls/ca.crt
datastore-certfile: $ETCD_DIR/tls/client.crt
datastore-keyfile: $ETCD_DIR/tls/client.key
YAML
  vm_scp "$d" "$cfg" /tmp/k3s-config.yaml \
    || die "$d: could not copy the k3s datastore config in"
  vm_run "$d" "sudo test ! -e /var/lib/rancher/k3s/server/db/state.db" 2>/dev/null \
    || die "$d: k3s already has a SQLite database — a cluster created on SQLite cannot move to etcd; bench/vm.sh reset $d and re-run"
  # SKIP_START, then write the config into place, then start: the unit must
  # never have run without the datastore endpoint present.
  vm_run "$d" "set -e
    curl -sfL https://get.k3s.io -o /tmp/install.sh
    INSTALL_K3S_VERSION=${K3S_VERSION} INSTALL_K3S_SKIP_START=true sh /tmp/install.sh
    sudo install -d /etc/rancher/k3s
    sudo install -m 0644 /tmp/k3s-config.yaml /etc/rancher/k3s/config.yaml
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
