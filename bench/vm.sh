#!/usr/bin/env bash
# ==============================================================================
# vm.sh — the VM lifecycle the benchmark needs, which the interactive
# `make <distro>-start` targets deliberately cannot provide:
#
#   * detached, with a pidfile, so a script can start / wait / measure / stop
#   * KVM is asserted, never silently traded for TCG (accel=kvm with no
#     fallback: emulated CPU would inflate the exact metric we are comparing)
#   * every VM boots from its own copy-on-write overlay of a golden image, so
#     "fresh install" and "measured idle" are two different points in time
#   * its own port block for SSH / node-exporter / API, so distros can run side
#     by side without fighting over 2222..2227 or 6443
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
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

require_versions
QEMU="${QEMU:-qemu-system-x86_64}"

usage() { awk 'NR>2{ if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 2; }

# ---------------------------------------------------------------------------
# command assembly
# ---------------------------------------------------------------------------
build_cmd() { # distro boot(iso|disk) seed
  local d="$1" boot="$2" seed="${3:-}"
  local os img disk state ssh_port node_port api_port talos_port
  os="$(distro_os "$d")"
  state="$(state_dir "$d")"
  disk="$state/disk.qcow2"
  ssh_port="$(distro_port "$d" ssh)"
  node_port="$(distro_port "$d" node)"
  api_port="$(distro_port "$d" api)"
  talos_port="$(distro_port "$d" talos)"
  if [ "${VM_DRY_RUN:-0}" = 1 ] && [ ! -s "$(base_image "$(distro_os "$d")")" ]; then
    img="images/$(distro_os "$d")-golden.MISSING-run-make-bench-images"
  else
    img="$(require_base_image "$os")"
  fi

  local fwd="hostfwd=tcp::${ssh_port}-:22,hostfwd=tcp::${node_port}-:9100,hostfwd=tcp::${api_port}-:6443"
  [ "$os" = talos ] && fwd="$fwd,hostfwd=tcp::${talos_port}-:50000"

  # SC2054 fires on the commas inside single elements ("-name guest=x,debug-..."):
  # those are QEMU's own option separators, and each element is one argument.
  # shellcheck disable=SC2054
  local -a cmd=(
    "$QEMU"
    # guest name only: QEMU's -name has no debug-concurrency (that is libvirt),
    # and an invalid parameter here aborts the boot
    -name "guest=${d},debug-threads=on"
    # accel=kvm only: a silent TCG fallback would make every CPU number useless
    -machine q35,accel=kvm
    -cpu host
    -m "${VM_MEMORY:-4096}"
    -smp "${VM_CPUS:-2},sockets=1,cores=${VM_CPUS:-2},threads=1"
    -netdev "user,id=net0,${fwd}"
    -device virtio-net-pci,netdev=net0
    -rtc base=utc,clock=host,driftfix=slew
    -display none
    -serial "file:$state/serial.log"
    -monitor none
    -daemonize
    -pidfile "$state/vm.pid"
  )

  if [ -s "$disk" ]; then
    cmd+=(-drive "file=$disk,if=virtio,format=qcow2,discard=unmap")
  fi
  if [ "$boot" = iso ]; then
    case "$os" in
      # Ubuntu has no live-ISO phase: its "installer" is cloud-init running on
      # the overlay itself. Accepting --iso here would attach the overlay and the
      # base image as two disks and boot whichever QEMU feels like.
      ubuntu) die "up --iso is for live-ISO distros (talos, kairos); $d boots from its overlay — drop --iso" ;;
      *)      cmd+=(-cdrom "$img" -boot order=d) ;;
    esac
  elif [ ! -s "$disk" ]; then
    # disk boot requested but no installed disk exists yet
    case "$os" in
      ubuntu) cmd+=(-drive "file=$img,if=virtio,format=qcow2") ;;
      *)      die "$d: no installed disk at $disk — run bench/provision.sh $d first" ;;
    esac
  fi
  [ -n "$seed" ] && cmd+=(-drive "file=$seed,if=virtio,format=raw,readonly=on")

  printf '%s\n' "${cmd[@]}"
}

make_overlay() { # distro size — overlay on top of the golden base image
  local d="$1" size="${2:-${VM_DISK:-20G}}"
  local os state disk base
  os="$(distro_os "$d")"
  state="$(state_dir "$d")"
  disk="$state/disk.qcow2"
  base="$(base_image "$os")"
  case "$os" in
    ubuntu|fcos|microos)
      if [ ! -s "$base" ]; then
        [ "${VM_DRY_RUN:-0}" = 1 ] && { log "$d: (dry run) overlay would fork from $base"; return 0; }
        die "missing base image $base — run: make bench-images"
      fi
      qemu-img create -f qcow2 -F qcow2 -b "$base" "$disk" "$size" >/dev/null
      ;;
    *)  # ISO-installed OSes get a plain writable disk for the installer to fill
      qemu-img create -f qcow2 "$disk" "$size" >/dev/null
      ;;
  esac
  log "$d: fresh overlay $disk"
}

