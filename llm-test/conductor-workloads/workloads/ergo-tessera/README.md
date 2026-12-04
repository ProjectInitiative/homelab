# ergo-tessera — Amazon Ergo on the tessera engine (TP=4, full ring)

**Status: TP=4 LANE STAGED.** The pull is COMPLETE (545 GiB, receipt on
`model-cache-ephemeral-v2`), the engine pin is the official upstream image
(built 2026-12-04 from `9f07a86c` = v0.5.8), and serving manifests +
ManagedWorkload are in Git, STANDBY. The cutover script demotes
`glm53-flash-1104` (2 sparks) and promotes ergo (4 sparks) — full-ring
takeover, 1104 is down for the whole ergo startup.

## Why TP=4 and not TP=2 (2026-12-04 incident report)

The TP=2 lane was attempted first and **killed a node**. The mechanism,
from tessera source (`engine/plan/run-device/src/paged.rs`):

- `--allow-weight-streaming` does NOT stream from disk per token. At load,
  the pager allocates a **page-locked (pinned) host buffer per layer
  holding that layer's entire sharded expert set** (`cuMemHostAlloc`),
  plus a small hot-expert VRAM cache. Disk is read once; per-token expert
  selection happens from pinned host RAM.
- Pinned memory cannot be reclaimed or swapped. On GB10's UMA (unified)
  architecture, pinned host memory and VRAM are the **same 128 GB pool**.
- TP=2 pins ~**254 GiB/rank** of unpageable memory on a 128 GB box:
  structurally impossible. Some rank-start cycles got past the 10s join
  and into plan allocation; the pinned-allocation pressure took sextant
  down to a reboot and flapped chronometer.
- TP=4 pins ~**127 GiB/rank**: fits, tight. This matches upstream's
  stated target ("four sparks (or three!)"). If TP=4 OverBudgets anyway,
  the lever is a **mixed-width manifest** (K3/K2 experts = smaller pinned
  set), not more nodes. The resumable puller can fetch k2/k3 expert files
  later without re-pulling anything.

## TP=4 rank shape: 4 members, not replicas

tessera rank order = position in the `--peers` list, so rank identity must
be deterministic across restarts. The lane registers **four members**
(head = rank 0, worker-a/b/c = ranks 1-3), each a 1-replica Deployment
with its own headless rendezvous Service. Conductor's state machine starts
workers by startOrder before the head and supports multiple workers; its
placement modes require exactly one worker (WorkerCardinality), so this
lane sets **no placement mode** — free placement plus the lane-wide
podAntiAffinity puts exactly one rank on each DGX node.

Join alignment: tessera's initial rank join has a hard-coded 10s patience
(`PATIENCE`, `frontend/comm/src/lib.rs`). A phase-shifted start burns the
window and crash-loops (the flash lane's death spiral). Mitigation in
`launch-rank.sh`: rank >= 1 TCP-probes rank 0's meet port (`/dev/tcp`)
until it answers before exec'ing tesserax; rank 0 binds immediately.
Conductor's worker-first startup makes rank 0 the last pod created, so
workers wait for it — bounded probe, then exec.

## Immutable pins

| Item | Pin |
|---|---|
| Checkpoint | `kindlingai/amazon-ergo-exlr8-k2-k3-k4 @ b80b78b09a996972c7fe2a2900161cc4e1a27d84` (2026-12-03) |
| Status | PRE-RELEASE — a post-quant tuned re-encode forces a re-pull: re-pin here + `launch-rank.sh` snapshot path together (checked 2026-12-04: only a metadata commit after our pin; config.json byte-identical) |
| Engine | `ghcr.io/kindlingai/tessera` `main` index digest `sha256:9477ef8077e02db50b4285d2f4feef4f6e5f1bca9f4cdea5681620189c66ab5b` (built 2026-12-04 18:41Z from `9f07a86c` = v0.5.8) |
| Reads | `TESSERA_READS=direct` (O_DIRECT) — a 545 GiB checkpoint through the page cache on a 128 GB box is self-sabotage |
| Tier | `model-cache-ephemeral-v2` (3 TiB encrypted) |
| Receipt | `/models/.ergo-tessera-download-complete.json` |

## Files

- `05-model-pull.yaml` — suspended Job (pull COMPLETE; kept for re-pull on
  the tuned re-encode). `06-model-pull-once.yaml` is the manual form.
- `10-kernel-cache-warm.yaml` — suspended warm Job (`check-kernels` +
  single-rank tiny-window load). NOTE: it is written for a 1-rank
  `--model` load; at TP=4 the serving ranks compile their own plans into
  the shared `tessera-kernel-cache` PVC — the warm Job is optional and
  its single-rank plan may not cover the TP=4 rank shape. Safe to skip.
- `10-serving-tp4.yaml` — 4 Deployments + 5 Services + launch ConfigMap.
  Carries the hard-won fixes: comma-separated `--peers`, getent NXDOMAIN
  guard, exec-bit mounts, `runtimeClassName: nvidia-rdma` (the tessera
  image ships NVRTC only; without the class libcuda.so.1 is absent ->
  silent CPU fallback -> OverBudget), privileged `reclaim-vm-cache` init
  per pod (RISK-0017), join-alignment probe, direct reads.
- `managed-workload.yaml` — STANDBY, priority 70, 4 members, no placement
  block, 120m startup grace.
- `cutover.sh` — demote 1104 -> drain (zero pods) -> promote ergo ->
  watch to Ready (3h budget). Runtime-only changes; operator-run.

## Runbook

1. Merge the PRs, let Argo sync (verify all 4 ergo Deployments exist).
2. Confirm the nodes are healthy after the 2026-12-04 incident (sextant
   rebooted; chronometer flapped): `kubectl get nodes -w` until all four
   DGX nodes are Ready and stay Ready.
3. Run the cutover (single line):

```bash
bash llm-test/conductor-workloads/workloads/ergo-tessera/cutover.sh
```

4. Watch: `kubectl -n llm-test get mw ergo-tessera -w` and
   `kubectl -n llm-test logs deploy/ergo-tessera-head -f`.
   Good signs: `backend: cuda` (not `host`), `cache reclaim passed`,
   `rank 0 meet port is up after N probe(s)`, then `compile:` progress
   and the kernel-cache PVC filling.
5. Probes once Ready: `POST http://<dgx-spark-backend>:8000/v1/chat/completions`
   and the native Jev endpoint `POST /v1/systemone`.

## Watch items

- **ptxas budget**: 64-layer/256-expert graphs on 4 ranks; if a rank dies
  in compile, check `dmesg` for OOM and the kernel-cache PVC usage.
- **Pinned-memory ceiling**: if the pager refuses (OverBudget naming
  `--allow-weight-streaming`), the pinned set needs the mixed-width
  manifest; do NOT retry TP=2.
- **Tuned re-encode**: watch the HF repo; on a new commit with weight
  changes, re-pin and re-pull (receipt + snapshot path change together).
- **glm53-flash-1104-b**: if someone promotes it (2 sparks) while ergo is
  Resident, the pool is over-subscribed; the cutover script's effectiveIntent
  check catches the strand at promotion time.

## CI

Renders under the per-workload validation gate (kustomize + kubeconform).
