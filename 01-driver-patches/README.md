# 驱动补丁

全部基于 `openwrt/mt76` commit **`39c960c3ada558b4c2e7915772483d3731573d09`**，
目标内核 **OpenWrt 25.12.6 / Linux 6.12.112 / rockchip aarch64**。

补丁是标准 `git diff` 格式，在 mt76 源码树根目录执行：

```sh
cd <mt76-src>
git apply /path/to/920-mt76x2u-bound-rxq-wait.patch
```

四个生产补丁互不冲突，可以全打。`debug/` 里的不要进生产。

---

## 920 · RxQ 等待从 200 收窄到 20

**文件**：`mt76x2/usb_mac.c` · **对应现象**：`iw scan` 后射频卡死 10 秒

`mt76x2u_mac_stop()` 里有一段等 RX 队列排空的循环：

```c
for (i = 0; i < 200; i++) {
    if (!(mt76_rr(dev, 0x0430) & 0x00ff0000) &&
        !(mt76_rr(dev, 0x0a30) & 0xffffffff) &&
        !(mt76_rr(dev, 0x0a34) & 0xffffffff))
        break;
    msleep(50);          /* ← 200 × 50ms = 10 秒 */
}
```

部分 MT7612U 的 `0x0a30` **永远读不回 0**，早退条件永不成立，于是每次 off-channel scan
都要在"TX/RX 已关"的状态下干等满 10 秒。scan 期间的 MCU 命令因此超时 → `-71` → USB reset。

把上限改成 20（≈1 秒）。上游讨论：<https://github.com/openwrt/mt76/issues/1144>

**验证**：反汇编应出现 `mov w20, #0x14`。

---

## 921 · 跳过射频校准（**这是修"坏卡"的那一条**，默认关闭）

> 文件：`921-mt76x2u-rf-cal-module-param.patch`
>
> **默认行为不变**（`skip_rf_cal=0`，走完整校准）。只有显式打开才会跳过。
> 早期版本曾无条件跳过，那会让**所有**卡（含好卡、含未来换上的新卡）静默丢失校准精度，
> 已改掉。

**文件**：`mt76x2/usb_phy.c` · **对应现象**：接口 `ip link up` 后 1 秒消失

`mt76x2u_phy_channel_calibrate()` 会依次发这些校准命令：

```c
MT76X2U CALIBRATION SEQUENCE (cmd=0x1f, payload 首字节 = op code)
  03  MCU_CAL_RXDCOC
  04  MCU_CAL_RC
  07  MCU_CAL_TX_LOFT      ← 坏卡死在这里
  08  MCU_CAL_TXIQ
  0c  MCU_CAL_RXIQC_FI
  02  MCU_CAL_TEMP_SENSOR
  0f  MCU_CAL_TX_SHAPING
  09  MCU_CAL_TSSI
  0a  MCU_CAL_TSSI_COMP
```

我们用 `debug/923` 的日志抓到确切死点：

```
send cmd=0x1f seq=6 data=08 00 f6 51 04 ... → wait ret=0       成功
send cmd=0x1f seq=7 data=08 00 f7 51 07 ... → wait ret=-110    300ms 超时
                                            → wait ret=-71     端点 STALL
→ usb 3-1.3: reset SuperSpeed USB device
```

**同一条命令、同一个 payload，另一张同型号卡（3-1.1）能过、这张卡 hang。**
说明是这颗芯片的射频前端（PA/LO）在校准回路里不返回，不是驱动 bug、不是配置问题。

跳过这组需要 PA/LO 参与的校准（`LC` / `TX_LOFT` / `TXIQ` / `RXIQC_FI`），
只保留 `TEMP_SENSOR` / `TX_SHAPING` / `TSSI`，射频就能以未校准状态启动并正常工作。

### 怎么打开（**这里有个 OpenWrt 的坑**）

补丁把它做成了模块参数 `skip_rf_cal`（bool，默认 0，权限 0644）。

**OpenWrt 的 `modprobe` 是 `/sbin/kmodloader`，它不接受 `modprobe <mod> <param>=<val>` 语法**，
`/etc/modprobe.d/*.conf` 里的 `options` 行也不生效（实测写了、重载后参数仍是 `N`）。
唯一可靠的方式是**在模块加载后、接口 up 前写 sysfs**：

```sh
echo 1 > /sys/module/mt76x2u/parameters/skip_rf_cal
cat /sys/module/mt76x2u/parameters/skip_rf_cal   # 应显示 Y
```

**为什么来得及**：`mt76x2u_phy_channel_calibrate()` 是在「接口 up / 换信道」时才被调用，
不是模块加载时。所以只要在 `ip link set up` 之前写进去就有效。

`03-board-scripts/dual-card.sh` 的 `up` 分支已经内置这一步：

```sh
if [ -w /sys/module/mt76x2u/parameters/skip_rf_cal ]; then
    echo 1 > /sys/module/mt76x2u/parameters/skip_rf_cal 2>/dev/null
    log "module: skip_rf_cal=$(cat /sys/module/mt76x2u/parameters/skip_rf_cal)"
fi
```

