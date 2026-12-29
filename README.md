# NRadio C2000-MAX · ImmortalWrt 25.12（SD 卡第二系统）

给 **NRadio C2000-MAX（WT9303 / MT7987B）** 做的 ImmortalWrt 板级适配，全部基于
**开源驱动**（mt76 / mac80211），构建产物写入 **SD 卡**，不碰路由器 SPI NOR。

一条命令完成构建：

```sh
git clone <this-repo> && cd nradio-c2000max-immortalwrt
make
```

产物在 `out/`，可直接 `dd` 到 SD 卡。

- 基线：ImmortalWrt `openwrt-25.12` @ `8ad73ba`（Linux **6.12.122**）
- Wi-Fi：MT7990/MT7993（PCI `14c3:7993`），开源 **mt76**（`kmod-mt7996e` + `kmod-mt7990-firmware`），Wi-Fi 7 / 11be
- 5G：MT5700M-CN（USB NCM），四套**互斥**的拨号/管理方案（`MODEM_MANAGER=`）：
  **QModem**（默认）、**luci-app-mt5700**、**luci-app-5gmodem**、
  **simple**（原来的 `5g-up` 脚本）
- 切卡：四套方案都支持本机的三个物理卡槽（外置 SIM1 / 外置 SIM2 / 内置 eSIM）；
  核心是本设备特有的 GPIO48 `cpe-sel0` + `AT^SCICHG` 两个维度，统一由
  `/usr/sbin/c2000-simsel` 做板级映射。模组无法回报当前物理卡槽，界面显示的是
  缓存/推断值；目标槽无卡时只告警。见 [`docs/HARDWARE.md`](docs/HARDWARE.md)
- 变体是**可组合的轴**（模组 × Wi-Fi × 风扇），不是写死的方案列表：
  加一套方案、换一种 Wi-Fi 驱动都只需加目录，见
  [`docs/VARIANTS.md`](docs/VARIANTS.md)
- 默认镜像不含任何闭源 Wi-Fi 驱动，不写路由器闪存

---

## 1. 构建

### 依赖

```sh
# Debian / Ubuntu
sudo apt install build-essential git python3 perl rsync unzip gawk wget file \
     libncurses-dev libssl-dev zlib1g-dev squashfs-tools openssl \
     device-tree-compiler u-boot-tools

# Arch
sudo pacman -S base-devel git python rsync unzip gawk wget ncurses openssl \
     zlib file squashfs-tools dtc uboot-tools
```

### 一键构建

```sh
make                              # qmodem + mt76（默认）+ 固件 + SD 镜像 + 升级包
make variants                     # 列出三个轴上可用的变体
make MODEM_MANAGER=mt5700         # 换蜂窝栈：luci-app-mt5700
make MODEM_MANAGER=5gmodem        # 换蜂窝栈：luci-app-5gmodem
make MODEM_MANAGER=simple         # 换蜂窝栈：旧的 5g-up 脚本
make WIFI=mt76hnat                # 主线 mt76 + 厂商 HNAT（USB WAN 硬件 NAT）
make PWM_FAN=1                    # 启用可选 PWM 风扇后再构建
make MODEM_MANAGER=simple PWM_FAN=1   # 变量可以自由组合
make ALL_KMODS=1                  # 额外编译全部 kmod，并打包签名后的 kmods 源
make ALL_KMODS=1 SIGN_KEY=key.pem # 指定 APK 签名私钥（公钥自动导出并写进镜像）
make KERNEL_PARTITION_SIZE=dynamic   # kernel 分区按 FIT 大小动态裁剪（最小镜像）
make KERNEL_PARTITION_SIZE=dynamic+8M # 动态大小再加 8 MiB sysupgrade 余量
make -j8                          # 限制并行度
make firmware                     # 只编译内核和 rootfs（不打包 SD 镜像）
make image                        # 用上次构建重新打整盘镜像 + 升级包
make sysupgrade                   # 只用 out/ 重新打 SD 升级包（不重编）
make image SYSUPGRADE=0           # 只打整盘镜像，跳过升级包
make prepare MODEM_MANAGER=mt5700 # 只解析/校验变体，不编译（换方案时先跑它）
JOBS=8 ./scripts/build.sh
./scripts/build.sh --modem=mt5700 --wifi=mt76 --with-pwmfan
./scripts/build.sh --kernel-partition-size=dynamic+8M
```

