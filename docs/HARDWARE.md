# 硬件说明

## 概要

| 项 | 规格 |
|---|---|
| 型号 | NRadio C2000-MAX（丝印 WT9303） |
| SoC | MediaTek **MT7987B**（2× Cortex-A53） |
| 内存 | 512 MB DDR（DTS `memory` 需从 256 MB 改为 512 MB） |
| 闪存 | 32 MiB SPI NOR |
| 以太网 | **1 个 2.5G RJ45**，接 MT7987 内置 PHY |
| Wi-Fi | MediaTek **MT7990 / MT7993**，PCI ID `14c3:7993`，PCIe |
| 蜂窝 | **MT5700M-CN**，USB `3466:3301`，NCM + AT |
| 存储扩展 | microSD（U-Boot 已设 `boot_from_sd=1`） |

> SoC 变体按实机认定：BL2 打印 `CPU: MT7987B`，`/proc/cpuinfo` 只有 2 个 processor。
> 板级 DTS 基于 `mt7987b.dtsi`，`compatible` 为
> `nradio,c2000-max`, `mediatek,mt7987b`, `mediatek,mt7987`：只声明 2 个 CPU，
> thermal 冷却映射也只用 cpu0/cpu1，启动时不再出现
> `psci: failed to boot CPU2/CPU3 (-95)`。文件名仍沿用 `mt7987a-...`
> （`filogic.mk` 的 `DEVICE_DTS` 与打包脚本按此路径引用），只是历史命名。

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
- MAC：芯片 EEPROM 没有有效的 per-band MAC；首次启动从 SPI `bdinfo` 的
  `fac_mac` 派生 LAN/2.4G/5G MAC（规则见 `docs/MODIFICATIONS.md` §5.1），
  镜像不再写死
- PCIe：`pcie0`，`PERST#` = GPIO 38，**必须**有 5 个时钟（含 `pextp_clk`）。
  现用 DTS 写的是 `reset-gpios`，但本内核的 `pcie-mediatek-gen3` 只读
  `wifi-reset-gpios` / `wifi-reset-msleep`，所以复位实际未生效——待修项。

## 蜂窝模组

- USB ID `3466:3301`（MT5700M-CN），枚举为 `cdc_ncm` 网卡（`eth1`）
- AT 口：`/dev/ttyUSB1`
- 模组供电：`cpe-pwr`（GPIO 49）置 1
- 拨号：`AT^SETAUTODIAL=1,2,"IPV4V6","cmiot5g","","",0` + `AT^NDISDUP=1,1`
- 切卡：不是一条 AT 命令，而是 **GPIO 48 + `AT^SCICHG`** 两个维度同时动作；
  这个两维切卡方式是 **C2000-MAX 本设备特有**的，不要套到其他 Huawei 模组上。
  真值表见下表；`/usr/sbin/c2000-simsel` 是四套方案共用的板级助手。

### SIM 卡槽真值表

| 目标卡槽 | 编号 | `cpe-sel0`（GPIO 48） | `AT^SCICHG` | 备注 |
|---|---|---:|---|---|
| 外置 SIM1（背面） | `0` | `0` | `1,0` | 只发 AT 到不了这里 |
| 外置 SIM2（正面） | `6` | `1` | `0,1` | |
| 内置 eSIM | `1` | `1` | `1,0` | 仅授权模组（MT5700M/鲲鹏） |

2026-11-15 按实机丝印复核：**`0` = 外置 SIM1（背面）、`6` = 外置 SIM2（正面）**。
Mwrt 镜像的界面把正面/背面标反了；本表按实机丝印，其它对照表以此为准。

`cpe-sel0` 是“外置 SIM1 ↔ 另外一路”的二选一开关，高电平那一路到底落到
SIM2 还是 eSIM 由模组内部 USIM 通道决定。切换顺序（与厂商/Mwrt/xshark 一致）：

```
AT^SCICHG -> AT^HVSST=1,0 -> sleep 3 -> AT^HVSST=1,1
          -> AT+CFUN=0 -> sleep 3 -> AT+CFUN=1
```

DTS 用 `gpio-export` 导出 `/sys/class/gpio/cpe-sel0/value`（不是 `gpio-hog`），
默认输出 `1`（eSIM/SIM2 侧）。`/etc/config/c2000-simsel` 保存上次选择，
`/etc/init.d/c2000-simsel` 在 START=19 恢复 GPIO。

