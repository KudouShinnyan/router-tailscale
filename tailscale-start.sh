#!/bin/sh
# 小空间路由器 Tailscale 出口节点脚本，说明见 README.md。
# 无参非终端调用（开机自启）先后台重跑自身不阻塞启动，子命令始终前台；
# 调试强制前台：TAILSCALE_START_FOREGROUND=1
# 存放模式 MODE：data=闪存持久（默认）/ tmp=RAM 重启重新下载，手动与自启都按这行。
# 脚本版本语义化、与二进制版本独立：MAJOR 不兼容 / MINOR 新功能 / PATCH 修 bug，改行为须递增。
SCRIPT_VERSION="1.6.2"
MODE="data"

CMD="${1:-start}"
case "$CMD" in
    start|install|update|check-update|versions|rename|status|stop|restart|uninstall|self-update|detect|persist|ssh-persist|help|-h|--help) ;;
    *) echo "unknown command: $CMD" >&2; echo "run: $0 help" >&2; exit 2 ;;
esac
[ $# -gt 0 ] && shift

# --yes 可放在子命令参数任意位置（降级等确认跳过）
ASSUME_YES="${ASSUME_YES:-0}"
ARGS=""
for a in "$@"; do
    if [ "$a" = "--yes" ] || [ "$a" = "-y" ]; then ASSUME_YES=1; else ARGS="$ARGS
$a"; fi
done
# 重新装回位置参数（参数本身不含空格：版本号/主机名）
# shellcheck disable=SC2086
set -- $ARGS

if [ "$CMD" = "start" ] && [ -z "${TAILSCALE_START_BG:-}" ] && [ -z "${TAILSCALE_START_FOREGROUND:-}" ] && [ ! -t 0 ]; then
    case "$0" in
        *tailscale-start.sh) SELF="$0" ;;
        *) SELF="/tmp/tailscale-start.sh"
           for d in /data /overlay /etc/storage /jffs /opt; do
               [ -x "$d/tailscale-start.sh" ] && { SELF="$d/tailscale-start.sh"; break; }
           done ;;
    esac
    ( TAILSCALE_START_BG=1 "$SELF" >>/tmp/tailscale-start.log 2>&1 </dev/null & )
    exit 0
fi

# 持久目录探测：按固件常见位置逐个试写，tmpfs/ramfs 不算持久，不拿不能用的目录。
# 顺序：小米/OpenWrt /data、OpenWrt /overlay（overlayfs 挂载点本身，fstype 是
# jffs2/ubifs/overlay 不误杀，以试写为准）、Padavan /etc/storage、梅林 /jffs、
# Entware /opt、外置 /mnt/*。
# 空间门槛 8MB（脚本+二进制+状态预留）：可用空间不够跳下一个；df 查不到不误杀放行；
# 已有安装的目录不查空间（装都装了，闪存紧也不能把现行安装探测没了）。
persist_avail_kb() { # $1=目录，输出可用 KB；查不到输出空
    df -kP "$1" 2>/dev/null | awk 'NR==2 && $4 ~ /^[0-9]+$/ {print $4; exit}' || true
}
probe_persist_dir() {
    for d in /data /overlay /etc/storage /jffs /opt /mnt/sda1 /mnt/usb; do
        [ -d "$d" ] || continue
        fstype=$(awk -v m="$d" '$2==m{print $3}' /proc/mounts 2>/dev/null | tail -n 1)
        case "$fstype" in tmpfs|ramfs) continue ;; esac
        probe="$d/.ruinyan-probe.$$"
        ( : > "$probe" ) 2>/dev/null || continue
        rm -f "$probe"
        if [ ! -e "$d/tailscale-start.sh" ] && [ ! -d "$d/tailscale-bin" ] && [ ! -d "$d/tailscale" ]; then
            avail=$(persist_avail_kb "$d")
            [ -n "$avail" ] && [ "$avail" -lt 8192 ] && continue
        fi
        echo "$d"; return 0
    done
    return 1
}
PERSIST_BASE="${TAILSCALE_PERSIST_BASE:-$(probe_persist_dir || echo /tmp)}"
case "$MODE" in
    data) BIN_DIR="${TAILSCALE_BIN_DIR:-$PERSIST_BASE/tailscale-bin}" ;;
    tmp)  BIN_DIR="${TAILSCALE_BIN_DIR:-/tmp/tailscale-bin}" ;;
    *) echo "unknown MODE: $MODE (data|tmp)" >&2; exit 1 ;;
esac
STATE_DIR="${TAILSCALE_STATE_DIR:-$PERSIST_BASE/tailscale}"
SOCKET="${TAILSCALE_SOCKET:-/tmp/tailscaled.sock}"
LOG="${TAILSCALE_LOG:-/tmp/tailscale-start.log}"
DAEMON="$BIN_DIR/tailscale-small"
CLI="$BIN_DIR/tailscale"
VERSION_FILE="$STATE_DIR/version"
PIN_FILE="$STATE_DIR/pinned-version"
HOSTNAME_FILE="$STATE_DIR/hostname"
HOSTNAME_PENDING="$STATE_DIR/hostname.pending"
HOSTNAME_PREV="$STATE_DIR/hostname.prev"
PID_FILE="$STATE_DIR/daemon.pid"

# 下载源逐个尝试：直连 GitHub 不通就换镜像，哪个能用用哪个
MIRRORS="${MIRRORS:-DIRECT https://mirror.ghproxy.com/ https://gh-proxy.com/ https://ghfast.top/ https://ghproxy.net/}"
RELEASES_API="${RELEASES_API:-https://api.github.com/repos/KudouShinnyan/router-tailscale/releases?per_page=10}"
SCRIPT_URL_GITHUB="${SCRIPT_URL_GITHUB:-https://raw.githubusercontent.com/KudouShinnyan/router-tailscale/main/tailscale-start.sh}"
SCRIPT_URL_GITEE="${SCRIPT_URL_GITEE:-https://gitee.com/KudouShinnyan/router-tailscale/raw/main/tailscale-start.sh}"
# SOCKS5 代理（保留 outboundproxy）：使用方连路由器 tailnet IP:1055
# 经家里宽带出去。SOCKS5_ADDR 环境变量可改地址，设空关闭。
SOCKS5_ADDR="${SOCKS5_ADDR:-0.0.0.0:1055}"
# 功能开关（默认安静）：子网路由广播默认关，填局域网段才开，如 ADVERTISE_ROUTES=192.168.1.0/24
# 后台批准路由后 tailnet 设备可访问家里 DHCP 设备。exit node 默认开，MagicDNS 默认跟随账号。
ADVERTISE_ROUTES="${ADVERTISE_ROUTES:-}"
ADVERTISE_EXIT_NODE="${ADVERTISE_EXIT_NODE:-1}"
ACCEPT_DNS="${ACCEPT_DNS:-}"
HOSTNAME_ARG="${TAILSCALE_HOSTNAME:-}"

log() { echo "[tailscale-start] $*" >> "$LOG" 2>/dev/null; echo "[tailscale-start] $*"; }

