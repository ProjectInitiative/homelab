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
