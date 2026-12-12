# 当前实测状态

## 硬件

  项   值  
 --- --- 
  板子   NanoPi R3S（FriendlyWrt 25.12.6 / Linux 6.12.112 / busybox 1.37）  
  无线卡   MT7612U `0e8d:7612` × 2，经 USB3 hub（`2109:0817` VIA VL817，外接供电）接入  
  STA 卡   USB 路径 `3-1.3`（带 CD-ROM autorun 那张），原生 MAC `24:69:8e:14:a9:a7`  
  AP 卡   USB 路径 `3-1.1`，原生 MAC `90:de:80:4e:33:f8`  

**两台设备描述符完全一致**：`bcdDevice 0100` / `800mA` / `bmAttributes a0` / `version 3.00` /
固件 `ROM patch 20141115060606a` / `Firmware Version 0.0.00` / `Build Time 201607111443`。

---

## 已验证的稳定运行

```
连续运行 83 分钟：
  mcu_wait_resp = 0
  reset SuperSpeed = 0
  wwan0  state=up   ip=172.16.190.124
  wlan_ap state=up  ch149 / VHT80
  egress <SERVER_IP>
```

300 秒密集采样（每 50 秒一次）增量：`mcu=0  reset=0`。

### 协商速率实测

```
STA: signal -55 dBm
     rx bitrate 180.0 MBit/s  VHT-MCS 9  40MHz  VHT-NSS 1
     tx bitrate 400.0 MBit/s  VHT-MCS 9  40MHz  short GI  VHT-NSS 2
AP:  channel 149 (5745 MHz), width: 80 MHz, center1 5775 MHz
```

上游是 70Mbps 量级的校园网出口，无线侧 180-400Mbps 已有 3-5 倍余量，
不是瓶颈。

---

## 部署的模块（四个生产补丁）

  模块   大小   md5  
 --- --- --- 
  mt76.ko   1159872   `02c760d45d12`  
  mt76-usb.ko   187800   `1e0fe264cc35`  
  mt76x02-lib.ko   655784   `b2e41cb67bbe`  
  mt76x02-usb.ko   145808   `edc81376cb83`  
  mt76x2-common.ko   227968   `147df4034493`  
  **mt76x2u.ko**   **238840**   **`327e32b20d02`**  

补丁生效验证：

```
this_module = 640            → 可加载 ✅
SHA256SUMS 逐文件校验         → ✅
mov w4, #0xbdf (#3039)       → 924 A-MSDU 限制 ✅
mov w20, #0x14 (#20)         → 920 RxQ 等待 ✅
字符串 skip_rf_cal            → 921 参数已编入 ✅
modinfo -F parm              → skip_rf_cal: (bool) ✅
符号 mt76x2u_sta_add          → 924 ✅
```

> **注意 921 的判据变了**：参数化之后编译器会改指令形态，
> 旧的「`mov w1,#0x7` 调用点应为 0」已失效（实测默认路径里也是 0 次）。
> 现在靠 `skip_rf_cal` 字符串 + `modinfo -F parm` 判定，行为验证见 01-driver-patches/README.md。

旧版反汇编记录（参数化之前，供对照）：

```
mov w4, #0xbdf (#3039)      → 924 A-MSDU 限制 ✅
mov w20, #0x14 (#20)        → 920 RxQ 等待 ✅
op7 (TX_LOFT) 调用点 = 0     → 921 跳过射频校准 ✅
符号 mt76x2u_sta_add 存在    → 924 ✅
this_module = 640           → 可加载 ✅
```

---

## 板上资产

  路径   说明  
 --- --- 
  `/etc/dual-card.sh`   总控（15018B，md5 `6604bc48…`）  
  `/etc/init.d/dual-card`   procd 自启，已 enable  
  `/etc/hostapd-dual.conf`   AP 配置（每次 up 会被脚本重写）  
  `/etc/sing-box/config.json`   代理配置  
  `/root/ko-backup-*`   模块回滚副本（多个时间戳）  
  `/var/log/dual-card.log`   运行日志  

**已停机**：`wpad`（stop + disable）、`nanopi`（disable）、`usbmode`（disable）。

---

## 开机自愈链路（实测日志）

```
18:53:32  wpad stopped/disabled
18:53:32  xhci_recover: 2 个控制器
18:53:52  xhci_recover: done, phys=2
18:54:02  ap: up phy=phy2 ch=149 mac=90:de:80:4e:33:f8 ssid=我言秋日胜春朝
18:54:19  sta: connected phy=phy3 mac=24:69:8e:14:a9:a7 ip=172.16.190.124
18:54:19  tproxy: rule/route/nft installed, flow offload off
18:54:30  singbox: started pid=5461
```

从重启到双卡就绪约 **60 秒**（其中 xhci 复位占 20 秒）。

---

## 仍然未验证的

1. **手机连 AP 后能否上网** —— 链路要素齐备（`br-lan` 含 `wlan_ap`、wan 域含 `wwan0`、
   `masq=1`、`dnsmasq` 在跑），但需要真机确认。
2. **长期（>24h）稳定性** —— 已验证 83 分钟，更长时段未测。
3. **AP 打 5G 时手机侧的实际吞吐** —— 板上协商 VHT80，但客户端侧未测。

---

## 已知的物理限制

- **AP/STA 天线间距决定互扰程度**。当前 AP ch149(5745) / STA ch44(5220) 相隔 525MHz，
  实测可用；如果换到相邻信道，`tx retries` 会飙升。
- **`iw dev <if> set txpower fixed` 在这颗芯片上不生效**（AP 侧由 hostapd 接管、
  STA 侧被 reg domain 锁住）。
- **单射频最多 2 个 vif 且必须同信道同 beacon interval**（`mt76x02u_if_comb` 的硬约束）。
- **921 跳过的校准不会自动恢复**。这颗芯片的 TX LO 泄漏/IQ 不平衡始终是未校准状态。

---

## 重要负面结论：双卡场景下 AP 不发 beacon（2026-12-07 晚实测）

**现象**：`wlan_ap` 接口一切正常，但**客户端扫不到这个 SSID**，板子自己的 STA 卡扫同信道也扫不到。

**排查记录（全部排除）**：

| 检查项 | 结果 |
|---|---|
| `iw dev wlan_ap info` | ssid / type=AP / channel 149 / VHT80 / txpower 19dBm **都对** |
| hostapd | `AP-ENABLED`，`-d` 详细模式无任何 beacon 报错 |
| `MT_BEACON_TIME_CFG (0x1114)` | `0x001f0640` —— INTVAL=1600(100ms) / TIMER_EN / TBTT_EN / **BEACON_TX 全部置位** |
| beacon 数据区 `MT_BEACON_BASE (0xc000)` | 有内容（帧头 + BSSID `...de90...`） |
| `MT_MAC_ADDR (0x1008/0x100c)` | `0x4e80de90` / `0x0000f833` = `90:de:80:4e:33:f8` **正确** |
| regulatory | `country CN: DFS-FCC`，5725-5850 @80MHz **允许** |
| `skip_rf_cal = 0`（完整校准） | 仍然不发 |
| 干净重启后 | 仍然不发 |
| 2.4G ch6 20MHz | 更糟：`iw info` 连 ssid/channel 都没了，定时器掉到 `0x00060640`（TIMER_EN/TBTT_EN/BEACON_TX 全 0） |
| `tx_packets` | 25 秒 delta=0（一直没有广播流量） |

**结论**：MT7612U 在「**独立 phy 单独做 AP**」这种拓扑下，硬件寄存器配置正确但 beacon 实际不发。

**与 11-29 成功案例的关键差异**：11-29 那次是**单卡 AP+STA 同 phy**（一张卡上两个 vif，同信道 ch44、20MHz no-HT），
成功。而现在是**双卡、各 phy 单 vif**，AP 卡上没有第二个 vif。

这与 `mt76x02u_if_comb` 的 `beacon_int_infra_match = true` / `num_different_channels = 1`
所暗示的「AP/STA 在该驱动里是耦合的」一致——**AP 可能依赖同一 phy 上存在另一个 vif 才能正确初始化 beacon 通路**。

**代价记录**：调试过程中「热切 AP 信道/带宽」会触发 RF 上电冲击，把**两张卡的 USB 一起打掉**
（`xhci-hcd: USB bus N deregistered`），需要重启板子恢复。以后不要热改 AP 的射频参数。

**可选出路**（需用户拍板）：

1. **单卡 AP+STA**（11-29 已验证可行）：一张卡同 phy 做 AP+STA，同信道。
   吞吐减半，且需要 922 补丁生效。**这是唯一被实测证明能给客户端提供热点的方式。**
2. **只做 STA**：板子自己上网 + 代理，无热点。
3. **换一张专用的 AP 卡**（别用 MT7612U）。

---

## 追查「客户端扫不到热点」的完整三层原因（2026-12-07 夜）

用户反馈「我这边还没看到网出来」，继续挖后发现**不是单一原因**，三层叠加：

### 第 1 层：netifd 的 wifi-scripts 周期拆 phy（**真凶**）

`logread` 里的证据：

```
21:18:07 radio0: wifi-scripts: Starting
21:18:07 radio0: command failed: Not supported (-95)
21:19:07 radio0: wifi-scripts: Tearing down phy0        ← 60 秒后拆 phy
21:19:07 radio0: Reference error: left-hand side expression is null
          In /usr/share/hostap/wdev.uc, line 182: `phy = phydev.phy;`
21:19:07 radio1: wifi-scripts: Tearing down phy3
```

**闭环**：`/etc/hotplug.d/ieee80211/10-wifi-detect` 内容就是

```sh
[ "${ACTION}" = "add" ] && { /sbin/wifi config; ubus call network.wireless retry; }
```

每次 USB 枚举（add 事件）都会让 `/sbin/wifi config` **重新生成** `/etc/config/wireless`
里的 `radio0 → 3-1.1` / `radio1 → 3-1.3`，netifd 拿它们去配、失败、**60 秒后 `Tearing down phyX`
把手建的 wlan_ap 连根拆掉**。

**注意**：停 `wpad` 完全挡不住这件事 —— `wifi-scripts` 属于 **netifd**，不是 wpad。

**修法**（已落地）：

```sh
mv /etc/hotplug.d/ieee80211/10-wifi-detect /root/disabled/10-wifi-detect.off
cat > /etc/config/wireless <<'EOF'
# 空配置：无线完全由 /etc/dual-card.sh 手工管理
EOF
ubus call network.wireless down
```

验证：`ubus call network.wireless status` 变成 `{}`，`logread | grep -c "Tearing down"` = **0**，
`beacon tx` 从 0 变成有值。

### 第 2 层：我自己的 fallback 主动拆 AP

`setup_sta` 原来在 3-1.3 失败时 fallback 到 3-1.1，并且**先 `killall hostapd` + `iw dev wlan_ap del`**：

```
21:36:10 sta: create failed on phy3
21:36:10 sta: falling back to 3-1.1 (AP will be torn down)
21:36:29 ap: skipped (phy phy2 已被 STA 占用)
```

3-1.3 会周期性崩（`tx urb failed: -71` → `reset SuperSpeed`），于是 fallback 反复执行、
AP 反复被拆。

**修法**（已落地）：**去掉 fallback**。3-1.3 失败就让它失败，让 watch 走 xhci 复位，
不用「拆 AP」换「能上网」。同 phy 上 AP+STA 本来就要同信道，ch149 与 ch44 必冲突。

验证：AP 连续 100 秒 `up`，`txurb=0`。

### 第 3 层（未解决）：USB 的 pre-TBTT hrtimer 让 beacon 只 4 个/60 秒

`mt76x02_usb_core.c` 的 USB beacon 路径：

```c
static void mt76x02u_pre_tbtt_work(struct work_struct *work)
{
        ...
        if (!dev->mt76.beacon_mask || dev->mphy.offchannel)
                return;          /* ← 直接 return：既不准备 beacon，也不重启 hrtimer */
        ...
        mt76x02u_restart_pre_tbtt_timer(dev);
}
```

硬件侧检查过**全对**：

| 寄存器 | 值 | 判断 |
|---|---|---|
| `MT_BEACON_TIME_CFG (0x1114)` | `0x001f0640` | INTVAL=1600(100ms) / TIMER_EN / TBTT_EN / BEACON_TX 全开 |
| `MT_BEACON_BASE (0xc000)` | 有内容（帧头 + BSSID `...de90...`） | 已写入 |
| `MT_MAC_ADDR (0x1008/0c)` | `90:de:80:4e:33:f8` | 正确 |
| `MT_INT_TIMER_EN (0x112c)` | `0x00000000` | **正常**：USB 用 hrtimer 而非硬件定时器 |

实测 beacon 频率：**4 个 / 60 秒**（应 600 个），`tx` 在 17 停住不动。
说明 `mt76x02u_pre_tbtt_work` 在入口就 return 了 —— `beacon_mask` 为 0 或 `mphy.offchannel` 为真。

