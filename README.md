# NanoPi R3S · MT7612U 双卡（STA + AP）方案

**一块 NanoPi R3S，两张 MT7612U USB 无线网卡，经 USB3 hub 接入：一张连校园网（STA），一张开热点（AP），同时跑 sing-box 分流。**

实测稳定：连续运行 **83 分钟零错误**（`mcu_wait_resp` 与 `usb reset` 计数全程为 0）。

```
STA  wwan0    172.16.190.124   3-1.3 卡   MAC 24:69:8e:14:a9:a7
AP   wlan_ap  192.168.1.1      3-1.1 卡   MAC 90:de:80:4e:33:f8   ch149 / VHT80
出口 <SERVER_IP>（VLESS+Reality）
```

---

## 这个仓库解决什么问题

MT7612U 在 USB3（SuperSpeed）下直接跑 OpenWrt，会遇到一连串看起来像"硬件坏了"的现象：

| 现象 | 真正的根因 |
|---|---|
| 驱动加载后 34 秒必挂，`mcu_wait_resp -108`，无限重枚举 | A-MSDU 聚合出的 TX 帧超过 3072 字节，bulk OUT 通道 wedge |
| `iw scan` 后射频卡死 10 秒，`-71` | `mt76x2u_mac_stop` 等 RxQ 排空等满 200×50ms，而某寄存器永不归零 |
| 接口 `ip link up` 后 1 秒消失，再 `interface add` 返回 `-2/-19/-23` | 射频校准（`MCU_CAL_TX_LOFT` 等）命令 300ms 无响应 → 端点 STALL → USB 核心 reset 设备 |
| 单卡 AP+STA 时客户端 `auth_no_ack`（status 1026） | 硬件 RX 过滤器只收"目的地址 == MT_MAC_ADDR"的帧，AP BSSID 的帧在硬件层被丢 |
| 重启板子救不回卡 | hub 有外接供电，断板子电 ≠ 断卡电 |

**这些全部能在驱动/软件层解决**，只有最后一条需要物理断电或换一条走 USB2 的路径。

---

## 目录结构

```
01-driver-patches/     驱动补丁（git diff 格式，按现象分类）
  ├── 920-mt76x2u-bound-rxq-wait.patch        RxQ 等待从 200 收窄到 20（修 scan 卡死）
  ├── 921-mt76x2u-rf-cal-module-param.patch   射频校准开关（默认关；坏卡才开）
  ├── 922-mt76-2vif-apsta.patch               单卡 AP+STA 的 RX 过滤 + MAC 处理
  ├── 924-mt76x2u-ss-amsdu-limit.patch        SuperSpeed 下限制 A-MSDU 到 3039 字节
  └── debug/
      └── 923-mt76x2u-mcu-trace.patch         只在排查时用：打印每条 MCU 命令与返回值

02-prebuilt/           已编译好的 6 个 .ko（开箱即用，无需自己编译）
  └── k6.12.112-rockchip-armv8/
      ├── *.ko + SHA256SUMS

03-board-scripts/      板上运行的东西
  ├── dual-card.sh            总控（up/sta/ap/tproxy/sbin/watch/recover/probe/status/down）
  ├── init.d/dual-card        procd 开机自启
  ├── hostapd-dual.conf       AP 配置
  ├── sing-box/config.json    代理配置（密钥已替换为占位符）
  └── sysctl/99-wifi-tune.conf   TCP 缓冲/拥塞参数

04-host-tools/         电脑侧工具（编译 / 部署 / 验证）
  ├── build-driver.sh         在 WSL 里用 OpenWrt 构建树编 mt76
  ├── deploy-modules.py       推到板子并重载驱动
  └── verify-modules.py       检查补丁是否真的编进去了

05-docs/
  ├── DIAGNOSIS-TXLOFT.md     从 "-71" 一路定位到 TX_LOFT 的完整取证过程
  ├── TROUBLESHOOTING.md      故障对照表（现象 → 判据 → 处置）
  └── STATE.md                当前实测数据与验证记录
```

**为什么这样分**：驱动补丁和板上脚本是两类完全不同的东西——补丁要在电脑上编译、脚本要在板子上跑；混在一起会让第一次来的人搞不清"我该先动哪个"。预编译模块单独放，是为了让不想编译的人能直接用。

---

## 快速开始

### 第 0 步（必须先做）：替换所有占位符

**仓库里的配置是脱敏过的，直接用会连不上。**

