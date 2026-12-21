#!/usr/bin/env bash
# Raises the limits on an APP NODE (nginx + Counter) so it can hold ~10k
# LiveView websockets. Run on every app node, from ~/counter:
#
#   sudo ./ec2-load-testing/server/tune-server.sh          # apply
#   sudo ./ec2-load-testing/server/tune-server.sh revert   # undo
#   sudo ./ec2-load-testing/server/tune-server.sh --kernel-only
#       # Only the kernel settings below. Used by k8s/setup-k3s-node.sh: on k3s
#       # nodes nginx is ingress-nginx, tuned in k8s/ingress-nginx.yaml instead.
#
# Safe to run again. It changes:
#   - /etc/nginx/nginx.conf: worker_connections 768 -> 16384, adds worker_rlimit_nofile 65535.
#     With the default 768, nginx refuses new connections at roughly 700 users,
#     because every proxied websocket uses 2 connections (browser side + app side).
#     A backup is kept at /etc/nginx/nginx.conf.before-loadtest.
#   - nginx systemd drop-in: LimitNOFILE=65535 (open-file limit for the nginx processes).
#   - /etc/sysctl.d/99-counter-loadtest.conf: listen backlog, local port range
#     (nginx -> 127.0.0.1:4000 uses one local port per connection), file-max.
# The Counter service already has LimitNOFILE=65535 (deploy/counter.service).
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "Run with sudo: sudo $0 ${1:-}" >&2
  exit 1
fi

NGINX_CONF=/etc/nginx/nginx.conf
BACKUP=/etc/nginx/nginx.conf.before-loadtest
DROPIN_DIR=/etc/systemd/system/nginx.service.d
DROPIN=$DROPIN_DIR/99-loadtest-limits.conf
SYSCTL=/etc/sysctl.d/99-counter-loadtest.conf

if [ "${1:-}" = "revert" ]; then
  echo "==> Reverting load-test tuning"
  [ -f "$BACKUP" ] && cp "$BACKUP" "$NGINX_CONF" && rm -f "$BACKUP"
  rm -f "$DROPIN" "$SYSCTL"
  systemctl daemon-reload
  sysctl --system >/dev/null
  nginx -t && systemctl restart nginx
  echo "Reverted. (Kernel values stay until reboot, which is harmless.)"
  exit 0
fi

write_sysctl() {
  cat >"$SYSCTL" <<'EOF'
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.ip_local_port_range = 10240 65535
fs.file-max = 1000000
EOF
  sysctl --system >/dev/null
}

if [ "${1:-}" = "--kernel-only" ]; then
  write_sysctl
  echo "sysctl : $(sysctl -n net.core.somaxconn) somaxconn, ports $(sysctl -n net.ipv4.ip_local_port_range)"
  exit 0
fi

echo "==> nginx: worker_connections and open-file limit"
[ -f "$BACKUP" ] || cp "$NGINX_CONF" "$BACKUP"
sed -i -E 's/^([[:space:]]*)worker_connections[[:space:]]+[0-9]+;/\1worker_connections 16384;/' "$NGINX_CONF"
if ! grep -qE '^[[:space:]]*worker_rlimit_nofile' "$NGINX_CONF"; then
  # Must be in the main context: put it right after worker_processes.
  sed -i -E '/^[[:space:]]*worker_processes[[:space:]]/a worker_rlimit_nofile 65535;' "$NGINX_CONF"
fi
grep -nE 'worker_processes|worker_rlimit_nofile|worker_connections' "$NGINX_CONF"

mkdir -p "$DROPIN_DIR"
cat >"$DROPIN" <<'EOF'
[Service]
LimitNOFILE=65535
EOF

echo "==> Kernel network settings"
write_sysctl

echo "==> Restarting nginx (a reload does not pick up the new file limit)"
systemctl daemon-reload
nginx -t
systemctl restart nginx

echo "==> Current limits"
echo "nginx  : $(grep 'Max open files' /proc/"$(pgrep -o -x nginx)"/limits)"
echo "counter: $(systemctl show counter -p LimitNOFILE)"
echo "sysctl : $(sysctl -n net.core.somaxconn) somaxconn, ports $(sysctl -n net.ipv4.ip_local_port_range)"
echo
echo "Done. Undo later with: sudo $0 revert"
