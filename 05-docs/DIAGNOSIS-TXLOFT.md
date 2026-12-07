# 从 `-71` 一路定位到 `TX_LOFT`：一次完整的驱动层取证

这份文档记录 921 补丁是怎么被找到的。**如果你遇到"接口 up 之后自己消失"，
可以照着这个顺序走一遍**，比逐条试配置快得多。

---

## 0. 起点：现象与最简复现

两张同型号 MT7612U（`0e8d:7612`），同一 USB3 hub，同样的描述符
（`bcdDevice 0100` / `800mA` / `bmAttributes a0` / `version 3.00` / 固件 `ROM patch 20141115060606a`）。

一张（记为 A，USB 路径 `3-1.1`）做什么都正常；另一张（记为 B，`3-1.3`）只要建接口就崩。

**最简复现（不含 connect、不含 scan）**：

```sh
P=$(for p in /sys/class/ieee80211/*; do
      case "$(readlink -f $p/device)" in *3-1.3*) echo ${p##*/};; esac
    done | head -1)

iw phy "$P" interface add t type managed     # rc=0，接口出现
ip link set t up                              # rc=0，但…
sleep 6
cat /sys/class/net/t/operstate                # 空 —— 接口已经消失
```

dmesg：

```
mt76x2u 3-1.3:1.0: error: mt76x02u_mcu_wait_resp failed with -71
usb 3-1.3: reset SuperSpeed USB device number 4 using xhci-hcd
mt76x2u 3-1.3:1.0: ASIC revision: 76120044          ← 重新初始化
```

**关键认识**：崩在 `up`，比 `scan` 和 `connect` 都早。所以任何"连接参数错了"的猜测方向都不对。

---

## 1. 先排除"配置/软件"层（这一步省不掉）

| 怀疑 | 怎么验 | 结论 |
|---|---|---|
| 是配置写错了？ | 同一套命令在 A 卡上完全正常 | 否 |
| 是 MAC/信道/SSID 问题？ | 换 MAC（`24:69` ↔ `26:69`，后者 bit1=1 走不同 vif 索引分支）、换信道 | 都崩，否 |
| 是 wpad / netifd 在拆接口？ | `/etc/init.d/wpad disable` + 清空 uci wireless 后仍崩 | 否 |
| 是 MAC 寄存器被写坏？ | debugfs 读 `0x1008`/`0x100c`，两张卡都是 `0x148e6924`/`0x0000a7a9`（正确值） | 否 |
| 是 RX 过滤器问题？ | 读 `0x1400`（bit2 = "只收本机地址"），两张都置位（单 vif 时正常） | 否 |
| 是 RxQ 不排空？ | 读 `0x0430`/`0x0438`/`0x0a30`/`0x0a34`，两张卡全是 0 或 `0x22` | 否 |
| 是 USB 供电不足？ | dmesg **无** over-current；B 卡单独在 hub 上也崩 | 否（但 hub 级 reset 是另一个问题） |
| 是 hub 本身问题？ | 复位后 `usb 3-1: reset` 计数 = 0（只有 `usb 3-1.3: reset`） | 否，是卡级 |
| 是断电没断干净？ | 用户真的拔了 hub 外接电源（uptime 归零）；`quirks` 前后都是 `0x410` 不变 | 否 |
| 是驱动版本/补丁问题？ | 三种模块（原版 / A-MSDU 版 / A-MSDU+RxQ20）行为完全一致 | 否 |

**走到这里，配置层、寄存器层、USB 供电层全部排除。剩下的只可能是"驱动发给固件的某条命令没回应"。**

---

## 2. 上日志：把"哪条命令"打出来

板子上**没有** tracefs、没有 usbmon、没有 kprobe（`CONFIG_KPROBE_EVENTS` 未开），
运行时探测这条路是断的。只能改驱动重编。

在 `mt76x02_usb_mcu.c` 的发送/等待路径加三类日志（见 `01-driver-patches/debug/923`）：