**好卡请删掉这一段**（或把 `1` 改成 `0`），让它走完整校准。

### 代价

TX LO 泄漏与 IQ 不平衡未校准，发射频谱质量不如正常卡。
**实测**：关联 -55dBm、rx 180→360Mbps / tx 400Mbps、ping 18-21ms、DNS 正常，日常使用无感。
但**没有仪器量化频谱差异**——这是已知未验证项。

⚠️ 如果两张卡都是好的，**不要打开这个参数**。
判断该不该打开见 `05-docs/TROUBLESHOOTING.md` 的「哪张卡需要 921」。

### 验证

**行为验证**（唯一可靠的方式）：

```sh
# 1. 参数生效了吗
cat /sys/module/mt76x2u/parameters/skip_rf_cal    # 1 → Y

# 2. 接口能不能活下来
iw phy <3-1.3 的 phy> interface add t type managed
ip link set t up
sleep 6
cat /sys/class/net/t/operstate    # 有值（down/up）= 正常；空 = 卡还崩

# 3. 崩溃计数没涨
dmesg | grep -c mcu_wait_resp
```

**不要用反汇编判据**：参数化之后编译器会改指令形态，
`mov w1, #0x7` 在默认路径里也不一定以原来的形式出现（实测 0 次），
所以旧的那条「op7 调用点应为 0」已经失效。
`04-host-tools/verify-modules.py` 已改成检查 `skip_rf_cal` 字符串 + `modinfo -F parm`。

---

## 922 · 单卡 AP+STA 的 RX 过滤与 MAC 处理

**文件**：`mt76x02_util.c` + `mt76x2/usb_init.c` · **对应现象**：手机连不上热点，`auth_no_ack`（status 1026）

两个独立的坑：

### ① 硬件 RX 过滤器

`MT_RX_FILTR_CFG(0x1400)` 的 **BIT(2)** 实际语义是"**只接收目的地址 == MT_MAC_ADDR 的帧**"
（`mt76x2u_config()` 在正常模式会置位，只有 monitor 模式才清）。名字叫 `PROMISC`，
但行为与名字相反。

单卡 AP+STA 时 `MT_MAC_ADDR` 是 STA 的地址，于是客户端发往 AP BSSID 的认证帧**在硬件层被丢**：
hostapd 一直是 `AP-ENABLED`、beacon 正常、客户端能扫到热点、能走到 auth 这一步，
但 `rx_packets = 0`，客户端报 `auth_no_ack_received`。

修法：`add_interface` 里 vif 数 > 1 时清 BIT(2)，让 mac80211 在软件层过滤（它知道两个 vif）。

### ② MT_MAC_ADDR 必须等于 AP 的 MAC

它同时是硬件插入管理帧时用的发射地址。停在 STA 地址时，AP 发出的认证响应带错 BSSID，
客户端不 ACK → hostapd 日志 `did not acknowledge authentication response`，连接卡在 authenticating。

修法：创建 AP vif 时把 `MT_MAC_ADDR` 写成 AP 的 MAC。

**只在"一张卡同时做 AP+STA"时有用**。双卡（每卡单 vif）不需要，打了也无害（vif 数判断会跳过）。

> 顺带记一条源码事实：`mt76x02u_if_comb` 里 `max_interfaces = 2`、`num_different_channels = 1`、
> `beacon_int_infra_match = true`——USB 版单射频最多 2 个 vif 且必须同信道同 beacon interval。
> vif 索引按 MAC 的 bit1 算，AP 的 MAC 要让 `addr[0] & BIT(1) == 0`，否则 `-EBUSY`。

---

## 924 · SuperSpeed 下限制 A-MSDU 到 3039 字节

**文件**：`mt76x2/usb.c` · **对应现象**：驱动加载后 34 秒必挂 / 大流量传输时崩

TX 帧超过 **3072 字节**时 bulk OUT 通道 wedge。只有 A-MSDU 聚合能达到这个长度。

mt76 给 MPDU 加了 22 字节（TXWI + header padding），mac80211 算每个新 subframe 时
少算最多 11 字节，所以安全上限 = `3072 - 22 - 11 = 3039`。

修法是在 `mt76_driver_ops.sta_add` 里对 SuperSpeed 设备限制每个 TID 的 `max_tid_amsdu_len`。

> **注意**：本版本的 `.sta_add` 在 `mt76_driver_ops`（`mt76x2u_probe` 里的 `drv_ops`），
> **不在** `ieee80211_ops`。上游 issue 里有人贴的补丁是按 `ieee80211_ops` 改的，直接套会编译失败。

**为什么不用 `disable_usb_sg=1`**：它有效只是因为连带关掉了 TX A-MSDU。
限制 A-MSDU 长度能修好同样的问题，且不影响性能。

**验证**：反汇编应出现 `mov w4, #0xbdf`（3039）。

