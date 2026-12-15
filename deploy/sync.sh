#!/usr/bin/env bash
# Copy the project's git-tracked files from your Mac to one or more EC2 nodes.
# Run on your Mac, from anywhere inside the project:
#
#   ./deploy/sync.sh <IP> [<IP> ...]
#   KEY=/path/to/other-key.pem ./deploy/sync.sh <IP>      # use a different SSH key
#
# Only files that git tracks are sent, so .gitignore decides what reaches the
# server (no _build, deps, node_modules, crash dumps or stray local folders).
# Commit a new file before syncing, or it is not sent.
#
# Then on each node:  cd ~/counter && ./deploy/build.sh && sudo systemctl restart counter
set -euo pipefail

KEY=${KEY:-~/.ssh/counter-key.pem}
REMOTE_USER=${REMOTE_USER:-ubuntu}
REMOTE_DIR=${REMOTE_DIR:-'~/counter/'}

if [ $# -eq 0 ]; then
  echo "Usage: $0 <IP> [<IP> ...]" >&2
  exit 1
fi

if [ ! -f "$KEY" ]; then
  echo "SSH key not found: $KEY (set KEY=/path/to/key.pem)" >&2
  exit 1
fi

cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

# Check every host before syncing anything. A '/', ':', '@' or space in it would
# make rsync write to a local folder instead of the server.
for host in "$@"; do
  if ! [[ "$host" =~ ^[A-Za-z0-9.-]+$ ]]; then
    echo "Not a valid IP or hostname: '$host'" >&2
    exit 1
  fi
done

if [ -n "$(git status --porcelain --untracked-files=normal)" ]; then
  echo "Note: you have uncommitted changes. Edits to tracked files are sent;"
  echo "      new files that were never committed are not."
  echo
fi

for host in "$@"; do
  echo "==> Syncing to $REMOTE_USER@$host:$REMOTE_DIR"
  git ls-files | rsync -avz --files-from=- \
    -e "ssh -i $KEY" \
    ./ "$REMOTE_USER@$host:$REMOTE_DIR"
done

echo
echo "Done. On each node: cd ~/counter && ./deploy/build.sh && sudo systemctl restart counter"
