#!/bin/sh
# 编译精简版 tailscale-small（二合一，保留 SOCKS5/outboundproxy）
# 用法: ./build.sh v1.106.6 [输出目录] [架构 arm64|armv7|x86_64|x86|mips|windows-amd64|windows-arm64|windows-i386|windows-arm|darwin-amd64|darwin-arm64]
set -eu
VERSION="${1:?usage: build.sh <tailscale-tag> [outdir]}"
OUT="${2:-.}"
ARCH="${3:-arm64}"
GOOS=linux; EXT=
case "$ARCH" in
  arm64) GOARCH=arm64; GOARM=; GOMIPS= ;;
  armv7) GOARCH=arm; GOARM=7; GOMIPS= ;;
  x86_64) GOARCH=amd64; GOARM=; GOMIPS= ;;
  x86) GOARCH=386; GOARM=; GOMIPS= ;;
  mips) GOARCH=mipsle; GOARM=; GOMIPS=softfloat ;;
  windows-amd64) GOOS=windows; GOARCH=amd64; GOARM=; GOMIPS=; EXT=.exe ;;
  windows-arm64) GOOS=windows; GOARCH=arm64; GOARM=; GOMIPS=; EXT=.exe ;;
  windows-i386) GOOS=windows; GOARCH=386; GOARM=; GOMIPS=; EXT=.exe ;;
  windows-arm) GOOS=windows; GOARCH=arm; GOARM=7; GOMIPS=; EXT=.exe ;;
  darwin-amd64) GOOS=darwin; GOARCH=amd64; GOARM=; GOMIPS= ;;
  darwin-arm64) GOOS=darwin; GOARCH=arm64; GOARM=; GOMIPS= ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 1 ;;
esac
export GOOS GOARCH GOARM GOMIPS
echo "build arch=$ARCH GOARCH=$GOARCH GOARM=${GOARM:-} GOMIPS=${GOMIPS:-}"
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
git clone --depth 1 --branch "$VERSION" https://github.com/tailscale/tailscale.git "$WORK/src"
cd "$WORK/src"
# 75 个 ts_omit_* 裁剪 + ts_include_cli 合并命令与守护进程；不裁 outboundproxy（SOCKS5）
TAGS="ts_include_cli,ts_omit_ace,ts_omit_acme,ts_omit_androidbin,ts_omit_androiddns,ts_omit_appconnectors,ts_omit_aws,ts_omit_bird,ts_omit_cachenetmap,ts_omit_captiveportal,ts_omit_capture,ts_omit_cliconndiag,ts_omit_clientmetrics,ts_omit_clientupdate,ts_omit_cloud,ts_omit_colorable,ts_omit_completion,ts_omit_completion_scripts,ts_omit_conn25,ts_omit_connreject,ts_omit_dbus,ts_omit_debug,ts_omit_debugeventbus,ts_omit_debugportmapper,ts_omit_desktop_sessions,ts_omit_dnsresolvecache,ts_omit_doctor,ts_omit_drive,ts_omit_exitnodehealth,ts_omit_favorites,ts_omit_flashappliance,ts_omit_gro,ts_omit_hujsonconf,ts_omit_identityfederation,ts_omit_ipnbus,ts_omit_iptables,ts_omit_kube,ts_omit_linkspeed,ts_omit_linuxdnsfight,ts_omit_listenrawdisco,ts_omit_logtail,ts_omit_netlog,ts_omit_networkmanager,ts_omit_oauthkey,ts_omit_osrouter,ts_omit_peerapiclient,ts_omit_portlist,ts_omit_portmapper,ts_omit_posture,ts_omit_qrcodes,ts_omit_relayserver,ts_omit_remoteconfig,ts_omit_resolved,ts_omit_routecheck,ts_omit_runtimemetrics,ts_omit_sdnotify,ts_omit_serve,ts_omit_serviceclientprefs,ts_omit_ssh,ts_omit_synology,ts_omit_syslog,ts_omit_syspolicy,ts_omit_systray,ts_omit_taildrop,ts_omit_tailnetlock,ts_omit_tap,ts_omit_tpm,ts_omit_tundevstats,ts_omit_unixsocketidentity,ts_omit_useexitnode,ts_omit_useproxy,ts_omit_usermetrics,ts_omit_useroutes,ts_omit_wakeonlan,ts_omit_webbrowser,ts_omit_webclient"
CGO_ENABLED=0 go build -tags "$TAGS" -trimpath -ldflags="-s -w" -o "$OUT/tailscale-small-$ARCH$EXT" ./cmd/tailscaled
upx --best --lzma "$OUT/tailscale-small-$ARCH$EXT" || echo "UPX failed for $ARCH, keep uncompressed"
cd "$OUT"
sha256sum "tailscale-small-$ARCH$EXT" > "tailscale-small-$ARCH$EXT.sha256"
ls -lh "tailscale-small-$ARCH$EXT" "tailscale-small-$ARCH$EXT.sha256"
cat "tailscale-small-$ARCH$EXT.sha256"
