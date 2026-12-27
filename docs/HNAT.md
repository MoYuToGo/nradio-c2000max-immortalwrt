# HNAT / 硬件流表卸载记录

这台设备上到底有没有硬件 NAT 加速、为什么有/没有，结论按 Wi-Fi 变体分栏。

| | `WIFI=mt76`（默认） | `WIFI=mt76hnat` |
|---|---|---|
| 厂商 `mtkhnat` | 不在镜像里 | `kmod-mediatek_hnat`，`mtkhnat.ko` 自动加载 |
| 主线 PPE | 使用 `mtk_ppe` | 编译进内核但 HNAT 构建时禁用其 offload 初始化 |
| 卸载路径 | 只能 MTK MAC / DSA / WED 之间转发，USB WAN 永远绑不上 | 厂商 `mtk_hnat`，支持 ext-device（USB WAN） |
| USB WAN 的 WAN 侧 | 只能软件转发/软件流卸载 | 走 ext/PPD（CPU 快路径）+ `rxppd` 接收入口 |
| debugfs | `/sys/kernel/debug/ppe0`、`ppe1` | `/sys/kernel/debug/hnat/*` |
| 默认 `flow_offloading_hw` | 0 | 0（HNAT 用自己的 nf hook，不依赖 nft 硬件流表） |

---

## 1. 默认 `WIFI=mt76`：没有厂商 HNAT，只有 mtk_ppe

| 项目 | 情况 |
|---|---|
| 厂商 `nf_hnat` / `mtkhnat` | **不存在**（无模块、无 `/sys/kernel/debug/hnat`） |
| 主线 PPE | 有，内建在 `mtk_soc_eth`（`mtk_ppe`、`mtk_flow_offload_*`、`mtk_eth_setup_tc`） |
| debugfs | `/sys/kernel/debug/ppe0`、`ppe1`（16384 条表项/块） |
| WED | 内核编译了 `CONFIG_NET_MEDIATEK_SOC_WED=y`，但 mt76 侧 `wed_enable=N`，未启用 |
| 默认开关 | `flow_offloading=1`、`flow_offloading_hw=0`（由 `overlay/base/etc/uci-defaults/98-c2000-firewall` 在首次启动时写入） |

也就是说，默认镜像**关掉**了硬件卸载：USB WAN 下它不会产出可用表项，
只会为每条流多建一条 PPE 记录。软件卸载保持开启，那才是真正生效的部分。

### 1.1 实测：默认变体的硬件卸载从未绑定

下面是 `flow_offloading_hw=1`（打开）时 60 秒的采样结果（手机/平板在产生流量）：

```
20:28:23 bind0=0 bind1=0 all1=9  ct_off=42  ct_hw=5
20:28:28 bind0=0 bind1=0 all1=9  ct_off=84  ct_hw=8
...
20:29:19 bind0=0 bind1=0 all1=9  ct_off=83  ct_hw=6
```

- `ct_off` 40–100：软件流卸载**正常工作**（conntrack 带 `[OFFLOAD]`）
- `ppe*/bind` 恒为 0：PPE 表里没有一条"已绑定"表项
- `ppe1/entries` 里的条目全是 `UNB`，`packets=0`、`bytes=0`、NAT 改写地址为 0

### 1.2 根因：WAN 是 USB 网卡

```
eth0  mtk_soc_eth (gmac1)  → br-lan
eth1  cdc_ncm (USB)        → 由所选模组管理方案建接口（simple 方案是 wan）
```

驱动限制（`mtk_ppe_offload.c: mtk_flow_set_output_device()`）：

```c
if (dev == eth->netdev[0])      pse_port = PSE_GDM1_PORT;
else if (dev == eth->netdev[1]) pse_port = PSE_GDM2_PORT;
else if (dev == eth->netdev[2]) pse_port = PSE_GDM3_PORT;
else                            return -EOPNOTSUPP;   /* USB 网卡走到这里 */
```

主线 `mtk_ppe` 只能在 MTK 自己的 MAC / DSA / WED(WDMA) 之间转发。
蜂窝模组走 USB，硬件根本看不到这些包，因此永远绑不上。

---

## 2. `WIFI=mt76hnat`：厂商 HNAT + USB WAN 的 ext/PPD 路径

### 2.1 实现组成

