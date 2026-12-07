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
