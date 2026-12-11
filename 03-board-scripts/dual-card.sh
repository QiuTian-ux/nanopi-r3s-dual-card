#!/bin/sh
# dual-card.sh — NanoPi R3S 双卡方案（一卡 STA 连校园网 + 一卡 AP 开热点）
#
# 硬件映射（按 USB 口固定，实测最优）：
#   3-1.3 硬件 MAC 24:69:8e:14:a9:a7  -> STA（原生 MAC，正好是校园网已注册的那个）
#   3-1.1 硬件 MAC 90:de:80:4e:33:f8  -> AP
#
# 核心结论（2026-12-07 实测）：
#   3-1.3 的 -71 崩溃由 **off-channel scan** 触发（openwrt/mt76#1144 的路径）。
#   只要 STA 侧完全不执行 `iw scan`、只用 `iw connect <SSID> <freq> <BSSID>` 直连，
#   3-1.3 可以长期稳定（实测 100 秒 mcu/reset 计数零增长）。
#   → 所以连接必须用「记住的 BSSID 直连」，scan 一律禁用（包括 watch 的重连路径）。
#
# 关键前提（缺一不可，都是踩过的坑）：
#   1. wpad 必须停：它的 wifi-scripts 会周期性 "Tearing down phyX"，把手工接口拆掉
#   2. /etc/config/wireless 里不能有 radio 定义
#   3. iw reg set CN：默认 country 00 时 5G 频段不可用
#   4. tproxy 三件套 + 关 flow offload
#   5. **失败重试要克制**：反复 iw add/del 会耗尽内核 file 句柄（Too many open files in system），
#      一旦出现就只能重启。所以看护必须低频、有上限。

set -u

STA_MAC=24:69:8e:14:a9:a7
AP_MAC=90:de:80:4e:33:f8
STA_IF=wwan0
AP_IF=wlan_ap
STA_SSID=SXIT_Teacher
STA_FREQ=5220
STA_BSSID=aa:b4:bb:8b:b3:dc
HOTSPOT_SSID='我言秋日胜春朝'
HOTSPOT_PASS='<WIFI_PASSWORD>'
AP_CHANNEL=149
AP_HWMODE=a
SB_PORT=1082
LOG=/root/dual-card.log
HAP_CONF=/etc/hostapd-dual.conf

# ---- USB 拓扑（2026-12-09 加固）----
# 实测故障链：卡的 SuperSpeed 链路静默死亡 → 之后任何驱动操作触发
# xhci「stop endpoint」命令超时 → 内核判定 "HC died" → **整个控制器**上的
# 设备全部掉线（两张卡一起），随后 watch 的 xhci_recover 又把另一个控制器
# 也拆一遍，热点必然消失几十秒。
# 加固两点：
#  ① AP 卡优先放**板载 USB2.0 口**（路径 1-1，HighSpeed，独立控制器
#     xhci-hcd.8.auto）。HS 链路实测比 SS 稳，且与 STA 不同控制器；
#  ② xhci_recover 支持只复位「掉卡的那个控制器」，另一张卡的热点不中断。
# 未挪卡时自动回落到 hub 第 1 口（3-1.1），行为与旧版一致。
USB_AP_PATTERNS="1-1 -1.1"
USB_STA_PATTERNS="-1.3"
TOPO=/root/dual-card-topo.conf

log() { echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG"; }

phy_by_substr() {
    for p in /sys/class/ieee80211/*; do
        [ -e "$p" ] || continue
        d=$(readlink -f "$p/device" 2>/dev/null)
        case "$d" in
            *"$1"*) echo "${p##*/}"; return 0 ;;
        esac
    done
    return 1
}

# 按「候选 USB 路径列表」找 phy：第一个命中的胜出（列表顺序＝优先级）
phy_by_any() {
    for _pat in $1; do
        _phy=$(phy_by_substr "$_pat" 2>/dev/null) && { echo "$_phy"; return 0; }
    done
    return 1
}

# 该角色的卡是否还在 USB 总线上（不依赖 phy / 接口是否存在）
# 参数是「路径片段」（如 "-1.3" / "1-1"），必须遍历设备名做包含匹配；
# 直接拼 /sys/bus/usb/devices/$pat 是错的（片段 ≠ 设备名，2026-12-09 实测踩过：
# 删接口时被误判成「卡真的掉了」，于是拆了控制器，把好好的 AP 也带走）。
usb_dev_present() {
    for _pat in $1; do
        for _d in /sys/bus/usb/devices/*; do
            [ -e "$_d/idProduct" ] || continue
            case "${_d##*/}" in
                *"$_pat"*) return 0 ;;
            esac
        done
    done
    return 1
}

# phy → 所属 xhci 控制器名（从 /sys/class/ieee80211/phyN/device 的反解路径取）
ctrl_of_phy() {
    _d=$(readlink -f "/sys/class/ieee80211/$1/device" 2>/dev/null) || return 1
    _c=$(echo "$_d" | sed -n 's|.*/\(xhci-hcd\.[0-9][0-9]*\.auto\)/.*|\1|p')
    [ -n "${_c:-}" ] || return 1
    echo "$_c"
}

# 拓扑缓存：角色 → 控制器。卡掉线后 /sys 里查不到它，所以每次成功建好接口时
# 记一份，watch 恢复时按它「只拆该拆的控制器」。
save_ctrl() {
    _role="$1"
    _ctl=$(ctrl_of_phy "$2") || return 0
    [ -n "${_ctl:-}" ] || return 0
    _tmp="$TOPO.tmp"
    : > "$_tmp"
    [ -f "$TOPO" ] && grep -v "^$_role=" "$TOPO" >> "$_tmp" 2>/dev/null
    echo "$_role=$_ctl" >> "$_tmp"
    mv "$_tmp" "$TOPO" 2>/dev/null
    return 0
}

load_ctrl() {
    [ -f "$TOPO" ] || return 1
    _v=$(sed -n "s/^$1=//p" "$TOPO" 2>/dev/null | head -n 1)
    [ -n "${_v:-}" ] || return 1
    echo "$_v"
}

stop_wifi_scripts() {
    /etc/init.d/wpad stop 2>/dev/null
    /etc/init.d/wpad disable 2>/dev/null
    killall -9 wpad 2>/dev/null
    ubus call network.wireless down 2>/dev/null
    log "wpad stopped/disabled"
}

