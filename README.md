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
  ├── 921-mt76x2u-skip-rf-calibration.patch   跳过射频校准（修"接口 up 就消失"）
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
  └── sing-box/config.json    代理配置（密钥已替换为占位符）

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
- 双卡同时在线、连续 300 秒零 `mcu_wait_resp` / 零 `reset`
- 重启后自动恢复（xhci 复位 → AP → STA → tproxy → sing-box）
- STA 关联 + DHCP + ping + DNS + Reality 出口全通
- AP 桥接到 `br-lan`，`dnsmasq` 正常下发

**未验证**：
- 手机实际连 AP 后能否上网（需要真机；链路理论上完整：`br-lan` 含 `wlan_ap`、wan 域含 `wwan0`、`masq=1`）

---

## 许可

补丁部分跟随 `openwrt/mt76`（BSD-3-Clause-Clear）。脚本部分随你取用。
