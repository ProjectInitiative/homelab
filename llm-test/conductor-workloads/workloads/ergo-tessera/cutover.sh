#!/bin/bash
# ergo-tessera cutover: demote the broken flash lane, promote ergo.
# RUNTIME-ONLY desiredState changes (operator policy 2026-11-11) — this
# script is NOT applied by Argo; the operator runs it by hand.
#
# What it does:
#   1. glm53-flash-tessera -> Standby. That lane can never serve (glm5_next
#      wrapper config matches no tessera arch; crash-loop since 2026-12-04).
#      Demoting frees its 2 pool slots.
#   2. ergo-tessera -> Resident (prio 70, 2 sparks). Conductor admits it as
#      soon as both slots are free (requireFencing forbids double-occupancy
#      handover: flash must fully drain first).
#   3. Waits for the ergo ranks to come up (worker first, then head per
#      Conductor's DeploymentSet machine) and the /health qualification.
#
# Prereq: the ergo PR merged to main and Argo synced (ergo MW exists).
# Usage:  bash llm-test/conductor-workloads/workloads/ergo-tessera/cutover.sh
set -euo pipefail
NS=llm-test
POLL=5
DOWN_TIMEOUT=300
UP_TIMEOUT=7200   # 2h: first-load kernel compile of 64x256 graphs

die() { echo "FATAL: $*" >&2; exit 1; }
log() { echo "[$(date +%H:%M:%S)] $*"; }

read_intent() {
  local name=$1 value
  value=$(kubectl get managedworkload "$name" -n "$NS" -o 'jsonpath={.spec.desiredState}{"|"}{.status.effectiveIntent}') || return 1
  [[ "$value" == *"|"* ]] || return 1
  printf '%s' "$value"
}

wait_intent() {
  local name=$1 want=$2 deadline=$((SECONDS + DOWN_TIMEOUT))
  while true; do
    local intent; intent=$(read_intent "$name") || return 1
    [[ "$intent" == "$want|$want" ]] && return 0
    (( SECONDS >= deadline )) && return 1
    sleep "$POLL"
  done
}

wait_deployment() {
  local name=$1 want=$2 deadline=$((SECONDS + DOWN_TIMEOUT))
  while true; do
    local r; r=$(kubectl get deployment "$name" -n "$NS" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 0)
    [[ "$r" == "$want" ]] && return 0
    (( SECONDS >= deadline )) && return 1
    sleep "$POLL"
  done
}

wait_zero_pods() {
  local name=$1 deadline=$((SECONDS + DOWN_TIMEOUT))
  while true; do
    local n; n=$(kubectl get pods -n "$NS" -l app="$name" --no-headers 2>/dev/null | wc -l)
    [[ "$n" -eq 0 ]] && return 0
    (( SECONDS >= deadline )) && return 1
    sleep "$POLL"
  done
}

log "== preflight =="
pool_mode=$(kubectl get resourcepool dgx-spark -n "$NS" -o jsonpath='{.spec.managementMode}')
[[ "$pool_mode" == "Manage" ]] || die "dgx-spark pool managementMode=$pool_mode, not Manage"
kubectl get managedworkload ergo-tessera -n "$NS" >/dev/null 2>&1 ||
  die "ergo-tessera MW does not exist yet — merge the ergo PR and let Argo sync first"
intent_flash=$(read_intent glm53-flash-tessera) || die "flash intent unreadable"
intent_ergo=$(read_intent ergo-tessera) || die "ergo intent unreadable"
log "preflight OK: flash=$intent_flash ergo=$intent_ergo"

log "== 1/3 glm53-flash-tessera -> Standby (frees 2 slots; the lane is dead: glm5_next has no tessera arch) =="
if [[ "$intent_flash" != 'Standby|Standby' ]]; then
  kubectl patch managedworkload glm53-flash-tessera -n "$NS" --type=merge -p '{"spec":{"desiredState":"Standby"}}' ||
    die "failed to request flash Standby"
fi
wait_intent glm53-flash-tessera Standby || die "flash did not accept Standby"
wait_deployment glm53-flash-tessera-head 0 "$DOWN_TIMEOUT" || die "flash head did not scale down"
wait_deployment glm53-flash-tessera-worker 0 "$DOWN_TIMEOUT" || die "flash worker did not scale down"
wait_zero_pods glm53-flash-tessera-head || die "flash head zero-Pod fence failed"
wait_zero_pods glm53-flash-tessera-worker || die "flash worker zero-Pod fence failed"
log "flash drained; slots free"

log "== 2/3 ergo-tessera -> Resident (prio 70, 2 sparks, bestRoute placement) =="
kubectl patch managedworkload ergo-tessera -n "$NS" --type=merge -p '{"spec":{"desiredState":"Resident"}}' ||
  die "failed to request ergo Resident"
wait_intent ergo-tessera Resident || die "ergo did not accept Resident"

log "== 3/3 waiting up to ${UP_TIMEOUT}s for the ergo ranks (worker first, then head; kernel compile budget 90m) =="
deadline=$((SECONDS + UP_TIMEOUT))
while true; do
  w=$(kubectl get deployment ergo-tessera-worker -n "$NS" -o jsonpath='{.spec.replicas},{.status.readyReplicas}' 2>/dev/null || echo '?,?')
  h=$(kubectl get deployment ergo-tessera-head -n "$NS" -o jsonpath='{.spec.replicas},{.status.readyReplicas}' 2>/dev/null || echo '?,?')
  mw=$(kubectl get managedworkload ergo-tessera -n "$NS" -o jsonpath='{.status.phase}')
  log "worker=$w head=$h phase=$mw"
  [[ "$mw" == "Ready" ]] && { log "ergo-tessera READY"; exit 0; }
  [[ "$mw" == "Blocked" ]] && die "ergo-tessera went Blocked — check MW conditions and pod logs"
  (( SECONDS >= deadline )) && die "TIMEOUT waiting for ergo readiness"
  sleep 30
done