SD 镜像的 kernel 分区默认 **32 MiB**。`KERNEL_PARTITION_SIZE`（脚本里是
`--kernel-partition-size`）可以写固定大小（如 `32M`，K/M/G 均按 1024 进制），
或写 `dynamic`：按本次编译出的 `out/sd-kernel.itb`（kernel + DTB 的 FIT）大小
向上取 512 B 扇区，**只装下当前内核**；`dynamic+8M` 则在动态大小上再留 8 MiB。
kernel 分区变小，后面的 rootfs 起始位置随之前移，整盘镜像也随之变小：当前构建
`dynamic` 约 35.4 MiB、`dynamic+8M` 约 43.4 MiB（默认 32M 时 54.0 MiB）。
代价是卡上的 GPT 在首次写卡后就固定了，动态裁剪只按**打包当时**的 FIT 留空间：
以后新内核变大，设备上的 kernel 分区就可能装不下，`sysupgrade` 会被设备端
`platform.sh` 拒绝，只能整盘重写。需要长期 `sysupgrade` 的卡请保留默认 32 MiB
或 `dynamic+8M` 这类余量；这是“极限裁剪”的固有代价，详见 §4 与 §7。


变体**只用变量指定**：Makefile 里没有 `make mt5700` / `make with-pwmfan` 这类
按变体命名的目标（它们已删除）。`MODEM=` 也不再是 make 变量——传了会直接报错并
提示改用 `MODEM_MANAGER=`，避免「以为换了方案、其实还是默认配置」。
直接调 `scripts/build.sh` 时，对应的开关是 `--modem=`。

一次构建由三个**正交的轴**拼出来（机制见 [`docs/VARIANTS.md`](docs/VARIANTS.md)）：

| 轴 | 变量 | 取值 | 默认 |
|---|---|---|---|
| 蜂窝管理栈 | `MODEM_MANAGER=` | `qmodem` / `mt5700` / `5gmodem` / `simple` | `qmodem` |
| Wi-Fi 驱动栈 | `WIFI=` | `mt76`（主线）；`mt76hnat`（主线 mt76 + 厂商 HNAT）；私有驱动变体尚未接入 | `mt76` |
| 风扇 | `PWM_FAN=1` | `0` / `1` | `0` |

同一个轴上的变体**互斥**，一次构建只会装一套：`build.sh` 会把未选中变体的包
全部写成 `# ... is not set`，`defconfig` 之后再**正向校验**（选中的包必须都在）
和**负向校验**（其它变体独有的包必须都不在）。`wifi/mt76hnat` 会在自己声明中
再次列出 `mt76` 的驱动包，选中变体自己声明的共享包不算串味。互斥符号由变体
目录自动生成，不需要手工维护，也不会因为漏写一行而静默串味。

| `MODEM_MANAGER=` | 软件包 | 来源 | 说明 |
|---|---|---|---|
| `qmodem`（默认） | `qmodem` + `luci-app-qmodem-next` | `github.com/FUjr/QModem`，提交固定在同目录的 `qmodem.feed` | 通用 QModem 套件，首次开机要在 LuCI 里扫描模组、填 APN |
| `mt5700` | `luci-app-mt5700` | `github.com/LianXia233/luci-app-mt5700`，提交固定在 `mt5700.feed` | MT5700M 专用；Rust 后端启用自动拨号/接口与防火墙自愈 |
| `5gmodem` | `luci-app-5gmodem` | `github.com/fildunsky/luci-app-5gmodem`，提交固定在 `5gmodem.feed` | 通用 4G/5G 管理（ModemManager + QMI/MBIM），依赖较多、镜像更大 |
| `simple` | 无（只用 `overlay/modem/simple/`） | 本仓库脚本 | 原来的 `5g-up`：开机 `AT^NDISDUP` + `eth1` DHCP/DHCPv6；带简易 LuCI「SIM 卡切换」页 |

`qmodem`、`5gmodem` 通过 OpenWrt feed 拉取；`mt5700` 的上游把包 Makefile 放在
仓库根目录，`scripts/feeds` 无法索引这种布局，所以 `mt5700.feed` 里用的是
`src-pkg` 指令，按单包克隆到源码树的 `package/luci-app-mt5700/`（与上游 SDK
脚本一致）。三个第三方源都需要联网，网络受限时改用本地源码：

```sh
MODEM_FEED="src-link qmodem /path/to/QModem" ./scripts/build.sh
MODEM_FEED="src-link 5gmodem /path/to/luci-app-5gmodem" ./scripts/build.sh --modem=5gmodem
MT5700_SRC=/path/to/luci-app-mt5700 ./scripts/build.sh --modem=mt5700
```

GitHub Actions 会用同一组变量并行构建四个 modem 变体（`WIFI=mt76`、无风扇）
加一个 `qmodem` + `WIFI=mt76hnat` 组合，每个变体产出整盘镜像和 sysupgrade
两个包，并各自构建、签名一套全量 kmods 源，见 [`docs/CI.md`](docs/CI.md)。

`QMODEM_FEED` / `FIVEGMODEM_FEED` 仍然认（分别等价于对应的 `MODEM_FEED`）。
`make MODEM_MANAGER=simple` 完全不需要这些源：不装任何模组管理前端，只用
`overlay/modem/simple/` 里的简易拨号脚本（也就是以前的默认行为）。

