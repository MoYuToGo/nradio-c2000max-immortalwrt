# NRadio C2000-MAX · ImmortalWrt 25.12（SD 卡第二系统）

给 **NRadio C2000-MAX（WT9303 / MT7987A）** 做的 ImmortalWrt 板级适配，全部基于
**开源驱动**（mt76 / mac80211），构建产物写入 **SD 卡**，不碰路由器 SPI NOR。

一条命令完成构建：

```sh
git clone <this-repo> && cd nradio-c2000max-immortalwrt
make
```

产物在 `out/`，可直接 `dd` 到 SD 卡。

- 基线：ImmortalWrt `openwrt-25.12` @ `3682a14`（Linux **6.12.112**）
- Wi-Fi：MT7990/MT7993（PCI `14c3:7993`），开源 **mt76**（`kmod-mt7996e` + `kmod-mt7990-firmware`），Wi-Fi 7 / 11be
- 5G：MT5700M-CN（USB NCM），默认由 **QModem**（`luci-app-qmodem-next`）管理；
  `--no-qmodem` 可退回原来的简易 `5g-up` 脚本
- 不含任何闭源 Wi-Fi 驱动，不写路由器闪存

---

## 1. 构建

### 依赖

```sh
# Debian / Ubuntu
sudo apt install build-essential git python3 rsync unzip gawk wget file \
     libncurses-dev libssl-dev zlib1g-dev f2fs-tools squashfs-tools \
     device-tree-compiler u-boot-tools

# Arch
sudo pacman -S base-devel git python rsync unzip gawk wget ncurses openssl \
     zlib file f2fs-tools squashfs-tools dtc uboot-tools
```

### 一键构建

```sh
make                  # 固件 + SD 镜像
make -j8              # 限制并行度
make firmware         # 只编固件（不打包 SD 镜像）
make with-pwmfan      # 启用可选 PWM 风扇后再构建
make no-qmodem        # 用旧的 5g-up 拨号脚本，不装 QModem
JOBS=8 ./scripts/build.sh
./scripts/build.sh --with-pwmfan
./scripts/build.sh --no-qmodem
```

默认安装 **QModem**（`qmodem` + `luci-app-qmodem-next`，来自
`github.com/FUjr/QModem` 这个第三方 feed，提交固定在 `configs/qmodem.feed`）。
它需要联网拉取；网络受限时可以把源码放到本地再用 `src-link`：

```sh
QMODEM_FEED="src-link qmodem /path/to/QModem" ./scripts/build.sh
```

`make no-qmodem` 完全不需要这个 feed：不装 QModem，改用 `extras/5g-up/`
里的简易拨号脚本（也就是以前的默认行为）。

默认构建**不包含** `kmod-hwmon-pwmfan`，DTS 里的 `&fan` / `&pwm` 也是
`disabled`：这台机器只有 4-pin PWM 风扇**接口**，出厂没装风扇。自己加装风扇后
用 `--with-pwmfan`（或 `make with-pwmfan`）构建，会额外应用
`patches/optional/0005-dts-enable-pwm-fan.patch` 并启用该内核模块。

脚本会依次完成：

1. 按固定提交 `3682a14` 拉取 ImmortalWrt（浅克隆，可复现）；
2. 更新/安装 feeds（packages、luci 为 `openwrt-25.12` 分支；默认再加上
   固定提交的 qmodem feed）；
3. 应用 `patches/` 里的 4 个板级补丁（`--with-pwmfan` 时再加
   `patches/optional/` 里的风扇补丁）；
4. 把 `files/` 覆盖到 rootfs（网络/无线/防火墙默认项）；`--no-qmodem`
   时再叠加 `extras/5g-up/`（拨号脚本 + WAN/DHCPv6 默认项）；
5. 写入 `configs/config`（默认再追加 `configs/qmodem.config`）并 `make defconfig`；
6. `make -j$JOBS` 编译；
7. 调用 `scripts/make-sd-image.sh` 生成 SD 镜像。

首次构建需要联网下载源码与工具链，时间取决于机器（8 核约 40–90 分钟），
空间约 25 GB。