# ---------------------------------------------------------------------------
# subcommands
# ---------------------------------------------------------------------------
cmd_up() {
  local d="" boot=disk seed="" size="${VM_DISK:-20G}"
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
  valid_distro "$d" || die "unknown distro '$d' (want: ${DISTROS[*]})"
  require_kvm
  need_cmd "$QEMU" qemu-img

  local state; state="$(ensure_state_dir "$d")"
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
  log "$d: booting ($boot, ${VM_MEMORY:-4096} MB, ${VM_CPUS:-2} vCPU, ssh :$(distro_port "$d" ssh))"
  # QEMU's own stderr before it daemonises is the only record of why a boot was
  # refused (accel, backing-file, port forward in use), and with -daemonize it
  # goes nowhere else — keep it instead of letting it scroll past.
  local rc=0
  "${cmd[@]}" 2> "$state/qemu.log" || rc=$?
  if [ "$rc" -ne 0 ]; then
    [ -s "$state/qemu.log" ] && sed 's/^/  qemu: /' "$state/qemu.log" >&2
    die "$d: qemu failed to start (exit $rc; see $state/qemu.log)"
  fi

  local os; os="$(distro_os "$d")"
  record_meta "$d" "$(jq -n \
    --arg d "$d" --arg os "$os" --arg boot "$boot" \
    --argjson ssh "$(distro_port "$d" ssh)" --argjson node "$(distro_port "$d" node)" \
    --argjson api "$(distro_port "$d" api)" --argjson mem "${VM_MEMORY:-4096}" \
    --argjson cpus "${VM_CPUS:-2}" --arg started "$(date -u +%FT%TZ)" \
    '{distro:$d, os:$os, boot:$boot, ssh_port:$ssh, node_port:$node, api_port:$api,
      memory_mb:$mem, cpus:$cpus, started_at:$started}')"
}

cmd_down() {
  if [ "${1:-}" = "--all" ]; then
    local d; for d in "${DISTROS[@]}"; do cmd_down "$d" || true; done
    return 0
  fi
  local d="${1:-}" pid
  valid_distro "$d" || die "unknown distro '$d'"
  pid="$(vm_pid "$d" || true)"
  if [ -z "$pid" ]; then log "$d: not running"; return 0; fi
  # only ever kill the process our own pidfile points at, never a pattern match
  if ! grep -qa qemu "/proc/$pid/cmdline" 2>/dev/null; then
    die "$d: pidfile points at pid $pid which is not qemu — refusing to kill it"
  fi
  kill "$pid" 2>/dev/null || true
  local waited=0
  while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt 30 ]; do sleep 1; waited=$((waited + 1)); done
  kill -9 "$pid" 2>/dev/null || true
  rm -f "$(state_dir "$d")/vm.pid"
  log "$d: stopped"
}

cmd_reset() {
  local d="${1:-}"
  valid_distro "$d" || die "unknown distro '$d'"
  cmd_down "$d" || true
  rm -rf "$(state_dir "$d")"
  log "$d: state cleared (next boot is factory-fresh)"
}

cmd_status() {
  local list=("$@")
  [ ${#list[@]} -gt 0 ] || list=("${DISTROS[@]}")
  local d pid os
  printf '%-10s %-9s %-8s %-6s %-6s %-6s %s\n' DISTRO OS STATE SSH NODE API PID
  for d in "${list[@]}"; do
    valid_distro "$d" || die "unknown distro '$d'"
    pid="$(vm_pid "$d" || true)"
    os="$(distro_os "$d")"
    printf '%-10s %-9s %-8s %-6s %-6s %-6s %s\n' "$d" "$os" \
      "$([ -n "$pid" ] && echo up || echo down)" \
      "$(distro_port "$d" ssh)" "$(distro_port "$d" node)" "$(distro_port "$d" api)" "${pid:--}"
  done
}

main() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    up)       cmd_up "$@" ;;
    down)     cmd_down "$@" ;;
    reset)    cmd_reset "$@" ;;
    status)   cmd_status "$@" ;;
    wait-ssh) valid_distro "${1:-}" || die "usage: vm.sh wait-ssh <distro> [timeout]"; wait_for_ssh "$@" ;;
    ssh)      local d="${1:-}"; shift || true; [ "${1:-}" = "--" ] && shift; vm_ssh "$d" "$@" ;;
    ports)    local d="${1:-}"; valid_distro "$d" || die "usage: vm.sh ports <distro>"
              printf 'ssh=%s node=%s api=%s talos=%s\n' "$(distro_port "$d" ssh)" \
                "$(distro_port "$d" node)" "$(distro_port "$d" api)" "$(distro_port "$d" talos)" ;;
    console)  local d="${1:-}"; valid_distro "$d" || die "usage: vm.sh console <distro>"
              tail -F "$(state_dir "$d")/serial.log" ;;
    logs)     local d="${1:-}"; valid_distro "$d" || die "usage: vm.sh logs <distro>"
              local state; state="$(state_dir "$d")"
              for f in qemu.log serial.log apply-config.log; do
                printf '===== %s/%s =====\n' "$d" "$f"
                [ -s "$state/$f" ] && tail -40 "$state/$f" || echo "(empty or absent)"
              done ;;
    *) usage ;;
  esac
}
main "$@"