# 软件级 USB 断电复位：unbind/bind xhci 控制器。
# 这是唯一能让「已经崩过、进入持续不可用态」的 3-1.3 复位的手段
# （authorized 0/1、unbind/bind 单设备、USBDEVFS_RESET 全都无效；
#   hub 有外接供电，断板子电也无效）。
xhci_recover() {
    # 可选参数：只复位指定控制器（如 `xhci_recover xhci-hcd.9.auto`）。
    # 不传 = 复位全部（开机 up 用）。分控制器复位是 2026-12-09 的加固：
    # 两张卡分属不同控制器时，一张卡崩不能把另一张的热点一起拆掉。
    _scoped="${1:-}"
    # ---- 并发锁 ----
    # 为何需要：`up` / `watch_loop` / 手动 `recover` 会并发调本函数。先到的实例 unbind
    # 之后，后到的实例 `ls .../xhci-hcd.*.auto` 会拿到空列表（实测 "0 个控制器"），
    # 于是只 sleep 不做事、白耗 20 秒；两次 bind 交错还会让随后的 setup_ap 第一次失败。
    #
    # mkdir 做原子锁（实测并发 mkdir 只有一个成功）。等待上限 30 秒。
    # stale 锁：目录 mtime 超 90 秒视为异常遗留，强制清掉。
    _XHCI_LOCK=/var/run/xhci-recover.lock
    _xhci_waited=0
    while ! mkdir "$_XHCI_LOCK" 2>/dev/null; do
        if [ -d "$_XHCI_LOCK" ]; then
            _lm=$(date -r "$_XHCI_LOCK" +%s 2>/dev/null)
            _now=$(date +%s)
            if [ -n "$_lm" ] && [ $((_now - _lm)) -gt 90 ]; then
                log "xhci_recover: stale lock $((_now - _lm))s, removing"
                rm -rf "$_XHCI_LOCK"
                continue
            fi
        fi
        if [ "$_xhci_waited" -ge 30 ]; then
            log "xhci_recover: lock held >${_xhci_waited}s, SKIP (另一次复位仍在进行)"
            return 1
        fi
        sleep 2
        _xhci_waited=$((_xhci_waited + 2))
    done
    trap 'rm -rf /var/run/xhci-recover.lock' EXIT INT TERM HUP
    [ "$_xhci_waited" -gt 0 ] && log "xhci_recover: acquired lock after ${_xhci_waited}s"

    # 拿锁后控制器列表仍可能短暂为空（上一个实例的 bind 刚提交、目录正在重建）。
    # 实测直接 ABORT 会漏掉本该能救回来的情况，改成重试 5 次 × 2 秒。
    _retry=0
    XHCI=""
    while [ "$_retry" -lt 5 ]; do
        XHCI=$(ls /sys/bus/platform/drivers/xhci-hcd/ 2>/dev/null | grep -E '^xhci-hcd\.[0-9]+\.auto$' | tr '\n' ' ')
        [ -n "$XHCI" ] && break
        _retry=$((_retry + 1))
        sleep 2
    done
    _n=$(echo $XHCI | wc -w)
    if [ "$_n" -eq 0 ]; then
        log "xhci_recover: ABORT no controllers after 5 retries (xhci-hcd 驱动异常？)"
        rm -rf "$_XHCI_LOCK"
        trap - EXIT INT TERM HUP
        return 1
    fi

    # 只复位指定控制器时必须先确认它确实在绑定列表里，否则会把空字符串
    # 写进 unbind 而静默失败（旧版踩过「0 个控制器」的同类坑）。
    if [ -n "$_scoped" ]; then
        case " $XHCI " in
            *" $_scoped "*) XHCI="$_scoped" ;;
            *)
                log "xhci_recover: 控制器 $_scoped 不在绑定列表 ($XHCI)，跳过以免误伤"
                rm -rf "$_XHCI_LOCK"
                trap - EXIT INT TERM HUP
                return 1 ;;
        esac
    fi

    _phy_before=$(ls /sys/class/ieee80211/ 2>/dev/null | wc -l)
    log "xhci_recover: $_n 个控制器 -> 复位 [$(echo $XHCI)] (phy before=$_phy_before)"
    for x in $XHCI; do
        echo "$x" > /sys/bus/platform/drivers/xhci-hcd/unbind 2>/dev/null
    done
    sleep 8
    for x in $XHCI; do
        echo "$x" > /sys/bus/platform/drivers/xhci-hcd/bind 2>/dev/null
    done


    # ---- 强制 USB2 / HighSpeed（2026-12-11 定案）----
    # AP 卡(0e8d:7612 在 3-1.1) 的 SuperSpeed 接口会让 xhci-hcd.9.auto
    # 在枚举后约 5 秒 "xHCI host not responding" -> "HC died; cleaning up"，
    # 一次把 hub 和两张卡全部带走，且复位后重演（实测 5 分钟内 7 次）。
    # 唯一稳定解：bind 之后极快禁用 USB3 root hub 的 port1，
    # 强迫整个 hub 走 USB2 半边（480Mbps）。实测禁用后 HC died 不再增长，
    # 两张卡都正常枚举成 phy。480Mbps 对 70Mbps 校园网出口有 4 倍余量。
    _pi=0
    _pdis=""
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

    # 关键：不能固定 sleep 12 就返回。实测 bind 后 12 秒 phy 仍可能为 0
    # （日志 "done, phys=0"），导致锁被过早释放、下一个实例在中间态里看到空控制器。
    # 改成轮询：等到 phy 数恢复到 _phy_before（或至少 1）为止，上限 40 秒。
    _want=$_phy_before
    [ "$_want" -lt 1 ] && _want=1
    _wait=0
    while [ "$_wait" -lt 40 ]; do
        _now_phy=$(ls /sys/class/ieee80211/ 2>/dev/null | wc -l)
        [ "$_now_phy" -ge "$_want" ] && break
        sleep 2
        _wait=$((_wait + 2))
    done
    _phy_after=$(ls /sys/class/ieee80211/ 2>/dev/null | wc -l)
    log "xhci_recover: done, phys=$_phy_after (waited ${_wait}s)"

    rm -rf "$_XHCI_LOCK"
    trap - EXIT INT TERM HUP
    ensure_ctrl_bound
    # 重新枚举后设备实例是新的，power/LPM 设置全部复位，必须重做
    apply_usb_stability
    [ "$_phy_after" -ge 1 ] && return 0
    return 1
}

# 把「漏绑」的 xhci 控制器绑回去。
# 为什么需要：xhci_recover 是 unbind → sleep → bind 两段式。如果执行到一半
# 被杀（ssh 通道断开发 SIGHUP、看护与手动同时调用、板子恰好在这时重启），
# 控制器就停在 unbind 状态：`/sys/bus/platform/drivers/xhci-hcd/` 里看不到它，
# 之后任何 recover 都会以「控制器不在绑定列表」为由跳过，两张卡永远回不来
# （2026-12-09 实测踩到：9.auto 漏绑，phy 一直为空）。
# 判据：/sys/bus/platform/devices/ 里存在、但不在 drivers/xhci-hcd/ 下 = 漏绑。
ensure_ctrl_bound() {
    _bound=0
    for _d in $(ls /sys/bus/platform/devices/ 2>/dev/null | grep -E '^xhci-hcd\.[0-9]+\.auto$'); do
        [ -d "/sys/bus/platform/drivers/xhci-hcd/$_d" ] && continue
        log "xhci: $_d 处于泄漏的 unbind 状态 -> 重新 bind"
        echo "$_d" > /sys/bus/platform/drivers/xhci-hcd/bind 2>/dev/null
        _bound=1
    done
    [ "$_bound" = "1" ] && { sleep 3; log "xhci: bind 后控制器 [$(ls /sys/bus/platform/drivers/xhci-hcd/ | grep xhci-hcd | tr '\n' ' ')]"; }
    return 0
}



