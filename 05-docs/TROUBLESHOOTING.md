# 故障对照表

> 按"你看到什么"查，不要按"我猜是什么"查。

---

## 一、接口相关

### 接口 `ip link set up` 之后 1 秒内自己消失

```sh
iw phy <phy> interface add t type managed   # rc=0
ip link set t up                            # rc=0
sleep 6; cat /sys/class/net/t/operstate     # 空
```

dmesg 有 `mt76x02u_mcu_wait_resp failed with -71` + `usb X: reset SuperSpeed USB device`。

**判据**：这是**射频校准命令不返回**。见 `DIAGNOSIS-TXLOFT.md`。

**处置**：打 921 补丁（跳过 `LC`/`TX_LOFT`/`TXIQ`/`RXIQC_FI`）。
代价是丢校准精度，实测日常无感。

---

### `iw phy X interface add` 返回 `-2 / -19 / -23`

```
command failed: No such device (-19)
command failed: Too many open files in system (-23)
```

**判据**：卡已经崩过，进入了"持续不可用态"。`-23` 是内核 file 句柄被反复 add/del 耗尽。

**处置**：

```sh
/etc/dual-card.sh recover      # xhci unbind/bind，约 20 秒
```

**无效的手段**（都试过）：`authorized 0/1`、单设备 `unbind/bind`、`USBDEVFS_RESET`、
重启板子（hub 有外接供电，断板子电 ≠ 断卡电）。

**如果 recover 也救不回来**：拔 hub 的外接电源线 10 秒（或拔那颗卡），再插回。

---

### `iw scan` 之后射频卡死约 10 秒，然后 `-71`

**判据**：`mt76x2u_mac_stop` 里等 RxQ 排空，`0x0a30` 永不归零，等满 200×50ms。

**处置**：打 920 补丁（200 → 20）。

**规避**：这条卡上**绝不 scan**，只用 `iw connect <SSID> <freq> <BSSID>` 直连。

---

### 驱动加载后约 34 秒必挂，`-108`，无限重枚举

```
mt76x02u_mcu_wait_resp failed with -108
usb 3-1.x: USB disconnect, device number N
（然后 devnum 与 phy 编号各 +2，无限循环）
```

**判据**：A-MSDU 聚合出的 TX 帧超过 3072 字节，bulk OUT 通道 wedge。
`-108` = `-ESHUTDOWN`。

**处置**：打 924 补丁（A-MSDU 限制到 3039）。

**不要用 `disable_usb_sg=1`**——它有效只是因为连带关掉了 TX A-MSDU，会拖慢速度。

---

## 二、连接相关

### 能扫到 SSID、能关联、但拿不到 IP

```sh
iw dev wwan0 link        # 有 Connected to
ip -4 addr show wwan0    # 没有 inet
```

**先查这两条**：

1. **MAC 是不是对的** —— `ip link show wwan0` 看 `link/ether`。
   如果学校/公司做了 MAC 白名单（无感认证），MAC 错了会走 portal，
   DHCP 有时还能拿到 IP 但上不了网。
2. **默认路由有没有** —— `ip route | grep '^default'`。
   空的话是上游没通，不是 DHCP 问题。

**`udhcpc` 手动跑一次**：

```sh
killall udhcpc; udhcpc -i wwan0 -t 10 -T 3 -q -n
```

---

### `iw connect` 报 `authentication with ... timed out`，`tx_packets=0`

**判据**：帧根本没发出去。常见三种原因：

1. **MAC 被设置成了 AP 的地址**（单卡 AP+STA 场景）→ 见 922 补丁
2. **射频校准失败** → 见 921
3. **BSSID 挑错了**（同 SSID 有多个 BSSID，信号差的那个连不上）
   → 先 `iw scan` 排序取最强的，再 `iw dev X connect SSID FREQ BSSID`

---

### 客户端连热点报 `auth_no_ack_received`（status 1026）

**判据**：AP 能发 beacon（客户端能扫到、能走到 auth 这一步），但收不到帧
（`rx_packets = 0`）。是硬件 RX 过滤器把非本机地址的帧丢了。

**只发生在单卡 AP+STA**。双卡（每卡单 vif）不需要处理。

**处置**：打 922 补丁。

---

