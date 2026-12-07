# 预编译模块

**直接用，不用编译。** 对应 `01-driver-patches` 里 920 + 921 + 922 + 924 四个生产补丁。

```
k6.12.112-rockchip-armv8/
─── mt76.ko            1159872B
─── mt76-usb.ko         187800B
─── mt76x02-lib.ko      655784B
─── mt76x02-usb.ko      145808B
─── mt76x2-common.ko    227968B
─── mt76x2u.ko          228136B   ← 四个补丁都在这一个里
└── SHA256SUMS
```

## 适用条件

| 项 | 要求 |
|---|---|
| 内核 | **6.12.112**（`uname -r` 必须完全一致） |
| 架构 | aarch64（rockchip armv8） |
| 发行 | OpenWrt 25.12.6 / FriendlyWrt（musl） |
| 内核配置 | 与官方 config.buildinfo 一致（`this_module` 节大小 640） |

**内核版本不匹配会直接 insmod 失败**（`invalid module format`）。
先 `uname -r` 确认，不是 `6.12.112` 就别用这批，自己去编。

## 安装

```sh
# 板子上
mkdir -p /root/ko-backup-$(date +%H%M%S)
cp -a /lib/modules/$(uname -r)/mt76*.ko /root/ko-backup-*/    # 先备份
cp k6.12.112-rockchip-armv8/*.ko /lib/modules/$(uname -r)/
sync

# 重载（顺序：先卸上层）
for m in mt76x2u mt76x02_usb mt76x2_common mt76_usb mt76x02_lib mt76; do
    rmmod $m 2>/dev/null
done
modprobe mt76x2u
```

## 校验

```sh
cd k6.12.112-rockchip-armv8 && sha256sum -c SHA256SUMS
```

在电脑上（推荐，能顺带验证补丁是否真的编进去了）：

```sh
python3 ../04-host-tools/verify-modules.py k6.12.112-rockchip-armv8/
```

期望输出包含：

```
this_module=640  OK
[OK] 924 A-MSDU 3039 (mov #0xbdf) ×1
[OK] 920 RxQ 等待 20 (mov w20,#0x14) ×1
[OK] 921 跳过射频校准 (op7 调用点 ×0，应为 0)
[OK] 924 符号 mt76x2u_sta_add 存在
GATE: PASS
```

## 可复现性验证（patch ↔ 二进制 的对应关系）

这批 ko **就是从 `01-driver-patches` 里那四个 patch 编出来的**，可自行验证：

```sh
# 1. 在纯净 mt76 源码树（commit 39c960c3）上打四个 patch
cd <mt76-src>
git apply 01-driver-patches/920-*.patch
git apply 01-driver-patches/921-*.patch
git apply 01-driver-patches/922-*.patch
git apply 01-driver-patches/924-*.patch

# 2. 跑 build-driver.sh 重编译
../04-host-tools/build-driver.sh <openwrt-build-root> <mt76-src>

# 3. 比 md5 —— 应与下表一致（同工具链、同内核配置下）
```

| 模块 | 大小 | md5 |
|---|---|---|
| mt76.ko | 1159872 | `02c760d45d12` |
| mt76-usb.ko | 187800 | `1e0fe264cc35` |
| mt76x02-lib.ko | 655784 | `b2e41cb67bbe` |
| mt76x02-usb.ko | 145808 | `edc81376cb83` |
| mt76x2-common.ko | 227968 | `147df4034493` |
| **mt76x2u.ko** | **238840** | **`327e32b20d02`** |

补丁本身已实测：在纯净树上逐个 `git apply --check` 与四个组合应用**全部通过**（FAIL=0），
应用后的 diff stat 与编译时的工作区完全一致（5 文件 / 165 insertions / 9 deletions）。

> md5 是否逐字节一致取决于工具链版本。若不一致但 `verify-modules.py` 的四个补丁特征
> 全部命中（`mov #0xbdf` / `mov w20,#0x14` / `skip_rf_cal` 字符串 / `mt76x2u_sta_add` 符号），
> 那就是等价产物，可以放心用。

## 重要提醒

**921（跳过射频校准）是为"射频校准命令不返回"那种特定故障卡准备的。**

如果你的两张卡都正常，用这批模块会让你损失 TX LO 泄漏与 IQ 不平衡的校准精度
（能用，但发射频谱质量不是最优）。

**判断该不该用**：见 `../05-docs/TROUBLESHOOTING.md` 的「哪张卡需要 921」一节。
核心判据是——在不打 921 的模块下，`ip link set <if> up` 之后 1 秒内接口是否消失、
`dmesg` 里是否出现 `mt76x02u_mcu_wait_resp failed with -71`。