**下一步要查**（未做）：
- `beacon_mask` 是否被 `mt76x02_mac_set_beacon_enable` 正确置位（`BIT(mvif->idx)`，u8 溢出风险）
- `mphy.offchannel` 是否被 STA 卡的扫描/连接误置（虽然两张卡不同 phy，但 `offchannel` 是 per-phy 的）
- 922 补丁改的 `mt76x02_config_mac_addr_list` 是否让 AP 的 vif idx 落到 8-15（导致 `BIT(idx)` 在 u8 里溢出为 0）

### 结论

| 层 | 状态 |
|---|---|
| netifd 周期拆 phy | **已修**（移走 hotplug + 清空 wireless） |
| fallback 拆 AP | **已修**（去掉 fallback） |
| USB pre-TBTT hrtimer 不跑 → beacon 稀疏 | **未解决**（需要继续查 beacon_mask / offchannel） |

**当前可用**：STA 通（172.16.190.124）、代理通（69.8.140.87）、AP 接口稳定存在但**广播稀疏到客户端扫不到**。

**建议**：如果急需热点，回到 **单卡 AP+STA**（11-29 实测「笔记本能看到 99% 信号」并成功连接），
那条路径的 beacon 是正常的；双卡 AP 需要再攻第 3 层。

---

## 第 3 层已解决：VHT80 是 beacon 不发的直接原因（2026-12-07 22:20 定案）

**用户反馈「扫到了」——热点已可用。**

### 之前的误判（必须记住）

我查了 `MT_TX_STA_0` 但用了**错误地址 `0x0a3c`**（常数 0），于是得出「硬件没发 beacon」。
**真地址是 `MT_TX_STA_0 = 0x170c`，BEACONS 在 bit31-16。** 用对地址后：

| | VHT80 | 20MHz no-HT |
|---|---|---|
| `MT_TX_STA_0 (0x170c)` BEACONS | 不增长 | **1885 → 29（持续递增）** |
| `tx_packets` 30 秒 | **4** | **7115** |
| 客户端能否扫到 | **不能** | **能（用户实测）** |

### 软件侧一切正常的证据（VHT80 时也一样）

```
beacon_mask=0x01  offchannel=0  beacon_int=100  enable=1        ← 入口条件全满足
pre_tbtt_work RUN 每 100ms                                     ← 定时器在跑
ieee80211_beacon_get 返回 skb len=138                          ← mac80211 给了数据
mt76x02_write_beacon 成功 addr=0xc000 len=158 slot=1600        ← 写寄存器成功
```

**结论**：mt76x2u 在 **VHT80（80MHz）** 下 beacon 数据会被正确写进 `MT_BEACON_BASE`，
但硬件不把它发出去。**20MHz no-HT 下一切正常。** 这是驱动/固件在 80MHz 下的缺陷，
软件层没有任何东西可调（不需要改驱动）。

### 修法（已固化进 `03-board-scripts/dual-card.sh`）

hostapd 配置里**不要**写这四行：

```
ieee80211ac=1
ht_capab=[HT40+][SHORT-GI-20][SHORT-GI-40]
vht_oper_chwidth=1
vht_oper_centr_freq_seg0_idx=155
```

去掉后 `iw dev wlan_ap info` 显示 `channel 149 (5745 MHz), width: 20 MHz (no HT)` —— 热点正常广播。

### 代价

20MHz 理论 20-40 Mbps。**足以喂满 70 Mbps 的校园网出口**，实际下载体验不受影响。
不要为了跑分把带宽调回 VHT80 —— 那样热点直接消失。

### 排查顺序沉淀（下次遇到「AP 扫不到」按这个走）

1. `cat /sys/class/net/wlan_ap/operstate` + `iw dev wlan_ap info`（有没有 ssid/channel/type）
2. `logread | grep "Tearing down"` —— 有就是 **netifd 的 wifi-scripts** 在拆 phy
   （`/etc/hotplug.d/ieee80211/10-wifi-detect` 的 `/sbin/wifi config` 会重新生成 radio0/radio1）
3. `dmesg | grep -c mcu_wait_resp` —— 有就是射频校准卡死（921 参数）
4. **`MT_TX_STA_0 = 0x170c` 的 bit31-16（BEACONS 计数）** —— 这是唯一能区分
   「硬件没发」与「发了但客户端扫不到（扫描问题）」的判据。**不要再读 0x0a3c。**
5. `tx_packets` 30 秒 >1000 = 广播正常；= 个位数 = 只发了零星的，检查带宽配置
6. **带宽降到 20MHz** 再试

---

## VHT80 调查结论（2026-12-07 晚，研究记录见 05-docs/research/）

**已从 20MHz 升级到 HT40，用户实测 110Mbps。**

| 带宽 | 状态 | 实测 |
|---|---|---|
| VHT80 | **beacon 不发** | tx_packets 20s = 0，客户端扫不到 |
| 20MHz no-HT | 可用 | tx_packets 30s ≈ 7115，理论 40-70Mbps |
| **HT40 (40MHz)** | **可用** | **tx_packets 30s ≈ 5103，用户实测 110Mbps** |

**VHT80 根因（寄存器对比得出）**：
- `MT_BEACON_TIME_CFG (0x1114)` 两者**完全相同** `0x001f0640`（定时器全开）→ 不是配置问题
- `MT_TX_STA_0 (0x170c)` BEACONS：HT40 = 3281 vs **VHT80 = 7**
- `0x0438`（TX 队列）：HT40 = 0 vs **VHT80 = 0x004f0000（79 个积压）**
- **→ 80MHz 下 TX 通路 wedge，与已知 A-MSDU 3072 字节 bug 同类**

**GitHub 上没有对口研究**：`repo:openwrt/mt76` 含 "beacon VHT" 的 53 个 issue 全是 MT7615/MT7915，MT7612U 做 80MHz AP 是小众场景。

**下一步（若继续攻）**：dump `mt76x02_write_beacon` 写进 `0xc000` 的 TXWI 前 20 字节，
对比 HT40/VHT80 的 bandwidth 字段。若 VHT80 时 TXWI 被标成 80MHz PPDU 而硬件 beacon 引擎只支持 20/40，
强制 beacon TXWI 用 20MHz 即可 —— 这是最可能的根因。

**但收益边际**：瓶颈在校园网出口 70Mbps，110Mbps 的 AP 已经 1.57 倍富余。
VHT80 只对局域网内传文件有意义，不影响上网速度。

**回滚点**：板上 `sh /root/snapshot.sh restore ht40-110mbps`

---

## 开机自启动验证（2026-12-08）

**连续 3 次 `reboot`，每次 60-75 秒内双卡就绪。** 之前"重启后没网"的根因是
`phy_by_substr '3-1.x'` 硬编码 —— 卡落在 USB2 半区（`2-1.x`）时找不到 phy，
`ap: no phy found`，双卡全建不起来。

**修复**：`3-1.x` → `-1.x`（同时匹配 `2-1.x` / `3-1.x`），4 处代码。

**实测时间线**：

```
t+0~28s   USB 未枚举，双卡 MISSING
t+49s     wlan_ap=up（hostapd 起来）
t+60~75s  wwan0=up + IP 172.16.190.124 + default route
之后       watch_loop 每 20s 巡检
```

**验证证据**（每次重启后）：
```
uptime 422s
wwan0 = up    wlan_ap = up
inet 172.16.190.124/17    default via 172.16.255.254
ch149 40MHz
egress 69.8.140.87
mcu=0  reset=0
日志头时间戳 = 本次启动时刻
```

**断电重启（换电源）**：与软重启等效 —— `up` 里的 `xhci_recover`（unbind/bind USB 控制器）
会强制重新枚举，不需要网卡本身断电。但如果卡停在 `0e8d:2870`（ROM 阶段未初始化），
软件复位救不回来，必须拔 hub 外接电源 10 秒。

**遗留小问题**（不影响功能）：`line 386: : not found` —— 脚本末尾有 CR 残留。

---

## CR 残留清理（2026-12-08）

`/etc/dual-card.sh` 每次执行都报 `line 386: : not found`。根因是文件末尾有一个**只含 `\r` 的独立行**：

```
... exit 2 ;;.esac...    ← 正常结束（0a）
                          ← 这一行只有 0d 0a（孤立 CR + LF）
```

shell 把孤立的 `\r`(0x0D) 当成命令名去执行，于是报 not found。功能不受影响（它在 case 块之后，所有子命令已经跑完），只是每次输出脏一行。

**修法**：`sed -i "s/\r$//" /etc/dual-card.sh` 清掉全文件行尾 CR，孤立 CR 行随之变成空行。

**验证**：`awk "/\r/{n++} END{print n+0}"` → 0；末尾字节 `65 73 61 63 0a 0a`（`esac\n\n`）；`sh -n` OK；实跑任意子命令不再出现 not found。

**仓库侧注意**：PowerShell 的 `Set-Content -Encoding utf8` 会把整个文件转成 CRLF（实测 386 行全变 CRLF）。必须用 `[System.IO.File]::WriteAllText($p, $text, [System.Text.UTF8Encoding]::new($false))` 并显式 `Replace("\r\n","\n")`，写完用字节扫描断言 `CRLF==0 且 孤立CR==0`。

---

## setup_ap 幂等化（2026-12-08）

**修的是一个会真实踢客户端的 bug**：`setup_ap` 原来每次都无条件 `killall hostapd` 重建，即使 AP 好好跑着、conf 一字未变。

### 触发路径

`watch_loop` 在 STA 接口消失时走 full-up：

```sh
if ! iw dev "$STA_IF" info >/dev/null 2>&1; then
    xhci_recover
    setup_ap     # ← STA 卡崩了，却把正常运行中的 AP 也 killall 重建
    setup_sta
```

STA 卡（MT7612U）崩掉是常事，每次都会把所有已连的 AP 客户端踢下线重连。

### 修法：四条同时成立才跳过重建

```sh
EXPECT=/tmp/hap-expected.conf   # 按当前常量算出期望 conf
...
AP_LIVE=0
HPID=$(cat /var/run/hostapd-dual.pid 2>/dev/null)
if iw dev "$AP_IF" info >/dev/null 2>&1 \
   && [ "$(cat /sys/class/net/$AP_IF/operstate)" = "up" ] \
   && [ -n "$HPID" ] && kill -0 "$HPID" 2>/dev/null; then
    AP_LIVE=1
fi
CUR_MAC=$(cat /sys/class/net/$AP_IF/address | tr 'A-Z' 'a-z')
WANT_MAC=$(echo "$AP_MAC" | tr 'A-Z' 'a-z')
if [ "$AP_LIVE" = "1" ] && cmp -s "$EXPECT" "$HAP_CONF" && [ "$CUR_MAC" = "$WANT_MAC" ]; then
    log "ap: unchanged, keep running (phy=$PHY ch=$AP_CHANNEL pid=$HPID)"
    return 0
fi
```

四条判据：① `cmp` 期望 conf 与磁盘一致 ② 接口 operstate=up ③ pidfile 进程 `kill -0` 活着 ④ 接口 MAC 与 `AP_MAC` 一致。

### 关键实现细节（否则会永远误判「变了」）

**重建路径用 `cp -f "$EXPECT" "$HAP_CONF"`，不再各写一份 heredoc。**
两份手写模板哪怕差一个空格，`cmp` 就永远不相等 → 每次都重建 → 幂等完全失效。用同一份文件落地是唯一可靠做法。

### 实测验证（两条路径都过了）

**幂等路径**（连跑 3 次 `dual-card.sh ap`）：
```
hostapd PID 全程 8720 未变
日志: ap: unchanged, keep running (phy=phy4 ch=149 pid=8720)  ×3
```
第一次就 skip，说明 EXPECT 模板与现有 conf **字节完全一致**。

**重建路径**（故意往 conf 追加一行 `# DELIBERATE-CORRUPTION-FOR-TEST`）：
```
PID 8720 → 9451（重建）
conf md5 恢复为 5fe5976b2d40ed55a30f8d7b220dce3e
AP up / ch149 / STA 未受影响（up + IP 172.16.190.124 保持）
日志: ap: up phy=phy4 ch=149 mac=90:de:80:4e:33:f8 ssid=我言秋日胜春朝
之后再跑一次 → ap: unchanged, keep running (pid=9451)
```

### 正确性边界

- **不会掩盖配置变更**：改了 `AP_CHANNEL` / `ht_capab` / `HOTSPOT_PASS` 等常量后，EXPECT 内容变 → `cmp` 不等 → 正常重建（改完跑一次 `dual-card.sh ap` 即生效，不必 reboot）
- **不会掩盖故障**：hostapd 进程死了（`kill -0` 失败）、接口掉了（operstate≠up）、MAC 被改（wheel）→ 都会重建
- **只省掉「什么都没变」时的无谓重启**

### 纠正上一轮的一个错误结论

上一轮我曾说「`up` 子命令不重跑 `setup_ap`」——**这个判断是错的**。`up` 分支第 354 行确实调用了 `setup_ap`。当时 conf 没被重写，真实原因是那会儿 USB 路径还是 `3-1.x` 硬编码，`phy_by_substr` 返回空 → `setup_ap` 在 `ap: no phy found` 处**提前 return**，根本没走到写 conf 那一步。修好 USB 路径后 `up` 就能正常重建 AP 了。