# USB 链路稳定性（每次重新枚举都要重做，因为设备实例是新建的）：
#   ① 根端口 U1/U2 全关（`usb3_lpm_permit=0`）—— 来自 raspberrypi/linux#5060 的做法；
#   ② hub 与两张卡 `power/control=on`，禁止自动挂起（挂起/恢复会走一遍 U 状态切换）；
#   ③ 设备级 NO_LPM 由 usbcore.quirks 的 k 标志负责（见 up 分支）。
# 这些都不是「根治」（上游结论见 05-docs/STATE.md 的调研一节），但把
# 「SS 链路因电源管理静默失联」这条可能路径压到最小。
apply_usb_stability() {
    for _p in /sys/bus/usb/devices/usb3/*/usb3-port* /sys/bus/usb/devices/usb2/*/usb2-port*; do
        [ -e "$_p/usb3_lpm_permit" ] || continue
        [ "$(cat "$_p/usb3_lpm_permit" 2>/dev/null)" = "0" ] || echo 0 > "$_p/usb3_lpm_permit" 2>/dev/null
    done
    for _d in /sys/bus/usb/devices/*; do
        [ -e "$_d/power/control" ] || continue
        case "${_d##*/}" in
            3-1|2-1|3-1.*|2-1.*) [ "$(cat "$_d/power/control" 2>/dev/null)" = "on" ] || echo on > "$_d/power/control" 2>/dev/null ;;
        esac
    done
    return 0
}

# 探测某张卡能否真正建接口；不行就先做一次 xhci 复位
ensure_card_usable() {
    P=$(phy_by_substr "$1")
    [ -z "${P:-}" ] && { xhci_recover; P=$(phy_by_substr "$1"); }
    [ -z "${P:-}" ] && return 1
    iw phy "$P" interface add __probe type managed 2>/dev/null
    if [ -e /sys/class/net/__probe ]; then
        iw dev __probe del 2>/dev/null
        return 0
    fi
    log "card($1) probe failed -> xhci_recover"
    xhci_recover
    return 0
}

setup_sta() {
    # 3-1.3（原生 MAC 24:69，校园网已注册）优先；它一旦崩过、且 xhci 软复位也压不住时，
    # 降级用 3-1.1 做 STA 保证至少能上网（此时 AP 就没有了）。
    # 前提：绝不 scan，只用 iw connect <SSID> <freq> <BSSID> 直连。
    _setup_sta_on() {
        LOCAL_PHY="$1"
        ALLOW_SCAN="${2:-0}"
        [ -z "${LOCAL_PHY:-}" ] && return 1
        if ! iw dev "$STA_IF" info >/dev/null 2>&1; then
            iw phy "$LOCAL_PHY" interface add "$STA_IF" type managed 2>/dev/null
            sleep 1
        fi
        iw dev "$STA_IF" info >/dev/null 2>&1 || { log "sta: create failed on $LOCAL_PHY"; return 1; }
        ip link set "$STA_IF" down 2>/dev/null
        CUR=$(cat /sys/class/net/$STA_IF/address 2>/dev/null | tr 'A-Z' 'a-z')
        [ "$CUR" != "$STA_MAC" ] && ip link set "$STA_IF" address "$STA_MAC" 2>/dev/null
        ip link set "$STA_IF" up 2>/dev/null
        sleep 2
        # 3-1.3 上 scan 会触发 mcu -71，绝不允许；3-1.1 稳定，scan 一次能帮助射频校准
        # （实测：3-1.1 上先 scan 再 connect 成功率明显更高）
        if [ "$ALLOW_SCAN" = "1" ]; then
            iw dev "$STA_IF" scan >/dev/null 2>&1
            sleep 2
        fi
        if ! iw dev "$STA_IF" link 2>/dev/null | grep -q 'Connected to'; then
            iw dev "$STA_IF" connect "$STA_SSID" "$STA_FREQ" "$STA_BSSID" 2>/dev/null
            sleep 10
        fi
        if ! iw dev "$STA_IF" link 2>/dev/null | grep -q 'Connected to'; then
            iw dev "$STA_IF" connect "$STA_SSID" "$STA_FREQ" "$STA_BSSID" 2>/dev/null
            sleep 10
        fi
        if iw dev "$STA_IF" link 2>/dev/null | grep -q 'Connected to'; then
            ip -4 addr flush dev "$STA_IF" 2>/dev/null
            udhcpc -i "$STA_IF" -t 10 -T 3 -q -n >/dev/null 2>&1
            log "sta: connected phy=$LOCAL_PHY mac=$STA_MAC ip=$(ip -4 addr show $STA_IF 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p')"
            save_ctrl STA "$LOCAL_PHY"
            return 0
        fi
        log "sta: connect failed on $LOCAL_PHY"
        return 1
    }

    P13=$(phy_by_any "$USB_STA_PATTERNS")
    P11=$(phy_by_any "$USB_AP_PATTERNS")
    if [ -n "${P13:-}" ] && _setup_sta_on "$P13" 0; then return 0; fi

    # 关键：绝不 fallback 到 3-1.1。
    # 3-1.1 是 AP 卡，同 phy 上再建 STA 会：
    #   ① 需要同信道（AP ch149 vs STA ch44，必冲突）
    #   ② add_interface 覆盖 MT_MAC_ADDR → AP 的 beacon 源地址变错，客户端收不到
    #   ③ 拆掉 AP 才能建 STA
    # 所以 STA 只在 3-1.3 上重试。3-1.3 崩了就让上层（watch）走 xhci 复位，
    # 而不是拿 AP 卡当备份——那样等于用「有热点」换「能上网」，两个都保不住。
    log "sta: 3-1.3 failed, NOT falling back (would tear down the AP)"
    return 1
}

# ── 带宽阶梯（80 → 40 → 20 MHz），带自动回升与防抖 ─────────────────────────
# 规则：80MHz 断联 3 次 -> 40MHz；40MHz 再断联 6 次 -> 20MHz；
#       降档后稳定 6 小时 -> 试探回升一档；试探后 30 分钟内再断 -> 立刻退回并翻倍等待。
#
# 实际场景的坑（本文件逐个堵掉，改动前请读这段）：
#   ① 一次故障会被看护连续多轮看到（每轮 10–30s），若每轮都计数，
#      一次控制器死亡就能把 80MHz 直接打到 40MHz。→ DROP_COOLDOWN=600s 冷却。
#   ② 回升后 probe 标记必须会过期；否则几小时后的普通断联会被误判成
#      「试探失败」，把档位退回还把等待时间翻倍。→ 超过 PROBE_WINDOW 自动清 0。
#   ③ 板子没有 RTC：重启后时钟可能是 1970，随后 NTP 才校正。写入时间戳时
#      必须判「可信」；不可信的时间只记计数、不记时间，避免时间跳变后
#      立刻误触发回升。
#   ④ 状态文件必须原子写（tmp + mv），否则掉电留下空文件 = 阶梯被悄悄清零。
#   ⑤ 20MHz 是最后一档，不再累计计数（否则 drops 会无限增长、显示 N/99）。
BW_STATE=/root/dual-card-bw.state
BW_BASE_WAIT=21600      # 6 小时
BW_MAX_WAIT=86400       # 24 小时
BW_PROBE_WINDOW=1800    # 试探期 30 分钟
BW_DROP_COOLDOWN=300    # 同一次故障的重复计数冷却 5 分钟（看护每 10–30s 一轮，一次故障会连续看到 2–4 轮）

# 可信时钟才返回秒数，否则返回 0（板子无 RTC，重启初期时间不可信）
bw_now() {
    _n=$(date +%s 2>/dev/null)
    case "$_n" in ''|*[!0-9]*) echo 0; return ;; esac
    [ "$_n" -lt 1000000000 ] && { echo 0; return; }   # 早于 2001 年 = 时钟没同步
    echo "$_n"
}

