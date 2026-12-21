#!/usr/bin/env bash
# Installs k3s on an Ubuntu 24.04 EC2 instance (a fresh one, or one of the EC2
# cluster's app nodes: see "Reusing the EC2 cluster's instances" in
# k8s/README.md), for running the Counter
# BEAM cluster on Kubernetes (see k8s/README.md). Run on the instance, from
# ~/counter (copy the repo there with deploy/sync.sh first):
#
#   sudo ./k8s/setup-k3s-node.sh server [<public IP for kubectl from your Mac>]
#   sudo ./k8s/setup-k3s-node.sh agent <server private IP> <token>
#
# The server prints the full agent command, token included, at the end
# (the token is in /var/lib/rancher/k3s/server/node-token).
#
# k3s is pinned to 1.35, the newest Kubernetes the final ingress-nginx release
# supports (see k8s/ingress-nginx.yaml). Traefik and ServiceLB are disabled:
# ingress-nginx serves port 80 on every node instead.
#
# Also applies the same kernel settings as ec2-load-testing/server/tune-server.sh,
# so k3s nodes and EC2 app nodes are tuned alike.
set -euo pipefail

K3S_VERSION=${K3S_VERSION:-v1.35.12+k3s1}

if [ "$(id -u)" -ne 0 ]; then
  echo "Run with sudo: sudo $0 $*" >&2
  exit 1
fi

role=${1:-}
node_ip=$(hostname -I | awk '{print $1}')
here=$(cd "$(dirname "$0")" && pwd)

usage() {
  echo "Usage: sudo $0 server [<public IP>]  |  sudo $0 agent <server private IP> <token>" >&2
  exit 1
}

case "$role" in
  server | agent) ;;
  *) usage ;;
esac

# On an EC2 app node (the instances are shared between the platforms), nginx
# holds port 80, which ingress-nginx needs. Stop the EC2 platform first;
# k8s/switch-platform.sh ec2 brings it back.
for u in counter nginx; do
  if systemctl is-active --quiet "$u" || systemctl is-enabled --quiet "$u" 2>/dev/null; then
    echo "==> This is also an EC2 app node: stopping and disabling $u (sudo ./k8s/switch-platform.sh ec2 restores it)"
    systemctl disable --now "$u"
  fi
done
pkill -x epmd 2>/dev/null || true

echo "==> Kernel network settings (same as tune-server.sh)"
"$here/../ec2-load-testing/server/tune-server.sh" --kernel-only

if [ "$role" = server ]; then
  public_ip=${2:-}
  args=(server --disable traefik --disable servicelb --node-ip "$node_ip" --write-kubeconfig-mode 644)
  if [ -n "$public_ip" ]; then
    args+=(--tls-san "$public_ip")
  fi

  echo "==> Installing k3s $K3S_VERSION server on $node_ip"
  curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="$K3S_VERSION" sh -s - "${args[@]}"

  echo
  echo "Server ready. On each agent, from ~/counter:"
  echo "  sudo ./k8s/setup-k3s-node.sh agent $node_ip $(cat /var/lib/rancher/k3s/server/node-token)"
  if [ -n "$public_ip" ]; then
    echo
    echo "kubectl from your Mac (needs TCP 6443 open from My IP):"
    echo "  ssh -i ~/.ssh/counter-key.pem ubuntu@$public_ip cat /etc/rancher/k3s/k3s.yaml \\"
    echo "    | sed 's/127.0.0.1/$public_ip/' > ~/.kube/counter-k3s.yaml"
    echo "  export KUBECONFIG=~/.kube/counter-k3s.yaml"
  fi
else
  server_ip=${2:-}
  token=${3:-}
  [ -n "$server_ip" ] && [ -n "$token" ] || usage

  # Without this the installer hangs silently at "Starting k3s-agent".
  if ! timeout 5 bash -c "</dev/tcp/$server_ip/6443" 2>/dev/null; then
    echo "Can't reach the k3s server at $server_ip:6443." >&2
    echo "Add an inbound rule to the nodes' security group: Custom TCP 6443, source = that same" >&2
    echo "security group (plus UDP 8472 and TCP 10250, same source). See k8s/README.md step 1." >&2
    exit 1
  fi

  echo "==> Installing k3s $K3S_VERSION agent on $node_ip, joining $server_ip"
  curl -sfL https://get.k3s.io |
    INSTALL_K3S_VERSION="$K3S_VERSION" K3S_URL="https://$server_ip:6443" K3S_TOKEN="$token" \
      sh -s - agent --node-ip "$node_ip"
  systemctl start --no-block k3s-agent # the installer skips this on a re-run with the same settings
  for _ in $(seq 1 30); do
    if systemctl is-active --quiet k3s-agent; then
      echo "Agent joined. Check on the server: kubectl get nodes -o wide"
      exit 0
    fi
    sleep 2
  done
  echo "k3s-agent didn't start within a minute. Its log: sudo journalctl -u k3s-agent -n 30" >&2
  exit 1
fi
