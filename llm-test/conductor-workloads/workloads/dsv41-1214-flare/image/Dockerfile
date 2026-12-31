# Minimal native arm64 serving image for NVIDIA Hyperflare (v0.8.1).
# Uses the official signed release binary (zero Python, zero torch, zero compile)
# plus libibverbs/RDMA userland for ConnectX-7 RoCEv2 serving on DGX Spark (GB10).
FROM debian:trixie-slim

ARG FLARE_VERSION=v0.8.1
ARG FLARE_TARBALL=flare-linux-arm64.tgz
ARG FLARE_SHA256=422e25e4d41f698fc12e5e570cb09e25da1b4a17bff0e1f27598278614d38909

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates curl tar gzip libgcc-s1 libibverbs1 ibverbs-providers python3 \
    && curl -fsSL "https://github.com/NVIDIA/hyperflare-inference/releases/download/${FLARE_VERSION}/${FLARE_TARBALL}" \
        -o /tmp/flare.tgz \
    && echo "${FLARE_SHA256}  /tmp/flare.tgz" | sha256sum -c - \
    && mkdir -p /tmp/flare-extract /usr/share/doc/flare \
    && tar -xzf /tmp/flare.tgz -C /tmp/flare-extract \
    && install -Dm755 /tmp/flare-extract/flare/flare /usr/local/bin/flare \
    && cp -r /tmp/flare-extract/flare/LICENSE /tmp/flare-extract/flare/NOTICE \
        /tmp/flare-extract/flare/THIRD_PARTY_NOTICES.md /tmp/flare-extract/flare/licenses \
        /usr/share/doc/flare/ \
    && rm -rf /tmp/flare.tgz /tmp/flare-extract /var/lib/apt/lists/* \
    && flare --version

EXPOSE 8000 29800
STOPSIGNAL SIGTERM
ENTRYPOINT ["/usr/local/bin/flare"]
CMD ["--help"]