**mt5700 需要 Rust 工具链**：后端 `mt5700d` 是 aarch64 musl 的 Rust
二进制。构建机会自动执行 `scripts/mt5700-toolchain.sh`，准备
`aarch64-unknown-linux-musl` target（Rust 版本取自上游
`src/rust/rust-toolchain.toml`，缺失时自动安装），用 Rust 自带的 `rust-lld` +
self-contained musl（`libc.a`/crt）完成最终静态链接；依赖里的 C/汇编（`ring`）
复用固件构建产出的 OpenWrt aarch64-musl gcc。不需要 zig。产物放在
`build/toolchain/`，`make clean` 会一起删掉。前提：
`rustup`（<https://rustup.rs>）、`cargo`、能访问 crates.io 与 Rust 分发源。
`5gmodem` 会额外编译 ModemManager/glib/libqmi/libmbim/adb 等，首次构建明显更久、
镜像也更大。

默认构建**不包含** `kmod-hwmon-pwmfan`，DTS 里的 `&fan` / `&pwm` 也是
`disabled`：这台机器只有 4-pin PWM 风扇**接口**，出厂没装风扇。自己加装风扇后
用 `--with-pwmfan`（或 `make PWM_FAN=1`）构建，会应用
`patches/hw/pwmfan/0005-dts-enable-pwm-fan.patch` 并启用该内核模块；
下一次不带该参数的构建会把它**回滚**掉（补丁状态记录在源码树 `.board-state`）。

脚本会依次完成：

1. 按固定提交 `8ad73ba` 拉取 ImmortalWrt（浅克隆，可复现）；
2. 解析变体：`configs/variants/<轴>/<id>.config` 定义变体，同目录的
   `<id>.feed` 定义三方源；固定提交变化时重新拉取该 feed，顺手丢掉**上一套变体**
   残留的 feed 和单包克隆，避免 Kconfig 里同时出现两套；
3. 回滚上一轮打过的补丁，拷贝 `dts/` 里的板级设备树，再按
   「板级补丁 → 各轴补丁」的顺序重新应用；
4. 清空并重建 `files/` 覆盖层：`overlay/base/` + 各轴的 `overlay/<轴>/<id>/`，
   并写入 `/etc/c2000-variant`（镜像自述文件）；
5. 写入 `configs/config`，自动生成互斥符号，追加各轴 `.config`，
   `make defconfig`，然后做正向 + 负向校验；
6. 写 `out/build-info.txt`（标签、三个轴、REF、`.config` 哈希）；
   `--prepare-only` 到此为止；
7. 需要时准备变体声明的工具链（mt5700 的 `toolchain` 指令）；
8. `make -j$JOBS` 编译；
9. 若 `ALL_KMODS=1`，调用 `scripts/make-kmods.sh`：逐个签名 kmod 包、生成签名
   索引，打包成 `out/nradio_c2000-max-kmods_25.12-<标签>-<kver>.tar.gz` 并附上
   `.sig` 和公钥；
10. 重新写 stamp（`stage=build`），调用 `scripts/make-sd-image.sh` 生成
    `out/nradio_c2000-max-SD_25.12-<标签>.img`；
11. 打包 SD 升级包 `out/nradio_c2000-max-SD_25.12-<标签>-sysupgrade.tar`
    （见 §4；`SYSUPGRADE=0` 跳过）。

`ALL_KMODS=1` 会把 `CONFIG_ALL_KMODS=y` 写进 `.config`，让所有能在当前内核
配置下编译的 kmod 都编出来（默认 `=m`，不会进镜像）。它默认关闭；CI 五个
变体任务都启用，每个变体用自己的临时密钥签名自己的 kmods 源。

首次构建需要联网下载源码与工具链，时间取决于机器（8 核约 40–90 分钟），
空间约 25 GB；`ALL_KMODS=1` 会多编约 1000 个 kmod 包，再准备 5–8 GB 空间。

构建树路径含中文（例如本工作区的 `桌面/`）时，`pkgconf` 会把 `-I/-L` 里的
非 ASCII 字节转义成反斜杠，导致 `erofs-utils` 等 host 工具配置失败。
`build.sh` 会自动生成一个反转义包装并传给 `make PKG_CONFIG=...`；仍建议
条件允许时把构建树放在纯 ASCII 路径下。

网络受限时：脚本在 `git fetch` 失败后会自动改用 GitHub 的源码 tarball
（`codeload.github.com/.../tar.gz/<sha>`）。也可以自己准备源码目录后跳过拉取：

```sh
SRC=/path/to/immortalwrt ./scripts/build.sh --no-fetch
```

### 只重新打包镜像

只想重打一次包（改打包参数、换 `IMG_NAME` 等）时不必整体重编：

```sh
make image
```

注意 `make image` **只重打上一次构建的 rootfs**，不会重新应用 `overlay/`、`dts/`
的改动（那些是 `build.sh` 在构建时装进源码树/rootfs 的）。改过它们要重新
`make`；只改了 `scripts/make-*.sh`、`sd/` 时才用 `make image`。