## 三、热点相关

### hostapd 报 `Could not set channel for kernel driver` / `SIOCSIFFLAGS`

**判据**：第二个 vif 想用与第一个不同的信道。USB 版 mt76 的
`num_different_channels = 1`，两个 vif 必须同信道。

**处置**：AP 与 STA 同信道（单卡场景），或改用双卡（每卡单 vif）。

---

### hostapd 起了但客户端连不上，`iw dev wlan_ap info` 没有 ssid

**判据**：接口 `type` 还是 `managed`，说明 hostapd 没接管成功。

**排查顺序**：

1. `wpad` 有没有停 —— `ps w | grep -c '[h]ostapd'` 应该是 0
2. `iw reg get` 是不是 `country 00` —— 5G 频段会不可见，
   需要 `iw reg set CN` 并**等 8-12 秒**
3. 配置文件里有没有多余项（`country_code`、`ieee80211n`、带宽相关）——
   这些会让 hostapd 去重建 channel context，与已连的 STA 冲突

---

### AP/STA 同时跑，实际吞吐远低于协商速率

**判据看四个数一起**：

```sh
iw dev wwan0 link | grep -E 'signal|bitrate'     # 协商速率与信号
iw dev wlan_ap station dump | grep -E 'tx retries|beacon loss'
```

- 信号好（-40 到 -60 dBm）+ 协商高（300Mbps+）+ 实际慢 + **`tx retries` 每秒 +30**
  → **射频互扰**，不是带宽问题
- `beacon loss` 在增长 → 接收端被自家 AP 的发射打饱和了

**处置**：

1. AP 换到 2.4G（与 STA 的 5G 相隔 2783MHz）
2. 或用 USB 延长线把两张卡拉开 20-30cm
3. **`iw dev <if> set txpower fixed <mBm>` 在这颗芯片上不生效**，别指望降功率

---

## 四、系统层

### 开机后接口被反复拆掉

`logread` 里每 30 秒一轮：

```
wifi-scripts: Tearing down phyX
```

**判据**：`wpad` 的 `wifi-scripts` 在接管射频。

**处置**：

```sh
/etc/init.d/wpad stop && /etc/init.d/wpad disable
```

只改 `/etc/config/wireless` 为 `disabled` **不够**。

另外 `/etc/config/wireless` 里 `radio3~radio6` 的 `path` 可能直指两张卡且没有
`disabled`，也要一起删掉。

---

### `/etc/hotplug.d/` 里的脚本改名成 `.off` 还在跑

**判据**：`/sbin/hotplug-call` 的实现是遍历目录里**所有文件**并逐个 `source`，
**扩展名不起作用**。

**处置**：把文件**移出目录**，不是改名。

---

### 重启板子救不回卡

**判据**：hub 有外接供电时，hub 的下游端口从外接电源取 VBus，且多数 hub 带防倒灌，
不再从上游取电。所以断板子电，卡一直有电，固件状态机不复位。

**处置**：拔 hub 的外接电源线 10 秒（或直接拔那颗卡），再插回。

---

## 五、哪张卡需要 921？

**这是最需要谨慎的一条**——921 会让正常卡丢掉校准精度。

按这个顺序判断：

```sh
# 1. 先确认这张卡是哪张（USB 路径，不是 phy 编号）
for p in /sys/class/ieee80211/*; do
    echo "${p##*/} -> $(readlink -f $p/device | sed 's|.*/usb[0-9]/||')"
done

# 2. 用不带 921 的模块，只 up 不 connect
P=<那张卡的 phy>
iw phy "$P" interface add t type managed
ip link set t up
sleep 6

# 3. 判据
cat /sys/class/net/t/operstate        # down/up = 正常；空 = 已消失，需要 921
dmesg | tail -5 | grep -c mcu_wait_resp   # >0 = 需要 921
```

**如果两张卡都健康** → 不要打 921，用 920 + 922 + 924 就够。

**如果只有其中一张不健康** → 只能两张都用 921 版模块（同一份 .ko 服务两张卡），
或者物理上只插健康的那张 + 接受单卡。

> 想做到"只有坏卡跳过校准"需要在驱动里按 MAC 或 USB 路径判断，
> 属于可行性未验证的方向，本仓库没做。
