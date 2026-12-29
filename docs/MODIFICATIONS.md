# 修改清单（相对 ImmortalWrt 主线）

记录本适配相对 **ImmortalWrt `openwrt-25.12` @ `8ad73ba`**（2026-12-23，Linux 6.12.122）
增加了什么、改了什么，以及明确没有动什么。

---

## 一句话总结

主线已经包含 MT7987、MT7990（mt76）、MT5700M（cdc_ncm）所需的全部支持。
本适配**没有新增内核补丁**，只是把主线已有的内核模块按需打开。相对主线增加了：

1. 一个 SD-only 板级 device profile 和一份板级 DTS（`mt7987a-nradio-c2000-max.dts`）；
2. rootfs 默认配置（网桥、双频 AP、防火墙、IPv6 中继）；
3. 一套**可组合的变体机制**：三个轴（`MODEM` / `WIFI` / `PWM_FAN`）各带若干
   互斥变体，包选择、三方源、rootfs 覆盖层、补丁、设备树片段都按轴叠加，
   互斥符号自动生成并双向校验，见 [`VARIANTS.md`](VARIANTS.md)；
   蜂窝栈现有 `qmodem`（默认）、`mt5700`、`5gmodem`、`simple`
   （`overlay/modem/simple/` 里的简易脚本）；
4. SD 双系统打包方式（u-boot-env + kernel FIT + rootfs squashfs/f2fs）；rootfs 在首次启动时
   扩到整张卡（`src/c2000-growfs.c` + preinit 钩子）；
5. SD 系统内 `sysupgrade`（tar + `emmc_upgrade_tar`）和对应的升级包产物；
   不生成 NAND 镜像，也不再保留 FIT 升级分支。

---

## 1. 源码改动

### 1.1 修改的现有文件（3 个）

| 文件 | 改动 | 目的 |
|---|---|---|
| `target/linux/mediatek/image/filogic.mk` | 新增 `Device/nradio_c2000-max`（`IMAGES` 置空，不生成标准镜像） | 注册 SD-only 设备、DTS、包列表 |
| `target/linux/mediatek/filogic/base-files/etc/board.d/02_network` | 加入 `nradio,c2000-max`（+1 行） | 首次启动生成 lan/wan |
| `target/linux/mediatek/filogic/base-files/lib/upgrade/platform.sh` | 新增 `nradio_sd_part_size()` / `nradio_sd_member_size()` / `nradio_sd_tar_ok()`，并让 check/do_upgrade/copy_config 直接走 SD tar 路径 | SD-only 升级校验与写入；见 §4.1 |

对应 `patches/0001`–`0003`。

### 1.2 新增文件（板级 DTS 与 Wi-Fi 片段，不在补丁里）

| 文件 | 用途 |
|---|---|
| `dts/mt7987a-nradio-c2000-max.dts` | 唯一的板级 DTS，SD 启动使用 |
| `dts/wifi-mt76.dtsi` | Wi-Fi 轴的设备树片段：`pcie@0,0` 下的 `mt7990@0,0` |

板级 DTS `#include "mt7987b.dtsi"`、compatible 写 `mediatek,mt7987b`
（实机 BL2 为 MT7987B、2 核，不再声明 CPU2/3），并保留 512 MB `memory` 覆盖。
文件名里的 `mt7987a` 是历史命名，profile 和打包脚本沿用该路径。

设备树以前放在 `patches/0004`（一个 600 行的「新增文件」补丁）。为了让 Wi-Fi
驱动栈可切换，板级 DTS 改成仓库里的真实文件，`build.sh` 每次构建时把它和
**当前 Wi-Fi 变体**的片段一起拷进源码树（片段被拷成 `nradio-wifi.dtsi`，板级
DTS 末尾 `#include` 它）。这样换驱动只换一个片段文件，不需要重新生成补丁。

默认构建里 DTS 的 `&fan` / `&pwm` 是 `disabled`——板上只有 PWM 风扇接口、出厂
不带风扇。`patches/hw/pwmfan/0005-dts-enable-pwm-fan.patch` 只把这两个节点改回
`okay`，仅在 `PWM_FAN=1` 时应用，并由下一轮构建回滚。

### 1.3 构建配置与变体机制

`configs/config` 是完整的 `.config`，相对主线默认值只多出 f2fs 工具支持与
设备默认包。`configs/diffconfig` 是同一份差异的精简形式。

**`configs/config` 与变体无关**：Wi-Fi 和蜂窝的包都不在这里，而是在
`configs/variants/<轴>/<id>.config` 里按轴组合。构建时：

1. 以 `configs/config` 为底；
2. 把同轴**未选中**变体的每个 `CONFIG_*=y` 自动写成 `# ... is not set`；
3. 追加各轴选中变体的 `.config`；
4. `make defconfig`；
5. **正向校验**（选中的包必须都在 `.config` 里）+ **负向校验**（其它变体独有的包
   必须都不在），任一失败就中止。`wifi/mt76hnat` 会再次声明 `wifi/mt76` 的驱动包，
   这类由**选中变体自己声明**的共享包不算串味。

互斥符号是生成的，不再手写，因此新增变体不会因为漏写一行而静默串味。
`kmod-mt7996e` / `kmod-mt7990-firmware` 也**不在** `DEVICE_PACKAGES` 里
（`patches/0001` 特意留了注释说明）：`DEVICE_PACKAGES` 会经
`CONFIG_DEFAULT_*` 无条件复活这些包，Wi-Fi 轴就无法替换驱动。

轴的完整规则、以及接入私有 Wi-Fi 驱动要加哪些文件，见
[`VARIANTS.md`](VARIANTS.md)。

变体的目标内核补丁和 `target/linux/.../files-6.12/` 源码用
`srcoverlay/<轴>/<id>/` 放入源码树（只允许新文件，清单见
`$SRC/.board-sourcefiles`，切换变体/`make reset-src` 时自动删除）。`mt76hnat`
的 HNAT 驱动就是这样加入的。

