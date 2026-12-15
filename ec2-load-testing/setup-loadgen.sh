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
  sudo apt-get update -y
  sudo apt-get install -y gnupg ca-certificates
  sudo gpg --no-default-keyring --keyring /usr/share/keyrings/k6-archive-keyring.gpg \
    --keyserver hkp://keyserver.ubuntu.com:80 \
    --recv-keys C5AD17C747E3415A3642D57D77C6C491D6AC1D69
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
