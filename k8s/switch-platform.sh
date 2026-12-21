#!/usr/bin/env bash
# Switches an instance between the two platforms, for when the EC2 cluster's
# instances also have k3s installed (k8s/README.md, "Reusing the EC2 cluster's
# instances"). Only one platform can run at a time: both serve port 80.
# Run on each node, from ~/counter:
#
#   sudo ./k8s/switch-platform.sh ec2      # systemd counter + nginx
#   sudo ./k8s/switch-platform.sh k8s      # k3s (server or agent, whichever is installed)
#   ./k8s/switch-platform.sh status
#
# Enables the chosen platform's services, disables the other's, then reboots.
# The reboot is what makes the switch clean: it removes k3s's containers,
# iptables rules and flannel interface, and resets the kernel settings that the
# kubelet and kube-proxy change (conntrack table size and timeouts,
# vm.overcommit_memory, kernel.panic, ...). Every run then starts from a freshly
# booted machine on both platforms. tune-server.sh's settings survive the reboot
# (they're in /etc/sysctl.d).
#
# NO_REBOOT=1 switches without rebooting (quicker, for trying things out, not
# for measured runs): k3s-killall.sh then cleans up most of k3s, but the
# kernel settings above stay changed until the next reboot.
set -euo pipefail

has_unit() { [ -f "/etc/systemd/system/$1.service" ] || [ -f "/lib/systemd/system/$1.service" ]; }
k3s_unit() {
  if has_unit k3s; then echo k3s; elif has_unit k3s-agent; then echo k3s-agent; fi
}

status() {
  local k3s
  k3s=$(k3s_unit)
  for u in counter nginx ${k3s:-}; do
    printf '%-10s %-9s %s\n' "$u" "$(systemctl is-active "$u" 2>/dev/null || true)" "$(systemctl is-enabled "$u" 2>/dev/null || true)"
  done
  if [ -z "$k3s" ]; then echo "k3s        not installed"; fi
  if systemctl is-active --quiet counter && [ -n "$k3s" ] && systemctl is-active --quiet "$k3s"; then
    echo "WARNING: both platforms are running. Switch to one of them." >&2
  fi
}

target=${1:-}
case "$target" in
  status) status; exit 0 ;;
  ec2 | k8s) ;;
  *) echo "Usage: sudo $0 ec2|k8s|status" >&2; exit 1 ;;
esac

if [ "$(id -u)" -ne 0 ]; then
  echo "Run with sudo: sudo $0 $*" >&2
  exit 1
fi

k3s=$(k3s_unit)
reboot_now=1
if [ "${NO_REBOOT:-0}" = 1 ]; then reboot_now=0; fi

if [ "$target" = k8s ]; then
  if [ -z "$k3s" ]; then
    echo "k3s isn't installed here. Install it with k8s/setup-k3s-node.sh, which also stops the EC2 services." >&2
    exit 1
  fi
  for u in counter nginx; do
    if has_unit "$u"; then systemctl disable --now "$u"; fi
  done
  pkill -x epmd 2>/dev/null || true # left behind by the release
  systemctl enable "$k3s"
  if [ $reboot_now = 0 ]; then systemctl start "$k3s"; fi
else
  for u in counter nginx; do
    has_unit "$u" || { echo "$u.service isn't installed here: this isn't an EC2 app node (deploy/README.md)." >&2; exit 1; }
  done
  if [ -n "$k3s" ]; then
    systemctl disable --now "$k3s"
    if [ $reboot_now = 0 ]; then /usr/local/bin/k3s-killall.sh >/dev/null; fi
  fi
  systemctl enable nginx counter
  if [ $reboot_now = 0 ]; then systemctl start nginx counter; fi
fi

if [ $reboot_now = 1 ]; then
  echo "Switched to $target. Rebooting now; give it about a minute."
  systemctl reboot
else
  echo "Switched to $target without a reboot."
  status
fi