网络受限时：脚本在 `git fetch` 失败后会自动改用 GitHub 的源码 tarball
（`codeload.github.com/.../tar.gz/<sha>`）。也可以自己准备源码目录后跳过拉取：

```sh
SRC=/path/to/immortalwrt ./scripts/build.sh --no-fetch
```

### 只重新打包镜像

改过 `files/` 或 SD 设备树后，不必整体重编：

```sh
make image
```

---

## 2. 产物

| 文件 | 说明 |
|---|---|
| `out/nradio_c2000-max-SD_25.12-wifi.img` | **完整 SD 镜像**（约 254 MB），`dd` 到整张卡 |
| `out/nradio_c2000-max-SD_25.12-wifi-bootonly.img` | 截断到 rootfs 起始的版本，配合已分区卡 |
| `out/sd-kernel.itb` | p5 用的 kernel + DTB（FIT），可单独替换 |
| `out/rootfs.squashfs` | p6 的只读根文件系统 |
| `out/SHA256SUMS` | 校验和 |

---

## 3. 写入 SD 卡

```sh
lsblk                       # 确认目标盘
sudo ./scripts/flash-sd.sh /dev/sdX
# 或
make flash DEV=/dev/sdX
```

脚本会拒绝非可移动设备、正在承载 `/` 的盘、以及容量不足的卡，并要求输入 `YES`。

手动写入同理：

```sh
sudo dd if=out/nradio_c2000-max-SD_25.12-wifi.img of=/dev/sdX bs=4M conv=fsync status=progress
sudo sgdisk -e /dev/sdX     # 卡比镜像大时修正备份 GPT
sync
```

插卡上电即从 SD 启动（U-Boot 已设 `boot_from_sd=1`）。**不要**对 SPI NOR 做任何写操作，
拔卡即可回到原厂系统。

---

## 4. 默认配置

| 项 | 值 |
|---|---|
| LAN | `br-lan` = `eth0` + 两个 AP，`192.168.1.1/24`，DHCP 100–249 |
| WAN | 默认由 QModem 创建并管理（`eth1`，MT5700M-CN NCM）；`--no-qmodem` 时是 `eth1` 上的 DHCP + DHCPv6 |
| 蜂窝管理 | 默认 QModem（LuCI 菜单「调制解调器 → QModem」）；`--no-qmodem` 时是 `5g-up` 脚本 |
| Wi-Fi 2.4G | `ImmortalWrt-2.4G`，ch7，**EHT40**（`noscan 1`），`country US`，开放 |
| Wi-Fi 5G | `ImmortalWrt-5G`，ch36，**EHT160**（中心 5250），`country US`，开放 |
| 流卸载 | 软件卸载开（`flow_offloading=1`）；硬件卸载**关**（`flow_offloading_hw=0`，USB WAN 下无效） |
| 风扇 | 默认无（无模块、DTS `disabled`），需要时 `--with-pwmfan` |
| SSH | `ssh root@192.168.1.1`（空密码） |

IPv6：蜂窝侧只给 WAN 一个 /64、不下发 PD，因此 LAN 使用 **IPv6 中继（NDP 代理）**
（`ra/dhcpv6/ndp = relay`）。默认模式下 QModem 拨通 IPv6 后会自己建 `*v6`
接口并把它设为 relay master；`--no-qmodem` 时由 `wan6`（dhcpv6）+ `dhcp.wan`
（master）承担同样的角色。

需要 MLO / Wi-Fi 7 热点、或想调风扇时，见
[`docs/TROUBLESHOOTING.md`](docs/TROUBLESHOOTING.md)。

详细说明见 [`docs/MODIFICATIONS.md`](docs/MODIFICATIONS.md)、
[`docs/HARDWARE.md`](docs/HARDWARE.md)。

---

## 5. 目录结构

