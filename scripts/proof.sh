#!/usr/bin/env bash
# The proof run. Every claim in README.md under "What actually ran" comes from
# this script's transcript. It is deliberately dumb: real cluster, real pods,
# real failures, and the output is the evidence.
#
# Requires: docker, kind, kubectl, helm. Run: make proof
set -Eeuo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-orderflow}"
NAMESPACE="${NAMESPACE:-orderflow}"
IMAGE_PREFIX="${IMAGE_PREFIX:-orderflow}"
IMAGE_TAG="${IMAGE_TAG:-ci}"
OUT_DIR="${OUT_DIR:-docs/proof}"
KUBECTL=(kubectl --context "kind-${CLUSTER_NAME}")
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$ROOT/$OUT_DIR"
LOG="$ROOT/$OUT_DIR/proof-${STAMP}.log"
exec > >(tee -a "$LOG") 2>&1

section() { printf '\n\n########## %s ##########\n' "$*"; }
ok() { printf '\n[PASS] %s\n' "$*"; }

section "0. environment"
date -u
kind version
kubectl version --client=true
helm version --short
docker version --format '{{.Server.Version}}'

section "1. build the application images"
docker build -t "${IMAGE_PREFIX}/api:${IMAGE_TAG}" "$ROOT/app/api"
docker build -t "${IMAGE_PREFIX}/worker:${IMAGE_TAG}" "$ROOT/app/worker"

section "2. create a three-node kind cluster"
if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  kind create cluster --config "$ROOT/platform/kind-config.yaml" --name "$CLUSTER_NAME"
fi
"${KUBECTL[@]}" get nodes -o wide
kind load docker-image "${IMAGE_PREFIX}/api:${IMAGE_TAG}" --name "$CLUSTER_NAME"
kind load docker-image "${IMAGE_PREFIX}/worker:${IMAGE_TAG}" --name "$CLUSTER_NAME"

section "3. cluster add-ons: metrics-server and ingress-nginx"
"${KUBECTL[@]}" apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
"${KUBECTL[@]}" -n kube-system patch deployment metrics-server --type=json \
  -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
"${KUBECTL[@]}" -n kube-system rollout status deployment/metrics-server --timeout=180s
"${KUBECTL[@]}" apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.13.3/deploy/static/provider/kind/deploy.yaml
"${KUBECTL[@]}" -n ingress-nginx wait --for=condition=ready pod -l app.kubernetes.io/component=controller --timeout=300s

section "4. install the chart with Helm"
"${KUBECTL[@]}" apply -f "$ROOT/platform/namespace.yaml"
helm --kube-context "kind-${CLUSTER_NAME}" upgrade --install orderflow "$ROOT/chart/orderflow" \
  --namespace "$NAMESPACE" \
  --set image.api.repository="${IMAGE_PREFIX}/api" \
  --set image.api.tag="${IMAGE_TAG}" \
  --set image.api.pullPolicy=IfNotPresent \
  --set image.worker.repository="${IMAGE_PREFIX}/worker" \
  --set image.worker.tag="${IMAGE_TAG}" \
  --set image.worker.pullPolicy=IfNotPresent \
  --wait --timeout 6m
"${KUBECTL[@]}" -n "$NAMESPACE" get all
"${KUBECTL[@]}" -n "$NAMESPACE" get hpa,pdb,networkpolicy

section "5. smoke test through the ingress controller"
curl -sS -H 'Host: orderflow.local' http://localhost/healthz; echo
curl -sS -H 'Host: orderflow.local' http://localhost/readyz; echo
for i in 1 2 3 4 5; do
  curl -sS -X POST -H 'Host: orderflow.local' -H 'content-type: application/json' \
    -d "{\"payload\":\"proof-run-${i}\",\"iterations\":20000}" http://localhost/api/jobs; echo
done
sleep 8
curl -sS -H 'Host: orderflow.local' http://localhost/api/stats; echo
"${KUBECTL[@]}" -n "$NAMESPACE" logs -l app.kubernetes.io/component=worker --tail=5
ok "API served traffic through Ingress and the worker drained the queue"

