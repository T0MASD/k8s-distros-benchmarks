# shellcheck shell=bash
# Canonical Kubernetes — the k8s snap. Bootstrap then wait for readiness.
# Its own docs recommend 8 GB of RAM; we keep the blog's 4096 MB so the rows
# stay comparable, which is why this leg is the one most likely to need more
# memory if it never reaches Ready (see bench/README.md).
guest_kubectl() { printf 'k8s kubectl'; }

phase_pre() {
  SEED_ISO="$(ubuntu_seed_iso canonical)"
  [ -n "${CANONICAL_K8S_CHANNEL:-}" ] || die "CANONICAL_K8S_CHANNEL unresolved"
}

phase_install() {
  local d=canonical
  vm_run "$d" "set -e
    snap install k8s --classic --channel=${CANONICAL_K8S_CHANNEL}
    k8s bootstrap
    timeout 900 k8s status --wait-ready || true
  " || die "$d: canonical kubernetes bootstrap failed ($(state_dir "$d")/serial.log)"
}

phase_ready_check() {
  wait_node_ready canonical || return 1
  # the snap does not report a semantic version, so ask the node what is running
  record_installed_versions canonical \
    "$(vm_run canonical 'snap info k8s' | awk '/^installed:/{print $2}')" \
    "$(guest_version canonical)"
}
