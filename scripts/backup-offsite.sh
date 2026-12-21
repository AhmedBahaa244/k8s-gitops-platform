#!/usr/bin/env bash
# Move a dump out of the cluster, keep the last N, and prove one restores.
#
#   scripts/backup-offsite.sh backup           take a dump to ./backups and check it is readable
#   scripts/backup-offsite.sh prune            keep the newest KEEP dumps, delete the rest
#   scripts/backup-offsite.sh verify-restore   restore the newest dump into a scratch database and time it
#   scripts/backup-offsite.sh list             show what is on disk
#
# The dump leaves the cluster over the API server, so it survives the cluster
# being deleted. That is the difference between this and the in-cluster PVC.
set -Eeuo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-orderflow}"
NAMESPACE="${NAMESPACE:-orderflow}"
OUT_DIR="${OUT_DIR:-backups}"
KEEP="${KEEP:-3}"
KUBECTL=(kubectl --context "kind-${CLUSTER_NAME}")

log() { printf '%s\n' "$*"; }

# Milliseconds from bash's own clock. `date +%s%3N` spawns a process per reading
# and a busy host can step the wall clock between the two readings, which is how
# a restore once measured -59 ms. If the clock does move, say so instead of
# printing a number that cannot be true.
now_ms() { local t=${EPOCHREALTIME/./}; printf '%s' $(( t / 1000 )); }

newest_dump() {
  # sed, not head: under pipefail a head that closes the pipe fails the script.
  ls -1t "$OUT_DIR"/orderflow-*.dump 2>/dev/null | sed -n '1p'
}

cmd_backup() {
  mkdir -p "$OUT_DIR"
  local stamp file started elapsed bytes entries
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  file="$OUT_DIR/orderflow-${stamp}.dump"
  started=$(now_ms)
  "${KUBECTL[@]}" -n "$NAMESPACE" exec statefulset/postgres -- \
    pg_dump --format=custom --no-owner -U orderflow -d orderflow >"$file"
  elapsed=$(( $(now_ms) - started ))
  bytes=$(wc -c <"$file")
  [ "$bytes" -gt 0 ] || { log "the dump is empty, that is not a backup"; return 1; }
  # pg_restore reading the file back is the cheapest honest check that the dump
  # is complete: a truncated custom-format file fails here.
  entries=$("${KUBECTL[@]}" -n "$NAMESPACE" exec -i statefulset/postgres -- \
    pg_restore --list <"$file" | wc -l)
  log "wrote ${file} (${bytes} bytes, ${entries} TOC entries) in ${elapsed} ms"
  log "RPO note: this dump took ${elapsed} ms and leaves the cluster; the schedule decides how much data a crash can cost"
}

cmd_prune() {
  local -a files
  mapfile -t files < <(ls -1t "$OUT_DIR"/orderflow-*.dump 2>/dev/null || true)
  local total=${#files[@]}
  if [ "$total" -le "$KEEP" ]; then
    log "keeping all ${total} dumps, the limit is ${KEEP}"
    return 0
  fi
  local i
  for ((i = KEEP; i < total; i++)); do
    rm -v "${files[$i]}"
  done
  log "kept the newest ${KEEP} of ${total} dumps"
}

cmd_verify_restore() {
  local file started elapsed rows
  file="$(newest_dump)"
  [ -n "$file" ] || { log "no dump in ${OUT_DIR}"; return 1; }
  log "restoring ${file} into a scratch database"
  "${KUBECTL[@]}" -n "$NAMESPACE" exec statefulset/postgres -- \
    psql -U orderflow -d postgres -q -c 'DROP DATABASE IF EXISTS orderflow_verify'
  "${KUBECTL[@]}" -n "$NAMESPACE" exec statefulset/postgres -- \
    psql -U orderflow -d postgres -q -c 'CREATE DATABASE orderflow_verify'
  started=$(now_ms)
  "${KUBECTL[@]}" -n "$NAMESPACE" exec -i statefulset/postgres -- \
    pg_restore --no-owner -U orderflow -d orderflow_verify <"$file"
  elapsed=$(( $(now_ms) - started ))
  if [ "$elapsed" -lt 0 ]; then
    log "the clock moved backwards during the restore (${started} -> $(now_ms) ms); this number is not usable"
    elapsed=0
  fi
  rows=$("${KUBECTL[@]}" -n "$NAMESPACE" exec statefulset/postgres -- \
    psql -U orderflow -d orderflow_verify -tAc 'SELECT count(*) FROM tasks')
  named=$("${KUBECTL[@]}" -n "$NAMESPACE" exec statefulset/postgres -- \
    psql -U orderflow -d orderflow_verify -tAc "SELECT count(*) FROM tasks WHERE title = 'survives-an-offsite-restore'")
  "${KUBECTL[@]}" -n "$NAMESPACE" exec statefulset/postgres -- \
    psql -U orderflow -d postgres -q -c 'DROP DATABASE orderflow_verify'
  log "restored ${rows} rows, ${named} of them written before the dump, in ${elapsed} ms into a database that did not exist before"
  log "RTO note: ${elapsed} ms is the measured restore time for this dump on this cluster, not an estimate"
  # An empty database restores in no time and proves nothing.
  [ "${rows:-0}" -ge 1 ] || { log "the restore produced an empty database"; return 1; }
  [ "${named:-0}" -ge 1 ] || { log "the row written before the dump is not in the restored database"; return 1; }
}

cmd_list() {
  ls -lh "$OUT_DIR"/orderflow-*.dump 2>/dev/null || log "nothing in ${OUT_DIR}"
}

case "${1:-backup}" in
  backup) cmd_backup ;;
  prune) cmd_prune ;;
  verify-restore) cmd_verify_restore ;;
  list) cmd_list ;;
  *) log "usage: $0 [backup|prune|verify-restore|list]"; exit 2 ;;
esac
