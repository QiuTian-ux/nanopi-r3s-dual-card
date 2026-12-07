# VHT80 beacon 不发：调查记录与可行性评估

> 2026-12-07 晚，NanoPi R3S + MT7612U（3-1.1）做 AP。
> 结论先行：**不是配置问题，是 80MHz 下 TX 通路卡住**。可以试补丁，但收益边际（110Mbps 已超出口 1.5 倍）。

## 一、GitHub 上有没有人研究过

搜了 `repo:openwrt/mt76` 的 53 个含 "beacon VHT" 的 issue，**没有一个是 mt76x2u + 80MHz AP 的对口案例**：

- 结果绝大多数是 **MT7615 / MT7915 / MT7916**（PCI 网卡），它们的 80MHz 完全正常
- 少数相关的是「AP+STA 双频并发时 VHT 信道设置冲突」（`Wrong coupling between HT and VHT/HE channel setting`），与 USB + 单 vif AP 无关
- MT7612U 是小众芯片（主要出现在廉价 USB 网卡/Actiontec 迷你路由器），**做 80MHz AP 的人很少**，社区没沉淀

**所以这条路要自己走，没有现成补丁可抄。**

## 二、驱动其实「支持」80MHz（不是完全没实现）

`mt76x2/phy.c` 里有明确的 80MHz 分支：

```c
/* L148-151：TX 功率按带宽补偿 */
if (width == NL80211_CHAN_WIDTH_40)
    delta = txp.delta_bw40;
else if (width == NL80211_CHAN_WIDTH_80)
    delta = txp.delta_bw80;

/* L300：80MHz 用不同的 RXO/AGC 配置 */
if (dev->mphy.chandef.width == NL80211_CHAN_WIDTH_80) {
    mt76_wr(dev, MT_BBP(RXO, 14), 0x00560211);   /* 40MHz 是 0x00560423 */
    ...
}

/* L322：80MHz 的 AGC 表不同 */
else if (dev->mphy.chandef.width == NL80211_CHAN_WIDTH_80)
    agc_35 = 0x10101014;                         /* 40MHz 是 0x11111116 */
```

**说明 80MHz 的射频部分是实现了的**（否则 STA 模式连 80MHz AP 也跑不了 —— 而 STA 侧确实能连 80MHz 上游）。

## 三、决定性证据：寄存器对比（HT40 vs VHT80 同一块卡）

完整 dump 见同目录 `regdump-ht40.txt` / `regdump-vht80.txt`（各 63 行）。

| 寄存器 | HT40 | VHT80 | 含义 |
|---|---|---|---|
| `0x1114` MT_BEACON_TIME_CFG | `0x001f0640` | `0x001f0640` | **完全相同** —— TIMER_EN/TBTT_EN/BEACON_TX 全开 |
| `0x1004` MT_MAC_SYS_CTRL | `0x0000000c` | `0x0000000c` | 相同，TX/RX 使能 |
| **`0x170c` MT_TX_STA_0** | **`0x0cd10002`** | **`0x00070000`** | **BEACONS: 3281 vs 7** ← 核心差异 |
| **`0x0438`（TX 队列）** | **`0x00000000`** | **`0x004f0000`** | **空的 vs 79 个积压** ← 核心差异 |
| `0x0a0c` | `0x0000007f` | `0x00000052` | 111 vs 82 |
| `0x2708` | `0x01000077` | `0x01000022` | 119 vs 34 |
| `0x1124` MT_TBTT_TIMER | `0x000005b3` | `0x00000474` | 定时器相位，正常浮动 |
| `0x111c`/`0x1120` TSF | 不同 | 不同 | 时间戳，本来就在走 |

**读法**：
1. **beacon 定时器配置完全一样** → 不是「没配」或「被关掉」
2. **VHT80 下 beacon 只发了 7 个**（大概就是 AP-ENABLED 那一瞬间的几次），之后完全停
3. **同时 TX 队列积压 79 个（`0x0438 = 0x004f0000`）** → **TX 通路卡住了**
4. `tx_packets` 20 秒 delta = **0**（对比 HT40 的 5103）

## 四、根因推断

**80MHz 下 TX 通路 wedge，和已知的 A-MSDU 3072 字节 bug 是同一类。**

已知同类 bug（已在 924 号补丁修掉）：MT7612U 在 USB SuperSpeed 下，TX 帧长度超过 **3072 字节**时 bulk OUT 会卡死。当时的表现就是 `mcu_wait_resp -108/-71` + `USB disconnect` 34 秒循环。