### 1.4 蜂窝管理方案（`MODEM_MANAGER=` 轴，互斥）

| 方案 | 包 | 来源 | 特点 |
|---|---|---|---|
| `qmodem`（默认） | `qmodem`、`luci-app-qmodem-next` | `github.com/FUjr/QModem`，`configs/variants/modem/qmodem.feed` | shell + LuCI，首次开机手动扫描/填 APN |
| `mt5700` | `luci-app-mt5700`（含 `mt5700d`） | `github.com/LianXia233/luci-app-mt5700`，同目录 `mt5700.feed` | MT5700M 专用，Rust 后端，默认自动拨号并自愈接口/防火墙 |
| `5gmodem` | `luci-app-5gmodem` | `github.com/fildunsky/luci-app-5gmodem`，同目录 `5gmodem.feed` | 通用 4G/5G 管理，依赖 ModemManager/QMI/MBIM，体积最大 |
| `simple` | 无（`overlay/modem/simple/`） | 本仓库 | 开机 `AT^NDISDUP=1,1` + `eth1` DHCP/DHCPv6；带一个简易 LuCI「SIM 卡切换」页 |

`mt5700` 的上游包 Makefile 在仓库根目录，OpenWrt 的 `scripts/feeds` 无法索引
根级 Makefile，因此它的 `.feed` 用 `src-pkg` 指令把固定提交克隆到源码树的
`package/luci-app-mt5700/`，而不是做成 feed。它的后端是 aarch64 musl 的 Rust
二进制，构建前会由 `scripts/mt5700-toolchain.sh` 准备
`aarch64-unknown-linux-musl` target（Rust 版本按上游
`src/rust/rust-toolchain.toml` 自动切换），用 Rust 自带的 `rust-lld` 与
self-contained musl 完成最终静态链接；`ring` 等依赖的 C/汇编复用固件构建
产出的 OpenWrt aarch64-musl gcc（`build/toolchain/` 里的包装脚本），不依赖 zig。

`5gmodem` 的 `LUCI_DEPENDS` 会拉入 `modemmanager`、`libqmi`/`libmbim`、`qmi-utils`、
`mbim-utils`、`adb`、`usb-modeswitch`、`sms-tool` 等主线/feed 已有包，没有闭源组件。

### 1.5 构建脚本修正：`src-pkg` 变量泄漏

`scripts/build.sh` 的 `clone_pinned()` 原先直接赋值 `dest=$3`，会覆盖调用者
`clone_src_pkg()` 的**相对**目标名；结果 `.feed-active-dests` 里被写进绝对
克隆路径，紧接着的“丢弃本变体不用的单包”步骤就把刚克隆的
`package/luci-app-mt5700` 删掉。改成 `local` 后，`--modem=mt5700` 的在线
`src-pkg` 路径才能正常走到补丁步骤（离线 `MT5700_SRC=` 路径不受影响）。

### 1.6 板级助手：首次启动扩容（`src/c2000-growfs.c`）

镜像只能按 200 MiB 的 rootfs 打包（构建时不知道卡多大），overlay 想吃到整张卡
要在目标机上做一次分区扩容。仓库里为此加了一个 C 助手和一处 preinit 钩子：

| 文件 | 作用 |
|---|---|
| `src/c2000-growfs.c` | 改 GPT 让 `rootfs` 分区到卡尾，并用 `BLKPG_RESIZE_PARTITION` 让运行中的内核立即看到新尺寸 |
| `overlay/base/lib/preinit/79-c2000-growfs` | 在 `preinit_main` 上注册钩子，排在 `80_mount_root` 之前 |

它不是 OpenWrt 包，而是由 `scripts/make-sd-image.sh` 用构建树里的
`aarch64-openwrt-linux-musl-gcc -static` 编译后直接装进 squashfs 的
`/usr/sbin/`（`out/c2000-growfs` 同时留一份，便于用 `file`/`readelf` 检查）。
这样 `make image` 和 `make` 都会把它带进镜像，`sysupgrade` 包的 `root`
成员里也有它。细节见 §4.2。

### 1.7 全量 kmod 与 APK 签名（`ALL_KMODS=` / `SIGN_KEY=`）

`ALL_KMODS=1`（默认 `0`）在 `scripts/build.sh` 写 `.config` 时追加
`CONFIG_ALL_KMODS=y`，让所有能在当前内核配置下编译的 kmod 都编出来；它们默认
`=m`，**不会**进镜像。`configs/config` 是一份完整配置，默认把大多数 kmod 显式
写成 `# CONFIG_PACKAGE_kmod-... is not set`；显式 `n` 会压过 `ALL_KMODS` 的
默认 `m`，所以脚本会先删掉这些负行（包括非选中变体生成的负行），再打开
`ALL_KMODS`。不删的话只能编到默认的 238 个 kmod，而不是约 1000 个。
编译完成后 `scripts/make-kmods.sh` 把
`bin/targets/mediatek/filogic/packages/` 以及 per-feed 的
`bin/packages/<arch>/<feed>/` 里的 `kmod-*.apk` 和匹配的
`kernel-*.apk` 收进一个签名 APK 源：

1. 用 `apk adbsign --sign-key` 逐个签名 `.apk`（apk 3.0.5 一次传多个文件只会签
   第一个，所以脚本按文件循环）；
2. 用 `apk mkndx --sign` 生成签名的 `packages.adb`，并生成 `index.json`；
3. 写入 `SHA256SUMS`、`README.txt` 和公钥，打成
   `out/nradio_c2000-max-kmods_25.12-<label>-<kver>.tar.gz`；
4. 用 `openssl dgst -sha256 -sign` 生成分离签名 `.sig`。

