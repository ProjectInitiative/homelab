# DeepSeek-V4.1-Flash-1214 (dsgb10 custom engine, TP=4)

Kubernetes/Conductor bundle for [`MiaAI-Lab/DeepSeek-V4.1-Flash-1214-4x-DGX-Sparks`](https://github.com/MiaAI-Lab/DeepSeek-V4.1-Flash-1214-4x-DGX-Sparks) at `cc3154426269fea497710af7cf9ddf222212f0c3` (v1.5.1) serving `deepseek-ai/DeepSeek-V4.1-Flash-1214` (`8108c1f477ea07125394e8be834696f6f9b13cfe`).

## Runbook

1. **Build and push the arm64 image** (requires 32-48 GiB free on an arm64 node):
   ```bash
   kubectl apply -k llm-test/conductor-workloads/workloads/dsv41-1214-dsgb10/image
   kubectl -n llm-test patch job dsv41-1214-dsgb10-image-build --type=merge -p '{"spec":{"suspend":false}}'
   kubectl -n llm-test logs -f job/dsv41-1214-dsgb10-image-build
   ```
   Pin the pushed digest in `06-dsv41-1214-prepare.yaml` and `10-serving-tp4.yaml`.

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