```
configs/config         完整 .config（与基线提交对应）
configs/diffconfig     相对默认配置的差异（参考）
configs/pwmfan.config  --with-pwmfan 时追加到 .config 的内核符号
configs/qmodem.config  默认追加到 .config 的 QModem 包选择
configs/qmodem.feed    QModem feed（git 地址 + 固定提交）
patches/               4 个板级补丁：设备注册、board.d、platform.sh、两个 DTS
patches/optional/      可选补丁：0005 打开 PWM 风扇（--with-pwmfan）
files/                 rootfs 覆盖层（网络/无线/dhcp/防火墙、首个启动脚本）
extras/5g-up/          --no-qmodem 时叠加的旧拨号脚本与 WAN 默认项
sd/gpt-prefix.bin      厂商 GPT 前 34 扇区（分区表模板）
sd/sd-kernel.its.in    p5 FIT 模板
sd/pack-sd-image.py    镜像打包脚本
scripts/build.sh       一键构建
scripts/make-sd-image.sh  固件 -> SD 镜像
scripts/flash-sd.sh    写卡（带安全检查）
docs/                  修改清单、硬件说明、HNAT 记录、排错
```

---

## 6. 工作原理（要点）

### SD 分区

| 分区 | 起始 LBA | 大小 | 内容 |
|---|---|---|---|
| p1 bl2 | 1024 | 3.5 MiB | 全零 |
| p2 u-boot-env | 8192 | 512 KiB | 全零 |
| p3 factory | 9216 | 4 MiB | 可选，原厂 Factory 备份 |
| p4 fip | 17408 | 2 MiB | 全零 |
| p5 kernel | 21504 | 32 MiB | FIT：kernel + SD DTB |
| p6 rootfs | 87040 | 200 MiB | squashfs + f2fs 覆盖层 |

p6 内部：squashfs 在偏移 0，f2fs（label `rootfs_data`）在 `align64k(squashfs 大小)`，
由 fstools 的 `rootdisk` 驱动自动发现并挂成 overlay —— 这是 OpenWrt 的标准机制，
不需要任何自定义脚本。由于偏移由 squashfs 大小决定，打包脚本每次都会重新计算。

### 设备树的两处关键修改

1. **PCIe 节点必须有 5 个时钟**（`pl_250m`、`tl_26m`、`peri_26m`、`top_133m`、**`pextp_clk`**）。
   少 `pextp_clk` 时 `mt7996e` 下载 ROM patch 会让芯片复位（PCIe `SDES`），随后内核 panic。
2. **bootargs 必须带 `clk_ignore_unused`**，否则内核在 `clk_disable_unused()` 死机。

### 为什么 p5 不带 initrd

内核用 `root=PARTLABEL=rootfs` 直接挂 p6 的 squashfs，再由 fstools 接上 f2fs overlay。
FIT 里只需要 kernel + DTB（约 14 MB，p5 有 32 MiB）。

---

## 7. 已知限制

- 只支持到 Wi-Fi 5 的老设备可能拒绝 EHT 信标（`ASSOCIATION_REJECTION`）。
  需要兼容时把 2.4G 改成 `HE20`：`uci set wireless.radio0.htmode='HE20'`。
- `country` 固定 `US`：CN regdb 在 5150–5250 只允许 80 MHz，160 MHz 需要 US 的 36–64 整段。
- 这台设备只有一个物理网口（MT7987 内置 2.5G PHY，`mac@1`），没有第二个 RJ45；
  其他固件里出现的 `eth0`（Airoha EN8811H）在本机是不存在的幽灵口。
- 蜂窝 USB WAN 下主线 `mtk_ppe` 无法绑定硬件流表，实际只有软件流卸载生效；
  因此默认关闭 `flow_offloading_hw`，见 [`docs/HNAT.md`](docs/HNAT.md)。
- 默认镜像装的是 QModem，第一次开机要在 LuCI 里扫描模组并填写 APN
  （本项目测试用的中国移动物联网卡是 `cmiot5g`）；它不会像 `5g-up` 那样
  开机自动发 `AT^NDISDUP`。想开箱即用就用 `--no-qmodem`。

---

## 8. 许可

补丁与适配文件遵循 GPL-2.0（与 OpenWrt 一致），脚本部分同样以 GPL-2.0 发布。
详见 [`LICENSE`](LICENSE)。