OpenWrt 25.12 使用 APK 而不是 opkg：`CONFIG_SIGNED_PACKAGES=y` 让构建用
`$TOPDIR/private-key.pem` 签名包索引，`package/base-files` 把
`$TOPDIR/public-key.pem` 装进镜像的 `/etc/apk/keys/`。所以
`SIGN_KEY=<私钥>` 不只是“签名 kmods”，它同时决定镜像信任哪把公钥。
`build.sh` 会导出公钥、校验密钥对，并在密钥变化时强制重建 `base-files`，
避免复用构建树时镜像里留下旧公钥。

CI 每个变体在构建时各自生成一把临时密钥（生成后立即 `add-mask`，签名后立即
删除，不跨 job 传递），见 [`CI.md`](CI.md) §3；本地构建不传 `SIGN_KEY` 时继续用
源码树里已有的密钥，不会自动丢弃。
这条改动只影响构建/打包，不新增内核补丁。

---

## 2. 内核：默认变体不加补丁，`wifi/mt76hnat` 带入厂商 HNAT

默认变体（`WIFI=mt76`）在基线 `8ad73ba` 上的补丁计数：

| 目录 | 补丁数 | 与 upstream `8ad73ba` 的差异 |
|---|---|---|
| `target/linux/mediatek/patches-6.12` | 154 | 0 |
| `target/linux/generic/pending-6.12` | 153 | 0 |
| `target/linux/generic/backport-6.12` | 281 | 0 |
| `target/linux/generic/hack-6.12` | 60 | 0 |

Wi-Fi 的 `mt7996e` 来自 OpenWrt 的 **mt76 软件包**（`2026.03.19~39c960c3`），
mac80211/cfg80211 来自 backports **6.18.55**，都不产生内核树补丁。

`WIFI=mt76hnat` 通过 `srcoverlay/wifi/mt76hnat/` 额外加入（切回默认变体时删除）：

| 内容 | 数量 | 说明 |
|---|---:|---|
| `target/linux/mediatek/patches-6.12/999-hnat-*.patch` | 13 | 厂商 HNAT：`nf_flow_table`/VLAN/bridge/DSA/隧道虚拟口解析、PPE 中断寄存器、IPv6 skb head 扩展、统计回调、mtk_eth_soc 集成、RX 中断共享、按 GMAC 选择 FPORT PPE（`999-hnat-33`） |
| `target/linux/mediatek/files-6.12/.../mtk_hnat/` | 11 | `mtkhnat.ko` 源码（`hnat.c`、`hnat_nf_hook.c`、`hnat_debugfs.c`、`hnat_mcast.c`、`hnat_stag.c`、`hnat_api.c` 及头文件） |
| `target/linux/mediatek/files-6.12/.../mtk_eth_{dbg,reset}.h` | 2 | 主线没有 BSP 的 debugfs/SER 头，提供最小兼容定义 |
| `target/linux/mediatek/files-6.12/include/net/ra_nat.h` | 1 | `hnat-12`（skb head 扩展）需要的 `FOE_INFO_LEN`，主线没有厂商私有头 |
| `package/kernel/linux/modules/netdevices.mk` | 1 个变体补丁 | 新增 `KernelPackage/mediatek_hnat`，依赖 `kmod-nf-conntrack`、`kmod-nf-nat`、`kmod-nf-flow` |
| `kconf/wifi/mt76hnat.config` | 1 | 目标内核启用 `CONFIG_MEDIATEK_NETSYS_V3=y`、conntrack zones |

HNAT 源码相对 feed 的改动（主线适配，而非直接照搬）：去掉 `-Werror`、用主线
`mtk_soc_data`/`mtk_mac` 可用的字段代替 BSP 私有字段、引入 `mtketh-rx-ppd` 与
`ext-devices-prefix`、USB WAN 入口打标、PPD 接收重定向和发送旁路、bridge FDB
误判修正；另加 conntrack 方向/本机判断与 BIND 状态位（未绑定流回落正常
协议栈）、`bridge-nf-call-iptables=1`/`ip6tables=1` 的桥接绑定路径、以及
`rxppd` 启动 hotplug；并在 LAN→ext 正向 BIND 时主动建立反向 PPE 表项（与
`999-hnat-33` 的按 GMAC PPE 选择配合）。`overlay/wifi/mt76hnat/etc/uci-defaults/99-c2000-zz-hnat`
还会关闭 nft 软件流分载（`flow_offloading=0`），避免软件流表先接管、绕过厂商
HNAT。详见 [`HNAT.md`](HNAT.md)。

---

## 3. SD 设备树（`mt7987a-nradio-c2000-max.dts`）关键点

