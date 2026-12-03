# glm53-flash-tessera — staged cache-preload for GLM-5.3-Flash exlr8 (tessera)

**Status: PLUMBING ONLY — pull Job suspended in Git.** The release exists and
is pinned, but the pull is deliberately operator-triggered (runbook below) to
coordinate cache-tier capacity.

## Why this lane exists

Kindling released `glm-5.3-flash-exlr8-k2-k3-k4` (2026-11-30) — the tessera
engine's native GLM-5.3-Flash weight set. The active 1104 lane runs the same
model on TensorFold; this lane stages the tessera-format checkpoint so a
tessera serving lane (1-4 sparks, official `glm53-gb10x4` recipe) can come up
without a download wait, and so the tessera stack (kernel compile,
`/v1/systemone` decisions endpoint, ranks/TP machinery) can be validated on
weights we already serve in production.

## Target cache tier: `model-cache-ephemeral-v2`

This pull targets the **new encrypted cache tier** (juicefs-cache-sc,
`dgx-model-cache-ephemeral` ring), not the legacy `model-cache` — matching the
1104-b migration lane. The tier also hosts the 1104-b lane's checkpoint; ~155
GiB against 3 TiB leaves headroom, but check `kubectl df` / PVC usage before
un-suspending if other pulls landed meanwhile.

## Immutable pins (verified via HF API 2026-12-02)

| Item | Pin |
|---|---|
| Checkpoint | `kindlingai/glm-5.3-flash-exlr8-k2-k3-k4 @ dd31288aa3a2a29456d682e4b135548b596c70f7` (2026-11-30) |
| Profile | all-K4 experts (43 files / 145.6 GiB) + dense (7.6 GiB) + TP1-4 index slices + manifests + hashes ≈ **155 GiB** |
| Manifest | `manifests/exlr8-manifest-k4.json` (receipt-verified: no K2 widths) |
| Engine (future) | tessera `tesserax`, mla arch family (Glm5NextForConditionalGeneration auto-load), recipe `glm53-gb10x4` for TP4 |

## Files

- `05-model-pull.yaml` — suspended Job, generic `model-cache-puller:v7`,
  resumable `.part` semantics, receipt verification: metadata present,
  k4-manifest width sanity (no K2), ≥40 K4 expert files + zero K2 leakage,
  every downloaded file checked against `hashes/*.sha256`. Receipt at
  `/models/.glm53-flash-tessera-download-complete.json` (on the v2 tier).

## Runbook

Un-suspend (single line). The Job pins to **chronometer** with the
`dgx-spark-dedicated` toleration (house pattern) — the capstans are
tainted or CPU-starved, so the pull lands on the DGX ring node that
already mounts the v2 cache tier:

```bash
kubectl -n llm-test patch job glm53-flash-tessera-cache-pull-v1 --type=merge -p '{"spec":{"suspend":false}}'
```

Watch: `kubectl -n llm-test logs -f job/glm53-flash-tessera-cache-pull-v1`

Complete only when the Job is Complete, the log reports verified hashes +
K4 count + total bytes, and the receipt exists. Future serving/warm Jobs gate
on that exact receipt path.

## Deferred (future PRs)

- tessera arm64 image build (BuildKit pattern, same as `ergo-tessera` README).
- kernel-cache-warm Job + serving manifests: `glm53-gb10x4` recipe at TP4
  needs all four sparks; a TP2/TP1 smoke can run first using the tp2/tp1
  index slices this pull already includes.
- `/v1/systemone` probe: any tessera lane exposes it natively; the gate eval
  (OQ-0014) can point `SENSITIVITY_GATE_URL` here for a big-model readout
  comparison.

## CI

Renders under the per-workload validation gate (kustomize + kubeconform).
