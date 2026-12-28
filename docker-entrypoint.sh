#!/bin/sh
# Docker 版入口：用户态网络跑 tailscale-small（不建 TUN、不需要 --privileged /
# --cap-add=NET_ADMIN），再 tailscale up 广播 exit node（默认开）。
# 首次运行授权链接打到容器日志：docker logs -f router-tailscale
# 环境变量（与 tailscale-start.sh 同名同义）：
#   ADVERTISE_EXIT_NODE=0        关 exit node 广播（默认开）
#   ADVERTISE_ROUTES=192.168.1.0/24  广播子网路由（默认关；容器桥接网络下
#                                到不了局域网，要用子网路由请加 --network host）
#   TAILSCALE_HOSTNAME=名字       设备显示名（不设时新装默认
#                                ruinyan-tailscale-docker-xxxx，老安装不改名）
#   TAILSCALE_RENAME_HOSTNAME=名字|auto
#                                一次性改名：设上并重建容器生效一次，
#                                之后同值不再重复改（可留在 compose 里）
#   ACCEPT_DNS=true|false        MagicDNS 接受开关（默认跟随账号）
#   SOCKS5_ADDR=0.0.0.0:1055     SOCKS5 地址，设空关闭。无认证，
#                                不要 -p 发布到公网/不可信局域网
#   TS_AUTHKEY=tskey-...         可选：免交互授权（自己保管，别写进公开仓库）
set -eu

STATE_DIR="${STATE_DIR:-/data}"
SOCKET="/tmp/tailscaled.sock"
mkdir -p "$STATE_DIR"
HOSTNAME_FILE="$STATE_DIR/hostname"
HOSTNAME_PENDING="$STATE_DIR/hostname.pending"
RENAME_MARKER="$STATE_DIR/rename-applied"

random_suffix() {
    s=$(od -An -N2 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
    [ -n "$s" ] || s=$(printf '%04x' $(( ($$ + $(date +%s 2>/dev/null || echo 0)) % 65536 )))
    echo "$s"
}
valid_hostname() {
    h="$1"
    [ "${#h}" -ge 1 ] && [ "${#h}" -le 63 ] || return 1
    case "$h" in -*|*-) return 1 ;; *[!a-z0-9-]*) return 1 ;; esac
    return 0
}

# 这次 up 带不带 --hostname：
# TAILSCALE_HOSTNAME 指定 > 一次性改名 > 待生效名 > 首次安装生成推荐名
# > 老安装不带（默认不改名，升级镜像不会突然改名）
UP_HOSTNAME=""
RENAME_VALUE=""
if [ -n "${TAILSCALE_HOSTNAME:-}" ]; then
    if [ "$TAILSCALE_HOSTNAME" = "default" ]; then
        UP_HOSTNAME=$(hostname 2>/dev/null | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9-]/-/g; s/^-*//; s/-*$//')
    else
        UP_HOSTNAME=$(echo "$TAILSCALE_HOSTNAME" | tr 'A-Z' 'a-z')
    fi
elif [ -n "${TAILSCALE_RENAME_HOSTNAME:-}" ]; then
    RENAME_VALUE="$TAILSCALE_RENAME_HOSTNAME"
    applied=$(cat "$RENAME_MARKER" 2>/dev/null || true)
    if [ "$applied" != "$RENAME_VALUE" ]; then
        if [ "$RENAME_VALUE" = "auto" ]; then
            suffix=""
            if [ -f "$HOSTNAME_FILE" ]; then
                suffix=$(sed -n 's/^ruinyan-tailscale-docker-\([0-9a-f]*\)$/\1/p' "$HOSTNAME_FILE")
            fi
            [ -n "$suffix" ] || suffix=$(random_suffix)
            UP_HOSTNAME="ruinyan-tailscale-docker-$suffix"
        elif [ "$RENAME_VALUE" = "default" ]; then
            UP_HOSTNAME=$(hostname 2>/dev/null | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9-]/-/g; s/^-*//; s/-*$//')
        else
            UP_HOSTNAME=$(echo "$RENAME_VALUE" | tr 'A-Z' 'a-z')
        fi
        echo "$UP_HOSTNAME" > "$HOSTNAME_PENDING"
    fi
