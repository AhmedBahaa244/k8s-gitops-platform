#!/usr/bin/env bash
# Bring the whole thing up on a local kind cluster.
# Extra arguments go to helm, e.g. --set ingress.tls.enabled=true.
set -Eeuo pipefail
CLUSTER_NAME="${CLUSTER_NAME:-orderflow}"
NAMESPACE="${NAMESPACE:-orderflow}"
IMAGE_PREFIX="${IMAGE_PREFIX:-orderflow}"
IMAGE_TAG="${IMAGE_TAG:-dev}"
KUBECTL=(kubectl --context "kind-${CLUSTER_NAME}")
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

docker build -t "${IMAGE_PREFIX}/api:${IMAGE_TAG}" "$ROOT/app/api"
docker build -t "${IMAGE_PREFIX}/frontend:${IMAGE_TAG}" "$ROOT/app/frontend"

if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  kind create cluster --config "$ROOT/platform/kind-config.yaml" --name "$CLUSTER_NAME"
fi
kind load docker-image "${IMAGE_PREFIX}/api:${IMAGE_TAG}" --name "$CLUSTER_NAME"
kind load docker-image "${IMAGE_PREFIX}/frontend:${IMAGE_TAG}" --name "$CLUSTER_NAME"

"${KUBECTL[@]}" apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
"${KUBECTL[@]}" -n kube-system patch deployment metrics-server --type=json \
  -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
"${KUBECTL[@]}" -n kube-system rollout status deployment/metrics-server --timeout=180s
"${KUBECTL[@]}" apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.13.3/deploy/static/provider/kind/deploy.yaml
"${KUBECTL[@]}" -n ingress-nginx wait --for=condition=ready pod -l app.kubernetes.io/component=controller --timeout=300s

# The admission webhook is registered before its endpoints answer, so a chart
# install that lands in that gap fails with "connection refused" on the Ingress.
# A server-side dry run calls the webhook for real; when it answers, it is ready.
for i in $(seq 1 30); do
  if "${KUBECTL[@]}" -n ingress-nginx create ingress webhook-probe \
      --rule="probe.local/=dummy:80" --dry-run=server >/dev/null 2>&1; then
    echo "the ingress admission webhook answers"
    break
  fi
  sleep 2
done

"${KUBECTL[@]}" apply -f "$ROOT/platform/namespace.yaml"
NAMESPACE="$NAMESPACE" CONTEXT="kind-${CLUSTER_NAME}" bash "$ROOT/scripts/create-secret.sh"
helm --kube-context "kind-${CLUSTER_NAME}" upgrade --install orderflow "$ROOT/chart/orderflow" \
  --namespace "$NAMESPACE" \
  -f "$ROOT/chart/orderflow/values-kind.yaml" \
  --set images.api.repository="${IMAGE_PREFIX}/api" \
  --set images.api.tag="${IMAGE_TAG}" \
  --set images.api.digest= \
  --set images.frontend.repository="${IMAGE_PREFIX}/frontend" \
  --set images.frontend.tag="${IMAGE_TAG}" \
  --set images.frontend.digest= \
  "$@"

# No --wait: it would also wait for the backup PVC to bind, and that only
# happens when something mounts it. The rollout status checks below wait for the
# things that actually have to be ready.
for d in api frontend redis; do "${KUBECTL[@]}" -n "$NAMESPACE" rollout status "deploy/$d" --timeout=300s; done
"${KUBECTL[@]}" -n "$NAMESPACE" rollout status statefulset/postgres --timeout=300s
echo
echo "The kind port mapping does not answer everywhere, so forward the controller:"
echo "  kubectl -n ingress-nginx port-forward svc/ingress-nginx-controller 18080:80 &"
echo "  curl -s -H 'Host: orderflow.local' http://localhost:18080/healthz"
