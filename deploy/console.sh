#!/usr/bin/env bash
# Connect to the running Counter node on this instance (run on EC2 as ubuntu).
#
#   ./deploy/console.sh                                  # interactive remote IEx shell
#   ./deploy/console.sh 'IO.inspect({node(), Node.list()})'   # run one expression and exit
#
# The remote shell needs the node's cookie, so it loads /etc/counter.env
# (readable by ubuntu: `sudo chown root:ubuntu /etc/counter.env && sudo chmod 640 /etc/counter.env`).
#
# Leave the interactive shell with Ctrl+C twice: that only closes your shell.
# Do NOT run System.stop/0 or :init.stop/0 in it, which would stop the server.
set -euo pipefail

ENV_FILE=${ENV_FILE:-/etc/counter.env}
RELEASE_BIN=${RELEASE_BIN:-/opt/counter/bin/counter}

set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

if [ $# -eq 0 ]; then
  exec "$RELEASE_BIN" remote
else
  exec "$RELEASE_BIN" rpc "$1"
fi