| 内容 | 位置 |
|---|---|
| 变体包选择 | `configs/variants/wifi/mt76hnat.config`（mt76 包 + `kmod-mediatek_hnat` + `kmod-dummy`） |
| HNAT 内核补丁（12 条） | `srcoverlay/wifi/mt76hnat/target/linux/mediatek/patches-6.12/999-hnat-*.patch` |
| HNAT 驱动源码 | `srcoverlay/wifi/mt76hnat/.../files-6.12/.../mtk_hnat/`（11 个文件，约 1.65 万行） |
| 主线兼容头 | `.../files-6.12/.../mtk_eth_dbg.h`、`mtk_eth_reset.h`、`include/net/ra_nat.h` |
| KernelPackage | `patches/wifi/mt76hnat/0001-package-kernel-add-mtkhnat.patch` |
| 目标内核 config | `kconf/wifi/mt76hnat.config`（`CONFIG_MEDIATEK_NETSYS_V3=y`、conntrack zones） |
| 板级 DTS 节点 | `dts/mt7987a-nradio-c2000-max.dts` 的 `hnat@15100000` |
| rootfs 默认值 | `overlay/wifi/mt76hnat/etc/`（`rxppd` 的 UCI 声明、模块加载、bridge-netfilter sysctl `iptables/ip6tables=1`、无线配置） |
| rxppd 启动脚本 | `overlay/wifi/mt76hnat/etc/hotplug.d/iface/99-c2000-hnat`（netifd 在本版不创建 dummy 类型 UCI 设备，由该脚本在 LAN `ifup` 时创建并挂接） |

内核侧的关键点：

- `CONFIG_NET_MEDIATEK_HNAT=m` 时，`mtk_eth_soc.c` 的主线 PPE 初始化/起停被
  `#if !defined(CONFIG_NET_MEDIATEK_HNAT...)` 编译掉；HNAT 自己接管 PPE 表。
- `mtk_eth_soc.c` 在 RX 上给来自 GMAC 的 skb 写入 HNAT 私有描述符
  （`skb->head` 前 16 字节，magic `0x6789`），并支持把 PPE ping-pong 包
  重定向到 `g_rx_ppdev`（即 `rxppd`）。
- 发送路径上，带 `set_to_ppe()` magic（`0x78681415`）的 skb 的 QDMA
  forward-port 被改成 `PSE_PPE0_PORT`，让 PPD 包进入 PPE0 而不是从物理口发出。
- `mtk_eth_soc.h` 增加 `MTK_FE_INT_STATUS2`/`MTK_FE_INT_ENABLE2` 和
  `PPE0/1 FLOW_CHK` 中断位，供 HNAT 的 flow-check 中断使用。
- 主线 eth 的 RX 中断（MT7987 上是 `GIC_SPI 198`）在 `mtk_eth_soc.c` 里以
  `IRQF_SHARED` 申请，HNAT 才能共享同一条中断（HNAT 的 flow-check 中断
  请求是 `IRQF_SHARED`；不共享时请求会失败但 probe 不中止，硬件中断却已经
  使能，可能产生无人清理的中断）。
- WED 仍按主线 `def_bool` 编译（本变体没有打开 mt76 的 `wed_enable`）；
  HNAT 的 `whnat` 钩子在没有厂商 WED/Wi-Fi 驱动时是空转的。

### 2.2 USB WAN 怎么进入 HNAT

`ext-devices` 在主线内核里没有对应机制，所以这个变体额外移植了以下逻辑
（对照同基线的 OpenWrt 25.12 HNAT 适配改动）：

1. **ext 设备匹配**：DTS 的 `ext-devices-prefix = "wwan", "usb", "eth"` 匹配
   非 GMAC 网卡（`eth0` 是 GMAC，会按 `mediatek,eth-mac` 排除），把 USB NCM
   的 `eth1` 登记为 ext device。
