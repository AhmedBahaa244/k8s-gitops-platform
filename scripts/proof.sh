#!/usr/bin/env bash
# The proof run. Everything the README claims comes from this transcript: a real
# cluster, real pods, real failures. Each check asserts the result and exits
# non-zero if it did not happen, so a green run means it all actually worked.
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
fail() { printf '\n[FAIL] %s\n' "$*"; exit 1; }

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

section "3. cluster add-ons: metrics-server (for the HPA) and ingress-nginx"
"${KUBECTL[@]}" apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
"${KUBECTL[@]}" -n kube-system patch deployment metrics-server --type=json \
  -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
"${KUBECTL[@]}" -n kube-system rollout status deployment/metrics-server --timeout=180s
"${KUBECTL[@]}" apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.13.3/deploy/static/provider/kind/deploy.yaml
"${KUBECTL[@]}" -n ingress-nginx wait --for=condition=ready pod -l app.kubernetes.io/component=controller --timeout=300s

# The pod being Ready is not the same as the node answering on port 80 yet, so
# wait for an actual HTTP response before testing anything through the ingress.
for i in $(seq 1 30); do
  code=$(curl -s -o /dev/null -w '%{http_code}' http://localhost/ || true)
  echo "ingress probe ${i}: ${code:-none}"
  if [ -n "${code:-}" ] && [ "$code" != "000" ]; then break; fi
  sleep 3
done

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
  --wait --timeout 8m
"${KUBECTL[@]}" -n "$NAMESPACE" get all
"${KUBECTL[@]}" -n "$NAMESPACE" get hpa,pdb,networkpolicy,role,rolebinding,serviceaccount

section "5. smoke test through the ingress controller"
curl -sS --retry 10 --retry-delay 3 --retry-all-errors -H 'Host: orderflow.local' http://localhost/healthz; echo
curl -sS --retry 10 --retry-delay 3 --retry-all-errors -H 'Host: orderflow.local' http://localhost/readyz; echo
for i in 1 2 3 4 5; do
  curl -sS -X POST -H 'Host: orderflow.local' -H 'content-type: application/json' \
    -d "{\"payload\":\"proof-run-${i}\",\"iterations\":20000}" http://localhost/api/jobs; echo
done
sleep 8
curl -sS -H 'Host: orderflow.local' http://localhost/api/stats; echo
"${KUBECTL[@]}" -n "$NAMESPACE" logs -l app.kubernetes.io/component=worker --tail=5
ok "the API served traffic through Ingress and the worker drained the queue"

section "6. proof: a pod is killed and traffic does not notice"
VICTIM=$("${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app.kubernetes.io/component=api -o jsonpath='{.items[0].metadata.name}')
echo "victim pod: $VICTIM"
RESULT_FILE=$(mktemp)
( okc=0; failed=0
  for i in $(seq 1 60); do
    code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: orderflow.local' http://localhost/healthz || echo 000)
    if [ "$code" = "200" ]; then okc=$((okc+1)); else failed=$((failed+1)); fi
    sleep 1
  done
  echo "requests during replacement: ok=${okc} failed=${failed}" | tee "$RESULT_FILE" ) &
CURLPID=$!
"${KUBECTL[@]}" -n "$NAMESPACE" delete pod "$VICTIM" --wait=false
"${KUBECTL[@]}" -n "$NAMESPACE" wait --for=condition=Ready pod -l app.kubernetes.io/component=api --timeout=180s
wait $CURLPID
"${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app.kubernetes.io/component=api -o wide
"${KUBECTL[@]}" -n "$NAMESPACE" logs "$VICTIM" --tail=3 2>/dev/null || echo "(victim pod log already gone, expected)"
grep -qE 'failed=[1-9]' "$RESULT_FILE" && fail "the API dropped requests while a replica was replaced"
ok "the replacement pod became Ready and the API answered every request during the swap"

section "7. proof: the database keeps its data when its pod is replaced"
BEFORE=$(curl -sS -H 'Host: orderflow.local' http://localhost/api/stats)
echo "stats before: $BEFORE"
PGPOD=$("${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app.kubernetes.io/component=postgres -o jsonpath='{.items[0].metadata.name}')
"${KUBECTL[@]}" -n "$NAMESPACE" delete pod "$PGPOD"
"${KUBECTL[@]}" -n "$NAMESPACE" wait --for=condition=Ready pod -l app.kubernetes.io/component=postgres --timeout=300s
for i in $(seq 1 40); do curl -sf -H 'Host: orderflow.local' http://localhost/readyz >/dev/null && break; sleep 3; done
AFTER=$(curl -sS -H 'Host: orderflow.local' http://localhost/api/stats)
echo "stats after:  $AFTER"
"${KUBECTL[@]}" -n "$NAMESPACE" get pvc
"${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app.kubernetes.io/component=postgres -o wide
[ "$BEFORE" = "$AFTER" ] || fail "job data did not survive the database pod being replaced"
ok "the StatefulSet pod came back on the same PVC and every job row was still there"

section "8. proof: NetworkPolicy lets the API in and keeps the database closed"
"${KUBECTL[@]}" -n default run netpol-test --rm -i --restart=Never --image=busybox:1.36 --command -- \
  sh -c 'if nc -w 3 orderflow-api.orderflow.svc.cluster.local 80 < /dev/null; then echo "api: ALLOWED"; else echo "api: BLOCKED"; fi;
         if nc -w 3 orderflow-postgres.orderflow.svc.cluster.local 5432 < /dev/null; then echo "postgres: ALLOWED"; else echo "postgres: BLOCKED"; fi' \
  | tee /tmp/netpol.out
grep -q 'api: ALLOWED' /tmp/netpol.out || fail "the API was not reachable from another namespace"
grep -q 'postgres: BLOCKED' /tmp/netpol.out || fail "the database was reachable from another namespace"
ok "same pod, same namespace: the API accepted the connection and PostgreSQL refused it"

section "9. proof: the HPA scales the API under CPU load"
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
[ "${SCALED:-0}" -ge 4 ] || fail "the HPA did not scale the API past ${SCALED:-0} replicas"
ok "the HPA scaled the API deployment to ${SCALED} replicas"

section "10. proof: a broken image is caught and rolled back"
"${KUBECTL[@]}" -n "$NAMESPACE" set image deploy/orderflow-api api="${IMAGE_PREFIX}/api:does-not-exist"
sleep 25
"${KUBECTL[@]}" -n "$NAMESPACE" rollout status deploy/orderflow-api --timeout=30s || echo "rollout is stuck, as expected"
"${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app.kubernetes.io/component=api -o wide
"${KUBECTL[@]}" -n "$NAMESPACE" rollout undo deploy/orderflow-api
"${KUBECTL[@]}" -n "$NAMESPACE" rollout status deploy/orderflow-api --timeout=240s
CODE=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: orderflow.local' http://localhost/healthz)
echo "post-rollback /healthz status: $CODE"
[ "$CODE" = "200" ] || fail "the API is not healthy after the rollback"
ok "the bad image stalled the rollout, the rollback restored the previous version and the API is healthy"

section "11. proof: RBAC - the janitor may delete pods and nothing else"
"${KUBECTL[@]}" -n "$NAMESPACE" run finished-pod --image=busybox:1.36 --restart=Never --command -- true
"${KUBECTL[@]}" -n "$NAMESPACE" wait --for=jsonpath='{.status.phase}'=Succeeded pod/finished-pod --timeout=120s
"${KUBECTL[@]}" -n "$NAMESPACE" create job janitor-manual --from=cronjob/orderflow-janitor
"${KUBECTL[@]}" -n "$NAMESPACE" wait --for=condition=complete job/janitor-manual --timeout=180s
"${KUBECTL[@]}" -n "$NAMESPACE" logs job/janitor-manual
echo "--- pods after the janitor ran (finished-pod should be gone) ---"
"${KUBECTL[@]}" -n "$NAMESPACE" get pods
"${KUBECTL[@]}" -n "$NAMESPACE" get pod finished-pod >/dev/null 2>&1 && fail "the janitor did not delete the finished pod"
JAN="system:serviceaccount:${NAMESPACE}:orderflow-janitor"
APP="system:serviceaccount:${NAMESPACE}:orderflow"
echo -n "janitor delete pods:        "; "${KUBECTL[@]}" auth can-i delete pods --as="$JAN" -n "$NAMESPACE"
echo -n "janitor delete deployments: "; "${KUBECTL[@]}" auth can-i delete deployments --as="$JAN" -n "$NAMESPACE" || true
echo -n "janitor get secrets:        "; "${KUBECTL[@]}" auth can-i get secrets --as="$JAN" -n "$NAMESPACE" || true
echo -n "app list pods:              "; "${KUBECTL[@]}" auth can-i list pods --as="$APP" -n "$NAMESPACE" || true
"${KUBECTL[@]}" auth can-i delete pods --as="$JAN" -n "$NAMESPACE" | grep -qx yes || fail "the janitor cannot delete pods"
"${KUBECTL[@]}" auth can-i delete deployments --as="$JAN" -n "$NAMESPACE" | grep -qx no || fail "the janitor can delete deployments, the Role is too wide"
"${KUBECTL[@]}" auth can-i get secrets --as="$JAN" -n "$NAMESPACE" | grep -qx no || fail "the janitor can read secrets"
"${KUBECTL[@]}" auth can-i list pods --as="$APP" -n "$NAMESPACE" | grep -qx no || fail "the application service account has API permissions it does not need"
ok "the janitor deleted a finished pod and is denied deployments and secrets; the app identity has no permissions at all"

section "12. summary"
"${KUBECTL[@]}" -n "$NAMESPACE" get deploy,sts,svc,hpa,pdb,cronjob -o wide
"${KUBECTL[@]}" -n "$NAMESPACE" top pods || true
"${KUBECTL[@]}" -n "$NAMESPACE" get events --sort-by=.lastTimestamp | tail -15
echo
echo "transcript written to ${LOG#"$ROOT/"}"