镜像名取自 `out/build-info.txt` 里记录的标签，所以**不用**再传 `MODEM_MANAGER=`。
如果上次只跑了 `make prepare`（没有真正编译），或者 `.config` 在这次构建之后
变过，`make image` 会拒绝打包并说明原因——那说明 `build_dir/` 里的 rootfs
属于另一套变体。确认无误时可以 `FORCE=1` 强行打包。

`make image` 同时产出整盘镜像和 `...-sysupgrade.tar`；只想要升级包时用
`make sysupgrade`，只想要整盘镜像时用 `make image SYSUPGRADE=0`。
重打包时也可以临时覆盖 kernel 分区大小，例如
`make image KERNEL_PARTITION_SIZE=dynamic`；不传时沿用 `out/build-info.txt`
里上一次构建记录的值（旧构建没有该字段时按 32M）。

---

## 2. 产物

| 文件 | 说明 |
|---|---|
| `out/nradio_c2000-max-SD_25.12-qmodem.img` | 默认变体**完整 SD 镜像**（约 54 MiB），`dd` 到整张卡 |
| `out/nradio_c2000-max-SD_25.12-<标签>.img` | 其它变体镜像，标签由三个轴拼成 |
| `out/nradio_c2000-max-SD_25.12-<标签>-sysupgrade.tar` | **SD 系统内升级包**（`sysupgrade` 用），首刷不能 `dd` 它 |
| `out/nradio_c2000-max-kmods_25.12-<标签>-<kver>.tar.gz` | 全量 kmod 的签名 APK 源（仅 `ALL_KMODS=1`） |
| `out/nradio_c2000-max-kmods_25.12-<标签>-<kver>.tar.gz.sig` | 上面 tar 包的分离签名（EC/SHA-256） |
| `out/apk-signing-public-key.pem` | 本次构建的 APK 签名公钥（镜像里也有一份） |
| `out/kmods-info.txt` | kmods 包的内核版本、包数、公钥指纹 |
| `out/build-info.txt` | 上一次构建的变体、REF、`.config` 哈希、kernel 分区大小设定（`make image` 用它命名并校验） |
| `out/kernel-partition-size` | 上一次整盘打包实际写入 GPT 的 kernel 分区字节数（`make sysupgrade` 用它校验） |
| `out/sd-kernel.itb` | kernel 分区用的 kernel + DTB（FIT），可单独替换 |
| `out/rootfs.squashfs` | rootfs 分区的只读根文件系统 |
| `out/SHA256SUMS` | 当前镜像的校验和 |

标签的规则是「只写非默认值」：默认的 `mt76` 不写，所以默认镜像仍叫
`...-qmodem.img`；换蜂窝栈是 `...-mt5700.img`；带风扇是
`...-qmodem-pwmfan.img`；将来接入私有 Wi-Fi 栈就是 `...-qmodem-mtk.img`。
也可以用 `IMG_NAME=` 显式覆盖。

`make image` 只把**上一次构建**的 rootfs 重新打包，不会重新编译软件包，
所以它会读 `out/build-info.txt` 校验变体和 `.config`，而不是盲目接受一个
`MODEM_MANAGER=` 参数。镜像内部还有 `/etc/c2000-variant`，登录后 `cat` 一下就知道
这台机器刷的是哪套变体。

### GitHub Actions 自动构建与发布

仓库带一条 `.github/workflows/build-release.yml`：推送 `v*` 标签（或在 Actions
页手动运行）会在 GitHub 上并行构建 **qmodem / mt5700 / 5gmodem / simple**
四个 modem 变体，以及 **`qmodem` + `WIFI=mt76hnat`** 组合，每个变体产出整盘
镜像、`-sysupgrade.tar` 和一套全量签名 kmods 源（`ALL_KMODS=1`），共 25 个
资产。全部挂到同一条 release，并生成合并的 `SHA256SUMS`。

每个变体在构建时各自生成一把临时 APK 签名密钥，生成后立即 `add-mask`，
签名完成后立即删除；公钥写进该变体镜像的 `/etc/apk/keys/public-key.pem` 并随
release 发布。密钥不跨 job 传递、不占用仓库 secret。release 的创建、权限、
资源和排错说明见 [`docs/CI.md`](docs/CI.md)。

---

## 3. 写入 SD 卡

```sh
lsblk                       # 确认目标盘
sudo ./scripts/flash-sd.sh /dev/sdX      # 自动选 out/ 中最近构建的镜像
# 或
make flash DEV=/dev/sdX
```

脚本默认写 `out/nradio_c2000-max-SD_25.12-*.img` 里 **mtime 最新**的一个，
所以刚编完 mt5700 就直接 `make flash`，不需要再指定变体。写卡与变体无关；需要指定镜像时：

