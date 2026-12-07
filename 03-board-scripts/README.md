# 板上脚本与配置

这些是**在 NanoPi R3S 上运行**的东西，不是电脑侧工具。

```
dual-card.sh            总控脚本（唯一的操作入口）
init.d/dual-card        procd 开机自启
hostapd-dual.conf       AP 配置
sing-box/config.json    代理配置（密钥已替换为占位符，用前必须填）
```

---

## dual-card.sh

单一入口，子命令：

| 命令 | 作用 |
|---|---|
| `up` | **完整启动**：停 wpad → xhci 复位 → AP → STA → tproxy → sing-box → 起看护 |
| `sta` | 只重建 STA（带 fallback：3-1.3 失败就用 3-1.1） |
| `ap` | 只重建 AP（同 phy 已被 STA 占用时自动跳过） |
| `tproxy` | 只重建 tproxy 规则（`ip rule` + `nft`） |
| `sbin` | 只（重）启 sing-box |
| `watch` | 起看护循环（幂等，已在跑就退出） |
| `watch_loop` | 看护循环本体（由 watch 或 up 拉起） |
| `recover` | **只做 xhci 软复位**（USB 全部重新枚举，约 20 秒） |
| `probe` | 探测某张卡能不能建接口（默认 3-1.3） |
| `status` | 打印当前状态（phy / 接口 / IP / tproxy / sing-box / 错误计数） |
| `down` | 全停 |

### 几个必须理解的实现细节

**1. `up` 开头无条件做 xhci 复位**

```sh
XHCI=$(ls /sys/bus/platform/drivers/xhci-hcd/ | grep -E '^xhci-hcd\.[0-9]+\.auto$' | tr '\n' ' ')
for x in $XHCI; do echo "$x" > /sys/bus/platform/drivers/xhci-hcd/unbind; done
sleep 8
for x in $XHCI; do echo "$x" > /sys/bus/platform/drivers/xhci-hcd/bind; done
sleep 12
```

- 这是唯一能把"崩过、进入持续不可用态"的卡拉回来的软件手段
- **必须先存进变量**：unbind 之后 `/sys/bus/platform/drivers/xhci-hcd/` 里的设备目录会消失，
  第二次 `ls` 拿到空列表，bind 就不会执行，USB 会全部消失（只能重启恢复）
- 代价：所有 USB 设备重新枚举约 20 秒，所以 AP 必须在它之后建

**2. STA 绝不 scan**

`iw scan` 会走 off-channel 路径触发 `mt76x2u_mac_stop`，在这张卡上是崩溃触发器。
只允许：

```sh
iw dev wwan0 connect "$STA_SSID" "$STA_FREQ" "$STA_BSSID"
```

三个参数都写死（SSID / 频率 / BSSID），不扫描、不漫游。

**3. 角色不能反**

```sh
STA 卡 = 3-1.3   （带 CD-ROM autorun 那张）
AP  卡 = 3-1.1
```

按 USB 路径认（`readlink -f /sys/class/ieee80211/phy*/device` 里带 `3-1.3` / `3-1.1`），
**不要按 phy 编号认**——编号每次重启都变。

**4. 看护是幂等的，失败会退避**

- 接口存在且已连接 → 什么都不做
- 接口缺失 → 走一次完整 `up`（含 xhci 复位），最多 2 次
- 还不行 → 退避到 300 秒一轮
- AP 重建前检查"同 phy 是否已被 STA 占用"，占用就跳过（否则会拖累 STA）

**不要写成"每隔 N 秒 del + add 接口"**——那正是把驱动推进自杀循环的原因。

**5. MAC 要每次都比对**

`ip link set` 只在接口刚创建时设 MAC 是不够的。如果接口已存在（比如手工建的），
就会带着驱动默认 MAC 上线，校园网认不出 → 走 portal → 全盘失败。

脚本里是每轮无条件比对 `CURMAC != STA_MAC` 就 down→改→up。

---

**6. `up` 开头要写 `skip_rf_cal` 参数**

```sh
if [ -w /sys/module/mt76x2u/parameters/skip_rf_cal ]; then
    echo 1 > /sys/module/mt76x2u/parameters/skip_rf_cal 2>/dev/null
    log "module: skip_rf_cal=$(cat /sys/module/mt76x2u/parameters/skip_rf_cal)"
fi
```

**为什么不用 modprobe 参数**：OpenWrt 的 `modprobe` 是 `/sbin/kmodloader`，
`modprobe mt76x2u skip_rf_cal=1` 实测无效，`/etc/modprobe.d/*.conf` 的 `options` 行也无效，
`/etc/modules.d/*.conf` 里写 `mt76x2u skip_rf_cal=1` 同样无效（重载后读回来仍是 `N`）。
**只有加载后写 sysfs 有效** —— 因为校准是在「接口 up」时才跑，不是模块加载时。

**好卡要删掉这一段**，让它走完整校准。

---

## sysctl/99-wifi-tune.conf

TCP 缓冲与拥塞参数，放 `/etc/sysctl.d/`。

```sh
cp sysctl/99-wifi-tune.conf /etc/sysctl.d/
sysctl -p /etc/sysctl.d/99-wifi-tune.conf
```

改的是：`rmem_max/wmem_max` 208KB→8MB、`tcp_rmem/wmem` 上限 8MB、
`tcp_slow_start_after_idle=0`、`tcp_mtu_probing=1`、`netdev_max_backlog=4096`、
`tcp_notsent_lowat=131072`、`tcp_fastopen=3`。