2. **ext 入口打标**：`hnat_nf_hook.c` 的 IPv4/IPv6 pre-routing 及 bridge
   local-in 入口在 `IS_EXT(state->in)` 时给 skb 打上 HNAT magic tag；否则
   原实现只认 GMAC RX 上由网卡驱动打的 tag，USB 包会直接跳过。
   参考实现的 5111 补丁会给**所有** ext 入口 TCP/UDP 包打标并送入 PPD；
   这会把路由器自己发起的 WAN 连接（local-in/local-out，例如 dnsmasq 的
   上游查询）也送进 PPD，导致本机 DNS/TCP 在 HNAT 开启时不通。本变体在
   IPv4/IPv6 pre-routing 入口额外加了 `hnat_ext_is_forwarded()`：先在
   conntrack 表里按当前 5 元组查方向，只有“转发流且已绑定”才打标：
   - 包匹配 reply 方向：原始源地址不是本机本地地址（即 LAN 客户端发起），
     才认为是从 LAN 转发出去的流；
   - 包匹配 original 方向：conntrack 的 reply 目的地址不是本机本地地址
     （即存在 DNAT 到 LAN 客户端），才认为是入站转发流；
   - 无 conntrack 表项（首包）或本机 local-in/local-out：不打标，交给正常
     协议栈。这样既保留 LAN↔USB WAN 的 HNAT，又不破坏路由器自身网络。
   此外，即使方向判定为转发流，也只有当 conntrack 上已有 HNAT BIND 标志
   （`skb_to_hnat_info()` 提交 BIND 表项时设置私有 status bit 16）时，才把
   WAN 入口包送入 PPD。未绑定的 WAN→LAN 首包（典型是新 TCP 的 SYN-ACK）
   必须留在正常协议栈：PPD RX 的 ext→GE 首包会被当成 GE→ext 的返回包送回
   WAN，新连接就永远完成不了握手。让首包走协议栈后，连接先建立，LAN 侧
   ACK 达到绑定阈值，绑定表项建立，后续 WAN→LAN 包才交给 HNAT。
   注意 `rxppd` 到 LAN 的 PPD RX 帧是 bridged 的，HNAT 的 bridge local_out
   hook 在 `nf_bridge_info_exists()` 时把绑定交给 IPv4/IPv6 postrouting hook，
   因此 `net.bridge.bridge-nf-call-iptables=1`、`bridge-nf-call-ip6tables=1`
   必须打开（见 `overlay/wifi/mt76hnat/etc/sysctl.d/90-c2000-hnat.conf`）；
   否则 BIND 不会发生。
3. **rxppd 接收入口**：`rxppd` 是加入 `br-lan` 的 dummy netdev。网卡驱动把
   PPE ping-pong 包（sport 为 QDMA_TX/WDMA）交给 `g_rx_ppdev`，再经桥送到
   LAN/Wi-Fi 客户端。没有它，ext 路径的接收半边不工作。`rxppd` 的 UCI
   `config device ... type 'dummy'` 仍保留，但本版 netifd 不会据此创建
   dummy 设备，因此由上面的 hotplug 脚本在 LAN `ifup` 时 `ip link add` 并
   挂到 `br-lan`；网卡或 netifd 重启后脚本会再次确保它存在。
4. **PPD 发送旁路**：`do_hnat_ext_to_ge()` 不再直接 `dev_queue_xmit()` 到
   `eth0`，而是用 `hnat_ppd_xmit()` 跳过 qdisc/物理 carrier 检查，直接调用
   网卡的 `ndo_start_xmit`；配合上面的 FPORT 覆盖，让包进入 PPE0。
5. **bridge FDB 误判修正**：`hnat_bridge_flood_check()` 只对 L2 bridge 包做
   FDB 检查，避免 ext/PPD 的 L3 包被当成未知单播而绕过 HNAT。
6. **PPD/收发设备属性**：`mtketh-ppd = "eth0"`（ping-pong 发送设备，也就是
   唯一 GMAC）、`mtketh-rx-ppd = "rxppd"`、`mtketh-lan = "eth0"`。
   **`mtketh-wan` 故意写成不存在的 `"none"`**：该属性是给 GMAC WAN 口用的，
   如果把 USB 的 `eth1` 写进去，`IS_WAN(eth1)` 会为真，输出设备就会走进
   GMAC WAN 分支（`netdev_priv(eth1)` 不是 `struct mtk_mac`），而不是 IS_EXT
   分支。USB WAN 只由 `ext-devices-prefix` 识别为 ext device。同理
   `mtketh-lan2 = "none"`，避免将来 `eth2` 被误当成第二 LAN 口。

> 这不是"USB 包完全由硬件转发"：USB 侧的收/发仍由 CPU 参与，HNAT 让它走
> PPE 的 CPU 快路径，跳过 conntrack/NAT/路由/桥查找。与厂商固件的对照见 §3。
>
> 注：本变体没有移植 PPPoE、macvlan 的虚拟口 `ndo_flow_offload_check`，因为
> 当前 WAN 是 USB NCM（不是 PPPoE）。VLAN/bridge/DSA/tunnel 的虚拟口解析已带。