**VHT80 时 beacon 可能触发类似问题**：
- 80MHz 的 beacon 需要携带 `VHT Operation IE`（含 channel width + center freq seg0/seg1），比 HT40 的 beacon 长
- 更关键：**80MHz 下 beacon 可能被要求以「non-HT duplicate」形式在 4 个 20MHz 子信道各发一份**，即一次要发 4 帧
- 如果这 4 帧被聚合（或 TXWI 头开销叠加）后超过某个阈值，就会重演 3072 字节的 wedge

**但这次没有 `USB disconnect`**（`reset SuperSpeed` 计数没涨），说明卡在更早的阶段：TX 队列堆满但没触发 USB reset，硬件就那么停着。

## 五、能不能打补丁

**能试，但要先定位到底卡在哪一层。** 三条候选路径，按成本排序：

### 路径 A：限制 80MHz 下的 TX 聚合 / beacon 长度（最低成本）

924 号补丁已经在 `mt76x2u_sta_add` 里把 SS 的 `max_tid_amsdu_len` 限制到 3039。**对 AP 的 beacon 路径没有覆盖**。

可试：
```c
/* mt76x2/usb.c 或 mt76x02_beacon.c */
if (dev->mphy.chandef.width == NL80211_CHAN_WIDTH_80) {
    /* 强制 beacon 用 20MHz PPDU 发送，不随带宽放大 */
    /* 或限制 beacon slot 大小 / 强制 non-HT duplicate 为单帧 */
}
```

**但驱动里没有现成的「beacon 带宽」开关**，需要先找到 beacon 的 TXWI 是在哪构造的（`mt76x02_mac_write_txwi`），看它是否按 `chandef.width` 设置了 TXWI 的带宽位。

### 路径 B：抓 TXWI 看带宽位（中等成本，但最可能定位）

在 `mt76x02_write_beacon` 里 dump 写进 `0xc000` 的 TXWI（前 20 字节），对比 HT40 与 VHT80 的差异。如果 TXWI 里的 bandwidth 字段在 80MHz 时被设成了 2（80MHz），而硬件 beacon 引擎只支持 0/1（20/40），那就是这里的问题 —— 强制 beacon 的 TXWI 用 20MHz 带宽即可。

**这是我认为最可能的根因**，因为：
- beacon 必须在主 20MHz 信道以 20MHz PPDU 发送（标准要求）
- 如果驱动错误地把它标成 80MHz PPDU，硬件可能直接丢弃

### 路径 C：改 firmware（成本最高，不建议）

如果真的卡在 firmware 的 beacon 引擎，需要 MediaTek 的固件源码，拿不到。

## 六、收益评估（重要）

| 带宽 | 实测/理论 | 相对出口 70Mbps |
|---|---|---|
| 20MHz | 理论 40-70 | 勉强 |
| **HT40（当前）** | **实测 110Mbps** | **1.57 倍** |
| VHT80（若能修好） | 理论 200-400，实际可能 150-250 | 2-3.5 倍 |

**但瓶颈在校园网出口 70Mbps** —— 110Mbps 的 AP 已经能跑满出口，**再快的 AP 也不能让下载更快**。

VHT80 的实际收益只在**局域网内传文件**（手机↔板子 SMB/共享）时才体现。如果只是「手机上网」，HT40 已经是满速。

## 七、建议

1. **先保持 HT40**（110Mbps，已能跑满出口）
2. 如果确实想要 80MHz（比如局域网传大文件），按**路径 B** 走：dump beacon 的 TXWI，看带宽位
3. 把这条研究记进文档，避免以后重复搜 GitHub

## 附：复现方法

```sh
# 快照（当前 HT40 可用状态）
sh /root/snapshot.sh save ht40-110mbps

# 抓寄存器
sh /tmp/dump_regs.sh ht40          # 当前状态
# 切 VHT80 后再抓一次
sh /tmp/dump_regs.sh vht80

# 对比（busybox 没有 diff，用 awk）
awk 'NR==FNR{if($1~/^0x/)a[$1]=$2;next} $1~/^0x/&&$1 in a&&a[$1]!=$2{printf "%-10s %-12s %-12s\n",$1,a[$1],$2}' \
    /root/regdump-ht40.txt /root/regdump-vht80.txt

# 回滚
sh /root/snapshot.sh restore ht40-110mbps
```
