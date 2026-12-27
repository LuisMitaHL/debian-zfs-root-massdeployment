# syntax=docker/dockerfile:1
FROM debian:trixie-slim AS build
ARG TANG_VERSION=v15

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates git meson ninja-build gcc libc6-dev pkg-config \
      libjose-dev libjansson-dev libhttp-parser-dev \
 && rm -rf /var/lib/apt/lists/*

RUN git clone --depth 1 --branch "${TANG_VERSION}" \
      https://github.com/latchset/tang.git /src

WORKDIR /src
RUN meson setup build --prefix=/usr --libexecdir=/usr/libexec -Dwerror=false \
 && ninja -C build \
 && DESTDIR=/out ninja -C build install

# Runtime rootfs: tangd + only the shared libraries it links against.
RUN mkdir -p /runtime/usr/bin /runtime/var/db/tang \
 && cp /out/usr/libexec/tangd /runtime/usr/bin/tangd \
 && for f in $(ldd /out/usr/libexec/tangd | awk '$3 ~ /^\// {print $3} $1 ~ /^\// {print $1}'); do \
      cp -L --parents "$f" /runtime; \
    done \
 && chown 10001:10001 /runtime/var/db/tang \
 && chmod 0750 /runtime/var/db/tang

FROM scratch
COPY --from=build /runtime/ /
USER 10001:10001
VOLUME ["/var/db/tang"]
EXPOSE 9090
ENTRYPOINT ["/usr/bin/tangd", "-l", "-p", "9090", "/var/db/tang"]
