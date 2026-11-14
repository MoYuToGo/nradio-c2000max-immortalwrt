# 硬件说明

## 概要

| 项 | 规格 |
|---|---|
| 型号 | NRadio C2000-MAX（丝印 WT9303） |
| SoC | MediaTek **MT7987A**（4× Cortex-A53） |
| 内存 | 512 MB DDR（DTS `memory` 需从 256 MB 改为 512 MB） |
| 闪存 | 32 MiB SPI NOR |
| 以太网 | **1 个 2.5G RJ45**，接 MT7987 内置 PHY |
| Wi-Fi | MediaTek **MT7990 / MT7993**，PCI ID `14c3:7993`，PCIe |
| 蜂窝 | **MT5700M-CN**，USB `3466:3301`，NCM + AT |
| 存储扩展 | microSD（U-Boot 已设 `boot_from_sd=1`） |

## 以太网

MT7987 以太网控制器有三个 MAC 节点，本机只用了 `mac@1`：

| 节点 | 状态 | 说明 |
|---|---|---|
| `mac@0` | **不上板** | DTS 里若干固件会写 Airoha EN8811H（`mdio 0x0b`），本机没有该芯片 |
| `mac@1` | 使用 | MT7987 内置 2.5G PHY（`mdio 0x0f`），即唯一的 RJ45，Linux 里是 `eth0` |
| `mac@2` | 不使用 | 厂商 SDK 用作 HNAT 的虚拟 `hnat`/`ppd` 口 |

> 其它固件（如 Padavanonly 的 mt798x 版本）会把 `mac@0` 也启用，于是多出一个
> `eth0`（Airoha PHY，初始化失败、永远 DOWN），并把真正的网口叫 `eth1`。
> 那只是板级定义错误，本适配没有启用 `mac@0`。

## Wi-Fi

- 芯片：MT7990/MT7993，单 wiphy、双 radio（2.4G `phy0.0`，5G `phy0.1`）
- 驱动：开源 mt76 的 `mt7996e`，固件包 `kmod-mt7990-firmware`
  （默认 `WIFI=mt76` 变体；私有驱动的 `wifi/mtk` 轴位已预留，见 `docs/VARIANTS.md`）
- 校准数据：DTS 从 SPI NOR 的 `Factory` 分区读 `eeprom_factory_0`（0x0，0x1e00）
- MAC：芯片 EEPROM 没有有效的 per-band MAC，`/etc/config/wireless` 里显式指定
- PCIe：`pcie0`，`PERST#` = GPIO 38，**必须**有 5 个时钟（含 `pextp_clk`）

## 蜂窝模组

- USB ID `3466:3301`（MT5700M-CN），枚举为 `cdc_ncm` 网卡（`eth1`）
- AT 口：`/dev/ttyUSB1`
- 内置 eSIM：`cpe-sel0`（GPIO 48）置 1 选择；模组供电 `cpe-pwr`（GPIO 49）置 1
- 拨号：`AT^SETAUTODIAL=1,2,"IPV4V6","cmiot5g","","",0` + `AT^NDISDUP=1,1`

## SPI NOR 分区（DTS 定义，本适配只读）

| 分区 | 偏移 | 大小 |
|---|---|---|
| BL2 | 0x000000 | 256 KiB |
| u-boot-env | 0x040000 | 64 KiB |
| Factory | 0x050000 | 1 MiB |
| bdinfo | 0x150000 | 512 KiB |
| FIP | 0x1d0000 | 1 MiB |
| firmware | 0x2d0000 | 约 29 MiB（规范构建时使用） |

SD 启动只读这些分区，不写。

## GPIO / LED

| 功能 | GPIO | 说明 |
|---|---|---|
| reset 键 | 1 | `KEY_RESTART` |
| 另一个键 | 0 | 未映射 |
| 状态灯 | 9 | `led_status`（绿） |
| 信号灯 1–3 | 8 / 11 / 10 | |
| 错误灯 | 12 | |
| `cpe-pwr` | 49 | 模组供电，低有效，输出高 |
| `cpe-sel0` | 48 | 内置 eSIM 选择，输出高 |
| `fan-hw` | 5 | 风扇，输出低 |

`fan-hw` 是风扇的硬件控制线（原厂用它做常转/温控切换）。板上只有 4-pin PWM
风扇**接口**，出厂**不带风扇**，所以默认镜像里没有 `kmod-hwmon-pwmfan`，
DTS 的 `&fan` / `&pwm` 也是 `disabled`。自己装风扇后用
`./scripts/build.sh --with-pwmfan` 构建即可启用（见 README）。

## 网口与命名对照

| 物理口 | 本适配 | 其它第三方固件 |
|---|---|---|
| MT7987 内置 PHY 口（唯一 RJ45） | `eth0` | `eth1` |
| （不存在的 Airoha 口） | — | `eth0`（故障） |
| USB 蜂窝 | `eth1` | `eth2` |
| HNAT 虚拟口 | — | `hnat` |
