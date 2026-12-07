#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把编译好的 mt76 模块推到板子、重载驱动、重建双卡。

用法：
    python3 deploy-modules.py --host 192.168.1.1 --modules ../02-prebuilt/k6.12.112-rockchip-armv8
    python3 deploy-modules.py --host 192.168.1.1 --modules <dir> --key ~/.ssh/id_ed25519 --reboot

行为：
    1. 校验本地模块（this_module == 640），不通过直接退出
    2. 传到板子 /tmp/，备份现有模块到 /root/ko-backup-<时间戳>/
    3. rmmod 整族 → 覆盖 → modprobe
    4. 跑 /etc/dual-card.sh up
    5. 打印状态

注意：板子上的 busybox 没有 sftp-server，所以走 exec 通道（cat > /file）传文件。
"""
import argparse
import hashlib
import os
import struct
import sys
import time

MODULES = ["mt76.ko", "mt76-usb.ko", "mt76x02-lib.ko",
           "mt76x02-usb.ko", "mt76x2-common.ko", "mt76x2u.ko"]


def this_module_size(path):
    d = open(path, "rb").read()
    e_shoff = struct.unpack_from("<Q", d, 0x28)[0]
    e_shentsize = struct.unpack_from("<H", d, 0x3A)[0]
    e_shnum = struct.unpack_from("<H", d, 0x3C)[0]
    e_shstrndx = struct.unpack_from("<H", d, 0x3E)[0]
    shstr = struct.unpack_from("<Q", d, e_shoff + e_shstrndx * e_shentsize + 0x18)[0]
    for i in range(e_shnum):
        o = e_shoff + i * e_shentsize
        n = struct.unpack_from("<I", d, o)[0]
        end = d.index(b"\x00", shstr + n)
        if b"this_module" in d[shstr + n:end]:
            return struct.unpack_from("<Q", d, o + 0x20)[0]
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="192.168.1.1")
    ap.add_argument("--user", default="root")
    ap.add_argument("--key", default=None)
    ap.add_argument("--modules", required=True, help="包含 6 个 .ko 的目录")
    ap.add_argument("--reboot", action="store_true", help="写完重启而不是只重载驱动")
    args = ap.parse_args()

    try:
        import paramiko
    except ImportError:
        print("需要 paramiko：pip install paramiko")
        return 2

    # 1. 本地校验
    print("[1/5] 校验本地模块")
    bad = False
    for m in MODULES:
        p = os.path.join(args.modules, m)
        if not os.path.exists(p):
            print(f"  缺失 {m}")
            bad = True
            continue
        tm = this_module_size(p)
        mark = "OK" if tm == 640 else f"this_module={tm} 不可加载"
        if tm != 640:
            bad = True
        print(f"  {m:18s} {os.path.getsize(p):>8}B  {mark}")
    if bad:
        print("本地模块校验失败，中止")
        return 1

    # 2. 连接
    cli = paramiko.SSHClient()
    cli.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    cli.connect(args.host, username=args.user, key_filename=args.key,
                timeout=15, allow_agent=False, look_for_keys=False)
    print(f"[2/5] 已连接 {args.user}@{args.host}")

    def run(cmd, t=180):
        _, o, e = cli.exec_command(cmd, timeout=t)
        return o.read().decode("utf-8", "replace") + e.read().decode("utf-8", "replace")

    # 3. 传文件（exec 通道，板子没有 sftp-server）
    print("[3/5] 传输模块")
    for m in MODULES:
        data = open(os.path.join(args.modules, m), "rb").read()
        stdin, stdout, _ = cli.exec_command(f"cat > /tmp/{m}")
        stdin.write(data)
        stdin.channel.shutdown_write()
        stdout.channel.recv_exit_status()
        md5_local = hashlib.md5(data).hexdigest()
        md5_remote = run(f"md5sum /tmp/{m} | cut -d' ' -f1").strip()
        print(f"  {m:18s} {len(data):>8}B  md5 {'一致' if md5_local == md5_remote else '不一致!'}")

    # 4. 备份 + 替换 + 重载
    print("[4/5] 备份并替换")
    script = f"""
TS=$(date +%H%M%S)
mkdir -p /root/ko-backup-$TS
cp -a /lib/modules/$(uname -r)/mt76*.ko /root/ko-backup-$TS/ 2>/dev/null
echo "  备份 -> /root/ko-backup-$TS"

pkill -f 'dual-card.sh' 2>/dev/null
killall hostapd 2>/dev/null
for i in $(ls /sys/class/net/ | grep -E '^wlan|^wwan'); do iw dev $i del 2>/dev/null; done
sleep 2

for m in mt76x2u mt76x02_usb mt76x2_common mt76_usb mt76x02_lib mt76; do
  rmmod $m 2>/dev/null
done
sleep 2

for n in {' '.join(MODULES)}; do
  cp -f /tmp/$n /lib/modules/$(uname -r)/$n && echo "  装 $n"
done
sync
"""
    print(run(script, 120))

    if args.reboot:
        print("  重启中...")
        try:
            cli.exec_command("sync; reboot", timeout=8)
        except Exception:
            pass
        cli.close()
        time.sleep(5)
        for _ in range(30):
            time.sleep(10)
            try:
                c2 = paramiko.SSHClient()
                c2.set_missing_host_key_policy(paramiko.AutoAddPolicy())
                c2.connect(args.host, username=args.user, key_filename=args.key,
                           timeout=6, allow_agent=False, look_for_keys=False)
                _, o, _ = c2.exec_command("cat /proc/uptime", timeout=10)
                print("  已起来:", o.read().decode().strip())
                cli = c2
                break
            except Exception:
                continue
    else:
        modprobe = f"modprobe mt76x2u && sleep 10 && /etc/dual-card.sh up"
        print(run(modprobe, 300))

    # 5. 状态
    print("[5/5] 状态")
    print(run(r'''
for i in wwan0 wlan_ap; do
  echo "  $i: state=$(cat /sys/class/net/$i/operstate 2>/dev/null || echo 不存在) ip=$(ip -4 addr show $i 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p')"
done
echo "  mcu=$(dmesg | grep -c mcu_wait_resp)  reset=$(dmesg | grep -c 'reset SuperSpeed')"
''', 60))
    cli.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