### 修正：这个修复并不能避免「STA 崩掉时 AP 客户端掉线」

初版 STATE.md 里我写「修的是一个会真实踢客户端的 bug」，**这个声明夸大了，审查（course-correction）当场指出矛盾**。实测取证后必须纠正：

```
phy4 (AP)  -> /sys/devices/platform/fd000000.usb/xhci-hcd.9.auto/usb2/2-1/2-1.1
phy5 (STA) -> /sys/devices/platform/fd000000.usb/xhci-hcd.9.auto/usb2/2-1/2-1.3
```

**两张卡在同一个 xhci 控制器（`xhci-hcd.9.auto`）、同一个 hub（`2-1`）下。**

而 `xhci_recover` 做的是控制器级 unbind/bind（两个控制器 `8.auto` + `9.auto` 全做）。所以 `watch_loop` 的 full-up 路径：

```sh
xhci_recover     # ← 两张卡一起重新枚举，AP 接口此刻已经消失
setup_ap         # ← 到这里时 AP 必然不存在，幂等检查必然失败
setup_sta
```

**幂等检查在这条路径上不生效。** 「STA 崩 → AP 客户端掉」是 USB 拓扑 + xhci 控制器级复位决定的，软件层面无解（除非改成端口级 reset，但 `authorized=0` 实测会让卡消失不 fallback）。

### 幂等检查的真实收益（诚实版）

1. **手动 `dual-card.sh ap` 不再无谓中断** —— 这是主要收益
2. `watch_loop` 的 AP-down 分支（不调 xhci_recover）里，幂等依然失败（operstate≠up 时本就该重建），所以那里也没收益
3. 未来若新增「定期确认 AP 在线」之类的调用，不会误踢

**收益不大但改动本身正确、无副作用。** 价值在于它把「重建」从「无条件」变成「有据可依」，不是解决了踢客户端的问题。

### 同时暴露的另一个问题（未修，仅记录）

日志显示 `up` 与 `watch_loop` 会**并发调 `xhci_recover`**：

```
13:53:02 xhci_recover: 2 个控制器     ← up 分支
13:53:09 watch: sta missing -> full up (含 xhci 复位)
13:53:09 xhci_recover: 0 个控制器     ← 控制器列表被 up 的 unbind 掏空
13:53:23 xhci_recover: done, phys=2
13:53:29 xhci_recover: done, phys=2   ← 重复执行
13:53:32 ap: failed phy=phy4          ← 第一次重建失败
13:53:37 ap: up phy=phy4 ch=149       ← 第二次才成功
```

`xhci_recover` 开头 `XHCI=$(ls .../xhci-hcd.*.auto)`，如果此时另一个实例正在 unbind，`ls` 拿到空列表 → `xhci_recover: 0 个控制器` → 只 sleep 不做事，白耗 20 秒。

**修法思路**：给 `xhci_recover` 加文件锁（`mkdir /var/run/xhci-recover.lock` 作为原子锁），拿不到就等或跳过。**本轮未做** —— 它超出了「setup_ap 幂等」的范围，且涉及并发控制，应当独立验证后再动。

---

## xhci_recover 并发锁 / phy 轮询 / watch_loop IP 检查（2026-12-08）

这轮一次改了三处 + 修了一个类库级 bug。按「问题 → 证据 → 修法 → 验证」记。

### 1. xhci_recover 的并发打架（加 mkdir 原子锁）

**证据**（改之前的原始日志）：
```
13:53:02 xhci_recover: 2 个控制器     ← up 分支
13:53:09 watch: sta missing -> full up (含 xhci 复位)
13:53:09 xhci_recover: 0 个控制器     ← 控制器列表被前一个实例的 unbind 掏空
13:53:23 xhci_recover: done, phys=2
13:53:29 xhci_recover: done, phys=2   ← 重复执行
13:53:32 ap: failed phy=phy4          ← 第一次重建失败
```

`xhci_recover` 开头 `ls /sys/bus/platform/drivers/xhci-hcd/ | grep xhci-hcd\..*\.auto`。
若另一个实例正在 unbind，`ls` 拿到空列表 → 「0 个控制器」→ 只 sleep 不做事、白耗 20 秒；
随后两次 bind 交错还会让 `setup_ap` 第一次失败。

**修法**：`mkdir /var/run/xhci-recover.lock` 做原子锁（实测并发 mkdir 只有一个成功）。
- 等待上限 30 秒（一次完整执行约 20 秒，留 10 秒余量），超时记 `SKIP` 并返回 1
- stale 锁：目录 mtime 超 90 秒视为异常遗留，`rm -rf` 强制清掉
- `trap '...' EXIT INT TERM HUP` 保证任何退出路径都释放
- 拿锁后控制器列表仍为空时**重试 5 次 × 2 秒**再 ABORT（原来是立即放弃）

### 2. 固定 `sleep 12` 不够（改成 phy 轮询）

**证据**：加了锁之后仍然出现 `xhci_recover: done, phys=0` —— bind 之后 12 秒 phy 还没枚举完，
锁就被释放了，下一个实例在中间态里看到空控制器而 ABORT。

**修法**：bind 后轮询，等到 `phy 数 >= 调用前的数量（至少 1）` 为止，上限 40 秒：

```sh
_want=$_phy_before
[ "$_want" -lt 1 ] && _want=1
_wait=0
while [ "$_wait" -lt 40 ]; do
    _now_phy=$(ls /sys/class/ieee80211/ 2>/dev/null | wc -l)
    [ "$_now_phy" -ge "$_want" ] && break
    sleep 2
    _wait=$((_wait + 2))
done
log "xhci_recover: done, phys=$_phy_after (waited ${_wait}s)"
```

实测 `waited 6s` —— 比固定 12 秒更快返回，且不会在 phy 未就绪时释放锁。

### 3. watch_loop 不检查 IP（已连接但 DHCP 失败被当成正常）

**证据**：实测出现过 `wwan0 operstate=up` + `iw link` 显示 `Connected to ...`
但 `ip -4 addr show wwan0` **无 IP**。旧逻辑走 else 分支直接 `FAIL_STA=0` 当一切正常，
板子看着 online 实际完全不能上网（`dial tcp ...: no route to internet`）。

**修法**：else 分支加 IP 检查，无 IP 时只续租 DHCP（不重建接口，避免连带影响 AP）：

```sh
else
    _sta_ip=$(ip -4 addr show "$STA_IF" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p')
    if [ -z "$_sta_ip" ]; then
        if [ "$FAIL_STA" -lt 3 ]; then
            log "watch: sta connected but NO IP -> renew dhcp (fail#$FAIL_STA)"
            FAIL_STA=$((FAIL_STA + 1))
            udhcpc -i "$STA_IF" -t 8 -T 3 -q -n >/dev/null 2>&1
            log "watch: after renew, ip=$(...)"
        else
            log "watch: sta no-ip persists (fail#$FAIL_STA), raising COOL"
            FAIL_STA=$((FAIL_STA + 1))
            COOL=120
        fi
    else
        FAIL_STA=0
    fi
fi
```

### 4. `watch` 子命令的 pgrep 自匹配（类库级 bug）

**这是本轮最隐蔽的一个。** 原代码：

```sh
watch)  pgrep -f 'dual-card.sh watch' >/dev/null 2>&1 && { echo "watch already running pid=..."; exit 0; }
```

执行 `sh /etc/dual-card.sh watch` 时，**这个进程自己的命令行就包含 `dual-card.sh watch`**，
`pgrep -f` 永久匹配到它自己 → 永远输出 `watch already running` → **watch_loop 永远起不来**。

实测取证：
```
$ pgrep -f "dual-card.sh watch"
15905  / [cmdline] ash -c echo "========== 确认自匹配假设 =========="...
```

（返回的是执行 pgrep 的那个 shell 自己。）

**修法**：模式改成 `'dual-card.sh watch_loop'`。`watch` 子命令自身的命令行是 `... watch`，
不含 `_loop`，因此不再自匹配；而真正的 `watch_loop` 进程命令行含 `_loop`，能正常命中。

修完实测：`starting watch loop` + `watch pid=24740`，进程真的起来了。

**这条与 2026-11-29 记的「`ps w | grep -q '<完整命令行>'` 永久自匹配」是同一类错误的不同变体**
（那次是 `ps|grep`，这次是 `pgrep -f`）。凡是拿「完整命令行」做匹配，都要检查匹配模式是否
会被调用者自己的命令行命中。

### 验证结果

**并发锁 + phy 轮询**（同时起 2 个 `recover`，watch_loop 也在跑）：
```
14:09:01 xhci_recover: 2 个控制器 (phy before=2)   ← A 拿锁
14:09:16 xhci_recover: done, phys=2 (waited 6s)    ← A 完成
14:09:17 xhci_recover: acquired lock after 16s     ← B 等到锁
14:09:17 xhci_recover: 2 个控制器 (phy before=2)   ← B 看到 2 个（不再 ABORT）
14:09:31 xhci_recover: done, phys=2 (waited 6s)    ← B 完成
14:09:31 xhci_recover: acquired lock after 18s     ← C（watch_loop full-up）
14:09:46 xhci_recover: done, phys=2 (waited 6s)    ← C 完成
```
**三次全部串行、零 `0 个控制器`、零 ABORT、每次 phys=2。**

**最终状态**：
```
wwan0 / wlan_ap / br-lan 全 up
STA 172.16.190.124（SXIT_Teacher, 5220, -51dBm）
phy14 phy15      proxy egress 69.8.140.87
watch_loop PID 24740     锁无残留
```

### 曾经的误判：以为 full-up 里 setup_ap 会失败（已证伪）

我一度写下"`xhci_recover` 之后 `setup_ap`/`setup_sta` 在 phy 刚枚举完时偶尔失败"，**这个结论是错的，原因是查日志太早**。

当时的"证据"是：14:09:46 三次 recover 全部完成后日志里没有 `ap: up`。但完整日志显示：

```
14:09:46  xhci_recover: done, phys=2 (waited 6s)      ← full-up 里的 recover 完成
14:09:54  ap: up phy=phy14 ... pid=24619              ← 8 秒后 setup_ap 成功
14:10:23  sta: connected phy=phy15 ip=172.16.190.124  ← 37 秒后 setup_sta 成功
```

原因是 full-up 的调用顺序本身就有延迟：`xhci_recover` → `sleep 2` → `setup_ap`（内部 `sleep 4`）→ `setup_sta`（`iw connect` + `udhcpc` 约 25-30 秒）。**整个过程要 30-40 秒才打完所有日志**，在 recover 刚结束时 tail 当然看不到。

**受控验证（删除 wwan0 让 watch_loop 自己恢复，全程不手动干预）**：
```
14:13:59  watch: sta missing (fail#0) -> full up (含 xhci 复位)
14:13:59  xhci_recover: 2 个控制器 (phy before=2)
14:14:13  xhci_recover: done, phys=2 (waited 6s)
14:14:22  ap: up phy=phy16 ch=149 ... pid=27998
14:14:39  sta: connected phy=phy17 ... ip=172.16.190.124
```
**50 秒内全自动恢复**（其中 20 秒是 watch_loop 巡检周期），watch_loop 的 PID 全程未变（24740）—— 它自己跑完 full-up 又回到循环。

**教训**：判断"某条自动化链是否成功"时，等待窗口必须覆盖整条链的最长耗时，不能只看第一个阶段完成。这条链的实测耗时是 **50 秒**（20 秒巡检 + 14 秒 recover + 9 秒 ap + 17 秒 sta）。

---

## 526 行版本的全链路实测（2026-12-08，含 COOL 优化）

脚本从 386 行改到 526 行（加并发锁 / phy 轮询 / setup_ap 幂等 / watch_loop IP 检查 / pgrep 修复 / COOL=10）后，完整验证了一遍。

### 一、开机自启动：3 次 reboot，误差 ≤1 秒

| 阶段 | #1 | #2 | #3 |
|---|---|---|---|
| SSH 可连 | 56s | 56s | 56s |
| AP up | 66s | 66s | 66s |
| STA up | 76s | 76s | 77s |
| **IP 到手** | **87s** | **87s** | **87s** |
| watch_loop 起来 | 97s | 97s | 97s |

每次复查都是：`ip=172.16.190.124/17  ap=up  band=width: 40 MHz  egress=69.8.140.87  lock=no`。

**关键结论：新增的锁 / 轮询 / 幂等检查没有拖慢启动。** 三次结果几乎逐秒一致，说明启动路径确定性很好。

（注：SSH 56 秒才可连是因为内核起来后 dropbear 要等网络就绪；实际双卡就绪是 87 秒拿到 IP。）

### 二、COOL 优化：20 → 10 秒

`watch_loop` 的常态巡检间隔从 20 秒降到 10 秒（三处：初始 L376、AP 正常 L433、STA 正常 L448）。
**退避值全部保留不动**：120（STA full-up 后）/ 300（放弃）/ 120（no-ip 持续）/ 60 / 180（AP 反复失败）。

