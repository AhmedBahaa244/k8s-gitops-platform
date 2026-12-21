#!/usr/bin/env bash
set -Eeuo pipefail
CLUSTER_NAME="${CLUSTER_NAME:-orderflow}"
kind delete cluster --name "$CLUSTER_NAME"