```sh
# 直接给镜像路径
sudo ./scripts/flash-sd.sh /dev/sdX out/nradio_c2000-max-SD_25.12-mt5700.img
# make 变量
make flash DEV=/dev/sdX IMG=out/nradio_c2000-max-SD_25.12-mt5700.img
```

脚本会拒绝非可移动设备、正在承载 `/` 的盘、以及容量不足的卡，并要求输入 `YES`。

手动写入同理：

```sh
sudo dd if=out/nradio_c2000-max-SD_25.12-mt5700.img of=/dev/sdX bs=4M conv=fsync status=progress
sync
```

镜像默认约 54 MiB（`KERNEL_PARTITION_SIZE=dynamic` 时更小）：只写到 squashfs 末尾（也就是 overlay 的起点），卡再大也只写这一份；
**不要**再手工 `sgdisk -e` 或扩分区。首次启动时 `/usr/sbin/c2000-growfs`
会把 rootfs 扩到卡尾、修正主/备 GPT、清掉 overlay 位置上的旧数据，libfstools
接着在整张卡上创建 f2fs overlay（见 §7）。

插卡上电即从 SD 启动（U-Boot 已设 `boot_from_sd=1`）。**不要**对 SPI NOR 做任何写操作，
拔卡即可回到原厂系统。

---

## 4. SD 系统内升级（sysupgrade）

卡上跑的系统可以在运行时升级 kernel（FIT）和 rootfs（squashfs + f2fs overlay），
默认保留配置。**前提是卡里已经是带本适配的镜像**（2026-12 之后的构建）；更早的
镜像里 `platform.sh` 还是“检查通过、实际不升级、然后重启”的旧逻辑，必须先整盘
重写一次卡，之后才能用 `sysupgrade`。

### 升级包

```sh
make                # 整盘镜像 + 升级包一起产出
make sysupgrade     # 只用上次构建的 out/ 重新打升级包
```

产物 `out/nradio_c2000-max-SD_25.12-<标签>-sysupgrade.tar` 是 POSIX tar：

```text
sysupgrade-nradio_c2000-max/
├── CONTROL       BOARD=nradio_c2000-max
├── kernel        out/sd-kernel.itb（kernel + SD DTB 的 FIT）
└── root          out/rootfs.squashfs（已按 64 KiB 对齐）
<fwtool metadata：supported_devices=nradio,c2000-max>
```

`root` 会被 `truncate` 到 `align64k(squashfs bytes_used)`：fstools 的 `rootdisk`
按超级块算 overlay 起点，`emmc_upgrade_tar` 按 tar 成员长度算，两者必须一致，
否则会出现“升级成功但配置没了”。

**kernel 分区大小在首次写卡时固定在 GPT 里，`sysupgrade` 不会改 GPT。**
设备端按卡上实际的 kernel 分区校验升级包；构建端 `make sysupgrade` 按上一次
整盘打包记录的 `out/kernel-partition-size` 做同样的校验。因此用
`KERNEL_PARTITION_SIZE=dynamic` 打出的卡只保证“当前内核装得下”，以后内核
变大时 `sysupgrade` 会报 `kernel ... does not fit`，必须整盘重写；需要长期
升级的卡请用默认 32 MiB 或 `dynamic+8M` 等带余量的配置。

### 在路由器上

```sh
scp out/nradio_c2000-max-SD_25.12-qmodem-sysupgrade.tar root@192.168.1.1:/tmp/
ssh root@192.168.1.1

sysupgrade -T /tmp/nradio_c2000-max-SD_25.12-qmodem-sysupgrade.tar   # 只检查，不写
echo $?          # 0 = 可以升级；非 0 不要继续

sysupgrade /tmp/nradio_c2000-max-SD_25.12-qmodem-sysupgrade.tar      # 保留配置
sysupgrade -n /tmp/nradio_c2000-max-SD_25.12-qmodem-sysupgrade.tar   # 重置配置
```

- 本仓库是 SD-only 构建，不再生成 NAND 的 `...-squashfs-sysupgrade.itb`。
  SD 只接受上面的 tar；FIT、坏 tar、缺成员的 tar 会被判成 74
  （`forceable=0`，`sysupgrade -F` 也绕不过）。
- 升级只写 `/dev/mmcblk0p2`（kernel）和 `/dev/mmcblk0p3`（rootfs），不写 SPI、
  不动 GPT。写 rootfs 前会先清 kernel 分区的 8 个扇区，中断时 U-Boot 会回退 SPI 启动。
- 只保留**配置**：`-c`/`-o` 不会保留已装软件包，升级后需要重装
  （先 `sysupgrade -b` 备份，或 `opkg list-installed` 留档）。
