# 修改清单（相对 ImmortalWrt 主线）

记录本适配相对 **ImmortalWrt `openwrt-25.12` @ `3682a14`**（2026-10-30，Linux 6.12.112）
增加了什么、改了什么，以及明确没有动什么。

---

## 一句话总结

主线已经包含 MT7987、MT7990（mt76）、MT5700M（cdc_ncm）所需的全部支持。
本适配**没有新增内核补丁**，只是把主线已有的内核模块按需打开。相对主线增加了：

1. 一个板级 device profile 和两个 DTS（`mt7987a-nradio-c2000-max{,-sd}.dts`）；
2. rootfs 默认配置（网桥、双频 AP、防火墙、IPv6 中继）；
3. 默认安装第三方 **QModem** 套件（`qmodem` + `luci-app-qmodem-next`）；
   `--no-qmodem` 时改用 `extras/5g-up/` 里的简易拨号脚本；
4. SD 双系统打包方式（p5 kernel FIT + p6 squashfs/f2fs）。

---

## 1. 源码改动

### 1.1 修改的现有文件（3 个）

| 文件 | 改动 | 目的 |
|---|---|---|
| `target/linux/mediatek/image/filogic.mk` | 新增 `Device/nradio_c2000-max`（+19 行） | 注册设备、DTS、包列表、sysupgrade 规则 |
| `target/linux/mediatek/filogic/base-files/etc/board.d/02_network` | 加入 `nradio,c2000-max`（+1 行） | 首次启动生成 lan/wan |
| `target/linux/mediatek/filogic/base-files/lib/upgrade/platform.sh` | 加入 `nradio,c2000-max`（+1 行） | sysupgrade 走 FIT 路径 |

对应 `patches/0001`–`0003`。

### 1.2 新增文件（2 个 DTS）

| 文件 | 用途 |
|---|---|
| `target/linux/mediatek/dts/mt7987a-nradio-c2000-max.dts` | 规范构建（NAND/sysupgrade）用 |
| `target/linux/mediatek/dts/mt7987a-nradio-c2000-max-sd.dts` | **SD 启动实际使用** |

对应 `patches/0004`。默认构建里 DTS 的 `&fan` / `&pwm` 是 `disabled`——
板上只有 PWM 风扇接口、出厂不带风扇。`patches/optional/0005-dts-enable-pwm-fan.patch`
只把这两个节点改回 `okay`，仅在 `--with-pwmfan` 时应用。

### 1.3 构建配置

`configs/config` 是完整的 `.config`，相对主线默认值只多出 f2fs 工具支持与
设备默认包（`kmod-mt7996e`、`kmod-mt7990-firmware`、`wpad-openssl` 等，
均为主线已有包）。`configs/diffconfig` 是同一份差异的精简形式。

默认构建会在其后追加 `configs/qmodem.config`（QModem 包选择），并额外拉取
`configs/qmodem.feed` 里的第三方 feed；`--no-qmodem` 两者都不使用。

---

## 2. 内核：没有新增补丁

| 目录 | 补丁数 | 与 upstream `3682a14` 的差异 |
|---|---|---|
| `target/linux/mediatek/patches-6.12` | 155 | 0 |
| `target/linux/generic/pending-6.12` | 151 | 0 |
| `target/linux/generic/backport-6.12` | 286 | 0 |

Wi-Fi 的 `mt7996e` 来自 OpenWrt 的 **mt76 软件包**（`2026.03.19~39c960c3`），
mac80211/cfg80211 来自 backports **6.18.55**，都不产生内核树补丁。

---

## 3. SD 设备树（`...-sd.dts`）关键点

