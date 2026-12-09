#!/bin/sh
# 断线检测器：只在状态变化时写日志，用于事后追溯「到底断了什么」
# 记录三类事件：板子重启（uptime 变小）、AP 客户端掉线、wwan0 掉线
L=/root/link-events.log
ST=/root/.linkwatch-state

# 上次状态：uptime|ap_clients|wwan_state|ap_state
PREV=$(cat "$ST" 2>/dev/null)
NOW_UP=$(cut -d"." -f1 /proc/uptime)
NOW_CLI=$(iw dev wlan_ap station dump 2>/dev/null | grep -c Station)
NOW_WWAN=$(cat /sys/class/net/wwan0/operstate 2>/dev/null || echo MISSING)
NOW_AP=$(cat /sys/class/net/wlan_ap/operstate 2>/dev/null || echo MISSING)
NOW_IP=$(ip -4 addr show wwan0 2>/dev/null | awk "/inet /{print \$2; exit}")

CUR="$NOW_UP|$NOW_CLI|$NOW_WWAN|$NOW_AP"

if [ "$CUR" != "$PREV" ]; then
    T=$(date "+%m-%d %H:%M:%S")
    if [ -n "$PREV" ]; then
        P_UP=$(echo "$PREV" | cut -d"|" -f1)
        P_CLI=$(echo "$PREV" | cut -d"|" -f2)
        P_WWAN=$(echo "$PREV" | cut -d"|" -f3)
        P_AP=$(echo "$PREV" | cut -d"|" -f4)
        # 板子重启（uptime 变小）
        if [ "$NOW_UP" -lt "$P_UP" ]; then
            echo "$T  REBOOT  uptime ${P_UP}s -> ${NOW_UP}s  (上次运行了 $((P_UP/60)) 分钟)" >> "$L"
        fi
        # AP 客户端变化
        if [ "$NOW_CLI" != "$P_CLI" ]; then
            echo "$T  AP_CLIENT  ${P_CLI} -> ${NOW_CLI}" >> "$L"
        fi
        # wwan0 状态变化
        if [ "$NOW_WWAN" != "$P_WWAN" ]; then
            echo "$T  WWAN  ${P_WWAN} -> ${NOW_WWAN}  ip=${NOW_IP:--}" >> "$L"
        fi
        # AP 接口状态变化
        if [ "$NOW_AP" != "$P_AP" ]; then
            echo "$T  AP_IF  ${P_AP} -> ${NOW_AP}" >> "$L"
        fi
    else
        echo "$T  START  uptime=${NOW_UP}s ap_cli=${NOW_CLI} wwan=${NOW_WWAN} ap=${NOW_AP} ip=${NOW_IP:--}" >> "$L"
    fi
    echo "$CUR" > "$ST"
fi
