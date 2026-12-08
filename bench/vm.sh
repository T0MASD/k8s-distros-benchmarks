#!/usr/bin/env bash
# ==============================================================================
# vm.sh — the VM lifecycle the benchmark needs, which the interactive
# `make <distro>-start` targets deliberately cannot provide:
#
#   * detached, with a pidfile, so a script can start / wait / measure / stop
#   * KVM is asserted, never silently traded for TCG (emulated CPU would inflate
#     the exact metric being compared)
#   * every VM boots from its own copy-on-write overlay of a golden image, so
#     "fresh install" and "measured idle" are two different points in time
#   * its own port block for SSH / node-exporter / API, so distros can run side
#     by side
#
# Usage:
#   bench/vm.sh up <distro> [--iso] [--seed <iso>] [--disk-size 20G]
#   bench/vm.sh down <distro> | down --all
#   bench/vm.sh reset <distro>        discard the overlay (next boot is factory)
#   bench/vm.sh status [distro...]
#   bench/vm.sh wait-ssh <distro> [timeout]
#   bench/vm.sh ssh <distro> -- cmd...
#   bench/vm.sh ports <distro>
#   bench/vm.sh console <distro>      follow the serial log
#   bench/vm.sh logs <distro>         tail qemu's stderr, the serial log and
#                                     apply-config together — where to look when
#                                     a leg dies ("QEMU exited", never Ready)
#
# Env: VM_DRY_RUN=1 prints the QEMU command instead of running it.
# ==============================================================================
set -euo pipefail
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

require_versions
QEMU="${QEMU:-qemu-system-x86_64}"
: "${VM_MEMORY:=4096}" "${VM_CPUS:=2}" "${VM_DISK:=20G}"

need_distro() { valid_distro "${1:-}" || die "unknown distro '${1:-}' (want: ${ALL_DISTROS[*]})"; }

# ---------------------------------------------------------------------------
# command assembly
# ---------------------------------------------------------------------------
build_cmd() { # distro boot(iso|disk) [seed] -> one QEMU argument per line
  local d="$1" boot="$2" seed="${3:-}" os state disk img fwd
  os="$(distro_os "$d")"
  state="$(state_dir "$d")"
  disk="$state/disk.qcow2"
  if [ "${VM_DRY_RUN:-0}" = 1 ] && [ ! -s "$(base_image "$os")" ]; then
    img="images/$os-golden.MISSING-run-make-bench-images"
  else
    img="$(require_base_image "$os")"
  fi

  fwd="hostfwd=tcp::$(distro_port "$d" ssh)-:22,hostfwd=tcp::$(distro_port "$d" node)-:9100,hostfwd=tcp::$(distro_port "$d" api)-:6443"
  [ "$os" = talos ] && fwd="$fwd,hostfwd=tcp::$(distro_port "$d" talos)-:50000"

  # SC2054: the commas are QEMU's own option separators; each element is one argument.
  # shellcheck disable=SC2054
  local -a cmd=(
    "$QEMU"
    -name "guest=${d},debug-threads=on"
    # accel=kvm only: a silent TCG fallback would make every CPU number useless
    -machine q35,accel=kvm
    -cpu host
    -m "$VM_MEMORY"
    -smp "${VM_CPUS},sockets=1,cores=${VM_CPUS},threads=1"
    -netdev "user,id=net0,${fwd}"
    -device virtio-net-pci,netdev=net0
    -rtc base=utc,clock=host,driftfix=slew
    -display none
    -serial "file:$state/serial.log"
    -monitor none
    -daemonize
    -pidfile "$state/vm.pid"
  )

  [ -s "$disk" ] && cmd+=(-drive "file=$disk,if=virtio,format=qcow2,discard=unmap")
  if [ "$boot" = iso ]; then
    # Ubuntu has no live-ISO phase: its "installer" is cloud-init on the overlay.
    [ "$os" != ubuntu ] || die "up --iso is for live-ISO distros (talos, kairos); $d boots from its overlay — drop --iso"
    cmd+=(-cdrom "$img" -boot order=d)
  elif [ ! -s "$disk" ]; then
    # disk boot requested but no overlay exists (dry run): Ubuntu boots the base image
    [ "$os" = ubuntu ] || die "$d: no installed disk at $disk — run bench/provision.sh $d first"
    cmd+=(-drive "file=$img,if=virtio,format=qcow2")
  fi
  [ -n "$seed" ] && cmd+=(-drive "file=$seed,if=virtio,format=raw,readonly=on")

  printf '%s\n' "${cmd[@]}"
}

make_overlay() { # distro size
  local d="$1" size="$2" os disk base
  os="$(distro_os "$d")"
  disk="$(state_dir "$d")/disk.qcow2"
  base="$(base_image "$os")"
  if [ "$os" = ubuntu ]; then
    # a copy-on-write overlay on top of the golden cloud image
    if [ ! -s "$base" ]; then
      [ "${VM_DRY_RUN:-0}" = 1 ] && { log "$d: (dry run) overlay would fork from $base"; return 0; }
      die "missing base image $base — run: make bench-images"
    fi
    qemu-img create -f qcow2 -F qcow2 -b "$base" "$disk" "$size" >/dev/null
  else
    # ISO-installed OSes get a plain writable disk for the installer to fill
    qemu-img create -f qcow2 "$disk" "$size" >/dev/null
  fi
  log "$d: fresh overlay $disk"
}