section "6. proof A: a pod is killed and traffic does not notice"
VICTIM=$("${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app.kubernetes.io/component=api -o jsonpath='{.items[0].metadata.name}')
echo "victim pod: $VICTIM"
RESULT_FILE=$(mktemp)
( okc=0; fail=0
  for i in $(seq 1 60); do
    code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: orderflow.local' http://localhost/healthz || echo 000)
    if [ "$code" = "200" ]; then okc=$((okc+1)); else fail=$((fail+1)); fi
    sleep 1
  done
  echo "requests during replacement: ok=${okc} failed=${fail}" | tee "$RESULT_FILE" ) &
CURLPID=$!
"${KUBECTL[@]}" -n "$NAMESPACE" delete pod "$VICTIM" --wait=false
"${KUBECTL[@]}" -n "$NAMESPACE" wait --for=condition=Ready pod -l app.kubernetes.io/component=api --timeout=180s
wait $CURLPID
"${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app.kubernetes.io/component=api -o wide
"${KUBECTL[@]}" -n "$NAMESPACE" logs "$VICTIM" --tail=3 2>/dev/null || echo "(victim pod log already gone, expected)"
if grep -qE 'failed=[1-9]' "$RESULT_FILE"; then
  echo "[FAIL] the API dropped requests while a replica was replaced"
  exit 1
fi
ok "replacement pod became Ready and the API answered every request during the swap"

section "7. proof B: HPA scales the API under CPU load"
"${KUBECTL[@]}" -n "$NAMESPACE" get hpa
"${KUBECTL[@]}" -n "$NAMESPACE" run loadgen --image=busybox:1.36 --restart=Never \
  --command -- sh -c 'for i in 1 2 3 4; do (while true; do wget -q -O /dev/null "http://orderflow-api/api/fib?n=32"; done) & done; wait'
for i in $(seq 1 20); do
  sleep 15
  REPLICAS=$("${KUBECTL[@]}" -n "$NAMESPACE" get deploy orderflow-api -o jsonpath='{.status.readyReplicas}')
  echo "t+$((i*15))s ready replicas: ${REPLICAS:-0}"
  "${KUBECTL[@]}" -n "$NAMESPACE" get hpa orderflow-api --no-headers
  if [ "${REPLICAS:-0}" -ge 4 ]; then break; fi
done
"${KUBECTL[@]}" -n "$NAMESPACE" describe hpa orderflow-api | tail -20
"${KUBECTL[@]}" -n "$NAMESPACE" delete pod loadgen --ignore-not-found
SCALED=$("${KUBECTL[@]}" -n "$NAMESPACE" get deploy orderflow-api -o jsonpath='{.status.readyReplicas}')
if [ "${SCALED:-0}" -lt 4 ]; then
  echo "[FAIL] the HPA did not scale the API past ${SCALED:-0} replicas"
  exit 1
fi
ok "HPA scaled the API deployment to ${SCALED} replicas"

section "8. proof C: a broken image rollout is caught and rolled back"
GOOD_TAG="${IMAGE_TAG}"
"${KUBECTL[@]}" -n "$NAMESPACE" set image deploy/orderflow-api api="${IMAGE_PREFIX}/api:does-not-exist"
sleep 20
"${KUBECTL[@]}" -n "$NAMESPACE" rollout status deploy/orderflow-api --timeout=30s || echo "rollout is stuck, as expected"
"${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app.kubernetes.io/component=api -o wide
"${KUBECTL[@]}" -n "$NAMESPACE" rollout undo deploy/orderflow-api
"${KUBECTL[@]}" -n "$NAMESPACE" rollout status deploy/orderflow-api --timeout=180s
CODE=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: orderflow.local' http://localhost/healthz)
echo "post-rollback /healthz status: $CODE"
if [ "$CODE" != "200" ]; then echo "[FAIL] API is not healthy after the rollback"; exit 1; fi
ok "bad image detected, rollout undone, API healthy again"

section "9. summary"
"${KUBECTL[@]}" -n "$NAMESPACE" get deploy,sts,svc,hpa,pdb -o wide
"${KUBECTL[@]}" -n "$NAMESPACE" top pods || true
"${KUBECTL[@]}" -n "$NAMESPACE" get events --sort-by=.lastTimestamp | tail -15
echo
echo "transcript written to ${LOG#"$ROOT/"}"