- 跨变体（例如 `qmodem → mt5700`）必须用 `-n`，否则旧配置和新栈不匹配。
- 失败/中断：从 SPI 启动，用读卡器重写整盘镜像；旧卡保留即可回退。
- 一键脚本：`./scripts/sysupgrade-router.sh [升级包]`（不传时取 `out/` 最新的
  `*-sysupgrade.tar`）。脚本通过 SSH 流式上传并校验两端 sha256，先 `sysupgrade -T`，
  再执行 `sysupgrade`（默认保留配置，`UPGRADE_ARGS=-n` 可重置配置），然后等待
  重启（要求新的 `boot_id` 且启动时间很短）与 SSH 恢复。`ROUTER_HOST`、
  `ROUTER_PORT`、`ROUTER_USER`、`ROUTER_PASS`、`UPGRADE_ARGS`、`WAIT_PING`（可选，
  目标机重启后需能 ping 通该地址，例如 `223.5.5.5`）、`TIMEOUT` 都可用环境变量覆盖；
  SSH 密钥优先，失败时用 sshpass + `ROUTER_PASS`（默认空密码）。

---

## 5. 默认配置

| 项 | 值 |
|---|---|
| LAN | `br-lan` = `eth0` + 两个 AP，`192.168.1.1/24`，DHCP 100–249 |
| 设备身份 | 首次启动从 SPI `bdinfo` 的 `fac_mac` 派生 LAN/2.4G/5G MAC、ULA `/48`、DUID；镜像不写死 |
| WAN | `qmodem`/`mt5700`/`5gmodem` 方案由各自的模组管理软件创建并管理（`eth1`，MT5700M-CN NCM）；`simple` 方案是 `eth1` 上的 DHCP + DHCPv6 |
| 蜂窝管理 | `qmodem`：LuCI「调制解调器 → QModem」；`mt5700`：LuCI「移动网络 → 5G 模组管理」；`5gmodem`：LuCI 的 5G 模组页面；`simple`：`5g-up` 脚本（开机自动拨号） |
| SIM 切卡 | `qmodem` 的 QModem → SIM Switch；`mt5700` 的「SIM / USIM 卡管理 → SIM 槽位切换」；`5gmodem` 的「5G Modem → 网络」页顶部信息卡右侧三个槽位按钮；`simple` 的「网络 → SIM 卡切换」。四个入口最终都写 `cpe-sel0` + `AT^SCICHG`；当前槽位为缓存/推断值，目标槽无卡只告警 |
| Wi-Fi 2.4G | `ImmortalWrt-2.4G`，ch7，**EHT40**（`noscan 1`），`country US`，开放 |
| Wi-Fi 5G | `ImmortalWrt-5G`，ch36，**EHT160**（中心 5250），`country US`，开放 |
| 流卸载 | 软件卸载开（`flow_offloading=1`）；硬件卸载**关**（`flow_offloading_hw=0`，USB WAN 下无效） |
| 风扇 | 默认无（无模块、DTS `disabled`），需要时 `--with-pwmfan` |
| SSH | `ssh root@192.168.1.1`（空密码） |

IPv6：蜂窝侧只给 WAN 一个 /64、不下发 PD，因此 LAN 使用 **IPv6 中继（NDP 代理）**
（`ra/dhcpv6/ndp = relay`）。`qmodem`/`mt5700`/`5gmodem` 拨通 IPv6 后会各自创建
IPv6 承载接口并接管 relay master；`simple` 方案由 `wan6`（dhcpv6）+ `dhcp.wan`
（master）承担同样的角色。

需要 MLO / Wi-Fi 7 热点、或想调风扇时，见
[`docs/TROUBLESHOOTING.md`](docs/TROUBLESHOOTING.md)。

详细说明见 [`docs/MODIFICATIONS.md`](docs/MODIFICATIONS.md)、
[`docs/HARDWARE.md`](docs/HARDWARE.md)。

---

## 6. 目录结构