bw_get_level() {
    _l=1
    if [ -f "$BW_STATE" ]; then
        _l=$(sed -n 's/^level=//p' "$BW_STATE" 2>/dev/null)
    fi
    case "$_l" in 0|1|2) echo "$_l" ;; *) echo 1 ;; esac
}
bw_get_drops() {
    _d=0
    [ -f "$BW_STATE" ] && _d=$(sed -n 's/^drops=//p' "$BW_STATE" 2>/dev/null)
    case "$_d" in ''|*[!0-9]*) echo 0 ;; *) echo "$_d" ;; esac
}
bw_get_field() {
    _v=$(sed -n "s/^$1=//p" "$BW_STATE" 2>/dev/null)
    case "$_v" in ''|*[!0-9]*) echo "$2" ;; *) echo "$_v" ;; esac
}
# 原子写：先写 tmp 再 mv（同一文件系统，mv 是原子替换）
bw_save() {   # $1=level $2=drops $3=ts $4=wait $5=probe $6=lastdrop
    _tmp="$BW_STATE.tmp"
    printf 'level=%s\ndrops=%s\nts=%s\nwait=%s\nprobe=%s\nlastdrop=%s\n' \
        "$1" "$2" "${3:-0}" "${4:-$BW_BASE_WAIT}" "${5:-0}" "${6:-0}" > "$_tmp" 2>/dev/null \
        && mv -f "$_tmp" "$BW_STATE" 2>/dev/null
}
bw_name() { case "$1" in 0) echo 80MHz ;; 1) echo 40MHz ;; 2) echo 20MHz ;; *) echo "?" ;; esac; }
bw_thr()  { case "$1" in 0) echo 3 ;; 1) echo 6 ;; *) echo 99 ;; esac; }

bw_set() {
    case "$1" in
        drop) bw_drop; return $? ;;   # 自测用：模拟一次断联
        reset) rm -f "$BW_STATE"; log "bw: 状态已清空（下次 setup_ap 按默认 40MHz）"; return 0 ;;
        0|80) bw_save 0 0 "$(bw_now)" "$BW_BASE_WAIT" 0 0; log "bw: 手动设为 80MHz"; return 0 ;;
        1|40) bw_save 1 0 "$(bw_now)" "$BW_BASE_WAIT" 0 0; log "bw: 手动设为 40MHz"; return 0 ;;
        2|20) bw_save 2 0 "$(bw_now)" "$BW_BASE_WAIT" 0 0; log "bw: 手动设为 20MHz"; return 0 ;;
        "")   _l=$(bw_get_level)
              echo "level=$_l ($(bw_name "$_l")) drops=$(bw_get_drops)/$(bw_thr "$_l") probe=$(bw_get_field probe 0) wait=$(bw_get_field wait $BW_BASE_WAIT)s ts=$(bw_get_field ts 0) lastdrop=$(bw_get_field lastdrop 0) now=$(bw_now)"
              return 0 ;;
    esac
    echo "用法: $0 bw [80|40|20|drop|reset]"; return 1
}

# 记一次断联；返回 0 = 触发了档位变化（调用方必须重建 AP 让新带宽生效）
bw_drop() {
    _lvl=$(bw_get_level)
    _now=$(bw_now)
    _wait=$(bw_get_field wait $BW_BASE_WAIT)
    _probe=$(bw_get_field probe 0)
    _ts=$(bw_get_field ts 0)
    _last=$(bw_get_field lastdrop 0)
    _thr=$(bw_thr "$_lvl")

    # ③ 时间不可信时清掉所有时间戳，只保留计数（避免时间跳变后的假回升/假探测）
    if [ "$_now" = "0" ]; then _ts=0; _last=0; fi

    # ② probe 过期就不再算「试探失败」
    if [ "$_probe" = "1" ] && [ "$_now" != "0" ] && [ "$_ts" != "0" ] \
       && [ $(( _now - _ts )) -gt "$BW_PROBE_WINDOW" ]; then
        _probe=0
    fi

    # ① 冷却期内不重复计数（一次故障跨多轮只算一次）
    if [ "$_now" != "0" ] && [ "$_last" != "0" ] && [ $(( _now - _last )) -lt "$BW_DROP_COOLDOWN" ]; then
        return 1
    fi

    # ⑤ 已在最低档：不再累计
    if [ "$_lvl" = "2" ]; then
        bw_save 2 0 "$_ts" "$_wait" 0 "$_last"
        return 1
    fi

    _d=$(( $(bw_get_drops) + 1 ))

    # 试探期失败 -> 退回上一档 + 等待翻倍
    if [ "$_probe" = "1" ]; then
        _back=$((_lvl + 1)); [ "$_back" -gt 2 ] && _back=2
        _wait=$(( _wait * 2 )); [ "$_wait" -gt "$BW_MAX_WAIT" ] && _wait=$BW_MAX_WAIT
        bw_save "$_back" 0 "$_now" "$_wait" 0 "$_now"
        log "bw: 试探 $(bw_name "$_lvl") 失败 -> 退回 $(bw_name "$_back")，下次尝试间隔 ${_wait}s"
        return 0
    fi

    if [ "$_d" -ge "$_thr" ]; then
        _nl=$((_lvl + 1))
        bw_save "$_nl" 0 "$_now" "$_wait" 0 "$_now"
        log "bw: 断联 ${_d}/${_thr} -> 降级 $(bw_name "$_lvl") => $(bw_name "$_nl")"
        return 0
    fi

    bw_save "$_lvl" "$_d" "$_now" "$_wait" 0 "$_now"
    log "bw: 断联 ${_d}/${_thr}（当前 $(bw_name "$_lvl")）"
    return 1
}

# 每个看护周期调一次：稳定够久就试探回升一档；返回 0 = 档位变了（需重建 AP）
bw_maybe_up() {
    _lvl=$(bw_get_level); [ "$_lvl" = "0" ] && return 1
    _now=$(bw_now)
    _ts=$(bw_get_field ts 0)
    _wait=$(bw_get_field wait $BW_BASE_WAIT)
    _probe=$(bw_get_field probe 0)

    # ③ 时钟不可信 / 没有时间基线：只补基线，不做判断
    if [ "$_now" = "0" ] || [ "$_ts" = "0" ]; then
        bw_save "$_lvl" "$(bw_get_drops)" 0 "$_wait" "$_probe" "$(bw_get_field lastdrop 0)"
        return 1
    fi
    # 时间回跳（ts 在未来）：以现在为新基线，避免永远等不到
    if [ "$_ts" -gt "$_now" ]; then
        bw_save "$_lvl" "$(bw_get_drops)" "$_now" "$_wait" "$_probe" "$(bw_get_field lastdrop 0)"
        return 1
    fi
    [ $(( _now - _ts )) -lt "$_wait" ] && return 1

    _up=$((_lvl - 1))
    bw_save "$_up" 0 "$_now" "$_wait" 1 "$(bw_get_field lastdrop 0)"
    log "bw: 稳定 ${_wait}s -> 试探回升 $(bw_name "$_lvl") => $(bw_name "$_up")（${BW_PROBE_WINDOW}s 内再断联就退回）"
    return 0
}

