#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""部署 tcp_bbr.ko 并对比 cubic vs bbr 的单流吞吐"""
import time
import paramiko

KEY = r"E:\WorkBuddyProjects\_refs\nanopi\01-prereq\keys\id_ed25519"


def conn(timeout=15):
    c = paramiko.SSHClient()
    c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    c.connect("192.168.1.1", username="root", key_filename=KEY, timeout=timeout,
              allow_agent=False, look_for_keys=False)
    return c


def run(c, cmd, t=120):
    i, o, e = c.exec_command(cmd, timeout=t)
    return o.read().decode("utf-8", "replace") + e.read().decode("utf-8", "replace")


print("=== 1) 从 WSL 复制 tcp_bbr.ko 到本地临时目录 ===")
import subprocess
r = subprocess.run(["wsl", "-d", "Ubuntu-22.04", "-e", "bash", "-c",
                    "cp -f /root/owrt-build/src/build_dir/target-aarch64_generic_musl/"
                    "linux-rockchip_armv8/linux-6.12.112/net/ipv4/tcp_bbr.ko "
                    "/mnt/e/WorkBuddyProjects/_tmp/tcp_bbr.ko && "
                    "md5sum /mnt/e/WorkBuddyProjects/_tmp/tcp_bbr.ko && "
                    "ls -l /mnt/e/WorkBuddyProjects/_tmp/tcp_bbr.ko"],
                   capture_output=True, text=True, timeout=60)
print(r.stdout or r.stderr)

data = open(r"E:\WorkBuddyProjects\_tmp\tcp_bbr.ko", "rb").read()
print(f"  本地大小: {len(data)} 字节")

c = conn()

print("\n=== 2) 上传到板子 ===")
ch = c.get_transport().open_session()
ch.exec_command("cat > /tmp/tcp_bbr.ko")
ch.sendall(data)
ch.shutdown_write()
print("  upload exit:", ch.recv_exit_status())
print(run(c, "ls -l /tmp/tcp_bbr.ko; md5sum /tmp/tcp_bbr.ko"))

print("=== 3) insmod 测试 ===")
print(run(c, "insmod /tmp/tcp_bbr.ko 2>&1; echo rc=$?; lsmod | grep bbr; echo 'available:'; cat /proc/sys/net/ipv4/tcp_available_congestion_control"))

print("\n=== 4) 测速函数（可靠版：uptime 秒 + rx_bytes）===")
TEST = r"""
measure() {
    R1=$(cat /sys/class/net/wwan0/statistics/rx_bytes)
    T1=$(cut -d. -f1 /proc/uptime)
    wget -T 40 -O /dev/null "http://speed.cloudflare.com/__down?bytes=40000000&m=$1" 2>/dev/null
    T2=$(cut -d. -f1 /proc/uptime)
    R2=$(cat /sys/class/net/wwan0/statistics/rx_bytes)
    D=$((T2-T1)); [ "$D" -lt 1 ] && D=1
    B=$((R2-R1))
    echo "      ${D}s  $((B/1024/1024))MB  => $(( B*8/D/1000000 )) Mbps"
}
"""

print("\n=== 5) CUBIC 基线（单流 40MB ×3）===")
print(run(c, TEST + """
echo bbr > /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null
echo cubic > /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null
echo "  cc=$(cat /proc/sys/net/ipv4/tcp_congestion_control)"
""" + "\n".join([f'measure "c{i}"' for i in (1, 2, 3)]), 300))

print("\n=== 6) BBR（单流 40MB ×3）===")
print(run(c, TEST + """
echo bbr > /proc/sys/net/ipv4/tcp_congestion_control
echo "  cc=$(cat /proc/sys/net/ipv4/tcp_congestion_control)"
qdisc=$(cat /proc/sys/net/core/default_qdisc)
echo "  qdisc=$qdisc"
""" + "\n".join([f'measure "b{i}"' for i in (1, 2, 3)]), 300))

print("\n=== 7) 4 并发对照（BBR）===")
print(run(c, """
R1=$(cat /sys/class/net/wwan0/statistics/rx_bytes); T1=$(cut -d. -f1 /proc/uptime)
for i in 1 2 3 4; do wget -T 40 -O /dev/null "http://speed.cloudflare.com/__down?bytes=20000000&p=$i" 2>/dev/null & done
wait
T2=$(cut -d. -f1 /proc/uptime); R2=$(cat /sys/class/net/wwan0/statistics/rx_bytes)
D=$((T2-T1)); [ "$D" -lt 1 ] && D=1; B=$((R2-R1))
echo "  4x20MB: ${D}s  $((B/1024/1024))MB => $(( B*8/D/1000000 )) Mbps"
""", 300))

c.close()
