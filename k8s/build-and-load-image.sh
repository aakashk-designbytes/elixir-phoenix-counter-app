#!/usr/bin/env bash
# Builds the Counter image on your Mac and loads it into every k3s node's
# containerd. There is no registry: the Deployment uses imagePullPolicy: Never.
# Run on your Mac, from anywhere inside the project:
#
#   ./k8s/build-and-load-image.sh <node public IP> [<node public IP> ...]
#   KEY=/path/to/key.pem ./k8s/build-and-load-image.sh <IP> ...
#
# The image is tagged with the git commit (plus -dirty with uncommitted
# changes). Deploy the printed tag with k8s/deploy.sh <tag>. For the
# EC2 vs k8s comparison, deploy the same commit on EC2 (deploy/sync.sh).
#
# The nodes are x86_64 and an Apple-silicon Mac is arm64, so the build runs
# under emulation: expect several minutes.
set -euo pipefail

KEY=${KEY:-~/.ssh/counter-key.pem}
REMOTE_USER=${REMOTE_USER:-ubuntu}
PLATFORM=${PLATFORM:-linux/amd64}

if [ $# -eq 0 ]; then
  echo "Usage: $0 <node IP> [<node IP> ...]" >&2
  exit 1
fi
for host in "$@"; do
  if ! [[ "$host" =~ ^[A-Za-z0-9.-]+$ ]]; then
    echo "Not a valid IP or hostname: '$host'" >&2
    exit 1
  fi
done
if [ ! -f "$KEY" ]; then
  echo "SSH key not found: $KEY (set KEY=/path/to/key.pem)" >&2
  exit 1
fi

cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

tag=$(git rev-parse --short HEAD)
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  tag="$tag-dirty"
  echo "Note: uncommitted changes, tagging as $tag. Commit first for a reproducible comparison."
fi
image="counter:$tag"

echo "==> Building $image for $PLATFORM"
docker build --platform "$PLATFORM" -t "$image" .

for host in "$@"; do
  echo "==> Loading $image into k3s on $host"
  docker save "$image" | gzip -1 |
    ssh -i "$KEY" "$REMOTE_USER@$host" 'gunzip | sudo k3s ctr images import -'
done

echo
echo "Done. Deploy it with:  ./k8s/deploy.sh $tag"
