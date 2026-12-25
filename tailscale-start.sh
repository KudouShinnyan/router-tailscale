#!/bin/sh
# 支持 SSH 的小空间路由器 Tailscale 出口节点脚本
# 测试设备：小米 AX3000T（RD03）原厂固件，其他支持 SSH 的设备可参考。
# 只有精简二合一单文件 tailscale-small（约4.3MB，同一文件按文件名切换：
# 软链接叫 tailscale 是命令、其他名字是守护进程）。
# 存放模式（默认 data，持久）：
#   data = /data/tailscale-bin（闪存，重启还在、不占内存，开机自启默认这个）
#   tmp  = /tmp/tailscale-bin（RAM，重启重新下载、占内存）
# 存放由下面 MODE 那行决定（手动和开机自启都按它）：想用 tmp 把 data 改 tmp。
# UCI path 不带参数，只写 /data/tailscale-start.sh。
# 登录状态存 /data/tailscale/state，重启不用重新授权。
# AX3000T 只有 256MB 内存，默认 TUN 模式一启动路由器就重启，
# 所以固定用户态网络（--tun=userspace-networking，不建 TUN、不改防火墙），
# 并用 GOMEMLIMIT 压住 Go 堆内存。用户态出口只转发 TCP/UDP（和 ping），
# 微信长连是 TCP，够用。
# 自后台：被 UCI firewall include 调用时 stdin 不是终端，前台跑会阻塞
# 防火墙启动，所以非终端调用先后台重跑自身、父进程立即退出；
# SSH 手动跑保持前台，登录链接直接显示在终端。
# 调试强制前台：TAILSCALE_START_FOREGROUND=1 /data/tailscale-start.sh
# ↓↓ 存放模式：data（默认持久）/ tmp（每次开机重新下载）。
#    手动和开机自启都按这行，想用 tmp 改成 MODE="tmp"。
MODE="data"
if [ -z "${TAILSCALE_START_BG:-}" ] && [ -z "${TAILSCALE_START_FOREGROUND:-}" ] && [ ! -t 0 ]; then
    case "$0" in
        *tailscale-start.sh) SELF="$0" ;;
        *) SELF="/data/tailscale-start.sh" ;;
    esac
    ( TAILSCALE_START_BG=1 "$SELF" >>/tmp/tailscale-start.log 2>&1 </dev/null & )
    exit 0
fi
# 防重复：同一时间只允许一个 worker（防火墙 reload 会再次触发，
# 手动跑也可能和自启撞上）。锁放 /tmp，重启自动清。
LOCK_DIR="/tmp/tailscale-start.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    OLD_PID=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        echo "[tailscale-start] another instance running (pid $OLD_PID), skip"
        exit 0
    fi
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" 2>/dev/null || exit 0
fi
echo $$ > "$LOCK_DIR/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT

case "$MODE" in
    data) BIN_DIR="/data/tailscale-bin" ;;
    tmp)  BIN_DIR="/tmp/tailscale-bin" ;;
    *) echo "unknown MODE: $MODE (data|tmp)" >&2; exit 1 ;;
esac
STATE_DIR="/data/tailscale"
SOCKET="/tmp/tailscaled.sock"
LOG="/tmp/tailscale-start.log"
# 默认拉 latest（Actions 跟随官方新版自动发 Release）；RELEASE_TAG 可锁定版本，
# 如 RELEASE_TAG=router-tailscale-v1.106.6
if [ -n "${RELEASE_TAG:-}" ]; then
    GH_URL="https://github.com/KudouShinnyan/router-tailscale/releases/download/$RELEASE_TAG"
else
    GH_URL="https://github.com/KudouShinnyan/router-tailscale/releases/latest/download"
fi
# 下载源逐个尝试：直连 GitHub 不通就换镜像，哪个能用用哪个
MIRRORS="${MIRRORS:-DIRECT https://mirror.ghproxy.com/ https://gh-proxy.com/ https://ghfast.top/ https://ghproxy.net/}"
# sha256 校验：优先拉 Release 附带的对应架构 .sha256（latest 自动跟随），
# 拉不到时回退内置值（v1.106.6）；SMALL_SHA256 环境变量可强制指定
SMALL_SHA256="${SMALL_SHA256:-}"
EMBEDDED_SHA256=""  # 多架构后以 Release 附带 sha256 为准，不再内置单包值
# SOCKS5 代理（保留 outboundproxy）：使用方连路由器 tailnet IP:1055
# 经家里宽带出去。SOCKS5_ADDR 环境变量可改地址，设空关闭。
SOCKS5_ADDR="${SOCKS5_ADDR:-0.0.0.0:1055}"
# 功能开关（默认安静）：子网路由广播默认关，填局域网段才开，如 ADVERTISE_ROUTES=192.168.1.0/24
# 后台批准路由后 tailnet 设备可访问家里 DHCP 设备。exit node 默认开，MagicDNS 默认跟随账号。
ADVERTISE_ROUTES="${ADVERTISE_ROUTES:-}"
ADVERTISE_EXIT_NODE="${ADVERTISE_EXIT_NODE:-1}"
ACCEPT_DNS="${ACCEPT_DNS:-}"
HOSTNAME_ARG="${TAILSCALE_HOSTNAME:-}"