### 2.3 为什么默认变体镜像也带 `hnat@15100000` 节点

该节点只描述 SoC 的硬件，默认 `WIFI=mt76` 下没有任何驱动匹配
`mediatek,mtk-hnat_v5`，节点不会生效。这样同一个板级 DTS 可以被两个 Wi-Fi
变体共用，不必为每个变体复制一份板级 DTS。

---

## 3. 对照：厂商固件（mtkhnat）能工作

同硬件、同 USB WAN，某第三方固件（`mtkhnat` + `mtk_wed` + `mtk_warp`）的表现：

```
mediatek_soc_hnat 15100000.hnat: ext device prefix = usb / wwan / rmnet / eth2 / eth3
mediatek_soc_hnat 15100000.hnat: PPE0 entry number = 32768
```

```
ALL_PPE0=32768  BIND_PPE0=2…14   （动态变化）
bytes=780260|packets=661 |state=BIND|IPV4_HNAPT|...->192.168.1.132
bytes=517261|packets=2536|state=BIND|IPV4_HNAPT|...->192.168.1.134
```

厂商 HNAT 支持 **ext device**（USB/WWAN/rmnet/Wi-Fi），
所以即使 egress 是 USB 也能建立绑定条目，走的是"CPU 快路径"（跳过
conntrack/NAT/路由/桥查找），而不是纯硬件转发。主线没有这个机制。

---

## 4. 上机验证

### 4.1 刷机

```sh
make WIFI=mt76hnat
# 产物：out/nradio_c2000-max-SD_25.12-qmodem-mt76hnat.img
#       out/nradio_c2000-max-SD_25.12-qmodem-mt76hnat-sysupgrade.tar
./scripts/sysupgrade-router.sh out/nradio_c2000-max-SD_25.12-qmodem-mt76hnat-sysupgrade.tar
```

本变体与默认 `mt76` 同属 mt76 驱动栈，可保留 qmodem 配置升级；若从其它
Wi-Fi/蜂窝栈切换，按 [`README.md`](../README.md) 的要求用 `-n` 清配置。

### 4.2 检查驱动和表项

```sh
cat /etc/c2000-variant                     # label=qmodem-mt76hnat wifi=mt76hnat
lsmod | grep -E 'mtkhnat|nf_flow|nf_conntrack'
dmesg | grep -iE 'hnat|mtkhnat'
ls /sys/kernel/debug/hnat/
cat /sys/kernel/debug/hnat/hook_toggle     # enabled
cat /sys/kernel/debug/hnat/hnat_entry      # 看 Total State = BIND cnt
ip -d link show rxppd                       # dummy，master br-lan
sysctl net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables # 期望都是 1
echo "1 1" > /sys/kernel/debug/hnat/hnat_setting # 仅验证时：绑定阈值临时降为 1
```

期望的 `dmesg` 关键行类似：

```
mediatek_soc_hnat 15100000.hnat: wan = none
mediatek_soc_hnat 15100000.hnat: lan = eth0
mediatek_soc_hnat 15100000.hnat: ppd = eth0
mediatek_soc_hnat 15100000.hnat: rx-ppd = rxppd
mediatek_soc_hnat 15100000.hnat: gmac num = 3
mediatek_soc_hnat 15100000.hnat: ppe num = 2
mediatek_soc_hnat 15100000.hnat: ext devices prefix = wwan / usb / eth
```

`hnat_setting` 的 `type=1` 设置绑定阈值（0~65535），写 1 只改 `BIND_RATE`
字段、保留 `PBND_RD_PRD`；默认值是 30。验证结束可用 `echo "1 30" > ...`
写回，或重启恢复。

### 4.3 产生流量并看绑定

从 **LAN 侧的客户端**（宿主机/手机/平板）经路由器的 USB WAN 访问外网，持续
几十秒，然后回到路由器：

```sh
cat /sys/kernel/debug/hnat/hnat_entry | grep -E 'Total State = BIND|NAPT|NAT'
cat /sys/kernel/debug/hnat/all_entry | head
cat /sys/kernel/debug/hnat/external_interface
cat /sys/kernel/debug/hnat/whnat_interface
```

判定：