| 文件 | 占位符 | 填什么 |
|---|---|---|
| `03-board-scripts/hostapd-dual.conf` | `<WIFI_PASSWORD>` | 你的热点密码（8 位以上） |
| 同上 | `ssid=` 后面的中文 | 你的热点名（默认已是 `我言秋日胜春朝`） |
| `03-board-scripts/sing-box/config.json` | `<SERVER_IP>` | VPS 地址 |
| 同上 | `<VLESS_UUID>` | VLESS UUID |
| 同上 | `<REALITY_PUBLIC_KEY>` | Reality public key |
| 同上 | `<REALITY_SHORT_ID>` | Reality short id |
| 同上 | `<HY2_PASSWORD>` | hysteria2 密码（不用这个出站就整段删掉） |
| `03-board-scripts/dual-card.sh` | `HOTSPOT_PASS` | 与 hostapd 里一致 |

一条命令检查还有没有漏：

```sh
grep -rn '<[A-Z_]*>' 03-board-scripts/ || echo "全部替换完成"
```

> ⚠️ 注意 `dual-card.sh` 每次 `up` 都会**按常量重写** `/etc/hostapd-dual.conf`。
> 所以密码要改在**脚本常量**里（`HOTSPOT_PASS`），只改 conf 文件会被覆盖。

### A. 只想用（不编译）

板子上（假设 LAN 可达 `192.168.1.1`）：

```sh
# 1. 停掉会抢射频的服务（关键，否则接口会被反复拆掉）
/etc/init.d/wpad stop && /etc/init.d/wpad disable
/etc/init.d/nanopi disable 2>/dev/null

# 2. 清空 uci 里的无线配置（radio3~radio6 的 path 直指两张卡，必须删）
cp /etc/config/wireless /etc/config/wireless.bak
printf 'config wifi-device radio0\n\toption disabled 1\n' > /etc/config/wireless

# 3. 放模块（先备份原来的）
mkdir -p /root/ko-backup && cp /lib/modules/$(uname -r)/mt76*.ko /root/ko-backup/
cp 02-prebuilt/k6.12.112-rockchip-armv8/*.ko /lib/modules/$(uname -r)/

# 4. 放脚本
cp 03-board-scripts/dual-card.sh /etc/ && chmod +x /etc/dual-card.sh
cp 03-board-scripts/init.d/dual-card /etc/init.d/ && chmod +x /etc/init.d/dual-card
cp 03-board-scripts/hostapd-dual.conf /etc/
/etc/init.d/dual-card enable

# 5. 起
/etc/dual-card.sh up
```

### B. 自己编译

见 `04-host-tools/build-driver.sh`，需要一份 OpenWrt 构建树（同版本内核）：
完整的 6.12.112 rockchip aarch64 内核已经编过，mt76 包增量编译约 90 秒。

---

## 关键设计说明

### 角色分配不能反

| 卡 | 角色 | 原因 |
|---|---|---|
| `3-1.3`（带 CD-ROM autorun 那张） | **STA** | 做 AP 会在 `START_AP` 后 0.4 秒崩 MCU；做 STA 时**绝不 scan**，只用 `iw connect <SSID> <freq> <BSSID>` 直连 |
| `3-1.1` | **AP** | 这张卡一直稳定，scan/connect/AP 全通 |

**怎么区分哪张是哪张**：`readlink -f /sys/class/ieee80211/phy*/device` 里带 `3-1.3` / `3-1.1`。不要按 phy 编号认，编号每次重启都会变。

### AP 只能用 2.4G 或 5G 非相邻信道

同板两张卡天线只隔几厘米。AP 打 5G 且与 STA 频率接近时，AP 的发射会把 STA 的接收前端打饱和（`beacon loss` 增长、`tx retries` 每秒 +30）。

本仓库默认 AP = `ch149 / VHT80`，STA 在 `ch44(5220)`，相隔 525MHz，实测可用。如果遇到互扰，把 AP 降到 2.4G `ch6`（`dual-card.sh` 里改 `AP_CHANNEL=6` / `AP_HWMODE=g` 并去掉 VHT 相关行）。

### 开机必须做一次 xhci 复位

`dual-card.sh up` 开头会无条件执行：

```sh
for x in $(ls /sys/bus/platform/drivers/xhci-hcd/ | grep '^xhci-hcd\.[0-9]*\.auto$'); do
    echo "$x" > /sys/bus/platform/drivers/xhci-hcd/unbind
done
sleep 8
for x in $XHCI; do echo "$x" > /sys/bus/platform/drivers/xhci-hcd/bind; done
sleep 12
```

这是唯一能把"崩过、进入持续不可用态"的卡拉回来的软件手段。`authorized 0/1`、单设备 `unbind/bind`、`USBDEVFS_RESET` 全部无效。

