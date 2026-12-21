#!/usr/bin/env bash
# Creates (or rotates) the database Secret.
#
# The Secret is deliberately not in git. A password in a manifest is a password
# in the repository, in every fork, and in the history. This script generates a
# random one and applies it with kubectl, so the cluster holds the only copy.
#
#   ./scripts/create-secret.sh                 # new random password
#   POSTGRES_PASSWORD=... ./scripts/create-secret.sh   # bring your own
set -Eeuo pipefail

NAMESPACE="${NAMESPACE:-orderflow}"
CONTEXT="${CONTEXT:-kind-${CLUSTER_NAME:-orderflow}}"

if [ -z "${POSTGRES_PASSWORD:-}" ]; then
  POSTGRES_PASSWORD="$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)"
fi

kubectl --context "$CONTEXT" -n "$NAMESPACE" create secret generic db-credentials \
  --from-literal=POSTGRES_PASSWORD="$POSTGRES_PASSWORD" \
  --from-literal=DATABASE_URL="postgres://orderflow:${POSTGRES_PASSWORD}@postgres:5432/orderflow?sslmode=disable" \
  --from-literal=REDIS_URL="redis://redis:6379" \
  --dry-run=client -o yaml \
  | kubectl --context "$CONTEXT" apply -f -

echo "secret db-credentials applied in namespace ${NAMESPACE} (password not printed)"
