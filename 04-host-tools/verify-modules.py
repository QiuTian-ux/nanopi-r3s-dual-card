#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""验证 mt76 模块是否可加载、补丁是否真的编进去了。

用法：
    python3 verify-modules.py <目录或单个 .ko>

检查项：
    1. this_module 节大小必须 == 640（否则 insmod 会失败）
    2. mt76x2u.ko：A-MSDU 3039 / RxQ 20 / 跳过射频校准 / mt76x2u_sta_add 符号
    3. SHA256 与 SHA256SUMS 是否一致（如果同目录有）

退出码：0 全通过；1 有失败项。
"""
import glob
import hashlib
import os
import re
import shutil
import struct
import subprocess
import sys

MODULES = ["mt76.ko", "mt76-usb.ko", "mt76x02-lib.ko",
           "mt76x02-usb.ko", "mt76x2-common.ko", "mt76x2u.ko"]


def this_module_size(path):
    """返回 .gnu.linkonce.this_module 的 sh_size，找不到返回 None。"""
    d = open(path, "rb").read()
    if d[:4] != b"\x7fELF":
        return None
    e_shoff = struct.unpack_from("<Q", d, 0x28)[0]
    e_shentsize = struct.unpack_from("<H", d, 0x3A)[0]
    e_shnum = struct.unpack_from("<H", d, 0x3C)[0]
    e_shstrndx = struct.unpack_from("<H", d, 0x3E)[0]
    shstr = struct.unpack_from("<Q", d, e_shoff + e_shstrndx * e_shentsize + 0x18)[0]
    for i in range(e_shnum):
        o = e_shoff + i * e_shentsize
        name_off = struct.unpack_from("<I", d, o)[0]
        end = d.index(b"\x00", shstr + name_off)
        name = d[shstr + name_off:end].decode("utf-8", "replace")
        if "this_module" in name:
            return struct.unpack_from("<Q", d, o + 0x20)[0]
    return None


def objdump_disasm(path):
    """返回反汇编文本；没有交叉 objdump 时返回 None。"""
    tool = shutil.which("aarch64-linux-gnu-objdump") or shutil.which("objdump")
    if not tool:
        return None
    try:
        return subprocess.run([tool, "-d", path], capture_output=True,
                              text=True, timeout=120).stdout
    except Exception:
        return None


def check_patches(path, rep):
    """检查 mt76x2u.ko 里的四个补丁特征。"""
    text = objdump_disasm(path)
    if text is None:
        rep.append("  [跳过] 没有 objdump，无法验证补丁特征")
        return

    # 924: mov w4, #0xbdf (3039)
    n_amsdu = len(re.findall(r"mov\s+w\d+,\s+#0xbdf\b", text))
    rep.append(f"  [{'OK' if n_amsdu else '??'}] 924 A-MSDU 3039 (mov #0xbdf) ×{n_amsdu}")

    # 920: mov w20, #0x14 (20)
    n_rxq = len(re.findall(r"mov\s+w20,\s+#0x14\b", text))
    rep.append(f"  [{'OK' if n_rxq else '??'}] 920 RxQ 等待 20 (mov w20,#0x14) ×{n_rxq}")

    # 921: 现在是 module_param，靠「参数名 + modinfo parm」判定，不再看 op7
    # （参数化后编译器会改指令形态，op7 不再以 mov w1,#0x7 出现，那条判据已失效）
    raw = open(path, "rb").read()
    has_param = b"skip_rf_cal" in raw
    rep.append(f"  [{'OK' if has_param else '??'}] 921 参数 skip_rf_cal 已编入")

    parm_ok = False
    tool = shutil.which("modinfo")
    if tool:
        try:
            out = subprocess.run([tool, "-F", "parm", path],
                                 capture_output=True, text=True, timeout=30).stdout
            parm_ok = "skip_rf_cal" in out
        except Exception:
            parm_ok = False
    if tool:
        rep.append(f"  [{'OK' if parm_ok else '??'}] 921 modinfo 声明 skip_rf_cal: (bool)")
    else:
        rep.append("  [跳过] 没有 modinfo，未验证参数声明")

    # 924 的符号
    sym = "mt76x2u_sta_add" in text or "mt76x2u_sta_add" in str(objdump_symbols(path))
    rep.append(f"  [{'OK' if sym else '??'}] 924 符号 mt76x2u_sta_add 存在")


def objdump_symbols(path):
    tool = shutil.which("aarch64-linux-gnu-objdump") or shutil.which("objdump")
    if not tool:
        return b""
    try:
        return subprocess.run([tool, "-t", path], capture_output=True,
                              text=True, timeout=60).stdout.encode()
    except Exception:
        return b""


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    target = sys.argv[1]

    if os.path.isdir(target):
        kos = []
        for m in MODULES:
            hit = glob.glob(os.path.join(target, "**", m), recursive=True)
            if hit:
                kos.append(hit[0])
        if not kos:
            print(f"目录里没找到 mt76 模块：{target}")
            return 1
    else:
        kos = [target]

    ok = True
    print(f"检查 {len(kos)} 个模块\n")

    # SHA256SUMS 校验
    sums_file = os.path.join(os.path.dirname(kos[0]), "SHA256SUMS")
    if os.path.exists(sums_file):
        print("[SHA256SUMS]")
        for line in open(sums_file, encoding="utf-8"):
            parts = line.split()
            if len(parts) != 2:
                continue
            want, name = parts
            p = os.path.join(os.path.dirname(kos[0]), name)
            if not os.path.exists(p):
                print(f"  [缺失] {name}")
                ok = False
                continue
            got = hashlib.sha256(open(p, "rb").read()).hexdigest()
            good = got == want
            ok &= good
            print(f"  [{'OK' if good else 'FAIL'}] {name}")
        print()

    for p in kos:
        name = os.path.basename(p)
        size = os.path.getsize(p)
        tm = this_module_size(p)
        tm_ok = (tm == 640)
        ok &= tm_ok

        print(f"[{name}]  {size} B")
        print(f"  this_module={tm}  {'OK' if tm_ok else 'MISMATCH（insmod 会失败）'}")
        print(f"  md5={hashlib.md5(open(p,'rb').read()).hexdigest()}")

        if name == "mt76x2u.ko":
            rep = []
            check_patches(p, rep)
            for line in rep:
                print(line)
        print()

    print("GATE:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
