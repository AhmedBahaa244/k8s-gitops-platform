#!/usr/bin/env bash
# Bring up the whole platform on a local kind cluster.
# Requires: docker, kind, kubectl, helm.
set -Eeuo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-orderflow}"
NAMESPACE="${NAMESPACE:-orderflow}"
IMAGE_PREFIX="${IMAGE_PREFIX:-orderflow}"
IMAGE_TAG="${IMAGE_TAG:-dev}"
KUBECTL="kubectl --context kind-${CLUSTER_NAME}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "==> building images"
docker build -t "${IMAGE_PREFIX}/api:${IMAGE_TAG}" "$ROOT/app/api"
docker build -t "${IMAGE_PREFIX}/worker:${IMAGE_TAG}" "$ROOT/app/worker"

if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  echo "==> creating kind cluster ${CLUSTER_NAME}"
  kind create cluster --config "$ROOT/platform/kind-config.yaml" --name "$CLUSTER_NAME"
fi

echo "==> loading images into the cluster"
kind load docker-image "${IMAGE_PREFIX}/api:${IMAGE_TAG}" --name "$CLUSTER_NAME"
kind load docker-image "${IMAGE_PREFIX}/worker:${IMAGE_TAG}" --name "$CLUSTER_NAME"

echo "==> installing metrics-server (needed by the HPA)"
$KUBECTL apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
$KUBECTL -n kube-system patch deployment metrics-server --type=json \
  -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
$KUBECTL -n kube-system rollout status deployment/metrics-server --timeout=180s

echo "==> installing ingress-nginx"
$KUBECTL apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.13.3/deploy/static/provider/kind/deploy.yaml
$KUBECTL -n ingress-nginx wait --for=condition=ready pod -l app.kubernetes.io/component=controller --timeout=240s

echo "==> namespace + Helm release"
$KUBECTL apply -f "$ROOT/platform/namespace.yaml"
helm --kube-context "kind-${CLUSTER_NAME}" upgrade --install orderflow "$ROOT/chart/orderflow" \
  --namespace "$NAMESPACE" \
  --set image.api.repository="${IMAGE_PREFIX}/api" \
  --set image.api.tag="${IMAGE_TAG}" \
  --set image.api.pullPolicy=IfNotPresent \
  --set image.worker.repository="${IMAGE_PREFIX}/worker" \
  --set image.worker.tag="${IMAGE_TAG}" \
  --set image.worker.pullPolicy=IfNotPresent \
  --wait --timeout 5m

$KUBECTL -n "$NAMESPACE" get pods -o wide
echo
echo "Try it:  curl -s -H 'Host: orderflow.local' http://localhost/healthz"