| 项 | 取值 | 说明 |
|---|---|---|
| `memory` | `0x40000000 + 0x20000000` | 512 MB（dtsi 默认 256 MB） |
| `&gmac0` | `disabled` | 板上没有第二个 PHY（Airoha EN8811H 不存在） |
| `&gmac1` | `phy-mode="internal"`、`phy15` | 唯一的 2.5G 口 = `eth0` |
| `&gmac2` | `disabled` | HNAT 虚拟口不用 |
| `hnat@15100000` | `compatible="mediatek,mtk-hnat_v5"`、`mtketh-wan="none"`、`mtketh-lan="eth0"`、`mtketh-lan2="none"`、`mtketh-ppd="eth0"`、`mtketh-rx-ppd="rxppd"`、`mtketh-max-gmac=<3>`、`mtketh-ppe-num=<2>`、`ext-devices-prefix="wwan","usb","eth"` | 仅 `WIFI=mt76hnat` 会绑定驱动；默认变体没有匹配驱动，节点无副作用。`mtketh-wan` 不写 USB 的 `eth1`（否则会被当成 GMAC WAN 分支），`mtketh-lan2` 也无对应接口；USB WAN 走 ext/PPD 路径，`rxppd` 由 `overlay/wifi/mt76hnat/etc/uci-defaults/99-c2000-zz-hnat` 声明并由 `etc/hotplug.d/iface/99-c2000-hnat` 在 LAN `ifup` 时实际创建、加入 `br-lan` |
| `&pcie0` | `pinctrl-0=<&pcie0_pins>`、`reset-gpios=<&pio 38 ...>` | Wi-Fi 芯片 PERST#（属性名待修：本内核读 `wifi-reset-gpios`，见 `HARDWARE.md`） |
| `&pcie0` 时钟 | **5 个**：`pl_250m`、`tl_26m`、`peri_26m`、`top_133m`、**`pextp_clk`** | 关键 |
| `mt7990@0,0` | `nvmem-cells=<&eeprom_factory_0>` | 使用板上校准数据 |
| `chosen/bootargs` | `root=PARTLABEL=rootfs` 等，**不含 `clk_ignore_unused`** | 见下 |
| `&uart0` | `pinctrl-0=<&uart0_pins>`、`status="okay"` | 真正的 ttyS0 控制台，同时持住 UART0 时钟 |
| `gpio-export` | `cpe-sel0`(48) | 原厂同款，导出 `/sys/class/gpio/cpe-sel0/value`，供切卡使用 |
| `gpio-hog` | `cpe-pwr`(49)、`fan-hw`(5) | 保持供电/风扇线固定，不暴露给用户态 |
| `&fan` / `&pwm` | `disabled`（默认） | 只有风扇接口、没有风扇；`--with-pwmfan` 打开 |
| `gpio-leds` | `label` 为 `c2000:power-green`/`power-red`、`c2000:signal-blue`/`green`/`red`，已移除 `function` | sysfs 名直接可读，颜色与实测一致；启动 aliases 仍指向电源绿/红 |

原厂 DTB 只有 4 个时钟（缺 `pextp_clk`）。用它启动时系统能跑、LAN/5G 正常，
但只要 `mt7996e` 下载 ROM patch，芯片就会断开 PCIe（`RxErr` → `SDES`），
随后内核在访问 Wi-Fi 寄存器时同步外部中止并 panic。补上第 5 个时钟后
patch/WM 固件全部正常。

`uart0` 必须启用：早期 DTS 漏了 `&uart0`，8250 驱动不绑定，系统只剩 earlycon；
`clk_disable_unused()` 会把无人认领的 UART0 时钟关掉，日志停在 `clk: Disabling unused clocks`
后串口失声。当时据此误判为内核死机，用 `clk_ignore_unused` 绕过；现在 DTS 显式启用
`uart0`（并配置 `pinctrl-0 = <&uart0_pins>`），bootargs 已移除该参数。

---

## 4. SD 镜像布局

| 分区 | 起始 LBA | 大小 | 内容 |
|---|---|---|---|
| p1 u-boot-env | 1024 | 512 KiB | 全零（SPI U-Boot 按名查找，条目必需） |
| p2 kernel | 2048 | 默认 32 MiB（`KERNEL_PARTITION_SIZE` 可改固定值或动态值） | kernel-only FIT（约 14 MB） |
| p3 rootfs | 随 kernel 分区大小变化（默认 67584） | 200 MiB（镜像最小值，首启扩到卡尾） | squashfs + f2fs 覆盖层 |

`sd/pack-sd-image.py` 直接生成保护性 MBR 与 GPT（头 + 分区表），不再读取预先做好的
GPT 二进制文件。3 个分区的名称、type GUID、partition GUID 和磁盘 GUID 沿用厂商布局，
作为常量写在脚本里；CRC 每次打包重算。分区条目为
`u-boot-env`/`kernel`/`rootfs`，与上表一致。
`u-boot-env` 的数据全零，但条目不能删：SPI U-Boot 读完 `kernel` FIT 后会按内置 DTB 的
`u-boot,mmc-env-partition` 查找它。默认布局已去掉 `factory`（p3），因此不能直接换用
0305/xshark/Mwrt 等依赖 SD p3 的第三方内核；需要这种兼容性时要另做保留 `factory` 的六分区版本。

kernel 分区的 FIT 只包含 **kernel + SD DTB**，不带 initrd：内核按
`root=PARTLABEL=rootfs` 直接挂 rootfs 分区的 squashfs。当前 FIT 为 14,077,384 B；
默认 32 MiB 是未来内核/initramfs 与 sysupgrade 的余量。构建参数
`KERNEL_PARTITION_SIZE`（脚本 `--kernel-partition-size`）支持固定大小（如 `32M`）、
`dynamic`（按 FIT 大小向上取 512 B 扇区，精确装下）和 `dynamic+8M`（再加 8 MiB）。
动态值最小化镜像（当前 `dynamic` 约 35.4 MiB、`dynamic+8M` 约 43.4 MiB，默认 54.0 MiB），
但卡上 GPT 在首次写卡时就固定，后续内核大于该分区时 `sysupgrade` 会失败、只能整盘重写，
因此默认仍保留 32 MiB。

rootfs 内部：

- squashfs 在偏移 0；镜像**只写到 squashfs 末尾**（`align64k(bytes_used)`，
  默认约 54 MiB，动态裁剪后更小），rootfs 尾部不在镜像里；
- f2fs（label `rootfs_data`）在 `align64k(squashfs 大小)` 处，填满剩余空间。
  它**不预置在镜像里**：容量取决于卡，libfstools 在首次启动时用
  `block_volume_format()` 的 FS_NONE 分支把 rootfs 尾部整段格式化出来；
- fstools 的 `rootdisk` 驱动读取 squashfs 超级块算出大小、64K 对齐后
  用 loop 设备把 f2fs 挂成 overlay。这是 OpenWrt 标准机制，fstools 本身没有改。

因此 squashfs 的体积一旦变化，overlay 偏移和大小也必须跟着变，
`sd/pack-sd-image.py` 每次都会重新计算。