setup_ap() {
    # AP 卡优先板载 USB2.0 口（1-1，HighSpeed + 独立控制器 8.auto），
    # 其次 hub 第 1 口（3-1.1，SuperSpeed + 与 STA 共用 9.auto）。
    # 3-1.3 做 AP 会在 START_AP 后 0.4 秒崩 MCU，只作最后降级。
    PHY=$(phy_by_any "$USB_AP_PATTERNS")
    [ -z "${PHY:-}" ] && PHY=$(phy_by_substr '-1.3')
    [ -z "${PHY:-}" ] && { log "ap: no phy found"; return 1; }

    # 如果 STA 已经占了同一个 phy（降级模式：3-1.3 不可用），就不能再建 AP，
    # 否则同一 phy 上 AP/STA 信道冲突，既起不来又会拖累 STA。
    STA_WIPHY=$(iw dev "$STA_IF" info 2>/dev/null | sed -n 's/.*wiphy \([0-9][0-9]*\).*/\1/p')
    AP_WIPHY=${PHY#phy}
    if [ -n "${STA_WIPHY:-}" ] && [ "$STA_WIPHY" = "$AP_WIPHY" ]; then
        log "ap: skipped (phy $PHY 已被 STA 占用，需 3-1.3 恢复才能真正双卡)"
        return 1
    fi

    # ---- 幂等检查 ----
    # 目的：手动跑 `dual-card.sh ap` 或未来任何「只想确保 AP 在」的调用，
    # 若 AP 本来就好好的，不要 killall hostapd 无谓中断。
    #
    # ⚠️ 边界（别误解）：本检查**不能**避免「STA 崩掉时 AP 客户端掉线」——
    # watch_loop 的 full-up 路径会先调 xhci_recover，而两张卡在同一个 xhci
    # 控制器（xhci-hcd.9.auto）的同一个 hub（2-1）下，unbind/bind 会把 AP 卡
    # 一起重新枚举，AP 接口在调用 setup_ap 之前就已经消失了。
    # 这是 USB 拓扑决定的，软件无解。
    #
    # 四条同时成立才算「无需重建」：
    #   ① 按当前常量算出的期望 conf 与磁盘上的一致（cmp）
    #   ② 接口存在且 operstate=up
    #   ③ pidfile 里的 hostapd 进程还活着（kill -0）
    #   ④ 接口 MAC 与 AP_MAC 一致
    # 注意：重建路径用 cp -f 把 EXPECT 落到 HAP_CONF，保证下次 cmp 必然通过；
    #       若两边各写一份 heredoc，一个空格差异就会导致每次都误判「变了」。
    EXPECT=/tmp/hap-expected.conf

    # 带宽自动降级阶梯（用户 2026-12-09 要求）：
    #   L0 = 80MHz（VHT80, center 155）
    #   L1 = 40MHz（HT40+）
    #   L2 = 20MHz（HT20，不触发 HT_SCAN）
    # 降级触发靠「断联计数」：控制器复位一次算一次，AP 重建失败一次算一次。
    #   80MHz 断联 3 次 -> 40MHz；40MHz 再断联 6 次 -> 20MHz；20MHz 不再降。
    # 状态存 /root/dual-card-bw.state（跨重启保留），否则每次开机都从 80 重来，
    # 会在一个已知不稳的带宽上反复烧时间。
    BW_LEVEL=$(bw_get_level)
    BW_DROPS=$(bw_get_drops)
    case "$BW_LEVEL" in
        0) AP_HT='[HT40+][SHORT-GI-20][SHORT-GI-40]'; AP_AC='ieee80211ac=1'
           AP_VHT1='vht_oper_chwidth=1'; AP_VHT2='vht_oper_centr_freq_seg0_idx=155' ;;
        2) AP_HT='[SHORT-GI-20]'; AP_AC=''; AP_VHT1=''; AP_VHT2='' ;;
        *) AP_HT='[HT40+][SHORT-GI-20][SHORT-GI-40]'; AP_AC=''; AP_VHT1=''; AP_VHT2='' ;;
    esac
    rm -f "$EXPECT"
    cat > "$EXPECT" <<EOF
driver=nl80211
hw_mode=$AP_HWMODE
channel=$AP_CHANNEL
interface=$AP_IF
bridge=br-lan
ssid=$HOTSPOT_SSID
wpa=2
wpa_passphrase=$HOTSPOT_PASS
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
$AP_AC
ieee80211n=1
# 带宽由 bw 阶梯决定（当前 L$BW_LEVEL，已累计断联 $BW_DROPS 次）：
#   L0=80MHz / L1=40MHz / L2=20MHz。HT40/HT80 都需要 hostapd 先做一次
#   「次级信道共存扫描」(HT_SCAN)；mt76x2u 的 5G scan 不可靠时扫不回来，
#   hostapd 会停在 HT_SCAN（接口 operstate=up 但不开 AP-ENABLED、不发 beacon）。
#   那种启动失败的处理办法是重启 hostapd（setup_ap 会重试），
#   连续失败则由 bw_drop 计为一次断联，接阶梯降级。
ht_capab=$AP_HT
$AP_VHT1
$AP_VHT2
EOF

    # EXPECT 渲染失败时绝不往下走（否则 cp 一份空/残缺 conf 出去，AP 会带着
    # 缺 ssid 或 channel 的配置启动，hostapd 报错退出，比不重建更糟）。
    if [ ! -s "$EXPECT" ]; then
        log "ap: ABORT expected-conf empty (/tmp 写满?), keep existing conf untouched"
        return 1
    fi
    if ! grep -q "^ssid=$HOTSPOT_SSID$" "$EXPECT" || ! grep -q "^channel=$AP_CHANNEL$" "$EXPECT"; then
        log "ap: ABORT expected-conf malformed (ssid/channel missing), keep existing conf untouched"
        return 1
    fi

    AP_LIVE=0
    HPID=$(cat /var/run/hostapd-dual.pid 2>/dev/null)
    if iw dev "$AP_IF" info >/dev/null 2>&1 \
       && [ "$(cat /sys/class/net/$AP_IF/operstate 2>/dev/null)" = "up" ] \
       && [ -n "$HPID" ] && kill -0 "$HPID" 2>/dev/null; then
        AP_LIVE=1
    fi
    CUR_MAC=$(cat /sys/class/net/$AP_IF/address 2>/dev/null | tr 'A-Z' 'a-z')
    WANT_MAC=$(echo "$AP_MAC" | tr 'A-Z' 'a-z')
    if [ "$AP_LIVE" = "1" ] && cmp -s "$EXPECT" "$HAP_CONF" && [ "$CUR_MAC" = "$WANT_MAC" ]; then
        log "ap: unchanged, keep running (phy=$PHY ch=$AP_CHANNEL pid=$HPID)"
        save_ctrl AP "$PHY"
        return 0
    fi
    # ---- 幂等检查结束 ----

    killall hostapd 2>/dev/null
    sleep 1
    if ! iw dev "$AP_IF" info >/dev/null 2>&1; then
        iw phy "$PHY" interface add "$AP_IF" type managed 2>/dev/null
        sleep 1
    fi
    iw dev "$AP_IF" info >/dev/null 2>&1 || { log "ap: create failed"; return 1; }

    ip link set "$AP_IF" down 2>/dev/null
    CUR=$(cat /sys/class/net/$AP_IF/address 2>/dev/null | tr 'A-Z' 'a-z')
    [ "$CUR" != "$WANT_MAC" ] && ip link set "$AP_IF" address "$AP_MAC" 2>/dev/null

    cp -f "$EXPECT" "$HAP_CONF"

    # 成功判据四条齐：接口 up + pidfile 进程活着 + operstate=up + **hostapd 真到了 AP-ENABLED**。
    # 第四条是 2026-12-09 19:55 补上的真事故：HT40 要先做一次 HT_SCAN，
    # mt76x2u 的 5G scan 经常扫不回来，hostapd 就停在 HT_SCAN —— 接口 up、
    # pid 活着、iw 里 ssid/channel/width 全对、operstate=up，**但一个 beacon 都不发**，
    # 手机看到 SSID 却连不上（用户原话「拒绝接入」）。operstate 完全区分不出来，
    # 唯一判据是 logread 里那行 `wlan_ap: AP-ENABLED`。所以这里改成「起 → 等 → 不行就重起」。
    _en_before=$(logread 2>/dev/null | grep -c 'wlan_ap) entered forwarding')
    _try=0
    _ok=0
    while [ "$_try" -lt 3 ]; do
        _try=$((_try + 1))
        if [ "$_try" -gt 1 ]; then
            killall hostapd 2>/dev/null
            sleep 2
            log "ap: 重试启动 ($_try/3)"
        fi
        hostapd -B -P /var/run/hostapd-dual.pid -f /root/hostapd.log "$HAP_CONF" 2>/dev/null
        _i=0
        while [ "$_i" -lt 12 ]; do
            sleep 2
            _i=$((_i + 1))
            _en_now=$(logread 2>/dev/null | grep -c 'wlan_ap) entered forwarding')
            [ "$_en_now" -gt "$_en_before" ] && { _ok=1; break; }
        done
        [ "$_ok" = "1" ] && break
        log "ap: 30s 内没看到 wlan_ap 进 forwarding（hostapd 没真正启用），重来"
    done

    NEWPID=$(cat /var/run/hostapd-dual.pid 2>/dev/null)
    if [ "$_ok" = "1" ] && [ -n "$NEWPID" ] && kill -0 "$NEWPID" 2>/dev/null \
       && [ "$(cat /sys/class/net/$AP_IF/operstate 2>/dev/null)" = "up" ]; then
        log "ap: up phy=$PHY ch=$AP_CHANNEL mac=$AP_MAC ssid=$HOTSPOT_SSID pid=$NEWPID (enabled)"
        save_ctrl AP "$PHY"
        return 0
    fi
    log "ap: failed phy=$PHY (pid=${NEWPID:-none} operstate=$(cat /sys/class/net/$AP_IF/operstate 2>/dev/null) enabled=$_ok try=$_try)"
    return 1
}