log() { echo "[tailscale-start] $*" >> "$LOG"; echo "[tailscale-start] $*"; }
detect_arch() {
    m=$(uname -m 2>/dev/null || echo unknown)
    endian=$(printf '\001\002' | od -An -tu2 2>/dev/null | tr -d ' ')
    libc="unknown"
    ls /lib/ld-musl-* >/dev/null 2>&1 && libc="musl"
    ls /lib*/libc.so.6 >/dev/null 2>&1 && libc="glibc"
    case "$m" in
        aarch64|arm64) ARCH="arm64" ;;
        armv7*|armhf) ARCH="armv7" ;;
        x86_64|amd64) ARCH="x86_64" ;;
        i386|i686) ARCH="x86" ;;
        mips|mipsel)
            if [ "$endian" = "513" ]; then ARCH="mips"; else log "big-endian mips not supported (no package), abort"; return 1; fi ;;
        *) log "unsupported arch: uname=$m libc=$libc, no package, abort"; return 1 ;;
    esac
    ASSET="tailscale-small-$ARCH"
    log "detected uname=$m libc=$libc endian=$endian -> package $ASSET"
}
mkdir -p "$BIN_DIR" "$STATE_DIR"
DAEMON="$BIN_DIR/tailscale-small"
CLI="$BIN_DIR/tailscale"

# 已在运行就不重复启动
if [ -x "$CLI" ] && "$CLI" --socket="$SOCKET" status >/dev/null 2>&1; then
    log "already running, skip"; exit 0
fi
if pidof tailscale-small >/dev/null 2>&1; then
    log "tailscale-small process exists, skip"; exit 0
fi

fetch() {
    if command -v curl >/dev/null 2>&1; then
        curl -fL --connect-timeout 15 --max-time 300 -o "$2" "$1" 2>>"$LOG"
    else
        wget -T 30 -O "$2" "$1" 2>>"$LOG"
    fi
}

fetch_sha256() {
    # 从同一 Release 拉 $ASSET.sha256，逐个镜像试，输出 64 位十六进制
    for prefix in $MIRRORS; do
        if [ "$prefix" = "DIRECT" ]; then url="${GH_URL}/${ASSET}.sha256"; else url="${prefix}${GH_URL}/${ASSET}.sha256"; fi
        rm -f "$DAEMON.sha256.tmp"
        fetch "$url" "$DAEMON.sha256.tmp" || continue
        got=$(cut -d' ' -f1 < "$DAEMON.sha256.tmp" 2>/dev/null)
        rm -f "$DAEMON.sha256.tmp"
        case "$got" in
            [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*)
                [ "${#got}" -eq 64 ] && { echo "$got"; return 0; } ;;
        esac
    done
    return 1
}

download_small() {
    # 先定目标 sha256：环境变量 > Release 附带文件 > 内置回退
    if [ -z "$SMALL_SHA256" ]; then
        SMALL_SHA256=$(fetch_sha256) || { [ "$ARCH" = "arm64" ] && SMALL_SHA256="$EMBEDDED_SHA256" || SMALL_SHA256=""; }
    fi
    # /data 里的文件重启还在，已有、能执行且 sha256 对得上就跳过下载；
    # sha 对不上说明是旧版，重新下载覆盖（换版本自动更新）
    if [ "$MODE" = "data" ] && [ -x "$DAEMON" ] && "$DAEMON" --version >/dev/null 2>&1; then
        if [ -z "$SMALL_SHA256" ] || ! command -v sha256sum >/dev/null 2>&1; then
            log "tailscale-small exists in /data, skip download"; return 0
        fi
        got=$(sha256sum "$DAEMON" | cut -d' ' -f1)
        if [ "$got" = "$SMALL_SHA256" ]; then
            log "tailscale-small exists in /data, skip download"; return 0
        fi
        log "tailscale-small in /data is outdated (sha256 mismatch), re-download"
    fi
    round=1
    while [ "$round" -le 2 ]; do
        for prefix in $MIRRORS; do
            if [ "$prefix" = "DIRECT" ]; then url="${GH_URL}/${ASSET}"; else url="${prefix}${GH_URL}/${ASSET}"; fi
            log "downloading $ASSET from $prefix (round $round)"
            rm -f "$DAEMON.tmp"
            fetch "$url" "$DAEMON.tmp" || { log "fetch failed, next source"; continue; }
            size=$(wc -c < "$DAEMON.tmp" 2>/dev/null || echo 0)
            if [ "$size" -le 1000000 ]; then log "too small ($size bytes), next source"; continue; fi
            if [ -n "$SMALL_SHA256" ] && command -v sha256sum >/dev/null 2>&1; then
                got=$(sha256sum "$DAEMON.tmp" | cut -d' ' -f1)
                if [ "$got" != "$SMALL_SHA256" ]; then log "sha256 mismatch, next source"; continue; fi
            fi
            chmod +x "$DAEMON.tmp"
            if ! "$DAEMON.tmp" --version >/dev/null 2>&1; then log "not executable, next source"; continue; fi
            [ -f "$DAEMON" ] && cp "$DAEMON" "$DAEMON.bak"
            mv "$DAEMON.tmp" "$DAEMON"
            if ! "$DAEMON" --version >/dev/null 2>&1; then
                log "new binary failed --version, rollback"
                [ -f "$DAEMON.bak" ] && mv "$DAEMON.bak" "$DAEMON"
                return 1
            fi
            log "tailscale-small ok ($size bytes, via $prefix, sha256 verified)"
            return 0
        done
        round=$((round+1)); sleep 5
    done
    rm -f "$DAEMON.tmp"
    log "tailscale-small download failed from all sources"
    return 1
}