`make-sd-image.sh` 会把 `rootfs.squashfs` **补齐到 `align64k(bytes_used)`**
（多出的部分全是零，挂载时忽略）。原因：`rootdisk` 用超级块的 `bytes_used`
算 overlay 起点，而 `emmc_upgrade_tar` 用 tar 成员长度算；mksquashfs 的 4 KiB
填充一旦跨过 64 KiB 边界，两者会差 64 KiB，升级后表现为“配置丢失”。
补齐后 `文件大小 == align64k(bytes_used) == rootdisk 偏移 == tar root 成员长度`，
整盘镜像和升级包共用同一个偏移。

squashfs 参数必须是：

```
-comp xz -b 262144 -no-xattrs -all-root
```

本内核未开 `CONFIG_SQUASHFS_XATTR` / `CONFIG_XZ_DEC_ARM`，带 xattr 或用
`-Xbcj arm` 生成的镜像挂不上。

### 4.1 SD 专用 sysupgrade

本仓库只构建 SD 镜像，没有 NAND 固件，也不保留按 `/proc/cmdline` 分流的 FIT 路径。
设备名固定为 `nradio,c2000-max`，升级包固定是 tar：

- 包格式：`sysupgrade-nradio_c2000-max/{CONTROL,kernel,root}`，其中 kernel 是
  kernel-only FIT，root 是 squashfs；
- 写入：`CI_KERNPART=kernel`、`CI_ROOTPART=rootfs` → `emmc_upgrade_tar`；
  只写 `mmcblk0p2`/`mmcblk0p3`，不改 GPT，不写 SPI。

`platform.sh` 的改动（`patches/0003`）：

- `nradio_sd_tar_ok()`：检查 `ustar` magic、`sysupgrade-nradio_c2000-max/{CONTROL,kernel,root}`
  三个成员、kernel ≤ kernel 分区、root 64 KiB 对齐且给 overlay 留出 ≥ 8 MiB、kernel 是
  FIT（`d00dfeed`）、root 是 squashfs（`hsqs`）；
- `platform_check_image()`：失败返回 **74**（`forceable=0`，`-F` 也绕不过）；
- `platform_do_upgrade()`：校验失败 **`exit 1`**，因为 `do_stage2` 不检查
  返回值，只 `return 1` 会“白重启”；随后 `emmc_upgrade_tar` + `sync`；
- `platform_copy_config()`：用 `emmc_copy_config` 把 `/tmp/sysupgrade.tgz`
  写到 overlay 起点；
- 原先用于区分 SD/NAND 的 `nradio_sd_boot()` 以及本板的 `fit_do_upgrade` /
  `fit_check_image` 分支已删除；本板只接受 SD tar。

升级包由 `scripts/make-sysupgrade.sh` 生成（`make image` / `make sysupgrade`），
用上游 `$SRC/scripts/sysupgrade-tar.sh` 保证 root 成员的 1 KiB 填充语义，再追加
`fwtool` metadata 并回读 `cmp` 校验，最后进 `out/SHA256SUMS`。SD 的 GPT 不随
`sysupgrade` 改写，设备端 `nradio_sd_tar_ok()` 校验的是卡上实际 kernel 分区大小；
构建端 `make-sysupgrade.sh` 使用上一次打包写入的 `out/kernel-partition-size`
做同样的检查（缺省回退 32 MiB），避免动态裁剪后的镜像被打出装不下的升级包。

### 4.2 首次启动扩容（rootfs 占满整卡）

`dd` 任何容量的卡都用同一份默认约 54 MiB（`dynamic` 时更小）的镜像（只写到 squashfs 末尾）。
让 overlay 吃到整张卡的是三个既有机制的组合，没有改内核、没有改 fstools：

| 步骤 | 位置 | 做什么 |
|---|---|---|
| 1 | `/lib/preinit/79-c2000-growfs` | preinit 里注册 `preinit_main` 钩子，排在 `80_mount_root` 之前 |
| 2 | `/usr/sbin/c2000-growfs` | 把 GPT 里 rootfs 的 `last_lba` 改成 `卡扇区数 − 34`，重算 entries/header CRC，先写备份 GPT 再写主 GPT，更新保护性 MBR 的大小；随后 `BLKPG_RESIZE_PARTITION` 让内核立即看到新尺寸 |
| 3 | 同上，扩容时 | 把 `align64k(squashfs bytes_used)` 处的 4 KiB 清零，清掉卡上**上一张系统**留在 overlay 位置的旧 f2fs（若是 `sysupgrade` 写下的 gzip 配置备份则保留） |
| 4 | libfstools `rootdisk` | 在 rootfs 尾部看到空区域（FS_NONE）→ `mkfs.f2fs -q -f -l rootfs_data` → 挂成 overlay |

安全性质：

- **只扩容、不缩小**：`last_lba` 已经不小于 `卡扇区数 − 34` 时直接返回。当前
  默认 32M 布局下 GPT 把 rootfs 的结尾写在 LBA 479231，而镜像只覆盖到 squashfs 末尾（约 54 MiB）；
  这种“表比盘大”的现状原样保留，由 `c2000-growfs` 处理。
- **只动最后一个分区**：要求 GPT 名恰好是 `rootfs`，且没有起始 LBA
  更大的分区；GPT 头/表 CRC 不对、运行中的根分区不是它时拒绝执行。
- **断电安全**：先清旧 overlay 并 `fsync`，再写 GPT（备份先、主表后）。最坏结果
  是这一轮按旧的 200 MiB 表启动，下次开机会重新扩容并再清一次；不会出现
  “GPT 已扩、overlay 还是旧的”这种半套状态。
- **不碰配置备份**：overlay 位置以 gzip 头（`1f 8b 08 00`）开头时视为
  `sysupgrade` 的配置归档，原样保留，交给 fstools 解包重建。
- **幂等**：每次启动都跑，已扩容时零写入。