setup_tproxy() {
    ip rule del fwmark 1 lookup 100 2>/dev/null
    ip rule add fwmark 1 lookup 100 2>/dev/null
    ip route add local 0.0.0.0/0 dev lo table 100 2>/dev/null

    nft delete table inet singbox 2>/dev/null
    nft add table inet singbox 2>/dev/null
    nft 'add chain inet singbox prerouting { type filter hook prerouting priority mangle; policy accept; }' 2>/dev/null
    nft add rule inet singbox prerouting ip daddr { 0.0.0.0/8, 10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4, 255.255.255.255/32 } return 2>/dev/null
    nft add rule inet singbox prerouting iifname "br-lan" meta l4proto { tcp, udp } meta mark set 1 tproxy ip to :$SB_PORT accept 2>/dev/null

    uci set firewall.@defaults[0].flow_offloading='0' 2>/dev/null
    uci set firewall.@defaults[0].flow_offloading_hw='0' 2>/dev/null
    uci commit firewall 2>/dev/null
    fw4 reload >/dev/null 2>&1
    log "tproxy: rule/route/nft installed, flow offload off"
}

setup_singbox() {
    SB=$(find /tmp /usr/bin /etc/sing-box -maxdepth 3 -name sing-box -type f 2>/dev/null | head -1)
    if [ -z "$SB" ]; then
        mkdir -p /tmp/sb
        tar -xzf /etc/sing-box/bin/sing-box.tar.gz -C /tmp/sb 2>/dev/null
        SB=$(find /tmp/sb -name sing-box -type f 2>/dev/null | head -1)
        [ -n "$SB" ] && chmod +x "$SB"
    fi
    [ -z "$SB" ] && { log "singbox: binary missing"; return 1; }

    if pgrep -f 'sing-box run' >/dev/null 2>&1; then
        log "singbox: already running pid=$(pgrep -f 'sing-box run' | head -1)"
        return 0
    fi
    killall -9 sing-box 2>/dev/null
    sleep 2
    mkdir -p /tmp/log
    setsid "$SB" run -c /etc/sing-box/config.json >/root/sing-box.log 2>&1 </dev/null &
    sleep 8
    if pgrep -f 'sing-box run' >/dev/null 2>&1; then
        log "singbox: started pid=$(pgrep -f 'sing-box run' | head -1) binary=$SB"
        return 0
    fi
    log "singbox: start failed"
    return 1
}