| 项 | 取值 | 说明 |
|---|---|---|
| `memory` | `0x40000000 + 0x20000000` | 512 MB（dtsi 默认 256 MB） |
| `&gmac0` | `disabled` | 板上没有第二个 PHY（Airoha EN8811H 不存在） |
| `&gmac1` | `phy-mode="internal"`、`phy15` | 唯一的 2.5G 口 = `eth0` |
| `&gmac2` | `disabled` | HNAT 虚拟口不用 |
| `&pcie0` | `pinctrl-0=<&pcie0_pins>`、`reset-gpios=<&pio 38 ...>` | Wi-Fi 芯片 PERST# |
| `&pcie0` 时钟 | **5 个**：`pl_250m`、`tl_26m`、`peri_26m`、`top_133m`、**`pextp_clk`** | 关键 |
| `mt7990@0,0` | `nvmem-cells=<&eeprom_factory_0>` | 使用板上校准数据 |
| `chosen/bootargs` | 含 **`clk_ignore_unused`**、`root=PARTLABEL=rootfs` | 见下 |
| `gpio-hog` | `cpe-pwr`(49)、`cpe-sel0`(48)、`fan-hw`(5) | 替代原厂 `gpio-export` |
| `&fan` / `&pwm` | `disabled`（默认） | 只有风扇接口、没有风扇；`--with-pwmfan` 打开 |

原厂 DTB 只有 4 个时钟（缺 `pextp_clk`）。用它启动时系统能跑、LAN/5G 正常，
但只要 `mt7996e` 下载 ROM patch，芯片就会断开 PCIe（`RxErr` → `SDES`），
随后内核在访问 Wi-Fi 寄存器时同步外部中止并 panic。补上第 5 个时钟后
patch/WM 固件全部正常。

`clk_ignore_unused` 同样是必须的：没有它，内核在 `clk_disable_unused()` 阶段死机。

---

## 4. SD 镜像布局

| 分区 | 起始 LBA | 大小 | 内容 |
|---|---|---|---|
| p1 bl2 | 1024 | 3.5 MiB | 全零 |
| p2 u-boot-env | 8192 | 512 KiB | 全零 |
| p3 factory | 9216 | 4 MiB | 可选，原厂 Factory 副本 |
| p4 fip | 17408 | 2 MiB | 全零 |
| p5 kernel | 21504 | 32 MiB | kernel-only FIT（约 14 MB） |
| p6 rootfs | 87040 | 200 MiB | squashfs + f2fs 覆盖层 |

p5 的 FIT 只包含 **kernel + SD DTB**，不带 initrd：内核按
`root=PARTLABEL=rootfs` 直接挂 p6 的 squashfs。

p6 内部：

- squashfs 在偏移 0；
- f2fs（label `rootfs_data`）在 `align64k(squashfs 大小)` 处，填满剩余空间；
- fstools 的 `rootdisk` 驱动读取 squashfs 超级块算出大小、64K 对齐后
  用 loop 设备把 f2fs 挂成 overlay。这是 OpenWrt 标准机制，无自定义脚本。

因此 squashfs 的体积一旦变化，overlay 偏移和大小也必须跟着变，
`sd/pack-sd-image.py` 每次都会重新计算。

squashfs 参数必须是：

```
-comp xz -b 262144 -no-xattrs -all-root
```

本内核未开 `CONFIG_SQUASHFS_XATTR` / `CONFIG_XZ_DEC_ARM`，带 xattr 或用
`-Xbcj arm` 生成的镜像挂不上。

---

## 5. rootfs 默认配置（`files/`）

| 文件 | 内容 |
|---|---|
| `etc/config/network` | LAN = `br-lan`（ports `eth0`），LAN MAC `<mac>`；不含 WAN（默认由 QModem 建） |
| `etc/uci-defaults/99-c2000-network` | 首次启动重建 LAN/bridge 与 DHCP、IPv6 中继 |
| `etc/config/firewall` | 基线默认值 + `flow_offloading_hw=0`（USB WAN 下无效，见 `docs/HNAT.md`）；整份文件只有这一行与上游不同，升基线时需同步 |
| `etc/config/wireless` | 2.4G（SSID `ImmortalWrt-2.4G`，`EHT40`/ch7/`noscan 1`）、5G（`ImmortalWrt-5G`，`EHT160`/ch36），`country US`，开放；不带 MLO 热点 |
| `etc/config/dhcp` | LAN DHCP 100–249/12h；LAN 走 IPv6 中继（`ra/dhcpv6/ndp=relay`） |

