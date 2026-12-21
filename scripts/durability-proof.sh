#!/usr/bin/env bash
# Proves the durability half: TLS certificates issued inside the cluster by
# cert-manager, and a backup that leaves the cluster, keeps a retention window
# and restores into a database that did not exist before.
#
# Requires: docker, kind, kubectl, helm. Run: make durability-proof
set -Eeuo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-orderflow}"
NAMESPACE="${NAMESPACE:-orderflow}"
IMAGE_PREFIX="${IMAGE_PREFIX:-orderflow}"
IMAGE_TAG="${IMAGE_TAG:-ci}"
CM_VERSION="${CM_VERSION:-v1.22.0}"
HOST_NAME="${HOST_NAME:-orderflow.local}"
OUT_DIR="${OUT_DIR:-docs/proof}"
KUBECTL=(kubectl --context "kind-${CLUSTER_NAME}")
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$ROOT/$OUT_DIR"
LOG="$ROOT/$OUT_DIR/durability-${STAMP}.log"
exec > >(tee -a "$LOG") 2>&1

PIDS=()
cleanup() { for pid in "${PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; done; }
trap cleanup EXIT

section() { printf '\n\n########## %s ##########\n' "$*"; }
ok() { printf '\n[PASS] %s\n' "$*"; }
fail() { printf '\n[FAIL] %s\n' "$*"; exit 1; }

section "0. environment"
date -u
kind version
kubectl version --client=true
helm version --short

section "1. the application, exactly as the other phases leave it"
CLUSTER_NAME="$CLUSTER_NAME" NAMESPACE="$NAMESPACE" IMAGE_PREFIX="$IMAGE_PREFIX" IMAGE_TAG="$IMAGE_TAG" \
  bash "$ROOT/scripts/up.sh"

section "2. install cert-manager ${CM_VERSION}"
helm repo add jetstack https://charts.jetstack.io >/dev/null
helm repo update jetstack >/dev/null
helm --kube-context "kind-${CLUSTER_NAME}" upgrade --install cert-manager jetstack/cert-manager \
  --version "$CM_VERSION" --namespace cert-manager --create-namespace \
  -f "$ROOT/platform/cert-manager/values.yaml"
for d in cert-manager cert-manager-webhook cert-manager-cainjector; do
  "${KUBECTL[@]}" -n cert-manager rollout status "deployment/$d" --timeout=300s
done
"${KUBECTL[@]}" -n cert-manager get pods
ok "cert-manager is running"

section "3. hand cert-manager the issuer and ask the ingress for a certificate"
"${KUBECTL[@]}" apply -f "$ROOT/platform/cert-manager/issuer.yaml"
for i in $(seq 1 30); do
  if "${KUBECTL[@]}" get clusterissuer orderflow-selfsigned -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -qx True; then
    echo "issuer ready after $((i*4))s"; break
  fi
  sleep 4
done
"${KUBECTL[@]}" get clusterissuer orderflow-selfsigned -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' \
  | grep -qx True || fail "the ClusterIssuer never became Ready"

# The only change to the release: turn TLS on for the ingress. cert-manager does
# the rest, because the Ingress carries the cluster-issuer annotation.
CLUSTER_NAME="$CLUSTER_NAME" NAMESPACE="$NAMESPACE" IMAGE_PREFIX="$IMAGE_PREFIX" IMAGE_TAG="$IMAGE_TAG" \
  bash "$ROOT/scripts/up.sh" \
  --set ingress.tls.enabled=true \
  --set ingress.tls.clusterIssuer=orderflow-selfsigned

READY=no
for i in $(seq 1 45); do
  STATE=$("${KUBECTL[@]}" -n "$NAMESPACE" get certificate orderflow-tls -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  echo "t+$((i*4))s certificate ready: ${STATE:-missing}"
  if [ "$STATE" = "True" ]; then READY=yes; break; fi
  sleep 4
done
[ "$READY" = "yes" ] || fail "cert-manager never issued the certificate"
"${KUBECTL[@]}" -n "$NAMESPACE" get certificate,secret | sed -n '1,6p'
"${KUBECTL[@]}" -n "$NAMESPACE" get secret orderflow-tls \
  -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -subject -issuer -dates -ext subjectAltName
ok "cert-manager issued the certificate from a ClusterIssuer and wrote it to the ingress Secret"

section "4. the ingress serves HTTPS with that certificate"
"${KUBECTL[@]}" -n ingress-nginx port-forward svc/ingress-nginx-controller 18443:443 >/tmp/tls-portforward.log 2>&1 &
PIDS+=("$!")
"${KUBECTL[@]}" -n ingress-nginx port-forward svc/ingress-nginx-controller 18080:80 >/tmp/http-portforward.log 2>&1 &
PIDS+=("$!")
for i in $(seq 1 30); do
  if curl -sk --max-time 2 "https://localhost:18443/" >/dev/null 2>&1; then break; fi
  sleep 2
done
"${KUBECTL[@]}" -n "$NAMESPACE" get secret orderflow-tls -o jsonpath='{.data.ca\.crt}' | base64 -d >/tmp/orderflow-ca.crt
[ -s /tmp/orderflow-ca.crt ] || fail "the issued Secret has no ca.crt to validate against"

# --cacert is the assertion: curl checks the chain and the hostname, so this
# only passes if the certificate the ingress serves is the one cert-manager made.
TLS_HEALTH=$(curl -sS --cacert /tmp/orderflow-ca.crt --resolve "${HOST_NAME}:18443:127.0.0.1" \
  "https://${HOST_NAME}:18443/healthz")
echo "frontend over HTTPS: ${TLS_HEALTH}"
TLS_TASKS=$(curl -sS --cacert /tmp/orderflow-ca.crt --resolve "${HOST_NAME}:18443:127.0.0.1" \
  "https://${HOST_NAME}:18443/api/tasks")
echo "API over HTTPS: $(printf '%s' "$TLS_TASKS" | cut -c1-160)"
printf '%s' "$TLS_TASKS" | grep -q '"tasks"' || fail "the API over HTTPS did not answer with the task list"

# Plain HTTP is now a redirect, not a 200: ingress-nginx enforces the redirect as
# soon as the Ingress carries a TLS section. That is the behaviour we want, so
# assert the redirect and where it points.
PLAIN=000
for i in $(seq 1 20); do
  PLAIN=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: ${HOST_NAME}" http://localhost:18080/healthz 2>/dev/null || true)
  if [ "$PLAIN" != "000" ]; then break; fi
  sleep 2
done
LOCATION=$(curl -sS -o /dev/null -D - --max-time 5 -H "Host: ${HOST_NAME}" http://localhost:18080/healthz 2>/dev/null \
  | tr -d '\r' | sed -n 's/^[Ll]ocation: //p' | sed -n '1p')
echo "plain HTTP on the same ingress: ${PLAIN} -> ${LOCATION}"
case "$PLAIN" in
  301 | 302 | 307 | 308) ;;
  *) fail "plain HTTP answered ${PLAIN} instead of redirecting to HTTPS" ;;
