# ergo-tessera — Amazon Ergo on the tessera engine (TP=2 smoke → TP=4)

**Status: SERVING LANE STAGED.** The pull is COMPLETE (receipt on
`model-cache-ephemeral-v2`), the engine pin is the official upstream image
(built 2026-12-04 from `9f07a86c` = v0.5.8), and serving manifests +
ManagedWorkload registration are in Git. Argo applies everything; the lane
comes up STANDBY and is promoted to Resident via SSA (cutover.sh pattern)
after the TP=2 smoke passes.

## Why this lane exists (and why it pivoted from GLM-5.3-Flash)

The flash-tessera lane crashed on `glm5_next is not a model this engine
traces`: GLM-5.3-**Flash**'s `config.json` is a multimodal wrapper
(`model_type: glm5_next`, MLA keys nested under `text_config`) that **no
tessera architecture claims** (verified across all 430 upstream branches +
v0.5.8 on 2026-12-04). The official flash recipes use gr8/vLLM, never
tessera. **Amazon Ergo, by contrast, is natively supported**: `model_type:
ergo` / `ErgoForCausalLM`, root-level keys, exlr8 K4 experts streamed
directly (#1619 arch, #1660 2-projection non-gated experts, #1728
host-streamed embeddings). The tessera smoke therefore pivoted to Ergo —
which was the end goal anyway (Ergo TP4).

## Sizing — the one thing to internalize

Ergo is 64 layers: L0 dense, L1–L63 MoE (256 routed experts top-8 sigmoid +
1 shared expert per layer). Verified from the actual files:

| Width | Bits/w | Routed experts | Complete download |
|---|---|---|---|
| K2 | 2.0 | 252 GiB | 760 GiB (shared expert is K4-only) |
| K3 | 3.0 | 381 GiB | 889 GiB (same) |
| K4 | 4.0 | 504 GiB (shared included) | **508 GiB — self-contained** |

Pulled profile: K4 experts + dense (31.8 GiB BF16) + DSpark drafter
(1.7 GiB) ≈ **545 GiB disk**.

**Disk ≠ residency.** TP=2 puts ~272 GiB/rank against a 128 GB box: this
lane runs with `--allow-weight-streaming` (engine pages experts from the
PVC). That FITS but pages constantly — upstream targets Ergo at **3-4
sparks** ("four sparks (or three!)"); treat TP=2 as a plumbing smoke, not a
serving config. TP=4 (~135 GiB/rank) still needs the flag. A custom
mixed-width manifest (K2 routed → ~80 GiB/rank) is the fast fallback; the
resumable puller can layer k2/k3 expert files in later without re-pulling.

## Immutable pins

| Item | Pin |
|---|---|
| Checkpoint | `kindlingai/amazon-ergo-exlr8-k2-k3-k4 @ b80b78b09a996972c7fe2a2900161cc4e1a27d84` (2026-12-03) |
| Status | **PRE-RELEASE** — "not post-quant tuned… pushing an update in the next few days". A tuned re-encode forces a re-pull: re-pin here + `launch-rank.sh` snapshot path together |
| Engine | `ghcr.io/kindlingai/tessera` `main` index digest `sha256:9477ef8077e02db50b4285d2f4feef4f6e5f1bca9f4cdea5681620189c66ab5b` (multi-arch amd64+arm64, built 2026-12-04 18:41Z from `9f07a86c`) |
| Tier | `model-cache-ephemeral-v2` (3 TiB encrypted; flash pull 167 GiB + 1104-b lane share it) |
| Receipt | `/models/.ergo-tessera-download-complete.json` (K4-only profile, hash-verified file-set) |

## Files

- `05-model-pull.yaml` — suspended Job (pull COMPLETE; kept for re-pull on
  the tuned re-encode). `06-model-pull-once.yaml` is the manual trigger form.
- `10-kernel-cache-warm.yaml` — suspended warm Job: `check-kernels --json`
  offline compile gate, then a single-rank tiny-window load with
  `--allow-weight-streaming` to compile+calibrate plans into the shared
  `tessera-kernel-cache` PVC (lives in the flash lane's kustomization —
  already Bound on the cluster). Un-suspend AFTER the pull receipt exists.
- `10-serving-tp2.yaml` — 2 Deployments (worker/head) + 3 Services (per-role
  headless rendezvous + API) + launch ConfigMap. Carries all four 2026-12-04
  fixes: discovery-in-main-container (Conductor always starts workers before
  the head), comma-separated `--peers`, `getent` NXDOMAIN guard, exec-bit
  ConfigMap mounts. Phase 1 is `--sums host` (TCP); phase 2 upgrades to
  `--sums arx --verbs` (RoCE).
- `managed-workload.yaml` — STANDBY registration, priority 70,
  `bestRoute` placement, `RecreateTogether`, 120m startup grace
  (first-load kernel compile of 64-layer/256-expert graphs).

## Runbook

1. Verify the pull receipt (already true):

```bash
kubectl -n llm-test get job ergo-tessera-cache-pull-manual-v1 -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}'
```

2. (Optional, recommended before first serving) Warm the kernel cache:

```bash
kubectl -n llm-test patch job ergo-tessera-kernel-warm-v1 --type=merge -p '{"spec":{"suspend":false}}'
```

3. Merge to main → Argo syncs the serving Deployments + MW. Promote to
   Resident via SSA (runtime-only, never in Git — cutover.sh pattern), then
   watch the ranks meet: worker starts → head created → rendezvous DNS →
   first-load compile (startup budget 90m) → `/health` green.

4. Probes: `POST http://ergo-tessera-api.llm-test.svc:8000/v1/chat/completions`
   and the native Jev endpoint `POST /v1/systemone`.

## Watch items

- **GPU init = runtimeClassName**: the tessera image has NO driver inside
  (NVRTC only); libcuda.so.1 is injected by the NVIDIA container runtime.
  Both serving Deployments set `runtimeClassName: nvidia-rdma` — without it
  tessera silently falls back to the CPU backend and then OverBudgets (the
  weight-streaming pager exists only on a device runner). This was the
  2026-12-04 cutover crash; the flash lane's earlier "no GPU runtime is
  ready" warning was the same missing class, not a GB10/sm_121 problem.
- **ptxas budget**: 64-layer/256-expert graphs may OOM ptxas during first
  compile (upstream notes); `check-kernels` in the warm Job catches this
  before serving ever starts.
- **Weight streaming**: without `--allow-weight-streaming` the engine
  refuses with OverBudget naming the flag — it is already in both the warm
  Job and serving launch flags.

## CI

Renders under the per-workload validation gate (kustomize + kubeconform).