**注意**：脚本里必须先保存控制器名列表再做 unbind——unbind 后设备目录会消失，第二次 `ls` 拿到空列表，bind 就不会执行，USB 会全部消失（需要重启才能恢复）。

---

## 已验证 / 未验证

**已验证**（见 `05-docs/STATE.md`）：
- 双卡同时在线，连续 **83 分钟**零 `mcu_wait_resp` / 零 `reset`
- 重启后自动恢复（`skip_rf_cal` 设置 → xhci 复位 → AP → STA → tproxy → sing-box），全程约 60 秒
- STA 关联 + DHCP（172.16.190.124）+ ping 18-21ms + DNS + Reality 出口（`<SERVER_IP>`）
- AP 桥接到 `br-lan`，`dnsmasq` 正常下发
- 四个 patch 在纯净源码树上 `git apply --check` + 组合应用全部通过
- 预编译模块 `this_module=640`、四个补丁特征全部命中（`verify-modules.py` GATE PASS）

**未验证（诚实列出）**：
- **手机实际连 AP 后能否上网** —— 需要真机。链路要素齐备（`br-lan` 含 `wlan_ap`、
  wan 域含 `wwan0`、`masq=1`、`dnsmasq` 在跑），但没有客户端实测过。
- **921 跳过的校准对发射频谱的实际影响** —— 没有仪器量化。日常使用（关联/收发/IP/DNS/代理）
  实测正常，但 TX LO 泄漏与 IQ 不平衡确实没校准。
- **网速「调优」是否真的有效** —— 测到的 71 Mbps（8 并发）/ 22 Mbps（单连接）是**调优前**的数据；
  调优后复测被 Cloudflare 限流，拿不到有效对比数字。Sysctl 配置见
  `03-board-scripts/sysctl/99-wifi-tune.conf`，改动本身无害，但**别指望它突破校园网出口上限**。


## 脱机可用（拔掉上游也能用）

**板子脱离上游网络（校园网认证失败 / 没插上游 / 上游断开）时，本地功能不受影响：**

| 功能 | 脱机时 | 依赖 |
|---|---|---|
| **AP 热点广播** | ✅ 正常 | 只需 3-1.1 卡（AP） |
| **AP 客户端拿 IP** | ✅ 正常 | dnsmasq DHCP（br-lan，`192.168.1.100-249`） |
| **本地 Web 控制台** | ✅ `http://192.168.1.1/` | uhttpd（80/443） |
| **SSH** | ✅ 22 端口 | dropbear |
| **本地域名解析** | ✅ `OpenWrt.lan` → 192.168.1.1 | dnsmasq 静态 |
| **局域网互访** | ✅ 不进 tproxy | nft 规则里 `192.168.0.0/16` 已 return |
| 外网访问 | ❌ 正常（没上游） | 必须有上游 |

### 前置条件：`uhttpd` 必须启用

```sh
/etc/init.d/uhttpd enable
/etc/init.d/uhttpd start
```

**默认是 disabled 的**，不启用就只能 SSH 不能开网页。

### 关键修复：USB 路径不能硬编码 `3-1.x`

**这是"脱机就没网"最隐蔽的原因。** MT7612U 卡掉线重枚举后，可能落到 **USB2 半区（`2-1.1` / `2-1.3`）**而不再是 USB3 半区（`3-1.x`）。原脚本硬编码 `phy_by_substr '3-1.1'`：

```sh
PHY=$(phy_by_substr '3-1.1')     # 卡在 2-1.1 时就返回空
[ -z "$PHY" ] && PHY=$(phy_by_substr '3-1.3')
[ -z "$PHY" ] && { log "ap: no phy found"; return 1; }   # ← AP 建不起来
```

**后果**：AP 和 STA 都建不起来，只剩 LAN，完全没网。

**修法**：用 `-1.1` / `-1.3`（同时匹配 `2-1.x` 和 `3-1.x`）：

```sh
P13=$(phy_by_substr '-1.3')
P11=$(phy_by_substr '-1.1')
PHY=$(phy_by_substr '-1.1')
```

**验证**：卡在 `2-1.x` 时跑 `up` 也能正常起双卡（已实测）。

### 脱机时的 DNS 行为

- **本地名**（`OpenWrt.lan` 等）由 dnsmasq 直接答，**不依赖上游**
- **外域名**走 `dnsmasq → 127.0.0.1:5353 (sing-box) → 223.5.5.5`，脱机时全失败（正常）
- 如果想让某个自定义域名（比如本地控制台）**永远可解析**，加 dnsmasq 静态条目：