- `Total State = BIND cnt` 从 0 变成非 0；
- `hnat_entry` 的 NAPT/NAT 条目的 `sip/dip` 与本机 LAN 客户端/外网目标一致；
- `all_entry` 里绑定项的 packets/bytes 在增长（HNAT 自己的 MIB 统计）；
- 与默认 `mt76` 镜像相比，USB WAN 满载时 CPU 的 softirq 占用下降。

如果本机默认网络不经过目标路由器，不能拿本机默认路由的流量来验证。需要让
**LAN 侧客户端**（或经 LAN 侧 NAT 后的客户端）产生流量；也可以用临时 DNAT
把路由器 LAN IP 上一个空闲端口映射到公网 HTTP/TLS 服务器，再从客户端访问
这个端口，获得一条真实的 LAN→USB WAN 流（本次实测方式见 §4.4）。

新连接的 WAN→LAN 首包在流未绑定前会按设计交给正常协议栈，只有 LAN 侧
ACK/数据达到绑定阈值后才会出现 BIND 表项；因此短小流量看到 `BIND cnt=0`
不等于失败，持续下载/测速才容易观察到绑定。

> 具体一次实测的结果、CPU 数字和绑定样本记录在本节末尾（见 §4.4）。

### 4.4 本次实测记录（C2000-MAX，USB NCM WAN）

- 时间/环境：2026-12-27；镜像 `qmodem-mt76hnat`，内核 `6.12.122`，源码
  ref `8ad73ba`；USB NCM WAN 为 `eth1`，测试时 WAN IP 为 `10.233.3.172/8`。
  宿主机默认网络不经过目标路由器，因此不能用宿主机默认路由的流量充当
  LAN 客户端流量；本次临时用 DNAT 让宿主机到路由器 LAN IP 的连接经 LAN
  侧 NAT 后进入目标路由器，路由器看到的源地址是 `192.168.1.134`。
- 刷机：`./scripts/sysupgrade-router.sh out/nradio_c2000-max-SD_25.12-qmodem-mt76hnat-sysupgrade.tar`
  （保留配置）。启动后核对：`rxppd` 由 hotplug 自动创建并挂 `br-lan`；
  `hook_toggle=enabled`；`bridge-nf-call-iptables=1`、`ip6tables=1`。路由器
  自身 `wget` 到 `mirrors.aliyun.com` 的 254,968 字节 Release 文件成功，
  本机 DNS/TCP 没有被 HNAT 误送进 PPD。
- 修复前（只有 ext 入口、还没有 BIND 状态位时）：LAN 侧新 TCP 流的
  `conntrack` 停在 `SYN_SENT/UNREPLIED`，HNAT `BIND cnt=0`；关闭 HNAT hook
  后同一流可以建立。修复后未绑定的 WAN→LAN 首包留在正常协议栈，
  `debug_level=7` 时只看到
  `hnat: skb_to_hnat_info out=eth1 iface=0x1 reason=0xf entry=...`，
  没有未绑定流的 `PPD RX`/`ext2ge2` 回流。
- 绑定与文件传输实测：临时把路由器 LAN IP `192.168.1.1:8080` DNAT 到
  `112.15.7.204:80`（`mirrors.aliyun.com` 的一个解析地址），从 LAN 侧 NAT
  后的客户端下载 `http://mirrors.aliyun.com/ubuntu/dists/noble/Release`；
  为避免默认 30 pps 阈值下测试时间过短，临时
  `echo "1 1" > /sys/kernel/debug/hnat/hnat_setting` 把绑定阈值降为 1。
  结果：HTTP `200 OK`、`Content-Length: 254968`，脚本完整收到 255,300 字节
  （含 HTTP 头）。连接存续期间的 BIND 样本：

  ```
  bytes=5622|packets=92|...|ppe=1|index=32712|state=BIND|type=IPV4_HNAPT|prot=6|SIP=192.168.1.134(sp=3620)->DIP=192.168.1.1(dp=8080)=>NSIP=10.233.3.172(sp=3620)->NDIP=112.15.7.204(dp=80)|smac=9c:54:40:15:e9:ba->dmac=02:4c:44:ba:e9:15
  ```

  同一流稍后计数增长到 `bytes=9876|packets=161`。对应的绑定调试输出：
  `hnat: skb_to_hnat_info out=eth1 iface=0x1 reason=0xf entry=32712 ppe=1`
  （`reason=0xf` 即 `HIT_UNBIND_RATE_REACH`）。连接结束后表项
  `state=INVALID`、`BIND cnt` 回落，是表项生命周期，不是失败。测试后已删除
  临时 nft 表，并把 debug_level/阈值恢复为 0/30。