**别指望它突破上限**：实测 8 并发 71 Mbps 已接近校园网出口（70 Mbps 量级），
单连接 22 Mbps 受 RTT(20ms)×窗口限制。内核没有 `tcp_bbr`（`modprobe` 失败，只有 reno/cubic），
所以单连接没法用 BBR 改善。这些参数**调优后的效果未经验证**（复测被 Cloudflare 限流）。

---

## 配置里的占位符

`hostapd-dual.conf` 与 `sing-box/config.json` 是**脱敏过的**，直接 deploy 会不可用：

```sh
grep -rn '<[A-Z_]*>' . || echo "全部替换完成"
```

要替换的：`<WIFI_PASSWORD>` / `<SERVER_IP>` / `<VLESS_UUID>` / `<REALITY_PUBLIC_KEY>` /
`<REALITY_SHORT_ID>` / `<HY2_PASSWORD>`。

⚠️ `hostapd-dual.conf` 每次 `up` 都会被 `dual-card.sh` 按常量重写，
**所以密码要改脚本里的 `HOTSPOT_PASS`**，改 conf 文件会被覆盖。

---

## apply-wifi-fix.sh（**装完必须先跑这个**）

```sh
sh apply-wifi-fix.sh          # 应用修复
sh apply-wifi-fix.sh verify   # 验证
```

它做四件事，都是幂等的（可重复执行）：

1. **把 `/etc/hotplug.d/ieee80211/10-wifi-detect` 移出目录** —— 那个脚本内容是
   `[ "$ACTION" = "add" ] && { /sbin/wifi config; ubus call network.wireless retry; }`，
   每次 USB 网卡枚举都会让 `/sbin/wifi config` **重新生成** `/etc/config/wireless` 的 radioX，
   netifd 配失败后 60 秒 `Tearing down phyX` 把手工建的 `wlan_ap` 拆掉。
   **注意 hotplug-call 会 source 目录内所有文件，改名成 `.off` 无效，必须移出目录。**
2. **清空 `/etc/config/wireless`** —— 任何 `wifi-device` 段都会让 netifd 去接管 phy。
3. **`ubus call network.wireless down`** —— 让 netifd 立即放弃已缓存的 radio 配置。
4. **`rc.local` 的 usbcore quirk 改成 `jf`** —— `j`=NO_LPM，`f`=DELAY_INIT。
   （写成 `k` 是错的：`k`=LINEAR_UFRAME_INTR，不禁用 LPM。）

**不跑这个脚本的后果**：`logread | grep "Tearing down"` 会看到每 60 秒一次，
热点反复消失。而停 `wpad` **挡不住** —— `wifi-scripts` 属于 netifd，不是 wpad。

验证全绿应该是：

```
10-wifi-detect 存在？      否 ✓
/etc/config/wireless 含 radio？  否 ✓
netifd wireless status:   {}
Tearing down 计数:        0
```

---

## init.d/dual-card

procd 开机脚本，S99 启动：

```sh
/etc/dual-card.sh up &
/etc/init.d/dual-card enable
```

**同时必须停机这些**（否则它们会抢射频，接口被反复拆掉）：

```sh
/etc/init.d/wpad stop && /etc/init.d/wpad disable
/etc/init.d/nanopi disable 2>/dev/null
```

`wpad` 会起 `/usr/sbin/hostapd -t -g /var/run/hostapd/global` 接管无线，
它的 `wifi-scripts` 每 30 秒做一次 `Tearing down phyX`，手工建的接口会被它删掉。

---

## hostapd-dual.conf

当前是 **5G ch149 / VHT80**：

```
driver=nl80211
hw_mode=a
channel=149
interface=wlan_ap
bridge=br-lan
ssid=<你的 SSID>
wpa=2
wpa_passphrase=<你的密码>
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
ieee80211ac=1
ht_capab=[HT40+][SHORT-GI-20][SHORT-GI-40]
vht_oper_chwidth=1
vht_oper_centr_freq_seg0_idx=155
```

**注意**：这份文件每次 `up` / 看护重建时都会被 `dual-card.sh` 按常量重写。
手改它没用，要改就改脚本里的 `AP_CHANNEL` / `AP_HWMODE`。

**如果遇到 AP/STA 互扰**（现象：`tx retries` 每秒 +30、`beacon loss` 增长、实际吞吐远低于协商速率），
把 AP 降到 2.4G：

```sh
AP_CHANNEL=6
AP_HWMODE=g
# 并删掉 ieee80211ac / ht_capab / vht_oper_* 四行
```

2.4G(2437) 与 STA 的 5G ch44(5220) 相隔 2783MHz，互扰最小。

---

## sing-box/config.json

放在 `/etc/sing-box/config.json`，模板里这些字段是**占位符，用前必须替换**：

| 占位符 | 说明 |
|---|---|
| `<SERVER_IP>` | VPS 地址 |
| `<SERVER_PORT>` | 443 |
| `<UUID>` | VLESS UUID |
| `<PUBLIC_KEY>` | Reality public key |
| `<SHORT_ID>` | Reality short id |
| `<SERVER_NAME>` | Reality 伪装域名（如 www.microsoft.com） |

验证：

```sh
/system/bin/sing-box 或 /tmp/sb/sing-box-*/sing-box tools fetch \
  -c /etc/sing-box/config.json https://api.ipify.org
```

返回 VPS 的 IP 就说明隧道通了。

**注意**：`tools fetch` 必须带 `-c <config>`，不带会静默返回空。