```
.github/workflows/build-release.yml  GitHub Actions：5 个变体构建（含 qmodem+mt76hnat）+ release
configs/config                 完整 .config（与基线提交对应；与变体无关）
configs/diffconfig             相对默认配置的差异（参考）
configs/feeds.conf             固定 feed（packages / luci）
configs/variants/<轴>/<id>.config   变体的包选择；文件存在即该变体存在
configs/variants/<轴>/<id>.feed     变体的三方源 / 单包 / 工具链规则
dts/                           板级设备树（真实文件，不再放在补丁里）
dts/wifi-mt76.dtsi             Wi-Fi 变体片段：pcie@0,0 下的驱动节点
dts/wifi-mt76hnat.dtsi         Wi-Fi 变体片段（与 mt76 相同；mt76hnat 变体）
overlay/base/                  所有变体共用的 rootfs 覆盖层
overlay/modem/<id>/            蜂窝栈叠加（simple 的 5g-up 脚本与 WAN 默认项）
overlay/wifi/<id>/             Wi-Fi 栈叠加（mt76 的 /etc/config/wireless；mt76hnat 另加 rxppd/模块/sysctl/hotplug）
patches/                       板级补丁：设备注册、board.d、platform.sh、LED 页面修正
patches/<轴>/<id>/             变体补丁（hw/pwmfan 的风扇 DTS、modem/<id> 的切卡补丁）
kconf/<轴>/<id>.config         变体需要的目标内核 config 片段
srcoverlay/<轴>/<id>/          变体新增/复制的源码树文件（内核补丁、files-6.12 源码）
sd/sd-kernel.its.in            kernel FIT 模板
sd/pack-sd-image.py            镜像打包脚本（生成保护性 MBR + 3 分区 GPT）
scripts/build.sh               构建流水线（轴解析 / 补丁回滚 / 校验 / 编译）
scripts/reset-src.sh           把源码树恢复到 REF（离线，用 .c2000-pristine）
scripts/mt5700-toolchain.sh    mt5700 Rust 后端的交叉工具链（rust-lld + target）
scripts/make-sd-image.sh       固件 -> SD 镜像 + sysupgrade tar（读 build-info 命名与校验）
scripts/make-kmods.sh          全量 kmod -> 签名 APK 源 + 分离签名（ALL_KMODS=1）
scripts/make-sysupgrade.sh     固件产物 -> SD sysupgrade tar（pad / metadata / 校验）
scripts/flash-sd.sh            写卡（带安全检查）
scripts/sysupgrade-router.sh   通用 SSH sysupgrade：上传校验、升级并等待重启恢复
src/c2000-growfs.c             首次启动把 rootfs 扩到卡尾的小工具（C，静态链接）
docs/                          变体机制、修改清单、硬件说明、HNAT、排错
docs/CI.md                     GitHub Actions 构建/发布说明（矩阵、权限、排错）
```

三个轴的完整说明、以及**接入私有 Wi-Fi 驱动需要加哪些文件**，见
[`docs/VARIANTS.md`](docs/VARIANTS.md)。

---

## 7. 工作原理（要点）

### SD 分区

| 分区 | 起始 LBA | 大小 | 内容 |
|---|---|---|---|
| p1 u-boot-env | 1024 | 512 KiB | 全零（SPI U-Boot 按名查找，条目必需） |
| p2 kernel | 2048 | 默认 32 MiB（`KERNEL_PARTITION_SIZE` 可改为固定值或动态值） | FIT：kernel + SD DTB |
| p3 rootfs | 随 kernel 分区大小变化（默认 67584） | 200 MiB（镜像里的最小值，首次启动扩到卡尾） | squashfs + f2fs 覆盖层 |

默认布局已去掉 `factory`（p3），因此不能直接换用 0305/xshark/Mwrt 等依赖 SD p3 的第三方内核；
需要这种兼容性时要另做保留 `factory` 的六分区版本。

rootfs 内部：squashfs 在偏移 0，f2fs（label `rootfs_data`）在 `align64k(squashfs 大小)`，
由 fstools 的 `rootdisk` 驱动自动发现并挂成 overlay —— 这是 OpenWrt 的标准机制。
镜像里只写 squashfs，**不预置 f2fs**：overlay 要占多大取决于卡容量，构建时不知道。
首次启动的顺序是：

1. `/lib/preinit/79-c2000-growfs`（preinit，早于 `80_mount_root`）调用
   `c2000-growfs`：把 GPT 里 `rootfs` 分区的 `last_lba` 改成
   `卡扇区数 - 34`，重算 entries/header 的 CRC，**先写备份 GPT、再写主 GPT**，
   最后用 `BLKPG_RESIZE_PARTITION` 把新尺寸直接告诉运行中的内核
   （不做整表重读：rootfs 正被挂成 `/`）。
2. `80_mount_root` → libfstools 的 `rootdisk` 在 rootfs 尾部看到未格式化区域（FS_NONE），
   就在对应的 loop 设备上 `mkfs.f2fs -l rootfs_data` 并挂成 overlay。

镜像本身只写到 squashfs 末尾（默认布局约 54 MiB，动态裁剪后更小）：rootfs 尾部不在镜像里，卡上那个位置
可能还是**上一张系统留下的旧 f2fs**。所以 `c2000-growfs` 在扩容时会把
`align64k(bytes_used)` 处的 4 KiB 清零（除非那里是 `sysupgrade` 写下的 gzip
配置备份），保证 fstools 看到的是 FS_NONE、按整卡新建 overlay。

所以第一次启动后 `df -h /overlay` 就是整张卡（32 GB 卡约 28.8 GB）。
`c2000-growfs` 每次启动都会跑，但幂等：rootfs 已经到卡尾就什么都不做；**只扩容、
不缩小**（默认 32M 布局下当前 GPT 的 rootfs 写到 LBA 479231，镜像只覆盖到 squashfs 末尾）。
中途断电最坏是本轮不扩容：备份 GPT 先写，主 GPT 仍是旧的、卡照常启动。

### 设备树的关键修改