- 普通新连接：最终镜像上 LAN 客户端到公网的新 TCP 流已能看到双向
  `ASSURED` 连接（例如 `192.168.1.134:14228 -> 184.28.98.75:80`），不再停在
  `SYN_SENT`；短流在默认阈值 30 下不会绑定，持续下载/测速流量才会。
- 未做/限制：没有从真实 Wi-Fi 客户端测试（主线 mt76 没有厂商 WED/WiFi
  HNAT hook），也没有做 CPU softirq/吞吐对比。BIND 状态位未在 PPE 表项
  过期时清除（见 §5）。回退包仍是
  `out/nradio_c2000-max-SD_25.12-qmodem-sysupgrade.tar`。

---

## 5. 回退与限制

- 回退：刷回默认 `WIFI=mt76` 的 sysupgrade 包（`out/nradio_c2000-max-SD_25.12-qmodem-sysupgrade.tar`），
  `WIFI=mt76` 的 `srcoverlay` 文件会被下次构建删除，内核重新按默认配置编译。
- 已知限制：
  - 只移植了 USB WAN 所需的 ext/PPD 路径和 VLAN/bridge/DSA/tunnel 虚拟口解析；
    PPPoE、macvlan 的虚拟口 `ndo_flow_offload_check` 没带（当前 NCM WAN 不用）。
  - 厂商 BSP 的 `eth-93` SER 通知没有移植；`MTK_FE_RESET_NAT_DONE` 用兼容头
    的最小常量满足编译，FE 复位后 HNAT 的 warm-init 事件不会自动触发。
  - 厂商的 `mtkhnat_util`（QDMA 调度/HQOS、debugfs 配置工具、运行时改
    ppd/wan/lan 的脚本）没有打包；当前设备名由 DTS 固定。
  - WED 仍编译在主线内核里，`mt76` 默认 `wed_enable=N`；本变体不依赖 WED。
  - HNAT 的 skb tag 依赖 headroom（`skb->head` 前 16 字节），这是厂商 ABI
    的固有约束；`eth-91` 的 tag 写只在 `skb_headroom >= 16` 时执行。
  - 目前 HNAT BIND 后在 conntrack 上保留私有 status bit 16，没有在 PPE
    BIND 表项过期/删除时清除。如果 BIND 表项先于 conntrack 老化，下一次
    WAN→LAN 首包可能仍被送入 PPD 而在重建前丢一次；TCP 通常会重传并重新
    绑定。后续可在 FOE 删除路径按 tuple 找回 conntrack 并清掉该 bit。
  - ext HNAT 本身是“CPU 参与的硬件快路径”，不是完全硬件转发；路由器自身
    发起的 WAN 连接（local-in/local-out）按设计不走 HNAT，由
    `hnat_ext_is_forwarded()` 留在正常协议栈。当前 conntrack 查询使用默认
    zone 0；如果以后启用 conntrack zones，这些流会安全地回落到软件路径，
    但不会绑定 HNAT。
  - 参考实现的 ext HNAT 仍在演进（见其 issue #8），本变体只移植了当前
    NCM WAN 需要的 5101/5103/5104/5109/5110/5111/5112/5114/5116 等部分，
    并额外加了 conntrack 方向/BIND 状态位；PPPoE/macvlan 虚拟口和完整
    debugfs 运行时配置未带。

---

## 6. 复现检查命令（默认变体）

```sh
lsmod | grep -iE 'hnat|ppe'
ls /sys/kernel/debug/ppe0 /sys/kernel/debug/ppe1
cat /sys/kernel/debug/ppe0/bind | wc -l      # 期望：0（USB WAN）
cat /sys/kernel/debug/ppe1/entries | head
nft list ruleset | sed -n '/flowtable/,/}/p'
grep -c OFFLOAD /proc/net/nf_conntrack
```

---

## 7. 适用范围

- §1 的结论针对 **`WIFI=mt76`（默认主线驱动）**。
- §2–§4 针对 **`WIFI=mt76hnat`**（主线 mt76 + 厂商 HNAT）。
- 将来接入 `wifi/mtk` 私有 Wi-Fi 栈时，HNAT 这套 ext/PPD 代码可以复用，
  但 WED/Wi-Fi 的 `whnat` 钩子需要换成厂商栈。
