# router-tailscale Docker 版：直接复用 GitHub Release 的 tailscale-small 二进制，
# 不重新编译。VERSION 填官方版本号（如 v1.106.7），latest 拉最新 Release。
# 多架构：linux/amd64、linux/arm64、linux/arm/v7、linux/386
# （mips 没有对应的 Docker 平台，路由器继续用 Release 二进制 + tailscale-start.sh）
ARG VERSION=latest

FROM alpine:3.20 AS download
ARG VERSION
ARG TARGETARCH
ARG TARGETVARIANT
RUN apk add --no-cache curl ca-certificates
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) asset=x86_64 ;; \
      arm64) asset=arm64 ;; \
      arm)   asset=armv7 ;; \
      386)   asset=x86 ;; \
      *) echo "unsupported TARGETARCH=$TARGETARCH" >&2; exit 1 ;; \
    esac; \
    if [ "$VERSION" = "latest" ]; then \
      base="https://github.com/KudouShinnyan/router-tailscale/releases/latest/download"; \
    else \
      base="https://github.com/KudouShinnyan/router-tailscale/releases/download/router-tailscale-$VERSION"; \
    fi; \
    echo "downloading tailscale-small-$asset (VERSION=$VERSION)"; \
    curl -fL --retry 3 -o /tailscale-small "$base/tailscale-small-$asset"; \
    curl -fL --retry 3 -o /tailscale-small.sha256 "$base/tailscale-small-$asset.sha256"; \
    want=$(cut -d' ' -f1 < /tailscale-small.sha256); \
    got=$(sha256sum /tailscale-small | cut -d' ' -f1); \
    [ "$want" = "$got" ] || { echo "sha256 mismatch: want $want got $got" >&2; exit 1; }; \
    chmod +x /tailscale-small

FROM alpine:3.20
# 自有标签：RuiNyanRouter 的 Tailscale 卡片靠它认同机 Docker 版（认标签不认名字）
LABEL ruinyan.managed="true"
RUN apk add --no-cache ca-certificates
COPY --from=download /tailscale-small /usr/local/bin/tailscale-small
COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN ln -s tailscale-small /usr/local/bin/tailscale \
    && chmod +x /usr/local/bin/docker-entrypoint.sh \
    && mkdir -p /data
# 登录状态存 /data，挂 volume 后重启/升级不用重新授权
VOLUME /data
# SOCKS5 无认证：默认只在容器内监听，不 -p 发布就不会暴露到局域网/公网
EXPOSE 1055
ENV SOCKS5_ADDR=0.0.0.0:1055 \
    ADVERTISE_EXIT_NODE=1 \
    GOMEMLIMIT=64MiB
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