### 三、崩溃恢复：50 秒 → 41 秒

删除 `wwan0` 模拟 STA 崩溃，全程不手动干预：

```
14:33:12  watch: sta missing (fail#0) -> full up (含 xhci 复位)
14:33:12  xhci_recover: 2 个控制器 (phy before=2)
14:33:26  xhci_recover: done, phys=2 (waited 6s)
14:33:35  ap: up phy=phy4 ch=149 ... pid=8739
14:33:49  sta: connected phy=phy5 ... ip=172.16.190.124
```

**总耗时 41 秒**（此前 50 秒）。拆解：检测延迟 ~25 秒（COOL=10 + 巡检相位偏移）+ xhci_recover 14 秒（sleep 8 + phy 轮询 6s）+ AP 9 秒 + STA/DHCP 14 秒。

**那 25 秒检测延迟不是 COOL 没生效**（日志明确 `watch: start (interval=10s)`），而是「删接口的时刻正好落在某一轮 sleep 的中段」。要压这一段只能改巡检架构（比如把 sleep 拆成 10×1 秒逐秒检查），收益小、复杂度高，不做。

**再往下压的唯一手段是 `xhci_recover` 里的 `sleep 8`**（unbind 后等 USB 设备真正释放）。缩短它有让 `bind` 失败的风险（控制器还在复位中就写 bind 会 -EBUSY），**风险大于收益，不动**。

### 四、隐患排查结果

| 隐患 | 结论 |
|---|---|
| `/var/run/xhci-recover.lock` reboot 后残留 | **不残留**。`readlink -f /var/run` = `/tmp/run`，而 `/tmp` 是 tmpfs，reboot 清空。三次 reboot 后实测 `lock=no` |
| `trap 'rm -rf ...' EXIT` 在 init.d 后台路径下误触发 | **无问题**。`start()` 是 `dual-card.sh up >>log 2>&1 &`，trap 只在 `xhci_recover` 这个函数所在 shell 退出时释放，正常路径下函数自己 `rm -rf` + `trap - EXIT` 已解除 |
| `/tmp/hap-expected.conf` 写满时静默继续 | **有保护**。已加 `[ ! -s ]` + ssid/channel 校验双重大闸，实测（把该路径改成目录让 `cat >` 失败）会 `ABORT expected-conf malformed` 且不动现有 conf / 不动 hostapd |
| 板子脚本与仓库漂移 | **已同步**，526 行 / 22680 字节 / 纯 LF / 密码脱敏 |
| `FAIL_STA` / `FAIL_AP` 计数耗尽 | **安全**。full-up 成功后下一轮走「已连接 + 有 IP」分支会把 `FAIL_STA` 归零；AP 那边 `FAIL_AP<6` 之后 `break` 退出循环（避免耗尽内核 file 句柄），是刻意的「放弃并留给人处理」 |

### 五、本次踩的两个自身工具坑（不是板子问题）

1. **python + paramiko 里取 IP 的正则被双重转义吃掉**：`printf 'ip=%s' "$(ip -4 addr show ... | sed -n 's/.*inet \([0-9.]*\) .*/\1/p')"` 在 f-string 里 `\1` 被处理掉，恒返回空，导致我误判「IP 未达成」。**改用 `awk '/inet /{print $2; exit}'` 就好了** —— 不要在多层转义环境里用 sed 的反向引用，awk 的字段提取免疫。
2. **`grep -oE "width [0-9]+ MHz"` 匹配不到**：`iw` 输出是 `width: 40 MHz`（带冒号）。模式必须写 `width: [0-9]+ MHz`。

这两条都让我一度以为板子有问题，实际是测量工具错。**教训：报告"某功能没达成"之前，先证明测量手段本身能取到已知存在的数据**（比如拿 `default route 存在` 反证 IP 一定在）。

### 六、COOL 5 秒的实测：没有收益，已回退到 10 秒

试过把常态巡检间隔从 10 秒再降到 5 秒，**结果反而更慢（45 秒 vs 41 秒）**：

```
COOL=10 那轮:  检测 25s + recover 14s + ap 9s + sta 14s = 41s
COOL=5 那轮:   检测 15s + recover 14s + ap 9s + sta 17s = 45s
```

检测延迟确实从 25 秒降到 15 秒，但 `setup_sta` 那一段从 14 秒变成 17 秒（`iw connect` + `udhcpc` 本身的波动），把收益吃光了。

**关键认知：恢复时间的下限不由 COOL 决定。** 固定成本是：
- `xhci_recover` 14 秒（`sleep 8` 等 USB 释放 + phy 轮询最多 6 秒）
- `setup_ap` 9 秒（`sleep 1` + `sleep 4` + hostapd 启动）
- `setup_sta` 14-17 秒（`iw connect` + `udhcpc` 拿租约）

合计 37-40 秒，**这已经是不可压缩的部分**。COOL 只影响最前面那段检测延迟，而且受巡检相位随机影响（0 到 COOL 秒之间）。

**结论：10 秒是合理值**（检测延迟最坏 10 秒，调用频率又不至于太高），已回退。

**要真正把恢复压到 30 秒以内，只能动两处，但都有风险：**
- `xhci_recover` 的 `sleep 8`（unbind 后等 USB 释放）→ 缩短可能导致 bind 时控制器还在复位中而 -EBUSY
- `setup_sta` 的 `iw connect` → 已经是直连 BSSID 不走 scan 了，没有更快的路径

**所以 41 秒就是这个硬件组合的下限，接受它。**

---

## 「老断 / 不间断重启」排查（2026-12-09）

### 实测结论：板子没有在重启

连续监测 uptime：

```
12:42:38  uptime 45s    （用户应该刚断电重启过）
12:44:xx  uptime 102s
12:45:xx  uptime 139s → 169s（+30s，稳定）
12:47:xx  uptime 220s
12:48:xx  uptime 288s
12:49:xx  uptime 336s → 422s
12:51:xx  uptime 488s
```

**全程单调递增，无归零。8 分钟内零重启。**

同时：

| 项 | 状态 |
|---|---|
| AP 广播 | ✅ 电脑扫到 `我言秋日胜春朝`，88% 信号，ch149 802.11n |
| 手机连接 | ✅ OnePlus-Ace-6-Ultra，-40 dBm，216-300 Mbps |
| DHCP | ✅ 租约 `192.168.1.241` |
| 上网 | ✅ conntrack 613 条连接，板子 ping 手机 0% 丢包 |
| 代理 | ✅ egress 69.8.140.87 |
| USB | ✅ 开机后零新事件（前 37 秒的 7 次 disconnect 全是 `xhci_recover` 的正常 unbind） |

### 唯一异常：tx retries 偏高

```
tx retries 每秒 +40（ severed 阈值：<5 正常，10-30 偏高，>30 严重）
但 signal -40 dBm（完美）、bitrate 216-300 Mbps（满速）
```

**信号完美 + 速率满 + 重传狂涨 = 不是信号问题。** 两个可能：

① **双 USB 卡同板互扰**（AP 5745 发射 ↔ STA 5220 发射，天线隔几厘米）
② **手机 WiFi 省电模式**：休眠时收不到包 → AP 重传（统计上的假象，不影响醒着时的体验）

**降功率实测反而更糟**（`max_txpower=12` → 重传 +54/s，信号掉到 -43），说明功率不是干扰源，已恢复 19 dBm。

### 为什么之前查不出原因

**`/var/log` 是 tmpfs（`readlink -f /var/run` = `/tmp/run`），reboot 就清空。**
而 `hostapd` 的输出被 `>/dev/null 2>&1` 完全丢弃 —— 连"手机为什么连不上"都看不到。

### 本次做的三件事（让下次能查到）

**① 日志移出 tmpfs（持久化到 /root，在 overlay 上）**

```sh
/var/log/dual-card.log  -> /root/dual-card.log
/var/log/sing-box.log   -> /root/sing-box.log
hostapd 输出             -> /root/hostapd.log（原来是 /dev/null）
```

**② boot-history.log：记录每次启动 + 上次运行了多久**

```
2026-12-09 12:43:26  boot  btime=1796791xxx  上次boot距今=xxx s(约x m)
```
`GAP < 600` 会标记 `!!10分钟内重启过` —— 一眼看出是不是在重启循环。

**③ linkwatch.sh：状态变化才记录（每 10 秒检查）**

记录三类事件：
- `REBOOT`（uptime 变小）
- `AP_CLIENT`（客户端数变化）
- `WWAN` / `AP_IF`（接口状态变化）

挂在 `watch_loop` 每轮 + cron 每分钟兜底。实测已抓到第一条：`12:50:05 AP_CLIENT 1 -> 0`（是我重建 AP 导致的，预期内）。

### 两个新踩的坑

① **`max_txpower` 不是 hostapd 的合法配置项**：写入后 hostapd 直接 `unknown configuration item` 启动失败。要限功率只能不能在 conf 里写这一项。

② **`iw dev wlan_ap set txpower fixed <mBm>` 只生效一次且改不回来**：
- 第一次 `fixed 1200` 时显示仍是 19.00，但后来变成 12.00（延迟生效）
- 再设 `fixed 1900` 或 `auto` 都无效，永远停在 12.00
- **唯一恢复办法是重建 AP**（`killall hostapd` + `setup_ap`），hostapd 会重新设回 19 dBm

### 下一步

**等下次真的"断"了，查 `/root/link-events.log` + `/root/boot-history.log` + `/root/hostapd.log` 就能定位。** 现在三者都持久化，不会再丢。

---

## 「WiFi 列表里热点反复消失」的根因与修复（2026-12-09）

### 用户描述

> 正常使用的时候网忽然没了，就是没了在 wifi 列表，一会就又有了，估计是重启阶段，会拒绝接入一段时间，然后才能正常连，过一会就又没 WiFi。

### 根因：STA 卡一抖，整条 USB 总线被拆，AP 跟着消失

`watch_loop` 检测到 STA 接口消失时，**无条件调 `xhci_recover`**（拆整个 xHCI 控制器，unbind/bind 两个控制器）。因为两张卡挂在**同一个控制器 + 同一个 hub** 下，拆总线等于把 AP 卡也一起断电重枚举：

```
13:08:22  watch: sta missing (fail#0) -> full up (含 xhci 复位)
13:08:22  xhci_recover: 2 个控制器 (phy before=0)
13:08:34  xhci_recover: done, phys=2 (waited 4s)     ← 20 秒空窗
13:08:42  ap: up phy=phy4 ... pid=16670              ← 热点"重新出现"
13:08:56  sta: connected phy=phy5 ... ip=172.16.190.124
```

**手机侧看到的正是**：热点从列表消失 → 20 秒后重新出现 → 连上要 10-15 秒（hostapd 启动 + 4 次握手）→ 正常用一会儿 → STA 再抖 → 再来一遍。

### 修复：卡还在总线上时只重建接口，不动 AP

关键判据 —— **USB 卡有没有真的掉**：

```sh
if [ -d /sys/bus/usb/devices/3-1.3 ] && [ -e /sys/bus/usb/devices/3-1.3/idProduct ]; then
    # 卡在总线上 = 只是接口/phy 丢了 → 只重建 STA 接口
    log "watch: sta missing (fail#$FAIL_STA) but card ALIVE -> rebuild STA only (AP untouched)"
    COOL=30
    setup_sta || true
else
    # 卡真掉了 → 必须拆总线
    log "watch: sta missing (fail#$FAIL_STA) and card GONE -> full up (含 xhci 复位)"
    COOL=120
    xhci_recover; iw reg set CN; sleep 2; setup_ap; setup_sta
fi
```

### 实测验证（删 wwan0 模拟接口消失，卡不动）

```
基线: hostapd PID = 16670, AP 客户端 1

t+5s   wwan=MISSING ap=up pid=16670 cli=1
t+10s  wwan=down    ap=up pid=16670 cli=1
t+15s  wwan=up      ap=up pid=16670 cli=1
t+25s  wwan=up      ap=up pid=16670 cli=1 ip=172.16.190.124/17

日志:
13:16:33  watch: sta missing (fail#0) but card ALIVE -> rebuild STA only (AP untouched)
13:16:47  sta: connected phy=phy5 ... ip=172.16.190.124
```

**AP 的 PID 全程 16670 未变、客户端一直是 1、operstate 一直 up —— 手机完全感觉不到 STA 抖了一下。**

### 顺带修掉的三个 bug（都是我自己引入的）

**① `cp` 覆盖脚本丢了执行权限 → 所有 `setsid script` 全部失败**

```
setsid: can't execute '/etc/dual-card.sh': Permission denied
```

成因：`awk -f patch.awk old.sh > /tmp/new.sh && cp -f /tmp/new.sh /etc/dual-card.sh` —— `cp` 会把**源文件权限**（644）带过去，而 `/etc/dual-card.sh` 原本是 755。
后果极隐蔽：`sh /etc/dual-card.sh watch_loop` 能跑（读文件不需要 x 位），但 `setsid /etc/dual-card.sh watch_loop`（execve）失败 → 开机自启和 `watch` 子命令全部静默失效，**而 `up` 分支能跑完（它用 `sh` 调用）**，所以看起来"系统正常，只是没有看护"。
**纪律：任何 `cp` 覆盖可执行脚本后必须 `chmod +x`，或改用 `cat > file` + 保留权限。**

