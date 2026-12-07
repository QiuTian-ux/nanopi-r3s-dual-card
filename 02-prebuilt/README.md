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

## 重要提醒

**921（跳过射频校准）是为"射频校准命令不返回"那种特定故障卡准备的。**

如果你的两张卡都正常，用这批模块会让你损失 TX LO 泄漏与 IQ 不平衡的校准精度
（能用，但发射频谱质量不是最优）。

**判断该不该用**：见 `../05-docs/TROUBLESHOOTING.md` 的「哪张卡需要 921」一节。
核心判据是——在不打 921 的模块下，`ip link set <if> up` 之后 1 秒内接口是否消失、
`dmesg` 里是否出现 `mt76x02u_mcu_wait_resp failed with -71`。
