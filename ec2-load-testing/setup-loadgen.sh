#!/usr/bin/env bash
# Prepares an Ubuntu 24.04 EC2 instance to generate ~10k websocket users with k6.
# Run once on the LOAD GENERATOR instance (not on the app nodes):
#
#   chmod +x setup-loadgen.sh && ./setup-loadgen.sh
#
# Safe to run again. It installs k6 from Grafana's apt repository and raises the
# open-file and ephemeral-port limits (each websocket user = 1 socket = 1 file
# descriptor + 1 local port).
set -euo pipefail

echo "==> Installing k6"
if ! command -v k6 >/dev/null 2>&1; then
  # A k6.list left by an earlier failed attempt would make the next apt-get update fail.
  sudo rm -f /etc/apt/sources.list.d/k6.list
  sudo apt-get update -y
  sudo apt-get install -y gnupg ca-certificates curl
  # Fetch k6's signing key from k6 itself (a keyserver copy can lack the current
  # signing subkey -> NO_PUBKEY C780D0BDB1A69C86) and store it in the binary
  # format apt reads. --dearmor needs no dirmngr or ~/.gnupg.
  curl -fsSL https://dl.k6.io/key.gpg |
    sudo gpg --dearmor --yes -o /usr/share/keyrings/k6-archive-keyring.gpg
  echo "deb [signed-by=/usr/share/keyrings/k6-archive-keyring.gpg] https://dl.k6.io/deb stable main" |
    sudo tee /etc/apt/sources.list.d/k6.list >/dev/null
  sudo apt-get update -y
  sudo apt-get install -y k6
fi
k6 version

echo "==> Raising open-file limits"
sudo tee /etc/security/limits.d/99-k6.conf >/dev/null <<'EOF'
*    soft nofile 250000
*    hard nofile 250000
root soft nofile 250000
root hard nofile 250000
EOF

echo "==> Kernel network settings"
sudo tee /etc/sysctl.d/99-k6-loadgen.conf >/dev/null <<'EOF'
# Many outgoing connections from one host
net.ipv4.ip_local_port_range = 10240 65535
net.ipv4.tcp_tw_reuse = 1
fs.file-max = 1000000
EOF
sudo sysctl --system >/dev/null

cat <<'EOF'

Done. Log out and back in (or run `ulimit -n 250000` in this shell) so the new
file limit applies, then check with:  ulimit -n

Run a test from the ec2-load-testing directory, using each app node's PRIVATE IP
to connect and its Elastic IP (its PHX_HOST) as the origin:

  ulimit -n 250000
  k6 run -e TARGETS='10.0.1.10|3.106.145.118' -e PROFILE=smoke counter-liveview.js

See README.md for the step and full (10k) profiles.
EOF