扩容后 f2fs 是 fstools 新建的，`sysupgrade` 路径也自动受益：升级时
`emmc_copy_config` 把配置 tar 写到新的 overlay 起点，重启后 fstools 解出它、
按当时的 rootfs 大小重新格式化、再把配置解回去（见 §4.1）。所以从支持 SD
`sysupgrade` 的旧版本升级过来的卡，首次启动也会变成整卡 overlay；更早的
镜像（`platform.sh` 还没 SD 分支）仍须整盘重写一次，见 README §4。

---

## 5. rootfs 默认配置（`overlay/`）

覆盖层按轴分层：`overlay/base/` 是所有变体共用的，`overlay/<轴>/<id>/` 只在
该变体被选中时叠加（`overlay/base` 里已经不含任何 Wi-Fi 专属文件）。

`overlay/base/`：

| 文件 | 内容 |
|---|---|
| `etc/config/network` | LAN = `br-lan`（ports `eth0`）；不含 WAN（由所选模组管理软件创建）。LAN MAC 不在静态配置里写死 |
| `etc/uci-defaults/99-c2000-network` | 首次启动重建 LAN/bridge 与 DHCP、IPv6 中继，并从 SPI `bdinfo` 派生 LAN MAC、ULA、DUID |
| `lib/functions/c2000-identity.sh` | 身份派生库：读 `bdinfo` 的 `fac_mac`，生成 LAN/2.4G/5G MAC、ULA `/48`、DUID-UUID；`bdinfo` 不可用时生成并持久化回退 MAC |
| `etc/uci-defaults/98-c2000-firewall` | 首次启动关闭 `flow_offloading_hw`（USB WAN 下无效，见 `docs/HNAT.md`） |
| `etc/config/dhcp` | LAN DHCP 100–249/12h；LAN 走 IPv6 中继（`ra/dhcpv6/ndp=relay`） |

`overlay/wifi/mt76/etc/config/wireless`（只在 `WIFI=mt76` 时叠加）：

| 内容 |
|---|
| 2.4G（SSID `ImmortalWrt-2.4G`，`EHT40`/ch7/`noscan 1`）、5G（`ImmortalWrt-5G`，`EHT160`/ch36），`country US`，开放；不带 MLO 热点。BSSID 首次启动按 `fac_mac` 派生（见 §5.1）。这是 mac80211/hostapd 格式，私有 Wi-Fi 栈会用自己的 `l1profile.dat` 替代 |

### 5.1 设备身份（首次启动）

镜像里不写任何一台机器的 MAC、ULA 或 DUID。首次启动时：

1. `/etc/uci-defaults/99-c2000-network` 调用 `/lib/functions/c2000-identity.sh`：
   从 `/proc/mtd` 按名字找到 `bdinfo` 分区，校验头部 magic `KSUQK`，读偏移
   `0x09` 的 6 字节 `fac_mac`；然后写入 `network.lan.macaddr`、
   `network.globals.ula_prefix`、`network.globals.dhcp_default_duid`。
   静态配置保留 `auto`，让 base-files 的 `12_network-generate-ula` /
   `14_network-generate-duid` 先生成随机兜底值；上面这一步再用 `fac_mac`
   派生值覆盖。
2. mt76 变体的 `/etc/uci-defaults/99-c2000-wireless` 用同一个 `fac_mac` 写
   `wireless.default_radio{0,1}.macaddr`（按 `band` 是 `2g`/`5g` 匹配，不依赖段名）。

派生规则与厂商一致：

| 用途 | 规则 |
|---|---|
| LAN MAC | `fac_mac` |
| 2.4G BSSID | `fac_mac` 首字节清 bit2（`byte & ~0x04`） |
| 5G BSSID | `fac_mac` + 1（逐字节进位） |
| ULA `/48` | `fd` + `SHA-256(fac_mac)` 前 10 个十六进制字符 |
| DUID | `0004`（DUID-UUID）+ 以 `SHA-256(fac_mac)` 前 32 hex 构造的 UUID（版本 4） |

`bdinfo` 读不到时（例如在无 SPI NOR 的板子上）生成 `06:...` 的本地管理单播 MAC
（首字节 bit2 置 1，避免 2.4G 派生后与 LAN 相同），写到 `/etc/c2000-identity`，
重跑首次启动脚本时复用；不会写 SPI。
`Factory` 的模板 MAC 和 U-Boot 的 `ethaddr` 都不参与系统身份。

检查：

```sh
uci get network.lan.macaddr
uci get network.globals.ula_prefix
uci get network.globals.dhcp_default_duid
uci get wireless.default_radio0.macaddr
uci get wireless.default_radio1.macaddr
```

> `bdinfo` 含 `fac_key`/IMEI/ICCID 等敏感字段；脚本只读 `fac_mac`，不复制其他键值。

`overlay/modem/simple/`（只在 `MODEM_MANAGER=simple` 时叠加）：

| 文件 | 内容 |
|---|---|
| `usr/sbin/5g-up` + `etc/init.d/5g-up` | MT5700M-CN 拨号（`AT^SETAUTODIAL` / `AT^NDISDUP`），开机先按保存的卡槽调用 `c2000-simsel apply`；init 用 pidfile 管实例，`stop` 发 TERM 让脚本先关掉自己的 AT reader（切卡前会用到） |
| `etc/rc.d/S995g-up` | 开机启用上述脚本（符号链接） |
| `etc/uci-defaults/98-c2000-wan` | 建立 `wan`（eth1 DHCP）/`wan6`（DHCPv6）/`dhcp.wan` relay master |
| `usr/share/luci/menu.d/luci-app-c2000-simsel.json` + `www/luci-static/resources/view/c2000/simsel.js` | 简易「SIM 卡切换」LuCI 页（3 个卡槽；当前槽位只读 UCI 缓存（页面不探测模组），也可重新切换；后台切卡 + 轮询，避开 LuCI 20 秒 RPC / rpcd 30 秒 exec 超时；切完原地更新卡槽高亮、不自动刷新页面；目标槽无卡只告警） |
| `usr/share/rpcd/acl.d/luci-app-c2000-simsel.json` | 允许该页执行 `/usr/sbin/c2000-simsel` |

