# shellcheck shell=bash
# k0s — single-node controller that is also the worker, default kube-router CNI.
#
# Datastore, measured on the node rather than read off the docs: `k0s install
# controller --single` runs Kine on sqlite://file:/var/lib/k0s/db/state.db and
# points the API server at unix:/run/k0s/kine/kine.sock:2379. spec.storage.type
# defaults to "etcd" on paper, but single-node mode does not honour it. So k0s
# is the one distro that genuinely needs --datastore=etcd: without it the "etcd"
# table would quietly contain a SQLite row.
#
# k0s usually trails k3s by one patch release; the report prints the version
# each distro actually ran.
. "$BENCH_DIR/provision/standalone-etcd.sh"   # for k0s_use_etcd

guest_kubectl() { printf 'k0s kubectl'; }

phase_pre() {
  [ -n "${K0S_VERSION:-}" ] || die "K0S_VERSION unresolved"
}

phase_install() {
  local d=k0s extra=""
  # Order matters: fetch the binary (config validation is one of its
  # subcommands), write the config, then create the cluster — k0s picks its
  # datastore at that moment and a config applied later changes nothing.
  vm_run "$d" "set -e
    curl -sL https://get.k0s.sh -o /tmp/k0s-install.sh
    K0S_VERSION=${K0S_VERSION} sh /tmp/k0s-install.sh
    command -v k0s >/dev/null
  " || die "$d: k0s install failed ($(state_dir "$d")/serial.log)"

  if [ "$DATASTORE" = etcd ]; then
    k0s_use_etcd "$d"
    extra="--config /etc/k0s/k0s.yaml"
  fi

  vm_run "$d" "set -e
    k0s install controller --single $extra
    k0s start
  " || die "$d: k0s controller never started ($(state_dir "$d")/serial.log)"
}

phase_ready_check() {
  wait_node_ready k0s || return 1
  record_installed_versions k0s "${K0S_VERSION}" "$(guest_version k0s)"
  # A config file is a request; the API server's own endpoint is the fact.
  # Finding a silent fallback here costs one leg, not a published table.
  if [ "$DATASTORE" = etcd ]; then
    local label
    label="$(classify_datastore "$(vm_run k0s "$(datastore_probe_cmd)" 2>/dev/null || true)")"
    [ "$(datastore_kind "$label")" = etcd ] \
      || die "k0s: --datastore=etcd asked for etcd but the node runs '$label' — /etc/k0s/k0s.yaml did not take effect; not measuring a sqlite cluster labelled etcd"
    log "k0s: confirmed on the node — API server is on etcd, not kine"
  fi
}