```c
/* 发送前 */
dev_info(dev->dev, "mt76dbg: send cmd=0x%02x seq=%u len=%u wait=%d data=%*ph\n",
         cmd, seq, skb->len, wait_resp,
         (int)min_t(unsigned int, 32, skb->len), skb->data);

/* 每次等待 */
len = 0;
ret = mt76u_bulk_msg(dev, data, MCU_RESP_URB_SIZE, &len, 300, MT_EP_IN_CMD_RESP);
dev_info(dev->dev, "mt76dbg: wait i=%d seq=%u ret=%d len=%d\n", i, seq, ret, len);

/* 收到数据但 seq 不匹配 */
dev_info(dev->dev, "mt76dbg: rxfce=%08x want_seq=%u\n", rxfce, seq);
```

`%*ph` 是内核的 hex dump 格式（`(长度, 指针)` 两个参数）。

---

## 3. 拿到死点

崩溃瞬间的完整日志：

```
[2694.060] send cmd=0x1e seq=2 data=08 00 e2 51 01 00 00 00 02 02 ... → wait ret=0
[2694.079] send cmd=0x1e seq=3 data=08 00 e3 51 01 00 00 00 02 02 ... → wait ret=0
[2694.081] send cmd=0x03 seq=4 data=08 00 34 50 01 00 00 80 ...       → wait ret=0
[2694.109] send cmd=0x1f seq=5 data=08 00 f5 51 03 00 00 00 01 ...    → wait ret=0
[2694.118] send cmd=0x1f seq=6 data=08 00 f6 51 04 00 00 00 00 ...    → wait ret=0
[2694.191] send cmd=0x1f seq=7 data=08 00 f7 51 07 00 00 00 00 ...    → wait ret=-110  ← 300ms 超时
[2694.502]                                                             → wait ret=-71   ← 端点 STALL
[2694.502] error: mt76x02u_mcu_wait_resp failed with -71
[2695.031] usb 3-1.3: reset SuperSpeed USB device number 4
```

**读法**：

- `cmd=0x1f` 就是 `CMD_CALIBRATION_OP`（`mt76x02_mcu.h:49` 里 `CMD_CALIBRATION_OP = 31`）
- payload 前 4 字节 `08 00 f7 51` 是 TXWI，从第 5 字节开始是真正的 MCU 消息体
- 第 5 字节 **`07`** 就是 `enum mcu_calibration` 里的 **`MCU_CAL_TX_LOFT`**（第 7 项）
- `ret=-110` = `-ETIMEDOUT`（300ms 内没响应）
- `ret=-71` = `-EPROTO`（重试一次时端点返回 STALL，USB 核心随即 reset 设备）

`enum mcu_calibration` 对照表（`mt76x2/mcu.h`）：

```c
MCU_CAL_R = 1, MCU_CAL_TEMP_SENSOR = 2, MCU_CAL_RXDCOC = 3, MCU_CAL_RC = 4,
MCU_CAL_SX_LOGEN = 5, MCU_CAL_LC = 6, MCU_CAL_TX_LOFT = 7, MCU_CAL_TXIQ = 8,
MCU_CAL_TSSI = 9, MCU_CAL_TSSI_COMP = 10, MCU_CAL_DPD = 11,
MCU_CAL_RXIQC_FI = 12, MCU_CAL_RXIQC_FD = 13, MCU_CAL_PWRON = 14, MCU_CAL_TX_SHAPING = 15,
```

---

## 4. 对照实验：这是"这张卡"的问题，不是"这条命令"的问题

在**正常卡（A）**上跑同样的接口 up，抓它的校准序列：

```
A:  03 → 04 → 07 → 08 → 0c → 02 → 0f → 09 → 0a    全部 ret=0，一路走完
B:  03 → 04 → 07 ✗                                  卡在 07
```