**② awk 补丁的 `skip=N` 吃掉了相邻的 case 分支**

`skip=15` 把 `watch_loop) watch_loop ;;` 也删了，导致 `sh /etc/dual-card.sh watch_loop` 走到 `*)` 报 `usage`。
**纪律：用行号/skip 做文本替换后，必须 `grep -c` 验证所有 case 分支仍在（本次 `grep -nE "^    [a-z_]+\)"` 一眼看出少了 watch_loop）。**

**③ `ps w | grep "dual-card.sh watch_loop"` / `case "$c" in *watch_loop*` 永久自匹配**

这条已经踩过至少三次，今天又踩两次（一次导致误判"already running"，一次导致把自己的 SSH 会话 kill 掉）。
**唯一可靠做法：用 pidfile（`echo $$ > /var/run/dual-card-watch.pid`）+ `kill -0` 判断，完全不碰字符串匹配。**
`watch` 子命令已改用 pidfile，`up` 分支里的旧 `pgrep -f 'dual-card.sh watch_loop'` 仍留着（因为它在脚本内部调用，命令行不含该串时不会自匹配 —— 但只要有人从 shell 里手动跑 `dual-card.sh up`，那行也会自匹配）。

### 修复后的完整行为

| 场景 | 修复前 | 修复后 |
|---|---|---|
| STA 接口/phy 丢失（卡还在总线） | 拆总线 20 秒，**AP 消失** | 只重建 STA 接口 14 秒，**AP 完全不中断** |
| STA 卡真掉（USB disconnect） | 拆总线，AP 消失 | 同左（硬件限制，无法避免） |
| hostapd 自己退出 | watch_loop 重建 AP | 同左 |
| 板子重启 | 60-87 秒双卡就绪 | 同左 |

### 仍未解决的部分（诚实标注）

**STA 卡为什么会「接口丢失但卡还在总线上」—— 机制未查明。**

可能方向：
- `mt76x2u` 在 scan 时（`mcu_set_channel ch=1` 那批日志）内部状态出错，把 vif 掉了
- A-MSDU > 3072B 的 bulk OUT wedge 的轻量表现（卡还没崩，但驱动放弃了 vif）
- 当前 `mt76x2u.ko` md5 = `dc2fddcf260d0a6bf7160140ff4a3ebf`（239384 字节，**带调试打印**），既不是无补丁版（`773f10cf`）也不是 A-MSDU 补丁版（`1da8ccad`, 229472 字节）

**下一步**：部署真正的 A-MSDU 补丁版模块（限制 SS 下每 TID 的 A-MSDU 到 3039 字节），从源头减少 STA 卡抖动。但即使不修这个，"AP 不再跟着消失"已经解决了用户感受到的问题。

---

## A-MSDU 干净版模块构建 + 部署（2026-12-09 13:30-14:00）

### 构建：去掉调试打印，只留正式补丁

源码树 `/root/mt76-src` 里有 7 个文件被改，先分类再清理：

| 文件 | 改动 | 性质 | 处理 |
|---|---|---|---|
| `mt76x02_beacon.c` | +27 | 全是 `mt76bcnstat` 调试 | `git checkout` 恢复 |
| `mt76x02_usb_core.c` | +12 | 全是 `mt76bcnskip` 调试 | `git checkout` 恢复 |
| `mt76x02_util.c` | +116 | 922 RX过滤 + 922 MT_MAC_ADDR + 930 offchannel | 保留 |
| `mt76x2/usb.c` | +27 | 924 A-MSDU 3039 | 保留 |
| `mt76x2/usb_init.c` | +11 | 922 config_mac_addr_list | 保留 |
| `mt76x2/usb_mac.c` | +15 | 920 RxQ 等待 200→20 次 | 保留 |
| `mt76x2/usb_phy.c` | +36 | 921 skip_rf_cal（保留）+ 2 个 `mt76bwdbg` dev_info（删） | 手工删 dev_info |

清理后 diff：5 文件 195 行新增、0 调试。

编译（`clean → prepare → 覆盖 → compile`，OpenWrt 纪律）：

```
mt76x2u.ko       238840B  327e32b20d02633847432e7f5bba57c6
mt76x02-lib.ko   656112B  3cbcc413aaa079798c748af3244d5e59
mt76x02-usb.ko   145808B  edc81376cb838dbd01833b794ef308a0
mt76.ko         1159872B  02c760d45d12b8979dc146e60017fdca  (未变)
mt76-usb.ko      187800B  1e0fe264cc355b0e66ac03c8a3558d0a  (未变)
mt76x2-common.ko 227968B  147df4034493ad8306728ed98bd6b984  (未变)
```

**验证四项全过**：
- `mov w4, #0xbdf // #3039` ✓（A-MSDU 补丁编进去了）
- `this_module` = 0x280 = 640 ✓
- 调试关键词（`mt76bcnstat`/`mt76bcnskip`/`mt76bwdbg`/`mt76dbg`）= 0 ✓
- `mt76x2u_sta_add` 符号存在 ✓

**md5 前 12 位 `327e32b20d02` 正好等于仓库 `02-prebuilt/` 里记录的干净生产版。**

### 部署：3 个模块替换 + reboot

```
mt76x02-lib.ko   39eb9baa → 3cbcc413  （板子上原来是含 bcnstat 调试的版本）
mt76x02-usb.ko   e1a92a36 → edc81376
mt76x2u.ko       dc2fddcf → 327e32b2  （板子上原来是含 bwdbg 调试的版本）
```

备份在板子 `/root/ko-backup-133718/`。reboot 后 **89 秒全部就绪**（uptime 71s 时 IP 到手）。

### 15 分钟稳定性观察：前 8 分钟完美，第 8 分钟 AP 卡 USB 层挂掉

第一次观察脚本漏了 `time.sleep()`，31 次采样 5 秒跑完（uptime 只涨 5 秒），结论无效。修正后重跑：

```
t+0 ~ t+480s（前 8 分钟）：
  wwan=up  ap=up  cli=1  apid=5599  sig=-39~-47  usb+0  mcu+0   ← 完美

t+510s 起：
  ap=--（接口消失）  cli=0
t+570s 起：USB disconnect +1 → +4
```

**watch_loop 日志**：
```
13:49:13  watch: ap down (fail#0) -> rebuild
13:49:13  ap: skipped (phy phy3 已被 STA 占用，需 3-1.3 恢复才能真正双卡)
13:50:14  watch: ap down (fail#1) -> rebuild
13:51:14  watch: ap down (fail#2) -> rebuild
13:52:14  watch: ap still down (fail#4), backing off to 180s
```

### 真因：AP 卡（3-1.1）在 USB 传输层崩溃，不是驱动逻辑

```
[ 888.7] usb 3-1.1: reset SuperSpeed USB device number 7
[ 889.4] mt76x2u 3-1.1:1.0: probe with driver mt76x2u failed with error -110   ← ETIMEDOUT
[1008.2] usb 3-1.1: unable to get BOS descriptor set
[1008.2] usb 3-1.1: device firmware changed
[1008.2] usb 3-1.1: USB disconnect, device number 7
[1013.6] usb 3-1.1: device descriptor read/all, error -110
[1024.0] unable to read config index 0 descriptor/start: -71                    ← EPROTO
[1024.0] usb 3-1-port1: attempt power cycle
[1030.4] mt76x2u 3-1.1:1.0: ASIC revision: ffffffff                            ← 读到全 1
[1030.9] mt76x2u 3-1.1:1.0: probe with driver mt76x2u failed with error -110
```

**判据链**：
- `ASIC revision: ffffffff` = USB 读到全 1 = 通信完全断
- `device descriptor read/all, error -71` = 标准请求都失败
- `attempt power cycle` 由 USB 核心自己发起，**也失败了**
- 整控制器 `xhci-hcd.8/9.auto` unbind/bind 后，**3-1.1 连探测都没有**（端口上没设备）

**结论：卡已经从 USB 总线上掉了，且软件层无法拉回。`/sys/bus/usb/devices/3-1.1` 目录不存在。**

### 应急处置：把唯一幸存的卡（3-1.3）切回 STA

```
killall hostapd → iw dev wlan_ap del → iw phy phy9 interface add wwan0 type managed
ip link set wwan0 address 24:69:8E:14:A9:A7 → up
iw dev wwan0 connect SXIT_Teacher 5220 aa:b4:bb:8b:b3:dc
udhcpc → 172.16.190.124/17, default via 172.16.255.254
```

结果：板子自己**能上网**（代理 egress 69.8.140.87、ping 网关 0% 丢包），但**没有热点**。

`watch_loop` 后续尝试在 3-1.3 上建 AP（`13:56:45 ap: up phy=phy9`），但下一次 full-up 又把它切回 STA —— 优先级冲突，最终 `13:58:31 watch: ap still down (fail#6), backing off to 180s` 放弃。

### 这次故障与新模块的关系：无法判定

**支持"无关"的证据**：
- 前 8 分钟完全正常（新模块在跑）
- 故障指纹是 USB 传输层错误（`-110`/`-71`/`ASIC revision ffffffff`），不是驱动逻辑错误
- A-MSDU 补丁是**限制**长度（3039 < 3072），负载反而变小

**支持"有关"的可能**：
- 时间上吻合（部署后 10 分钟内）
- 之前板子上跑的是带调试打印的版本，射频路径略有不同

**无法回滚验证**：卡已经不在总线上，回滚模块也测不出来。

### 需要的物理操作

**第一步：断 hub 外接电源 10 秒再插回**（不是断板子电源 —— 记忆里记过 hub 外接供电后板子断电不等于卡断电）。

**第二步：如果还不行，把 AP 卡换到 hub 的另一个口**（3-1.2 或 3-1.4），排除端口损坏。

**第三步：如果换口也不行** —— 卡硬件损坏，需要换卡。

### 当前板子状态（2026-12-09 14:00）

```
uptime 1249s
phy 只有 phy10（3-1.3）
wwan0 = up, 172.16.190.124/17, 代理 69.8.140.87 ✓
无热点（AP 卡 3-1.1 物理缺失）
watch_loop pid=6899 在跑，已对 AP 重建退避到 180s
```

---

## AP 卡 USB 层崩溃 → 物理断电恢复，以及随后的三处加固（2026-12-09 14:00-14:15）

### A-MSDU 干净版模块部署后的第一轮观察：前 8 分钟完美，第 8 分钟 AP 卡崩

```
t+0   ~ t+480s   wwan=up ap=up cli=1 apid=5599 sig=-39~-47 usb+0 mcu+0   完美
t+510s 起        ap=-- (接口消失) cli=0
t+570s 起        USB disconnect +1 → +4
```

dmesg 决定性指纹（全部是 USB 传输层错误，**不是驱动逻辑**）：

```
[ 888.7] usb 3-1.1: reset SuperSpeed USB device number 7
[ 889.4] mt76x2u 3-1.1:1.0: probe with driver mt76x2u failed with error -110   ← ETIMEDOUT
[1008.2] usb 3-1.1: device firmware changed
[1024.0] unable to read config index 0 descriptor/start: -71                    ← EPROTO
[1024.0] usb 3-1-port1: attempt power cycle                                    ← USB 核心自己断电重试，失败
[1030.4] mt76x2u 3-1.1:1.0: ASIC revision: ffffffff                            ← 读到全 1
```

**软复位全部无效**：单设备 unbind/bind、整控制器 `xhci-hcd.8/9.auto` unbind/bind、
`/sys/bus/usb/drivers/usb/{unbind,bind}` —— 之后 `3-1.1` 连探测都没有，目录不存在。

### 用户物理断 hub 外接电源 10 秒后，AP 卡自行恢复

恢复后立刻确认：

```
3-1.1: 0e8d:7612 devnum=10 speed=5000   ← 回来了
3-1.3: 0e8d:7612 devnum=9  speed=5000
phy11 = STA (24:69:8e:14:a9:a7)
phy12 = AP  (90:de:80:4e:33:f8)
```

**这条再次印证记忆里的那条：hub 接了外接供电后，断板子电源 ≠ 断卡电源。**
必须断 hub 外接电（或拔卡自己），reboot 与软件 unbind 都救不回来。

### 加固一：`ap gave up` 后不再永久退出

原来 `watch_loop` 在 AP 连续失败 6 次后 `break` 退出，**之后就算卡回来了也永不恢复**
——本次就是这样：AP 卡 14:02 回来后，watch_loop 早在 14:01:45 就已经退出，热点一直没起来。

改成：

```diff
-                log "watch: ap gave up after $FAIL_AP failures (避免耗尽内核 file 句柄), stopping watchdog"
-                break
+                log "watch: ap gave up after $FAIL_AP failures, backing off to 600s (card may come back)"
+                FAIL_AP=0
+                COOL=600
```

