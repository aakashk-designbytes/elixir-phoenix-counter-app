#!/usr/bin/env bash
# Applies the Counter manifests with the given image tag and waits for the
# rollout. Run wherever kubectl reaches the k3s cluster: on the k3s server
# (from ~/counter), or on your Mac with KUBECONFIG set (see k8s/README.md).
#
#   ./k8s/deploy.sh <image tag>          # the tag build-and-load-image.sh printed
#
# Needs the counter-secrets Secret and counter-config ConfigMap to exist
# (see k8s/secret.example.yaml and k8s/config.example.yaml).
# For scaling runs, change the replica count afterwards:
#   kubectl -n counter scale deployment/counter --replicas=2
set -euo pipefail

tag=${1:?"Usage: $0 <image tag>"}
KUBECTL=${KUBECTL:-kubectl}
here=$(cd "$(dirname "$0")" && pwd)

$KUBECTL apply -f "$here/namespace.yaml"
$KUBECTL apply -f "$here/ingress-nginx.yaml"

for obj in secret/counter-secrets configmap/counter-config; do
  if ! $KUBECTL -n counter get "$obj" >/dev/null 2>&1; then
    kind=${obj%%/*}
    [ "$kind" = configmap ] && kind=config
    echo "Missing $obj in namespace counter: see k8s/$kind.example.yaml" >&2
    exit 1
  fi
done

sed "s|image: counter:IMAGE_TAG|image: counter:$tag|" "$here/counter.yaml" | $KUBECTL apply -f -
$KUBECTL apply -f "$here/ingress.yaml"

echo "==> Waiting for the rollout"
$KUBECTL -n counter rollout status deployment/counter --timeout=5m
$KUBECTL -n ingress-nginx rollout status daemonset/ingress-nginx-controller --timeout=5m
$KUBECTL -n counter get pods -o wide
echo
echo "Check the cluster formed, on any node:  ./k8s/console.sh 'IO.inspect(Node.list())'"
