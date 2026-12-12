# ergo-tessera — Phase 2b: upstream recipe config (exlr8-2p5, EP over RoCE, 512K/6 slots)

**Status: Argo synced revision `078120c` with script-rev 19/cohort 19. All ranks reached `sums over arx (2 lanes)` on the expected GID-3 ring; `IPC_LOCK` cleared the `reg_mr` failure. The model loader then exited all four ranks (exit 1): layers 2–63 report their `.index.safetensors` files lack k2p5 metadata. Pull v5 fetched weights + manifest but omitted the 63 updated index files, leaving b80b widths (`2,3,4`) instead of bea34766 (`2.5,3.0`). A read-only PVC check confirms only the new snapshot's index entries point into b80b; pull v6 replaces those entries in the new snapshot and gates for 63 indexes / 56 with k2.5 metadata, preserving b80b. After it completes, restart under a new cohort; readiness/inference remain pending.**
The live lane is still k3/TP=4/32K×2. This change moves it to the `exlr8-2p5` mixed-width manifest (2.5-bit),
`moe ep` (expert-parallel over the C7 fabric), `sums arx --ring mlx5_0:3,mlx5_2:3/mlx5_1:3,mlx5_3:3 --sum-wire fp8` (two-rail RDMA collectives),
`--max-model-len 524288 --slots 6` with the dynamic KV pool. The engine budget is capped at
108 GiB with a 112 GiB Kubernetes memory limit per rank; CPU is capped at 6. Speculative
drafting is deferred because adaptive draft runners may each instantiate their own memory
budget. Same checkpoint repo, newer revision `bea34766` adds the 2p5 manifest + k2/k2p5 files.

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
| `--draft` | none | deferred for memory safety |
| `--reuse-prefix` | not set | `true` |
| `TESSERA_MEMORY` | `104G` | `108G` planner budget; `112Gi` container hard limit |
| Engine | v0.6.10-fork | same fork (patience + flag + EINTR fixes carry) |

### memguard
`tesserax` kill pattern carries forward (already deployed).

### litellm
The `dgx-spark` model entry needs `max_input_tokens` updated from 28672 to ~507904
(512K minus headroom). The `max_model_len` the backend serves will be 524288.

### Model staging
The one-shot `08-model-stage-local-2p5.yaml` creates `/models-local/ergo-2p5` on all four
DGX nodes by hard-linking the existing local dense/tokenizer stage, copying the 2p5
manifest, and linking experts back to the model-cache PVC. All four stage Jobs completed.
The k2/k2p5 experts are served by the shared model-cache ring.

## Rollout

1. 2p5 pull completed with gates k2=31/31, k2p5=56/56, manifest present; cache PVC expanded to 4Ti after quota exhaustion.
2. Four `ergo-2p5` node-local stage Jobs completed.
3. The initial rollout found ARX requires `--verbs` or `--ring`. `--verbs mlx5_0` returned CLI usage: Tessera's automatic GID selection filters on `device/net`, which is empty in the pod-visible sysfs. A CLI probe confirmed explicit GID `3` parses; it is RoCE v2 on all four devices on all nodes. The physical ring is sextant → chronometer → octant → astrolabe → sextant, with rails `mlx5_0/2` toward the previous rank and `mlx5_1/3` toward the next. Required node affinity pins those ranks (Argo ignores Deployment `nodeSelector`), and each requests `rdma/hca_shared_devices`. Script-rev 16 added stable unique peer discovery; rev 17 added a shared cohort epoch. Host-network TCP timed out for non-adjacent ranks, so rev 18 moved rank-control sockets to CNI Pod IPs while retaining the direct HCA/GID3 data ring. Rev 19 adds `IPC_LOCK`; all four ranks now establish the two-lane ARX link (50 GB/s inferred). The next loader failure was stale per-layer indexes: pull v5 omitted `*.index.safetensors`, so the 2p5 snapshot inherited b80b widths 2/3/4. At bea34766, layer 2's index advertises 2.5/3.0; 56 of the 62 index files for layers 2–63 include 2.5. Pull v6 fetches those updated files and validates their metadata before marking complete. Afterward, bump cohort/script rev for a deliberate group restart. `--reads direct` replaces deprecated `TESSERA_READS`.
4. New manifest invalidates kernel plans; first load compiles. Qualify health and a bounded request before routing traffic.