**纪律**：任何自愈循环的「放弃」都应该是**降频继续看**，而不是退出进程。
退出的守护等于把设备变成「必须人工介入」，这对无人值守设备是最差的失败模式。

### 加固二：日志真正落到持久分区

之前只是把 `/var/log/dual-card.log` 做成指向 `/root/dual-card.log` 的符号链接 ——
但 **`/var/log` 自身在 tmpfs 上（`/tmp/log`），reboot 后整个目录重建，符号链接消失**，
日志又回到 tmpfs，重启即丢。

正确做法是**改脚本里的路径常量**：

```sh
LOG=/root/dual-card.log          # 原来是 /var/log/dual-card.log
hostapd -B -P ... -f /root/hostapd.log "$HAP_CONF"
setsid "$SB" run ... >/root/sing-box.log 2>&1
/etc/init.d/dual-card: ... up >>/root/dual-card.log 2>&1 &
```

**判据**：`readlink -f /var/log` 指向 `/tmp/log` 时，任何「往 /var/log 写并期望持久化」的做法都是错的。

### 加固三：日志模块的日志级别问题

`hostapd -f /root/hostapd.log` 在没有任何 WARN 级事件时文件是 0 字节 ——
这不是没写，是 hostapd 默认只记 WARN+。要看到 association/deauth 级别的记录，
得在 conf 里加 `logger_syslog_level` 或命令行加 `-d`（代价是巨量输出）。
本次 0 字节恰好说明**没有 deauth 事件**，是好事。

### 当前状态（2026-12-09 14:05）

```
uptime 1635s
phy11 (STA) / phy12 (AP)   两张卡都在
wwan0 = up, 172.16.190.124/17, 代理 69.8.140.87
wlan_ap = up, ch149 40MHz, 客户端 1
hostapd = 20004   watch_loop = 20875
模块: mt76x02-lib 3cbcc413 / mt76x2u 327e32b2（A-MSDU 3039 补丁 + 零调试）
```

---

## 2026-12-09 14:40-15:00：热点反复消失的真因是「xHCI 控制器死亡」，已做拓扑级加固

### 一、这次看到的故障链（不是 hub 掉口，也不是驱动逻辑）

四十分钟内控制器死了 4 次，每次两张卡一起消失：

```
[ 2998.29] xhci-hcd xhci-hcd.9.auto: xHCI host not responding to stop endpoint command
[ 2998.29] xhci-hcd xhci-hcd.9.auto: xHCI host controller not responding, assume dead
[ 2998.29] xhci-hcd xhci-hcd.9.auto: HC died; cleaning up
[ 3705.64] （同上）
[ 3784.52] （同上，紧随 3779 对 3-1.1 的 reset）
[ 4227.15] （同上）
```

关键判据（与以前所有故障都不一样）：

| 观察 | 含义 |
|---|---|
| `HC died; cleaning up` + 之后 `/sys/bus/usb/devices/3-1.x` 全消失 | 死的是**控制器**，不是某张卡；同一控制器上的设备全部掉线 |
| `tx urb failed: -71` 共 622 次，**全部来自 3-1.1（AP 卡）**，3-1.3 零次 | 触发源集中在 AP 卡的 bulk OUT 端点（EPROTO） |
| 死亡前 40 分钟 dmesg 完全空白（只有 page_pool 重试） | SS 链路是**静默**死的，驱动直到下一次 stop-endpoint 命令才发现 → 命令超时 → 判定 HC 死亡 |
| 14:48:22 `watch: sta not connected` 早于 14:48:29 的 HC died 7 秒 | 卡先半死（链路层），随后的重连操作把控制器拖死 |
| 软件 recover（unbind/bind 两个控制器）能救回来 | 卡本身没坏到需要断电；这次不需要拔 hub 电源 |

**结论**：MT7612U 在这套 SS（SuperSpeed）链路 + VL817 hub 组合下会静默丢链路；一旦丢链路，
任何一次 URB/端点操作都会让 xhci 的 stop-endpoint 命令超时，内核直接判控制器死亡。
**两张卡在同一个控制器上 = 一张卡出事，热点必然跟着消失。**

### 二、已落地的加固（脚本 v3，`03-board-scripts/dual-card.sh` 649 行）

1. **角色路径可配置 + 支持板载 USB2 口**
   ```sh
   USB_AP_PATTERNS="1-1 -1.1"   # 优先板载 USB2.0（HS + 独立控制器 8.auto），其次 hub 第 1 口
   USB_STA_PATTERNS="-1.3"
   ```
   `phy_by_any` / `usb_dev_present` 按片段遍历匹配（**不要**直接拼 `/sys/bus/usb/devices/$片段`，
   片段不是设备名 —— 初版就这么写错，删接口时被误判成「卡掉了」，把好好的 AP 也拆了，实测抓到）。

2. **xhci_recover 支持只复位一个控制器**
   ```sh
   xhci_recover xhci-hcd.9.auto     # 只拆 STA 那个；AP 若在 8.auto 上完全不受影响
   ```
   拿不到锁/控制器不在绑定列表时安全跳过，不会把空字符串写进 unbind。

3. **拓扑缓存 `/root/dual-card-topo.conf`**
   卡掉线后 `/sys` 里查不到它，所以每次成功建好接口时记 `ROLE=控制器`（`ctrl_of_phy` 从
   `/sys/class/ieee80211/phyN/device` 反解），watch 恢复时按缓存只拆该拆的那个。

4. **watch_loop 分支重写**
   - STA 接口丢失但**卡还在总线** → 只重建 STA 接口（AP 完全不动）
   - STA 卡真掉 → 只复位 STA 的控制器 → 重建 STA；AP 若还 up 就**不碰它**（日志 `ap still up -> keep it`）
   - AP 掉且卡不在总线 → 只复位 AP 的控制器（每轮只试一次，避免狂拆）

### 三、验证（都在板上真跑的）

```
① 删 wwan0（卡仍在总线）：
   14:54:09 watch: sta missing (fail#0) but card ALIVE -> rebuild STA only (AP untouched)
   14:54:25 sta: connected ... ip=172.16.190.124
   hostapd PID 14828 全程未变（连抓 8 次），AP operstate 一直 up
② usb_dev_present 单元验证：STA-PRESENT / AP-PRESENT（修复前恒 ABSENT）
③ sh -n 通过，md5 f486344284756b4636e7f159019f1a21，纯 LF，CR 行 = 0
```

### 四、还没做的一步（需要插拔一次）

> **把 AP 卡（hub 第 1 口那张，MAC 90:de:80:4e:33:f8）拔下来，插到板子自己的 USB2.0 口**
> （黑色那个，不是蓝色 USB3），插好回一句，我再跑 `dual-card.sh up`。

理由：板载 USB2 口是 **HighSpeed + 独立控制器 `xhci-hcd.8.auto`**。这样
- AP 卡不再走 SS（历史数据：HS 路径稳定，SS 路径静默丢链）
- AP 与 STA 分属两个控制器：任一张卡把控制器搞死，**另一张的热点/上网不受影响**，
  watch 只复位出事那一个控制器（脚本已支持）

预期：AP 变成 480Mbps 链路（对 70Mbps 校园网出口和局域网投屏都够），热点不再随 STA 抖动消失。
若挪到 USB2 口后 AP 卡仍反复掉（`probe failed -110` / `ASIC revision ffffffff`），才能判定是卡本身损坏，
届时选择：换卡、或退回「单卡 AP+STA」。
---

## 2026-12-09 15:05-15:15：硬件现实修正 + 两个真实修复（控制器漏绑自愈、NO_LPM）

### 0. 先纠正上一节写错的地方

上一节写「把 AP 卡插到板载 USB2.0 口」——**这台机器没有第二个 USB 口可用**。
实际硬件：NanoPi R3S 只有 1 个 USB-A，插的是微雪 4 口 USB3.0 hub（VL817，`2109:0817`），
两张 MT7612U 都挂在它下面。所以「两卡分属不同 xhci 控制器」这条路在本机**做不到**。

### 1. 实测否掉「关掉 SS 半边，让卡自己落到 HS 半边」

```
基线: 3-1.1/3-1.3 speed=5000, 2-1.x 空
echo 0 > /sys/bus/usb/devices/3-1/authorized     # 只关 SS 半边 hub
t+3/6/9/12s:  3-1.x = 空   2-1.x = 仍然空
```

**结论**：SS 设备丢掉 SS 链路后**不会**自动用它自己的 HS 半边重新枚举（与 2026-11-29 的结论一致）。
想强制 HighSpeed 只能物理层解决：USB2-only（4 芯）A-A 线，或串一个 USB2 hub。

### 2. 真实 bug：xhci_recover 被打断会留下「控制器漏绑」，之后永远救不回来

15:07 实际发生过一次：手动 `recover` 与看护的 `recover` 撞车，其中一次执行到
`unbind` 之后被杀（ssh 通道关闭发 SIGHUP），`xhci-hcd.9.auto` 停在 unbind 状态。
之后：
- `ls /sys/bus/platform/drivers/xhci-hcd/` 里只有 `8.auto`；
- 所有 `recover` 都以「控制器不在绑定列表」为由跳过（新加的 scoped 保护反而挡住自愈）；
- 两张卡彻底消失、phy 为空，看起来像硬件挂了。

**修法**：新增 `ensure_ctrl_bound()`
```sh
# /sys/bus/platform/devices/ 里有、但不在 drivers/xhci-hcd/ 下 = 漏绑
for _d in $(ls /sys/bus/platform/devices/ | grep -E '^xhci-hcd\.[0-9]+\.auto$'); do
    [ -d "/sys/bus/platform/drivers/xhci-hcd/$_d" ] || echo "$_d" > .../bind
done
```
调用点三处：`up` 里（xhci_recover 之前）、`watch_loop` 每轮开头、`xhci_recover` 结尾；
另加手动子命令 `dual-card.sh bind`。

**实测**：人为 `echo xhci-hcd.9.auto > .../unbind` → `dual-card.sh bind`
→ 日志 `xhci: xhci-hcd.9.auto 处于泄漏的 unbind 状态 -> 重新 bind` → 两卡回来、phy=2。

### 3. NO_LPM：先纠正一个普遍传错的字母，再落地

查本机内核源码 `drivers/usb/core/quirks.c`（6.12.112）里的字母表：

```
a STRING_FETCH_255   b RESET_RESUME      c NO_SET_INTF     d CONFIG_INTF_STRINGS
e RESET              f HONOR_BNUMINTERFACES  g DELAY_INIT  h LINEAR_UFRAME_INTR_BINTERVAL
i DEVICE_QUALIFIER   j IGNORE_REMOTE_WAKEUP  **k NO_LPM**  l LINEAR_FRAME_INTR_BINTERVAL
m DISCONNECT_SUSPEND n DELAY_CTRL_MSG    o HUB_SLOW_RESET  p SHORT_SET_ADDRESS_REQ_TIMEOUT
```

**网上流传的「b = NO_LPM」在 6.12 是错的**（b 是 RESET_RESUME）。原机上的
`0e8d:7612:jf` 只有「忽略远程唤醒 + 强制 bNumInterfaces」，**LPM 从来没关过**。

已改为 `0e8d:7612:jfk 05e3:0626:j 2109:0817:jo`（两张卡 NO_LPM；hub 加 HUB_SLOW_RESET），
并写进脚本 `up` 里、放在 `xhci_recover` **之前**（quirk 在枚举时生效，晚写等于这轮白费）。

### 4. 当前状态与观察

```
15:11:32 up=5617 hc=4 tx=622 rs=52 ap=up wwan=up sp1=5000 sp3=5000
脚本 md5 c40f49e93bc957b785287ef659c0fdcd（682 行）
监控：/root/usb-stab.sh → /root/usb-stab.log，每 30 秒一行
      （up / hc / tx / rs / ap / wwan / cli / apid / speed×2）
```

判读规则：跑 30-60 分钟后看 `hc`（HC died 累计）与 `apid`（hostapd PID）是否变化。
`hc` 增量 0 且 apid 不变 = NO_LPM 有效；`hc` 仍在涨 = LPM 不是主因，只能上 USB2 线/hub。

### 5. 下一步（按性价比）

1. **USB2-only（4 芯）A-A 线**一根：把 AP 卡接到 hub 任意口 → 卡以 HS 枚举成 `2-1.1`，
   脚本 `-1.1` 模式直接认，不用改配置。这是本机拿到 HighSpeed 最便宜的方式。
2. 或 **USB2 hub**（4 口，二十来块）插在 4U hub 下，两张卡都插它 → 两张都 HS。
3. 单口机器上「控制器隔离」无法实现，所以不要再往这个方向花时间。
---

## 2026-12-09 15:25-15:40：软件层面还能做什么（GitHub 调研结论）

### 1. 上游权威结论（openwrt/mt76#405，94 条评论，已合并修复）

- 维护者 **neheb**：「the reason disabling SG fixes this is because SG also enables TX A-MSDU.
  **Disabling TX A-MSDU without disabling SG also fixes this**」→ 提交了
  `MT76X2U_SS_MAX_AMSDU_LEN (3072-22-11)` 的补丁（就是我们已编进 `mt76x2u.ko` 的 924）。
