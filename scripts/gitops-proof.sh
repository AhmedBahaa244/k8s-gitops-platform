#!/usr/bin/env bash
# Proves the GitOps half: ArgoCD watches this repository, deploys the chart, and
# puts back a resource that a human deleted by hand.
#
# Requires: docker, kind, kubectl. Run: make gitops-proof
set -Eeuo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-orderflow}"
NAMESPACE="${NAMESPACE:-orderflow}"
IMAGE_PREFIX="${IMAGE_PREFIX:-orderflow}"
IMAGE_TAG="${IMAGE_TAG:-ci}"
ARGO_VERSION="${ARGO_VERSION:-v3.6.7}"
OUT_DIR="${OUT_DIR:-docs/proof}"
KUBECTL=(kubectl --context "kind-${CLUSTER_NAME}")
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$ROOT/$OUT_DIR"
LOG="$ROOT/$OUT_DIR/gitops-${STAMP}.log"
exec > >(tee -a "$LOG") 2>&1

section() { printf '\n\n########## %s ##########\n' "$*"; }
ok() { printf '\n[PASS] %s\n' "$*"; }
fail() { printf '\n[FAIL] %s\n' "$*"; exit 1; }

section "0. environment"
date -u
kind version
kubectl version --client=true

section "1. build the images and create the cluster"
docker build -t "${IMAGE_PREFIX}/api:${IMAGE_TAG}" "$ROOT/app/api"
docker build -t "${IMAGE_PREFIX}/frontend:${IMAGE_TAG}" "$ROOT/app/frontend"
if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  kind create cluster --config "$ROOT/platform/kind-config.yaml" --name "$CLUSTER_NAME"
fi
kind load docker-image "${IMAGE_PREFIX}/api:${IMAGE_TAG}" --name "$CLUSTER_NAME"
kind load docker-image "${IMAGE_PREFIX}/frontend:${IMAGE_TAG}" --name "$CLUSTER_NAME"
"${KUBECTL[@]}" get nodes

section "2. install ArgoCD ${ARGO_VERSION}"
"${KUBECTL[@]}" create namespace argocd --dry-run=client -o yaml | "${KUBECTL[@]}" apply -f -
# Server-side apply: the ArgoCD CRDs are large enough that client-side apply
# fails on the last-applied-configuration annotation (262144 byte limit).
"${KUBECTL[@]}" apply --server-side --force-conflicts -n argocd \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGO_VERSION}/manifests/install.yaml"
for d in argocd-redis argocd-repo-server argocd-server argocd-applicationset-controller argocd-notifications-controller; do
  "${KUBECTL[@]}" -n argocd rollout status "deployment/$d" --timeout=420s || true
done
"${KUBECTL[@]}" -n argocd rollout status statefulset/argocd-application-controller --timeout=420s

# Poll git every 30 seconds instead of the default three minutes, so the drift
# test does not have to wait for a full reconciliation cycle.
"${KUBECTL[@]}" -n argocd patch configmap argocd-cm --type=merge \
  -p '{"data":{"timeout.reconciliation":"30s"}}'
"${KUBECTL[@]}" -n argocd rollout restart deployment/argocd-repo-server
"${KUBECTL[@]}" -n argocd rollout status deployment/argocd-repo-server --timeout=240s
"${KUBECTL[@]}" -n argocd get pods

section "3. namespace and the database Secret"
"${KUBECTL[@]}" apply -f "$ROOT/platform/namespace.yaml"
NAMESPACE="$NAMESPACE" CONTEXT="kind-${CLUSTER_NAME}" bash "$ROOT/scripts/create-secret.sh"

section "4. hand ArgoCD the Application"
"${KUBECTL[@]}" apply -f "$ROOT/gitops/application.yaml"

# The images in values.yaml are the GHCR ones. In this job they only exist on
# the runner, so the Application gets an override. valuesObject wins over the
# valueFiles, and it lives on the cluster object, not in git.
"${KUBECTL[@]}" -n argocd patch application orderflow --type=merge -p "$(cat <<JSON
{"spec":{"source":{"helm":{"valuesObject":{"images":{
  "api":{"repository":"${IMAGE_PREFIX}/api","tag":"${IMAGE_TAG}","digest":""},
  "frontend":{"repository":"${IMAGE_PREFIX}/frontend","tag":"${IMAGE_TAG}","digest":""}}}}}}}
JSON
)"
"${KUBECTL[@]}" -n argocd annotate application orderflow argocd.argoproj.io/refresh=normal --overwrite

section "5. wait for ArgoCD to report Synced and Healthy"
STATUS=""
for i in $(seq 1 40); do
  SYNC=$("${KUBECTL[@]}" -n argocd get application orderflow -o jsonpath='{.status.sync.status}' 2>/dev/null || true)
  HEALTH=$("${KUBECTL[@]}" -n argocd get application orderflow -o jsonpath='{.status.health.status}' 2>/dev/null || true)
  echo "t+$((i*15))s sync=${SYNC:-?} health=${HEALTH:-?}"
  STATUS="${SYNC}/${HEALTH}"
  if [ "$STATUS" = "Synced/Healthy" ]; then break; fi
  sleep 15
done
"${KUBECTL[@]}" -n argocd get application orderflow -o yaml | sed -n '/status:/,$p' | head -30
[ "$STATUS" = "Synced/Healthy" ] || fail "ArgoCD never reported Synced/Healthy (last: ${STATUS})"
ok "ArgoCD synced the chart from git and reports the application Healthy"

section "6. the application ArgoCD deployed answers"
"${KUBECTL[@]}" -n "$NAMESPACE" get deploy,sts,svc
"${KUBECTL[@]}" -n "$NAMESPACE" port-forward svc/api 18081:80 >/tmp/gitops-portforward.log 2>&1 &
PF=$!
sleep 5
curl -sS --retry 10 --retry-delay 3 --retry-all-errors http://localhost:18081/healthz; echo
curl -sS --retry 10 --retry-delay 3 --retry-all-errors -X POST -H 'content-type: application/json' \
  -d '{"title":"deployed-by-argocd"}' http://localhost:18081/api/tasks; echo
kill "$PF" 2>/dev/null || true
ok "the API that ArgoCD deployed served a request"

section "7. proof: delete a resource by hand and let ArgoCD put it back"
"${KUBECTL[@]}" -n "$NAMESPACE" delete svc api
"${KUBECTL[@]}" -n "$NAMESPACE" get svc api 2>&1 || echo "service is gone"
RESTORED=no
for i in $(seq 1 20); do
  sleep 15
  if "${KUBECTL[@]}" -n "$NAMESPACE" get svc api >/dev/null 2>&1; then RESTORED=yes; echo "t+$((i*15))s: recreated"; break; fi
  echo "t+$((i*15))s: still missing"
done
"${KUBECTL[@]}" -n "$NAMESPACE" get svc
[ "$RESTORED" = "yes" ] || fail "ArgoCD did not restore the Service deleted by hand"
"${KUBECTL[@]}" -n argocd get application orderflow -o jsonpath='{.status.sync.status}{"\n"}'
ok "ArgoCD recreated a resource that was deleted by hand"

section "8. summary"
"${KUBECTL[@]}" -n argocd get applications
"${KUBECTL[@]}" -n "$NAMESPACE" get deploy,sts,svc,hpa
echo
echo "transcript written to ${LOG#"$ROOT/"}"
