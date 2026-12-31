# Native arm64 image for MiaAI-Lab/DeepSeek-V4.1-Flash-1214-4x-DGX-Sparks (dsgb10 engine, v1.10 / CUDA 13.5).
# Builds:
#   - C++/CUDA engine & weight tools (dsgb10_rank, dsw_convert, dsw_verify, dsw_load, engram_pack) for sm_121a (GB10)
#   - Rust HTTP frontend (dsfront)
#   - Python vision side-encoder runtime (torch, numpy, pillow, safetensors, av)
# CUDA 13.5 matches kVerifiedExpfToolkit (CUDART_VERSION == 13050) and enables Driver 620+ green contexts (opt-in)
# and batched D2D session copies (cudaMemcpyBatchAsync, on by default on CUDA 13.0+ drivers).
ARG CUDA_DEVEL_IMAGE=nvidia/cuda:13.5.1-devel-ubuntu24.04
ARG CUDA_RUNTIME_IMAGE=nvidia/cuda:13.5.1-runtime-ubuntu24.04

FROM ${CUDA_DEVEL_IMAGE} AS engine-builder
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential cmake ninja-build git ca-certificates libibverbs-dev python3 \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY . .
RUN cmake -S ds41f-4xgx10-switchless/engine -B /build/engine -G Ninja \
    -DCMAKE_CUDA_COMPILER=/usr/local/cuda/bin/nvcc \
    -DDSGB10_RANKS=4 \
    && cmake --build /build/engine --target dsgb10_rank dsw_convert dsw_verify dsw_load engram_pack -j"$(nproc)"

FROM rust:1.86-bookworm AS front-builder
WORKDIR /src
COPY ds41f-4xgx10-switchless/frontend /src/frontend
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/frontend/target \
    cd /src/frontend && cargo build --release --bin dsfront \
    && cp target/release/dsfront /usr/local/bin/dsfront

FROM ${CUDA_RUNTIME_IMAGE} AS runtime
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates libibverbs1 ibverbs-providers python3 python3-pip python3-venv \
    && rm -rf /var/lib/apt/lists/*

# Vision side-encoder venv (optional at runtime via VISION=1).
RUN python3 -m venv /opt/vision-venv \
    && /opt/vision-venv/bin/pip install --no-cache-dir --default-timeout=300 --retries 5 --upgrade pip \
    && /opt/vision-venv/bin/pip install --no-cache-dir --default-timeout=300 --retries 5 torch numpy pillow safetensors av

RUN mkdir -p /opt/dsgb10/bin /opt/dsgb10/engram /opt/dsgb10/vision /opt/dsgb10/stack4
COPY --from=engine-builder /build/engine/server/dsgb10_rank /opt/dsgb10/bin/dsgb10_rank
COPY --from=engine-builder /build/engine/weights/dsw_convert /opt/dsgb10/bin/dsw_convert
COPY --from=engine-builder /build/engine/weights/dsw_verify /opt/dsgb10/bin/dsw_verify
COPY --from=engine-builder /build/engine/weights/dsw_load /opt/dsgb10/bin/dsw_load
COPY --from=engine-builder /build/engine/engram/engram_pack /opt/dsgb10/bin/engram_pack
COPY --from=front-builder /usr/local/bin/dsfront /opt/dsgb10/bin/dsfront

COPY ds41f-4xgx10-switchless/engine/engram/py/make_hashmap_stdlib.py /opt/dsgb10/engram/make_hashmap_stdlib.py
COPY ds41f-4xgx10-switchless/tools/vision/ /opt/dsgb10/vision/
COPY ds41f-4xgx10-switchless/tools/stack4/cfmlp_cml.bin /opt/dsgb10/stack4/cfmlp_cml.bin

ENV PATH="/opt/dsgb10/bin:${PATH}"
WORKDIR /opt/dsgb10