---

## debug/923 · MCU 命令追踪（**仅排查用**）

在 `mt76x02_usb_mcu.c` 的发送/等待路径上加 `dev_info`，打印每条命令的
`cmd / seq / len / payload hex` 与每次等待的 `ret / len`。

**只用它定位问题，不要进生产**——每条 MCU 命令打三行日志，正常运行时是纯噪音。

它就是这样抓到 TX_LOFT 的：

```
mt76dbg: send cmd=0x1f seq=7 len=16 wait=1 data=08 00 f7 51 07 00 00 00 ...
mt76dbg: wait i=0 seq=7 ret=-110 len=0
mt76dbg: wait i=1 seq=7 ret=-71 len=0
```

用法：`git apply debug/923-...patch` → 重编译 → `dmesg | grep mt76dbg`。

---

## 完整编译流程

见 `../04-host-tools/build-driver.sh`。要点：

1. OpenWrt 构建树里必须先跑过一次 `make target/linux/compile`（生成内核 .config 与头文件），
   否则模块编不了。
2. `make package/kernel/mt76/{clean,compile}`。
3. **`clean` 之后再 `prepare` 会重新解压源码，覆盖你的改动**。正确顺序是
   `clean` → `prepare` → 覆盖改动文件 → `compile`，中间不能再 prepare。
4. `compile` 结束后 build_dir 里的源码会被删（只剩 `.pkgdir`），产物在
   `.pkgdir/kmod-<name>/lib/modules/<ver>/<name>.ko`。
5. 部署前必须验证 `this_module` 节大小 == **640**，否则加载会失败。

```sh
# 验证单个 ko
python3 ../04-host-tools/verify-modules.py <path-to-ko>
```

---

## 930 · 扫描结束后清 offchannel（**这个必须打**）

> 文件：`930-offchannel-on-scan-done.patch`
>
> 修的是一个真实 bug：`mt76x02_sw_scan_complete()` 不清 `mphy.offchannel`。

### 问题

```c
// 修复前
void mt76x02_sw_scan_complete(struct ieee80211_hw *hw, struct ieee80211_vif *vif)
{
        struct mt76x02_dev *dev = hw->priv;
        clear_bit(MT76_SCANNING, &dev->mphy.state);
        if (dev->cal.gain_init_done) { ... }
        // ← 没清 offchannel，也没重启 pre_tbtt 定时器
}
```

`mt76_sw_scan()`（`.sw_scan_start`）会把 `mphy.offchannel` 置 1。scan 结束后没人清它，
于是 `mt76x02u_pre_tbtt_work()` 的入口检查永久返回：

```c
if (!dev->mt76.beacon_mask || dev->mphy.offchannel)
        return;        // ← 直接 return，而且不 restart hrtimer
```

**定时器就此停死，beacon 永远不发。**

### 什么时候会中招

**任何「AP 模式 + 触发 sw_scan」的场景**。最典型的是 hostapd 在 **40/80MHz** 下做的 `HT_SCAN`
（状态机 `UNINITIALIZED->HT_SCAN`）：

- **20MHz no-HT**：anecdotal 不触发 HT_SCAN，所以永远不会遇到
- **HT40**：会触发，但 `offchannel` 的清除时机刚好在 beacon 启动之后，多数情况能侥幸绕过
- **VHT80**：HT_SCAN 要扫 4 个子信道，`offchannel` 停留更久，**必然中招**

### 症状

AP 是 `AP-ENABLED`、`MT_BEACON_TIME_CFG (0x1114)` 完全正确（`0x001f0640`）、
`MT_MAC_ADDR` 正确、`iw dev` 显示 ssid/channel/width 都对 —— **但客户端扫不到，`MT_TX_STA_0 (0x170c)`
的 BEACONS 计数停在个位数。**

### 修复

```c
dev->mphy.offchannel = 0;

/* Restart the pre-TBTT timer if a beacon is still active. */
if (dev->dev && dev->mt76.beacon_mask && dev->beacon_ops &&
    dev->beacon_ops->pre_tbtt_enable)
        dev->beacon_ops->pre_tbtt_enable(dev, true);
```

### 效果

修完之后 **VHT80 下 `pre_tbtt_work` 恢复运行、`beacon_get` 每次成功**：

```
mt76bcnstat: beacon_get OK count=500  width=3(80MHz)  len=216
mt76bcnstat: beacon_get OK count=1000 width=3(80MHz)  len=216
```

**但 VHT80 的 beacon 仍然发不出去** —— 那是第二个、独立的问题（firmware 层的 beacon 引擎
不支持 80MHz），见 `05-docs/research/VHT80-INVESTIGATION.md`。

**这个补丁本身是正确且有价值的**（它修的是一个真实的驱动 bug），只是它不足以让 VHT80 工作。

### 与其它补丁的关系

与 922 改同一个文件（`mt76x02_util.c`）但不同函数，**组合应用无冲突**（已在纯净源码上实测）。
