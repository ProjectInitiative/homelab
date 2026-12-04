#!/bin/bash
# ergo-tessera TP=4 cutover: demote 1104 (frees the ring), promote ergo.
# VM-cache reclamation (RISK-0017) is handled AUTOMATICALLY by the
# reclaim-vm-cache init container in every rank pod (10-serving-tp4.yaml);
# this script does NOT touch node memory state.
#
# RUNTIME-ONLY desiredState changes (operator policy 2026-11-11) — the
# operator runs this by hand; Argo never applies it.
#
# This is a FULL-RING takeover: ergo demands 4 slots and 1104 needs 2, so
# 1104 must go Standby first, drain completely (zero pods on octant +
# astrolabe), and only then can ergo admit. Downtime for 1104 is the
# whole ergo startup window (kernel compile of 64x256 graphs, up to 90m
# first load; warm starts are minutes).
#
# Prereq: the ergo PRs merged and Argo synced (4 ergo Deployments + MW).
# Usage:  bash llm-test/conductor-workloads/workloads/ergo-tessera/cutover.sh
set -euo pipefail
NS=llm-test
POLL=5
DOWN_TIMEOUT=600
UP_TIMEOUT=10800   # 3h: first-load kernel compile of 64x256 graphs on 4 ranks

die() { echo "FATAL: $*" >&2; exit 1; }
log() { echo "[$(date +%H:%M:%S)] $*"; }

read_intent() {
  kubectl get managedworkload "$1" -n "$NS" -o 'jsonpath={.spec.desiredState}{"|"}{.status.effectiveIntent}'
}

wait_zero_pods() {
  local sel=$1 deadline=$((SECONDS + DOWN_TIMEOUT)) n
  while true; do
    n=$(kubectl get pods -n "$NS" -l "$sel" --no-headers 2>/dev/null | wc -l)
    [[ "$n" -eq 0 ]] && return 0
    (( SECONDS >= deadline )) && return 1
    sleep "$POLL"
  done
}

log "== 1/4 preflight =="
pool_mode=$(kubectl get resourcepool dgx-spark -n "$NS" -o jsonpath='{.spec.managementMode}')
[[ "$pool_mode" == "Manage" ]] || die "dgx-spark pool managementMode=$pool_mode, not Manage"
for d in ergo-tessera-head ergo-tessera-worker-a ergo-tessera-worker-b ergo-tessera-worker-c; do
  kubectl get deployment "$d" -n "$NS" >/dev/null 2>&1 || die "$d missing — merge the ergo PRs and let Argo sync first"
done
kubectl get managedworkload glm53-flash-1104 -n "$NS" >/dev/null 2>&1 || die "glm53-flash-1104 MW missing"
log "preflight OK: pool=Manage, all 4 ergo Deployments present, 1104 present"

log "== 2/4 glm53-flash-1104 -> Standby (frees 2 of 4 slots) =="
if [[ "$(read_intent glm53-flash-1104)" != 'Standby|Standby' ]]; then
  kubectl patch managedworkload glm53-flash-1104 -n "$NS" --type=merge -p '{"spec":{"desiredState":"Standby"}}' ||
    die "failed to request 1104 Standby"
fi
for i in $(seq 1 24); do
  [[ "$(read_intent glm53-flash-1104)" == 'Standby|Standby' ]] && break
  sleep "$POLL"
done
log "1104 intent: $(read_intent glm53-flash-1104); waiting for zero pods on octant/astrolabe"
wait_zero_pods 'app=glm53-flash-1104-head' || die "1104 head pods never drained"
wait_zero_pods 'app=glm53-flash-1104-worker' || die "1104 worker pods never drained"
log "1104 drained; the ring is free"
# ergo-tessera (prio 70, 4 sparks) and glm53-flash-1104-b (prio 80, Standby,
# 2 sparks) both fit the freed capacity; if 1104-b is ever made Resident it
# would take 2 of the 4 slots and strand ergo — the effectiveIntent read in
# step 3 makes that visible instead of guessing.

log "== 3/4 ergo-tessera -> Resident (4 sparks, free placement, anti-affinity = one rank per node) =="
if [[ "$(read_intent ergo-tessera)" != 'Resident|Resident' ]]; then
  kubectl patch managedworkload ergo-tessera -n "$NS" --type=merge -p '{"spec":{"desiredState":"Resident"}}' ||
    die "failed to request ergo Resident"
fi
for i in $(seq 1 24); do
  [[ "$(read_intent ergo-tessera)" == 'Resident|Resident' ]] && break
  sleep "$POLL"
done
ei=$(kubectl get managedworkload ergo-tessera -n "$NS" -o jsonpath='{.status.effectiveIntent}')
[[ "$ei" == "Resident" ]] || die "ergo did not admit Resident (effectiveIntent=$ei — check pool capacity: is 1104-b Resident?)"
log "ergo admitted Resident"

log "== 4/4 watching up to $((UP_TIMEOUT/60)) min: reclaim init -> discovery -> alignment -> ranks meet -> kernel compile -> Ready =="
deadline=$((SECONDS + UP_TIMEOUT))
while true; do
  mw=$(kubectl get managedworkload ergo-tessera -n "$NS" -o jsonpath='{.status.phase}')
  st=""
  for d in ergo-tessera-head ergo-tessera-worker-a ergo-tessera-worker-b ergo-tessera-worker-c; do
    st+="$d=$(kubectl get deployment "$d" -n "$NS" -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null || echo '?') "
  done
  log "phase=$mw $st"
  [[ "$mw" == "Ready" ]] && { log "ergo-tessera READY (TP=4)"; exit 0; }
  [[ "$mw" == "Blocked" ]] && die "ergo-tessera Blocked — check MW conditions and pod logs"
  (( SECONDS >= deadline )) && die "TIMEOUT waiting for ergo readiness"
  sleep 60
done
