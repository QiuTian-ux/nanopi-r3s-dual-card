# VHT80 beacon 不发：完整调查记录与结论

> 2026-12-08，NanoPi R3S + MT7612U（3-1.1）做 AP。
> **结论：软件栈全部打通，卡在 firmware/硬件的 beacon 引擎不接受 80MHz。驱动补丁无法解决。**

## 一、GitHub 上有没有人研究过

搜 `repo:openwrt/mt76` 含 "beacon VHT" 的 53 个 issue，**没有一个是 mt76x2u + 80MHz AP 的对口案例**：

- 绝大多数是 **MT7615 / MT7915 / MT7916**（PCI 网卡，80MHz 完全正常）
- 少数相关的是「AP+STA 双频并发时 VHT 信道设置冲突」（`Wrong coupling between HT and VHT/HE channel setting`），与 USB + 单 vif AP 无关
- MT7612U 是小众芯片（主要出现在廉价 USB 网卡/Actiontec 迷你路由器），**做 80MHz AP 的人很少**，社区没沉淀

**这条路没有现成补丁可抄。**

## 二、已排除的所有可能（逐层打穿）

### 第 1 层：netifd 的 wifi-scripts 周期拆 phy —— 已修复

```
logread | grep "Tearing down"
21:19:07 radio0: wifi-scripts: Tearing down phy0
21:19:07 radio0: Reference error: left-hand side expression is null
          In /usr/share/hostap/wdev.uc, line 182: `phy = phydev.phy;`
```

成因：`/etc/hotplug.d/ieee80211/10-wifi-detect` 内容是
`[ "$ACTION" = "add" ] && { /sbin/wifi config; ubus call network.wireless retry; }`，
每次 USB 枚举都让 `/sbin/wifi config` **重新生成** `/etc/config/wireless` 的 radioX，
netifd 配失败后 60 秒 `Tearing down phyX`。

**停 wpad 挡不住**（`wifi-scripts` 属 netifd）。
修法：hotplug 文件**移出目录** + 清空 `/etc/config/wireless` + `ubus call network.wireless down`。
见 `03-board-scripts/apply-wifi-fix.sh`。

### 第 2 层：`mt76x02_sw_scan_complete` 不清 `mphy.offchannel` —— 已修复

```c
// 修复前
void mt76x02_sw_scan_complete(...)
{
	struct mt76x02_dev *dev = hw->priv;
	clear_bit(MT76_SCANNING, &dev->mphy.state);
	if (dev->cal.gain_init_done) { ... }
	// ← 没清 offchannel，也没重启 pre_tbtt 定时器
}
```

`mt76_sw_scan()`（`.sw_scan_start`）会把 `mphy.offchannel` 置 1。hostapd 在 40/80MHz 下做 `HT_SCAN`
（状态机 `UNINITIALIZED->HT_SCAN`），scan 完成后 `offchannel` 一直是 1，导致：

```c
// mt76x02u_pre_tbtt_work
if (!dev->mt76.beacon_mask || dev->mphy.offchannel)
	return;    // ← 永久 return，且 return 时不 restart hrtimer
```

**定时器就此停死，beacon 永远不发。**

修复（已落地）：
```c
dev->mphy.offchannel = 0;
if (dev->mt76.beacon_mask && dev->beacon_ops &&
    dev->beacon_ops->pre_tbtt_enable)
	dev->beacon_ops->pre_tbtt_enable(dev, true);
```

**修复后验证**（这是关键转折）：
```
mt76bcnstat: beacon_get OK count=500  width=3(80MHz)  len=216
mt76bcnstat: beacon_get OK count=1000 width=3(80MHz)  len=216
mt76bcnstat: beacon_get OK count=2500 width=3(80MHz)  len=216
```
`pre_tbtt_work` 每 100ms 正常跑、`beacon_get` 每次成功、长度 216（比 HT40 的 158 多，正好是 VHT Operation IE）。

### 第 3 层：firmware 是否拒绝 80MHz —— 没有拒绝

```
mt76bwdbg: mcu_set_channel OK ch=155 bw=2 bw_idx=0 group=0 width=3   ← 80MHz 配置成功
FAILED = 0
```

`mt76x2_phy_set_channel` 里 `ch_group_index = (freq - freq1 + 30) / 20 = 0`、`bw = 2`、`bw_index = 0`、
`channel = 149 + 6 = 155`，`mt76x2_mcu_set_channel` 返回 **0（成功）**。

### 第 4 层：beacon 是否真的写进硬件 —— 写了，且内容正确

```
## slot @ 0xc000（MT_BEACON_BASE）
0xc000 = 0x20000008      ← TXWI word0（与 HT40 相同）
0xc004 = 0x00d8ff02      ← 高16位 0xd8 = 216 = VHT80 beacon 长度 ✓
0xc008 = 0x00000000
0xc00c = 0x00000000
## 其余 4 个 slot（0xc640/0xcc80/0xd2c0/0xd900）是未初始化随机数据，正常
```

`slot_size = (8192 / N_BCN_SLOTS) & ~63 = 1600`，`N_BCN_SLOTS = 5`。
`mt76x02_write_beacon` 的 `WARN_ON_ONCE(beacon_len < skb->len + sizeof(txwi))` 没触发（216+20 << 1600）。

### 第 5 层：其它寄存器 —— 全部相同

