#!/usr/bin/env bash
# The proof run. Every claim in the README comes from this transcript, and every
# check asserts its result: if something did not happen the script exits non-zero.
#
# Requires: docker, kind, kubectl, helm is NOT needed. Run: make proof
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

# The namespace enforces Pod Security restricted, so a plain `kubectl run` is
# rejected at admission. This creates a throwaway busybox pod that satisfies it.
run_busybox() {
  local name="$1" cmd="$2" overrides
  overrides=$(jq -nc --arg name "$name" --arg cmd "$cmd" '{
    spec: {
      securityContext: {runAsNonRoot: true, runAsUser: 10001, runAsGroup: 10001, seccompProfile: {type: "RuntimeDefault"}},
      containers: [{
        name: $name, image: "busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662", command: ["sh", "-c"], args: [$cmd],
        securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      }]
    }}')
  "${KUBECTL[@]}" -n "$NAMESPACE" run "$name" --image=busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 --restart=Never --overrides="$overrides"
}

section "0. environment"
date -u
kind version
kubectl version --client=true
docker version --format '{{.Server.Version}}'

section "1. build the images"
docker build -t "${IMAGE_PREFIX}/api:${IMAGE_TAG}" "$ROOT/app/api"
docker build -t "${IMAGE_PREFIX}/frontend:${IMAGE_TAG}" "$ROOT/app/frontend"

section "2. create the three-node kind cluster"
if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  kind create cluster --config "$ROOT/platform/kind-config.yaml" --name "$CLUSTER_NAME"
fi
"${KUBECTL[@]}" get nodes -o wide
kind load docker-image "${IMAGE_PREFIX}/api:${IMAGE_TAG}" --name "$CLUSTER_NAME"
kind load docker-image "${IMAGE_PREFIX}/frontend:${IMAGE_TAG}" --name "$CLUSTER_NAME"

section "3. cluster add-ons: metrics-server and ingress-nginx"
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

# The kind port mapping (host 80 -> node 80) does not answer in every
# environment, so the tests go through a port-forward to the controller Service
# instead: same controller, same Ingress object, one less moving part.
"${KUBECTL[@]}" -n ingress-nginx port-forward svc/ingress-nginx-controller 18080:80 >/tmp/ingress-portforward.log 2>&1 &
INGRESS_PF=$!
trap 'kill "$INGRESS_PF" 2>/dev/null || true' EXIT
INGRESS=http://localhost:18080
for i in $(seq 1 30); do
  code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: orderflow.local' "${INGRESS}/" || true)
  echo "ingress probe ${i}: ${code:-none}"
  if [ -n "${code:-}" ] && [ "$code" != "000" ]; then break; fi
  sleep 3
done
[ "${code:-000}" != "000" ] || fail "the ingress controller never answered through the port-forward"
echo "controller pod is on node: $("${KUBECTL[@]}" -n ingress-nginx get pods -l app.kubernetes.io/component=controller -o jsonpath='{.items[0].spec.nodeName}')"

section "4. apply the manifests"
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
  --set images.frontend.digest=

# No --wait: it would also wait for the backup PVC to bind, and that only
# happens when something mounts it. The rollout status checks below wait for the
# things that actually have to be ready.
for d in api frontend redis; do
  "${KUBECTL[@]}" -n "$NAMESPACE" rollout status "deploy/$d" --timeout=300s
done
"${KUBECTL[@]}" -n "$NAMESPACE" rollout status statefulset/postgres --timeout=300s
"${KUBECTL[@]}" -n "$NAMESPACE" get all
"${KUBECTL[@]}" -n "$NAMESPACE" get pvc,hpa,pdb,networkpolicy,role,rolebinding,serviceaccount,cronjob

section "5. smoke test through the ingress"
# Wait until the API answers through the ingress before testing it: the
# endpoints take a moment to propagate after the pods become Ready, and nginx
# answers 503 while it has none.
for i in $(seq 1 30); do
  code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: orderflow.local' ${INGRESS}/api/tasks || true)
  echo "api probe ${i}: ${code:-none}"
  if [ "${code:-}" = "200" ]; then break; fi
  sleep 2
done
[ "${code:-}" = "200" ] || fail "the API never answered through the ingress"

