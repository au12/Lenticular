# syntax=docker/dockerfile:1.7
# Lenticular for Linux servers (Unraid and the like): the web UI, merging on the CPU, or on an
# NVIDIA GPU when the container runs with the NVIDIA runtime. One image for both.

ARG SWIFT_VERSION=6.1
ARG CUDA_VERSION=12.9.1
ARG CUDA_PACKAGE=12-9

# ---------------------------------------------------------------- FlashRaw (RAW decoding, Rust)
FROM rust:1-bookworm AS flashraw
WORKDIR /src
COPY scripts/build_flashraw.sh scripts/build_flashraw.sh
RUN bash scripts/build_flashraw.sh && cp -r Vendor /vendor

# ---------------------------------------------------------------- server (Swift)
FROM swift:${SWIFT_VERSION}-noble AS build
RUN apt-get update \
 && apt-get install -y --no-install-recommends libturbojpeg0-dev \
 && rm -rf /var/lib/apt/lists/*
# The server package uses the engine from its parent folder, which must be named "lenticular".
WORKDIR /src/lenticular
COPY Package.swift ./
COPY server/Package.swift server/Package.resolved server/
RUN cd server && swift package resolve
COPY Sources Sources
COPY server/Sources server/Sources
COPY server/Tests server/Tests
COPY --from=flashraw /vendor Vendor
RUN cd server \
 && swift build -c release --static-swift-stdlib --product lenticular-server \
 && install -D "$(swift build -c release --show-bin-path)/lenticular-server" /out/lenticular-server \
 && strip --strip-debug /out/lenticular-server

# ---------------------------------------------------------------- runtime
# Plain Ubuntu plus NVIDIA's NVRTC (which compiles the merge kernel for whatever GPU is there);
# the NVIDIA container runtime brings the host's driver in. libturbojpeg makes the previews.
FROM ubuntu:24.04
ARG CUDA_PACKAGE
ARG CUDA_VERSION
ARG VERSION=dev
ARG COMMIT=unknown
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && curl -fsSL --retry 5 -o /tmp/cuda-keyring.deb https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb \
 && dpkg -i /tmp/cuda-keyring.deb \
 && apt-get update \
 && apt-get install -y --no-install-recommends cuda-nvrtc-${CUDA_PACKAGE} libturbojpeg tzdata \
 && rm -f /usr/local/cuda-*/targets/*/lib/libnvrtc*.alt.so* \
 && echo "/usr/local/cuda-${CUDA_VERSION%.*}/targets/x86_64-linux/lib" > /etc/ld.so.conf.d/lenticular-cuda.conf && ldconfig \
 && apt-get purge -y curl && apt-get autoremove -y \
 && rm -rf /var/lib/apt/lists/* /tmp/cuda-keyring.deb
COPY --from=build /out/lenticular-server /usr/local/bin/lenticular-server
COPY web /app/web
COPY docker/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/lenticular-server \
 && mkdir -p /photos /output /config

ENV LENTICULAR_PHOTOS=/photos \
    LENTICULAR_OUTPUT=/output \
    LENTICULAR_CONFIG=/config \
    LENTICULAR_WEB=/app/web \
    LENTICULAR_PORT=8090 \
    LENTICULAR_GPU=auto \
    LENTICULAR_VERSION=${VERSION} \
    LENTICULAR_COMMIT=${COMMIT} \
    PUID=99 \
    PGID=100 \
    UMASK=022 \
    TZ=UTC \
    NVIDIA_VISIBLE_DEVICES=all \
    NVIDIA_DRIVER_CAPABILITIES=compute,utility \
    NVIDIA_DISABLE_REQUIRE=1

LABEL org.opencontainers.image.title="Lenticular" \
      org.opencontainers.image.description="Handheld super-resolution: merges RAW bursts into more detailed images. Web UI, CPU or NVIDIA GPU." \
      org.opencontainers.image.source="https://github.com/au12/lenticular" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${COMMIT}" \
      net.unraid.docker.icon="https://raw.githubusercontent.com/au12/lenticular/main/docs/icon-512.png" \
      net.unraid.docker.webui="http://[IP]:[PORT:8090]/"

EXPOSE 8090
VOLUME ["/config"]
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 CMD ["/usr/local/bin/lenticular-server", "health"]
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