所有变体共用的板级切卡件（在 `overlay/base/`）：

| 文件 | 内容 |
|---|---|
| `usr/sbin/c2000-simsel` | 卡槽编号/GPIO/`AT^SCICHG` 映射、UCI 持久化、状态查询；`switch` 同步切卡（0=有卡，3=已切但无卡并告警，1=硬失败），`switch-start`/`switch-status` 供 LuCI 后台切卡与轮询，`gpio` 供三套管理器在自己的 AT 通道里使用；`switch`/`switch-start` 发 AT 前先停 5g-up，硬失败时在旧卡槽上重新拉起 |
| `etc/config/c2000-simsel` | 保存的卡槽，默认 `1`（内置 eSIM，与原 DTB 默认高电平一致） |
| `etc/init.d/c2000-simsel` + `etc/rc.d/S19c2000-simsel` | 开机先恢复 `cpe-sel0`，避免 DTB 默认值覆盖用户选择 |

`patches/modem/{qmodem,mt5700,5gmodem}/` 里的补丁分别把三套管理器接到这个助手上；
它们只通过 `c2000-simsel gpio/scichg` 取板级映射，AT 序列仍走各自的 AT 锁/通道，
不另起进程抢 `/dev/ttyUSB1`。

`5gmodem` 的补丁 `patches/modem/5gmodem/0001-c2000-max-sim-switch.patch` 另做三件事：
`quirks.sh` 把 `3466:3301` 认成 `c2000` 切卡方式；`simslot.sh` 增加 C2000 分支，
对外给出三个槽位（外置 SIM1 / 外置 SIM2 / 内置 eSIM），并把结果写入
`/tmp/5gmodem/slots_<模组路径>` 与同名 `.t` 缓存；`5gdetail.js` 在切卡返回
`warning`（目标槽无卡）时弹 warning 级通知而不是失败。**C2000 分支必须写这份缓存**：
`simslot.sh status` 在缓存缺失时只返回空槽位并起后台 `refresh`，而 `refresh` 的
stdout 会被丢弃，不落缓存页面就永远看不到槽位按钮。

切卡 AT 走 `at_query`（底层 `sms_tool`），它只回显信息响应、**不打印最终 `OK`**，
所以不能用 `*OK*` 判断 `AT^SCICHG` 是否生效；C2000 分支改为发完
`AT^SCICHG`/`HVSST`/`CFUN` 后用 `AT^SCICHG?` 校验 USIM 通道，再用 `AT+CPIN?`
区分“已切换但无卡”（返回 `warning`）和硬失败。每次切卡还会取消上一次切卡
排定的 `ifdown/ifup`（pidfile + 代数计数）：proto 处理器里的 `sms_tool` 是
不加 `at_lock` 的，上一次的重连若与下一次切卡重叠会抢走 AT 响应。

内核对 Wi-Fi/5G 的支持仍全部来自主线：`kmod-mt7996e`、`kmod-mt7990-firmware`、
`kmod-usb-net-cdc-ncm`、`kmod-usb-serial-option`、`kmod-fs-f2fs` 等。其中 Wi-Fi
的四个包在 `configs/variants/wifi/mt76.config` 里，不写在设备 profile 里。

**QModem**（`qmodem` 方案）来自 `github.com/FUjr/QModem`，提交固定在
`configs/variants/modem/qmodem.feed`；它是一组 shell + LuCI(JS) + 少量 C 小工具，没有闭源组件。
它把主线已有的 `kmod-usb-serial-qualcomm`、`kmod-usb-wdm`、`kmod-usb-net-cdc-mbim`、
`kmod-usb-net-rndis`、`kmod-usb-net-huawei-cdc-ncm`、`kmod-usb-net-qmi-wwan`
等模块打开；我们选的是**主线通用 QMI 驱动**，没有用 QModem 自带的厂商
`qmi_wwan_q`/MHI 内核模块。

C2000-MAX 的 USB 数据口在本适配中枚举为 `eth1`，QModem 自带的 `03_qmodem`
板级默认却沿用其它固件的 `eth2`。`patches/modem/qmodem/0003-c2000-max-use-eth1.patch`
把 `nradio,c2000-max` 的槽位名和默认别名都改为 `eth1`，QModem 的槽位/设备页和
自动创建的拨号接口因此都显示并使用 `eth1`。

C2000-MAX 的 LED 改由 OpenWrt 标准 LED 配置 + `qmodem` 应用型 trigger 管理：
`patches/modem/qmodem/0002-remove-c2000-led-binding.patch` 删除 `03_qmodem` 中为
`nradio,c2000-max` 注册的 `ucidef_add_qmodem_modem_status ... c2000_max`，QModem 不再
启动 `c2000_max.sh`。`overlay/modem/qmodem/` 提供：

- `etc/uci-defaults/99-c2000-leds`：升级时把已有 `qmodem_led.*.script=c2000_max` 的
  实例置为 `enabled=0`，并清理旧的 `qmodem.*.led_script=c2000_max`；首次启动时补上三条
  `system.led`（`c2000_signal_blue`/`green`/`red`，`trigger=qmodem`、`role=signal`、
  `level=1/2/3`），已存在的条目不改；无信号/无 SIM 的 level 0 条目默认不预置，需要时
  可在 LuCI 里给任意 LED 添加；
- `usr/libexec/led-trigger/qmodem`：应用型 trigger 声明，`/etc/init.d/led` 看到后不再把
  `qmodem` 写入内核 trigger；
- `www/luci-static/resources/view/system/led-trigger/qmodem.js`：LuCI trigger 表单，
  `kernel: false`，在标准 LED 页面提供 `role`/`level` 选项（含 level 0
  `No signal / no SIM`）；中文翻译源文件 `po/zh_Hans/qmodem-led.po` 编译为
  `usr/lib/lua/luci/i18n/qmodem-led.zh-cn.lmo`；
