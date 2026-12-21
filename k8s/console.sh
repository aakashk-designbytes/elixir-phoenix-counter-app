#!/usr/bin/env bash
# Connect to the Counter node running in a pod on THIS k3s node. The k8s
# equivalent of deploy/console.sh; run on the node as ubuntu, from ~/counter.
#
#   ./k8s/console.sh                                  # interactive remote IEx shell
#   ./k8s/console.sh 'IO.inspect({node(), Node.list()})'   # run one expression and exit
#
# It finds the local counter container with crictl, so it works on agents as
# well as on the server, and the cookie comes from the pod's own environment.
#
# Leave the interactive shell with Ctrl+C twice. Do NOT run System.stop/0 or
# :init.stop/0 in it, which would stop the server.
set -euo pipefail

cid=$(sudo k3s crictl ps --name '^counter$' --state running -q | head -1)
if [ -z "$cid" ]; then
  echo "No running counter container on this node (see: sudo k3s crictl ps -a --name counter)" >&2
  exit 1
fi

if [ $# -eq 0 ]; then
  exec sudo k3s crictl exec -it "$cid" /app/bin/counter remote
else
  exec sudo k3s crictl exec "$cid" /app/bin/counter rpc "$1"
fi