```sh
uci add_list dhcp.@dnsmasq[0].address='/你的域名/192.168.1.1'
uci commit dhcp
/etc/init.d/dnsmasq restart
```

`/etc/config/dhcp` 里已经预置了 16 个 captive-portal 检测域名指向 `192.168.1.1`
（`connectivitycheck.gstatic.com` 等），这样手机连上 AP 时**不会显示"无互联网"警告**。


## 开机自启动（断电重启后无人值守恢复）

**已验证：连续 3 次重启，每次 60-75 秒内双卡就绪、代理可用。**

### 启动链

```
/etc/rc.d/S99dual-card  (软链 -> /etc/init.d/dual-card)
        ↓
    /etc/dual-card.sh up  >>  /var/log/dual-card.log 2>&1 &
        ↓
   xhci_recover（unbind/bind USB 控制器，20 秒）
        ↓
   setup_ap（建 wlan_ap + hostapd）
        ↓
   setup_sta（建 wwan0 + iw connect + DHCP）
        ↓
   tproxy + sing-box
        ↓
   watch_loop（每 20 秒巡检，异常自动重建）
```

### 实测时间线（`reboot` 后）

| 时间 | 状态 |
|---|---|
| 0-28 秒 | USB 卡尚未枚举，双卡 MISSING |
| ~49 秒 | `wlan_ap=up`（hostapd 已起） |
| ~60-75 秒 | `wwan0=up` + IP `172.16.190.124` + 默认路由 |
| 之后 | `watch_loop` 每 20 秒巡检，异常自动重建 |

### 关键修复：USB 路径不能硬编码 `3-1.x`

**这是"重启后起不来"的直接原因。** MT7612U 卡可能枚举在 **USB2 半区（`2-1.1` / `2-1.3`）**，
而脚本原来硬写 `phy_by_substr '3-1.1'`，找不到就 `ap: no phy found` → 双卡全建不起来。

**修法**：用 `-1.1` / `-1.3`（同时匹配 `2-1.x` 和 `3-1.x`）：

```sh
P13=$(phy_by_substr '-1.3')
P11=$(phy_by_substr '-1.1')
PHY=$(phy_by_substr '-1.1')
[ -z "${PHY:-}" ] && PHY=$(phy_by_substr '-1.3')
```

### 断电重启（换电源）与软重启的区别

| 场景 | USB 卡是否复位 | 应对 |
|---|---|---|
| `reboot`（软重启） | 板子重启，hub 独立供电时**卡不断电** | `up` 里的 `xhci_recover` 会强制重新枚举，已实测有效 |
| 拔电源/换电源（硬断电） | 板子断电，**hub 独立供电时卡仍有电** | 同上，`xhci_recover` 处理 |
| 拔 hub 外接电源 | 卡真正断电复位 | 最彻底，但需要人工 |

**注意**：如果 hub 是独立供电的，**断板子电源不会让网卡复位**。
卡若停在坏状态（`0e8d:2870`），需要拔 hub 电源 10 秒才能救回来。
但 `xhci_recover` 的 unbind/bind 在软件层已经能让正常状态的卡重新枚举，实测够用。

### 验证自启动

```sh
# 重启后等 90 秒，然后检查
ssh root@192.168.1.1 '
  cat /sys/class/net/wwan0/operstate
  cat /sys/class/net/wlan_ap/operstate
  ip -4 addr show wwan0 | grep inet
  ip route | grep ^default
  tail -20 /var/log/dual-card.log
'
```

正常应看到：两个 `up`、`inet 172.16.190.124`、`default via 172.16.255.254`、
日志时间戳是本次启动的。

## 网速实测（供参考，标明口径）

| 场景 | 结果 |
|---|---|
| 8 并发经代理（Cloudflare） | **71 Mbps** ← 接近校园网 70 Mbps 出口上限 |
| 4 并发经代理 | 51 Mbps |
| 单连接经代理 | 22 Mbps ← 受 RTT(20ms) × 窗口限制 |
| 4 并发直连国内镜像 | 33 Mbps ← 镜像站自身限速 |
| 无线侧 | `tx retries` 20 秒只涨 1、信号 -50 dBm → 射频健康 |
| CPU / 内存 | load 0.12、空闲 773 MB → 不是瓶颈 |

**结论**：瓶颈在校园网出口（70 Mbps 量级）与单连接 BDP，不在无线链路、不在板子 CPU。
内核没有 `tcp_bbr` 模块（`modprobe` 失败，只有 reno/cubic），所以无法用 BBR 改善单连接。

---

## 许可

补丁部分跟随 `openwrt/mt76`（BSD-3-Clause-Clear）。脚本部分随你取用。