curl -sS --retry 10 --retry-delay 3 --retry-all-errors -H 'Host: orderflow.local' ${INGRESS}/healthz; echo
curl -sS --retry 10 --retry-delay 3 --retry-all-errors -H 'Host: orderflow.local' ${INGRESS}/ | grep -o '<title>.*</title>'
for t in first-task second-task third-task; do
  curl -sS -X POST -H 'Host: orderflow.local' -H 'content-type: application/json' \
    -d "{\"title\":\"${t}\"}" ${INGRESS}/api/tasks; echo
done
echo "--- first read (database) ---"
curl -sS -H 'Host: orderflow.local' ${INGRESS}/api/tasks | jq -r '.source, (.tasks | length)'
echo "--- second read (redis cache) ---"
curl -sS -H 'Host: orderflow.local' ${INGRESS}/api/tasks | jq -r '.source, (.tasks | length)'
curl -sS -H 'Host: orderflow.local' ${INGRESS}/api/tasks | jq -e '.source == "cache"' >/dev/null \
  || fail "the second read did not come from the redis cache"
ok "the frontend served, the API wrote to Postgres and the second read came from Redis"

section "6. proof: a pod is killed and traffic does not notice"
VICTIM=$("${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app=api -o jsonpath='{.items[0].metadata.name}')
echo "victim pod: $VICTIM"
RESULT_FILE=$(mktemp)
( okc=0; failed=0
  for i in $(seq 1 60); do
    code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: orderflow.local' ${INGRESS}/healthz || echo 000)
    if [ "$code" = "200" ]; then okc=$((okc+1)); else failed=$((failed+1)); fi
    sleep 1
  done
  echo "requests during replacement: ok=${okc} failed=${failed}" | tee "$RESULT_FILE" ) &
CURLPID=$!
"${KUBECTL[@]}" -n "$NAMESPACE" delete pod "$VICTIM" --wait=false

# Poll for two Ready pods instead of `kubectl wait` with a label selector:
# the selector also catches pods from the old ReplicaSet that are being deleted,
# and wait fails with NotFound when one of them disappears mid-watch.
for i in $(seq 1 90); do
  READY=$("${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app=api -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -c '^True$' || true)
  echo "ready api pods: ${READY:-0}"
  if [ "${READY:-0}" -ge 2 ]; then break; fi
  sleep 2
done
wait $CURLPID
"${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app=api -o wide
grep -qE 'failed=[1-9]' "$RESULT_FILE" && fail "the API dropped requests while a replica was replaced"
ok "the replacement pod became Ready and the API answered every request during the swap"

section "7. proof: the database keeps its data when its pod is replaced"
BEFORE=$("${KUBECTL[@]}" -n "$NAMESPACE" exec statefulset/postgres -- psql -U orderflow -d orderflow -tAc 'SELECT count(*) FROM tasks')
echo "tasks before: $BEFORE"
PGPOD=$("${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app=postgres -o jsonpath='{.items[0].metadata.name}')
"${KUBECTL[@]}" -n "$NAMESPACE" delete pod "$PGPOD"
"${KUBECTL[@]}" -n "$NAMESPACE" rollout status statefulset/postgres --timeout=300s
for i in $(seq 1 40); do if curl -sf -H 'Host: orderflow.local' ${INGRESS}/api/readyz >/dev/null; then break; fi; sleep 3; done
AFTER=$("${KUBECTL[@]}" -n "$NAMESPACE" exec statefulset/postgres -- psql -U orderflow -d orderflow -tAc 'SELECT count(*) FROM tasks')
echo "tasks after:  $AFTER"
"${KUBECTL[@]}" -n "$NAMESPACE" get pvc
[ "$BEFORE" = "$AFTER" ] || fail "task rows did not survive the database pod being replaced"
ok "the StatefulSet pod came back on the same PVC with all ${AFTER} tasks still there"

section "8. proof: NetworkPolicy lets the API in and keeps the database closed"
# A pod in the default namespace, not `kubectl run -i`: the interactive attach
# dropped the first line of output, which is exactly the line being asserted.
cat <<'YAML' | "${KUBECTL[@]}" apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: netpol-test
  namespace: default
spec:
  restartPolicy: Never
  containers:
    - name: test
      image: busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
      command: ["sh", "-c"]
      args:
        - |
          if nc -w 3 api.orderflow.svc.cluster.local 80 < /dev/null; then echo "api: ALLOWED"; else echo "api: BLOCKED"; fi
          if nc -w 3 postgres.orderflow.svc.cluster.local 5432 < /dev/null; then echo "postgres: ALLOWED"; else echo "postgres: BLOCKED"; fi
YAML
"${KUBECTL[@]}" -n default wait --for=jsonpath='{.status.phase}'=Succeeded pod/netpol-test --timeout=120s
"${KUBECTL[@]}" -n default logs netpol-test | tee /tmp/netpol.out
"${KUBECTL[@]}" -n default delete pod netpol-test --ignore-not-found
grep -q 'api: ALLOWED' /tmp/netpol.out || fail "the API was not reachable from another namespace"
grep -q 'postgres: BLOCKED' /tmp/netpol.out || fail "the database was reachable from another namespace"
ok "same pod, same moment: the API accepted the connection and PostgreSQL refused it"

section "9. proof: the HPA scales the API under CPU load"
"${KUBECTL[@]}" -n "$NAMESPACE" get hpa
run_busybox loadgen 'for i in 1 2 3 4; do (while true; do wget -q -O /dev/null "http://api/api/fib?n=32"; done) & done; wait'
for i in $(seq 1 20); do
  sleep 15
  REPLICAS=$("${KUBECTL[@]}" -n "$NAMESPACE" get deploy api -o jsonpath='{.status.readyReplicas}')
  echo "t+$((i*15))s ready replicas: ${REPLICAS:-0}"
  "${KUBECTL[@]}" -n "$NAMESPACE" get hpa api --no-headers
  if [ "${REPLICAS:-0}" -ge 4 ]; then break; fi
done
"${KUBECTL[@]}" -n "$NAMESPACE" describe hpa api | tail -15
"${KUBECTL[@]}" -n "$NAMESPACE" delete pod loadgen --ignore-not-found
SCALED=$("${KUBECTL[@]}" -n "$NAMESPACE" get deploy api -o jsonpath='{.status.readyReplicas}')
[ "${SCALED:-0}" -ge 4 ] || fail "the HPA did not scale the API past ${SCALED:-0} replicas"
ok "the HPA scaled the API deployment to ${SCALED} replicas"

section "10. proof: a broken image is caught and rolled back"
"${KUBECTL[@]}" -n "$NAMESPACE" set image deploy/api api="${IMAGE_PREFIX}/api:does-not-exist"
sleep 25
"${KUBECTL[@]}" -n "$NAMESPACE" rollout status deploy/api --timeout=30s || echo "rollout is stuck, as expected"
"${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app=api -o wide
"${KUBECTL[@]}" -n "$NAMESPACE" rollout undo deploy/api
"${KUBECTL[@]}" -n "$NAMESPACE" rollout status deploy/api --timeout=240s
CODE=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: orderflow.local' ${INGRESS}/healthz)
echo "post-rollback /healthz: $CODE"
[ "$CODE" = "200" ] || fail "the API is not healthy after the rollback"
ok "the bad image stalled the rollout, the rollback restored the previous version and the API is healthy"

section "11. proof: RBAC - the janitor may delete pods and nothing else"
run_busybox finished-pod 'true'
"${KUBECTL[@]}" -n "$NAMESPACE" wait --for=jsonpath='{.status.phase}'=Succeeded pod/finished-pod --timeout=120s
"${KUBECTL[@]}" -n "$NAMESPACE" create job janitor-manual --from=cronjob/janitor
"${KUBECTL[@]}" -n "$NAMESPACE" wait --for=condition=complete job/janitor-manual --timeout=180s
"${KUBECTL[@]}" -n "$NAMESPACE" logs job/janitor-manual
"${KUBECTL[@]}" -n "$NAMESPACE" get pods
"${KUBECTL[@]}" -n "$NAMESPACE" get pod finished-pod >/dev/null 2>&1 && fail "the janitor did not delete the finished pod"
JAN="system:serviceaccount:${NAMESPACE}:janitor"
APP="system:serviceaccount:${NAMESPACE}:api"
# kubectl auth can-i exits 1 when the answer is no, so the answer is captured
# first; piping it would trip pipefail and fail on the correct answer.
can_i() {
  local verb="$1" resource="$2" who="$3"
  "${KUBECTL[@]}" auth can-i "$verb" "$resource" --as="$who" -n "$NAMESPACE" 2>/dev/null || true
}
echo "janitor delete pods:        $(can_i delete pods "$JAN")"
echo "janitor delete deployments: $(can_i delete deployments "$JAN")"
echo "janitor get secrets:        $(can_i get secrets "$JAN")"
echo "api list pods:              $(can_i list pods "$APP")"
[ "$(can_i delete pods "$JAN")" = "yes" ] || fail "the janitor cannot delete pods"
[ "$(can_i delete deployments "$JAN")" = "no" ] || fail "the janitor can delete deployments, the Role is too wide"
[ "$(can_i get secrets "$JAN")" = "no" ] || fail "the janitor can read secrets"
[ "$(can_i list pods "$APP")" = "no" ] || fail "the API service account has permissions it does not need"
ok "the janitor deleted a finished pod and is denied deployments and secrets; the API identity has no permissions"

section "12. proof: backup and restore actually restore"
curl -sS -X POST -H 'Host: orderflow.local' -H 'content-type: application/json' \
  -d '{"title":"survives-a-restore"}' ${INGRESS}/api/tasks; echo
"${KUBECTL[@]}" -n "$NAMESPACE" delete job backup-manual --ignore-not-found
"${KUBECTL[@]}" -n "$NAMESPACE" create job backup-manual --from=cronjob/db-backup
"${KUBECTL[@]}" -n "$NAMESPACE" wait --for=condition=complete job/backup-manual --timeout=300s
"${KUBECTL[@]}" -n "$NAMESPACE" logs job/backup-manual
echo "--- wiping the table to prove the restore is what brings the rows back ---"
"${KUBECTL[@]}" -n "$NAMESPACE" exec statefulset/postgres -- psql -U orderflow -d orderflow -c 'TRUNCATE tasks RESTART IDENTITY'
"${KUBECTL[@]}" -n "$NAMESPACE" exec statefulset/postgres -- psql -U orderflow -d orderflow -tAc 'SELECT count(*) FROM tasks'
# The restore Job is not installed with the chart, so render just that one file
# and apply it. Nothing that is already running can restore anything by accident.
helm template orderflow "$ROOT/chart/orderflow" --namespace "$NAMESPACE" \
  -f "$ROOT/chart/orderflow/values-kind.yaml" --set restore.enabled=true \
  --show-only templates/restore-job.yaml | "${KUBECTL[@]}" -n "$NAMESPACE" apply -f -
"${KUBECTL[@]}" -n "$NAMESPACE" wait --for=condition=complete job/db-restore --timeout=300s
"${KUBECTL[@]}" -n "$NAMESPACE" logs job/db-restore
RESTORED=$("${KUBECTL[@]}" -n "$NAMESPACE" exec statefulset/postgres -- psql -U orderflow -d orderflow -tAc "SELECT count(*) FROM tasks WHERE title='survives-a-restore'")
echo "rows named survives-a-restore after restore: $RESTORED"
[ "${RESTORED:-0}" -ge 1 ] || fail "the restore did not bring the rows back"
ok "the CronJob wrote a dump, the table was wiped, and the restore Job brought the rows back"

section "13. proof: the quota and the limit range are enforced"
"${KUBECTL[@]}" -n "$NAMESPACE" get resourcequota,limitrange
run_busybox defaults-check 'sleep 20'
sleep 4
DEFAULTS=$("${KUBECTL[@]}" -n "$NAMESPACE" get pod defaults-check -o jsonpath='{.spec.containers[0].resources.requests.cpu}/{.spec.containers[0].resources.limits.cpu}')
echo "resources on a pod that asked for none: ${DEFAULTS}"
"${KUBECTL[@]}" -n "$NAMESPACE" delete pod defaults-check --ignore-not-found
[ "$DEFAULTS" = "100m/300m" ] || fail "the LimitRange did not fill in the defaults (got ${DEFAULTS})"

echo "--- a pod above the LimitRange max must be refused ---"
if cat <<'YAML' | "${KUBECTL[@]}" apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: too-big
  namespace: orderflow
spec:
  containers:
    - name: too-big
      image: busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
      command: ["sleep", "10"]
      resources:
        limits:
          cpu: "2"
          memory: 256Mi
YAML
then
  "${KUBECTL[@]}" -n "$NAMESPACE" delete pod too-big --ignore-not-found
  fail "a pod above the LimitRange max was admitted"
fi
ok "the LimitRange filled in 100m/300m for a pod that asked for nothing, and a 2 CPU pod was refused"

section "14. summary"
"${KUBECTL[@]}" -n "$NAMESPACE" get deploy,sts,svc,ingress,hpa,pdb,cronjob -o wide
"${KUBECTL[@]}" -n "$NAMESPACE" top pods || true
"${KUBECTL[@]}" -n "$NAMESPACE" get events --sort-by=.lastTimestamp | tail -12
echo
echo "transcript written to ${LOG#"$ROOT/"}"
