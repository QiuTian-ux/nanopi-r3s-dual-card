#!/bin/sh
# apply-wifi-fix.sh —— 让 netifd 彻底不管无线（幂等，可重复执行）
#
# 为什么需要这个：
#   OpenWrt 自带 /etc/hotplug.d/ieee80211/10-wifi-detect，内容是
#       [ "$ACTION" = "add" ] && { /sbin/wifi config; ubus call network.wireless retry; }
#   每次 USB 无线网卡枚举（ACTION=add）都会让 /sbin/wifi config **重新生成**
#   /etc/config/wireless 里的 radioX（指向你的 USB 网卡），netifd 拿它去配、失败
#   （`command failed: Not supported (-95)`），60 秒后 `wifi-scripts: Tearing down phyX`
#   把手工建的 wlan_ap 连根拆掉。
#
#   实测指纹：logread | grep "Tearing down"
#       radio0: wifi-scripts: Tearing down phy0
#       radio0: Reference error: left-hand side expression is null
#               In /usr/share/hostap/wdev.uc, line 182: `phy = phydev.phy;`
#
#   **停 wpad 挡不住这件事** —— wifi-scripts 属于 netifd，不是 wpad。
#
# 用法：sh apply-wifi-fix.sh
# 验证：sh apply-wifi-fix.sh verify

set -e

HP=/etc/hotplug.d/ieee80211/10-wifi-detect
BKDIR=/root/disabled

case "$1" in
verify)
    echo "=== 验证 ==="
    printf "  10-wifi-detect 存在？      "
    [ -f "$HP" ] && echo "是（未修复）" || echo "否 ✓"
    printf "  /etc/config/wireless 含 radio？  "
    grep -q "wifi-device" /etc/config/wireless 2>/dev/null && echo "是（未修复）" || echo "否 ✓"
    printf "  netifd wireless status:   "
    ubus call network.wireless status 2>/dev/null | tr -d ' \n' | head -c 40; echo
    printf "  Tearing down 计数:        "
    logread 2>/dev/null | grep -c "Tearing down" || echo 0
    printf "  uhttpd 监听 80？          "
    netstat -ltn 2>/dev/null | grep -q ":80 " && echo "是 ✓" || echo "否（脱机时打不开网页）"
    echo
    echo "  期望：10-wifi-detect 否 / radio 否 / status {} / Tearing down 0"
    exit 0
    ;;
esac

echo "=== 1) 把 10-wifi-detect 移出 hotplug 目录 ==="
# 注意：/sbin/hotplug-call 的实现是
#   for script in $(ls /etc/hotplug.d/$type/*); do [ -f $script ] && . $script; done
# 它遍历目录内**所有**文件并逐个 source，扩展名不起作用。
# 所以改名成 xxx.off / xxx.disabled **无效**，必须把文件移出目录。
if [ -f "$HP" ]; then
    mkdir -p "$BKDIR"
    mv -f "$HP" "$BKDIR/10-wifi-detect.off"
    echo "  已移走 -> $BKDIR/10-wifi-detect.off"
else
    echo "  已经不在目录里，跳过"
fi
ls /etc/hotplug.d/ieee80211/ 2>/dev/null || true

echo
echo "=== 2) 清空 /etc/config/wireless ==="
# 任何 wifi-device（radioX）段都会让 netifd/wifi-scripts 去接管 phy。
if grep -q "wifi-device" /etc/config/wireless 2>/dev/null; then
    cp -f /etc/config/wireless "/root/wireless.bak-$(date +%Y%m%d-%H%M%S)"
    cat > /etc/config/wireless <<'EOF'
# 空配置：无线完全由 /etc/dual-card.sh 手工管理。
# 任何 radioX 段都会让 netifd/wifi-scripts 去接管 phy，
# 表现为周期性 "Tearing down phyX" 把 wlan_ap 拆掉。
EOF
    echo "  已清空（原文件已备份到 /root/wireless.bak-*）"
else
    echo "  已经是空的，跳过"
fi

echo
echo "=== 3) 让 netifd 放弃无线 ==="
ubus call network.wireless down 2>/dev/null || true
sleep 1
printf "  wireless status = "
ubus call network.wireless status 2>/dev/null | tr -d ' \n' | head -c 30; echo

echo
echo "=== 4) usbcore quirk：NO_LPM + DELAY_INIT（jf）==="
# j = USB_QUIRK_NO_LPM (BIT9)，f = USB_QUIRK_DELAY_INIT (BIT5)
# 正确的字符是 jf；写成 k（LINEAR_UFRAME_INTR，BIT10）不会禁用 LPM。
if [ -f /etc/rc.local ]; then
    sed -i 's|^echo "0e8d:7612:k 05e3:0626:k".*|echo "0e8d:7612:jf 05e3:0626:j" > /sys/module/usbcore/parameters/quirks 2>/dev/null|' /etc/rc.local
    grep -n "quirks" /etc/rc.local || true
fi
echo "0e8d:7612:jf 05e3:0626:j" > /sys/module/usbcore/parameters/quirks 2>/dev/null || true
printf "  当前 quirk = "; cat /sys/module/usbcore/parameters/quirks

echo
echo "=== 5) 启用本地 Web 控制台（uhttpd，脱机也能打开）==="
# 默认是 disabled 的。不启用就只能 SSH，网页打不开。
/etc/init.d/uhttpd enable 2>/dev/null && echo "  uhttpd enabled"
/etc/init.d/uhttpd start 2>/dev/null
sleep 2
if netstat -ltn 2>/dev/null | grep -q ":80 "; then
	echo "  uhttpd 已监听 80/443 ✓"
else
	echo "  !! uhttpd 未监听，检查 /etc/config/uhttpd"
fi

echo
echo "=== 完成 ==="
echo "接着跑：/etc/dual-card.sh up"
echo "验证：  sh $0 verify"
echo
echo "⚠️ 重要：AP 必须用 20MHz no-HT，不要开 ieee80211ac / ht_capab / vht_oper_*。"
echo "   VHT80 下 mt76x2u 的 beacon 数据写进了 MT_BEACON_BASE(0xc000)、"
echo "   pre_tbtt_work 每 100ms 都在跑、write_beacon 返回成功，但硬件不发"
echo "   （MT_TX_STA_0=0x170c 的 BEACONS 计数不涨），客户端完全扫不到。"
