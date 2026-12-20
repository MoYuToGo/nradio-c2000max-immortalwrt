# 排错

## 变体

**想确认这套源码能拼出哪些镜像**
`make variants` 列出三个轴上的变体；`make prepare MODEM_MANAGER=... WIFI=...` 只做
变体解析和包校验（约 20 秒），不编译。

**换方案后 `make image` 报 `the last build stopped after variant preparation`**
`make prepare` 只改了 `.config`，`build_dir/` 里还是上一套变体的 rootfs。
先 `make`（真正编译）再 `make image`。确实知道树是新的时可以用 `FORCE=1`。

**`make image` 报 `the last build was modem=..., not modem=...` /
`.config changed since the last build`**
说明请求的变体和 `out/build-info.txt` 记录的不一致，或者源码树的 `.config`
在这次构建之后又变过（换变体、跑过 `menuconfig`）。要么按提示重新编译，
要么 `FORCE=1` 强行以现有 rootfs 打包。

**`error: patch does not apply:** ...**
源码树被**旧版本**的补丁打过（旧版 build.sh 没有 `.board-state`，无法逆序回滚）。
用 `./scripts/reset-src.sh`（或 `make reset-src`）把补丁碰过的文件恢复到 `REF`，
再重新构建。第一次用本版本构建后，源码树里会有 `.c2000-pristine/` 原始副本，
之后复位不需要网络；没有原厂文件、没有 `.git`、也没有网络时，只能删掉源码树重建。

**风扇补丁应用后想撤掉**
不需要手工回滚：不带 `PWM_FAN=1` 再构建一次即可，`build.sh` 会按
`.board-state` 逆序撤销 `patches/hw/pwmfan/`。

## 构建

**`feeds update` 失败**
GitHub 访问不稳时重试；也可以预先在 `build/immortalwrt` 里手动
`./scripts/feeds update -a && ./scripts/feeds install -a`，再用
`./scripts/build.sh --no-fetch` 继续。

**`configs/config` 里有无法识别的符号**
`make defconfig` 会自动丢弃并提示。只要 `nradio_c2000-max` 这个 profile 还在
（`grep nradio build/immortalwrt/.config`），构建就是对的。

**`mkimage` / `mksquashfs` 找不到**
`mkimage`、`mksquashfs4` 由固件构建过程自己生成在
`<源码树>/staging_dir/host/bin/`；都没有时说明还没跑过一次 `make`。

**编译空间不足**
完整构建约需 25 GB，`out/` 另占约 0.6 GB。

## SD 启动

**插卡后仍进原厂系统**
- U-Boot 环境 `boot_from_sd` 必须为 1：串口里 `printenv boot_from_sd`；
- 卡必须是 `dd` 出来的整盘镜像，不是拷贝文件；
- 不要再手工 `sgdisk -e` / 扩分区：镜像里的 rootfs 只到 200 MiB，首次启动由
  `c2000-growfs` 扩到卡尾（见下一条）。手工改表反而可能和它的判断打架。

**串口报 `Partition 'u-boot-env' not found!` / `Failed to boot from SD(-19)`**
GPT 里缺 `u-boot-env` 条目。SPI U-Boot 读完 kernel FIT 后会按内置 DTB 的
`u-boot,mmc-env-partition` 查找它；条目内容可以全零，但条目不能删。
用本仓库的打包器重新生成镜像并整盘重写。

**启动日志停在 `clk: Disabling unused clocks`，随后串口无输出**
通常是 `uart0` 没有启用：8250 驱动不绑定，系统只剩 earlycon；`clk_disable_unused()`
会关闭无人认领的 UART0 时钟。本仓库的 DTS 已启用 `&uart0`
（`pinctrl-0 = <&uart0_pins>`、`status = "okay"`）。旧版本曾用 bootargs 里的
`clk_ignore_unused` 绕开这个问题，现在不需要它。

**启动 panic / Wi-Fi 下载 patch 后断链**
PCIe 节点必须是 5 个时钟（含 `pextp_clk`）；检查 `dmesg | grep -c SDES` 应为 0。

**overlay 只有 177 MB，SD 卡空间没用满**
镜像只写到 squashfs 末尾（默认约 54 MiB，`dynamic` 时更小），GPT 里的 rootfs 仍是 200 MiB（构建时不知道
卡容量）；首次启动应把 rootfs 扩到卡尾，并在整卡上新建 f2fs：

```sh
cat /sys/class/block/mmcblk0p3/size      # 整卡约 60506112 扇区；409600 = 还没扩
/usr/sbin/c2000-growfs -n -v             # 只看计划，不写盘
df -h /overlay                           # 扩容后应≈整卡（32 GB 卡约 28.8 GB）
```

- rootfs 已经是整卡大小、但 `/overlay` 还小：overlay 是**上一次启动**按当时的
  rootfs 建的 f2fs，fstools 不会自动扩已存在的 f2fs。`firstboot -y`（丢配置）或
  `sysupgrade -n` 重建即可；`sysupgrade` 保留配置时也会重建。
- rootfs 仍是 409600 扇区：看 `/usr/sbin/c2000-growfs -v` 的报错。常见原因是卡上
  不是本仓库的 GPT（没有 `rootfs` 分区名、或 `rootfs` 不是最后一个分区），
  或者用了 2026-12 之前的镜像（那时还没有这个钩子）——整盘重写一次。
- 扩容失败不影响启动：退化行为就是旧的 177 MB overlay。
- 刷小镜像后如果看到**上一套系统的配置/文件**：正常 `dd` 会连 GPT 前缀一起重写，
  钩子必然扩容并清掉旧 overlay；只有 rootfs 被手工扩过（`sgdisk`/`parted`）时才会
  跳过清理。`firstboot -y` 重建 overlay 即可（丢配置）。

**rootfs 挂不上 / 进不了系统**
squashfs 必须用 `-comp xz -b 262144 -no-xattrs -all-root` 生成。
本内核没开 `CONFIG_SQUASHFS_XATTR` 和 `CONFIG_XZ_DEC_ARM`。

## sysupgrade

**升级后重启，但版本没变**
卡里还是旧镜像：旧版 `platform.sh` 只把板名加进 FIT 名单，SD 上的 FIT 写入
失败，而 `do_stage2` 不检查返回值，仍然照常重启。先用读卡器整盘写一次带本
适配的镜像；之后 `sysupgrade -T` 返回 0 再真正升级。

**`Image check failed` / `Invalid image type`**
- 用错了包：SD 只接受 `...-sysupgrade.tar`；本仓库不再生成 NAND 的
  `.itb`，FIT 等非 tar 包会被 `platform_check_image` 判 74
  （`forceable=0`，`sysupgrade -F` 也不放行）；
- tar 缺 `CONTROL`/`kernel`/`root` 成员，或 root 不是 64 KiB 对齐
  （旧脚本/手工打的包），同样 74。

**`kernel (... bytes) does not fit in the kernel partition (...)`**
整盘镜像的 kernel 分区大小在首次写卡时就固定在 GPT 里，`sysupgrade` 不改 GPT。
如果当时用 `KERNEL_PARTITION_SIZE=dynamic` 做了极限裁剪，后续内核变大就可能装不下。
用默认 32M 或 `dynamic+8M` 等带余量的配置重新整盘写卡；只改升级包没有用。

**升级后配置丢失 / overlay 没接上**
rootfs 没按 `align64k(bytes_used)` 补齐，或者用了旧脚本打的包。重新
`make image`（会用同一份 rootfs 重新打整盘镜像和 tar）。升级后
`losetup -a` 里的 overlay 偏移应等于 `align64k(新 squashfs bytes_used)`。
`sysupgrade -n` 本来就会重置配置、格式化 overlay，这是预期行为。

**跨变体升级后网络/模组异常**
不同蜂窝栈的 UCI 默认项不兼容，升级时加 `-n` 重置配置。

**升级中断后进不去 SD 系统**
写 rootfs 之前会先清 kernel 分区，U-Boot 因此回退 SPI 启动。拔卡，用读卡器重写整盘镜像；
不要通过写 SPI/mtd 去“救”SD 系统。已安装的软件包不会保留（升级前
`sysupgrade -b` 备份配置、`opkg list-installed` 留档）。

---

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
`./scripts/build.sh --with-pwmfan`（或 `make PWM_FAN=1`）重新构建；之后不带
该参数的构建会把风扇补丁回滚。

**蜂窝没有拨号（`qmodem` 方案，默认）**
QModem 不会开机自动发 `AT^NDISDUP`，需要在 LuCI「调制解调器 → QModem」里扫描模组、
确认 AT 端口（`/dev/ttyUSB1` 一带）和数据接口（`eth1`），然后填 APN
（本项目测试卡是 `cmiot5g`）、PDP 类型 `IPv4/IPv6`，再启用拨号。
排查顺序：`logread -e qmodem`、`/etc/init.d/qmodem_init status`、
`ubus list | grep qmodem`，以及 `ip link show eth1` 看 NCM 网卡是否枚举。

**蜂窝没有拨号（`mt5700` 方案）**
先确认服务：`/etc/init.d/at-webserver status`、`ubus call service list '{"name":"at-webserver"}'`、
`logread -e at-webserver`。后端默认自动拨号（`autodial_enable=1`），并在拿不到
网口名时先建好承载接口；LuCI 在「移动网络 → 5G 模组管理」。
如果串口被别的进程占用（装过 QModem/5g-up），必须刷回只含 mt5700 的镜像——
四套方案互斥，不能在同一镜像里共存。

**蜂窝没有拨号（`simple` 方案，原 `--no-qmodem`）**
看 `/tmp/5g-up.log`：应能看到 `AT^NDISDUP=1,1` 的 `OK` 和
`carrier=1`。若 `/dev/ttyUSB1` 不存在，等模组枚举（脚本最多等 90 秒）。

**蜂窝没有拨号（`5gmodem` 方案）**
先看 `logread -e ModemManager` 与 `mmcli -L` 是否能列出模组；LuCI 页面里的
连接信息依赖 ModemManager/QMI/MBIM 协议包。`5gmodem` 方案镜像明显更大，
首次开机 ModemManager 枚举模组需要几秒。

**SIM 卡切不过去 / 切完没网**

先确认 DTS 是 `gpio-export` 而不是 `gpio-hog`：

```sh
ls -l /sys/class/gpio/cpe-sel0/value        # 必须存在
cat /sys/class/gpio/cpe-sel0/value          # 0=外置 SIM1，1=SIM2/eSIM 侧
```

再确认模组的 USIM 通道和卡状态。用当前方案自带的 AT 通道查询（先停掉正在
拨号的管理器，避免抢口）：

```sh
# qmodem 镜像
tom_modem -d /dev/ttyUSB1 -c 'AT^SCICHG?'
tom_modem -d /dev/ttyUSB1 -c 'AT+CPIN?'
# mt5700：LuCI「AT 终端」或 ubus call mt5700 at
# 5gmodem：页面里的 AT 终端
```

| 目标 | `cpe-sel0` | `AT^SCICHG` |
|---|---:|---|
| 外置 SIM1 | 0 | 1,0 |
| 外置 SIM2 | 1 | 0,1 |
| 内置 eSIM | 1 | 1,0 |

- 只写 GPIO 或只发 AT 都只能覆盖部分卡槽；外置 SIM1 必须同时把 GPIO 拉低。
- `AT^HVSST=1,0` 返回 `+CME ERROR: 787` 是这块 MT5700 固件的正常现象，不要
  据此判失败；目标槽空卡时 `AT^HVSST=1,1` 会返回 `+CME ERROR: 13`。以
  `AT+CPIN?` 是否为 `+CPIN: READY` 判断目标槽有没有卡。
- `5gmodem` 的切卡入口在「5G Modem → 网络」页：模组信息卡右上角、短信信封图标
  旁边，三个按钮「外置 SIM1 / 外置 SIM2 / 内置 eSIM」。按钮只在
  `simslot.sh status` 返回 ≥2 个槽位后出现；页面首次打开（或缓存超过 5 分钟）
  时先返回空槽并起后台 `refresh`，几秒后的下一次轮询才显示，属正常现象。
  若一直不出现，先手动执行
  `/usr/share/5gmodem/simslot.sh status for=<模组路径>` 与
  `... refresh for=<模组路径>` 看 JSON，再确认 `/usr/sbin/c2000-simsel` 可执行、
  模组 VID:PID 是 `3466:3301`。
- `5gmodem` 切卡每次约 10–15 秒（模组会 `CFUN` 复位），目标槽无卡时返回
  `{"result":"ok","warning":"target slot N has no SIM"}`，页面弹
  “已切换（未检测到 SIM）”警告，不会报失败。若报“切换失败”，先看
  `logread -e 5gmodem | grep simslot`：`port busy` 表示别的进程占着 AT 口，
  等它结束再切。
- 看切卡日志：`logread -e c2000-simsel`；`simple` 方案再看 `/tmp/5g-up.log`。
- `simple` 页面切卡走 `switch-start` + `switch-status`（后台执行 + 轮询）。不要改回同步
  `switch`：一次 AT 序列要 20–40 秒，会撞上 LuCI 的 20 秒 RPC 超时和 rpcd 的
  30 秒 exec 超时，页面报 `XHR request timed out`，切卡进程还可能被 rpcd 杀掉。
- `simple` 切卡前会先 `/etc/init.d/5g-up stop`：5g-up 的 AT reader 不参与
  `c2000-simsel` 的锁，不停掉会抢 `/dev/ttyUSB1` 的应答。切卡成功后再由页面
  `reconnect` 重启；硬失败（返回 1）时助手会在恢复旧卡槽后自动把 5g-up 拉起来；
  目标槽无卡（返回 3）不自动重拨，插卡后重新选一次该卡槽。`/etc/init.d/5g-up`
  现在用 `/var/run/5g-up.pid` 管实例，`stop` 发 TERM，脚本先关掉自己的 AT reader
  再退出。
- `c2000-simsel reconnect` 里的 `/etc/init.d/5g-up restart` 必须把 stdio 重定向到
  文件（`/dev/null` 或 `/tmp/5g-up-restart.log`）。5g-up 是后台常驻一阵的脚本，
  若继承 rpcd 的 exec 管道，ubus/LuCI 会一直等管道 EOF，最后报 30 秒/20 秒超时；
  重定向后 `reconnect` 立即返回。
- `simple` 切卡总是报 `another switch is already running`、但实际没有并发切换时，
  先确认 BusyBox 的 `flock` 是否支持 `-w`；本仓库的 `c2000-simsel` 已改为
  `flock -n` 轮询等待，避免 BusyBox 不认 `-w` 导致锁永远获取失败。
- 切换过程中模组会 `CFUN=0/1`，网络中断 20–40 秒是正常的。
- 四套方案互斥，不要在同一镜像里同时跑两个管理器；它们对 `/dev/ttyUSB1`
  的锁不统一，会互相抢口。
