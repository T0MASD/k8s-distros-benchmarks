#!/usr/bin/env bash
# ==============================================================================
# check-deps.sh — report what this lab needs and what is missing.
#
# Run it before blaming a failed run on the harness. On NixOS the hints install
# into your profile; or use the dev shell: `nix develop`.
# ==============================================================================
set -uo pipefail

missing=0
missing_optional=0
have=()

check() { # name [nix attribute] [note] — call after `section` sets required-ness
  local name="$1" attr="${2:-}" note="${3:-}"
  if command -v "$name" >/dev/null 2>&1; then
    have+=("$name")
    printf '  ok      %-16s %s\n' "$name" "$(command -v "$name")"
  else
    if [ "${REQUIRED:-1}" = 1 ]; then
      missing=$((missing + 1))
    else
      missing_optional=$((missing_optional + 1))
    fi
    printf '  MISSING %-16s %s\n' "$name" "${note:-needed by the lab}"
    [ -n "$attr" ] && printf '          install: nix-env -iA nixpkgs.%s\n' "$attr"
  fi
}

echo "Core"
REQUIRED=1
check qemu-system-x86_64 qemu "boots every VM"
check qemu-img qemu
check curl curl
check jq jq
check git git

echo
echo "Benchmark"
check docker docker "Prometheus + Grafana via bench/observe/docker-compose.yaml"
check mkisofs genisoimage "cloud-init / Ignition seed ISOs"
check python3 python3 "collect.sh time maths, report.py, selftest"
check ssh openssh "provisioning the Ubuntu and Kairos legs"
check scp openssh
check talosctl sidestreamTools.talos "drives the Talos leg from the host"

echo
echo "Optional"
REQUIRED=0
check butane butane "Fedora CoreOS ignition config (make fcos-setup)"
check distrobox distrobox "builds the NixOS image (make nix-build)"
check gh gh "authenticated GitHub version resolution (avoids rate limits)"
check kubectl kubectl
check helm helm

echo
if [ "$missing" -eq 0 ]; then
  if [ "$missing_optional" -gt 0 ]; then
    echo "all required tools present ($missing_optional optional missing)"
  else
    echo "all tools present"
  fi
  exit 0
fi
echo "$missing required tool(s) missing — see Core and Benchmark above"
echo "one-shot dev shell: nix develop   (or see flake.nix devShells.default)"
exit 1