# 自复制到持久目录：curl 先拉到 /tmp 跑（所有固件通用），装/启动时把自身
# 复制到探测到的持久目录，安装日志写清位置；已在持久目录则跳过。
self_abs_path() {
    case "$0" in /*) echo "$0" ;; *) echo "$(pwd)/$0" ;; esac
}
ver_gt() { # $1 > $2 ?
    awk -v a="$1" -v b="$2" 'BEGIN{split(a,x,".");split(b,y,".");for(i=1;i<=3;i++){if(x[i]+0>y[i]+0)exit 0;if(x[i]+0<y[i]+0)exit 1}exit 1}'
}
maybe_reexec_persist() {
    # /tmp 那份只负责探测+复制，真正安装重新执行持久版，防装到 /tmp
    case "$1" in /tmp/*) ;; *) return 0 ;; esac
    [ -n "${TAILSCALE_REEXEC_PERSIST:-}" ] && return 0
    _dest="$2"; shift 2
    log "改用持久版继续：$_dest $CMD"
    if [ "$ASSUME_YES" = "1" ]; then
        TAILSCALE_REEXEC_PERSIST=1 exec "$_dest" "$CMD" --yes "$@"
    else
        TAILSCALE_REEXEC_PERSIST=1 exec "$_dest" "$CMD" "$@"
    fi
}
self_copy_to_persist() {
    src=$(self_abs_path)
    dest="$PERSIST_BASE/tailscale-start.sh"
    [ "$src" = "$dest" ] && return 0
    if [ "$PERSIST_BASE" = "/tmp" ]; then
        log "没探测到持久目录，不装到 /tmp（重启就没）；装外置存储或手动放持久目录后再跑。"
        exit 1
    fi
    if [ -f "$dest" ]; then
        cmp -s "$src" "$dest" 2>/dev/null && { log "脚本已在持久目录：$dest"; maybe_reexec_persist "$src" "$dest" "$@"; return 0; }
        dest_ver=$(sed -n 's/^SCRIPT_VERSION="\([^"]*\)".*/\1/p' "$dest" | head -n 1)
        if [ -n "$dest_ver" ] && ver_gt "$dest_ver" "$SCRIPT_VERSION"; then
            log "持久目录已有更新版脚本 v$dest_ver（$dest），不覆盖，改跑持久版。"
            maybe_reexec_persist "$src" "$dest" "$@"; return 0
        fi
    fi
    tmp="$dest.new.$$"
    if cp "$src" "$tmp" 2>/dev/null && chmod +x "$tmp" && mv "$tmp" "$dest" 2>/dev/null; then
        log "脚本已复制到持久目录：$dest（之后日常管理、开机自启都用这个路径，/tmp 那份重启会没）"
        maybe_reexec_persist "$src" "$dest" "$@"
    else
        rm -f "$tmp"
        log "脚本复制到 $dest 失败，先用当前这份 $src 跑；重启后需重新拉取。"
    fi
}
# JSON 输出（给界面/脚本解析，字段只增不改名）
json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
json_str() {
    if [ -n "${1:-}" ]; then printf '"%s"' "$(json_escape "$1")"; else printf 'null'; fi
}
json_bool() { [ "$1" = "1" ] && printf 'true' || printf 'false'; }
want_json() { [ "${1:-}" = "--json" ]; }
usage() {
    cat <<EOF
用法: $0 [命令] [版本]
  (无参) / start          直接装最新版并启动（本地没有就装；开机自启走这个）
  install [版本]          选版安装才用，如 install v1.106.7；不带版本等同无参
  update [版本]           更新并重启，默认最新版；带旧版本即降级回退
  check-update [--json]   只查有没有新版，不动现有服务
  versions [--json]       列出可装版本（标当前/最新/锁定/本机架构）
  rename [auto|default|back|名字] 改设备名：auto=推荐名，default=系统默认名，名字=自定义
  status [--json]         看版本、运行状态、设备名
  detect [--json]         检测本机适合哪档持久化（UCI/钩子/systemd/不持久）
  persist [--method X]    配开机自启（可选方案+推荐，配前验稳防重启循环）
  persist status|remove   查/撤销开机自启
  ssh-persist [status]    查 SSH 自动恢复状态（默认关，不装 RuiNyanRouter 也能用）
  ssh-persist enable      开启：备份公钥/主机密钥到 /data/router-ssh/ 并登记开机恢复（须确认）
  ssh-persist disable     关闭：撤销开机恢复登记（备份保留，须确认）
  ssh-persist restore [--dry-run]  立即恢复一次（--dry-run 只看不动）
  self-update [--check]   更新脚本自身（--check 只查不换）
  stop / restart          停 / 重启
  uninstall [--keep-config]  卸载：停服务、撤销自启、删二进制与脚本；默认保留登录状态/配置，重装免授权
  uninstall --with-state --confirm-delete-state  卸干净：连登录状态/配置一起删（须二次确认）
  help                    本说明
版本可写 v1.106.7、1.106.7 或 router-tailscale-v1.106.7。
降级等确认可加 --yes 跳过。RELEASE_TAG 环境变量仍可锁定版本。
EOF
}

acquire_lock() {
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
}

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
}

# 版本号归一：latest / v1.106.7 / 1.106.7 / router-tailscale-v1.106.7
normalize_version() {
    v="$1"
    case "$v" in
        ""|latest) echo "latest"; return 0 ;;
        router-tailscale-v*) v="${v#router-tailscale-}" ;;
        v*) ;;
        [0-9]*) v="v$v" ;;
        *) return 1 ;;
    esac
    case "$v" in
        v[0-9]*.[0-9]*.[0-9]*) ;;
        *) return 1 ;;
    esac
    rest="${v#v}"
    case "$rest" in *[!0-9.]*) return 1 ;; esac
    echo "$v"
}
# 返回 0 表示 $1 < $2
version_lt() {
    a="${1#v}"; b="${2#v}"
    [ "$a" = "$b" ] && return 1
    awk -v a="$a" -v b="$b" 'BEGIN{
        na=split(a,x,"."); nb=split(b,y,".");
        for(i=1;i<=3;i++){ if(x[i]+0<y[i]+0) exit 0; if(x[i]+0>y[i]+0) exit 1 }
        exit 1 }'
}
binary_version() {
    [ -x "$DAEMON" ] || return 1
    "$DAEMON" --version 2>/dev/null | sed -n 's/.*\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/v\1/p' | head -n 1
}
current_version() {
    if [ -f "$VERSION_FILE" ]; then cat "$VERSION_FILE"; return 0; fi
    binary_version
}
pinned_version() {
    if [ -n "${RELEASE_TAG:-}" ]; then normalize_version "$RELEASE_TAG"; return 0; fi
    [ -f "$PIN_FILE" ] && cat "$PIN_FILE"
}
release_base() {
    if [ "$1" = "latest" ]; then
        echo "https://github.com/KudouShinnyan/router-tailscale/releases/latest/download"
    else
        echo "https://github.com/KudouShinnyan/router-tailscale/releases/download/router-tailscale-$1"
    fi
}

fetch() {
    # 超时可调：小文件（版本列表/sha256/脚本）走短超时逐个换源，
    # 不让一个挂死的镜像把查更新拖到界面超时；大包下载保持长超时。
    ct="${FETCH_CONNECT_TIMEOUT:-8}"; mt="${FETCH_MAX_TIME:-300}"
    if command -v curl >/dev/null 2>&1; then
        curl -fL --connect-timeout "$ct" --max-time "$mt" -o "$2" "$1" 2>>"$LOG"
    else
        wget -T "$ct" -O "$2" "$1" 2>>"$LOG"
    fi
}
# 经镜像逐个试拉一个 URL 到文件；$3=small 时每源短超时（连 4 秒/总 12 秒）
fetch_mirrored() {
    url="$1"; dest="$2"
    for prefix in $MIRRORS; do
        if [ "$prefix" = "DIRECT" ]; then u="$url"; else u="${prefix}${url}"; fi
        rm -f "$dest"
        if [ "${3:-}" = "small" ]; then
            _ct="${FETCH_CONNECT_TIMEOUT:-}"; _mt="${FETCH_MAX_TIME:-}"
            FETCH_CONNECT_TIMEOUT=4; FETCH_MAX_TIME=12
            fetch "$u" "$dest"; _rc=$?
            FETCH_CONNECT_TIMEOUT="$_ct"; FETCH_MAX_TIME="$_mt"
            [ "$_rc" = "0" ] && [ -s "$dest" ] && return 0
        else
            fetch "$u" "$dest" && [ -s "$dest" ] && return 0
        fi
    done
    rm -f "$dest"
    return 1
}
# sha256：小米原厂 busybox 常没 sha256sum，退 openssl；都没有打印空
sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" 2>/dev/null | cut -d' ' -f1
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$1" 2>/dev/null | awk '{print $NF}'
    fi
}
fetch_sha256() {
    base=$(release_base "$1")
    tmp="$BIN_DIR/.sha256.tmp.$$"
    mkdir -p "$BIN_DIR"
    if fetch_mirrored "${base}/${ASSET}.sha256" "$tmp" small; then
        got=$(cut -d' ' -f1 < "$tmp" 2>/dev/null)
        rm -f "$tmp"
        [ "${#got}" -eq 64 ] && { echo "$got"; return 0; }
    fi
    rm -f "$tmp"
    return 1
}
# 版本列表：每行 "vX.Y.Z arch1,arch2,..."，新到旧
fetch_versions() {
    tmp="/tmp/tailscale-versions.$$.json"
    fetch_mirrored "$RELEASES_API" "$tmp" small || return 1
    # GitHub API 是带空格的 pretty JSON（"tag_name": "..."），
    # 镜像也可能压成紧凑格式，两种都要认
    awk 'BEGIN{RS=","}
        /"tag_name"[ ]*:[ ]*"router-tailscale-v/ {
            if (ver != "") print ver, archs
            line=$0; sub(/.*"tag_name"[ ]*:[ ]*"router-tailscale-/,"",line); sub(/".*/,"",line)
            ver=line; archs=""
            next
        }
        /"name"[ ]*:[ ]*"tailscale-small-/ {
            line=$0; sub(/.*"name"[ ]*:[ ]*"tailscale-small-/,"",line); sub(/".*/,"",line)
            # 注意别写 archs (cond?"":",") line 拼接：busybox awk 会当函数调用报错
            if (line !~ /\.sha256$/ && ver != "") {
                if (archs == "") archs = line; else archs = archs "," line
            }
        }
        END{ if (ver != "") print ver, archs }' "$tmp"
    rc=$?
    rm -f "$tmp"
    return $rc
}
latest_version() {
    fetch_versions 2>/dev/null | head -n 1 | cut -d' ' -f1
}

# 下载指定版本到目标文件并校验（sha256/体积/可执行），不动现有二进制
download_to() {
    ver="$1"; dest="$2"
    base=$(release_base "$ver")
    want=$(fetch_sha256 "$ver") || want=""
    if [ -n "${SMALL_SHA256:-}" ]; then want="$SMALL_SHA256"; fi
    round=1
    while [ "$round" -le 2 ]; do
        for prefix in $MIRRORS; do
            if [ "$prefix" = "DIRECT" ]; then url="${base}/${ASSET}"; else url="${prefix}${base}/${ASSET}"; fi
            log "downloading $ASSET ($ver) from $prefix (round $round)"
            rm -f "$dest"
            fetch "$url" "$dest" || { log "fetch failed, next source"; continue; }
            size=$(wc -c < "$dest" 2>/dev/null || echo 0)
            if [ "$size" -le 1000000 ]; then log "too small ($size bytes), next source"; continue; fi
            if [ -n "$want" ]; then
                got=$(sha256_file "$dest")
                if [ -n "$got" ] && [ "$got" != "$want" ]; then log "sha256 mismatch, next source"; continue; fi
            fi
            chmod +x "$dest"
            if ! "$dest" --version >/dev/null 2>&1; then log "not executable, next source"; continue; fi
            log "tailscale-small $ver ok ($size bytes, via $prefix, sha256 verified)"
            return 0
        done
        round=$((round+1)); sleep 5
    done
    rm -f "$dest"
    log "tailscale-small download failed from all sources"
    return 1
}

