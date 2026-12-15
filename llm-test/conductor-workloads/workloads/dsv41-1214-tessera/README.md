# dsv41-1214-tessera — DeepSeek-V4.1-Flash-1214 on Tessera (TP=4, STAGED)

**Status: STAGED / STANDBY.** No model is being pulled or served by this lane.
The campfire quant (`ds41-1214-pmul1x`) and the DS41-enabled Tessera image are
not finished/published yet. This directory is the ready-to-fill landing spot.

## What this is

The Tessera counterpart of Kindling's
[`deepseek-v4.1-flash/dgx-spark/4x/exlr8-gr8`](https://github.com/kindlingai/recipes/tree/main/deepseek-v4.1-flash/dgx-spark/4x/exlr8-gr8)
recipe, adapted to this cluster's Conductor/GitOps shape and using the new
**DeepSeek-V4.1-Flash-1214, `pmul1x-f16` at K2/K2.5/K3/K4** quant being encoded
at <https://campfire.kindlingai.dev/jobs/ds41-1214-pmul1x>.

It deliberately follows the existing `ergo-tessera` lane's operational lessons:

- four independent rank Deployments (head + worker-a/b/c), one per DGX node;
- cohort-scoped join barrier and stable per-rank headless Services;
- `TESSERA_JOIN_PATIENCE=1800` (upstream's 10s constant is unusable over
  network storage);
- shared `tessera-kernel-cache` PVC, per-model cache subdirectory;
- Standby `ManagedWorkload`, runtime-only `desiredState`;
- no node-local staging: DS41's dense/Engram set is too large to copy to every
  node, so reads stay on the shared cache and the patience window absorbs
  load-time variance.

## Engine: why a custom image is required

Tessera `main` (including the published `0.7.7` images) does **not** recognize
`deepseek_v41` / `DeepseekV41ForCausalLM`. DS41 support exists on
`kindlingai/tessera` branch `feat/ds41-flash`, pinned here at:

```
ed07b9adbd6b2dea5615afd75a8bbde5f7f5d8ad
```

That branch still has the hard-coded 10s join patience, so `image/` builds:

- `tesserax` from `feat/ds41-flash` with `--features cuda`;
- `patience.patch`, which adds `TESSERA_JOIN_PATIENCE` (default 10s, lane sets
  1800s);
- a minimal arm64 runtime with NVRTC and libibverbs.

Do **not** substitute the existing `0.7.7-patience-arm64` or
`0.6.10-patience-arm64` images: they have the patience patch but no DS41 arch.

## Placeholders to replace

| Where | Sentinel / tag | Replace with |
|---|---|---|
| `00-pin.yaml` `repo` | `DS41_REPO` | HF repo from the campfire result |
| `00-pin.yaml` `rev` | `DS41_REV` | full 40-char HF commit |
| `00-pin.yaml` `manifest` | `DS41_MANIFEST` | manifest name, e.g. `exlr8-2p5` if shipped |
| `10-serving-tp4.yaml` image (8 fields) | `.../tessera:0.7.7-ds41-ed07b9a-patience-arm64` | `.../tessera:<tag>@sha256:<digest>` from the build |
| `image/00-image-build.yaml` source commit / output tag | only if you move to a newer DS41 branch |

The pull Job exits 78 while any pin sentinel remains, and the rank launcher
exits 78 while any pin sentinel remains. The serving image tag does not exist
until the build runs, so an accidental promotion fails at image pull.

## Files

- `00-pin.yaml` — single model repo/revision/manifest source of truth.
- `05-model-pull.yaml` — suspended, resumable full-width pull + verification
  receipt (`/models/.dsv41-1214-tessera-download-complete.json`).
- `10-serving-tp4.yaml` — 4 Deployments, rendezvous/API Services, launch
  ConfigMap (peer discovery, cohort barrier, mount canary, launcher).
- `managed-workload.yaml` — Standby registration, priority 60, four members.
- `image/` — manual one-shot BuildKit image build (not in the lane
  kustomization; never run it from Argo).
- `kustomization.yaml` — renders the lane (pin + pull + serving + MW).

## Runbook

### 1. Build the DS41-enabled engine image (exclusive node window)

The build requests 32–48 GiB RAM on an arm64 DGX node. Do not run it while a
full-ring serving lane is resident on that node.

```bash
kubectl apply -k llm-test/conductor-workloads/workloads/dsv41-1214-tessera/image
kubectl -n llm-test patch job dsv41-1214-tessera-image-build --type=merge -p '{"spec":{"suspend":false}}'
kubectl -n llm-test logs -f job/dsv41-1214-tessera-image-build
```

When it completes, copy the pushed `tag@sha256:...` digest into all eight
`image:` fields in `10-serving-tp4.yaml`.

### 2. Fill the model pin

From the campfire result / HF repo, set `repo`, `rev`, and `manifest` in
`00-pin.yaml`. Use the full commit, not a branch or tag.

### 3. Pull the weights

```bash
kubectl apply -k llm-test/conductor-workloads/workloads/dsv41-1214-tessera
kubectl -n llm-test patch job dsv41-1214-tessera-cache-pull-v1 --type=merge -p '{"spec":{"suspend":false}}'
kubectl -n llm-test logs -f job/dsv41-1214-tessera-cache-pull-v1
```

The Job verifies the config is `deepseek_v41`, all four widths and indexes are
present, the selected manifest exists, and any published `hashes/*.sha256`
sidecars match. It writes
`/models/.dsv41-1214-tessera-download-complete.json`; the rank launcher gates
on that receipt and its revision.

### 4. Promote (exclusive 4-node window only)

This lane needs all four DGX slots. Demote the current full-ring lane first
and wait for its pods to drain:

```bash
kubectl -n llm-test patch managedworkload ergo-tessera --type=merge -p '{"spec":{"desiredState":"Standby"}}'
kubectl -n llm-test get pods -l lane=ergo-tessera -w
kubectl -n llm-test patch managedworkload dsv41-1214-tessera --type=merge -p '{"spec":{"desiredState":"Resident"}}'
kubectl -n llm-test get managedworkload dsv41-1214-tessera -w
```

First boot compiles DS41 kernels into `/kernels/ds41-1214`; startup can take
up to the 90-minute probe budget. Watch all four ranks:

```bash
kubectl -n llm-test get pods -l lane=dsv41-1214-tessera -w
kubectl -n llm-test logs deploy/dsv41-1214-tessera-head -f
```

### 5. Smoke test

```bash
kubectl -n llm-test port-forward svc/dsv41-1214-tessera-api 8000:8000
curl -s localhost:8000/v1/models
curl -s localhost:8000/v1/chat/completions -H 'Content-Type: application/json' -d '{"model":"deepseek-v4.1-flash","messages":[{"role":"user","content":"Write a haiku about a small computer."}],"max_tokens":256}'
```

## Initial serving profile (unmeasured)

| Knob | Value | Notes |
|---|---|---|
| TP / MoE | 4 / `--moe ep` | 384 experts spread across ranks |
| Sums | `--sums host` | safe pod-network baseline; ARX/RoCE later |
| Context | `--max-model-len 262144` | 256K per request |
| Slots | `--slots 8` | 8 x 256K = 2M tokens |
| KV | `--kv-dtype fp8 --kv-cache-tokens 2097152` | 2M-token pool |
| Batch rows | `--max-batch-rows 1024` | bounds workspace |
| Draft | off | add DSpark only after profiling |
| Weight streaming | off | do not enable under the 112Gi cgroup |
| Planner budget | `TESSERA_MEMORY=108G` | leaves ~16Gi outside cgroup |

If the planner rejects this profile, lower `--max-model-len`/`--slots` or
select a narrower manifest before considering any memory-budget increase. Do
not repeat the Ergo 111G/streaming experiments on this lane.

## Validation

```bash
kustomize build llm-test/conductor-workloads/workloads/dsv41-1214-tessera
kustomize build llm-test/conductor-workloads
```

CI renders every workload directory independently and runs kubeconform.

## Rollback / cleanup

- Demote the lane: patch `dsv41-1214-tessera` `desiredState` to `Standby`.
- The pull is additive and resumable; leave the cache in place.
- The image build is a one-shot Job; deleting it does not delete the image.
- To remove the lane entirely, remove its entry from
  `llm-test/conductor-workloads/kustomization.yaml` and delete this directory.