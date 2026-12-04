#!/bin/bash
# ergo-tessera cutover v2: adds the RISK-0017 VM-cache reclamation preflight
# (the drop_caches trick) to the promote step. The 1104 lane runs this as a
# privileged init container per rank; here the operator runs it once per node
# before promoting ergo, so the rank pods see full MemAvailable at startup.
#
# Why: RISK-0017 — after stopping a large lane, Linux retains page cache that
# UMA startup sees as unavailable memory. On GB10 the CUDA/UMA allocator and
# the tessera budget probe read MemAvailable; a stale ~40 GiB of page cache
# after the flash lane drained is exactly the failure shape.
#
# Run AFTER the PR merge + Argo sync, INSTEAD OF the old cutover run:
#   bash /tmp/ergo-cutover-v2.sh
set -euo pipefail
NS=llm-test
POLL=5
UP_TIMEOUT=7200

die() { echo "FATAL: $*" >&2; exit 1; }
log() { echo "[$(date +%H:%M:%S)] $*"; }

log "== 1/4 flash lane already drained? verify Standby fence =="
st=$(kubectl get managedworkload glm53-flash-tessera -n "$NS" -o jsonpath='{.spec.desiredState}|{.status.effectiveIntent}')
log "flash intent: $st"
if [[ "$st" != "Standby|Standby" ]]; then
  kubectl patch managedworkload glm53-flash-tessera -n "$NS" --type=merge -p '{"spec":{"desiredState":"Standby"}}'
  sleep 5
fi
for i in $(seq 1 60); do
  flashpods=$(kubectl get pods -n "$NS" -l 'app in (glm53-flash-tessera-head,glm53-flash-tessera-worker)' --no-headers 2>/dev/null | wc -l)
  [[ "$flashpods" -eq 0 ]] && break
  [[ $i -eq 60 ]] && die "flash pods never drained ($flashpods left)"
  sleep 5
done
log "flash zero-pod fence OK"

log "== 2/4 VM-cache reclamation on the two DGX nodes that will host ergo =="
# The placement (bestRoute) picks ring-adjacent nodes; after the flash drain
# the free nodes are chronometer + sextant. Drop caches via a privileged
# one-shot Job per node (hostPID + nsenter would need exec; simplest is a
# privileged pod pinned per node running the drop directly).
for node in chronometer sextant; do
  cat << YML | kubectl apply -f -
apiVersion: batch/v1
kind: Job
metadata:
  name: vm-drop-caches-$node
  namespace: $NS
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 120
  template:
    spec:
      restartPolicy: Never
      nodeSelector: {kubernetes.io/hostname: $node}
      tolerations:
        - {key: dgx-spark-dedicated, operator: Equal, value: "true", effect: NoSchedule}
      hostPID: true
      containers:
        - name: drop
          image: registry.taildeab2.ts.net/homelab/model-cache-puller:v7@sha256:fedbacb21b9469e23aba9d847b78cfe6378337ce58ff9a8ffa3a96e7fd9f7708
          securityContext: {privileged: true}
          command: ["/bin/bash", "-ec"]
          args:
            - |
              before=\$(awk '/^MemAvailable:/ {print \$2}' /proc/meminfo)
              echo "node $node: MemAvailable before=\$((before/1024/1024)) GiB"
              sync
              echo 3 > /proc/sys/vm/drop_caches
              sleep 2
              after=\$(awk '/^MemAvailable:/ {print \$2}' /proc/meminfo)
              echo "node $node: MemAvailable after=\$((after/1024/1024)) GiB"
              # tessera budget saw ~109.5 GiB with cache pressure; want >=115 GiB
              (( after >= 115*1024*1024 )) || { echo "below 115 GiB threshold" >&2; exit 1; }
              echo "reclaim OK"
YML
done
for node in chronometer sextant; do
  kubectl -n "$NS" wait --for=condition=complete --timeout=300s "job/vm-drop-caches-$node" ||
    { kubectl -n "$NS" logs "job/vm-drop-caches-$node" || true; die "cache drop failed on $node"; }
  kubectl -n "$NS" logs "job/vm-drop-caches-$node" | grep -E "MemAvailable|reclaim"
done

log "== 3/4 ergo-tessera -> Resident =="
kubectl patch managedworkload ergo-tessera -n "$NS" --type=merge -p '{"spec":{"desiredState":"Resident"}}'
for i in $(seq 1 12); do
  st=$(kubectl get managedworkload ergo-tessera -n "$NS" -o jsonpath='{.status.effectiveIntent}')
  [[ "$st" == "Resident" ]] && break
  sleep 5
done
log "ergo effectiveIntent: $st"

log "== 4/4 waiting up to $((UP_TIMEOUT/60)) min for Ready (kernel compile of 64x256 graphs) =="
deadline=$((SECONDS + UP_TIMEOUT))
while true; do
  mw=$(kubectl get managedworkload ergo-tessera -n "$NS" -o jsonpath='{.status.phase}')
  w=$(kubectl get deployment ergo-tessera-worker -n "$NS" -o jsonpath='{.spec.replicas},{.status.readyReplicas}' 2>/dev/null || echo '?,?')
  h=$(kubectl get deployment ergo-tessera-head -n "$NS" -o jsonpath='{.spec.replicas},{.status.readyReplicas}' 2>/dev/null || echo '?,?')
  log "phase=$mw worker=$w head=$h"
  [[ "$mw" == "Ready" ]] && { log "ergo-tessera READY"; exit 0; }
  [[ "$mw" == "Blocked" ]] && die "ergo-tessera Blocked - check MW conditions + pod logs"
  (( SECONDS >= deadline )) && die "TIMEOUT"
  sleep 30
done