is_running() {
    if [ -x "$CLI" ] && "$CLI" --socket="$SOCKET" status >/dev/null 2>&1; then return 0; fi
    pidof tailscale-small >/dev/null 2>&1
}
stop_daemon() {
    stopped=0
    if [ -f "$PID_FILE" ]; then
        p=$(cat "$PID_FILE" 2>/dev/null)
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then kill "$p" 2>/dev/null; stopped=1; fi
    fi
    for p in $(pidof tailscale-small 2>/dev/null); do
        kill "$p" 2>/dev/null; stopped=1
    done
    i=0
    while [ "$i" -lt 10 ]; do
        pidof tailscale-small >/dev/null 2>&1 || break
        # pid 文件里的进程可能不在 pidof 结果里（桩/改名），一并等
        if [ -f "$PID_FILE" ]; then
            p=$(cat "$PID_FILE" 2>/dev/null)
            [ -n "$p" ] && kill -0 "$p" 2>/dev/null || break
        else
            break
        fi
        i=$((i+1)); sleep 1
    done
    rm -f "$PID_FILE" "$SOCKET"
    [ "$stopped" = "1" ] && log "tailscaled stopped"
    return 0
}

confirm() {
    [ "$ASSUME_YES" = "1" ] && return 0
    if [ -t 0 ]; then
        printf '%s [y/N] ' "$1"
        read -r ans
        case "$ans" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
    fi
    echo "$1（非终端未确认，加 --yes 执行）" >&2
    return 1
}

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
current_hostname() {
    if [ -x "$CLI" ]; then
        h=$("$CLI" --socket="$SOCKET" status --json 2>/dev/null | sed -n 's/.*"HostName":"\([^"]*\)".*/\1/p' | head -n 1)
        [ -n "$h" ] && { echo "$h"; return 0; }
    fi
    [ -f "$HOSTNAME_FILE" ] && cat "$HOSTNAME_FILE"
}

os_hostname() {
    h=$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo "")
    echo "$h" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9-]/-/g; s/^-*//; s/-*$//'
}
# 启动前决定这次 up 带不带 --hostname：
# 环境变量指定 > 改名待生效 > 首次安装生成推荐名 > 老安装不带（不改名）
decide_hostname() {
    UP_HOSTNAME=""
    if [ -n "$HOSTNAME_ARG" ]; then
        if [ "$HOSTNAME_ARG" = "default" ]; then UP_HOSTNAME=$(os_hostname)
        else UP_HOSTNAME=$(echo "$HOSTNAME_ARG" | tr 'A-Z' 'a-z'); fi
        return 0
    fi
    if [ -f "$HOSTNAME_PENDING" ]; then
        UP_HOSTNAME=$(cat "$HOSTNAME_PENDING")
        return 0
    fi
    if [ ! -f "$STATE_DIR/state" ] && [ ! -f "$HOSTNAME_FILE" ]; then
        UP_HOSTNAME="ruinyan-tailscale-router-$(random_suffix)"
        mkdir -p "$STATE_DIR"
        echo "$UP_HOSTNAME" > "$HOSTNAME_PENDING"
        log "first install, device name: $UP_HOSTNAME"
    fi
}
build_up_args() {
    UP_ARGS=""
    [ "$ADVERTISE_EXIT_NODE" = "1" ] && UP_ARGS="$UP_ARGS --advertise-exit-node"
    [ -n "$ADVERTISE_ROUTES" ] && UP_ARGS="$UP_ARGS --advertise-routes=$ADVERTISE_ROUTES"
    [ -n "$ACCEPT_DNS" ] && UP_ARGS="$UP_ARGS --accept-dns=$ACCEPT_DNS"
    [ -n "${1:-}" ] && UP_ARGS="$UP_ARGS --hostname=$1"
}

wait_network() {
    i=0
    while [ "$i" -lt 30 ]; do
        ping -c1 -W2 223.5.5.5 >/dev/null 2>&1 && break
        i=$((i+1)); sleep 2
    done
}

# 确保二进制就位：缺失下载；锁定/选版与当前不一致换版；
# 跟随最新版且不在运行时比对 sha256，有新版顺带更新（原有行为）。
# 网络拉不到时已有二进制照常启动，不因查更新失败起不来。
ensure_binary() {
    mkdir -p "$BIN_DIR" "$STATE_DIR"
    # 换版流程里重启时不再按锁定版本二次换版（锁定文件在换版成功后才更新）
    if [ "${IN_SWITCH:-0}" = "1" ]; then ln -sf "$DAEMON" "$CLI"; return 0; fi
    desired=$(pinned_version)
    [ -n "$desired" ] || desired="latest"
    cur=$(current_version)
    if [ ! -x "$DAEMON" ]; then
        wait_network
        download_to "$desired" "$DAEMON" || return 1
        ln -sf "$DAEMON" "$CLI"
        [ "$desired" != "latest" ] && echo "$desired" > "$VERSION_FILE"
        [ "$desired" = "latest" ] && { lv=$(latest_version); [ -n "$lv" ] && echo "$lv" > "$VERSION_FILE"; }
        return 0
    fi
    ln -sf "$DAEMON" "$CLI"
    if [ "$desired" != "latest" ]; then
        if [ "$cur" != "$desired" ]; then
            log "pinned $desired but current ${cur:-unknown}, switching"
            switch_version "$desired" 0 || return 1
        fi
        return 0
    fi
    # 跟随最新版：sha256 对不上才换，拉不到 sha 就用现有的
    want=$(fetch_sha256 latest) || want=""
    if [ -n "$want" ]; then
        got=$(sha256_file "$DAEMON")
        if [ -n "$got" ] && [ "$got" != "$want" ]; then
            log "newer tailscale-small available, updating before start"
            switch_version latest 0 || log "update failed, start with existing binary"
        fi
    fi
    return 0
}

start_service() {
    if is_running; then
        log "already running, skip"
        return 0
    fi
    detect_arch || return 1
    ensure_binary || return 1
    decide_hostname
    SOCKS_ARG=""
    if [ -n "$SOCKS5_ADDR" ] && "$DAEMON" --help 2>&1 | grep -q "socks5-server"; then
        SOCKS_ARG="--socks5-server=$SOCKS5_ADDR"
    fi
    log "starting tailscaled (userspace-networking, GOMEMLIMIT=${GOMEMLIMIT:-32MiB}${SOCKS_ARG:+, socks5=$SOCKS5_ADDR})"
    # shellcheck disable=SC2086
    GOMEMLIMIT="${GOMEMLIMIT:-32MiB}" GOGC="${GOGC:-50}" \
        "$DAEMON" --tun=userspace-networking $SOCKS_ARG \
        --state="$STATE_DIR/state" --socket="$SOCKET" >>"$LOG" 2>&1 &
    echo $! > "$PID_FILE"
    i=0
    while [ "$i" -lt 30 ]; do
        [ -S "$SOCKET" ] && break
        i=$((i+1)); sleep 1
    done
    [ -S "$SOCKET" ] || { log "socket not ready"; return 1; }

    # 登录官方控制面。首次运行 up 会卡住等授权、链接只进日志，
    # 所以后台跑 up 并轮询本次新增日志，把链接打印到终端。
    LOG_LINES_BEFORE=$(wc -l < "$LOG" 2>/dev/null || echo 0)
    build_up_args "$UP_HOSTNAME"
    log "tailscale up$UP_ARGS"
    # shellcheck disable=SC2086
    "$CLI" --socket="$SOCKET" up $UP_ARGS >>"$LOG" 2>&1 &
    UP_PID=$!
    PRINTED_URL=""
    WAIT_TICKS=0
    while kill -0 "$UP_PID" 2>/dev/null; do
        AUTH_URL=$(tail -n "+$((LOG_LINES_BEFORE + 1))" "$LOG" 2>/dev/null | \
            sed -n 's/.*\(https:\/\/login\.tailscale\.com\/a\/[A-Za-z0-9_-]*\).*/\1/p' | tail -n 1)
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
    if [ "$UP_RC" -ne 0 ]; then
        log "tailscale up failed (rc=$UP_RC), see $LOG"
        return "$UP_RC"
    fi
    # 改名/首装名生效后落档，之后启动不再强制传名（后台改名不被改回）
    if [ -f "$HOSTNAME_PENDING" ]; then
        mv "$HOSTNAME_PENDING" "$HOSTNAME_FILE"
    elif [ -n "$HOSTNAME_ARG" ]; then
        echo "$UP_HOSTNAME" > "$HOSTNAME_FILE"
    fi
    log "done"
    return 0
}