# 等网络就绪（开机时 WAN 可能还没拨上）
i=0
while [ "$i" -lt 30 ]; do
    ping -c1 -W2 223.5.5.5 >/dev/null 2>&1 && break
    i=$((i+1)); sleep 2
done

detect_arch || exit 1
download_small || exit 1
ln -sf "$DAEMON" "$CLI"

# 探测二进制带不带 SOCKS5（旧版裁掉了 outboundproxy 就不加参数）
SOCKS_ARG=""
if [ -n "$SOCKS5_ADDR" ] && "$DAEMON" --help 2>&1 | grep -q "socks5-server"; then
    SOCKS_ARG="--socks5-server=$SOCKS5_ADDR"
fi
log "starting tailscaled (userspace-networking, GOMEMLIMIT=${GOMEMLIMIT:-32MiB}${SOCKS_ARG:+, socks5=$SOCKS5_ADDR})"
GOMEMLIMIT="${GOMEMLIMIT:-32MiB}" GOGC="${GOGC:-50}" \
    "$DAEMON" --tun=userspace-networking $SOCKS_ARG \
    --state="$STATE_DIR/state" --socket="$SOCKET" >>"$LOG" 2>&1 &

i=0
while [ "$i" -lt 30 ]; do
    [ -S "$SOCKET" ] && break
    i=$((i+1)); sleep 1
done
[ -S "$SOCKET" ] || { log "socket not ready"; exit 1; }

# 登录官方控制面。首次运行 up 会卡住等授权、链接只进日志，
# 所以后台跑 up 并轮询本次新增日志，把链接打印到终端。
LOG_LINES_BEFORE=$(wc -l < "$LOG" 2>/dev/null || echo 0)
extract_auth_url() {
    tail -n "+$((LOG_LINES_BEFORE + 1))" "$LOG" 2>/dev/null | \
        sed -n 's/.*\(https:\/\/login\.tailscale\.com\/a\/[A-Za-z0-9_-]*\).*/\1/p' | tail -n 1
}
UP_ARGS=""
[ "$ADVERTISE_EXIT_NODE" = "1" ] && UP_ARGS="$UP_ARGS --advertise-exit-node"
[ -n "$ADVERTISE_ROUTES" ] && UP_ARGS="$UP_ARGS --advertise-routes=$ADVERTISE_ROUTES"
[ -n "$ACCEPT_DNS" ] && UP_ARGS="$UP_ARGS --accept-dns=$ACCEPT_DNS"
[ -n "$HOSTNAME_ARG" ] && UP_ARGS="$UP_ARGS --hostname=$HOSTNAME_ARG"
log "tailscale up$UP_ARGS"
# shellcheck disable=SC2086
"$CLI" --socket="$SOCKET" up $UP_ARGS >>"$LOG" 2>&1 &
UP_PID=$!
PRINTED_URL=""
WAIT_TICKS=0
while kill -0 "$UP_PID" 2>/dev/null; do
    AUTH_URL=$(extract_auth_url)
    if [ -n "$AUTH_URL" ] && [ "$AUTH_URL" != "$PRINTED_URL" ]; then
        PRINTED_URL="$AUTH_URL"
        echo ""
        echo "========================================"
        echo "请打开下面链接授权登录 Tailscale："
        echo "$AUTH_URL"
        echo "授权完成后脚本会自动继续，请勿关闭终端。"
        echo "========================================"
        echo ""
    fi
    WAIT_TICKS=$((WAIT_TICKS + 1))
    if [ -n "$PRINTED_URL" ] && [ $((WAIT_TICKS % 30)) -eq 0 ]; then
        echo "[tailscale-start] 等待授权中……链接：$PRINTED_URL"
    fi
    sleep 2
done
wait "$UP_PID"; UP_RC=$?
if [ -z "$PRINTED_URL" ]; then
    AUTH_URL=$(extract_auth_url)
    if [ -n "$AUTH_URL" ]; then
        echo ""; echo "请打开下面链接授权登录 Tailscale："; echo "$AUTH_URL"; echo ""
    fi
fi
if [ "$UP_RC" -ne 0 ]; then
    log "tailscale up failed (rc=$UP_RC), see $LOG"; exit "$UP_RC"
fi
log "done"
