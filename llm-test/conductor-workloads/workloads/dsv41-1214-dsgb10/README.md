# DeepSeek-V4.1-Flash-1214 (dsgb10 custom engine, TP=4)

Kubernetes/Conductor bundle for [`MiaAI-Lab/DeepSeek-V4.1-Flash-1214-4x-DGX-Sparks`](https://github.com/MiaAI-Lab/DeepSeek-V4.1-Flash-1214-4x-DGX-Sparks) at `277beedba39877b0e10c00121c728d6782bdf1d7` (v1.10, CUDA 13.5) serving `deepseek-ai/DeepSeek-V4.1-Flash-1214` (`8108c1f477ea07125394e8be834696f6f9b13cfe`).

## Runbook

1. **Build and push the arm64 image** (requires 32-48 GiB free on an arm64 node; builds with `nvidia/cuda:13.5.1-*-ubuntu24.04`):
   ```bash
   kubectl apply -k llm-test/conductor-workloads/workloads/dsv41-1214-dsgb10/image
   kubectl -n llm-test patch job dsv41-1214-dsgb10-image-build --type=merge -p '{"spec":{"suspend":false}}'
   kubectl -n llm-test logs -f job/dsv41-1214-dsgb10-image-build
   ```
   Pin the pushed `277beed-arm64` digest in `10-serving-tp4.yaml` (all 12 container/initContainer image lines). Existing `v1.5.1` `.dsw` and Engram outputs remain compatible — `prepare-v1` does not need to be re-run for `v1.5.1 -> v1.10`.

## v1.10 Notes

- **Switchless ring topology:** `DSGB10_RING_DIRECT` and `DSGB10_RING_RSBAL` are intentionally left unset because this cluster is wired as a switchless 4-node ring (`sextant -> chronometer -> octant -> astrolabe`).
- **CUDA 13.5 & Driver 620+:** The image builds against CUDA 13.5 (`CUDART_VERSION == 13050`, verified `sm_121a` `expf`), enabling batched D2D session copies (`cudaMemcpyBatchAsync`, automatic on CUDA 13.0+ drivers). Opt-in `DSGB10_GREEN_CTX=wq|sc2ov` requires Driver `620+`.
- **Vision startup order (`v1.9.1`):** `launch-rank.sh` starts and warms `vision_encoder.py` (with `MALLOC_ARENA_MAX=2` and `{"ping": true}` readiness check, falling back to TCP connect on pre-`v1.9.1` images) **before** launching `dsgb10_rank` to avoid unified-memory CUDA OOMs.

2. **Demote `ergo-tessera`** (frees all 4 DGX Spark GPUs for weight tiling and serving):
   ```bash
   kubectl -n llm-test patch managedworkload ergo-tessera --type=merge -p '{"spec":{"desiredState":"Standby"}}'
   ```

3. **Convert raw HF weights to `rank{0..3}.dsw` + Engram shards**:
   ```bash
   kubectl apply -k llm-test/conductor-workloads/workloads/dsv41-1214-dsgb10
   kubectl -n llm-test patch job dsv41-1214-dsgb10-prepare-v1 --type=merge -p '{"spec":{"suspend":false}}'
   kubectl -n llm-test logs -f job/dsv41-1214-dsgb10-prepare-v1
   ```

4. **Promote `dsv41-1214-dsgb10` in Conductor**:
   ```bash
   kubectl -n llm-test patch managedworkload dsv41-1214-dsgb10 --type=merge -p '{"spec":{"desiredState":"Resident"}}'
   kubectl -n llm-test get managedworkload dsv41-1214-dsgb10 -w
   ```

## Storage & Cache Ring Notes

- **Sequential weight load vs. per-token Engram random I/O:** The JuiceFS RDMA cache ring loads `rank{0..3}.dsw` (`72.38 GiB`) at ~`1.11 GB/s` (`~70 s`), and repeated-prompt prefill runs at `~860–920 tok/s`. However, `dsgb10` streams Engram n-gram cache misses per token using `io_uring` `O_DIRECT` small random `pread`s. Serving `RANK<r>_ENGRAM` directly over JuiceFS FUSE stalled decode at `~775 ms/row` (`TG: 1.2 tok/s`).
- **Current workaround:** `10-serving-tp4.yaml` stages each rank's own Engram shard (`engram_hashmap.bin`, `engram-l1-r{r}of4.bin`, `engram-l14-r{r}of4.bin`) to local NVMe (`/spill/engram`) in the `stage-engram` initContainer before `reclaim-vm-cache` drops page caches.
- **Future non-FUSE cache ring:** To get near-local-NVMe latency for random `O_DIRECT` workloads over the RDMA fabric without local staging, evaluate a non-FUSE data path (e.g., NVMe-oF / SPDK over RDMA, NBD/blk-mq, or a userspace `LD_PRELOAD` / RDMA-direct client that bypasses `/dev/fuse` context switches) alongside diagnosing `jfs-mount` cgroup memory spikes during burst reads.
