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

    _phy_before=$(ls /sys/class/ieee80211/ 2>/dev/null | wc -l)
    log "xhci_recover: $_n 个控制器 (phy before=$_phy_before)"
    for x in $XHCI; do
        echo "$x" > /sys/bus/platform/drivers/xhci-hcd/unbind 2>/dev/null
    done
    sleep 8
    for x in $XHCI; do
        echo "$x" > /sys/bus/platform/drivers/xhci-hcd/bind 2>/dev/null
    done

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
    [ "$_phy_after" -ge 1 ] && return 0
    return 1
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
            return 0
        fi
        log "sta: connect failed on $LOCAL_PHY"
        return 1
    }

    P13=$(phy_by_substr '-1.3')
    P11=$(phy_by_substr '-1.1')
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

setup_ap() {
    # 3-1.1 做 AP（这张卡一直稳定）；3-1.3 做 AP 会在 START_AP 后 0.4 秒崩 MCU。
    PHY=$(phy_by_substr '-1.1')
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
#ieee80211ac=1
ieee80211n=1
ht_capab=[HT40+][SHORT-GI-20][SHORT-GI-40]
#vht_oper_chwidth=1
#vht_oper_centr_freq_seg0_idx=155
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

    hostapd -B -P /var/run/hostapd-dual.pid -f /root/hostapd.log "$HAP_CONF" 2>/dev/null
    sleep 4

    # 成功判据三条齐：接口 up + 新 pidfile 里的进程活着 + operstate=up。
    # 只看 operstate 会把「hostapd 起来了又立刻崩、但接口残留 up」误判成成功。
    NEWPID=$(cat /var/run/hostapd-dual.pid 2>/dev/null)
    if [ -n "$NEWPID" ] && kill -0 "$NEWPID" 2>/dev/null \
       && [ "$(cat /sys/class/net/$AP_IF/operstate 2>/dev/null)" = "up" ]; then
        log "ap: up phy=$PHY ch=$AP_CHANNEL mac=$AP_MAC ssid=$HOTSPOT_SSID pid=$NEWPID"
        return 0
    fi
    log "ap: failed phy=$PHY (pid=${NEWPID:-none} operstate=$(cat /sys/class/net/$AP_IF/operstate 2>/dev/null))"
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
    echo $$ > /var/run/dual-card-watch.pid
    log "watch: start (interval=${COOL}s) pid=$$"
    while :; do
        sleep "$COOL"
        /root/linkwatch.sh 2>/dev/null

        # STA：接口不存在或没连上时，走一次完整 up（含 xhci 复位），
        # 因为 3-1.3 崩过之后单独重建接口是没用的，必须整套复位+重装配。
        if ! iw dev "$STA_IF" info >/dev/null 2>&1; then
            if [ "$FAIL_STA" -lt 2 ]; then
                # 关键：先看 USB 卡还在不在总线上。
                # 卡在 = 只是接口/phy 丢了 -> 只重建 STA 接口，绝不动 AP
                #         （动 AP = 热点消失，手机看到的就是 WiFi 列表里没了）
                # 卡不在 = 真掉了 -> 必须拆总线复位
                if [ -d /sys/bus/usb/devices/3-1.3 ] && [ -e /sys/bus/usb/devices/3-1.3/idProduct ]; then
                    log "watch: sta missing (fail#$FAIL_STA) but card ALIVE -> rebuild STA only (AP untouched)"
                    FAIL_STA=$((FAIL_STA + 1))
                    COOL=30
                    setup_sta || true
                else
                    log "watch: sta missing (fail#$FAIL_STA) and card GONE -> full up (含 xhci 复位)"
                    FAIL_STA=$((FAIL_STA + 1))
                    COOL=120
                    xhci_recover
                    iw reg set CN 2>/dev/null
                    sleep 2
                    setup_ap
                    setup_sta
                fi
            else
                log "watch: sta missing (fail#$FAIL_STA), backing off to 300s"
                FAIL_STA=$((FAIL_STA + 1))
                COOL=300
            fi
        elif ! iw dev "$STA_IF" link 2>/dev/null | grep -q 'Connected to'; then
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
        if [ "$AP_OK" = "0" ]; then
            if [ "$FAIL_AP" -lt 3 ]; then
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
    *) echo "usage: $0 up|sta|ap|tproxy|sbin|watch|recover|probe|status|down"; exit 2 ;;
esac