# 换版：先下载校验，再停旧、备份、替换、按原运行状态重启；失败回滚。
# $1=目标版本(latest或vX.Y.Z) $2=1 时即使没在运行也启动（install 用）
switch_version() {
    IN_SWITCH=1
    target="$1"; start_after="${2:-0}"
    detect_arch || return 1
    mkdir -p "$BIN_DIR" "$STATE_DIR"
    cur=$(current_version)
    resolved="$target"
    if [ "$target" = "latest" ]; then
        resolved=$(latest_version)
        [ -n "$resolved" ] || resolved="latest"
    fi
    if [ -x "$DAEMON" ] && [ "$resolved" != "latest" ] && [ "$cur" = "$resolved" ]; then
        echo "已经是 $resolved，不用换。"
        ln -sf "$DAEMON" "$CLI"
        if [ "$start_after" = "1" ]; then start_service; return $?; fi
        return 0
    fi
    if [ -n "$cur" ] && [ "$resolved" != "latest" ] && version_lt "$resolved" "$cur"; then
        confirm "目标 $resolved 比当前 $cur 旧，这是降级回退，继续？" || { echo "已取消。"; return 1; }
    fi
    new_bin="$BIN_DIR/.tailscale-small.new.$$"
    download_to "$target" "$new_bin" || return 1
    new_ver=$("$new_bin" --version 2>/dev/null | sed -n 's/.*\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/v\1/p' | head -n 1)
    [ -n "$new_ver" ] || new_ver="$resolved"
    was_running=0
    is_running && was_running=1
    prev_ver="$cur"
    [ -f "$DAEMON" ] && cp "$DAEMON" "$DAEMON.bak"
    [ "$was_running" = "1" ] && stop_daemon
    mv "$new_bin" "$DAEMON"
    chmod +x "$DAEMON"
    ln -sf "$DAEMON" "$CLI"
    if [ "$was_running" = "1" ] || [ "$start_after" = "1" ]; then
        if start_service; then
            echo "$new_ver" > "$VERSION_FILE"
            echo "已切换到 $new_ver。"
            return 0
        fi
        log "new version failed to start, rolling back to ${prev_ver:-previous}"
        stop_daemon
        if [ -f "$DAEMON.bak" ]; then
            mv "$DAEMON.bak" "$DAEMON"
            chmod +x "$DAEMON"
            ln -sf "$DAEMON" "$CLI"
            start_service || log "rollback start also failed, see $LOG"
        fi
        echo "新版启动失败，已回滚到 ${prev_ver:-旧版}。" >&2
        return 1
    fi
    echo "$new_ver" > "$VERSION_FILE"
    echo "已切换到 $new_ver（服务原本没在运行，未启动）。"
    return 0
}

cmd_versions() {
    detect_arch || return 1
    cur=$(current_version)
    pin=$(pinned_version)
    list=$(fetch_versions) || {
        if want_json "${1:-}"; then echo '{"error":"fetch_versions_failed"}'; else echo "拉不到版本列表：直连和镜像站都试过了，连不上或超时。可直接 update vX.Y.Z 指定版本。" >&2; fi
        return 1
    }
    [ -n "$list" ] || {
        if want_json "${1:-}"; then echo '{"error":"versions_empty"}'; else echo "版本列表为空：源连上了但没解析到版本，稍后再试。" >&2; fi
        return 1
    }
    if want_json "${1:-}"; then
        latest=$(echo "$list" | head -n 1 | cut -d' ' -f1)
        printf '{"arch":%s,"current":%s,"pinned":%s,"latest":%s,"versions":[' \
            "$(json_str "$ARCH")" "$(json_str "$cur")" "$(json_str "$pin")" "$(json_str "$latest")"
        first=1
        echo "$list" | while read -r ver archs; do
            [ "$first" = "1" ] || printf ','
            is_latest=0; [ "$ver" = "$latest" ] && is_latest=1
            is_cur=0; [ "$ver" = "$cur" ] && is_cur=1
            is_pin=0; [ "$ver" = "$pin" ] && is_pin=1
            avail=0
            case ",$archs," in *",$ARCH,"*) avail=1 ;; esac
            if [ -n "$archs" ]; then arch_json="[\"$(echo "$archs" | sed 's/,/","/g')\"]"; else arch_json="[]"; fi
            printf '{"version":%s,"latest":%s,"current":%s,"pinned":%s,"arch_available":%s,"archs":%s}' \
                "$(json_str "$ver")" "$(json_bool $is_latest)" "$(json_bool $is_cur)" \
                "$(json_bool $is_pin)" "$(json_bool $avail)" "$arch_json"
            first=0
        done
        printf ']}\n'
        return 0
    fi
    echo "可装版本（本机架构 $ARCH，默认装最新版）："
    first=1
    echo "$list" | while read -r ver archs; do
        marks=""
        [ "$first" = "1" ] && marks="$marks 最新"
        [ "$ver" = "$cur" ] && marks="$marks 当前"
        [ "$ver" = "$pin" ] && marks="$marks 锁定"
        case ",$archs," in
            *",$ARCH,"*) avail="" ;;
            *) avail="（无 $ARCH 包，不可装）" ;;
        esac
        echo "  $ver$marks$avail"
        first=0
    done
}

cmd_check_update() {
    detect_arch || return 1
    cur=$(current_version)
    pin=$(pinned_version)
    latest=$(latest_version)
    status="unknown"; avail="null"
    if [ -z "$latest" ]; then
        # 列表拉不到时退而比对 latest 的 sha256
        want=$(fetch_sha256 latest) || want=""
        if [ -n "$want" ] && [ -x "$DAEMON" ]; then
            got=$(sha256_file "$DAEMON")
            if [ -n "$got" ] && [ "$got" = "$want" ]; then status="up_to_date"; avail="false";
            elif [ -n "$got" ]; then status="update_available"; avail="true"; fi
        fi
    elif [ "$cur" = "$latest" ]; then
        status="up_to_date"; avail="false"
    elif [ -n "$cur" ] && version_lt "$latest" "$cur"; then
        status="ahead"; avail="false"
    else
        status="update_available"; avail="true"
    fi
    script_latest=""; script_avail="null"
    cand="/tmp/tailscale-script-check.$$.sh"
    if fetch_script "$cand" 2>/dev/null; then
        script_latest=$(script_version_of "$cand")
        if [ -n "$script_latest" ]; then
            if version_lt "$SCRIPT_VERSION" "$script_latest"; then script_avail="true"; else script_avail="false"; fi
        fi
    fi
    rm -f "$cand"
    fail_msg="查更新失败：直连和镜像站都试过了，连不上或超时，当前 ${cur:-未安装} 没变，稍后再试。"
    if want_json "${1:-}"; then
        if [ "$status" = "unknown" ]; then
            printf '{"current":%s,"latest":%s,"pinned":%s,"status":"%s","update_available":%s,"script_current":"%s","script_latest":%s,"script_update_available":%s,"error":"check_failed","message":"%s"}\n' \
                "$(json_str "$cur")" "$(json_str "$latest")" "$(json_str "$pin")" "$status" "$avail" \
                "$SCRIPT_VERSION" "$(json_str "$script_latest")" "$script_avail" "$(json_escape "$fail_msg")"
            return 1
        fi
        printf '{"current":%s,"latest":%s,"pinned":%s,"status":"%s","update_available":%s,"script_current":"%s","script_latest":%s,"script_update_available":%s}\n' \
            "$(json_str "$cur")" "$(json_str "$latest")" "$(json_str "$pin")" "$status" "$avail" \
            "$SCRIPT_VERSION" "$(json_str "$script_latest")" "$script_avail"
        return 0
    fi
    if [ "$status" = "unknown" ]; then
        echo "$fail_msg" >&2
        return 1
    fi
    # 已是最新版只列一个版本号；有新版/比最新还新才当前、最新都列
    if [ "$status" = "up_to_date" ]; then
        echo "当前版本：${cur:-未安装}（最新）"
    else
        echo "当前版本：${cur:-未安装}"
        [ -n "$latest" ] && echo "最新版本：$latest"
    fi
    [ -n "$pin" ] && echo "已锁定：$pin（update 不带版本仍跟随锁定，update latest 解除）"
    if [ "$script_avail" = "true" ]; then
        echo "脚本有新版：v$SCRIPT_VERSION -> v$script_latest（$0 self-update）"
    elif [ -n "$script_latest" ]; then
        echo "脚本版本：v$SCRIPT_VERSION（最新）"
    else
        echo "脚本版本没查到：直连和镜像站都试过了，连不上或超时，不影响上面的判断。"
    fi
    case "$status" in
        up_to_date) echo "已是最新版。" ;;
        ahead) echo "当前比最新版还新（可能是测试版），不自动降级。" ;;
        update_available)
            if [ -n "$latest" ]; then echo "可更新：$0 update"; else echo "有新版可更新（版本号拉取失败）：$0 update"; fi
            ;;
    esac
}

cmd_install_update() {
    target=$(normalize_version "${1:-latest}") || { echo "版本号格式不对：${1:-}（如 v1.106.7）" >&2; return 2; }
    # 显式选版记锁定，选 latest 解除锁定；RELEASE_TAG 环境变量优先于锁定文件
    if switch_version "$target" 1; then
        if [ "$target" = "latest" ]; then
            rm -f "$PIN_FILE"
        else
            mkdir -p "$STATE_DIR"
            echo "$target" > "$PIN_FILE"
            echo "已锁定 $target，开机自启和无参启动都用这个版本；update latest 解除锁定。"
        fi
        return 0
    fi
    return 1
}

