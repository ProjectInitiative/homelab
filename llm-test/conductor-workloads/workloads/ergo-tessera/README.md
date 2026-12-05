# ergo-tessera — Amazon Ergo on the tessera engine (TP=4, full ring, k3)

**Status: TP=4 K3 LANE STAGED.** Base pull COMPLETE (545 GiB K4 profile);
the serving lane runs the **k3 manifest** (routed@k3, shared@k4) — the
~3 bpw configuration the community actually runs on 4 sparks. A k3
addendum pull (63 files, ~381 GiB) must complete before promotion; see
Runbook. Engine pinned to the current upstream build.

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
- **Correction (2026-12-04, upstream-verified)**: nobody runs full-K4 on
  4 sparks. The working community configuration is ~**3 bpw, ~400 GB
  total** (dealign.ai: "30-50 tok/s decode, ~1800 tok/s prefill on 4x
  sparks"; DGPP's quants: "all fitting on a 4-spark cluster"). That is
  the **k3 manifest** in our checkpoint: routed@k3 + shared@k4.
- k3 at TP=4 = **~105 GB of weights per rank** (95 routed + 8 dense +
  shared + drafter) against ~117 GB usable: real headroom for KV,
  activations, and the CUDA context. Full-K4 (~126 GB/rank) stays over
  the line — do not switch back to it on this cluster.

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
| Status | PRE-RELEASE — the post-quant tuned re-encode had NOT landed as of 2026-12-04 20:45Z (main still `ef196f63`, one metadata commit after our pin; config.json byte-identical). The community's 1700 pp/s / ~48 tok/s numbers were measured on these pre-release weights with the newer engine. When the tuned re-encode lands: re-pin here + `launch-rank.sh` snapshot path together and re-pull |
| Engine | `ghcr.io/kindlingai/tessera` `latest` index digest `sha256:0e7bacb5d569a891c382fcf8a5dcc2e5061ce86c250eadbd5ebaf99f40716044` = the **v0.5.8 release build** (commit 0ea25284, built 2026-12-04 18:19Z). NEVER pin `main`/`next` digests: the tags rebuild on every upstream commit and the old digests get GC'd within hours — our `main` pin went `not found` mid-cutover (2026-12-04). The release build has full Ergo support; it lacks ~21 post-release perf commits (prefill tuning). Upgrade later via a local-registry mirror of a pinned `main` build. |
| Spec decoding | `--draft auto` uses the DSpark drafter in `drafter/` (already local); adaptive draft length is automatic with slots > 1 + MoE; multi-rank TP + draft supported upstream (#466) |
| Reads | `TESSERA_READS=direct` (O_DIRECT) — a 545 GiB checkpoint through the page cache on a 128 GB box is self-sabotage |
| Tier | `model-cache-ephemeral-v2` (3 TiB encrypted) |
| Receipt | `/models/.ergo-tessera-download-complete.json` |

## Files

- `05-model-pull.yaml` — suspended Job (base pull COMPLETE; kept for
  re-pull on the tuned re-encode). `06-model-pull-once.yaml` is the manual
  form. `05b-model-pull-k3.yaml` — manual k3 addendum pull (not in the
  kustomization), required before promotion.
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

1. Confirm the nodes are healthy after the 2026-12-04 incident (sextant
   rebooted; chronometer flapped): `kubectl get nodes` with the Ready
   condition, all four DGX nodes True and stable.
2. Pull the k3 expert files (manual Job, ~1.1h at the 100 MB/s cap; resumable):

```bash
kubectl apply -f llm-test/conductor-workloads/workloads/ergo-tessera/05b-model-pull-k3.yaml
kubectl -n llm-test logs -f job/ergo-tessera-k3-pull-manual-v1
```

   Complete only when the Job is Complete and the receipt
   `/models/.ergo-tessera-k3-complete.json` exists (63 files, hashes
   verified). The serving ranks gate on that receipt.
3. Merge the PRs, let Argo sync (verify all 4 ergo Deployments exist and
   reference the `1898b256` engine digest).
4. If a lane recovery left a Pending head from the earlier incident and
   astrolabe's scheduler view still shows its GPU as claimed, restart the
   device plugin on astrolabe (re-registers the device):
   `kubectl -n kube-system delete pod nvidia-device-plugin-7nkjk` — ONLY
   after the lane is demoted or the k3 receipt exists.
5. Run the cutover (single line):

```bash
bash llm-test/conductor-workloads/workloads/ergo-tessera/cutover.sh
```

6. Watch: `kubectl -n llm-test get mw ergo-tessera -w` and
   `kubectl -n llm-test logs deploy/ergo-tessera-head -f`.
   Good signs: `backend: cuda` (not `host`), `cache reclaim passed`,
   `rank 0 meet port is up after N probe(s)`, then `compile:` progress
   and the kernel-cache PVC filling.
7. Probes once Ready: `POST http://<dgx-spark-backend>:8000/v1/chat/completions`
   and the native Jev endpoint `POST /v1/systemone`. Spec decoding is on
   (`--draft auto`); expect the community ballpark of ~30-50 tok/s decode
   and ~1800 tok/s prefill at this width.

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

## Recovery runbook: wedged FUSE mounts (post-reboot)

After a DGX node crash/reboot, the juicefs mounts can come up half-dead:
the mount pods show Running, but reads and writes through the FUSE mount
return "Input/output error". Kubelet never re-verifies a published mount,
so lane pods that start during the wedge crash-loop into backoff.

Recovery order (each step only if the previous one didn't clear it):

1. Delete the rank pods (fresh pods get a fresh NodePublish):
   kubectl -n llm-test delete pod -l lane=ergo-tessera
2. If EIO persists on a node, delete that node's mount pods so the CSI
   plugin remounts cleanly:
   kubectl -n kube-system delete pod -l juicefs-uniqueid=<node>
3. Last resort: delete the CSI node plugin pod on that node (needs
   kube-system RBAC):
   kubectl -n kube-system delete pod -n juicefs-csi-node-<name>

The launch script now includes a mount canary (reads a byte from /models,
writes a probe file to /kernels, polls up to 10 min) so pods wait out the
heal window instead of crash-looping - this runbook is mostly needed when
the wedge outlives 10 minutes or the mounts heal while pods sit in
CrashLoopBackOff (delete them once, then).

