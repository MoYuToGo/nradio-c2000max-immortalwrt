# HNAT / 硬件流表卸载记录

这台设备上到底有没有硬件 NAT 加速、为什么有/没有，结论如下。

## 1. 本适配（主线驱动）：没有厂商 HNAT，只有 mtk_ppe

| 项目 | 情况 |
|---|---|
| 厂商 `nf_hnat` / `mtkhnat` | **不存在**（无模块、无 `/sys/kernel/debug/hnat`） |
| 主线 PPE | 有，内建在 `mtk_soc_eth`（`mtk_ppe`、`mtk_flow_offload_*`、`mtk_eth_setup_tc`） |
| debugfs | `/sys/kernel/debug/ppe0`、`ppe1`（16384 条表项/块） |
| WED | 内核编译了 `CONFIG_NET_MEDIATEK_SOC_WED=y`，但 mt76 侧 `wed_enable=N`，未启用 |
| 默认开关 | `flow_offloading=1`、`flow_offloading_hw=0`（由 `overlay/base/etc/uci-defaults/98-c2000-firewall` 在首次启动时写入） |

也就是说，下发的镜像默认就**关掉**了硬件卸载：USB WAN 下它不会产出可用表项，
只会为每条流多建一条 PPE 记录。软件卸载保持开启，那才是真正生效的部分。

## 2. 实测：硬件卸载从未绑定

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

## 3. 根因：WAN 是 USB 网卡

```
eth0  mtk_soc_eth (mac@1)  → br-lan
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

## 4. 对照：厂商固件（mtkhnat）能工作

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

## 5. 建议

- 保留软件流卸载（默认已开），IPv4/IPv6 都覆盖，是唯一实际生效的加速。
- 硬件卸载默认已关闭（`overlay/base/etc/uci-defaults/98-c2000-firewall`），
  省掉每条流建 PPE 表项的开销。确实要用时再打开：

  ```sh
  uci set firewall.@defaults[0].flow_offloading_hw='1'
  uci commit firewall && /etc/init.d/firewall restart
  ```

- 想让 PPE 真正工作，只能让 WAN 变成 MTK 网口（例如把 2.5G 口配成 WAN / PPPoE）。
  蜂窝 USB WAN 的架构下无解。
- 想把 Wi-Fi 侧纳入卸载，需要 `mt7996e.wed_enable=1`，但那也只覆盖 WiFi↔eth0，
  对 WAN 无用。

## 6. 复现检查命令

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

以上结论都针对 **`WIFI=mt76`（主线驱动）**。MediaTek 私有栈（未来
`WIFI=mtk`）里的 `mtkhnat` 支持 `ext-devices`（`usb`/`wwan`/`rmnet`），
能在 USB WAN 上建立绑定条目（本文 §4 的对照固件就是这种），此时
`flow_offloading_hw` 的默认值和收益要重新实测，结论也应改成按变体分栏。
接入清单见 [`VARIANTS.md`](VARIANTS.md) §7。
