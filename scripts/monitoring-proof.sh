#!/usr/bin/env bash
# Proves the monitoring half: Prometheus scrapes the API, Grafana serves a
# dashboard built from those metrics, and one alert fires for a real failure and
# then resolves when the failure is fixed.
#
# Requires: docker, kind, kubectl, helm, curl, jq. Run: make monitoring-proof
set -Eeuo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-orderflow}"
NAMESPACE="${NAMESPACE:-orderflow}"
MONITORING_NS="${MONITORING_NS:-monitoring}"
IMAGE_PREFIX="${IMAGE_PREFIX:-orderflow}"
IMAGE_TAG="${IMAGE_TAG:-ci}"
KPS_VERSION="${KPS_VERSION:-96.9.1}"
OUT_DIR="${OUT_DIR:-docs/proof}"
KUBECTL=(kubectl --context "kind-${CLUSTER_NAME}")
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$ROOT/$OUT_DIR"
LOG="$ROOT/$OUT_DIR/monitoring-${STAMP}.log"
exec > >(tee -a "$LOG") 2>&1

PIDS=()
cleanup() {
  for pid in "${PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; done
}
trap cleanup EXIT

section() { printf '\n\n########## %s ##########\n' "$*"; }
ok() { printf '\n[PASS] %s\n' "$*"; }
fail() { printf '\n[FAIL] %s\n' "$*"; exit 1; }

forward() { # forward <namespace> <target> <local-port> <remote-port>
  "${KUBECTL[@]}" -n "$1" port-forward "$2" "$3:$4" >"/tmp/forward-$3.log" 2>&1 &
  PIDS+=("$!")
  for _ in $(seq 1 30); do
    if curl -s -o /dev/null "http://localhost:$3/" 2>/dev/null; then return 0; fi
    sleep 1
  done
  return 0
}

