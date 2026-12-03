# ergo-tessera — staged prep lane for Amazon Ergo on the tessera engine

**Status: PLUMBING STAGED — pull Job suspended in Git.** The release landed
2026-12-03 (`kindlingai/amazon-ergo-exlr8-k2-k3-k4 @ b80b78b0`) and tessera
upstream support is merged (model #1619, non-gated exlr8 experts #1660,
host-streamed embeddings #1728). The pull is deliberately operator-triggered
to coordinate tier headroom.

## Sizing — the one thing to internalize before pulling

Ergo is 64 layers: L0 dense, L1–L63 MoE (256 routed experts top-8 sigmoid +
1 shared expert per layer). Verified from the actual files (2 projections
up+down per expert):

| Width | Bits/w | Routed experts | Shared expert | Complete download |
|---|---|---|---|---|
| K2 | 2.0 | 252 GiB | **K4 only** (in k4 files) | 252 + 508 = 760 GiB |
| K3 | 3.0 | 381 GiB | **K4 only** | 381 + 508 = 889 GiB |
| K4 | 4.0 | 504 GiB | included | **508 GiB — self-contained** |

The shipped k2/k3 manifests still pin shared@K4, so **K4-only is the smallest
complete set** — that is what the staged pull fetches (508 GiB experts +
31.8 GiB BF16 dense + 1.7 GiB DSpark drafter ≈ **545 GiB disk**).

**Disk ≠ residency.** At TP4/EP each rank holds ~127 GiB routed experts +
~8 GiB dense ≈ **135 GiB — just over the 128 GB box**. Tessera handles this
with `--allow-weight-streaming` (pages expert weights; its OverBudget error
names the flag) — this is presumably how upstream targets "four sparks (or
three!)". A custom mixed-width manifest (K2 routed → ~80 GiB/rank) is the
fallback; the resumable puller can layer k2/k3 expert files in later without
re-pulling anything.

## Immutable pins

| Item | Pin |
|---|---|
| Checkpoint | `kindlingai/amazon-ergo-exlr8-k2-k3-k4 @ b80b78b09a996972c7fe2a2900161cc4e1a27d84` (2026-12-03) |
| Status | **PRE-RELEASE** — README: "not post-quant tuned... pushing an update in the next few days". A tuned re-encode forces a re-pull; re-pin here + flash lane unchanged |
| Profile | K4 expert files (incl. shared) + dense + drafter + manifests + hashes ≈ 545 GiB |
| Engine | tessera @ `0e3a9991` (pulled 2026-12-03); `ergo` arch auto-load; no ergo recipe dir yet — `--model hf:` path until one lands |
| Target | `model-cache-ephemeral-v2` (3 TiB encrypted tier; shares with flash pull 167 GiB + 1104-b lane) |

## Files

- `05-model-pull.yaml` — suspended Job, `model-cache-puller:v7`, chronometer
  + dgx toleration (house pattern), resumable. Receipt gates: metadata,
  drafter present, k4-manifest width sanity, **63 K4 + 63 index files, zero
  K2/K3 leak**, `hashes/*.sha256` over everything downloaded. Receipt:
  `/models/.ergo-tessera-download-complete.json`.
- `10-kernel-cache-warm.yaml` — suspended warm Job + `tessera-kernel-cache`
  PVC. **Needs rework for Ergo**: written pre-release with the
  `check-kernels` + tiny-serve pattern and a placeholder image pin; update
  the `--model` pin, add `--allow-weight-streaming`, and confirm the ptxas
  budget for 64-layer/256-expert graphs before first run.

## Runbook

1. Check tier headroom (flash pull 167 GiB + ergo 545 GiB + 1104-b lane
   against 3 TiB):

```bash
kubectl -n llm-test exec deploy/tensorfold-v14-gcache-mount-probe-0-0 -- df -h /models 2>/dev/null || kubectl df
```

2. Un-suspend the pull (single line):

```bash
kubectl -n llm-test patch job ergo-tessera-cache-pull-v1 --type=merge -p '{"spec":{"suspend":false}}'
```

3. ~2.3h at the 62.5 MB/s WAN cap. Completion valid only when the Job is
   Complete and the log reports verified hashes + 63 K4 experts + ~545 GiB.
4. Then: tessera image build (BuildKit, `ergo-tessera` pattern) → kernel
   warm (reworked Job) → TP4 smoke with `--allow-weight-streaming`.

## CI

Renders under the per-workload validation gate (kustomize + kubeconform).
