# DeepSeek-V4.1-Flash-1214 (NVIDIA Hyperflare v0.8.1, TP=4)

Kubernetes/Conductor bundle for serving [`local-inference-lab/DeepSeek-V4.1-Flash-1214-FLARE`](https://huggingface.co/local-inference-lab/DeepSeek-V4.1-Flash-1214-FLARE) (`gb10` revision `55111f629c89355fb364ed3d5d5dd627787b4921`, deployment `gb10-tp4-cluster`) with [`NVIDIA/hyperflare-inference`](https://github.com/NVIDIA/hyperflare-inference) `v0.8.1` on the 4× DGX Spark switchless ring (`sextant` → `chronometer` → `octant` → `astrolabe`).

> Image digest pinned (`@sha256:c1027bf9a4fb39700684d437d8f67af800a059979f4dc22db57f07b21089ada9`) and wired into `llm-test/conductor-workloads/kustomization.yaml` (no `desiredState` in Git, so ArgoCD registers it dormant until promoted).

## Runbook

1. **Build and push the minimal arm64 runtime image** (wraps the official SHA256-verified `v0.8.1` tarball — fast, ~200 MB):
   ```bash
   kubectl apply -k llm-test/conductor-workloads/workloads/dsv41-1214-flare/image
   kubectl -n llm-test patch job dsv41-1214-flare-image-build --type=merge -p '{"spec":{"suspend":false}}'
   kubectl -n llm-test logs -f job/dsv41-1214-flare-image-build
   ```
   Pin the pushed `@sha256:<digest>` in `05-dsv41-1214-flare-download.yaml` and `10-serving-tp4.yaml` (12 image references).

2. **(Optional) Encrypt rank-control rendezvous traffic:**
   ```bash
   openssl rand -hex 32 | tr -d '\n' > /tmp/rv.key
   kubectl -n llm-test create secret generic dsv41-1214-flare-rendezvous --from-file=rv.key=/tmp/rv.key
   rm -f /tmp/rv.key
   ```
   If omitted, ranks log a warning and use plaintext TCP rendezvous on the isolated `172.16.4.x` network.

3. **(Optional) Pre-warm the shared HF cache** (`~481 GiB` on `model-cache-ephemeral-v2`):
   ```bash
   kubectl apply -k llm-test/conductor-workloads/workloads/dsv41-1214-flare
   kubectl -n llm-test patch job dsv41-1214-flare-download-v1 --type=merge -p '{"spec":{"suspend":false}}'
   kubectl -n llm-test logs -f job/dsv41-1214-flare-download-v1
   ```
   If skipped, each rank's `stage-rank-core` initContainer downloads only its own `~135 GiB` TP4 closure directly to `/var/lib/flare-stage/cores` in parallel on first start.

4. **Demote competing DGX Spark workloads and promote in Conductor:**
   ```bash
   kubectl apply -k llm-test/conductor-workloads/workloads/dsv41-1214-flare
   kubectl -n llm-test patch managedworkload dsv41-1214-flare --type=merge -p '{"spec":{"desiredState":"Resident"}}'
   kubectl -n llm-test get managedworkload dsv41-1214-flare -w
   ```

## Design Notes

- **JuiceFS gcache ring storage:** Mounts `model-cache-ephemeral-v2` (550 GB/node = 2.2 TB LRU pool across the 4 Sparks over 200G CX7 RDMA) directly at `/models` instead of duplicating `~135 GiB`/rank onto local `hostPath`. `05-dsv41-1214-flare-download-v1` (or rank 0 on first boot) populates `/models/dsv41-1214-flare/cores` once; older blocks are evicted LRU automatically. Pair with the `juicefs` `MsgBlockRangeReq` fix so sub-block random Engram lookups hit peer RDMA cache instead of falling through to Garage S3.
- **Switchless ring transport:** Uses `--roce-ring --roce-proxy` (neighbor QPs + pure-Rust CPU relay — no host `tc flower` setup required). To switch to hardware hairpin later, run `scripts/setup_cx7_hairpin_ring.sh --apply` on all 4 Sparks and replace `--roce-proxy` with `--roce-hairpin`.
- **Engram / KV profiles:** Defaults to the low-latency hybrid profile (`--embedding-table-storage disk --embedding-table-resident-scales --embedding-table-cache-size 25GiB --embedding-table-workers 4 --kv-cache-limit memory --memory-limit=-10G`, `1.36M` KV). Switch to `2GiB` + `-8G` for `~31M` disk-backed KV.
- **Publisher verification:** Pins the exact `Local Inference Lab, Inc.` Ed25519 key (`937c0143f6856d3ee8ad164f62e3d804bd825d7a8750d0accb9a5849f703a8c1`) from `gb10/publisher.json`.
- **Endpoints:** OpenAI (`/v1/chat/completions`, `/v1/completions`, `/v1/responses`), Anthropic (`/v1/messages`, `/v1/messages/count_tokens`), **System One (`/v1/systemone`)**, and **vLLM Decisions (`/v1/decisions`)** are all served on port `8000` under model name `DeepSeek-V4.1-Flash` (health at `/health`, metrics at `/metrics`).
  - Note: `/v1/systemone` and `/v1/decisions` require a core declaring `logprob_token_ids` (check `GET /v1/model/info` once live; standard exported text cores include it by default).
  - Note: `gb10-tp4-cluster` fixes sampling defaults to `temperature=1.0`, `top_p=1.0`, `top_k=-1` (`temperature=0.0` is clamped to `1.0`).
