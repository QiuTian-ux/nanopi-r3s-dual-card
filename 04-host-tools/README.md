# 电脑侧工具

**在电脑上跑**，不是板上。三个脚本，各自独立，不需要一起用。

| 脚本 | 什么时候用 |
|---|---|
| `verify-modules.py` | 拿到一批 .ko，想确认能不能加载、补丁是否真的编进去了 |
| `deploy-modules.py` | 把编好的模块推到板子、重载驱动、重建双卡 |
| `build-driver.sh` | 改了补丁，要重新编译 |

---

## verify-modules.py

```sh
python3 verify-modules.py ../02-prebuilt/k6.12.112-rockchip-armv8/
python3 verify-modules.py /path/to/mt76x2u.ko        # 也可以只查一个
```

检查：

1. **`this_module` 节大小 == 640** —— 不满足则 insmod 必失败，这是最容易被忽略的坑
2. `mt76x2u.ko` 里的四个补丁特征：
   - `mov w4, #0xbdf` → A-MSDU 3039 生效
   - `mov w20, #0x14` → RxQ 等待 20 生效
   - `mov w1, #0x7` 调用点 == 0 → 射频校准已跳过
   - 符号 `mt76x2u_sta_add` 存在
3. 同目录有 `SHA256SUMS` 时逐文件校验

退出码 0 = 全通过，1 = 有失败项，可直接接 CI。

需要 `aarch64-linux-gnu-objdump`（没有会跳过补丁特征检查，只验 this_module）。
Ubuntu：`apt install binutils-aarch64-linux-gnu`

---

## deploy-modules.py

```sh
python3 deploy-modules.py --host 192.168.1.1 \
    --modules ../02-prebuilt/k6.12.112-rockchip-armv8 \
    --key ~/.ssh/id_ed25519 --reboot
```

流程：

1. 本地校验（`this_module` 不对直接退出，不会传上去）
2. 传到 `/tmp/`，逐个比对 md5
3. 备份现有模块到 `/root/ko-backup-<时间戳>/`
4. `rmmod` 整族 → 覆盖 → `modprobe`
5. `--reboot` 则重启，否则直接 `/etc/dual-card.sh up`
6. 打印 `wwan0` / `wlan_ap` 状态与错误计数

**为什么不用 scp/sftp**：这类 OpenWrt（busybox）默认不带 `sftp-server` 子系统，
paramiko 的 `open_sftp()` 会报 `EOF during negotiation`。脚本走 exec 通道
（`cat > /tmp/x` + `shutdown_write`），SSH 通道是 8 位干净的，二进制没问题。

依赖：`pip install paramiko`

---

## build-driver.sh

```sh
./build-driver.sh /root/owrt-build/src /root/mt76-src
```

**前置条件**（缺一不可）：

1. 一份同版本的 OpenWrt 构建树（本例 openwrt-25.12.6 / rockchip armv8 / kernel 6.12.112）
2. 该树里**已经跑过一次 `make target/linux/compile`**——这会生成内核 `.config` 与
   `include/generated/autoconf.h`。没有它，模块编译会报一堆 "No such file"，
   看起来像源码缺失，其实是缺内核头。
   第一次跑大约 **2 小时**（`time: target/linux/compile#7652.14`）。
3. mt76 源码改动已应用（`git apply` 或直接改文件）

**最容易踩的坑：编译顺序**

```
clean → prepare → 覆盖改动文件 → compile
```

- `clean` 之后 `prepare` 会**重新解压源码**，把你放在 build_dir 里的改动全覆盖掉
- `compile` 也不会替你保留改动
- **所以必须一次做完**，中途不能插第二次 `prepare`
- `compile` 结束后 build_dir 里的源码会被删（只剩 `.pkgdir`），这是 OpenWrt 的正常行为，
  不要以为"源码丢了"

**产物位置**：

```
build_dir/target-<arch>_musl/<target>/mt76-<ver>/.pkgdir/
    kmod-mt76x2u/lib/modules/6.12.112/mt76x2u.ko
    ...
```

**为什么 .pkgdir 里的 ko 比板上的大**：那是未 strip 的（带调试符号）。
直接拷到板子能用；要省空间再 `strip --strip-debug`（但会丢符号，调试时别 strip）。

**部署前必须跑 `verify-modules.py`**——尤其确认 `this_module == 640`。

---

## 交叉编译环境速查

```sh
# WSL / Ubuntu
sudo apt install binutils-aarch64-linux-gnu      # objdump / nm，验证用
sudo apt install build-essential                 # 构建树自身需要
```

OpenWrt 构建树自带交叉 gcc（在 `staging_dir/toolchain-*/bin/`），不需要另装
`gcc-aarch64-linux-gnu`——但装了也不冲突，板子上没有编译器所以只能在电脑上编。
