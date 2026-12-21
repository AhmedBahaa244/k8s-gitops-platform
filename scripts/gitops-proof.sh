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

# The HPA needs a metrics API. Without metrics-server it reports
# ScalingActive=False/FailedGetResourceMetric, and ArgoCD reads that as Degraded.
"${KUBECTL[@]}" apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
"${KUBECTL[@]}" -n kube-system patch deployment metrics-server --type=json \
  -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
"${KUBECTL[@]}" -n kube-system rollout status deployment/metrics-server --timeout=180s
for i in $(seq 1 24); do
  if "${KUBECTL[@]}" top nodes >/dev/null 2>&1; then echo "metrics API answers after $((i*5))s"; break; fi
  sleep 5
done

section "2. install ArgoCD ${ARGO_VERSION}"
"${KUBECTL[@]}" create namespace argocd --dry-run=client -o yaml | "${KUBECTL[@]}" apply -f -
# Server-side apply: the ArgoCD CRDs are large enough that client-side apply
# fails on the last-applied-configuration annotation (262144 byte limit).
"${KUBECTL[@]}" apply --server-side --force-conflicts -n argocd \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGO_VERSION}/manifests/install.yaml"
for d in argocd-repo-server argocd-server argocd-applicationset-controller argocd-notifications-controller; do
  "${KUBECTL[@]}" -n argocd rollout status "deployment/$d" --timeout=420s || true
done
# redis is a single small pod on a public image, and the first pull sometimes
# fails on the runner. One retry, then it is a real failure.
if ! "${KUBECTL[@]}" -n argocd rollout status deployment/argocd-redis --timeout=180s; then
  echo "argocd-redis did not start, retrying the pull once"
  "${KUBECTL[@]}" -n argocd delete pod -l app.kubernetes.io/name=argocd-redis --ignore-not-found
  "${KUBECTL[@]}" -n argocd rollout status deployment/argocd-redis --timeout=240s
fi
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

# Two environment overrides, both on the cluster object and not in git:
#  - the images in values.yaml are the GHCR ones, and in this job they only
#    exist on the runner;
#  - there is no ingress controller in this throwaway cluster, so an Ingress
#    object would sit there without an address and ArgoCD would keep the whole
#    Application at Progressing. The ingress is proved end to end in proof.sh.
"${KUBECTL[@]}" -n argocd patch application orderflow --type=merge -p "$(cat <<JSON
{"spec":{"source":{"helm":{"valuesObject":{
  "images":{
    "api":{"repository":"${IMAGE_PREFIX}/api","tag":"${IMAGE_TAG}","digest":""},
    "frontend":{"repository":"${IMAGE_PREFIX}/frontend","tag":"${IMAGE_TAG}","digest":""}},
  "ingress":{"enabled":false}}}}}}
JSON
)"
"${KUBECTL[@]}" -n argocd annotate application orderflow argocd.argoproj.io/refresh=normal --overwrite

section "5. wait for ArgoCD to report Synced and Healthy"
# The backup volume has to bind before the Application can be Healthy. The kind
# StorageClass binds on first use, so a claim with nothing mounting it stays
# Pending, and ArgoCD reads Pending as Progressing for as long as you wait. One
# backup Job binds the volume, and it also shows the CronJob's pod spec runs
# under what ArgoCD deployed.
# ArgoCD needs a few reconciliation cycles before the CronJob exists, and the
# wait has to survive the misses instead of exiting on the first one.
for i in $(seq 1 48); do
  if "${KUBECTL[@]}" -n "$NAMESPACE" get cronjob db-backup >/dev/null 2>&1; then break; fi
  sleep 5
done
"${KUBECTL[@]}" -n "$NAMESPACE" get cronjob db-backup >/dev/null 2>&1 \
  || fail "ArgoCD never created the db-backup CronJob"
"${KUBECTL[@]}" -n "$NAMESPACE" create job --from=cronjob/db-backup bind-backups
"${KUBECTL[@]}" -n "$NAMESPACE" wait --for=condition=complete job/bind-backups --timeout=240s
"${KUBECTL[@]}" -n "$NAMESPACE" get pvc

STATUS=""
for i in $(seq 1 40); do
  SYNC=$("${KUBECTL[@]}" -n argocd get application orderflow -o jsonpath='{.status.sync.status}' 2>/dev/null || true)
  HEALTH=$("${KUBECTL[@]}" -n argocd get application orderflow -o jsonpath='{.status.health.status}' 2>/dev/null || true)
  echo "t+$((i*15))s sync=${SYNC:-?} health=${HEALTH:-?}"
  STATUS="${SYNC}/${HEALTH}"
  if [ "$STATUS" = "Synced/Healthy" ]; then break; fi
  sleep 15
done
# No `| head` here: under pipefail, head closing the pipe makes the producer
# fail the whole script, which is exactly what happened the first time the
# Application finally went Healthy.
"${KUBECTL[@]}" -n argocd get application orderflow -o json \
  | jq '{sync: .status.sync.status, health: .status.health, resources: [.status.resources[] | {kind, name, health: .health.status}]}'
if [ "$STATUS" != "Synced/Healthy" ]; then
  "${KUBECTL[@]}" -n argocd get application orderflow -o json \
    | jq -c '.status.resources[] | select(.health.status != "Healthy")' || true
  fail "ArgoCD never reported Synced/Healthy (last: ${STATUS})"
fi
ok "ArgoCD synced the chart from git and reports the application Healthy"

# Healthy is only worth something if the HPA behind it has real numbers.
for i in $(seq 1 24); do
  TARGETS=$("${KUBECTL[@]}" -n "$NAMESPACE" get hpa api -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null || true)
  if [ -n "$TARGETS" ]; then break; fi
  sleep 5
done
"${KUBECTL[@]}" -n "$NAMESPACE" get hpa
[ -n "${TARGETS:-}" ] || fail "the HPA has no CPU numbers, metrics-server is not feeding it"
ok "the HPA reads CPU at ${TARGETS}% of target, so the metrics API works"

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