1. **PCIe 节点必须有 5 个时钟**（`pl_250m`、`tl_26m`、`peri_26m`、`top_133m`、**`pextp_clk`**）。
   少 `pextp_clk` 时 `mt7996e` 下载 ROM patch 会让芯片复位（PCIe `SDES`），随后内核 panic。
2. **必须启用 `uart0`**（`pinctrl-0 = <&uart0_pins>`、`status = "okay"`），让 8250 驱动注册
   真正的 `ttyS0` 并持有时钟。早期版本漏了 `&uart0`，系统只靠 earlycon；`clk_disable_unused()`
   会关闭无人认领的 UART0 时钟，串口日志正好停在 `clk: Disabling unused clocks`。这个问题
   曾用 `clk_ignore_unused` 规避，现在已启用 `uart0`，bootargs 里不再需要该参数。
3. **DTS 基于 `mt7987b.dtsi`**（compatible `mediatek,mt7987b`），与实机 2 核 MT7987B
   一致，不再声明 CPU2/3；文件名仍沿用 `mt7987a-...`（profile/脚本按路径引用）。
4. **LED 节点使用可读的 `label`**（`c2000:power-green`、`c2000:power-red`、
   `c2000:signal-blue/green/red`，不带 `function`），颜色与实测一致。`qmodem` 变体的
   三颗信号灯由 `system.led` 的 `qmodem` 应用型 trigger 按 RSRQ 点亮，并提供
   `level=0` 的无信号/无 SIM 档位（默认不预置 LED 条目），不再由 QModem 的
   `c2000_max.sh` 控制；其它变体不新增应用型 trigger。

### 为什么 kernel 分区不带 initrd

内核用 `root=PARTLABEL=rootfs` 直接挂 rootfs 分区的 squashfs，再由 fstools 接上 f2fs overlay。
FIT 里只需要 kernel + DTB。当前 FIT 为 14,077,384 B；默认 kernel 分区 32 MiB 是给未来
内核、initramfs 和 sysupgrade 留的余量。`KERNEL_PARTITION_SIZE` 可改为固定大小，或用
`dynamic` 按 FIT 大小向上取 512 B 扇区精确装下（当前镜像 35.4 MiB）、`dynamic+8M`
再加 8 MiB 余量（43.4 MiB）。动态值越小镜像越小，但卡上 GPT 在首次写卡时就固定，
后续内核一旦超过该分区，`sysupgrade` 就会失败、只能整盘重写；因此默认保留 32 MiB。

---

## 8. 已知限制

- 只支持到 Wi-Fi 5 的老设备可能拒绝 EHT 信标（`ASSOCIATION_REJECTION`）。
  需要兼容时把 2.4G 改成 `HE20`：`uci set wireless.radio0.htmode='HE20'`。
- `country` 固定 `US`：CN regdb 在 5150–5250 只允许 80 MHz，160 MHz 需要 US 的 36–64 整段。
- 这台设备只有一个物理网口（MT7987 内置 2.5G PHY，`mac@1`），没有第二个 RJ45；
  其他固件里出现的 `eth0`（Airoha EN8811H）在本机是不存在的幽灵口。
- 蜂窝 USB WAN 下主线 `mtk_ppe` 无法绑定硬件流表，实际只有软件流卸载生效；
  因此默认关闭 `flow_offloading_hw`，见 [`docs/HNAT.md`](docs/HNAT.md)。
- 默认（`qmodem`）镜像第一次开机要在 LuCI 里扫描模组并填写 APN
  （本项目测试用的中国移动物联网卡是 `cmiot5g`）；它不会像 `5g-up` 那样
  开机自动发 `AT^NDISDUP`。想开箱即用可以用 `make MODEM_MANAGER=mt5700`（默认开启自动拨号）
  或 `make MODEM_MANAGER=simple`（开机自动 `AT^NDISDUP`）。
- `mt5700` 的上游包**独占**模组 AT 串口，严禁和 QModem/5gmodem/5g-up 同时运行；
  本仓库用构建期互斥校验保证一个镜像里只有一套。
- `5gmodem` 依赖 ModemManager、glib、libqmi/libmbim、adb 等，构建时间和镜像体积
  都是四套方案里最大的；只有 8 MB flash 的设备才需要考虑它的 `-lite` 变体，
  C2000-MAX 不需要。
- `sysupgrade` 只保留配置，不保留 overlay 里已安装的软件包；跨变体升级要 `-n`。
  升级包首次生效必须先整盘写一次卡（旧镜像没有 SD 分支），详见 §4。
- 扩容只发生在这个版本及以后的首次启动：2026-12 之前镜像写的卡（overlay 只有
  177 MB）必须整盘重写一次；重写后（以及此后的 `sysupgrade`）overlay 会在启动时
  按整卡大小重建。

---

## 9. 许可

补丁与适配文件遵循 GPL-2.0（与 OpenWrt 一致），脚本部分同样以 GPL-2.0 发布。
详见 [`LICENSE`](LICENSE)。