`extras/5g-up/`（只在 `--no-qmodem` 时叠加）：

| 文件 | 内容 |
|---|---|
| `usr/sbin/5g-up` + `etc/init.d/5g-up` | MT5700M-CN 拨号（`AT^SETAUTODIAL` / `AT^NDISDUP`） |
| `etc/rc.d/S995g-up` | 开机启用上述脚本（符号链接） |
| `etc/uci-defaults/98-c2000-wan` | 建立 `wan`（eth1 DHCP）/`wan6`（DHCPv6）/`dhcp.wan` relay master |

内核对 Wi-Fi/5G 的支持仍全部来自主线：`kmod-mt7996e`、`kmod-mt7990-firmware`、
`kmod-usb-net-cdc-ncm`、`kmod-usb-serial-option`、`kmod-fs-f2fs` 等。

**QModem**（默认安装）来自 `github.com/FUjr/QModem`，提交固定在
`configs/qmodem.feed`；它是一组 shell + LuCI(JS) + 少量 C 小工具，没有闭源组件。
它把主线已有的 `kmod-usb-serial-qualcomm`、`kmod-usb-wdm`、`kmod-usb-net-cdc-mbim`、
`kmod-usb-net-rndis`、`kmod-usb-net-huawei-cdc-ncm`、`kmod-usb-net-qmi-wwan`
等模块打开；我们选的是**主线通用 QMI 驱动**，没有用 QModem 自带的厂商
`qmi_wwan_q`/MHI 内核模块。

默认设备包**不含** `kmod-hwmon-pwmfan`：`--with-pwmfan` 会在 `.config` 里补上
`configs/pwmfan.config` 的内容（`CONFIG_PACKAGE_kmod-hwmon-pwmfan=y`），
并应用 `patches/optional/` 里的 DTS 补丁。

---

## 6. Wi-Fi 适配结论（调试摘要）

| 观察 | 结论 |
|---|---|
| 芯片 ID `14c3:7993`，固件 `mt7990_*` | 同一颗芯片（原厂称 MT7993），走 mt76 `mt7996e` |
| 原厂 DTB（4 时钟）patch 下载中复位 → panic | 缺 `pextp_clk` |
| 主线 DTB（5 时钟）固件加载成功、AP 能起 | 修正后可用 |
| 主线 DTB 在 `clk_disable_unused()` 死机 | 加 `clk_ignore_unused` |
| Wi-Fi 5 平板关联失败 | 不认 EHT 信标；原厂/xshark 同样如此，需要时改 `HE20` |
| 关联成功但拿不到 IP | AP 不在 `br-lan` 里，建桥后正常 |
| EEPROM 无有效 per-band MAC | 用 `/etc/config/wireless` 的 `macaddr` 指定 |
| 5G 40/160 MHz 看不到信号 | `channel=auto` 时 ACS 在本芯片上不完成，必须固定信道 |

---

## 7. 明确**没有**改的东西

- 没有修改/写入路由器 **SPI NOR**（BL2、u-boot-env、Factory、bdinfo、FIP 全部未动）；
- 没有使用任何**闭源 Wi-Fi 驱动**（`mt_wifi.ko` / `mt7993.ko` / `mtk_pci.ko` 均未使用）；
- 没有新增内核补丁（只把主线已有的 kmod 打开，QModem 用的也是主线驱动）；
- 没有改 U-Boot 环境变量（`boot_from_sd` 是原有设置）；
- 没有动 5G 模组固件，只通过 AT 命令拨号。
