# Campfire Kimi-K3.1-Pro quantization

**Status (2026-12-01): Retired; cleanup in progress.** Campfire worker/download Jobs were removed from the `dev` Kustomization, but Argo still targets `main` at `9f9d368`, whose older manifests declare those Jobs and the active model PVC. The active download PVC is `llm-test/campfire-kimi-k31-models`; user approved deleting its contents and claim. No model data has been removed yet: a one-off cleanup Job could not start because cluster DNS/image pulls failed, and that Job was deleted. Do not resume Campfire workloads.

There is a **separate legacy claim** `campfire-kimi-k31/campfire-kimi-k31-models` (also Bound, 2 TiB, Retain). It has a different PV/volume identity and is not included in the active-PVC cleanup; do not delete it without separately confirming scope and checking its contents.

## Checkpoint and workload history

The completed checkpoint was Hugging Face `moonshotai/Kimi-K3.1-Pro`, revision `80aff651e9b2d2f5b9f70f92a0a7a77054418e16`; its verified identity was SHA-256 `fd60deec1f24953995872744cf085c3cdae261e73fd203046e5f74f6ee9d9c79`. The 96 safetensors shards totaled 1,561,293,160,568 bytes. Workers contributed accepted uploads, but stopped worker claims may remain held for up to 12 hours; never use account-wide claim release.

The Campfire API Secret and the project namespace/PriorityClass remain. This cleanup does not remove credentials, the legacy PVC, or the project namespace.

## Storage cleanup safety

The active claim is 2 TiB RWX on `juicefs-cache-sc` (`reclaimPolicy: Retain`), backed by the shared cache-tier JuiceFS filesystem `juicefs-mc-cache`. Its PV is `pvc-cde69a21-5638-4b75-8ed0-5d7670fb879e`, with the PVC-specific JuiceFS subPath of the same name. PVC deletion alone will **not** remove stored data. Clean only the contents mounted through this exact claim; never remove shared filesystem data or run filesystem-wide GC. After content removal, delete the PVC and its Released PV object; JuiceFS trash/background GC may delay physical object-store space reclamation.