# ---------------------------------------------------------------------------
# subcommands
# ---------------------------------------------------------------------------
cmd_up() {
  local d="" boot=disk seed="" size="$VM_DISK" state cmd rc=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --iso) boot=iso ;;
      --seed) seed="$2"; shift ;;
      --disk-size) size="$2"; shift ;;
      -*) die "unknown flag for up: $1" ;;
      *) d="$1" ;;
    esac
    shift
  done
  need_distro "$d"
  require_kvm
  need_cmd "$QEMU" qemu-img

  state="$(ensure_state_dir "$d")"
  if vm_running "$d"; then
    log "$d: already running (pid $(vm_pid "$d"))"
    return 0
  fi
  [ -f "$state/disk.qcow2" ] || make_overlay "$d" "$size"
  : > "$state/serial.log"
  rm -f "$state/vm.pid" "$state/ready"

  mapfile -t cmd < <(build_cmd "$d" "$boot" "$seed")
  if [ "${VM_DRY_RUN:-0}" = 1 ]; then
    printf '%s ' "${cmd[@]}"; printf '\n'
    return 0
  fi
  log "$d: booting ($boot, $VM_MEMORY MB, $VM_CPUS vCPU, ssh :$(distro_port "$d" ssh))"
  # QEMU's stderr before it daemonises is the only record of why a boot was
  # refused (accel, backing file, port in use) — keep it.
  "${cmd[@]}" 2> "$state/qemu.log" || rc=$?
  if [ "$rc" -ne 0 ]; then
    [ -s "$state/qemu.log" ] && sed 's/^/  qemu: /' "$state/qemu.log" >&2
    die "$d: qemu failed to start (exit $rc; see $state/qemu.log)"
  fi

  record_meta "$d" "$(jq -n \
    --arg d "$d" --arg os "$(distro_os "$d")" --arg boot "$boot" \
    --argjson ssh "$(distro_port "$d" ssh)" --argjson node "$(distro_port "$d" node)" \
    --argjson api "$(distro_port "$d" api)" --argjson mem "$VM_MEMORY" \
    --argjson cpus "$VM_CPUS" --arg started "$(date -u +%FT%TZ)" \
    '{distro:$d, os:$os, boot:$boot, ssh_port:$ssh, node_port:$node, api_port:$api,
      memory_mb:$mem, cpus:$cpus, started_at:$started}')"
}

cmd_down() {
  local d pid waited=0
  if [ "${1:-}" = "--all" ]; then
    for d in "${ALL_DISTROS[@]}"; do cmd_down "$d" || true; done
    return 0
  fi
  d="${1:-}"
  need_distro "$d"
  pid="$(vm_pid "$d" || true)"
  if [ -z "$pid" ]; then log "$d: not running"; return 0; fi
  # only ever kill the process our own pidfile points at, never a pattern match
  grep -qa qemu "/proc/$pid/cmdline" 2>/dev/null \
    || die "$d: pidfile points at pid $pid which is not qemu — refusing to kill it"
  kill "$pid" 2>/dev/null || true
  while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt 30 ]; do sleep 1; waited=$((waited + 1)); done
  kill -9 "$pid" 2>/dev/null || true
  rm -f "$(state_dir "$d")/vm.pid"
  log "$d: stopped"
}

cmd_reset() {
  need_distro "${1:-}"
  cmd_down "$1" || true
  rm -rf "$(state_dir "$1")"
  log "$1: state cleared (next boot is factory-fresh)"
}

cmd_status() {
  local d pid list=("$@")
  [ ${#list[@]} -gt 0 ] || list=("${DISTROS[@]}")
  printf '%-10s %-9s %-8s %-6s %-6s %-6s %s\n' DISTRO OS STATE SSH NODE API PID
  for d in "${list[@]}"; do
    need_distro "$d"
    pid="$(vm_pid "$d" || true)"
    printf '%-10s %-9s %-8s %-6s %-6s %-6s %s\n' "$d" "$(distro_os "$d")" \
      "$([ -n "$pid" ] && echo up || echo down)" \
      "$(distro_port "$d" ssh)" "$(distro_port "$d" node)" "$(distro_port "$d" api)" "${pid:--}"
  done
}

cmd_logs() {
  local f state; state="$(state_dir "$1")"
  for f in qemu.log serial.log apply-config.log; do
    printf '===== %s/%s =====\n' "$1" "$f"
    if [ -s "$state/$f" ]; then tail -40 "$state/$f"; else echo "(empty or absent)"; fi
  done
}

sub="${1:-}"; shift || true
case "$sub" in
  up)       cmd_up "$@" ;;
  down)     cmd_down "$@" ;;
  reset)    cmd_reset "$@" ;;
  status)   cmd_status "$@" ;;
  wait-ssh) need_distro "${1:-}"; wait_for_ssh "$@" ;;
  ssh)      need_distro "${1:-}"; d="$1"; shift; [ "${1:-}" = "--" ] && shift; vm_ssh "$d" "$@" ;;
  ports)    need_distro "${1:-}"
            printf 'ssh=%s node=%s api=%s talos=%s\n' "$(distro_port "$1" ssh)" \
              "$(distro_port "$1" node)" "$(distro_port "$1" api)" "$(distro_port "$1" talos)" ;;
  console)  need_distro "${1:-}"; tail -F "$(state_dir "$1")/serial.log" ;;
  logs)     need_distro "${1:-}"; cmd_logs "$1" ;;
  *)        usage ;;
esac
