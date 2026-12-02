# ergo-tessera — staged prep lane for Amazon Ergo on the tessera engine

**Status: PLUMBING ONLY — DO NOT ACTIVATE.** Amazon's Ergo exlr8 quant does not
exist yet (campfire job [`ergo-mul1`](https://campfire.kindlingai.dev/jobs/ergo-mul1)
is still encoding; the release lands on Hugging Face once encoding completes).
Everything in this directory is the download + compile plumbing, deliberately
shaped after `glm53-exlr8-k4`: when the weights land, activation is a pin swap
plus un-suspending two Jobs — no new design work.

## Why this engine lane is different

Tessera (Kindling AI's `tesserax`) **compiles an engine per model per GPU**: at
load it lowers the model graph into a plan of kernel launches and JIT-compiles
CUDA kernels (NVRTC + ptxas) for the exact (model, arch, TP) shape. Two
consequences the plumbing must respect:

1. **Weights + compile are separable steps.** The weights pull (05) can run
   the moment the release lands; the kernel compile/warm (10) additionally
   needs a real GB10 GPU and produces a reusable artifact.
2. **The compiled kernel cache is durable state.** `TESSERA_KERNEL_CACHE`
   persists compiled plans; without a shared cache every serving pod
   recompiles on start (slow, and big trellis kernels are known to be
   ptxas-heavy). This lane provisions the shared cache PVC now so the future
   serving manifests just mount it.

## Immutable pins (placeholders until release)

| Item | Pin |
|---|---|
| Checkpoint | `ETSERAO_REPO @ ETSERAO_REV` — **sentinel placeholder**, fill from the campfire job page |
| Engine | `tesserax` v0.4.18 (crates.io `tessera-engine` 0.4.18) — pin an image digest before any run |
| Kernel cache | PVC `tessera-kernel-cache` (JuiceFS RWX, 40 Gi) |
| API shape (future) | OpenAI-compatible; tessera `serve --port` (default 8080; house convention is 8000) |

## Files

- `05-model-pull.yaml` — suspended-in-Git Job, generic `model-cache-puller`
  pulling the exlr8 checkpoint onto the shared `model-cache` PVC: manifests,
  dense, TP4 index slices, all K4 experts, hash files. Resumable `.part`
  semantics. The receipt check fails fast (exit 78) while the pin is still the
  `ETSERAO_*` placeholder, so nobody can accidentally "run" it before the
  release exists. Verification: metadata present, manifest width sanity, and
  every downloaded file checked against its `hashes/*.sha256`.
- `10-kernel-cache-warm.yaml` — suspended-in-Git Job + `tessera-kernel-cache`
  PVC. Runs on a DGX Spark with a GPU: `tesserax check-kernels` (offline
  compile of every planned kernel for the arch; catches ptxas failures early),
  then one tiny `serve` load (`--layers 1`, 8k context) purely to drive
  lowering + calibration, writing the warm cache. Gates: weights receipt and
  a real `GB10` device.
- `kustomization.yaml` — renders both Jobs + the PVC only. **No serving
  manifests, no ManagedWorkload** until the quant is verified end-to-end by
  hand (see Deferred).

## Activation runbook (once the release lands)

1. Fill the pin: replace `ETSERAO_REPO` / `ETSERAO_REV` in both Jobs from the
   release the campfire job page links (watch for the file naming: mul1
   codebook at K2/K3/K4 widths; decide the width profile before un-suspending
   — K4-only is the safest first profile, mirroring glm53-exlr8-k4).
2. Size reality check: Ergo is a 1.1T-param MoE (55B active). Confirm the
   chosen width profile's TP4 slice actually fits 4×128 GB unified memory
   before pulling 1 TiB-class weights into a 3 TiB shared PVC — coordinate
   with the tensorfold-v14 snapshot retention note.
3. Build/pin the tessera image digest (see Image, below) and set it in
   `10-kernel-cache-warm.yaml`.
4. Un-suspend the pull (single line):

```bash
kubectl -n llm-test patch job ergo-tessera-cache-pull-v1 --type=merge -p '{"spec":{"suspend":false}}'
```

5. When the pull receipt appears, un-suspend the warm job (needs a free spark
   GPU; the dgx-spark pool is Conductor-managed — coordinate with residency):

```bash
kubectl -n llm-test patch job ergo-tessera-kernel-warm-v1 --type=merge -p '{"spec":{"suspend":false}}'
```

6. Serving manifests + ManagedWorkload come later, as a separate PR, once the
   upstream ergo recipe exists (recipes land in `examples/recipes/` +
   the Supported Models table in the tessera README) and a manual smoke on a
   spark node passes. Expected shape: TP4 DeploymentSet (worker×3 start-order
   10, head start-order 20) on `poolRef: dgx-spark`, qualification on
   `/v1/models`, kernel-cache + model-cache mounted.

## Image

The warm Job needs a `tesserax` image for linux/arm64 (GB10). Upstream ships an
installer script (`curl -LsSf https://tessera.kindlingai.dev/install | sh`) and
the repo is 100% Rust. Build one the same way `campfire-exlr8-quant-arm64-build.yaml`
builds its launcher image — installer URL pinned and SHA-256-verified in the
Dockerfile, pushed to the in-cluster registry, digest-pinned here. Until that
digest exists, the Job's `image:` digest is a placeholder and the Job stays
suspended; both placeholders (checkpoint + image) are covered by the gate in
`05-model-pull.yaml` and the `@sha256:TESSERA_IMAGE_DIGEST` sentinel.

## CI

This directory renders under the per-workload validation gate
(`.github/workflows/validate-conductor-workloads.yaml`): kustomize build +
kubeconform per workload dir, so a malformed manifest here can never freeze
the whole conductor-workloads app.