elif [ -f "$HOSTNAME_PENDING" ]; then
    UP_HOSTNAME=$(cat "$HOSTNAME_PENDING")
elif [ ! -f "$STATE_DIR/state" ] && [ ! -f "$HOSTNAME_FILE" ]; then
    UP_HOSTNAME="ruinyan-tailscale-docker-$(random_suffix)"
    echo "$UP_HOSTNAME" > "$HOSTNAME_PENDING"
    echo "[router-tailscale] first install, device name: $UP_HOSTNAME"
fi
if [ -n "$UP_HOSTNAME" ] && ! valid_hostname "$UP_HOSTNAME"; then
    echo "[router-tailscale] invalid hostname: $UP_HOSTNAME" >&2
    exit 1
fi

SOCKS_ARG=""
# SOCKS5_ADDR 未设置用默认，显式设空 = 关闭
SOCKS5_ADDR="${SOCKS5_ADDR-0.0.0.0:1055}"
if [ -n "$SOCKS5_ADDR" ] && tailscale-small --help 2>&1 | grep -q "socks5-server"; then
    SOCKS_ARG="--socks5-server=$SOCKS5_ADDR"
fi

echo "[router-tailscale] starting tailscaled (userspace-networking${SOCKS_ARG:+, socks5=$SOCKS5_ADDR})"
# shellcheck disable=SC2086
GOMEMLIMIT="${GOMEMLIMIT:-64MiB}" GOGC="${GOGC:-50}" \
    tailscale-small --tun=userspace-networking $SOCKS_ARG \
    --state="$STATE_DIR/state" --socket="$SOCKET" &
DAEMON_PID=$!
trap 'kill -TERM "$DAEMON_PID" 2>/dev/null || true' TERM INT

i=0
while [ ! -S "$SOCKET" ]; do
    kill -0 "$DAEMON_PID" 2>/dev/null || { echo "[router-tailscale] tailscaled exited early" >&2; exit 1; }
    i=$((i + 1))
    [ "$i" -lt 30 ] || { echo "[router-tailscale] socket not ready" >&2; exit 1; }
    sleep 1
done

UP_ARGS=""
[ "${ADVERTISE_EXIT_NODE:-1}" = "1" ] && UP_ARGS="$UP_ARGS --advertise-exit-node"
[ -n "${ADVERTISE_ROUTES:-}" ] && UP_ARGS="$UP_ARGS --advertise-routes=$ADVERTISE_ROUTES"
[ -n "${ACCEPT_DNS:-}" ] && UP_ARGS="$UP_ARGS --accept-dns=$ACCEPT_DNS"
[ -n "$UP_HOSTNAME" ] && UP_ARGS="$UP_ARGS --hostname=$UP_HOSTNAME"
[ -n "${TS_AUTHKEY:-}" ] && UP_ARGS="$UP_ARGS --authkey=$TS_AUTHKEY"
echo "[router-tailscale] tailscale up (first run: open the login URL below to authorize)"
# shellcheck disable=SC2086
tailscale --socket="$SOCKET" up $UP_ARGS
echo "[router-tailscale] up done; approve exit node / subnet routes in the Tailscale admin console if pending"

# 改名/首装名生效后落档；一次性改名记标记，同值重建不再重复改
if [ -f "$HOSTNAME_PENDING" ]; then
    mv "$HOSTNAME_PENDING" "$HOSTNAME_FILE"
elif [ -n "${TAILSCALE_HOSTNAME:-}" ]; then
    echo "$UP_HOSTNAME" > "$HOSTNAME_FILE"
fi
[ -n "$RENAME_VALUE" ] && echo "$RENAME_VALUE" > "$RENAME_MARKER"

wait "$DAEMON_PID"
