#!/usr/bin/env bash
# Proves the GitOps half: ArgoCD watches the public repo, deploys the chart, and
# puts back anything a human deletes by hand.
set -Eeuo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-orderflow}"
NAMESPACE="${NAMESPACE:-orderflow}"
IMAGE_PREFIX="${IMAGE_PREFIX:-orderflow}"
IMAGE_TAG="${IMAGE_TAG:-ci}"
ARGO_VERSION="${ARGO_VERSION:-v3.6.7}"
REPO_URL="${REPO_URL:-https://github.com/AhmedBahaa244/k8s-gitops-platform.git}"
OUT_DIR="${OUT_DIR:-docs/proof}"
KUBECTL=(kubectl --context "kind-${CLUSTER_NAME}")
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$ROOT/$OUT_DIR"
LOG="$ROOT/$OUT_DIR/gitops-${STAMP}.log"
exec > >(tee -a "$LOG") 2>&1

section() { printf '\n\n########## %s ##########\n' "$*"; }
ok() { printf '\n[PASS] %s\n' "$*"; }

section "1. cluster + images"
if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  kind create cluster --config "$ROOT/platform/kind-config.yaml" --name "$CLUSTER_NAME"
fi
docker build -t "${IMAGE_PREFIX}/api:${IMAGE_TAG}" "$ROOT/app/api"
docker build -t "${IMAGE_PREFIX}/worker:${IMAGE_TAG}" "$ROOT/app/worker"
kind load docker-image "${IMAGE_PREFIX}/api:${IMAGE_TAG}" --name "$CLUSTER_NAME"
kind load docker-image "${IMAGE_PREFIX}/worker:${IMAGE_TAG}" --name "$CLUSTER_NAME"
"${KUBECTL[@]}" get nodes

section "2. install ArgoCD ${ARGO_VERSION}"
"${KUBECTL[@]}" create namespace argocd --dry-run=client -o yaml | "${KUBECTL[@]}" apply -f -
"${KUBECTL[@]}" apply -n argocd -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGO_VERSION}/manifests/install.yaml"
for d in argocd-redis argocd-repo-server argocd-server argocd-applicationset-controller argocd-notifications-controller; do
  "${KUBECTL[@]}" -n argocd rollout status "deployment/$d" --timeout=300s || true
done
"${KUBECTL[@]}" -n argocd rollout status statefulset/argocd-application-controller --timeout=300s
# Poll Git every 30s instead of the default 3 minutes so the drift test is quick.
"${KUBECTL[@]}" -n argocd patch configmap argocd-cm --type=merge \
  -p '{"data":{"timeout.reconciliation":"30s"}}'
"${KUBECTL[@]}" -n argocd rollout restart deployment/argocd-repo-server
"${KUBECTL[@]}" -n argocd rollout status deployment/argocd-repo-server --timeout=180s
"${KUBECTL[@]}" -n argocd get pods

section "3. bootstrap the app-of-apps"
"${KUBECTL[@]}" apply -f "$ROOT/gitops/bootstrap/root-app.yaml"
for i in $(seq 1 20); do
  "${KUBECTL[@]}" -n argocd get application root -o jsonpath='{.status.sync.status}{" "}{.status.health.status}{"\n"}' || true
  "${KUBECTL[@]}" -n argocd get application orderflow >/dev/null 2>&1 && break
  sleep 10
done
"${KUBECTL[@]}" -n argocd get applications

# The repo ships production image coordinates. In CI the images only exist on the
# runner, so point the Application at them. Root's self-heal is turned off first,
# otherwise it would immediately revert this override.
"${KUBECTL[@]}" -n argocd patch application root --type=merge \
  -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":false}}}}'
"${KUBECTL[@]}" -n argocd patch application orderflow --type=merge -p "$(cat <<JSON
{"spec":{"source":{"repoURL":"${REPO_URL}","helm":{"valuesObject":{"image":{
  "api":{"repository":"${IMAGE_PREFIX}/api","tag":"${IMAGE_TAG}","pullPolicy":"IfNotPresent"},
  "worker":{"repository":"${IMAGE_PREFIX}/worker","tag":"${IMAGE_TAG}","pullPolicy":"IfNotPresent"}}}}}}}
JSON
)"
"${KUBECTL[@]}" -n argocd annotate application orderflow argocd.argoproj.io/refresh=normal --overwrite

section "4. wait for ArgoCD to report the app Synced and Healthy"
STATUS=""
for i in $(seq 1 40); do
  SYNC=$("${KUBECTL[@]}" -n argocd get application orderflow -o jsonpath='{.status.sync.status}' 2>/dev/null || true)
  HEALTH=$("${KUBECTL[@]}" -n argocd get application orderflow -o jsonpath='{.status.health.status}' 2>/dev/null || true)
  echo "t+$((i*15))s sync=${SYNC:-?} health=${HEALTH:-?}"
  STATUS="${SYNC}/${HEALTH}"
  if [ "$SYNC" = "Synced" ] && [ "$HEALTH" = "Healthy" ]; then break; fi
  sleep 15
done
"${KUBECTL[@]}" -n argocd get application orderflow -o yaml | sed -n '/status:/,$p' | head -40
if [ "$STATUS" != "Synced/Healthy" ]; then echo "[FAIL] ArgoCD never reported Synced/Healthy (last: $STATUS)"; exit 1; fi
ok "ArgoCD synced the chart from git and reported the app Healthy"

section "5. the app ArgoCD deployed actually answers"
"${KUBECTL[@]}" -n "$NAMESPACE" get all
"${KUBECTL[@]}" -n "$NAMESPACE" port-forward svc/orderflow-api 18080:80 >/dev/null 2>&1 &
PF_PID=$!
sleep 3
curl -sS http://localhost:18080/healthz; echo
curl -sS -X POST -H 'content-type: application/json' -d '{"payload":"via-argocd"}' http://localhost:18080/api/jobs; echo
sleep 6
curl -sS http://localhost:18080/api/stats; echo
kill $PF_PID 2>/dev/null || true
ok "traffic served by the ArgoCD-deployed release"

section "6. drift: delete a resource by hand, watch ArgoCD put it back"
"${KUBECTL[@]}" -n "$NAMESPACE" delete svc orderflow-api
"${KUBECTL[@]}" -n "$NAMESPACE" get svc orderflow-api 2>&1 || echo "service is gone"
RESTORED=no
for i in $(seq 1 20); do
  sleep 15
  if "${KUBECTL[@]}" -n "$NAMESPACE" get svc orderflow-api >/dev/null 2>&1; then RESTORED=yes; break; fi
  echo "t+$((i*15))s: still missing"
done
"${KUBECTL[@]}" -n "$NAMESPACE" get svc
if [ "$RESTORED" != "yes" ]; then echo "[FAIL] ArgoCD did not restore the deleted Service"; exit 1; fi
ok "ArgoCD recreated a resource that was deleted by hand"

section "7. summary"
"${KUBECTL[@]}" -n argocd get applications
"${KUBECTL[@]}" -n "$NAMESPACE" get deploy,svc,hpa
echo
echo "transcript written to ${LOG#"$ROOT/"}"