cmd_rename() {
    mkdir -p "$STATE_DIR"
    arg="${1:-auto}"
    old=$(current_hostname)
    case "$arg" in
        auto)
            suffix=""
            if [ -f "$HOSTNAME_FILE" ]; then
                suffix=$(sed -n 's/^ruinyan-tailscale-router-\([0-9a-f]*\)$/\1/p' "$HOSTNAME_FILE")
            fi
            [ -n "$suffix" ] || suffix=$(random_suffix)
            new="ruinyan-tailscale-router-$suffix"
            ;;
        default)
            new=$(os_hostname)
            [ -n "$new" ] || { echo "读不到系统默认名，改不了。可用 rename 自定义名。" >&2; return 1; }
            ;;
        back)
            [ -f "$HOSTNAME_PREV" ] || { echo "没有记录的旧名字，改不回去。" >&2; return 1; }
            new=$(cat "$HOSTNAME_PREV")
            ;;
        *)
            new=$(echo "$arg" | tr 'A-Z' 'a-z')
            ;;
    esac
    valid_hostname "$new" || { echo "名字不合法：$new（小写字母/数字/连字符，不以连字符开头结尾，≤63）" >&2; return 2; }
    if [ "$new" = "$old" ]; then echo "已经是这个名字：$new"; return 0; fi
    echo "设备名：${old:-未知} -> $new"
    echo "提醒：MagicDNS 名字会变，用了旧名的设备要更新；IP、登录状态、出口批准不受影响。"
    if [ -z "${1:-}" ]; then
        confirm "改成推荐名？" || { echo "已取消。"; return 1; }
    fi
    if is_running && [ -x "$CLI" ]; then
        if "$CLI" --socket="$SOCKET" set --help 2>&1 | grep -q "hostname"; then
            "$CLI" --socket="$SOCKET" set --hostname="$new" >>"$LOG" 2>&1 || { echo "改名失败，见 $LOG" >&2; return 1; }
        else
            build_up_args "$new"
            # shellcheck disable=SC2086
            "$CLI" --socket="$SOCKET" up $UP_ARGS >>"$LOG" 2>&1 || { echo "改名失败，见 $LOG" >&2; return 1; }
        fi
        [ -n "$old" ] && echo "$old" > "$HOSTNAME_PREV"
        echo "$new" > "$HOSTNAME_FILE"
        rm -f "$HOSTNAME_PENDING"
        echo "已改名：$new（rename back 可改回）"
    else
        [ -n "$old" ] && echo "$old" > "$HOSTNAME_PREV"
        echo "$new" > "$HOSTNAME_PENDING"
        echo "服务没在运行，已记下新名字，下次启动生效：$new"
    fi
}

script_version_of() {
    sed -n 's/^SCRIPT_VERSION="\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)".*/\1/p' "$1" 2>/dev/null | head -n 1
}
# 拉最新脚本到 $1：GitHub（经镜像）与 Gitee 双来源，都有时哈希须一致
fetch_script() {
    fs_dest="$1"
    fs_gh="/tmp/tailscale-script-gh.$$.sh"
    fs_ge="/tmp/tailscale-script-ge.$$.sh"
    rm -f "$fs_gh" "$fs_ge"
    fs_have_gh=0; fs_have_ge=0
    fetch_mirrored "$SCRIPT_URL_GITHUB" "$fs_gh" small && fs_have_gh=1
    FETCH_CONNECT_TIMEOUT=4; FETCH_MAX_TIME=12
    fetch "$SCRIPT_URL_GITEE" "$fs_ge" && [ -s "$fs_ge" ] && fs_have_ge=1
    FETCH_CONNECT_TIMEOUT=""; FETCH_MAX_TIME=""
    if [ "$fs_have_gh" = "1" ] && [ "$fs_have_ge" = "1" ]; then
        h1=$(sha256_file "$fs_gh"); h2=$(sha256_file "$fs_ge")
        if [ -n "$h1" ] && [ -n "$h2" ]; then
            if [ "$h1" != "$h2" ]; then
                echo "GitHub 与 Gitee 两份脚本不一致（可能一边还没同步），先不更新。" >&2
                rm -f "$fs_gh" "$fs_ge"
                return 1
            fi
        fi
        cp "$fs_gh" "$fs_dest" || return 1
    elif [ "$fs_have_gh" = "1" ]; then
        echo "提醒：Gitee 来源拉不到，只按 GitHub 一份判断。" >&2
        cp "$fs_gh" "$fs_dest" || return 1
    elif [ "$fs_have_ge" = "1" ]; then
        echo "提醒：GitHub 来源拉不到，只按 Gitee 一份判断。" >&2
        cp "$fs_ge" "$fs_dest" || return 1
    else
        rm -f "$fs_gh" "$fs_ge"
        return 1
    fi
    rm -f "$fs_gh" "$fs_ge"
    return 0
}
cmd_self_update() {
    check_only=0; json=0
    for a in "$@"; do
        case "$a" in
            --check) check_only=1 ;;
            --json) json=1 ;;
            *) echo "unknown option: $a" >&2; return 2 ;;
        esac
    done
    case "$0" in
        /*) self="$0" ;;
        */*) self="$(pwd)/$0" ;;
        *) self=$(command -v "$0" 2>/dev/null || echo "$0") ;;
    esac
    cand="/tmp/tailscale-script-cand.$$.sh"
    if ! fetch_script "$cand"; then
        if [ "$json" = "1" ]; then echo '{"error":"fetch_script_failed"}'; else echo "拉不到最新脚本（网络/镜像不通）。" >&2; fi
        return 1
    fi
    new_ver=$(script_version_of "$cand")
    size=$(wc -c < "$cand" 2>/dev/null || echo 0)
    if [ -z "$new_ver" ] || [ "$size" -le 10000 ] || ! head -n 1 "$cand" | grep -q '^#!/bin/sh' || ! sh -n "$cand" 2>/dev/null; then
        rm -f "$cand"
        if [ "$json" = "1" ]; then echo '{"error":"invalid_script"}'; else echo "拉到的脚本校验不过（版本/大小/语法），不更新。" >&2; fi
        return 1
    fi
    if [ "$new_ver" = "$SCRIPT_VERSION" ]; then
        rm -f "$cand"
        if [ "$json" = "1" ]; then
            printf '{"script_current":"%s","script_latest":"%s","script_update_available":false}\n' "$SCRIPT_VERSION" "$new_ver"
        else
            echo "脚本已是最新版 v$SCRIPT_VERSION。"
        fi
        return 0
    fi
    downgrade=0
    version_lt "$new_ver" "$SCRIPT_VERSION" && downgrade=1
    if [ "$check_only" = "1" ]; then
        rm -f "$cand"
        if [ "$json" = "1" ]; then
            printf '{"script_current":"%s","script_latest":"%s","script_update_available":%s}\n' \
                "$SCRIPT_VERSION" "$new_ver" "$([ "$downgrade" = "1" ] && echo false || echo true)"
        elif [ "$downgrade" = "1" ]; then
            echo "脚本当前 v$SCRIPT_VERSION，仓库里是更旧的 v$new_ver，不自动降级。"
        else
            echo "脚本有新版：v$SCRIPT_VERSION -> v$new_ver，运行 $0 self-update 更新。"
        fi
        return 0
    fi
    if [ "$downgrade" = "1" ]; then
        confirm "仓库脚本 v$new_ver 比当前 v$SCRIPT_VERSION 还旧，确定降级？" || { rm -f "$cand"; echo "已取消。"; return 1; }
    fi
    [ -w "$self" ] || { rm -f "$cand"; echo "脚本文件不可写：$self" >&2; return 1; }
    # 保留本地改过的 MODE
    cur_mode=$(sed -n 's/^MODE="\([^"]*\)".*/\1/p' "$self" | head -n 1)
    if [ -n "$cur_mode" ]; then
        sed "s/^MODE=\"[^\"]*\"/MODE=\"$cur_mode\"/" "$cand" > "$cand.mode" && mv "$cand.mode" "$cand"
    fi
    self_dir=$(dirname "$self")
    staged="$self_dir/.tailscale-start.sh.new.$$"
    cp "$cand" "$staged" || { rm -f "$cand" "$staged"; echo "写临时文件失败。" >&2; return 1; }
    rm -f "$cand"
    chmod +x "$staged"
    cp "$self" "$self.bak" 2>/dev/null
    mv "$staged" "$self" || { rm -f "$staged"; echo "替换脚本失败。" >&2; return 1; }
    if ! "$self" status >/dev/null 2>&1; then
        cp "$self.bak" "$self" 2>/dev/null; chmod +x "$self"
        echo "新脚本自检失败，已回滚旧版。" >&2
        return 1
    fi
    if [ "$json" = "1" ]; then
        printf '{"script_current":"%s","script_latest":"%s","script_update_available":false,"updated":true}\n' "$new_ver" "$new_ver"
    else
        echo "脚本已更新：v$SCRIPT_VERSION -> v$new_ver（旧版备份 $self.bak，下次运行生效，不用重启服务）。"
    fi
    return 0
}