- 另一位维护者 LorenzoBianconi 认为是 **控制器/固件层**问题，不是驱动：
  RPi 那边给了 xhci 补丁（我们平台用不上）。
- 社区实测结论分裂：`disable_usb_sg=1` 对一部分人有效、对另一部分无效；
  多人的最终结论是「**只有换到 USB2 口才行**」；还有人换卡（mt7921u）解决。
- openwrt/mt76#687 同样结论：`alanswanson` —— disable_usb_sg 只是偶发有效，
  「The only solution is to plug it into a USB2 port」。
- kernel bugzilla **202541**（`https://bugzilla.kernel.org/show_bug.cgi?id=202541`）
  是这条的原始 bug（本机直连该站 TLS 不通，只能从 issue 引用里拿到结论）。

**对本机的意义**：网上没有「不用 USB2 就能稳定」的成熟方案。
我们已经处在别人尝试过的上限上（SG 关闭 + A-MSDU 3029/3039 限制），
剩下能做的只有「把可能的触发面继续压小」并用数据验证。

### 2. 本机核查出的两个前提事实（会影响判断）

① **`disable_usb_sg=1` 其实从 11-29 就生效了**：`/etc/modules.d/99-mt76-sg.conf`
   写着 `mt76-usb disable_usb_sg=1`（文件日期 Nov 29），当前
   `/sys/module/mt76_usb/parameters/disable_usb_sg` = **Y**。
   所以今天那些 `tx urb failed: -71` 是**在 SG 关闭状态下**发生的 →
   「关 SG 就没事」这条在本机不成立，A-MSDU 也不是今天故障的全部原因。

② **`hostapd -f /root/hostapd.log` 根本没写文件**：实测该文件 mtime 停在 13:39、
   内容只有两行旧记录；而 logread 里却有完整的 `authenticated / associated /
   key handshake completed`。**hostapd 的日志走 syslog（tmpfs），不走 -f 文件**。
   → 之前 STATE 里「hostapd.log 是 0 字节说明没有 deauth」的说法要改：
   那个文件永远是空的，看 deauth 必须 `logread | grep hostapd`（但 logread 在
   tmpfs，重启即丢）。

③ **不能用 `tx_packets` 判 beacon**：实测空闲 AP 60 秒 `tx_packets` 只涨 0~3，
   而客户端仍能连上（15:08、15:12 各有一次 complete handshake）。
   beacon 走 `mt76x02_write_beacon` 直接进硬件队列，不计入 netdev 统计。
   （曾写过一个「tx 不涨就重启 hostapd」的看护分支，属于误判，已删除。）

### 3. 本轮新增的软件开关（都可逆、都不需要 USB2）

| 开关 | 位置 | 作用 | 状态 |
|---|---|---|---|
| `usbcore.quirks=0e8d:7612:jfk` | `dual-card.sh up` 持久化 | **k = NO_LPM**（6.12 字母表；b 是 RESET_RESUME） | 已生效 |
| `...:2109:0817:jo` | 同上 | hub 加 HUB_SLOW_RESET | 已生效 |
| `usb3-port1/usb3_lpm_permit=0` | `/sys/bus/usb/devices/usb3/3-0:1.0/` | 根端口 U1/U2 全关（来源 rpi#5060 的做法） | 已生效（reboot 后需重设） |
| hub/两卡 `power/control=on` | sysfs | 禁止自动挂起 | 已生效（reboot 后需重设） |
| AP 改 **HT20** | `ht_capab=[SHORT-GI-20]` | 不触发 hostapd 的 HT_SCAN（mt76x2u 5G scan 不可靠，扫不回来就永远不开 AP） | 已生效，ch149 20MHz |

### 4. 还能试的（按成本排序，都不需要动硬件）

1. **彻底关掉 A-MSDU**：把 `mt76x2u_sta_add` 里的 `max_tid_amsdu_len` 从 3039 改成 **1**
   （mac80211 的 `min()` 会让每个 TID 的 A-MSDU 上限变成 1 字节 → 实际不聚合）。
   需要重新编译模块（约 30-40 分钟，构建树现成）。这比 3039 更彻底，但会牺牲一点吞吐。
2. **AP 再降到 20MHz no-HT**（去掉 `ieee80211n=1`）：彻底没有 A-MSDU/A-MPDU。
   一行配置，代价是速率降到 ~25Mbps（校园网出口 70Mbps，会成瓶颈）。
3. **收小 TX 队列深度**（`mt76x02` 的 `ndesc` / `MT_TX_RING_SIZE`）：减少同时在飞的 URB，
   降低把 bulk OUT 打挂的概率；需要改驱动重编。

### 5. 当前状态

```
脚本 md5 ec6e41a899dec03c6525929b07e7b9c4（705 行）
AP: ch149 20MHz HT20, hostapd pid 11160 → 11160（未再重建）
STA: wwan0 up 172.16.190.124
watch: 11444
hc=4 tx=622（15:11 之后无新增）
```
---

## 2026-12-09 15:40-15:45：按要求恢复 HT40，并把 USB 稳定性设置做成自动重放

### 1. AP 恢复 40MHz（用户明确要求不要动 40MHz）

`ht_capab=[HT40+][SHORT-GI-20][SHORT-GI-40]` 已还原，实测：

```
ch149 (5745 MHz), width: 40 MHz, center1: 5755 MHz
手机 station: signal -49 dBm, tx 300 Mbps / rx 162 Mbps, 40MHz short GI
```

上一轮改 HT20 的理由（hostapd 的 HT_SCAN 依赖不可靠的 5G scan）保留在注释里，
但**处理办法改成「重启 hostapd」，不是降带宽**——scan 卡住属于启动失败，重来一次即可。

### 2. USB 稳定性设置不再靠手工，已做成函数 `apply_usb_stability()`

```sh
apply_usb_stability() {
    # ① 根端口 U1/U2 全关（rpi#5060 的做法）
    for _p in /sys/bus/usb/devices/usb3/*/usb3-port* ...; do echo 0 > "$_p/usb3_lpm_permit"; done
    # ② hub 与两卡禁止自动挂起
    for _d in ...; do echo on > "$_d/power/control"; done
}
```

调用点：**`xhci_recover` 结尾**（每次重新枚举后，设备实例是新的，power/LPM 会复位，
必须重做）+ 手动子命令 `dual-card.sh usb`。
另：设备级 NO_LPM（`usbcore.quirks` 的 `k`）已在 `up` 里持久化。

实测 `dual-card.sh usb` 输出：
```
lpm=0 3-1=on 3-1.1=on 3-1.3=on
```

### 3. 3 分钟带载采样（手机在线，conntrack 1265 → 496 条）

```
15:42:14 hc=4 tx=622 rs=52 cli=1 apid=13297 wwan=up conn=1265
15:42:45 hc=4 tx=622 rs=52 cli=1 apid=13297 wwan=up conn=947
15:43:15 hc=4 tx=622 rs=52 cli=1 apid=13297 wwan=up conn=770
15:43:45 hc=4 tx=622 rs=52 cli=1 apid=13297 wwan=up conn=655
15:44:16 hc=4 tx=622 rs=52 cli=1 apid=13297 wwan=up conn=522
15:44:46 hc=4 tx=622 rs=52 cli=1 apid=13297 wwan=up conn=496
```

**hc / tx / apid 全部零变化**，客户端一直在。样本太短（3 分钟）还不能下结论，
需要 ≥30 分钟；继续用 `/root/usb-stab.log`（30 秒一行）判读。

### 4. 脚本

```
md5 b94044e89afd892b69e6838872a959dd（728 行，含 apply_usb_stability + usb 子命令）
备份 /root/dual-card.sh.bak-usbstab-*
```
---

## 2026-12-11 全断网事故：AP 卡让 xHCI 控制器猝死 → 用「禁用 USB3 端口」强制 HighSpeed 解决

### 现象（用户原话）

> 今天早上起来发现自己网用不了了，开始是无互联网连接，之后 AP 也不发了，这边网看不到了。

### 现场：重启循环 + USB 完全枚举不上

```
boot-history：12-10 18:05 起的 5 分钟内重启 6 次（间隔 20~144 秒）
link-events ：12-11 12:46:24 REBOOT（上次运行了 286 分钟）
当前       ：phy 空 / wwan0 MISSING / wlan_ap MISSING / USB 设备表只剩 root hub
```

### 根因：AP 卡（3-1.1）的 SuperSpeed 接口让 xhci-hcd.9.auto 在枚举后 5 秒猝死

每次控制器复位后的固定剧本（实测 7 次，一模一样）：

```
168.0s  xhci-hcd.9.auto: 重新注册 bus 3
168.3s  2-1 hub 枚举（4 端口）
168.6s  3-1 hub 枚举（4 端口）
169.2s  usb 3-1.1: new SuperSpeed USB device number 3     ← AP 卡
169.4s  mt76x2u 3-1.1:1.0: ASIC revision: 76120044         ← 卡本身识别正常
174.8s  xhci-hcd.9.auto: xHCI host not responding to stop endpoint command
174.8s  xhci-hcd.9.auto: HC died; cleaning up              ← 5 秒后控制器死亡
174.8s  usb 2-1: USB disconnect / usb 3-1: USB disconnect  ← hub 和两张卡一起掉
```

**注意：`tx urb failed` = 0**。这次和 12-09 那次不同 —— 12-09 是 622 次 tx urb failed 后 HC died；
这次是**枚举阶段直接把控制器弄死**，比之前更早期、更彻底。

watch_loop 每次 recover 都会重演，形成「复位 → 枚举 → 5 秒崩 → 复位」的死循环，
这就是用户看到的「先是没网，然后 AP 也没了」。

### 解法：禁用 USB3 root hub 的 port1，把整个 hub 压到 USB2 半边

**关键洞察：pitfall 不在驱动、不在卡、在端口层。**

```sh
echo 1 > /sys/bus/usb/devices/3-0:1.0/usb3-port1/disable
```

效果（实测）：

| 指标 | 禁用前 | 禁用后 |
|---|---|---|
| HC died | 5 分钟内 7 次 | **0**（22 分钟观察 + 一次完整重启后仍为 0） |
| USB 速度 | SuperSpeed 5000（但 5 秒崩溃） | **HighSpeed 480（稳定）** |
| 两张卡 | 枚举不上 | `2-1.1` / `2-1.3` 都正常，`phy` 稳定 |
| 客户端 | 0 | **2 个，协商 526~585 Mbps（VHT80 NSS2）** |
| 吞吐 | — | wwan0 rx 321MB → wlan_ap tx 318MB（正常转发） |
| 开机到可用 | 起不来 | **51 秒**（13:14:13 内核 → 13:15:04 watch start） |

**为什么这个方案成立**：一个 USB3 hub 在 Linux 里枚举成两个逻辑设备
（USB2.1 半边 `2-1` + USB3.1 半边 `3-1`），两者共享同一组物理端口。
禁掉 USB3 root hub 的 port1 等于告诉内核「别在这条 SS 链路上枚举」，
设备自动落到 USB2 半边 —— 这正是 11-29 老结论里「唯一低成本的稳定路径是物理强制
HighSpeed」的**软件实现**，不需要换线、不需要拔卡。

### 固化：写进 `xhci_recover` 的 bind 之后

```sh
    for x in $XHCI; do
        echo "$x" > /sys/bus/platform/drivers/xhci-hcd/bind 2>/dev/null
    done

    # ---- 强制 USB2 / HighSpeed（2026-12-11）----
    # bind 之后必须极快执行（AP 卡枚举到崩只有 ~0.55 秒窗口）
    _pi=0; _pdis=""
    while [ "$_pi" -lt 20000 ]; do
        for _d in /sys/bus/usb/devices/*/usb3-port1/disable; do
            [ -e "$_d" ] || continue
            if [ "$(cat "$_d" 2>/dev/null)" = "0" ]; then
                echo 1 > "$_d" 2>/dev/null && _pdis="$_d"
            fi
            break
        done
        [ -n "$_pdis" ] && break
        _pi=$((_pi + 1))
    done
    if [ -n "$_pdis" ]; then
        log "usb: disabled usb3-port1 -> force USB2/HighSpeed ($_pdis)"
    else
        log "usb: WARN could not disable usb3-port1 (AP card may kill xhci again)"
    fi
```

**为什么必须在 `xhci_recover` 里而不是开机脚本里**：每次 `unbind/bind` 都会销毁
USB 设备对象树，`disable` 状态被重置为 0。所以任何一次 recover 之后都必须重新禁一次。

**抢速度窗口有多窄**：hub 枚举（188.6s）→ AP 卡枚举（189.2s）只有 **0.55 秒**。
用 shell glob 轮询（无 sleep）能在 1 秒内抓到；用 `sleep 1` 就来不及。

### 顺带发现：强制 USB2 之后 VHT80 变得可用