- `usr/sbin/qmodem-led` + `etc/init.d/qmodem-led`（`S97`）：每 5 秒检查
  `ubus call qmodem sim_info` 的 SIM 状态并读取 `cell_info` 的 RSRQ，按
  `>= -12` / `>= -19` / 更差映射到 level 1/2/3；无 SIM、无模组或 RSRQ 缺失/越界时
  映射到 level 0；只有用户配置了 level 0 条目时才会点亮对应 LED。`system` 配置变化会
  重载服务。

该 trigger 只在 `qmodem` 变体中提供，并且只处理 `role=signal` 的条目（默认三颗信号灯；
无信号/无 SIM 是可选配置）；`mt5700`/`5gmodem`/`simple` 保持原状。`qmodem` 的电源灯
不再按外网状态切换：电源绿保留启动阶段 `diag.sh` 的常亮，电源红不再自动用于无信号
指示。旧 LED 脚本依赖的 `wget-ssl` 已经从 `qmodem.config`
移除，`0002-led-internet-check-url.patch` 也一并删除。

标准 LED 页面还有一个上游界面问题：`interval`（间隔）是基础表单字段，任何 trigger
下都会显示，但 `/etc/init.d/led` 只在 `netdev` 分支且配置了 `dev` 时才把它写入 LED
的 `interval` 属性；`timer` 触发器实际使用的是 `delayon`/`delayoff`。因此只配置
`interval` 不会让 LED 在 `default-on` 等触发器下开始闪烁。
`patches/0004-luci-hide-led-interval-outside-netdev.patch` 把它从基础字段移到
`led-trigger/netdev.js` 的 trigger 表单（`modalonly`），LED 列表不再出现“间隔”列；
只有触发器为 `netdev` 时，编辑/添加弹窗才显示该字段，避免误把它当作定时闪烁周期。

**luci-app-mt5700**（`mt5700` 方案）来自 `github.com/LianXia233/luci-app-mt5700`，
提交固定在 `configs/variants/modem/mt5700.feed`。GPL-3.0，前端是 LuCI JS，后端是同仓库
`src/rust/` 编译出的 `mt5700d`。它同样只用主线 USB 串口/NCM 驱动，
不引入内核补丁，也不使用 QModem 的厂商驱动。

**luci-app-5gmodem**（`5gmodem` 方案）来自 `github.com/fildunsky/luci-app-5gmodem`，
提交固定在 `configs/variants/modem/5gmodem.feed`。GPL-3.0；本身是 LuCI 应用，运行时依赖
ModemManager 与 `qmi-utils`/`mbim-utils`/`sms-tool`/`adb`/`usb-modeswitch`
等主线与 packages feed 包。

默认设备包**不含** `kmod-hwmon-pwmfan`：`--with-pwmfan` 会在 `.config` 里补上
`configs/variants/hw/pwmfan.config` 的内容（`CONFIG_PACKAGE_kmod-hwmon-pwmfan=y`），
并应用 `patches/hw/pwmfan/` 里的 DTS 补丁；下一轮不带 `PWM_FAN=1` 的构建会把
补丁回滚，风扇节点回到 `disabled`。

---

## 6. Wi-Fi 适配结论（调试摘要）

| 观察 | 结论 |
|---|---|
| 芯片 ID `14c3:7993`，固件 `mt7990_*` | 同一颗芯片（原厂称 MT7993），走 mt76 `mt7996e` |
| 原厂 DTB（4 时钟）patch 下载中复位 → panic | 缺 `pextp_clk` |
| 主线 DTB（5 时钟）固件加载成功、AP 能起 | 修正后可用 |
| 主线 DTB 日志停在 `clk_disable_unused` 后无输出 | 当时 `uart0` 未启用、UART 时钟被当作 unused 关闭；已启用 `uart0` 并移除 `clk_ignore_unused` |
| Wi-Fi 5 平板关联失败 | 不认 EHT 信标；原厂/xshark 同样如此，需要时改 `HE20` |
| 关联成功但拿不到 IP | AP 不在 `br-lan` 里，建桥后正常 |
| EEPROM 无有效 per-band MAC | 用 `/etc/config/wireless` 的 `macaddr` 指定 |
| 5G 40/160 MHz 看不到信号 | `channel=auto` 时 ACS 在本芯片上不完成，必须固定信道 |

---

## 7. 明确**没有**改的东西

- 没有修改/写入路由器 **SPI NOR**（BL2、u-boot-env、Factory、bdinfo、FIP 全部未动）；
- 没有使用任何**闭源 Wi-Fi 驱动**（`mt_wifi.ko` / `mt7993.ko` / `mtk_pci.ko` 均未使用）；
  私有 Wi-Fi 栈只是预留了 `wifi/mtk` 这个轴位，**尚未接入**，接入清单见
  [`VARIANTS.md`](VARIANTS.md) §7；
- 默认变体没有新增内核补丁（只把主线已有的 kmod 打开；四套蜂窝方案用的也都是
  主线驱动）。`WIFI=mt76hnat` 的厂商 HNAT 内核补丁、`mtk_hnat` 源码与兼容头只在
  选中该变体时由 `srcoverlay/` 加入，默认变体构建时会删除；
- 没有改 U-Boot 环境变量（`boot_from_sd` 是原有设置）；
- 没有改 fstools/`rootdisk`，也没有给 SD DTS 加 `rootdisk` 节点
  （GPT 分区没有 `of_node`，SPI 侧也没有 `firmware` mtd，那条路走不通）；SD 的 GPT 布局由
  `sd/pack-sd-image.py` 生成（见 §4），运行时只有 `c2000-growfs` 扩展 rootfs；
- SD `sysupgrade` 只写 `mmcblk0p2`/`mmcblk0p3`，不写 SPI NOR；
- 没有动 5G 模组固件，只通过 AT 命令拨号。