# 卸载：逻辑只有这一份，卡片/网页都转发到这里。
# 默认保留配置（STATE_DIR 里的登录状态/设备名/锁定版本），只删
# 二进制、脚本、自启与运行残留，重装免重新授权；
# --with-state 卸干净连 STATE_DIR 一起删，须 --confirm-delete-state。
safe_rm_dir() {
    case "$1" in
        ""|"/"|"/data"|"/tmp") echo "拒绝删除危险路径：$1" >&2; return 1 ;;
        *tailscale*) rm -rf "$1" ;;
        *) echo "拒绝删除非 tailscale 路径：$1" >&2; return 1 ;;
    esac
}
cmd_uninstall() {
    with_state=0; confirm_state=0
    for a in "$@"; do
        case "$a" in
            --keep-config) with_state=0 ;;
            --with-state|--clean) with_state=1 ;;
            --confirm-delete-state) confirm_state=1 ;;
            *) echo "未知参数：$a（--keep-config 或 --with-state --confirm-delete-state）" >&2; return 2 ;;
        esac
    done
    if [ "$with_state" = "1" ] && [ "$confirm_state" != "1" ]; then
        echo "卸干净连登录状态/配置一起删须二次确认：再加 --confirm-delete-state。" >&2
        return 1
    fi
    if [ "$with_state" = "1" ]; then
        confirm "卸干净？停服务、撤销自启，删二进制、脚本和登录状态/配置，重装要重新授权。" || return 1
    else
        confirm "卸载 Tailscale？停服务、撤销自启、删二进制与脚本，保留登录状态/配置。" || return 1
    fi
    stop_daemon
    persist_remove_all >/dev/null 2>&1 || true
    rm -f "$SOCKET" "$LOG"
    safe_rm_dir "$BIN_DIR" || return 1
    if [ "$with_state" = "1" ]; then
        safe_rm_dir "$STATE_DIR" || return 1
    fi
    # 脚本自身与自更新备份一并删（正在运行的 sh 删自己没问题）；
    # 保留配置时状态目录不动，下次 install 引导下载脚本后免授权。
    case "$0" in
        */tailscale-start.sh|tailscale-start.sh) rm -f "$0" "$0.bak" "$0.bak-old" "$0.bak-pre-1.3.1" ;;
    esac
    if [ "$with_state" = "1" ]; then
        echo "已卸干净：服务、自启、二进制、脚本、登录状态/配置都删了。SSH 自动恢复（$SSH_PERSIST_DIR）不动，防锁门。"
    else
        echo "已卸载：服务、自启、二进制、脚本已删；登录状态/配置保留在 $STATE_DIR，重装免重新授权。SSH 自动恢复（$SSH_PERSIST_DIR）不动。"
    fi
}

cmd_status() {
    cur=$(current_version)
    pin=$(pinned_version)
    if want_json "${1:-}"; then
        detect_arch 2>/dev/null || ARCH=""
        running=0; is_running && running=1
        h=$(current_hostname)
        pending=""
        [ -f "$HOSTNAME_PENDING" ] && pending=$(cat "$HOSTNAME_PENDING")
        printf '{"version":%s,"script_version":%s,"pinned":%s,"running":%s,"hostname":%s,"pending_hostname":%s,"arch":%s,"mode":%s,"bin_dir":%s,"state_dir":%s}\n' \
            "$(json_str "$cur")" "$(json_str "$SCRIPT_VERSION")" "$(json_str "$pin")" "$(json_bool $running)" \
            "$(json_str "$h")" "$(json_str "$pending")" "$(json_str "$ARCH")" \
            "$(json_str "$MODE")" "$(json_str "$BIN_DIR")" "$(json_str "$STATE_DIR")"
        return 0
    fi
    echo "版本：${cur:-未安装}$([ -n "$pin" ] && echo "（锁定 $pin）")，脚本 v$SCRIPT_VERSION"
    echo "存放：$BIN_DIR（MODE=$MODE） 状态：$STATE_DIR"
    if is_running; then
        echo "运行：运行中"
        [ -x "$CLI" ] && "$CLI" --socket="$SOCKET" status 2>/dev/null | head -n 5
    else
        echo "运行：未运行"
    fi
    h=$(current_hostname)
    [ -n "$h" ] && echo "设备名：$h"
    [ -f "$HOSTNAME_PENDING" ] && echo "待生效新名：$(cat "$HOSTNAME_PENDING")"
    return 0
}

# ---- 持久化（开机自启）：detect 判档、persist 配/查/摘，带防重启循环 ----
PERSIST_FILE="$STATE_DIR/persist-method"
BOOT_GUARD_FILE="$STATE_DIR/boot-guard"
PERSIST_MIN_UPTIME="${PERSIST_MIN_UPTIME:-600}"
self_path() {
    # 开机自启登记指向持久目录那份（/tmp 那份重启就没）
    if [ "$PERSIST_BASE" != "/tmp" ] && [ -x "$PERSIST_BASE/tailscale-start.sh" ]; then
        echo "$PERSIST_BASE/tailscale-start.sh"; return
    fi
    self_abs_path
}
detect_methods() {
    METHODS=""
    if command -v systemctl >/dev/null 2>&1 && [ "$(cat /proc/1/comm 2>/dev/null)" = "systemd" ]; then METHODS="$METHODS systemd"; fi
    command -v uci >/dev/null 2>&1 && METHODS="$METHODS uci"
    HOOK_FILE=""
    [ -d /jffs/scripts ] && HOOK_FILE="/jffs/scripts/services-start"
    [ -z "$HOOK_FILE" ] && [ -f /etc/rc.local ] && HOOK_FILE="/etc/rc.local"
    [ -n "$HOOK_FILE" ] && METHODS="$METHODS hook"
    command -v crontab >/dev/null 2>&1 && METHODS="$METHODS cron"
    METHODS=$(echo "$METHODS" | sed 's/^ //')
    RECOMMENDED=$(echo "$METHODS" | cut -d' ' -f1)
    PERSIST_DIR="$(probe_persist_dir || true)"
}
method_reason() {
    case "$1" in
        systemd) echo "系统原生服务管理，enable/disable 干净" ;;
        uci) echo "UCI firewall include，配置存闪存（AX3000T 实测）" ;;
        hook) echo "启动钩子 $HOOK_FILE 加一行（各固件行为不一）" ;;
        cron) echo "crontab @reboot 兜底（部分固件重启后不持久）" ;;
    esac
}
persist_configured() {
    # 输出已配方法（可能多个），无则空
    out=""
    if command -v uci >/dev/null 2>&1 && [ "$(uci -q get firewall.tailscale.path 2>/dev/null)" = "$(self_path)" ]; then out="$out uci"; fi
    [ -f /etc/systemd/system/router-tailscale.service ] && out="$out systemd"
    if [ -n "${HOOK_FILE:-}" ] && [ -f "$HOOK_FILE" ] && grep -q "ruinyan-tailscale-persist" "$HOOK_FILE" 2>/dev/null; then out="$out hook"; fi
    if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -q "ruinyan-tailscale-persist"; then out="$out cron"; fi
    echo "$out" | sed 's/^ //'
}
persist_apply() {
    m="$1"; sp=$(self_path)
    case "$m" in
        uci)
            uci set firewall.tailscale=include && uci set firewall.tailscale.type='script' \
            && uci set firewall.tailscale.path="$sp" && uci set firewall.tailscale.enabled='1' \
            && uci commit firewall ;;
        systemd)
            cat > /etc/systemd/system/router-tailscale.service <<EOF
