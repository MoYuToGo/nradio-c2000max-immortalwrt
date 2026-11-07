# 排错

## 构建

**`feeds update` 失败**
GitHub 访问不稳时重试；也可以预先在 `build/immortalwrt` 里手动
`./scripts/feeds update -a && ./scripts/feeds install -a`，再用
`./scripts/build.sh --no-fetch` 继续。

**`configs/config` 里有无法识别的符号**
`make defconfig` 会自动丢弃并提示。只要 `nradio_c2000-max` 这个 profile 还在
（`grep nradio build/immortalwrt/.config`），构建就是对的。

**`mkfs.f2fs` / `mkimage` 找不到**
`mkimage`、`mksquashfs4` 由固件构建过程自己生成在
`build/immortalwrt/staging_dir/host/bin/`；`mkfs.f2fs` 需要宿主安装 `f2fs-tools`。

**编译空间不足**
完整构建约需 25 GB，`out/` 另占约 0.6 GB。

## SD 启动

**插卡后仍进原厂系统**
- U-Boot 环境 `boot_from_sd` 必须为 1：串口里 `printenv boot_from_sd`；
- 卡必须是 `dd` 出来的整盘镜像，不是拷贝文件；
- 换过卡后 GPT 备份位置可能不对，写完后执行 `sgdisk -e /dev/sdX`。

**启动卡在 `clk_disable_unused` 或直接 panic**
SD DTB 必须带 `clk_ignore_unused`，且 PCIe 节点必须是 5 个时钟。
检查 `dmesg | grep -c SDES` 应为 0。

**rootfs 挂不上 / 进不了系统**
squashfs 必须用 `-comp xz -b 262144 -no-xattrs -all-root` 生成。
本内核没开 `CONFIG_SQUASHFS_XATTR` 和 `CONFIG_XZ_DEC_ARM`。

## Wi-Fi

**5G 没有信号 / 只有 20 MHz**
`channel=auto` 时本芯片的 ACS 不会完成，必须固定信道（默认 ch36）。
`iwinfo` 里 5G 应显示 160 MHz、中心 5250。

**2.4G 只有 20 MHz**
- 需要 `option noscan '1'`（跳过 40 MHz 共存扫描）；
- 邻居占用 ch6/ch1 时，主机在 `HT_BSSCoexistence` 检查里会退回 20 MHz。

**Wi-Fi 5 老设备连不上**
EHT 信标被拒（`ASSOCIATION_REJECTION`）。临时改
`uci set wireless.radio0.htmode='HE20'`，或单独开一个 `HE20` 的 BSS 给它。

**没有 160 MHz 选项**
`country` 必须是 `US`（CN regdb 在 5150–5250 只给 80 MHz）。

**客户端连上但拿不到 IP**
AP 必须和 `eth0` 在同一个 `br-lan` 里：`ls /sys/class/net/br-lan/brif/`。

## IPv6

蜂窝侧只下发 WAN 一个 /64，没有 PD。默认已配置 IPv6 中继：

```sh
uci show dhcp | grep -E 'ra=|dhcpv6=|ndp='
```

客户端需要重新发 RS 才会拿到全局地址：

- Windows：`ipconfig /release6` + `ipconfig /renew6`
- Linux：`systemctl restart NetworkManager`
- 或断开重连 Wi-Fi / 网线

路由器自身验证：

```sh
ip -6 addr show eth1          # WAN 有 2409:... /64
ping -6 -c2 2400:3200::1
```

## 杂项

**日志里反复出现 `-23 Too many open files in system`**
`wifi reload` 时 wifi-scripts 会报这个错误，但 AP 仍能正常起来（本版已知噪声），
不影响使用。

**没有 Wi-Fi 7 / MLO 热点，想自己加**
默认只配了 2.4G（`ImmortalWrt-2.4G`）和 5G（`ImmortalWrt-5G`）两个普通 AP。
MLO 在本版 wifi-scripts 里每个接口都是单链路 MLD，实测没有带宽收益，所以没打包。
要实验的话手动加（两个 radio 各一个、同 SSID、WPA3-SAE + PMF）：

```sh
for r in radio0 radio1; do
  s=$(uci add wireless wifi-iface)
  uci set wireless.$s.device="$r"
  uci set wireless.$s.network='lan'
  uci set wireless.$s.mode='ap'
  uci set wireless.$s.ssid='ImmortalWrt-7'
  uci set wireless.$s.encryption='sae'
  uci set wireless.$s.key='12345678'
  uci set wireless.$s.ieee80211w='2'
  uci set wireless.$s.mlo='1'
done
uci commit wireless && wifi reload
```

**风扇不转 / 没有风扇设备**
板上只有 PWM 风扇接口，出厂不带风扇，所以默认镜像里没有 `kmod-hwmon-pwmfan`，
DTS 的 `&fan`、`&pwm` 也是 `disabled`。自己装了风扇就用
`./scripts/build.sh --with-pwmfan`（或 `make with-pwmfan`）重新构建。

**蜂窝没有拨号（默认 QModem 镜像）**
QModem 不会开机自动发 `AT^NDISDUP`，需要在 LuCI「调制解调器 → QModem」里扫描模组、
确认 AT 端口（`/dev/ttyUSB1` 一带）和数据接口（`eth1`），然后填 APN
（本项目测试卡是 `cmiot5g`）、PDP 类型 `IPv4/IPv6`，再启用拨号。
排查顺序：`logread -e qmodem`、`/etc/init.d/qmodem_init status`、
`ubus list | grep qmodem`，以及 `ip link show eth1` 看 NCM 网卡是否枚举。

**蜂窝没有拨号（`--no-qmodem` 镜像）**
看 `/tmp/5g-up.log`：应能看到 `AT^NDISDUP=1,1` 的 `OK` 和
`carrier=1`。若 `/dev/ttyUSB1` 不存在，等模组枚举（脚本最多等 90 秒）。
