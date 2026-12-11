# ergo-tessera — Phase 2b: upstream recipe config (exlr8-2p5, EP over RoCE, 512K/6 slots)

**Status: 2p5 pull staged + serving config update.** The lane is stable at k3/TP=4/32K×2.
This PR moves it to the upstream recipe config: `exlr8-2p5` mixed-width manifest (2.5-bit),
`moe ep` (expert-parallel over the C7 fabric), `sums arx --sum-wire fp8` (RDMA collectives),
`--max-model-len 524288 --slots 6` with the dynamic KV pool. Same checkpoint repo, newer
revision `bea34766` adds the 2p5 manifest + k2/k2p5 expert files.

## What changed

### 05c-model-pull-2p5.yaml (new)
Pulls the k2 (31 files, ~67 GB) + k2p5 (56 files, ~183 GB) expert files + the
`exlr8-manifest-exlr8-2p5.json` from checkpoint revision `bea34766`. Symlinks the
existing k3/k4/dense/manifests files from the old snapshot. Receipt-gated.
NOT in the kustomization — the operator applies it by hand.

### 10-serving-tp4.yaml → 10-serving-ep4.yaml (renamed)
The serving config switches to the upstream recipe:

| Setting | Old (k3/TP=4) | New (2p5/EP=4) |
|---|---|---|
| `--manifest` | `k3` | `exlr8-2p5` |
| `--moe` | `tp` | `ep` |
| `--sums` | `host` | `arx --sum-wire fp8` |
| `--max-model-len` | `32768` | `524288` |
| `--slots` | `2` | `6` |
| `--draft` | none | `auto` |
| `--reuse-prefix` | not set | `true` |
| `TESSERA_MEMORY` | `104G` | `120G` (hard cap — queues admission) |
| Engine | v0.6.10-fork | same fork (patience + flag + EINTR fixes carry) |

### memguard
`tesserax` kill pattern carries forward (already deployed).

### litellm
The `dgx-spark` model entry needs `max_input_tokens` updated from 28672 to ~507904
(512K minus headroom). The `max_model_len` the backend serves will be 524288.

### Model staging
The node-local stage (`/models-local/ergo-k3`) carries the dense/vocab load-phase
files. The exlr8-2p5 manifest needs the same dense files but may reference different
expert indices. The warm ring carries the k3/k4 expert files; the k2/k2p5 files need
warming after the pull.

## Rollout

1. Apply the 05c pull Job → wait for the 2p5 receipt (~45 min)
2. Merge this PR → Argo syncs conductor-workloads → script-rev 12 rolls pods
3. Kernel cache invalidates (new manifest = new plan shapes) → first load compiles
4. Join with 1800s patience → serve at 512K/6 slots