之前（12-06 的结论）VHT80 会让硬件不发 beacon，所以一直跑 HT40。
现在走 USB2 之后，AP 跑 **ch149 / 80 MHz**，两个客户端协商
`585 Mbps` 和 `526.6 Mbps`（VHT-MCS 7/6 80MHz NSS2），`tx_packets` 正常增长，
客户端能连、能上网（wwan0 rx → wlan_ap tx 字节数对得上）。

**推测**：12-06 那次 VHT80 不发 beacon 很可能也是 SuperSpeed 路径的问题
（VHT80 的高吞吐触发了 SS bulk OUT 的某个边界），不是 VHT80 本身。
**这条待后续单独验证，先不写死在文档结论里。**

### 带宽评估

两张卡共享 USB2 HighSpeed 480Mbps（实际可用约 320Mbps / 40MB/s）：

- 校园网出口 ~70 Mbps → **有 4 倍余量**
- 两个客户端同时跑 VHT80，各自协商 500Mbps+，但实际受 USB 限制约 35MB/s
- 实测 22 分钟内转发 318MB，无重传风暴、无 `tx urb failed`

### 仍未解决

1. **开机到可用 51 秒**，其中 `xhci_recover` 占 ~15 秒（`sleep 8` 等 USB 释放 + phy 轮询 6 秒）
2. **`usb3-port1/disable` 是内核内存态**，每次 unplug/replug hub 都会重置 —— 目前靠
   `xhci_recover` 每次重新禁用来覆盖，但如果 hub 自己掉线重枚举（不是控制器 unbind），
   可能会有一段时间失控。可以考虑加一个 udev/hotplug 钩子兜底。
3. **AP 卡（3-1.1）的 SS 接口已确认损坏**，本次是绕过而不是修复。换一张新卡
   或换一个对电流阶跃更耐受的 hub 才能彻底恢复 SuperSpeed（但 ≤480Mbps 对当前出口够用，
   没有实际收益）。

---

## 2026-12-11 第二轮：真正提速（BBR 部署 + 带宽瓶颈定性）

### 用户要求

> 绕了与特性 你修吧 顺便提升下网速 vht80 只有 71mbqs 太抽象了

### 发现 1：BBR 从来没跑起来过（配置写了但模块不存在）

```
/etc/sysctl.conf:  net.ipv4.tcp_congestion_control=bbr     ← 写了
实际运行:           cubic                                  ← 从没生效
tcp_available:     reno cubic                             ← 没有 bbr
/lib/modules:      277 个 .ko，没有 tcp_bbr.ko             ← 内核根本没编
sysctl -p:         write error: No such file or directory  ← 写不进去（不中断，静默）
```

**判据链**：`available` 里没有目标算法 → 模块没加载；`find /lib/modules -name "*bbr*"` 空 → 内核没编；
`sysctl -p` 报 `write error: No such file or directory`（是 ENOENT 不是 EINVAL）→ 内核不认识这个值。

### 解法：从构建树直接取现成的 .ko（不重编）

```sh
# 同版本构建树里已经编好了
build_dir/target-aarch64_generic_musl/linux-rockchip_armv8/
  linux-6.12.112/net/ipv4/tcp_bbr.ko          # 100648 B, md5 ffc0e807bc1f8ad1b84b300195a20874
```

三条判据全满足：内核版本 `6.12.112` 一致、`CONFIG_TCP_CONG_BBR=m`（是模块）、`insmod` 返回 0。

固化：
```
/etc/kmod/tcp_bbr.ko                        # overlay 持久分区
/etc/init.d/load-bbr                        # START=10，insmod + 写 default_qdisc/cc
/etc/rc.d/S10load-bbr -> ../init.d/load-bbr
```

**注意 busybox 没有 `tc`**（`ash: tc: not found`）：
- `net.core.default_qdisc=fq` 只影响新建 qdisc，现有接口不会变
- 想换现有接口的 qdisc 必须 `tc qdisc replace`，没有 tc 做不到
- **BBR 没有 fq 也能工作**（失去 pacing，实测数据正常），不必强求

### 发现 2：瓶颈是校园网 per-flow 限速，不是 VHT80 也不是 USB

分层实测（板子自身，40MB 单流）：

| 场景 | 结果 |
|---|---|
| 单流 20MB（cubic） | 32 / 55 / 67 Mbps |
| 单流 40MB（cubic） | 67 / 55 / 55 Mbps |
| 单流 40MB（bbr） | 50 / 68 / 55 Mbps |
| 4 并发 80MB（cubic） | 91 Mbps |
| 4 并发 80MB（bbr） | **111 Mbps** |

**单一流封顶 55-71Mbps，多流可叠加到 111Mbps → 典型 per-flow 限速，任何拥塞控制都突破不了。**

同时刻客户端协商 `780 Mbps VHT-MCS 9 80MHz NSS2` —— 与实际 111Mbps 差 7 倍。
**三个带宽数必须分开看**：无线协商 780 / USB2 实际 320 / 出口 111，取最小值决定体验。

### 发现 3：AP 带宽档位对吞吐无影响（USB2 不争抢时）

| 档位 | 客户端协商 | STA rx |
|---|---|---|
| L0 80MHz | 702 Mbps | 200 Mbps |
| L1 40MHz | 300 Mbps | 300 Mbps |
| L2 20MHz | 144 Mbps | 270 Mbps |

**结论：AP 80MHz 协商 866Mbps 虽然超出 USB2 320Mbps，但出口只有 111Mbps，2.9 倍余量，不构成瓶颈。**
保留 80MHz（用户要的 VHT80 体验），不降级。

### 一个自己造的故障（已修）

为测代理速度用 `export http_proxy=http://127.0.0.1:1082` 打 sing-box。
**1082 是 tproxy 目标端口不是 socks inbound** → 出站又被导回自己 → 无限嵌套 → fd 打满 4095 →
`socket: too many open files`，代理短暂瘫痪。

修法：`killall -9 sing-box` → 确认 5353 端口空 → `sh /etc/dual-card.sh sbin` 重启。
恢复验证：`grep -c "69.8.140.87" /proc/net/nf_conntrack` = 15 条（含 ESTABLISHED + 532KB 传输）。

**纪律：不知道端口协议时，先 `netstat -ltnp` 看谁在听 + 查 config 的 inbound tag，不要拿 http_proxy 乱试。**

### 最终状态

```
wwan0/wlan_ap/br-lan 全 up       IP 172.16.190.124/17
AP ch149 80MHz                   客户端 2（780 / 360 Mbps）
cc=bbr  available=reno cubic bbr  tcp_bbr 模块已加载
load-bbr 开机自启 S10/K90         HC died=0
USB 2-1.1/2-1.3 = 480/480        port_disable=1
到 VPS 连接 15 条                 代理正常
单流 55-71 Mbps                  4并发 111 Mbps
```

---

## 2026-12-12「又无互联网连接」：不是板子坏了，是 NCSI 探测被 DNS 劫持搞坏

### 现象与第一手事实

用户报「咋又那个无互联网连接了」。上板一查 **板子完全正常**：

```
wwan0  up  172.16.190.124/17
STA    连 SXIT_Teacher -45dBm, 300/400Mbps
网关 / 223.5.5.5 / 8.8.8.8  ping 全部 0% 丢包
校园网认证 probe-ok
sing-box 在跑，19 条到 VPS 的连接
```

**板子 uptime 133 秒 —— 用户已经手动重启过一次，没用**（因为问题不在这）。

### 关键：板子 9.8 小时零崩溃，强制 USB2 方案是有效的

boot-history + link-events 还原的时间线：

```
12-11 13:36  启动
12-12 05:33  启动（跑到 15:23，uptime 35406s = 9.8 小时）
             本次启动：HC died=0 / txurb=0 / mcu=0 / port_disable=1
             期间 AP_CLIENT 正常进出（11:48 / 12:38 / 14:46 / 14:57）
12-12 15:23  用户手动重启（86s 前）
```

**9.8 小时零 `HC died`、零 `tx urb failed` —— 12-11 那个「禁用 usb3-port1 强制 USB2」的方案站住了。**

### 真凶：`www.msftconnecttest.com` 被 DNS 劫持到板子自己，返回 404

从电脑侧测：

```
DNS 解析     baidu/qq/github 全部正常
http://www.baidu.com                            -> 200 (69ms)
http://www.msftncsi.com/ncsi.txt                -> 200  「Microsoft NCSI」
http://www.msftconnecttest.com/connecttest.txt  -> 404  ← Windows 10/11 判「有无互联网」看这个
```

**Windows 的 NCSI 规则**：`connecttest.txt` 必须返回 200 + 以 `Microsoft Connect Test` 开头，否则判定「无 Internet」（任务栏带感叹号）。

查根因：

```
nslookup www.msftconnecttest.com 127.0.0.1  ->  192.168.1.1
```

`dhcp.@dnsmasq[0].address` 里有 18 条 captive portal 探测域名被劫持到板子 IP（校园网 Portal 绕过时代的遗留）：

```
/www.msftconnecttest.com/192.168.1.1    ← Windows 罪魁
/dns.msftncsi.com/192.168.1.1
/connect.rom.miui.com/192.168.1.1       ← 小米
/clients3.google.com/192.168.1.1        ← Android
/connectivitycheck.gstatic.com/192.168.1.1
/captive.apple.com/192.168.1.1          ← iOS
/conn1.oppomobile.com/192.168.1.1 ...   ← OPPO / 华为 / vivo
```

**这些域名现在全部直连超时**（实测 6 个全 `超时/不通`）—— 校园网把探测域名也墙了（Portal 机制的一部分）。所以不能简单删劫持，必须**让板子对每个探测路径返回各平台期望的响应**。

### 修复：三种响应，覆盖全部平台

| 请求 | 期望 | 实现 |
|---|---|---|
| `www.msftconnecttest.com/connecttest.txt` | 200 + `Microsoft Connect Test` | 静态文件 `/www/connecttest.txt` |
| `dns.msftncsi.com` (DNS only) | 解析到 `131.107.255.255` | **删掉劫持**，让它走真实解析（微软 IP，Windows 认这个） |
| 各家 `/generate_204` | **204 No Content** | uhttpd `error_page` + CGI |
| `captive.apple.com/hotspot-detect.html` | 200 + 含 `Success` 的 HTML | 静态文件 `/www/hotspot-detect.html` |

**关键点：静态文件只能返回 200，做不到 204。** Android 的 `generate_204` 严格要求 204，返回 200 会被判成 captive portal。

解法是用 uhttpd 的 `-E`（404 错误页处理器）：

```sh
# /www/cgi-bin/probe204  —— 所有 404 都变成 204
#!/bin/sh
printf "Status: 204 No Content\r\n\r\n"

# uhttpd 的 init 脚本里有：
#   append_arg "$cfg" error_page "-E"
uci set uhttpd.main.error_page="/cgi-bin/probe204"
uci commit uhttpd
/etc/init.d/uhttpd restart
```

注意 `/www/hotspot-detect.html` 是真实文件、不会 404，所以不经过 `-E`，两者可以共存。

### 验收（Windows 视角，DNS 劫持生效时都打到板子）

```
www.msftconnecttest.com/connecttest.txt          HTTP=200 size=22   「Microsoft Connect Test」
connect.rom.miui.com/generate_204                HTTP=204 size=0
clients3.google.com/generate_204                 HTTP=204 size=0
connectivitycheck.gstatic.com/generate_204       HTTP=204 size=0
conn1.oppomobile.com/generate_204                HTTP=204 size=0
wifi.vivo.com.cn/generate_204                    HTTP=204 size=0
connectivitycheck.platform.hicloud.com/generate_204  HTTP=204 size=0
captive.apple.com/hotspot-detect.html            HTTP=200「Success」

Windows: IPv4Connectivity = Internet
实际上网: baidu 200 / google 200（走代理 2.3s）
```

### 持久化

| 文件 | 位置 | 重启后 |
|---|---|---|
| `/www/connecttest.txt` | overlay | 保留 |
| `/www/hotspot-detect.html` | overlay | 保留 |
| `/www/cgi-bin/probe204` | overlay | 保留 |
| `uhttpd.main.error_page` | /etc/config/uhttpd（commit 过） | 保留 |

### 一个副作用要知道

这套「本地伪造探测响应」会让客户端**始终显示"已连接互联网"**，即使上游真的断了。判断真实连通性要看：

```sh
ping -c 2 172.16.255.254          # 校园网网关
grep -c "69.8.140.87" /proc/net/nf_conntrack   # 到 VPS 的连接数
logread -e load-bbr               # 或看 /root/dual-card.log
```

### 踩的两个小坑

1. **busybox 的 `wget` 没有 `-S` 选项**（那是 curl 的）。用 `-S` 会报 `unrecognized option`，我一度以为命令没执行。看响应码要用 Windows 的 curl，或者 `wget -O /tmp/x` 后看文件。
2. **`nc` 做 HTTP 探测全部无响应**（记忆里 12-06 已记过是假阴性），这次又踩了一次 —— `printf "GET / HTTP/1.0..." | nc 127.0.0.1 80` 恒返回空。**判断 HTTP 状态码只能用真实 HTTP 客户端。**
