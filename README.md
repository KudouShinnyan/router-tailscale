# 路由器 Tailscale 出口节点（支持 SSH 的小空间路由器）

把家里路由器变成 Tailscale 出口节点：外地/国外机器加入同一 tailnet 后，
流量经家里宽带出去，拿到家里宽带的国内出口 IP。

**什么时候需要**：程序/机器跑在国外、出口 IP 被国内服务（如微信协议端）
拒绝时才走这条路。机器在国内能直连的不用折腾。没有路由器当出口、
想先试免费隧道的，看 [RuiNyanBot 的 wechat-exit 说明](https://github.com/KudouShinnyan/RuiNyanBot/blob/main/tools/wechat-exit/README.md)
（WARP 等实测记录，扫码登录未测、不保证可行）。

出口之外，同一套还能远程访问家里：广播并批准子网路由后，
外地设备能按局域网 IP SSH 到家里电脑/WSL/NAS、打开它们的
网页后台、用文件共享，不用给每台设备装 Tailscale；路由器
本身也能经 tailnet IP 或局域网 IP SSH、管理页访问。
完整流程见下面「[连接家里子网设备](#连接家里子网设备完整流程)」一节。

## 适用情况

- 通用条件：路由器支持 SSH（能拿到 root SSH，不限原厂还是类 OpenWrt
  底子；不是所有原厂固件都行）、有 `/data` 之类持久目录、
  闪存/内存小装不下官方 tailscale。满足这些的设备都可按本流程参考，差异自担。
- **实测例子：小米 AX3000T（RD03）原厂固件**，保留米家、不刷 OpenWrt，
  以下流程在这台上实测跑通；文中具体数字（/data 剩余、256MB 内存等）
  是这台的实测值，其他设备按自身情况调整。
- 只有精简二合一单文件 `tailscale-small`（约 4.3MB）：官方源码
  用 `ts_include_cli` 合并命令与守护进程，`ts_omit_*` 裁掉用不上的功能
  （只留出口节点、用户态网络、NAT 穿透、DNS 等必需项），
  `-trimpath -ldflags="-s -w"` 后 UPX `--best --lzma`（见 [`build.sh`](build.sh)）。
  同一文件按文件名切换：软链接叫 `tailscale` 是命令、其他名字是守护进程。
  裁剪版只做出口节点：SSH、Serve/Funnel、Taildrop、TUN/OS 路由等都没有。
  GitHub Actions 每天查官方最新版，比已发布的新就自动编译发 Release
  （tag `router-tailscale-v<官方版本>`，附各架构 `.sha256`），
  二进制不进仓库本体。脚本默认拉 latest 并用附带 sha256 校验，
  `/data` 里旧版 sha 对不上会自动重新下载覆盖；
  `RELEASE_TAG` 环境变量可锁定版本。保留 SOCKS5
  （`outboundproxy` 没裁）：脚本探测 `--help` 有 `socks5-server`
  就带 `--socks5-server=0.0.0.0:1055` 启动，使用方连路由器
  tailnet IP:1055 经家里宽带出去；`SOCKS5_ADDR` 环境变量可改
  地址、设空关闭，旧版二进制没这参数则不加。
- 存放模式默认 `data`（持久）：放 `/data/tailscale-bin/`（闪存，重启还在、
  不占内存，实测机 `/data` 约剩 20MB 也够），开机自启默认这个。
  `tmp` 放 `/tmp`（RAM，重启重新下载、占内存）。
  存放由脚本顶部 `MODE` 那行决定，手动和开机自启都按它：
  想用 `tmp` 把 `MODE="data"` 改成 `MODE="tmp"`；
  UCI `path` 不带参数，只写脚本路径。
  登录状态存 `/data/tailscale/state`。
- 小内存机（实测机 256MB）：我们实测机跑全量版默认 TUN 模式时路由器重启过，这才改精简版 + 用户态网络；其他机型表现不一。脚本固定
  用户态网络（`--tun=userspace-networking`，不建 TUN、不改防火墙），
  `GOMEMLIMIT=32MiB`（可同名环境变量覆盖）压内存。用户态出口只转发
  TCP/UDP（和 ping），微信长连是 TCP，够用。
- 已刷 OpenWrt 的不用这套：`opkg install tailscale` 或 LuCI 插件。
- 家里有 NAS/服务器等能跑 Docker 的机器，不用动路由器：
  直接跑镜像当出口，见下面「Docker 版」一节。

## 流程（实测跑通）

### 1. 开 SSH 流程

拿到 root SSH 后后面的步骤通用。

<details>
<summary><b>小米 / Padavan / OpenWrt / 极路由 / K2P / 梅林 / 通用 Linux（点开看）</b></summary>

<details>
<summary>小米 AX3000T 原厂固件（XMiR-Patcher，实测）</summary>

1. 电脑连路由器，下载 XMiR-Patcher（[openwrt-xiaomi/xmir-patcher](https://github.com/openwrt-xiaomi/xmir-patcher)），Windows 运行 `run.bat`，macOS/Linux 运行 `./run.sh`（需 Python 3.8+）。
2. IP 非默认 `192.168.31.1` 先选 `1 - Set IP-address` 改 IP。
3. 选 `2 - Connect to device (install exploit)`，输入路由器后台管理密码，临时开启 SSH。
4. 选 `0` 退出。固化（`6 - Install permanent SSH`）可选，装完再回来做也行，不固化重启后 SSH 可能没了要重开。
5. 验证 `ssh root@192.168.31.1`，密码默认 `root`。WinSCP 选 SCP（dropbear 无 sftp-server）。
</details>

<details>
<summary>Padavan（老毛子，如 K2P）</summary>

1. 登录后台（常见默认 `192.168.123.1`，账号密码常见 `admin/admin`，以固件为准）。
2. 系统管理 → 服务 → 启用 SSH 服务，端口默认 22，保存应用。
3. 验证 `ssh root@192.168.123.1`，密码为后台管理员密码（改过后台密码就用新密码；部分固件需先在管理员设置改一次密码才生效）。
4. 持久目录常用 `/etc/storage`，脚本与状态放那里重启不丢。
</details>

<details>
<summary>OpenWrt</summary>

1. 官方 OpenWrt 默认已开 dropbear SSH（LAN 侧 22 端口），首次先在 LuCI（`192.168.1.1`）或 telnet/串口给 root 设密码：LuCI 系统 → 管理权 → 设置密码，或命令行 `passwd`。
2. 没开时 LuCI 系统 → 管理权 → SSH 访问确认启用、端口 22、接口选 LAN；或命令行 `/etc/init.d/dropbear enable && /etc/init.d/dropbear start`。
3. 验证 `ssh root@192.168.1.1`。公钥在 LuCI 系统 → 管理权 → SSH 密钥添加。
4. 不要把 22 端口开放到 WAN/公网。
</details>

<details>
<summary>极路由（HiWiFi，如极路由2 HC5761）</summary>

1. 原厂固件 SSH 默认关，用社区工具 hiwifi-ssh-launcher（[imcdd/hiwifi-ssh-launcher](https://github.com/imcdd/hiwifi-ssh-launcher)）在局域网电脑运行，按提示填路由器 IP（默认 `192.168.199.1`）回车临时打开 22 端口。固件太旧开不了时先升级官方固件到 1.4.x 再试。
2. 打开后有时间限制（约 5 分钟自动关），马上连接：`ssh root@192.168.199.1`，密码为后台管理密码。老 dropbear 算法兼容参数：`ssh -oKexAlgorithms=+diffie-hellman-group14-sha1 -oHostKeyAlgorithms=+ssh-rsa -oPubkeyAcceptedAlgorithms=+ssh-rsa root@192.168.199.1`。
3. 要长期用：连上后往 `/etc/rc.local` 加一行 `/usr/sbin/dropbear -P /var/run/dropbear.1.pid -p 1022`，重启后用 1022 端口连；或刷 OpenWrt/Padavan 后按上面对应流程。
</details>

<details>
<summary>斐讯 K2P 官方固件</summary>

官方固件没有 SSH 开关，常见路子是先开 telnet 再装 dropbear，分版本：

1. 官改固件：高级设置里直接打开 telnet/SSH，SSH 用户名 `admin`，密码为后台密码，连 `192.168.2.1`。
2. 官方固件 V22.5.7.85 及以前：配置文件恢复法开 telnet（按 WAN 口 MAC 生成配置文件，后台恢复配置，重启后 telnet 连 `192.168.2.1`）；之后版本加密方式变了，此法失效，改刷官改或 Breed 后再开。
3. telnet 进去后装 SSH：`opkg install` 对应 mt7621 的 dropbear 包，`/etc/init.d/dropbear enable`，`passwd root` 设密码，`/etc/init.d/dropbear start`，之后 `ssh root@192.168.2.1`。装好 SSH 建议关 telnet（无密码风险）。
4. 金色博通版（B1/B2）与银色版（A1/A2）固件不通用，刷官改/Breed 前先分清版本。
</details>

<details>
<summary>梅林（Asuswrt-Merlin，华硕等）</summary>

1. 后台（常见 `192.168.50.1` 或 `router.asus.com`）系统管理 → 系统设置 → 启用 SSH 选 `LAN only`，端口默认 22，应用本页面设置。
2. 同页 Enable JFFS custom scripts and configs 选「是」（脚本自启用）。
3. 验证 `ssh admin@192.168.50.1`（用户名为后台登录名），密码为后台密码。持久目录 `/jffs`。
</details>

<details>
<summary>小米老机型开发版固件（mini / 3G / Pro 等）</summary>

1. 先刷对应机型开发版 ROM（稳定版不支持开 SSH）。
2. 米家/MiWiFi App 绑定路由器后，打开 `d.miwifi.com/rom/ssh` 下载 SSH 工具包，记下页面给的 root 密码。
3. 工具包 bin 改名 `miwifi_ssh.bin` 放 FAT32 U 盘根目录（删掉其他 bin），断电插 U 盘，按住 reset 通电，黄灯闪烁松手，自动重启后蓝灯。
4. 验证 `ssh root@192.168.31.1`，密码为下载页给的那串；老 dropbear 可能要加 `-oKexAlgorithms=+diffie-hellman-group1-sha1`。
</details>

<details>
<summary>通用 Linux（NAS / 软路由 / 服务器）</summary>

1. Debian/Ubuntu：`sudo apt install openssh-server && sudo systemctl enable --now ssh`。
2. 其他发行版装 openssh-server 后启用 sshd 服务；确认防火墙放行 22（或自定端口）。
3. 验证 `ssh <用户>@<IP>`；公钥加到 `~/.ssh/authorized_keys`（目录 700、文件 600）。
</details>

开 SSH 风险自担，不要把 22 端口映射到公网。
</details>

拉脚本统一先放 `/tmp`（所有固件都有，不用管持久目录在哪）；脚本运行时自己探测持久目录（小米/OpenWrt `/data`、OpenWrt `/overlay`、Padavan `/etc/storage`、梅林 `/jffs`、Entware `/opt`，逐个试写、tmpfs/ramfs 不算持久、可用空间不足 8MB 跳过），把自身复制过去，安装日志会写清复制到的位置；都没有就不装到 `/tmp`，明说装外置存储后再跑。

### 2. curl 拉脚本并首次运行

路由器自带 `wget` 不支持 https，用 `curl`。SSH 登录后整段跑
（经 gh-proxy 镜像，国内一般通）：

```sh
curl -L -o /tmp/tailscale-start.sh https://gh-proxy.com/https://raw.githubusercontent.com/KudouShinnyan/router-tailscale/main/tailscale-start.sh && chmod +x /tmp/tailscale-start.sh && /tmp/tailscale-start.sh
```

镜像不通换直连（或把 `gh-proxy.com` 换其他镜像前缀如
`mirror.ghproxy.com`）：

```sh
curl -L -o /tmp/tailscale-start.sh https://raw.githubusercontent.com/KudouShinnyan/router-tailscale/main/tailscale-start.sh && chmod +x /tmp/tailscale-start.sh && /tmp/tailscale-start.sh
```

也可以电脑下载脚本用 WinSCP 传到 `/tmp/` 再 `chmod +x` 手动跑。
跑起来后脚本自动复制自身到探测到的持久目录（如 `/data/tailscale-start.sh`），
日志里会写位置；之后日常管理、开机自启都用持久目录那份路径
（下面命令以 `/data` 为例，日志写的是哪就用哪）。
（闪存不够、持久目录放不下二进制的设备：改持久目录那份脚本顶部
`MODE="tmp"`，二进制放 RAM 重启重新下载；一般设备不用管这一条。）

脚本下载对应架构包时先直连 GitHub，不通逐个换镜像
（mirror.ghproxy.com、gh-proxy.com、ghfast.top、ghproxy.net），
校验体积、sha256（拉 Release 附带的对应架构 `.sha256`，没
sha256sum 的固件退 openssl）、可执行性，不过换下一个源。
查更新/版本列表/脚本自查这类小文件同样逐个换源且每源短超时，
全失败明说「直连和镜像站都试过了，连不上或超时」，不报未知。
镜像列表 `MIRRORS` 可环境变量覆盖；
默认拉 latest，`RELEASE_TAG=router-tailscale-v1.106.7` 可锁定版本。

### 3. 两次授权（两个不同链接，都只在第一次）

整个流程要授权**两次**，是两个不同的链接、批准两台不同的设备，
别混：

**第一次：授权路由器加入。** 首次运行脚本，路由器 SSH 终端会直接
显示登录链接（脚本从日志提取打印，卡着没输出先看
`/tmp/tailscale-start.log`，别判定连不上——实测官方控制面
`controlplane.tailscale.com` 路由器直连能通，卡住多半是等授权）。
浏览器打开这个链接，用 Tailscale 账号授权（可选 GitHub 等登录方式，
固定用同一个），批准的是**路由器这台设备**加入 tailnet。
授权后脚本自动继续。再到 Tailscale 管理后台找到这台路由器，
Edit route settings 勾选 Use as exit node 批准出口节点。

**第二次：授权使用方机器加入。** 路由器上线后，要走出口的那台
机器加入同一 tailnet 时，会**单独再出一个批准链接**，打开点批准，
批准的是**使用方那台设备**。这个链接不是路由器终端里那个，路由器那边
也不会显示。

两次都只在设备第一次加入时出现。之后路由器状态存
`/data/tailscale/state`，重启自动上线不用再授权；使用方那边
同理，加入过就不用重复批准。出口 IP 是家里宽带的、相对稳定，
不用频繁重登。

装完先**验稳**：让它稳定运行至少 10 分钟，确认路由器不重启、
内存不吃紧、出口能用，再配开机自启（下一步）。没跑稳就配
自启，万一这台机器跑着跑着就重启，配了自启会变无限重启循环。

### 4. 配开机自启（优先 persist 子命令）

验稳后跑 `/data/tailscale-start.sh persist`：自动检测可用方案
（systemd / UCI / 钩子 / cron）、推荐排第一可选，配前验稳、
开机短命启动连续 3 次自动撤销自启防重启循环，细节见下面
「其他固件的持久化分档」。`persist status` 查、`persist remove` 撤销。

手动配法保留作兜底（脚本 persist 不可用或想自己掌控时）。
不少路由器固件（实测的小米原厂固件即如此）开机还原 `/etc` 等核心目录，`/etc/rc.local`、
`/data/auto_ssh/auto_ssh.sh` 钩子靠不住（实测 auto_ssh.sh 没被执行）。
用 UCI 防火墙 include：UCI 配置存闪存不被还原，防火墙启动时执行
`/data` 脚本。SSH 整段跑：

```sh
uci set firewall.tailscale=include
uci set firewall.tailscale.type='script'
uci set firewall.tailscale.path='/data/tailscale-start.sh'
uci set firewall.tailscale.enabled='1'
uci commit firewall
```

`path` 只写路径本身，**不要**在引号里加 `&`；存放模式由脚本顶部 `MODE` 决定（默认 `data`，想每次开机下载改 `tmp`）。脚本自己后台化：
被防火墙调用（stdin 非终端）先后台重跑、父进程立即退出不阻塞启动；
SSH 手动跑前台显示链接。脚本幂等、防重复（防火墙 reload/手动撞自启
不会重复启动），开机 WAN 没拨上会等网络。

验证：`uci show firewall.tailscale`；重启路由器，正常等待启动完成，
`ps | grep tailscale` 应有进程，日志 `/tmp/tailscale-start.log`。

#### 其他固件的持久化分档（未实测，欢迎反馈）

上面是小米 AX3000T 原厂固件实测流程。先跑
`/data/tailscale-start.sh detect`（或 `detect --json`）看本机
适合哪档：它检测 UCI、systemd、启动钩子与持久目录可用空间，
直接给出档位与建议；检测只看当前环境，持久目录重启后是否
保留仍要重启验证。配自启直接跑
`/data/tailscale-start.sh persist`：可用方案可选、推荐排第一
（回车选推荐，`--method uci|systemd|hook|cron` 指定，
`--yes` 跳确认），只配一种，换方案自动摘旧的；
`persist status [--json]` 查、`persist remove` 撤销。
防重启循环两道闸：daemon 没稳定运行满 10 分钟或内存太紧
拒绝配；开机短命启动连续 3 次判定重启循环，自动撤销自启
且本次不启动——宁可出口没了，也不能让路由器无限重启。
脚本本身幂等、等网络、
自己后台化，换固件变的只是「开机谁来喊它」和「脚本与状态放哪」，
按设备情况对号入座，验证法都是重启后 `ps | grep tailscale` 有进程：

- **有 UCI**（小米原厂、OpenWrt 系）：用上面的 firewall include，
  脚本与状态放 `/data` 等持久目录。已刷 OpenWrt 的也可直接用
  官方包/LuCI 插件，不必用这套。
- **无 UCI，有持久目录 + 启动钩子**（如梅林 jffs 的
  `services-start`、部分固件的 `rc.local` 或 cron `@reboot`）：
  脚本放持久目录，在钩子里加一行脚本绝对路径；钩子文件本身
  须在持久目录里，重启不被还原才算数。
- **有 systemd**（软路由、NAS、部分新固件）：写一个 oneshot
  unit，`ExecStart` 填脚本路径，`systemctl enable` 后重启验证。
- **什么都不持久**（`/etc` 重启还原、没有持久目录）：脚本与
  状态放 U 盘等外置存储并手动启动，或每次开机手动跑一遍；
  这类设备不保证开机自启，登录状态丢了要重新授权。

没实测的档位按通用做法写，你的设备跑通了欢迎提 Issue/PR
注明型号与固件版本，补进实测名单。

#### 可选：SSH 密钥持久化（输密码也行）

装完、跑稳后再考虑。想免密公钥登录、又怕重启冲掉密钥，
可以开这个：

这类机型 `/etc` 重启常不持久
（authorized_keys、主机密钥会被冲），公钥登录可用本脚本自带的
SSH 自动恢复（可选，默认关，不装 RuiNyanRouter 也能用）：

```sh
/data/tailscale-start.sh ssh-persist status   # 查状态
/data/tailscale-start.sh ssh-persist enable   # 开启（须确认）
/data/tailscale-start.sh ssh-persist disable  # 关闭登记，备份保留
```

它把公钥与主机密钥备份到独立目录 `/data/router-ssh/`（600），
开机经 UCI include `firewall.router_ssh` 恢复。与
[RuiNyanRouter](https://github.com/KudouShinnyan/RuiNyanRouter) 的
[`tools/router-ssh/`](https://github.com/KudouShinnyan/RuiNyanRouter/tree/main/tools/router-ssh) 是同一套目录与登记：装哪个都行、重复开启
幂等不冲突，disable 摘的是同一登记（两边一起关）。
装完请重启一次确认 SSH 还能连、主机密钥指纹没变。

### 5. 日常管理（更新 / 选版 / 改名 / 持久化）

直接安装不用加任何尾巴：无参运行就是本地没有就装最新版、装好启动，
开机自启也是这一条。`install` 只在想选指定版本时才用。

```sh
/data/tailscale-start.sh                  # 直接装最新版并启动（本地没有就装）
/data/tailscale-start.sh versions         # 列可装版本，标当前/最新/锁定/本机架构
/data/tailscale-start.sh check-update     # 只查有没有新版
/data/tailscale-start.sh update           # 更新到最新版并重启
/data/tailscale-start.sh install v1.106.7 # 选版安装（首次装指定版）
/data/tailscale-start.sh update v1.106.7  # 切到指定版（旧版即降级回退，会先确认）
/data/tailscale-start.sh rename           # 改成推荐名（先预览确认）
/data/tailscale-start.sh rename default   # 改回系统默认名（不搞推荐名时显示的那个）
/data/tailscale-start.sh rename my-router # 改成自定义名
/data/tailscale-start.sh rename back      # 改回上一个名字
/data/tailscale-start.sh status           # 版本/运行状态/设备名
/data/tailscale-start.sh status --json    # 同上，JSON 输出（给界面/脚本解析）
/data/tailscale-start.sh versions --json  # 版本列表 JSON
/data/tailscale-start.sh check-update --json # 查新版 JSON（连脚本自身一起查）
/data/tailscale-start.sh self-update      # 更新脚本自身（双来源校验、保留 MODE、旧版备份 .bak）
/data/tailscale-start.sh self-update --check # 只查脚本有没有新版
/data/tailscale-start.sh stop             # 停（自启还在，重启会再起来）
/data/tailscale-start.sh restart          # 重启
```

安装和更新默认都是最新版，不带版本不弹选择。显式选版会记锁定，
开机自启和无参启动都用锁定版；`update latest` 回最新版并解除锁定
（`RELEASE_TAG` 环境变量锁定同理，优先级更高）。更新先把新版下载
校验（sha256/体积/可执行）全过了才停旧版替换，启动失败自动回滚
旧版，不会把出口弄没。降级会先确认，非终端执行加 `--yes`。

设备名：新装默认 `ruinyan-tailscale-router-xxxx`（xxxx 随机后缀，
多台不撞名），一看就知道形态；老安装升级不改名，想改用上面的
`rename`。改名只改 MagicDNS 名字，IP、登录状态、出口批准不受影响，
用了旧名的设备记得更新。脚本本身用 `self-update` 更新（`update` 更新
的是 tailscale-small 二进制，两者版本独立：脚本语义化版本如 v1.0.0，
二进制跟上游如 v1.106.7）。self-update 从 GitHub 与 Gitee 双来源拉取
并比对一致才换，保留你改过的 `MODE`，旧版备份为 `.bak`，不用重启
服务；`check-update` 会连脚本新版一起报。还没有 self-update 的老脚本
先按第 2 节重新下载覆盖一次，之后就能自更新了。

## Docker 版（NAS / 服务器 / 有 Docker 的软路由）

家里有能跑 Docker 的机器（NAS、服务器、软路由等）时，不用在路由器上
折腾 SSH，直接跑镜像当出口节点。镜像直接复用 Release 的
`tailscale-small` 二进制（构建时按架构下载并校验 sha256，不重新编译），
多架构：`linux/amd64`、`linux/arm64`、`linux/arm/v7`、`linux/386`
（mips 没有对应 Docker 平台，继续用上面的路由器流程）。
用户态网络，不需要 `--privileged` / `--cap-add=NET_ADMIN`。

一条命令起（公开镜像，免登录拉）。优先官方 GHCR：

```sh
docker run -d --name router-tailscale --restart unless-stopped \
  -v router-tailscale-data:/data \
  ghcr.io/kudoushinnyan/router-tailscale:latest
docker logs -f router-tailscale
```

GHCR 拉不动时换南京大学镜像站（非 GitHub 官方，稳定性不保证），
其余不变：

```sh
docker run -d --name router-tailscale --restart unless-stopped \
  -v router-tailscale-data:/data \
  ghcr.nju.edu.cn/kudoushinnyan/router-tailscale:latest
docker logs -f router-tailscale
```

用 compose 时同样只换 `image:` 的域名。

首次运行日志里有授权链接，打开批准这台设备加入 tailnet；
再到 Tailscale 后台 Machines 页给它 Edit exit node 批准出口节点
（和路由器版一样，设备加入与 exit node 是两次分开的批准）。
登录状态存 volume `/data`，重启/升级镜像不用重新授权。
也可以用仓库里的 `docker-compose.yml`：`docker compose up -d`。

设备名新装默认 `ruinyan-tailscale-docker-xxxx`，老安装升级镜像不改名。
想改名设一次性环境变量并重建容器：`TAILSCALE_RENAME_HOSTNAME=auto`
改推荐名，或填自定义名；生效一次后同值不再重复改，可留在 compose 里。
也可以 `TAILSCALE_HOSTNAME=名字` 直接指定（每次启动都按这个名，填 `default` 用系统默认名）。

环境变量与路由器脚本同名同义：`TAILSCALE_HOSTNAME=名字`、
`ADVERTISE_EXIT_NODE=0` 关 exit node 广播、`ACCEPT_DNS=true|false`、
`SOCKS5_ADDR` 改 SOCKS5 地址/设空关闭。SOCKS5 无认证，默认只在容器内
监听、经这台机器的 tailnet IP:1055 使用，**不要** `-p 1055:1055`
发布到公网或不可信局域网。可选 `TS_AUTHKEY=tskey-...` 免交互授权
（自己保管，不要写进公开仓库/compose 提交出去）。

子网路由注意：默认桥接网络下容器到不了家里局域网，
`ADVERTISE_ROUTES=192.168.1.0/24` 广播了也转发不过去；
要用子网路由加 `--network host`（compose 里 `network_mode: host`），
但 host 网络下 SOCKS5 会直接绑宿主机 1055 且无认证，
不需要就同时设 `SOCKS5_ADDR=` 关闭，或绑到可信地址。
只当 exit node / SOCKS 出口用桥接网络就够，别开 host。

升级默认最新版：`docker pull ghcr.io/kudoushinnyan/router-tailscale:latest`
后重建容器（volume 保留，登录状态和设备名不丢）；想选版/锁版用版本
tag，如 `ghcr.io/kudoushinnyan/router-tailscale:v1.106.7`，可用版本在
仓库右侧栏 Packages 页看。卸载：删容器即可，volume 默认保留，
连登录状态一起删再删 volume。
镜像由 GitHub Actions 在 Docker 相关文件变更、每天巡检到 Release
新版时自动构建推送 GHCR。

镜像与 compose 示例都带自有标签 `ruinyan.managed=true`：
[RuiNyanRouter](https://github.com/KudouShinnyan/RuiNyanRouter)
（路由器轻量工具全家桶）的 Tailscale 卡片靠这个标签认同机
Docker 版——认标签不认名字，显示「Docker 版已安装」不另装
原生版，更新拉镜像重建保留登录卷、卸载默认保留卷。自己
`docker run` 起的容器也建议带上 `--label ruinyan.managed=true`，
没标签的同镜像容器卡片只报告、不接管。

## 使用方（国外机器）

使用方机器第一次加入同一 tailnet 时单独出批准链接给主人点
（见第 3 节第二次授权，和路由器那个链接不同）。加入后两条路：

- **全机走出口节点**：`tailscale up --exit-node=<路由器设备名>`
  或客户端/后台选，整台机器流量经家里宽带。exit node 广播后需在
  后台 [Machines 页](https://login.tailscale.com/admin/machines)
  路由器设备 `...` → **Edit exit node** 批准
  （Exit Node 橙色徽章=待批准），与子网路由分开批准、互不替代：
  只批 exit node 访问不了家里子网设备，只批子网路由也不能全机走出口。
- **只让特定程序走**：脚本在路由器上开了 SOCKS5
  （tailnet IP:1055），程序连这个 SOCKS 就经家里宽带出去，
  不必全机绕。微信协议端不认代理环境变量，本地模式具体怎么
  把它塞进 SOCKS（`LD_PRELOAD` preload）见
  [RuiNyanBot 的 wechat-exit 说明](https://github.com/KudouShinnyan/RuiNyanBot/blob/main/tools/wechat-exit/README.md)
  「本地模式怎么连路由器 SOCKS」。

## 连接家里子网设备（完整流程）

路由器当出口之外，还能让 tailnet 设备访问家里局域网设备
（电脑、WSL、NAS 等）和路由器本身，不用给每台装 Tailscale。
SSH、网页后台、文件共享等局域网里能用的服务，外地按同样的
局域网 IP 访问。userspace 模式也支持子网路由，不用换完整版。

### 1. 广播子网路由并后台批准

两步缺一不可，只广播不批准访问不了：

1. 路由器广播局域网段（换成自家网段）：脚本带
   `ADVERTISE_ROUTES=192.168.1.0/24`，或已运行的守护进程直接
   `tailscale --socket=/tmp/tailscaled.sock set --advertise-routes=192.168.1.0/24`。
2. 后台批准：Tailscale 管理后台
   [Machines 页](https://login.tailscale.com/admin/machines) 找到路由器设备，
   点右侧 `...` → **Edit subnet routes**，勾选刚广播的网段
   （如 `192.168.1.0/24`）→ **Save**。设备名下 Subnets 橙色徽章
   就是待批准，批准后消失。
   （exit node 与子网路由分开批准，见「使用方」一节。）
3. 客户端接受路由：安卓/iOS Tailscale App 默认接受；
   Linux 客户端需 `tailscale up --accept-routes`。

### 2. 目标设备准备 SSH 登录（密码或公钥，按需求选）

目标机开 SSH 服务即可，登录方式二选一，不必都配：

- **密码登录**：自己的设备、自己手动连，直接用目标机账号密码就行，
  不用加公钥。前提是 sshd 允许密码登录
  （`PasswordAuthentication yes`，`sudo sshd -T | grep -i passwordauthentication`
  可查）；密码别太弱，且只经 tailnet/子网路由连、不要把 SSH 端口
  暴露到公网。
- **公钥登录（可选）**：适合智能体/脚本免密自动连、频繁连接，
  或不想每次输密码时用。把连接方公钥加进目标用户
  `~/.ssh/authorized_keys`，撤销时删掉那一行即可，不用改密码。

加公钥时**不要带 sudo**（sudo 建的 `.ssh` 是 root 所有，普通用户写不进、
sshd StrictModes 也拒绝）。属主与权限：家目录/`.ssh`/`authorized_keys`
都归登录用户，权限不宽于 755/700/600；已踩坑修法
`sudo chown -R "$USER:$USER" ~/.ssh && chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys`。

钥匙类型看对面 SSH 实现：局域网电脑/WSL 一般 OpenSSH，ed25519 正常；
老路由器 dropbear 只认 RSA（ed25519 加了也被拒、主机钥匙只有
`ssh-rsa`），连接带
`-o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa`，
钥匙用 RSA2048（更长粘贴易被终端截断，加后核对行完整性）。
分不清先 `ssh -v` 看 `remote software version`。

### 3. 连接与验证

- **直连（推荐）**：连接方装 Tailscale 并连上后，
  SSH 客户端直接填局域网 IP:端口，跟在家连本地设备一样。
  验证法：手机关 WiFi 用流量，Tailscale App 连接（显示 VPN 图标）后
  SSH 局域网 IP，能连就是子网路由通了（在家连通不算数，
  本来就在同一局域网）。
- **经 SOCKS 代理**：连接方不能改路由时，经路由器
  SOCKS5（tailnet IP:1055）转发。SOCKS 是路由器代拨，
  不走子网路由、**不需要后台批准**，但每台连接方都要配代理，
  不如直连省事。ProxyCommand 代理脚本目标 host/port 必须走参数、
  不要写死（写死 `127.0.0.1:22` 会连到路由器自己的 dropbear，
  症状是 `ssh -v` 显示 dropbear、公钥一直被拒；先确认连的是谁，
  再查钥匙权限）。

### 4. 访问路由器本身与其它服务

- **路由器 SSH**：精简版裁掉了 Tailscale 自带的 SSH
  （`tailscale ssh` 用不了），连的是路由器自己的 dropbear/OpenSSH，
  账号密码/公钥与局域网里连时一样。子网路由批准后可直接
  `ssh root@192.168.1.1`（换成自家路由器局域网 IP）；
  服务监听全部地址时也能用路由器 tailnet IP
  `ssh root@<路由器 tailnet IP>`，或 MagicDNS 设备名。
  只绑局域网地址的服务用局域网 IP 那条路。
- **路由器管理页**：浏览器打开 `http://192.168.1.1`
  （或 tailnet IP）就是固件后台，和在家打开一样；
  装了 [RuiNyanRouter](https://github.com/KudouShinnyan/RuiNyanRouter)
  的打开它监听的地址端口（如 `http://<路由器 tailnet IP>:18080`）。
- **SSH 跳板**：目标设备 SSH 不想直接暴露给 tailnet 时，
  经路由器跳一层：`ssh -J root@192.168.1.1 <用户>@<目标局域网 IP>`，
  传文件同理 `scp -J root@192.168.1.1 <文件> <用户>@<目标局域网 IP>:<路径>`
  （WinSCP 选 SCP，dropbear 无 sftp-server）。
- **其它局域网服务**：NAS 网页后台、SMB/NFS 文件共享、
  远程桌面/VNC、打印机等，子网路由批准后都按局域网 IP
  直接访问，目标设备防火墙放行对应端口即可；
  广播/组播发现（如自动搜打印机、投屏）过不了子网路由，
  手动填 IP 连。
- 访问范围由 Tailscale 后台批准的子网和 ACL 决定，
  SSH 端口只经 tailnet 连，不要映射到公网。

### 5. 端口转发场景（WSL 等）

WSL 的 IP 在 NAT 后，局域网连不到时在 Windows 做端口转发
（如外部 2222 转到 WSL 的 22）：
`netsh interface portproxy show all` 先确认转发目标，
连接方连电脑局域网 IP:2222 即可，用 WSL 账号密码登录，
或按上一步把公钥加在 WSL 用户家目录免密连。
连不上分清是子网路由没批准、转发没配，还是目标服务没开/防火墙拦。

## 卸载

默认保留登录状态/配置（重装免重新授权）：

```sh
sh /data/tailscale-start.sh uninstall
# 等同 uninstall --keep-config：停服务、撤销自启、删二进制与脚本
```

卸干净连登录状态/配置一起删（须二次确认）：

```sh
sh /data/tailscale-start.sh uninstall --with-state --confirm-delete-state
```

`/tmp` 里文件重启自动消失。

## 说明

`tailscale-small` 由官方 Tailscale 源码（BSD-3-Clause）裁剪编译，
上游：[tailscale/tailscale](https://github.com/tailscale/tailscale)。本仓库脚本与文档供自用参考。

## 多架构与功能开关

Release 提供 `tailscale-small-arm64`、`tailscale-small-armv7`、
`tailscale-small-x86_64`、`tailscale-small-x86`（32 位，i386/i686 老工控机软路由）、
`tailscale-small-mips`（小端 softfloat）五包，
各附 `.sha256`，另有 `checksums.txt` 汇总。`tailscale-start.sh` 启动时检测 `uname -m`、libc
与字节序，日志明说选哪个包，校验 sha256 与 `--version`，新包跑不起来
自动回滚旧包；不支持的架构直接报错不硬装，arm64 不悄悄降级 32 位包。

功能开关（环境变量，默认安静）：

- `ADVERTISE_ROUTES=192.168.1.0/24`：子网路由广播，默认关。填局域网段
  后到 Tailscale 后台批准路由，tailnet 设备可访问家里 DHCP 设备。
- `ADVERTISE_EXIT_NODE=0`：关 exit node 广播（默认开）。
- `ACCEPT_DNS=true|false`：MagicDNS 接受开关，默认跟随账号设置。
- `TAILSCALE_HOSTNAME=名字`：设备显示名。
- `SOCKS5_ADDR`：SOCKS5 地址，设空关闭（默认 `0.0.0.0:1055`）。

Actions 每日查官方新版自动多架构编译发 Release。Docker 镜像
`ghcr.io/kudoushinnyan/router-tailscale`（amd64/arm64/arm-v7/386，
复用 Release 二进制）由 Actions 随 Docker 文件变更与每日巡检自动推 GHCR，
用法见「Docker 版」一节。

## 故障排查（实测踩坑）

### busybox wget 不支持 https

路由器 busybox `wget` 拉 https 会报 `not an http or ftp url`，
不是网络不通。下载脚本/二进制用路由器自带 `curl -L -o`（见流程
第 2 节）。同理 busybox 可能没有 `sha256sum`，校验改用
`openssl dgst -sha256 <文件>`，和 Release 附带 `.sha256` 对比。


## Windows / macOS 精简版（Bot 机器用）

Release 附带 Windows（amd64/arm64/i386/arm，`.exe`）与 macOS
（amd64/arm64）精简版，资产名 `tailscale-small-windows-<架构>.exe`、
`tailscale-small-darwin-<架构>`（无版本号，版本号在 Release 标题/Tag），
各带 `.sha256`。给跑 RuiNyanBot 的电脑用：放 Bot 目录，
userspace-networking + socks5 运行，不装服务、不用管理员/UAC：

```powershell
.\tailscale-small-windows-amd64.exe --tun=userspace-networking --socks5-server=127.0.0.1:1055 --state=data\tailscale-state\tailscaled.state
```

macOS 同理换 `tailscale-small-darwin-arm64`（先 `chmod +x`）。
同一文件按文件名切换命令/守护进程（复制或软链接成 `tailscale` 是命令）。
无 TUN 限制：本机其他程序不能直连 tailnet，只有走 socks5 代理的
程序能通（如 Bot 的 SSH 经 socks5 连路由器）；exit node/子网路由
这类 TUN 功能用不了。RuiNyanBot 菜单 `/路由器 Tailscale启动`
会按系统自动拉对应版、校验 sha256、启动并给登录链接。