watch_loop() {
    # 看护：AP 接口被 3-1.3 的周期性 reset 带走时重建。
    # 纪律（踩过的坑）：幂等 + 指数退避 + 上限 + 只重建缺失的那一个，绝不"为了干净"先删。
    FAIL_AP=0
    FAIL_STA=0
    COOL=10
    LAST_AP_TX=""
    # AP 假活检测基线（mcu_wait_resp 总数）
    LAST_MCU=$(dmesg 2>/dev/null | grep -c 'mcu_wait_resp')
    echo $$ > /var/run/dual-card-watch.pid
    log "watch: start (interval=${COOL}s) pid=$$"
    while :; do
        sleep "$COOL"
        # 每轮先自愈「控制器漏绑」：这是 recover 被中途打断留下的半死状态，
        # 不清掉会让后面所有 recover 都被「控制器不在绑定列表」挡住。
        ensure_ctrl_bound
        # 稳定足够久就试探回升一档（降档后的自动复原，用户梯幇的补完）
        bw_maybe_up && {
            log "watch: 试探回升档位 -> 重建 AP 让新带宽生效"
            killall hostapd 2>/dev/null; sleep 2; setup_ap || true
        }
        /root/linkwatch.sh 2>/dev/null

        # STA：接口不存在或没连上时，走一次完整 up（含 xhci 复位），
        # 因为 3-1.3 崩过之后单独重建接口是没用的，必须整套复位+重装配。
        if ! iw dev "$STA_IF" info >/dev/null 2>&1; then
            if [ "$FAIL_STA" -lt 2 ]; then
                # 关键：先看 USB 卡还在不在总线上。
                # 卡在 = 只是接口/phy 丢了 -> 只重建 STA 接口，绝不动 AP
                #         （动 AP = 热点消失，手机看到的就是 WiFi 列表里没了）
                # 卡不在 = 真掉了 -> 必须拆总线复位
                if usb_dev_present "$USB_STA_PATTERNS"; then
                    log "watch: sta missing (fail#$FAIL_STA) but card ALIVE -> rebuild STA only (AP untouched)"
                    FAIL_STA=$((FAIL_STA + 1))
                    COOL=30
                    setup_sta || true
                else
                    # 卡真掉了 = 它所在的控制器的 HC 挂了（"HC died"）。
                    # 只复位这一个控制器：若 AP 卡在另一个控制器上，热点不受影响。
                    _sc=$(load_ctrl STA); [ -n "${_sc:-}" ] || _sc=xhci-hcd.9.auto
                    log "watch: sta missing (fail#$FAIL_STA) and card GONE -> recover $_sc only"
                    bw_drop; if [ "$?" = "0" ]; then
                        log "watch: 带宽档位已变更 -> 重建 AP 让新带宽生效"
                        killall hostapd 2>/dev/null; sleep 2; setup_ap || true
                    fi
                    FAIL_STA=$((FAIL_STA + 1))
                    COOL=120
                    xhci_recover "$_sc"
                    iw reg set CN 2>/dev/null
                    sleep 2
                    setup_sta
                    # AP 只有在它自己也掉了的时候才重建（分控制器复位的意义就在这里）
                    if [ -e "/sys/class/net/$AP_IF" ] && [ "$(cat /sys/class/net/$AP_IF/operstate 2>/dev/null)" = "up" ]; then
                        log "watch: ap still up -> keep it (scoped recovery, no AP outage)"
                    else
                        setup_ap
                    fi
                fi
            else
                log "watch: sta missing (fail#$FAIL_STA), backing off to 300s"
                FAIL_STA=$((FAIL_STA + 1))
                COOL=300
            fi
        elif ! iw dev "$STA_IF" link 2>/dev/null | grep -q 'Connected to'; then
            # 关键提速：接口还在但没连上时，先看卡还在不在总线上。
            # 卡已经掉了（= 控制器死了）就不要再傻等 iw connect 的 3 次重试
            # （2026-12-09 20:18 实测白等 24 秒），直接进控制器复位。
            if ! usb_dev_present "$USB_STA_PATTERNS"; then
                _sc=$(load_ctrl STA); [ -n "${_sc:-}" ] || _sc=xhci-hcd.9.auto
                log "watch: sta not connected AND card GONE -> skip reconnect, recover $_sc"
                bw_drop; if [ "$?" = "0" ]; then
                        log "watch: 带宽档位已变更 -> 重建 AP 让新带宽生效"
                        killall hostapd 2>/dev/null; sleep 2; setup_ap || true
                    fi
                xhci_recover "$_sc"
                iw reg set CN 2>/dev/null
                sleep 2
                setup_sta || true
                if [ -e "/sys/class/net/$AP_IF" ] && [ "$(cat /sys/class/net/$AP_IF/operstate 2>/dev/null)" = "up" ]; then
                    log "watch: ap still up -> keep it"
                else
                    setup_ap || true
                fi
                FAIL_STA=0
                COOL=30
                continue
            fi
            log "watch: sta not connected -> reconnect (no scan)"
            setup_sta || true
        else
            # 已连接但没 IP（DHCP 失败 / 租约丢了）也要补 —— 实测出现过
            # "wwan0 operstate=up + link Connected + 无 IP"，而旧逻辑走这个 else
            # 直接 FAIL_STA=0 当一切正常，结果板子看着 online 却完全不能上网。
            # 只续租 DHCP，不重建接口（重建会连带影响 AP）。
            _sta_ip=$(ip -4 addr show "$STA_IF" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p')
            if [ -z "$_sta_ip" ]; then
                if [ "$FAIL_STA" -lt 3 ]; then
                    log "watch: sta connected but NO IP -> renew dhcp (fail#$FAIL_STA)"
                    FAIL_STA=$((FAIL_STA + 1))
                    udhcpc -i "$STA_IF" -t 8 -T 3 -q -n >/dev/null 2>&1
                    log "watch: after renew, ip=$(ip -4 addr show $STA_IF 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p')"
                else
                    log "watch: sta no-ip persists (fail#$FAIL_STA), raising COOL"
                    FAIL_STA=$((FAIL_STA + 1))
                    COOL=120
                fi
            else
                FAIL_STA=0
            fi
        fi

        # AP：接口不存在或 hostapd 没了才重建
        AP_OK=0
        if [ -e "/sys/class/net/$AP_IF" ] && [ "$(cat /sys/class/net/$AP_IF/operstate 2>/dev/null)" = "up" ]; then
            AP_OK=1
        fi
        # 注：曾想用 tx_packets 增量判「AP 看着 up 其实不发帧」，实测不可行——
        # beacon 走 mt76x02_write_beacon 直接进硬件队列，不计入 netdev tx_packets；
        # 空闲 AP 的 tx_packets 天然就是 0。用它会每轮误判并重启 hostapd。
        # 「发了但客户端收不到」只能靠客户端侧确认。

        # 「AP 假活」检测：接口 up + hostapd 活着，但卡的 MCU 已经不应答。
        # 判据：内核 mcu_wait_resp 计数增长（-110 = 300ms 超时）。
        # 2026-12-09 19:20 实测踩到：3-1.1 在 18:06 连发 12 条 -110 之后再不发帧，
        # hostapd 仍抱着 wlan_ap、operstate=up、pid 有效，手机 18:15 被
        # "deauthenticated due to inactivity" 踢掉后一直连不上，看护完全看不出来，
        # 白瞎了 1 小时 40 分。这种假活只能靠内核计数发现，恢复必须动控制器
        # （killall hostapd 单独重启不够，卡已经楔死）。
        _mcu_now=$(dmesg 2>/dev/null | grep -c 'mcu_wait_resp')
        case "${_mcu_now:-0}" in ''|*[!0-9]*) _mcu_now=0 ;; esac
        if [ "$_mcu_now" -lt "${LAST_MCU:-0}" ]; then
            LAST_MCU=$_mcu_now          # dmesg 环形缓冲回绕，重新对齐基线
        fi
        if [ "$_mcu_now" -gt "${LAST_MCU:-0}" ]; then
            log "watch: mcu_wait_resp ${LAST_MCU:-0} -> $_mcu_now (AP 卡 MCU 不应答 = 假活) -> 复位控制器并重建两张卡"
            LAST_MCU=$_mcu_now
            killall hostapd 2>/dev/null
            _ac=$(load_ctrl AP); [ -n "${_ac:-}" ] || _ac=xhci-hcd.9.auto
            xhci_recover "$_ac"
            iw reg set CN 2>/dev/null
            sleep 2
            setup_ap || true
            setup_sta || true
            LAST_MCU=$(dmesg 2>/dev/null | grep -c 'mcu_wait_resp')
            FAIL_AP=0
            FAIL_STA=0
            COOL=30
            continue
        fi

        if [ "$AP_OK" = "0" ]; then
            if [ "$FAIL_AP" -lt 3 ]; then
                # 卡不在总线上时先复位它自己的控制器（只第一次尝试做，避免每轮狂拆）。
                if [ "$FAIL_AP" -eq 0 ] && ! usb_dev_present "$USB_AP_PATTERNS"; then
                    _ac=$(load_ctrl AP); [ -n "${_ac:-}" ] || _ac=xhci-hcd.9.auto
                    log "watch: ap down + card GONE -> recover $_ac only"
                    bw_drop; if [ "$?" = "0" ]; then
                        log "watch: 带宽档位已变更 -> 重建 AP 让新带宽生效"
                        killall hostapd 2>/dev/null; sleep 2; setup_ap || true
                    fi
                    xhci_recover "$_ac"
                    iw reg set CN 2>/dev/null
                    sleep 2
                fi
                log "watch: ap down (fail#$FAIL_AP) -> rebuild"
                if setup_ap; then
                    FAIL_AP=0
                    COOL=10
                else
                    FAIL_AP=$((FAIL_AP + 1))
                    COOL=60
                fi
            elif [ "$FAIL_AP" -lt 6 ]; then
                FAIL_AP=$((FAIL_AP + 1))
                COOL=180
                log "watch: ap still down (fail#$FAIL_AP), backing off to ${COOL}s"
            else
                log "watch: ap gave up after $FAIL_AP failures, backing off to 600s (card may come back)"
                FAIL_AP=0
                COOL=600
            fi
        else
            FAIL_AP=0
            COOL=10
        fi
    done
}


