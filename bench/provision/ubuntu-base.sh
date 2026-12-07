# shellcheck shell=bash
# ubuntu-base.sh — the shared Ubuntu 24.04 base every non-Talos, non-Kairos distro
# is measured on. Two settings are about fairness rather than convenience:
#   * unattended-upgrades and the apt/motd timers are off: a background job firing
#     inside the window would show up as CPU and disk I/O on that row only
#   * swap is removed: the memory metric is what the node holds in RAM, and a
#     swapfile makes rows incomparable depending on whether they ever paged
# Everything else stays distro-default, as in the blog.

ubuntu_seed_iso() { # -> path to a generated cloud-init seed ISO for this distro
  local d="$1" state seed_dir
  state="$(state_dir "$d")"
  seed_dir="$state/seed"
  mkdir -p "$seed_dir"
  cat > "$seed_dir/meta-data" <<EOF
instance-id: bench-${d}-$(date -u +%s)
local-hostname: ${d}
EOF

  cat > "$seed_dir/user-data" <<EOF
#cloud-config
users:
  - name: ${SSH_USER_UBUNTU}
    groups: [sudo, adm]
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $(ssh_pubkey)
ssh_pwauth: false
disable_root: true
package_update: true
package_upgrade: true
packages:
  - curl
  - ca-certificates
  - rsync
write_files:
  - path: /etc/sysctl.d/99-kubernetes.conf
    content: |
      net.ipv4.ip_forward = 1
      net.bridge.bridge-nf-call-iptables = 1
      net.bridge.bridge-nf-call-ip6tables = 1
  - path: /etc/modules-load.d/kubernetes.conf
    content: |
      overlay
      br_netfilter
runcmd:
  - swapoff -a || true
  - rm -f /swapfile
  - sed -i '/ swap / s/^/#/' /etc/fstab
  - systemctl disable --now apt-daily.service apt-daily-upgrade.service || true
  - systemctl mask apt-daily.timer apt-daily-upgrade.timer || true
  - systemctl disable --now unattended-upgrades.service || true
  - systemctl mask unattended-upgrades.service || true
  - systemctl disable --now motd-news.timer || true
  - systemctl mask motd-news.timer snapd.seeded.service || true
  - sysctl --system >/dev/null
  - modprobe overlay br_netfilter || true
EOF
  make_seed_iso "$state"
}

ubuntu_base_prep() { # distro — assert the base is measurable, finish what cloud-init started
  local d="$1" unit bad="" sw
  vm_run "$d" "cloud-init status --wait >/dev/null 2>&1 || true"
  # verify the fairness settings actually landed, rather than trusting the seed
  for unit in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service motd-news.timer; do
    if [ "$(vm_run "$d" "systemctl is-enabled $unit 2>/dev/null || echo unknown")" = "enabled" ]; then
      bad="$bad $unit"
    fi
  done
  [ -z "$bad" ] || warn "$d: background units still enabled during the idle window:$bad"
  sw="$(vm_run "$d" "swapon --show=NAME --noheadings 2>/dev/null | tr '\n' ' '")"
  [ -z "${sw// /}" ] || warn "$d: swap is still active ($sw) — memory numbers will not be comparable"
  log "$d: ubuntu base ready (kernel $(vm_run "$d" 'uname -r'))"
}