[Unit]
Description=router-tailscale exit node
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$sp
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
            systemctl daemon-reload && systemctl enable router-tailscale.service ;;
        hook)
            grep -q "ruinyan-tailscale-persist" "$HOOK_FILE" 2>/dev/null || \
                echo "$sp # ruinyan-tailscale-persist" >> "$HOOK_FILE"
            chmod +x "$HOOK_FILE" 2>/dev/null; true ;;
        cron)
            { crontab -l 2>/dev/null | grep -v "ruinyan-tailscale-persist"; \
              echo "@reboot $sp # ruinyan-tailscale-persist"; } | crontab - ;;
        *) return 1 ;;
    esac
}
persist_remove_all() {
    removed=""
    if command -v uci >/dev/null 2>&1 && uci -q get firewall.tailscale >/dev/null 2>&1; then
        uci delete firewall.tailscale && uci commit firewall && removed="$removed uci"
    fi
    if [ -f /etc/systemd/system/router-tailscale.service ]; then
        systemctl disable router-tailscale.service >/dev/null 2>&1
        rm -f /etc/systemd/system/router-tailscale.service
        systemctl daemon-reload >/dev/null 2>&1
        removed="$removed systemd"
    fi
    for hf in /jffs/scripts/services-start /etc/rc.local; do
        if [ -f "$hf" ] && grep -q "ruinyan-tailscale-persist" "$hf" 2>/dev/null; then
            sed -i '/ruinyan-tailscale-persist/d' "$hf" && removed="$removed hook"
        fi
    done
    if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -q "ruinyan-tailscale-persist"; then
        crontab -l 2>/dev/null | grep -v "ruinyan-tailscale-persist" | crontab - && removed="$removed cron"
    fi
    rm -f "$PERSIST_FILE" "$BOOT_GUARD_FILE"
    echo "$removed" | sed 's/^ //'
}
daemon_uptime() {
    p=$(cat "$PID_FILE" 2>/dev/null)
    [ -n "$p" ] && [ -d "/proc/$p" ] || { echo 0; return; }
    start=$(stat -c %Y "/proc/$p" 2>/dev/null || echo 0)
    now=$(date +%s)
    [ "$start" -gt 0 ] && echo $((now - start)) || echo 0
}
persist_gate() {
    # 配前验稳：没跑稳不给配，防开机自启变无限重启
    if ! is_running; then
        echo "拒绝配持久化：daemon 没在运行。先手动启动跑稳再配。" >&2; return 1
    fi
    up=$(daemon_uptime)
    if [ "$up" -lt "$PERSIST_MIN_UPTIME" ]; then
        echo "拒绝配持久化：daemon 才稳定运行 ${up}s，需满 ${PERSIST_MIN_UPTIME}s。跑稳再配，防开机自启变重启循环。" >&2; return 1
    fi
    mem=$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null)
    if [ -n "$mem" ] && [ "$mem" -lt 32768 ]; then
        echo "拒绝配持久化：可用内存仅 $((mem/1024))MB，太紧。先解决内存再配。" >&2; return 1
    fi
    return 0
}
boot_guard_check() {
    # 开机自启路径调用：短命启动连续 3 次判定重启循环，自动摘持久化
    [ -f "$PERSIST_FILE" ] || return 0
    now=$(date +%s); last=0; count=0
    if [ -f "$BOOT_GUARD_FILE" ]; then
        last=$(cut -d' ' -f1 "$BOOT_GUARD_FILE" 2>/dev/null); count=$(cut -d' ' -f2 "$BOOT_GUARD_FILE" 2>/dev/null)
        case "$last" in ''|*[!0-9]*) last=0 ;; esac
        case "$count" in ''|*[!0-9]*) count=0 ;; esac
    fi
    if [ "$last" -gt 0 ] && [ $((now - last)) -lt "$PERSIST_MIN_UPTIME" ]; then
        count=$((count + 1))
    else
        count=1
    fi
    mkdir -p "$STATE_DIR" 2>/dev/null
    echo "$now $count" > "$BOOT_GUARD_FILE"
    if [ "$count" -ge 3 ]; then
        log "boot guard: $count short-lived starts, suspected reboot loop; removing persistence, not starting"
        detect_methods; persist_remove_all >/dev/null
        echo "[tailscale-start] 疑似重启循环，已自动撤销开机自启，本次不启动。排查后手动启动跑稳再 persist。" >&2
        return 1
    fi
    return 0
}
cmd_persist() {
    sub="${1:-apply}"; method=""; json=0
    [ $# -gt 0 ] && shift
    while [ $# -gt 0 ]; do
        case "$1" in
            --method) method="${2:-}"; shift 2 ;;
            --method=*) method="${1#--method=}"; shift ;;
            --json) json=1; shift ;;
            status|remove) sub="$1"; shift ;;
            *) shift ;;
        esac
    done
    detect_methods
    case "$sub" in
        status)
            configured=$(persist_configured)
            if [ "$json" = "1" ]; then
                printf '{"configured":%s,"available":"%s","recommended":%s}\n' \
                    "$(json_str "$configured")" "$METHODS" "$(json_str "$RECOMMENDED")"
            else
                echo "已配开机自启: ${configured:-无}"
                echo "可用方案: ${METHODS:-无}${RECOMMENDED:+（推荐 $RECOMMENDED）}"
            fi
            return 0 ;;
        remove)
            removed=$(persist_remove_all)
            echo "已撤销开机自启: ${removed:-（本来就没配）}。二进制与登录状态保留。"
            return 0 ;;
    esac
    if [ -z "$METHODS" ]; then
        echo "没测到持久化手段（无 systemd/UCI/钩子/cron），配不了开机自启。脚本放外置存储手动启动。" >&2
        return 1
    fi
    persist_gate || return 1
    configured=$(persist_configured)
    if [ -z "$method" ]; then
        if [ -t 0 ] && [ "$ASSUME_YES" != "1" ] && [ "$(echo "$METHODS" | wc -w)" -gt 1 ]; then
            echo "可用持久化方案："
            i=1
            for m in $METHODS; do
                mark=""; [ "$m" = "$RECOMMENDED" ] && mark="（推荐）"
                echo "  $i) $m$mark — $(method_reason "$m")"
                i=$((i + 1))
            done
            printf '选编号（回车=推荐 %s）: ' "$RECOMMENDED"
            read -r choice
            if [ -n "$choice" ]; then
                method=$(echo "$METHODS" | cut -d' ' -f"$choice")
                [ -n "$method" ] || { echo "无效选择" >&2; return 1; }
            else
                method="$RECOMMENDED"
            fi
        else
            method="$RECOMMENDED"
        fi
    fi
    case " $METHODS " in *" $method "*) ;; *) echo "方案 $method 本机不可用（可用: $METHODS）" >&2; return 1 ;; esac
    echo "将用 $method 配开机自启：$(method_reason "$method")，指向 $(self_path)"
    [ -n "$configured" ] && [ "$configured" != "$method" ] && echo "注意：已配 $configured，确认后先摘旧的再配新的（只配一种）。"
    echo "防重启循环：daemon 已稳定运行满 ${PERSIST_MIN_UPTIME}s 才配；开机短命启动连续 3 次自动撤销自启。"
    confirm "确认配开机自启？" || { echo "已取消，未改动。"; return 1; }
    [ -n "$configured" ] && persist_remove_all >/dev/null
    if persist_apply "$method"; then
        mkdir -p "$STATE_DIR" 2>/dev/null
        echo "$method" > "$PERSIST_FILE"
        rm -f "$BOOT_GUARD_FILE"
        echo "已配开机自启（$method）。重启路由器验证：ps | grep tailscale 有进程才算数。"
    else
        echo "配持久化失败（$method），未声称成功。检查权限后重试。" >&2
        return 1
    fi
}

# ---- SSH 自动恢复（可选，默认关）：/etc 重启不持久的机型，开机把
# authorized_keys 与主机密钥从独立目录恢复回去。目录与 UCI 登记与
# RuiNyanRouter 的 tools/router-ssh 完全同一套（/data/router-ssh/ +
# firewall.router_ssh），两边装哪个都行、重复 enable 幂等、不冲突；
# disable 摘的是同一登记，装了 RuiNyanRouter 的注意这点。 ----
SSH_PERSIST_DIR="${ROUTER_SSH_DIR:-$PERSIST_BASE/router-ssh}"
SSH_AUTH_TARGET="${SSH_AUTHORIZED_KEYS_TARGET:-/etc/dropbear/authorized_keys}"
SSH_HOSTKEY_DIR="${SSH_HOSTKEY_TARGET_DIR:-/etc/dropbear}"
SSH_OPENSSH_DIR="${SSH_OPENSSH_HOSTKEY_DIR:-/etc/ssh}"

ssh_persist_write_restore() {
    mkdir -p "$SSH_PERSIST_DIR" || return 1
    cat > "$SSH_PERSIST_DIR/restore-ssh.sh" <<'RESTORE_EOF'
#!/bin/sh
# SSH 自动恢复：开机把公钥与主机密钥从 /data/router-ssh/ 恢复回去。
# 与 RuiNyanRouter tools/router-ssh 同一套目录/登记，可互换。
# --dry-run 只打印将恢复什么，不建目录、不复制、不改权限。
set -u
DIR="${ROUTER_SSH_DIR:-$PERSIST_BASE/router-ssh}"
AUTH_TARGET="${SSH_AUTHORIZED_KEYS_TARGET:-/etc/dropbear/authorized_keys}"
HOSTKEY_TARGET_DIR="${SSH_HOSTKEY_TARGET_DIR:-/etc/dropbear}"
OPENSSH_TARGET_DIR="${SSH_OPENSSH_HOSTKEY_DIR:-/etc/ssh}"
DRY=0
for a in "$@"; do
    case "$a" in
        --dry-run) DRY=1 ;;
        *) echo "用法: restore-ssh.sh [--dry-run]" >&2; exit 2 ;;
    esac
done
run() {
    if [ "$DRY" = "1" ]; then echo "[dry-run] $*"; else "$@"; fi
}
run mkdir -p "$(dirname "$AUTH_TARGET")" "$HOSTKEY_TARGET_DIR"
if [ -f "$DIR/authorized_keys" ]; then
    if run cp "$DIR/authorized_keys" "$AUTH_TARGET" && run chmod 600 "$AUTH_TARGET"; then
        [ "$DRY" = "1" ] && echo "[dry-run] would restore authorized_keys: $DIR/authorized_keys -> $AUTH_TARGET" \
            || echo "router-ssh: authorized_keys restored"
    fi
else
    echo "router-ssh: no authorized_keys backup in $DIR" >&2
fi
for k in "$DIR"/dropbear_*_host_key; do
    [ -f "$k" ] || continue
    if run cp "$k" "$HOSTKEY_TARGET_DIR/$(basename "$k")" && \
        run chmod 600 "$HOSTKEY_TARGET_DIR/$(basename "$k")"; then
        [ "$DRY" = "1" ] && echo "[dry-run] would restore host key: $k -> $HOSTKEY_TARGET_DIR/$(basename "$k")" \
            || echo "router-ssh: host key restored: $(basename "$k")"
    fi
