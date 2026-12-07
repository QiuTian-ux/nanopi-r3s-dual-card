#!/bin/bash
# 在 OpenWrt 构建树里编译打过补丁的 mt76 模块。
#
# 前置条件：
#   1. 已有一份同版本的 OpenWrt 构建树（本例 openwrt-25.12.6 / rockchip armv8 / kernel 6.12.112）
#   2. 该树里已经跑过一次 `make target/linux/compile`（生成内核 .config 与 include/generated），
#      否则模块编译缺头文件，会报一堆 "No such file"
#   3. 补丁对应的 mt76 源码改动已经应用（git apply 或直接改文件）
#
# 用法：
#   ./build-driver.sh /root/owrt-build/src /path/to/mt76-src
#
# 产出：build_dir/.../mt76-<ver>/.pkgdir/kmod-*/lib/modules/<kver>/*.ko
set -e

OWRT="${1:?用法: build-driver.sh <openwrt-build-root> <mt76-src>}"
MT76SRC="${2:?用法: build-driver.sh <openwrt-build-root> <mt76-src>}"

# 需要从 mt76-src 覆盖进构建目录的文件（就是被补丁改过的那些）
PATCHED_FILES="mt76x02_util.c mt76x2/usb_init.c mt76x2/usb_mac.c mt76x2/usb_phy.c mt76x2/usb.c"
# 仅调试时加的：mt76x02_usb_mcu.c（MCU 命令追踪），默认不进生产

cd "$OWRT"
export FORCE_UNSAFE_CONFIGURE=1

echo "=== [1/5] clean ==="
make package/kernel/mt76/clean > /tmp/mt76-clean.log 2>&1
echo "  EXIT=$?"

echo "=== [2/5] prepare（解压源码）==="
make package/kernel/mt76/prepare V=s > /tmp/mt76-prepare.log 2>&1
echo "  EXIT=$?"

BUILD=$(find build_dir -maxdepth 3 -type d -name 'mt76-*' | head -1)
echo "  BUILD=$BUILD"
[ -z "$BUILD" ] && { echo "FATAL: 没找到 build 目录"; exit 1; }

echo "=== [3/5] 覆盖打过补丁的源文件 ==="
for rel in $PATCHED_FILES; do
    src="$MT76SRC/$rel"
    if [ ! -f "$src" ]; then
        echo "  MISS $rel（跳过）"
        continue
    fi
    # 目标按相对路径找；找不到就按 basename 在构建树里搜
    dst="$BUILD/$rel"
    if [ ! -f "$dst" ]; then
        base=$(basename "$rel")
        dst=$(find "$BUILD" -name "$base" | head -1)
    fi
    if [ -z "$dst" ] || [ ! -f "$dst" ]; then
        echo "  NO-TARGET $rel（构建树结构异常）"
        continue
    fi
    cp -f "$src" "$dst"
    echo "  OK $rel"
done

echo "=== [4/5] compile ==="
# 注意：这里绝不能再 prepare，否则源码会被重新解压、补丁全丢
make package/kernel/mt76/compile V=s > /tmp/mt76-compile.log 2>&1
RC=$?
echo "  EXIT=$RC"
if [ $RC -ne 0 ]; then
    echo "  编译失败，最后 30 行："
    grep -iE 'error|Error' /tmp/mt76-compile.log | head -20
    tail -30 /tmp/mt76-compile.log
    exit $RC
fi

echo "=== [5/5] 产物 ==="
PKG=$(ls -d "$BUILD/.pkgdir" 2>/dev/null)
find "$PKG" -name 'mt76*.ko' 2>/dev/null | while read -r f; do
    echo "  $(basename "$f")  $(wc -c < "$f")B  md5=$(md5sum "$f" | cut -d' ' -f1)"
done

echo
echo "下一步："
echo "  python3 verify-modules.py $PKG    # 验证 this_module 与补丁特征"
echo "  python3 deploy-modules.py --modules <自己整理好的目录> --reboot"