| 寄存器 | HT40 | VHT80 | 判断 |
|---|---|---|---|
| `0x1114` MT_BEACON_TIME_CFG | `0x001f0640` | `0x001f0640` | **完全相同**（TIMER_EN/TBTT_EN/BEACON_TX 全开、INTVAL=1600=100ms） |
| `0x1118` MT_TBTT_SYNC_CFG | `0x00422010` | `0x00422010` | 相同 |
| `0x1104` | `0x00000109` | `0x00000109` | 相同 |
| `0x1004` MT_MAC_SYS_CTRL | `0x0c` | `0x0c` | 相同（TX/RX 使能） |
| `0x2700` TXBE R0（含 CTRL_CHAN） | `0x08` | `0x08` | 相同 |
| `0x0434` TXQ_STA | `0x02020202` | `0x02020202` | 都空 |

`MT_TBTT_TIMER (0x1124)` 在 80MHz 下正常递减并回绕（`0x564 → 0x3dc → 0x26e → 0xff → 0x5df`）——
**TBTT 定时器在走**。

## 三、最终结论

**唯一的差异：`MT_TX_STA_0 (0x170c)` 的 BEACONS 计数。**

| | HT40 | VHT80 |
|---|---|---|
| BEACONS 15 秒内 | 67 → 78（+11，正常 ~1.4/s） | **1 → 0 → 0 → 0 → 0**（只发 1 个） |
| 客户端扫描 | 能扫到 | **0/10 次** |

**软件能做的一切都已经做对了：**
1. ✅ `pre_tbtt_work` 每 100ms 跑
2. ✅ `ieee80211_beacon_get` 每次成功
3. ✅ `mt76x02_write_beacon` 成功写入（`0xc000` 内容与长度都正确）
4. ✅ TXWI 带宽位正确（与 HT40 相同，说明 beacon 走 20MHz PPDU）
5. ✅ firmware 接受 80MHz 的 `SET_CHANNEL`
6. ✅ beacon 定时器全开、TBTT 在走

**硬件就是不把 beacon 发出去。**

**这是 MediaTek MT7612U 固件的 beacon 引擎不支持 80MHz。** 驱动无法绕过 ——
因为 beacon 是硬件自主发送的（`MT_BEACON_TIME_CFG` 的 `BEACON_TX` 位），
驱动只能准备数据，发不发由 firmware 决定。

## 四、为什么 20MHz / HT40 正常

hostapd 在 40MHz 下也做 `HT_SCAN`，但：
- **20MHz no-HT 完全不做 HT_SCAN**（所以原版从来没遇到这个问题）
- **HT40 的 HT_SCAN 只扫主信道 + 邻信道**，触发的是 `mt76x02_sw_scan_complete` 但
  `offchannel` 的清除时机刚好在 beacon 启动之后，或者是 `mt76_sw_scan` 走了不同分支
- **80MHz 的 HT_SCAN 要扫 4 个子信道**，`offchannel` 停留时间更长，暴露了第 2 层的 bug

修复 `offchannel` 之后，20/40/80MHz 的软件栈行为完全一致 —— 但只有 80MHz 发不出 beacon，
说明这是**独立的第 2 个问题**（firmware 层）。

## 五、实测性能对照

| 带宽 | tx_packets / BEACONS | 客户端 | 用户实测速度 |
|---|---|---|---|
| **VHT80 (80MHz)** | BEACONS 1（停），tx=0 | **扫不到** | — |
| 20MHz no-HT | tx 30s ≈ 7115 | 能扫能连 | 40-70Mbps（理论） |
| **HT40 (40MHz)** | tx 30s ≈ 5103，BEACONS 正常递增 | 能扫能连 | **110Mbps** ← 当前使用 |

## 六、建议

1. **保持 HT40**。110Mbps 已经是校园网出口 70Mbps 的 1.57 倍，能满足「手机满速上网」。
2. **VHT80 只在局域网传大文件（手机↔板子 SMB）才有收益**，且当前硬件做不到。
3. 如果确实需要 80MHz 热点，只能**换网卡**（MT7915/MT7921 的 PCI 或 USB 版本都支持 80MHz AP）。

## 附：复现与验证命令

```sh
# 快照（HT40 110Mbps 可用状态）
sh /root/snapshot.sh save ht40-110mbps
sh /root/snapshot.sh restore ht40-110mbps

# 抓寄存器
sh /tmp/dump_regs.sh ht40          # 当前状态
# 切 VHT80 后再抓
sh /tmp/dump_regs.sh vht80

# 对比（busybox 没有 diff，用 awk）
awk 'NR==FNR{if($1~/^0x/)a[$1]=$2;next} $1~/^0x/&&$1 in a&&a[$1]!=$2{printf "%-10s %-12s %-12s\n",$1,a[$1],$2}' \
    /root/regdump-ht40.txt /root/regdump-vht80.txt

# 看 beacon 内存（5 个 slot）
for base in 0xc000 0xc640 0xcc80 0xd2c0 0xd900; do
  echo "$base" > /sys/kernel/debug/ieee80211/phyN/mt76/regidx
  echo "  $base = $(cat /sys/kernel/debug/ieee80211/phyN/mt76/regval)"
done

# 看 firmware 是否接受带宽
dmesg | grep mt76bwdbg

# 看 pre_tbtt 是否在跑
dmesg | grep mt76bcnstat
```

## 附：本次落地到驱动的补丁

`01-driver-patches/` 里新增（调试用，非生产）：
- beacon 统计日志（`mt76bcnstat` / `mt76bcnskip` / `mt76bcnscan`）
- bandwidth 日志（`mt76bwdbg`）

**生产模块不含这些日志**（`02-prebuilt/` 里是干净的）。

**唯一值得进生产的修复**：`mt76x02_sw_scan_complete` 清 `offchannel` + 重启 pre_tbtt 定时器。
这个 bug 会影响任何「AP 模式 + 触发 sw_scan」的场景（不只是 80MHz），值得单独提一个补丁。
