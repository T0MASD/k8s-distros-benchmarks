# shellcheck shell=bash
# k0s — single-node controller that is also the worker, default kube-router CNI.
#
# Datastore, measured on the node rather than read off the docs: `k0s install
# controller --single` brings up /var/lib/k0s/bin/kine
# --endpoint=sqlite://file:/var/lib/k0s/db/state.db, points the API server at it with
# --etcd-servers=unix:/run/k0s/kine/kine.sock:2379, and never creates
# /var/lib/k0s/etcd. spec.storage.type's kubebuilder default does say "etcd"
# (pkg/apis/k0s/v1beta1/storage.go) and `k0s config create` prints it too, but
# single-node mode does not honour it — which is why the probe reads the API server's
# own endpoint rather than believing the config. So the Sidero post's "K0s also uses
# embedded etcd" is not what this command produces, and k0s is the one distro that
# genuinely needs --datastore=etcd: without it the "etcd" table would quietly contain
# a second SQLite row.
#
# Note k0s usually trails k3s by one patch release; the report prints the version
# each distro actually ran so that stays visible.
guest_kubectl() { printf 'k0s kubectl'; }

phase_pre() {
  [ -n "${K0S_VERSION:-}" ] || die "K0S_VERSION unresolved"
}

phase_install() {
  local d=k0s extra=""
  if [ "$DATASTORE" = etcd ]; then
    # Written before the first start and validated there: k0s chooses its datastore
    # when the cluster is created, so a config applied afterwards is a file that
    # agrees with nothing running, and the row would still say "sqlite (kine)".
    local cfg; cfg="$(state_dir "$d")/k0s-etcd.yaml"
    cat > "$cfg" <<'YAML'
apiVersion: kube.k0sproject.io/v1beta1
kind: ClusterConfig
metadata:
  name: k0s
spec:
  storage:
    type: etcd
YAML
    vm_scp "$d" "$cfg" /tmp/k0s-etcd.yaml
    vm_run "$d" "set -e
      install -d /etc/k0s
      install -m 0644 /tmp/k0s-etcd.yaml /etc/k0s/k0s.yaml
      # --config is a flag, not a positional: 'k0s config validate FILE' exits with
      # 'unknown command', which is not a verdict about the config. It defaults to
      # /etc/k0s/k0s.yaml anyway, the same file k0s install controller --config reads.
      k0s config validate --config /etc/k0s/k0s.yaml
    " || die "$d: /etc/k0s/k0s.yaml (storage.type=etcd) was rejected — not installing a cluster whose datastore we cannot trust"
    extra="--config /etc/k0s/k0s.yaml"
  fi
  vm_run "$d" "set -e
    curl -sL https://get.k0s.sh -o /tmp/k0s-install.sh
    K0S_VERSION=${K0S_VERSION} sh /tmp/k0s-install.sh
    k0s install controller --single $extra
    k0s start
  " || die "$d: k0s install failed ($(state_dir "$d")/serial.log)"
}

phase_ready_check() {
  wait_node_ready k0s || return 1
  record_installed_versions k0s "${K0S_VERSION}" "$(guest_version k0s)"
}