status() {
    echo "--- phy ---"
    for p in /sys/class/ieee80211/*; do
        [ -e "$p" ] || continue
        echo "${p##*/} -> $(readlink -f $p/device 2>/dev/null | sed 's|.*/usb[0-9]/||') mac=$(cat $p/macaddress 2>/dev/null)"
    done
    echo "--- interfaces ---"
    for i in "$STA_IF" "$AP_IF"; do
        [ -e "/sys/class/net/$i" ] && echo "$i state=$(cat /sys/class/net/$i/operstate 2>/dev/null) mac=$(cat /sys/class/net/$i/address 2>/dev/null)" || echo "$i MISSING"
    done
    echo "--- sta ip / route ---"
    ip -4 addr show "$STA_IF" 2>/dev/null | grep inet
    ip route 2>/dev/null | grep '^default'
    echo "--- tproxy ---"
    ip rule 2>/dev/null | grep -c 'fwmark 0x1 lookup 100'
    nft list table inet singbox 2>/dev/null | grep -c 'tproxy ip to'
    echo "--- sing-box ---"
    pgrep -f 'sing-box run' | head -1
    echo "--- topo ---"
    cat "$TOPO" 2>/dev/null || echo "(no topo cache yet)"
    echo "--- errors ---"
    echo "mcu=$(dmesg 2>/dev/null | grep -c mcu_wait_resp) txurb=$(dmesg 2>/dev/null | grep -c 'tx urb failed') reset=$(dmesg 2>/dev/null | grep -c 'reset SuperSpeed')"
}

case "${1:-up}" in
    up)
        stop_wifi_scripts
        # 本机 3-1.3 那张卡在 MCU_CAL_TX_LOFT/TXIQ/RXIQC_FI 这组射频校准命令上
        # 不返回响应（300ms 超时 -> 端点 STALL -> USB reset -> 接口 up 后消失）。
        # 驱动侧已把它做成 module_param（默认 0 = 走完整校准）。
        # 校准发生在「接口 up」时、不是模块加载时，所以在这里写 sysfs 就来得及
        # ——OpenWrt 的 kmodloader 不认 modprobe 的参数语法，只能走这条路。
        # 好卡请删掉下面这一行（会走完整校准，发射频谱质量更好）。
        if [ -w /sys/module/mt76x2u/parameters/skip_rf_cal ]; then
            echo 1 > /sys/module/mt76x2u/parameters/skip_rf_cal 2>/dev/null
            log "module: skip_rf_cal=$(cat /sys/module/mt76x2u/parameters/skip_rf_cal 2>/dev/null)"
        fi
        # 开机时 3-1.3 常处于"崩过"的坏态（hub 外接供电，重启不断卡电），
        # 先做一次 xhci unbind/bind（软件 USB 断电），这是唯一有效的复位手段。
        # 代价：所有 USB 设备重新枚举约 20 秒，AP 也必须在这之后重建。
        ensure_ctrl_bound
        # 稳定足够久就试探回升一档（降档后的自动复原，用户梯幇的补完）
        bw_maybe_up && {
            log "watch: 试探回升档位 -> 重建 AP 让新带宽生效"
            killall hostapd 2>/dev/null; sleep 2; setup_ap || true
        }
        # USB 稳定性：给两张卡 + hub 打 NO_LPM(k)。
        # 注意内核 6.12 的字母表：k = USB_QUIRK_NO_LPM（b 是 RESET_RESUME，别写错）。
        # LPM(U1/U2) 是 SuperSpeed 静默失联的常见成因，而本机故障正是「SS 链路无声死亡
        # → 下一次端点操作让 xhci stop-endpoint 超时 → HC died」。
        # 该参数在「设备枚举」时生效，所以必须写在 xhci_recover 之前。
        if [ -w /sys/module/usbcore/parameters/quirks ]; then
            _Q="0e8d:7612:jfk 05e3:0626:j 2109:0817:jo"
            [ "$(cat /sys/module/usbcore/parameters/quirks 2>/dev/null)" = "$_Q" ] ||
                echo "$_Q" > /sys/module/usbcore/parameters/quirks 2>/dev/null
            log "usb: quirks=$(cat /sys/module/usbcore/parameters/quirks 2>/dev/null)"
        fi
        xhci_recover
        iw reg set CN 2>/dev/null
        sleep 3
        setup_ap
        setup_sta
        setup_tproxy
        setup_singbox
        pgrep -f 'dual-card.sh watch_loop' >/dev/null 2>&1 || setsid /etc/dual-card.sh watch_loop >/dev/null 2>&1 </dev/null &
        status
        ;;
    recover) xhci_recover ;;
    bind)    ensure_ctrl_bound; ls /sys/bus/platform/drivers/xhci-hcd/ | grep xhci-hcd ;;
    bw)      bw_set "${2:-}" ;;
    usb)     apply_usb_stability
             echo "lpm=$(cat /sys/bus/usb/devices/usb3/3-0:1.0/usb3-port1/usb3_lpm_permit 2>/dev/null) 3-1=$(cat /sys/bus/usb/devices/3-1/power/control 2>/dev/null) 3-1.1=$(cat /sys/bus/usb/devices/3-1.1/power/control 2>/dev/null) 3-1.3=$(cat /sys/bus/usb/devices/3-1.3/power/control 2>/dev/null)" ;;
    probe)   ensure_card_usable "${2:--1.3}" && echo probe-ok || echo probe-fail ;;
    sta)    setup_sta ;;
    ap)     setup_ap ;;
    tproxy) setup_tproxy ;;
    sbin)   setup_singbox ;;
    watch)  _WP=/var/run/dual-card-watch.pid
            if [ -f "$_WP" ] && kill -0 "$(cat $_WP 2>/dev/null)" 2>/dev/null; then
                echo "watch already running pid=$(cat $_WP)"
                exit 0
            fi
            rm -f "$_WP"
            echo "starting watch loop"
            setsid /etc/dual-card.sh watch_loop >/dev/null 2>&1 </dev/null &
            sleep 3
            _N="$(cat "$_WP" 2>/dev/null)"
            if [ -n "$_N" ] && kill -0 "$_N" 2>/dev/null; then
                echo "watch pid=$_N"
            else
                echo "watch START FAILED (no pidfile)"; exit 1
            fi ;;
    watch_loop) watch_loop ;;
    status) status ;;
    down)
        pkill -f 'dual-card.sh watch_loop' 2>/dev/null
        killall hostapd 2>/dev/null
        killall -9 sing-box 2>/dev/null
        nft delete table inet singbox 2>/dev/null
        ip rule del fwmark 1 lookup 100 2>/dev/null
        for i in "$STA_IF" "$AP_IF"; do iw dev "$i" del 2>/dev/null; done
        log "down"
        ;;
    *) echo "usage: $0 up|sta|ap|tproxy|sbin|watch|recover|bind|bw|usb|probe|status|down"; exit 2 ;;
esac