**实机注意（2026-11-14，MT5700M-CN）**：`AT^HVSST=1,0` 即使切换有效也常返回
`+CME ERROR: 787`；目标槽没有卡时 `AT^HVSST=1,1` 返回 `+CME ERROR: 13`。
厂商 `cpetools` 忽略这两个 HVSST 应答，只检查 `AT^SCICHG` 是否 OK，再做
`CFUN=0/1`。因此切卡代码**不要把 `HVSST=1,0` 的 787 当失败**；但
`HVSST=1,1` 的 `+CME ERROR: 13` 是“目标槽无卡”的可靠信号，要在 `CFUN=0/1`
之后重新查询一次（刚切完/刚 `CFUN=1` 时模组可能还报旧槽的 READY）。其余
HVSST 错误忽略，最后再用 `AT+CPIN?` 确认。目标槽无卡时**只告警**：助手会把目标槽写入 `/etc/config/c2000-simsel`，
并在界面/返回值里给出 warning。

模组没有查询物理卡槽的 AT 命令，所以“当前卡槽”是**缓存值**：
`simple` 的 LuCI 页只读 `/etc/config/c2000-simsel`，加载时不做任何 AT 探测，
保证页面秒开；开机/5g-up 的 `apply` 仍会用 `AT^SCICHG?` 判断是否需要重置模组。
四套管理器的状态页都应明确这一点，不要把缓存值当成硬件查询结果。

`simple` 切卡前会先 `stop` 5g-up（它的 AT reader 不参与 `c2000-simsel` 的锁），
成功后再由页面 `reconnect` 重启；硬失败时助手会在旧卡槽上自动重新拉起 5g-up。
目标槽无卡（返回 3）不自动重拨，插卡后重新选一次该卡槽即可。

## SPI NOR 分区（DTS 定义，本适配只读）

| 分区 | 偏移 | 大小 |
|---|---|---|
| BL2 | 0x000000 | 256 KiB |
| u-boot-env | 0x040000 | 64 KiB |
| Factory | 0x050000 | 1 MiB |
| bdinfo | 0x150000 | 512 KiB |
| FIP | 0x1d0000 | 1 MiB |
| firmware | 0x2d0000 | 约 29 MiB（原厂固件分区，本适配不生成也不写入） |

SD 启动只读这些分区，不写。

## GPIO / LED

| 功能 | GPIO | 说明 |
|---|---|---|
| reset 键 | 1 | `KEY_RESTART` |
| 另一个键 | 0 | 未映射 |
| 电源灯（绿） | 9 | `led_status`，sysfs `c2000:power-green` |
| 电源灯（红） | 12 | `led_error`，sysfs `c2000:power-red`；可在 qmodem 变体中配置为无信号/无 SIM 指示 |
| 信号灯（蓝，信号最好） | 8 | `led_sig1`，sysfs `c2000:signal-blue` |
| 信号灯（绿，信号一般） | 11 | `led_sig2`，sysfs `c2000:signal-green` |
| 信号灯（红，信号最差） | 10 | `led_sig3`，sysfs `c2000:signal-red` |
| `cpe-pwr` | 49 | 模组供电，低有效，输出高 |
| `cpe-sel0` | 48 | SIM 卡槽选择：0=外置 SIM1，1=外置 SIM2/内置 eSIM 侧；`gpio-export`，用户态可写 |
| `fan-hw` | 5 | 风扇，输出低 |

DTS 的五个 LED 节点用可读的 `label` 直接生成 sysfs 名（不带 `function`），
颜色按用户逐个点亮确认的结果填写；启动 aliases 仍指向 `led_status`（电源绿）与
`led_error`（电源红）。

`qmodem` 变体不再由 QModem 的 `c2000_max.sh` 控制 LED：三颗信号灯由
`/etc/config/system` 里 `trigger=qmodem`、`role=signal`、`level=1/2/3` 的条目交给
`qmodem-led` 应用型 trigger，按 RSRQ 点亮对应颜色。无 SIM、无模组或 RSRQ 无效时
映射到 `level=0`；默认不预置对应的 LED 条目，可在 LuCI 里把某颗灯（例如电源红）
配置为 level 0。电源灯不再按外网状态切换，电源绿保留启动阶段 `diag.sh` 的常亮。
其它变体不新增应用型 trigger。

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