**同一条命令、同一个 payload `07 00 00 00 00`，A 过了、B hang。**

这一步是决定性的：它把"驱动发错了命令"和"固件不回这条命令"分开了。

进一步验证：把 07 跳过重编，B 的崩溃点**后移到 08**（`MCU_CAL_TXIQ`）。
说明不是单条命令的问题，而是**这一组需要 PA/LO 参与的射频校准整条通道都不返回**。

---

## 5. 修复：跳过这组校准

`mt76x2/usb_phy.c` 的 `mt76x2u_phy_channel_calibrate()`：

```c
/* 原来 */
if (is_5ghz)
    mt76x02_mcu_calibrate(dev, MCU_CAL_LC, 0);
mt76x02_mcu_calibrate(dev, MCU_CAL_TX_LOFT, is_5ghz);
mt76x02_mcu_calibrate(dev, MCU_CAL_TXIQ, is_5ghz);
mt76x02_mcu_calibrate(dev, MCU_CAL_RXIQC_FI, is_5ghz);
mt76x02_mcu_calibrate(dev, MCU_CAL_TEMP_SENSOR, 0);
mt76x02_mcu_calibrate(dev, MCU_CAL_TX_SHAPING, 0);
```

跳过前四条，只留 `TEMP_SENSOR` / `TX_SHAPING`。

**两个坑**：

1. 把 `if (is_5ghz)` 的语句体注释掉后会变成空 if，**把后面的 `TEMP_SENSOR` 吞进 if 体**
   （结果变成"只在 5GHz 才读温度"）。`if` 本身也要注释掉。
2. `is_5ghz` 变量因此没人用，`-Werror=unused-variable` 会让编译失败。
   加一行 `(void)is_5ghz;`。

**结果**：B 卡校准序列全部 ret=0，接口 `state=down`（不再消失），
随后 connect 成功、DHCP 拿到 IP、ping 18-21ms、DNS 正常。

---

## 6. 这个结论的边界

**能说**：这张卡在 `MCU_CAL_TX_LOFT` 等校准命令上不返回响应，
跳过这些校准后射频可以工作，日常使用（关联/收发/IP/DNS/代理）实测正常。

**不能说**：这是硅片物理损坏。以下三种可能都没被排除：

1. 是那个 USB 端口/hub 端口的问题（需要对调卡验证）
2. 卡内 EEPROM/固件状态被早先的 CD-ROM eject 操作改坏
3. `quirks=0x410`（内核枚举阶段自动打的 `RESET_LINES | LINEAR_UFRAME_INTR`）
   本身加剧了失败

**代价**：TX LO 泄漏与 IQ 不平衡未校准。发射频谱质量不如正常卡
（专业仪器能看出差别，日常使用无感）。

**所以补丁是条件式的**：只有在你确实遇到"up 就消失 + `-71`"时才是净收益。

---

## 7. 方法论沉淀（可复用）

1. **先拿到最小复现**。这里的关键是把崩溃点从 `connect` 前移到 `ip link up`——
   一旦确认"还没连就崩"，所有关于 SSID/BSSID/信道的猜测都可以整批排除。
2. **分层排除要留证据**。每条"否"后面都跟一个具体读数（寄存器值、dmesg 行、计数），
   不是"我觉得不是"。
3. **板子上没有 kprobe 时，改驱动加 `dev_info` 是唯一选项**。先用 `%*ph` 打出 payload，
   再对照头文件里的 enum，就能把"某条命令"精确定位到"某个校准步骤"。
4. **一定要做对照实验**。同一操作在正常硬件上跑一遍，比在故障硬件上试十种配置有用。
5. **注意 `-110` 和 `-71` 是两种不同的失败**：前者是超时（设备没回），
   后者是协议错误（端点 STALL）。连着出现说明"设备卡住 → USB 核心强制复位"，
   这类情况 `usb_bulk_msg` 的返回值链比 dmesg 的一行 error 信息量大得多。