# Every helper swallows its own failures: a scrape that is not ready yet must
# not take the whole script down under `set -e`, it just means "try again".
prom_query() { # prom_query <promql> -> the raw result array
  local out=''
  out=$(curl -sG --data-urlencode "query=$1" http://localhost:19090/api/v1/query 2>/dev/null) || true
  if [ -z "$out" ]; then echo '[]'; return 0; fi
  printf '%s' "$out" | jq -c '.data.result // []' 2>/dev/null || echo '[]'
}

prom_value() { # prom_value <promql> -> first sample value, empty when there is none
  prom_query "$1" | jq -r '.[0].value[1] // empty' 2>/dev/null || true
}

prom_rule_state() { # prom_rule_state <alertname> -> inactive | pending | firing | missing
  local out=''
  out=$(curl -s http://localhost:19090/api/v1/rules 2>/dev/null) || true
  if [ -z "$out" ]; then echo 'missing'; return 0; fi
  printf '%s' "$out" \
    | jq -r --arg n "$1" '[.data.groups[].rules[] | select(.name == $n) | .state] | first // "missing"' 2>/dev/null \
    || echo 'missing'
}

section "0. environment"
date -u
kind version
kubectl version --client=true
helm version --short

section "1. the application, exactly as the other phases leave it"
CLUSTER_NAME="$CLUSTER_NAME" NAMESPACE="$NAMESPACE" IMAGE_PREFIX="$IMAGE_PREFIX" IMAGE_TAG="$IMAGE_TAG" \
  bash "$ROOT/scripts/up.sh"

section "2. install kube-prometheus-stack ${KPS_VERSION}"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
helm repo update prometheus-community >/dev/null
helm --kube-context "kind-${CLUSTER_NAME}" upgrade --install monitoring prometheus-community/kube-prometheus-stack \
  --version "$KPS_VERSION" \
  --namespace "$MONITORING_NS" --create-namespace \
  -f "$ROOT/platform/monitoring/values.yaml"
"${KUBECTL[@]}" -n "$MONITORING_NS" rollout status deployment/monitoring-kube-prometheus-operator --timeout=300s
"${KUBECTL[@]}" -n "$MONITORING_NS" rollout status deployment/monitoring-grafana --timeout=300s
"${KUBECTL[@]}" -n "$MONITORING_NS" rollout status statefulset/alertmanager-monitoring-kube-prometheus-alertmanager --timeout=420s

# Prometheus is a StatefulSet created by the operator, and its name depends on
# the release, so wait for the pod by label instead of guessing the name.
READY=no
for i in $(seq 1 60); do
  if "${KUBECTL[@]}" -n "$MONITORING_NS" get pods -l app.kubernetes.io/name=prometheus \
      -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -qx True; then
    READY=yes; echo "prometheus pod ready after $((i*5))s"; break
  fi
  sleep 5
done
[ "$READY" = "yes" ] || fail "the Prometheus pod never became ready"
"${KUBECTL[@]}" -n "$MONITORING_NS" get pods
ok "Prometheus, Alertmanager and Grafana are running"

section "3. hand over the scrape config, the rules and the dashboard"
"${KUBECTL[@]}" apply -f "$ROOT/platform/monitoring/servicemonitor.yaml"
"${KUBECTL[@]}" apply -f "$ROOT/platform/monitoring/prometheusrule.yaml"
"${KUBECTL[@]}" apply -f "$ROOT/platform/monitoring/grafana-dashboard.yaml"

forward "$MONITORING_NS" svc/monitoring-kube-prometheus-prometheus 19090 9090
for i in $(seq 1 30); do
  if curl -sf http://localhost:19090/-/ready >/dev/null 2>&1; then break; fi
  sleep 2
done
curl -sf http://localhost:19090/-/ready >/dev/null || fail "the Prometheus API did not answer"

section "4. Prometheus scrapes the API"
UP=""
for i in $(seq 1 40); do
  UP=$(prom_value 'sum(up{namespace="orderflow"})')
  echo "t+$((i*5))s scraped API pods up: ${UP:-0}"
  if [ -n "$UP" ] && [ "${UP%.*}" -ge 2 ]; then break; fi
  sleep 5
done
[ -n "$UP" ] && [ "${UP%.*}" -ge 2 ] || fail "Prometheus is not scraping both API pods (up=${UP:-0})"
curl -s http://localhost:19090/api/v1/targets | jq -r '.data.activeTargets[] | select(.labels.namespace=="orderflow") | "\(.labels.pod) \(.health)"'
SERIES=$(prom_value 'count(count by (route, status) (orderflow_http_requests_total))')
[ -n "$SERIES" ] && [ "${SERIES%.*}" -ge 1 ] || fail "the API metrics never reached Prometheus"
ok "Prometheus scrapes ${UP%%.*} API pods and holds the API's own metrics"

section "5. Grafana serves the dashboard from git"
GPASS=$("${KUBECTL[@]}" -n "$MONITORING_NS" get secret monitoring-grafana -o jsonpath='{.data.admin-password}' 2>/dev/null | base64 -d 2>/dev/null || true)
[ -n "${GPASS:-}" ] || fail "the Grafana admin password is not in the monitoring-grafana Secret"
forward "$MONITORING_NS" svc/monitoring-grafana 13000 80

# Bodies are printed on failure: guessing what Grafana answered is slower than
# reading it, and none of it is secret.
grafana() { # grafana <path> -> the response body
  curl -s -u "admin:${GPASS}" "http://localhost:13000$1" 2>/dev/null || true
}
short() { printf '%s' "$1" | cut -c1-200; }

TITLE=''
for i in $(seq 1 40); do
  BODY=$(grafana /api/dashboards/uid/orderflow)
  TITLE=$(printf '%s' "$BODY" | jq -r '.dashboard.title // empty' 2>/dev/null || true)
  if [ -n "$TITLE" ]; then break; fi
  echo "t+$((i*5))s dashboard not loaded yet: $(short "$BODY")"
  sleep 5
done
[ -n "${TITLE:-}" ] || fail "Grafana never loaded the dashboard from the ConfigMap"

DASH=$(grafana /api/dashboards/uid/orderflow)
PANELS=$(printf '%s' "$DASH" | jq -r '.dashboard.panels | length' 2>/dev/null || echo 0)
# The chart ships two datasources and the first in the list is Alertmanager, so
# pick Prometheus by type rather than by position.
SOURCES=$(grafana /api/datasources)
DS=$(printf '%s' "$SOURCES" | jq -r '[.[] | select(.type == "prometheus")][0].uid // empty' 2>/dev/null || true)
DEFAULT_TYPE=$(printf '%s' "$SOURCES" | jq -r '[.[] | select(.isDefault == true)][0].type // empty' 2>/dev/null || true)
[ -n "${DS:-}" ] || fail "Grafana has no Prometheus datasource: $(short "$SOURCES")"
# The panels carry no datasource of their own, so they follow the default one.
[ "${DEFAULT_TYPE:-}" = "prometheus" ] || fail "Grafana's default datasource is '${DEFAULT_TYPE}', the panels need Prometheus"

PROXY=$(grafana "/api/datasources/proxy/uid/${DS}/api/v1/query?query=orderflow_up" | jq -r '.data.result | length' 2>/dev/null || echo 0)
if [ "${PROXY:-0}" -lt 1 ]; then
  # The legacy proxy path is deprecated; the query endpoint is the supported one.
  PROXY=$(curl -s -u "admin:${GPASS}" -H 'content-type: application/json' -X POST \
    -d "{\"queries\":[{\"refId\":\"A\",\"datasource\":{\"type\":\"prometheus\",\"uid\":\"${DS}\"},\"expr\":\"orderflow_up\",\"instant\":true}],\"from\":\"now-5m\",\"to\":\"now\"}" \
    http://localhost:13000/api/ds/query 2>/dev/null \
    | jq -r '[.results.A.frames[]?] | length' 2>/dev/null || echo 0)
fi
echo "dashboard: ${TITLE}, panels: ${PANELS}, datasource: ${DS}, series through Grafana: ${PROXY}"
[ "${PANELS:-0}" -ge 3 ] || fail "the dashboard has ${PANELS} panels, expected at least 3"
[ "${PROXY:-0}" -ge 1 ] || fail "Grafana's Prometheus datasource returned no data"
ok "Grafana renders the dashboard and its datasource answers with live data"

section "6. break the database and watch the alert fire"
"${KUBECTL[@]}" -n "$NAMESPACE" scale statefulset postgres --replicas=0
for i in $(seq 1 30); do
  LEFT=$("${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app=postgres --no-headers 2>/dev/null | wc -l || true)
  if [ "$LEFT" -eq 0 ]; then break; fi
  sleep 2
done
echo "postgres pods left: $("${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app=postgres --no-headers 2>/dev/null | wc -l || true)"

# The write path goes straight to the database, so every POST is a 500 now.
# The port-forward targets a pod, not the Service: an unready pod is still the
# thing whose errors we want to produce.
APIPOD=$("${KUBECTL[@]}" -n "$NAMESPACE" get pods -l app=api -o jsonpath='{.items[0].metadata.name}')
echo "sending failing writes to ${APIPOD}"
forward "$NAMESPACE" "pod/${APIPOD}" 18082 8080
sleep 3
(
  end=$((SECONDS + 300))
  while [ $SECONDS -lt $end ]; do
    seq 1 20 | xargs -P 5 -I{} curl -s -o /dev/null -X POST -H 'content-type: application/json' \
      -d '{"title":"alert-test"}' http://localhost:18082/api/tasks || true
  done
) &
LOAD=$!

STATE=missing
for i in $(seq 1 40); do
  STATE=$(prom_rule_state OrderflowApiHighErrorRate)
  echo "t+$((i*5))s rule state: ${STATE}"
  if [ "$STATE" = "firing" ]; then break; fi
  sleep 5
done
[ "$STATE" = "firing" ] || fail "the alert never fired (state: ${STATE})"

forward "$MONITORING_NS" svc/monitoring-kube-prometheus-alertmanager 19093 9093
NOTIFIED=0
for i in $(seq 1 24); do
  NOTIFIED=$(curl -s http://localhost:19093/api/v2/alerts \
    | jq '[.[] | select(.labels.alertname == "OrderflowApiHighErrorRate" and .status.state == "active")] | length')
  echo "t+$((i*5))s alerts in Alertmanager: ${NOTIFIED}"
  if [ "${NOTIFIED:-0}" -ge 1 ]; then break; fi
  sleep 5
done
[ "${NOTIFIED:-0}" -ge 1 ] || fail "the alert fired in Prometheus but never reached Alertmanager"
ok "the alert fired and reached Alertmanager while the database was down"

section "7. put the database back and watch the alert resolve"
kill "$LOAD" 2>/dev/null || true
"${KUBECTL[@]}" -n "$NAMESPACE" scale statefulset postgres --replicas=1
"${KUBECTL[@]}" -n "$NAMESPACE" rollout status statefulset/postgres --timeout=300s
STATE=firing
for i in $(seq 1 48); do
  STATE=$(prom_rule_state OrderflowApiHighErrorRate)
  echo "t+$((i*5))s rule state: ${STATE}"
  if [ "$STATE" = "inactive" ]; then break; fi
  sleep 5
done
[ "$STATE" = "inactive" ] || fail "the alert did not resolve after the database came back (state: ${STATE})"
curl -s http://localhost:19090/api/v1/rules \
  | jq -r '.data.groups[].rules[] | select(.name == "OrderflowApiHighErrorRate") | "\(.name): \(.state), for \(.duration)s"'
ok "the alert resolved once the database was back"

section "8. summary"
"${KUBECTL[@]}" -n "$NAMESPACE" get deploy,sts,svc,hpa
"${KUBECTL[@]}" -n "$MONITORING_NS" get deploy,sts,svc
echo
echo "transcript written to ${LOG#"$ROOT/"}"
