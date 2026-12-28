#!/bin/sh
# Docker 版入口：用户态网络跑 tailscale-small（不建 TUN、不需要 --privileged /
# --cap-add=NET_ADMIN），再 tailscale up 广播 exit node（默认开）。
# 首次运行授权链接打到容器日志：docker logs -f router-tailscale
# 环境变量（与 tailscale-start.sh 同名同义）：
#   ADVERTISE_EXIT_NODE=0        关 exit node 广播（默认开）
#   ADVERTISE_ROUTES=192.168.1.0/24  广播子网路由（默认关；容器桥接网络下
#                                到不了局域网，要用子网路由请加 --network host）
#   TAILSCALE_HOSTNAME=名字       设备显示名
#   ACCEPT_DNS=true|false        MagicDNS 接受开关（默认跟随账号）
#   SOCKS5_ADDR=0.0.0.0:1055     SOCKS5 地址，设空关闭。无认证，
#                                不要 -p 发布到公网/不可信局域网
#   TS_AUTHKEY=tskey-...         可选：免交互授权（自己保管，别写进公开仓库）
set -eu

STATE_DIR="${STATE_DIR:-/data}"
SOCKET="/tmp/tailscaled.sock"
mkdir -p "$STATE_DIR"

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
[ -n "${TAILSCALE_HOSTNAME:-}" ] && UP_ARGS="$UP_ARGS --hostname=$TAILSCALE_HOSTNAME"
[ -n "${TS_AUTHKEY:-}" ] && UP_ARGS="$UP_ARGS --authkey=$TS_AUTHKEY"
echo "[router-tailscale] tailscale up (first run: open the login URL below to authorize)"
# shellcheck disable=SC2086
tailscale --socket="$SOCKET" up $UP_ARGS
echo "[router-tailscale] up done; approve exit node / subnet routes in the Tailscale admin console if pending"

wait "$DAEMON_PID"