done
for k in "$DIR"/ssh_host_*_key; do
    [ -f "$k" ] || continue
    run mkdir -p "$OPENSSH_TARGET_DIR"
    if run cp "$k" "$OPENSSH_TARGET_DIR/$(basename "$k")" && \
        run chmod 600 "$OPENSSH_TARGET_DIR/$(basename "$k")"; then
        [ "$DRY" = "1" ] && echo "[dry-run] would restore host key: $k -> $OPENSSH_TARGET_DIR/$(basename "$k")" \
            || echo "router-ssh: host key restored: $(basename "$k")"
    fi
done
exit 0
RESTORE_EOF
    chmod 600 "$SSH_PERSIST_DIR/restore-ssh.sh"
}

ssh_persist_registered() {
    command -v uci >/dev/null 2>&1 || return 1
    [ "$(uci -q get firewall.router_ssh.path 2>/dev/null)" = "$SSH_PERSIST_DIR/restore-ssh.sh" ] \
        && [ "$(uci -q get firewall.router_ssh.enabled 2>/dev/null)" = "1" ]
}

cmd_ssh_persist() {
    sub="${1:-status}"; [ $# -gt 0 ] && shift
    case "$sub" in
        status)
            echo "SSH 自动恢复目录: $SSH_PERSIST_DIR"
            if [ -f "$SSH_PERSIST_DIR/authorized_keys" ]; then echo "公钥备份: 有"; else echo "公钥备份: 无"; fi
            hk=0
            for k in "$SSH_PERSIST_DIR"/dropbear_*_host_key "$SSH_PERSIST_DIR"/ssh_host_*_key; do
                [ -f "$k" ] && hk=$((hk + 1))
            done
            echo "主机密钥备份: $hk 个"
            if ssh_persist_registered; then
                echo "开机恢复: 已登记（UCI firewall.router_ssh）"
            elif command -v uci >/dev/null 2>&1; then
                echo "开机恢复: 未登记（默认关，ssh-persist enable 开启）"
            else
                echo "开机恢复: 本机无 UCI，需把 $SSH_PERSIST_DIR/restore-ssh.sh 加到开机钩子"
            fi
            ;;
        enable)
            if [ ! -f "$SSH_AUTH_TARGET" ] && [ ! -f "$SSH_PERSIST_DIR/authorized_keys" ]; then
                echo "没找到 $SSH_AUTH_TARGET：先把公钥放进去、确认能公钥登录再 enable。" >&2
                return 1
            fi
            echo "将备份公钥与主机密钥到 $SSH_PERSIST_DIR（600），并登记开机恢复。"
            echo "与 RuiNyanRouter 同一套目录/登记，重复开启幂等、不冲突。"
            confirm "确认开启 SSH 自动恢复？" || { echo "已取消，未改动。"; return 1; }
            mkdir -p "$SSH_PERSIST_DIR" || return 1
            chmod 700 "$SSH_PERSIST_DIR" 2>/dev/null
            if [ -f "$SSH_AUTH_TARGET" ]; then
                cp "$SSH_AUTH_TARGET" "$SSH_PERSIST_DIR/authorized_keys" \
                    && chmod 600 "$SSH_PERSIST_DIR/authorized_keys" \
                    && echo "已备份公钥: $SSH_AUTH_TARGET -> $SSH_PERSIST_DIR/authorized_keys"
            fi
            for k in "$SSH_HOSTKEY_DIR"/dropbear_*_host_key "$SSH_OPENSSH_DIR"/ssh_host_*_key; do
                [ -f "$k" ] || continue
                cp "$k" "$SSH_PERSIST_DIR/$(basename "$k")" \
                    && chmod 600 "$SSH_PERSIST_DIR/$(basename "$k")" \
                    && echo "已备份主机密钥: $(basename "$k")"
            done
            ssh_persist_write_restore || return 1
            if command -v uci >/dev/null 2>&1; then
                uci set firewall.router_ssh=include \
                    && uci set firewall.router_ssh.path="$SSH_PERSIST_DIR/restore-ssh.sh" \
                    && uci set firewall.router_ssh.enabled=1 \
                    && uci commit firewall \
                    && echo "已登记 UCI include firewall.router_ssh 开机恢复。"
            else
                echo "本机没有 uci：请把 $SSH_PERSIST_DIR/restore-ssh.sh 加到你的开机钩子。"
            fi
            echo "装完请重启一次确认：SSH 还能连、主机密钥指纹没变。"
            ;;
        disable)
            echo "将撤销开机恢复登记（UCI firewall.router_ssh），备份文件保留在 $SSH_PERSIST_DIR。"
            echo "注意：与 RuiNyanRouter 同一登记，关这里等于两边一起关。"
            confirm "确认关闭 SSH 自动恢复？" || { echo "已取消，未改动。"; return 1; }
            if command -v uci >/dev/null 2>&1 && uci -q get firewall.router_ssh >/dev/null 2>&1; then
                uci delete firewall.router_ssh && uci commit firewall \
                    && echo "已撤销开机恢复登记。备份保留，重新 enable 即可恢复。"
            else
                echo "本来就没登记，未改动。"
            fi
            ;;
        restore)
            if [ -f "$SSH_PERSIST_DIR/restore-ssh.sh" ]; then
                sh "$SSH_PERSIST_DIR/restore-ssh.sh" "$@"
            else
                echo "还没 enable 过（无 $SSH_PERSIST_DIR/restore-ssh.sh），先 ssh-persist enable。" >&2
                return 1
            fi
            ;;
        *) echo "用法: $0 ssh-persist [status|enable|disable|restore [--dry-run]]" >&2; return 2 ;;
    esac
}


cmd_detect() {
    has_uci=0; command -v uci >/dev/null 2>&1 && has_uci=1
    has_systemd=0
    if command -v systemctl >/dev/null 2>&1 && [ "$(cat /proc/1/comm 2>/dev/null)" = "systemd" ]; then has_systemd=1; fi
    hook=""
    [ -d /jffs/scripts ] && hook="/jffs/scripts/services-start"
    [ -z "$hook" ] && [ -f /etc/rc.local ] && hook="/etc/rc.local"
    [ -z "$hook" ] && command -v crontab >/dev/null 2>&1 && hook="crontab @reboot"
    persist_dir=""
    for d in /data /jffs /opt; do
        if [ -d "$d" ] && [ -w "$d" ]; then persist_dir="$d"; break; fi
    done
    free_kb=""
    [ -n "$persist_dir" ] && free_kb=$(df -k "$persist_dir" 2>/dev/null | awk 'NR==2{print $4}')
    if [ "$has_uci" = "1" ]; then tier="uci"; advice="用 UCI firewall include 开机自启（README 第 4 节，AX3000T 实测）"
    elif [ "$has_systemd" = "1" ]; then tier="systemd"; advice="写 oneshot unit 并 systemctl enable（README 持久化分档）"
    elif [ -n "$hook" ] && [ -n "$persist_dir" ]; then tier="hook"; advice="脚本放 $persist_dir，在 $hook 加一行脚本绝对路径"
    else tier="none"; advice="没测到持久化手段：脚本放外置存储手动启动，或每次开机手动跑，不保证自启"
    fi
    if want_json "${1:-}"; then
        printf '{"tier":"%s","uci":%s,"systemd":%s,"hook":%s,"persist_dir":%s,"free_kb":%s,"advice":"%s"}\n' \
            "$tier" "$(json_bool "$has_uci")" "$(json_bool "$has_systemd")" \
            "$(json_str "$hook")" "$(json_str "$persist_dir")" "${free_kb:-null}" "$(json_escape "$advice")"
    else
        echo "持久化档位: $tier"
        echo "  UCI: $([ "$has_uci" = "1" ] && echo 有 || echo 无)  systemd: $([ "$has_systemd" = "1" ] && echo 有 || echo 无)  启动钩子: ${hook:-无}"
        echo "  持久目录: ${persist_dir:-无}${free_kb:+（可用约 $((free_kb/1024))MB）}"
        echo "建议: $advice"
        echo "注: 检测只看当前环境，持久目录重启后是否保留请重启验证（ps | grep tailscale）。"
    fi
}

case "$CMD" in
    help|-h|--help) usage ;;
    detect) cmd_detect "${1:-}" ;;
    persist) self_copy_to_persist "$@"; acquire_lock; cmd_persist "$@" ;;
    ssh-persist) acquire_lock; cmd_ssh_persist "$@" ;;
    versions) cmd_versions "${1:-}" ;;
    check-update) cmd_check_update "${1:-}" ;;
    status) cmd_status "${1:-}" ;;
    self-update) acquire_lock; cmd_self_update "$@" ;;
    start)
        self_copy_to_persist "$@"
        acquire_lock
        if [ ! -t 0 ]; then boot_guard_check || exit 1; fi
        wait_network
        start_service
        ;;
    install|update)
        self_copy_to_persist "$@"
        acquire_lock
        cmd_install_update "${1:-latest}"
        ;;
    rename)
        acquire_lock
        cmd_rename "${1:-}"
        ;;
    uninstall)
        acquire_lock
        cmd_uninstall "$@"
        ;;
    stop)
        acquire_lock
        stop_daemon
        echo "已停止（开机自启还在，重启路由器会再起来；彻底不用见 README 卸载）。"
        ;;
    restart)
        acquire_lock
        stop_daemon
        wait_network
        start_service
        ;;
esac
