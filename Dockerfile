FROM ubuntu:24.04 AS build
ARG ZIG_VERSION=0.16.0
# Set by BuildKit to the platform being built (amd64 on a PC, arm64 on a
# Raspberry Pi 4/5 running a 64-bit OS).
ARG TARGETARCH
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl xz-utils build-essential libsqlite3-dev && rm -rf /var/lib/apt/lists/*
RUN case "${TARGETARCH:-amd64}" in \
      amd64) zig_arch=x86_64 ;; \
      arm64) zig_arch=aarch64 ;; \
      *) echo "DVBZig images are built for amd64 and arm64, not ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
  && curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-${zig_arch}-linux-${ZIG_VERSION}.tar.xz" | tar -xJ -C /opt \
  && ln -s "/opt/zig-${zig_arch}-linux-${ZIG_VERSION}/zig" /usr/local/bin/zig
WORKDIR /src
COPY build.zig build.zig.zon ./
COPY vendor ./vendor
COPY src ./src
COPY db ./db
# -Dcpu=baseline: without it Zig optimises for the build machine's CPU, and a
# binary built on a CI server with AVX-512 dies with SIGILL (exit 132) on an
# ordinary desktop CPU or a Raspberry Pi. Baseline runs on every x86-64 and
# arm64 machine.
# The browser TV player's WebAssembly decoder is built here too; the web
# stage copies it in (it lands in web/tv/public, as in a checkout).
RUN zig build test && zig build -Doptimize=ReleaseSafe -Dcpu=baseline && zig build wasm

FROM node:22-bookworm-slim AS web-build
WORKDIR /web
COPY web/package.json web/package-lock.json ./
RUN npm ci
COPY web ./
COPY --from=build /src/web/tv/public/dvbzig-decoder.wasm ./tv/public/
RUN npm run check && npm run build

FROM ubuntu:24.04
# tzdata lets TZ take effect: the daily guide refresh time is local time.
# openssl provides the TLS library and certificate tool for built-in HTTPS.
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends libsqlite3-0 tzdata openssl && rm -rf /var/lib/apt/lists/*
RUN useradd --system --uid 10001 --create-home dvbzig \
  && install -d -o dvbzig -g dvbzig /var/lib/dvbzig
COPY --from=build /src/zig-out/bin/dvbzig /usr/local/bin/dvbzig
# Lets the unprivileged service listen on a port below 1024 if DVBZIG_PORT asks
# for one. Set here, not in the build stage, because COPY drops file
# capabilities.
RUN apt-get update && apt-get install -y --no-install-recommends libcap2-bin \
  && setcap cap_net_bind_service=+ep /usr/local/bin/dvbzig \
  && apt-get purge -y libcap2-bin && apt-get autoremove -y && rm -rf /var/lib/apt/lists/*
COPY db /usr/share/dvbzig/db
COPY --from=web-build /web/dist /usr/share/dvbzig/web
# Starts as root only to sort out ownership and tuner groups, then drops to an
# ordinary user before DVBZig runs. `user:` still works and skips all of it.
COPY --chmod=0755 docker/entrypoint.sh /usr/local/bin/dvbzig-entrypoint
# DVBZIG_INSTALL tells the console to give Docker's update steps.
ENV DVBZIG_DATA_DIR=/var/lib/dvbzig \
    DVBZIG_INSTALL=docker \
    DVBZIG_WEB_DIR=/usr/share/dvbzig/web \
    DVBZIG_HTTP_PORT=6565 \
    TZ=Europe/London
VOLUME ["/var/lib/dvbzig"]
EXPOSE 6565/tcp 6443/tcp 65001/udp 1900/udp
# The image has no curl; bash's /dev/tcp is enough to ask for /healthz on
# whatever port and address the container was configured with.
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD ["/bin/bash", "-c", "exec 3<>/dev/tcp/${DVBZIG_BIND_ADDRESS:-127.0.0.1}/${DVBZIG_HTTP_PORT:-6565} && printf 'GET /healthz HTTP/1.0\\r\\n\\r\\n' >&3 && grep -q '^ok' <&3"]
ENTRYPOINT ["/usr/local/bin/dvbzig-entrypoint"]
