#!/bin/bash
# ergo-tessera cutover: promote the lane. VM-cache reclamation (RISK-0017) is
# handled AUTOMATICALLY by the reclaim-vm-cache init container in each rank
# pod (10-serving-tp2.yaml) — this script does NOT touch node memory state.
#
# RUNTIME-ONLY desiredState changes (operator policy 2026-11-11) — the
# operator runs this by hand; Argo never applies it.
#
# Prereq: the ergo PRs merged and Argo synced (ergo MW + Deployments exist).
# Usage:  bash llm-test/conductor-workloads/workloads/ergo-tessera/cutover.sh
set -euo pipefail
NS=llm-test
POLL=5
UP_TIMEOUT=7200   # 2h: first-load kernel compile of 64x256 graphs

die() { echo "FATAL: $*" >&2; exit 1; }
log() { echo "[$(date +%H:%M:%S)] $*"; }

read_intent() {
  kubectl get managedworkload "$1" -n "$NS" -o 'jsonpath={.spec.desiredState}{"|"}{.status.effectiveIntent}'
}

log "== 1/3 preflight =="
pool_mode=$(kubectl get resourcepool dgx-spark -n "$NS" -o jsonpath='{.spec.managementMode}')
[[ "$pool_mode" == "Manage" ]] || die "dgx-spark pool managementMode=$pool_mode, not Manage"
kubectl get managedworkload ergo-tessera -n "$NS" >/dev/null 2>&1 ||
  die "ergo-tessera MW does not exist yet — merge the ergo PRs and let Argo sync first"
log "preflight OK: pool=Manage, flash=$(read_intent glm53-flash-tessera 2>/dev/null || echo absent), ergo=$(read_intent ergo-tessera)"

log "== 2/3 ergo-tessera -> Resident (prio 70, 2 sparks; ranks self-reclaim cache via init) =="
if [[ "$(read_intent ergo-tessera)" != 'Resident|Resident' ]]; then
  kubectl patch managedworkload ergo-tessera -n "$NS" --type=merge -p '{"spec":{"desiredState":"Resident"}}' ||
    die "failed to request ergo Resident"
fi
for i in $(seq 1 24); do
  [[ "$(read_intent ergo-tessera)" == 'Resident|Resident' ]] && break
  sleep "$POLL"
done
log "ergo effectiveIntent: $(kubectl get managedworkload ergo-tessera -n "$NS" -o jsonpath='{.status.effectiveIntent}')"

log "== 3/3 waiting up to $((UP_TIMEOUT/60)) min for Ready (reclaim init -> discovery -> ranks meet -> kernel compile) =="
deadline=$((SECONDS + UP_TIMEOUT))
while true; do
  mw=$(kubectl get managedworkload ergo-tessera -n "$NS" -o jsonpath='{.status.phase}')
  w=$(kubectl get deployment ergo-tessera-worker -n "$NS" -o jsonpath='{.spec.replicas},{.status.readyReplicas}' 2>/dev/null || echo '?,?')
  h=$(kubectl get deployment ergo-tessera-head -n "$NS" -o jsonpath='{.spec.replicas},{.status.readyReplicas}' 2>/dev/null || echo '?,?')
  log "phase=$mw worker=$w head=$h"
  [[ "$mw" == "Ready" ]] && { log "ergo-tessera READY"; exit 0; }
  [[ "$mw" == "Blocked" ]] && die "ergo-tessera Blocked — check MW conditions and pod logs"
  (( SECONDS >= deadline )) && die "TIMEOUT waiting for ergo readiness"
  sleep 30
done