esac
printf '%s' "$LOCATION" | grep -q '^https://' || fail "the redirect does not point at HTTPS: ${LOCATION}"
ok "HTTPS validates against the CA cert-manager issued, and plain HTTP redirects to it"

section "5. the backup leaves the cluster, and retention keeps a window"
BACKUP_DIR="$ROOT/$OUT_DIR/backups"
rm -rf "$BACKUP_DIR"
mkdir -p "$BACKUP_DIR"

# A restore of an empty database proves nothing, so write a row through the
# public HTTPS entry point first and look for it after the restore.
TASK=$(curl -sS --cacert /tmp/orderflow-ca.crt --resolve "${HOST_NAME}:18443:127.0.0.1" \
  -X POST -H 'content-type: application/json' -d '{"title":"survives-an-offsite-restore"}' \
  "https://${HOST_NAME}:18443/api/tasks")
echo "row written before the backup: ${TASK}"
printf '%s' "$TASK" | grep -q 'survives-an-offsite-restore' || fail "could not write the row that has to survive the restore"
for n in 1 2 3 4; do
  OUT_DIR="$BACKUP_DIR" CLUSTER_NAME="$CLUSTER_NAME" NAMESPACE="$NAMESPACE" \
    bash "$ROOT/scripts/backup-offsite.sh" backup
  sleep 1
done
echo "--- dumps on disk before pruning ---"
ls -1 "$BACKUP_DIR"
OUT_DIR="$BACKUP_DIR" KEEP=3 bash "$ROOT/scripts/backup-offsite.sh" prune
echo "--- dumps on disk after pruning to 3 ---"
ls -1 "$BACKUP_DIR"
COUNT=$(ls -1 "$BACKUP_DIR"/orderflow-*.dump | wc -l)
[ "$COUNT" -eq 3 ] || fail "retention kept ${COUNT} dumps, expected 3"
ok "four dumps left the cluster and retention kept the newest three"

section "6. a dump restores into a database that did not exist"
OUT_DIR="$BACKUP_DIR" CLUSTER_NAME="$CLUSTER_NAME" NAMESPACE="$NAMESPACE" \
  bash "$ROOT/scripts/backup-offsite.sh" verify-restore
ok "the off-cluster dump restored into a scratch database, with the time it took printed above"

section "7. summary"
"${KUBECTL[@]}" -n "$NAMESPACE" get certificate,ingress
"${KUBECTL[@]}" -n cert-manager get pods
ls -lh "$BACKUP_DIR"
echo
echo "transcript written to ${LOG#"$ROOT/"}"
