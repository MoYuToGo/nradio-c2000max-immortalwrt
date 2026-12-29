# 变体机制（配置切换架构）

这份文档说明本仓库怎么把「板级适配」和「可替换的软件栈」拆开，以及**新增一套
方案 / 接一个新的驱动栈**要动哪些文件。它取代了早期「一个 `--modem-manager=`
枚举 + 每个方案一段 `case`」的做法。

---

## 1. 三个正交的轴

一次构建由三个互相独立的轴拼出来，每个轴有若干**同名互斥**的变体：

| 轴 | 变量 | 现有变体 | 默认 | 变体目录 |
|---|---|---|---|---|
| 蜂窝管理栈 | `MODEM_MANAGER=` | `qmodem`、`mt5700`、`5gmodem`、`simple` | `qmodem` | `configs/variants/modem/` |
| Wi-Fi 驱动栈 | `WIFI=` | `mt76`、`mt76hnat`（mt76 + 厂商 HNAT） | `mt76` | `configs/variants/wifi/` |
| 硬件选装 | `PWM_FAN=1` | `pwmfan` | 关 | `configs/variants/hw/` |

`MODEM_MANAGER=` 与 `WIFI=` 是正交的：`4 × 3 = 12` 种组合不需要 12 份配置，也不需要
12 个 `case` 分支。选变体**只走变量**：Makefile 里没有 `make mt5700` 这类按变体
命名的目标，`MODEM=` 也不是 make 变量（传了会报错并提示改用 `MODEM_MANAGER=`）。
直接调 `scripts/build.sh` 时对应 `--modem=` / `--modem-manager=`。

```sh
make variants                                  # 列出当前可用的变体
make prepare MODEM_MANAGER=mt5700 WIFI=mt76    # 只解析 + 校验，不编译
make prepare WIFI=mt76hnat                     # 主线 mt76 + 厂商 HNAT
make WIFI=mtk                                  # wifi/mtk 还不存在 → 明确报错
```

**变体是否存在的判据是文件**：`configs/variants/<轴>/<id>.config` 存在，`<id>`
就是这个轴上的合法取值。所以 `make WIFI=mtk` 在接入之前会直接失败并列出可用值，
不会静默产出一个「以为是私有驱动、其实是默认配置」的镜像。

`ALL_KMODS=0|1` 不是第四个轴：它不改变体、不改镜像内容，只决定是否把所有能编的
kmod 都编出来并打包成签名 APK 源（默认关闭）。详见 [`CI.md`](CI.md) §3 和
[`MODIFICATIONS.md`](MODIFICATIONS.md) §1.7。

---

## 2. 一个变体可以贡献什么

全部可选，按需放文件即可：

| 文件 / 目录 | 作用 |
|---|---|
| `configs/variants/<轴>/<id>.config` | 追加到 `.config` 的包选择；同时也定义变体本身 |
| `configs/variants/<轴>/<id>.feed` | 三方源与构建钩子，指令见下 |
| `overlay/<轴>/<id>/` | rootfs 覆盖层，叠加在 `overlay/base/` 之上 |
| `patches/<轴>/<id>/*.patch` | 变体补丁，在板级补丁之后按文件名顺序应用 |
| `kconf/<轴>/<id>.config` | 目标内核 config（`filogic/config-6.12`）片段 |
| `srcoverlay/<轴>/<id>/` | 原样复制进 OpenWrt 源码树的**新文件**（例如内核补丁、`files-6.12/` 源码）；切换到别的变体时自动删除；目标路径已存在则报错，已有文件必须用 `patches/` 修改 |
| `dts/wifi-<id>.dtsi` | 仅 Wi-Fi 轴：`pcie@0,0` 下的驱动节点 |

`.feed` 里支持的指令：

```
src-git  <name> <url>^<sha>          常规 feed
src-link <name> <path>               本地 feed（离线）
src-pkg  <dir> <url>^<sha> [subdir]  单包/子树克隆到 package/<dir>
install  <pkg> [pkg...]              该 feed 只安装这些包（缺省 -a -p <name>）
toolchain <script>                   构建前执行，脚本 --print-env 的输出会被 eval
```

`src-pkg` 是给「上游把包 Makefile 放在仓库根目录、`scripts/feeds` 索引不了」
这类仓库用的（`luci-app-mt5700` 就是），也是将来回植 `package/mtk/**` 子树
要用的机制。

---

## 3. 一次构建做了什么

```
resolve   校验每个轴的 <id> 是否存在；算出镜像标签
feeds     feeds.conf = 固定 feed + 各轴 .feed；固定提交变化时重拉，丢掉上一套变体残留的 feed / 单包
patches   回滚上一轮（.board-state / .board-sourcefiles）→ 拷贝 dts/ → 板级补丁 → 各轴补丁 → 各轴 srcoverlay 新文件
overlay   files/ = overlay/base + 各轴 overlay；写入 /etc/c2000-variant
config    .config = configs/config + 自动生成的互斥符号 + 各轴 .config → defconfig
verify    正向：选中变体声明的包必须都在；负向：其它变体的包必须都不在（选中变体自己声明的包除外）
stamp     out/build-info.txt（stage / 标签 / 三个轴 / REF / .config 哈希）
build     需要时准备变体声明的工具链，然后 make，成功后 stamp stage=build
image     scripts/make-sd-image.sh 按标签命名并再次校验
```

几个关键点：

- **互斥符号是生成的**。`build.sh` 把同轴其它变体 `.config` 里的每个
  `CONFIG_*=y` 展开成 `# ... is not set`，所以新增变体不用记得去改别人的文件。
- **正向校验是硬性的**。符号名写错、包被依赖关系挤掉、内核包不存在，都会在
  `make prepare` 阶段报「missing」。这是为了防「构建成功但功能不在镜像里」。
- **变体可以复用驱动包**。`wifi/mt76hnat` 在 `mt76` 的包集合上增加 HNAT 包，
  负向校验会跳过「选中变体自己也声明了」的符号，因此不会把 mt76 的驱动包误判
  成串味。用来看串味的仍是未选中变体独有、但被意外选中的包。
- **补丁可回滚**。补丁是原地应用，但应用顺序记录在 `$SRC/.board-state`，下一次
  构建会逆序回滚。没有这一步，`--with-pwmfan`（或任何厂商驱动补丁）一旦应用
  就撤不回来——这正是旧实现里真实存在的 bug。
- **整文件可回滚**。`srcoverlay/` 只允许新增源码树路径，路径清单记在
  `$SRC/.board-sourcefiles`，下一轮构建（或 `make reset-src`）会删掉它们；已有的
  源码树文件仍然只能通过 `patches/` 修改，避免整文件覆盖。
- **镜像自带身份**。`/etc/c2000-variant` 记录 `label=`/`modem=`/`wifi=`/`hw=`/`ref=`，
  登录后 `cat /etc/c2000-variant` 就能确认刷的是哪套。

---

## 4. 镜像标签与校验

标签只写**非默认值**，所以历史名字不变：

| 选择 | 标签 / 镜像名 |
|---|---|
| `MODEM_MANAGER=qmodem`（默认） | `qmodem` → `...-qmodem.img` |
| `MODEM_MANAGER=mt5700` | `mt5700` → `...-mt5700.img` |
| `MODEM_MANAGER=qmodem PWM_FAN=1` | `qmodem-pwmfan` → `...-qmodem-pwmfan.img` |
| `MODEM_MANAGER=qmodem WIFI=mtk` | `qmodem-mtk` → `...-qmodem-mtk.img` |
| `MODEM_MANAGER=qmodem WIFI=mt76hnat` | `qmodem-mt76hnat` → `...-qmodem-mt76hnat.img` |

升级包 `...-sysupgrade.tar` 与镜像用同一个标签（`scripts/make-sysupgrade.sh`
也从 `out/build-info.txt` 读标签，或用 `LABEL=` 覆盖）。**跨变体升级必须
`sysupgrade -n`**：不同蜂窝栈/驱动栈的 UCI 默认项不兼容，保留配置容易起不来。

GitHub Actions 构建四个 modem 变体（`WIFI=mt76`、无风扇）加一个
`qmodem` + `WIFI=mt76hnat` 组合，每个变体 2 个镜像包 + 3 个 kmods 资产（源、
签名、公钥），共 25 个资产；每个变体用自己的临时密钥签名。镜像标签与本地
构建一致；矩阵、权限和排错见 [`CI.md`](CI.md)。

`scripts/make-sd-image.sh` 不会凭 `MODEM_MANAGER=` 参数给镜像命名，而是读
`out/build-info.txt`：

- `stage != build`（只跑过 `make prepare`，`build_dir` 里还是上一套的 rootfs）→ 拒绝；
- 命令行给的 `MODEM_MANAGER=`/`WIFI=` 与记录不符 → 拒绝；
- 源码树 `.config` 的哈希与记录不符（换过变体或跑过 menuconfig）→ 拒绝；
- 以上都可以用 `FORCE=1` 越过。

`make sysupgrade` 复用同一套校验逻辑（只读 `out/`，不重新编译）。

---

## 5. 补丁状态、回滚与 reset

| 位置 | 内容 | 什么时候用 |
|---|---|---|
| `$SRC/.board-state` | 已应用补丁的绝对路径，按应用顺序 | 每次构建开头回滚 |
| `$SRC/.board-sourcefiles` | `srcoverlay/` 复制进来的新文件（相对路径） | 每次构建开头删除；`make reset-src` 也会删除 |
| `$SRC/.c2000-pristine/` | 补丁**首次**应用前的原始文件 | `make reset-src` 离线恢复 |
| `make reset-src` | 用上面两者把源码树恢复到 `REF` | 换过旧版补丁、补丁 apply 失败时 |

`reset-src.sh` 的恢复顺序：`.c2000-pristine` → `git checkout`（有 `.git` 时）→
从 `raw.githubusercontent` 下载（有网络时）。因此**没有 `.git` 的 tarball 树**
在用本版本构建过一次之后也能离线复位。

---

## 6. 新增一个变体（以蜂窝栈为例）

1. `configs/variants/modem/<id>.config`：写这个方案要的包（`CONFIG_PACKAGE_*=y`）。
   不需要写别的方案的 `is not set`——那是自动生成的；
2. `configs/variants/modem/<id>.feed`：写三方源。feed 用 `src-git`，
   单包仓库用 `src-pkg`，需要构建钩子用 `toolchain`；
3. 需要 rootfs 默认值时加 `overlay/modem/<id>/`；
4. 需要改源码树时加 `patches/modem/<id>/*.patch`；补丁路径按源码位置写：
   `src-git` feed 用 `feeds/<feed名>/...`，`src-pkg` 单包用 `package/<id>/...`
   （例如 `patches/modem/qmodem` 改 `feeds/qmodem/...`，`patches/modem/mt5700`
   改 `package/luci-app-mt5700/...`）；
5. 需要往源码树放**新文件**（例如目标内核的补丁、`files-6.12/` 驱动源码）时
   用 `srcoverlay/<轴>/<id>/<源码树相对路径>`；它不允许覆盖已有文件；
6. `make variants` 确认它出现，`make prepare MODEM_MANAGER=<id>` 跑一遍校验。

选择变体就是用变量：`make MODEM_MANAGER=<id>`，不需要改 Makefile。

---

## 7. 接入 MediaTek 私有 Wi-Fi 驱动（`wifi/mtk`）

这一节是**待实施清单**，不是已完成的功能。按现在的结构，接入 = 加一组文件，
不改 `build.sh`：

| 步骤 | 新增 / 修改 | 说明 |
|---|---|---|
| 1 | `configs/variants/wifi/mtk.config` | 选 `kmod-mt_wifi7`、`kmod-mt_hwifi`、`kmod-mt7993`、`kmod-warp`、`kmod-mediatek_hnat`、`wifi-profile`、`mtwifi-cfg-ucode` 等；**不选** `kmod-mt7996e`/`kmod-mt7990-firmware`（同轴兄弟会被自动关掉） |
| 2 | `configs/variants/wifi/mtk.feed` | `src-pkg` 拉 `package/mtk/**` 子树（固定 commit），或用 `src-link` 指向本地回植树 |
| 3 | `dts/wifi-mtk.dtsi` | 私有驱动按 PCI ID 匹配，`pcie@0,0` 下**不需要** `mt7990@0,0` 子节点，这个片段可以只留注释（复位属性在板级 DTS 的公共部分） |
| 4 | `overlay/wifi/mtk/` | `/etc/wireless/l1profile.dat`、`/etc/modules.d/66-mt7993`（`option_type=5`）、`e2p` 生成脚本；**不要**带 mac80211 的 `/etc/config/wireless` |
| 5 | `patches/wifi/mtk/*.patch` | 内核侧补丁系列（HNAT/PPE/WED/mtk_eth_soc）与 `DEVICE_DTS_DIR` 之类的小改 |
| 6 | `kconf/wifi/mtk.config` | 关主线 WED（`# CONFIG_NET_MEDIATEK_SOC_WED is not set`）：两套 WED 不能共存 |
| 7 | 固件 blob | 建议 `blobs/*.sha256` + 构建前校验，不把厂商二进制直接提交进 git |

已知的坑（都不要等到接的时候才发现）：

- **`wpad-openssl` 是 target 级默认值**（`target/linux/mediatek/filogic/target.mk`
  的 `DEFAULT_PACKAGES`），不是本仓库 `.config` 决定的。私有栈不需要 wpad，
  真要干净就必须把 target.mk 也打进 `patches/wifi/mtk/`。
- **内核 config 不在 `.config` 里**。`CONFIG_NET_MEDIATEK_SOC_WED` 住在
  `target/linux/mediatek/filogic/config-6.12`，只能改文件——这就是
  `kconf/<轴>/<id>.config` 存在的原因。
- **6.12 是天花板**。私有驱动最后公开版本只到 6.12，`REF` 一旦前进就 apply 失败。
  接入时建议把 `REF` 也写进变体约束（目前靠 `reset-src` 的报错暴露）。
- **overlay 要分层**。现有 `overlay/base/` 里已经没有 Wi-Fi 文件，`wireless`
  在 `overlay/wifi/mt76/`，私有栈换成自己的目录即可，互不污染。
- **HNAT 已经通过 `wifi/mt76hnat` 接入**。默认 `wifi/mt76` 的结论（USB WAN 下
  主线 PPE 绑不上、`flow_offloading_hw=0`）不变；`wifi/mt76hnat` 改用厂商
  `mtk_hnat`，靠 `ext-devices-prefix` + PPD/rxppd 路径支持 USB WAN，详见
  [`HNAT.md`](HNAT.md) 的双栏结论。

---

## 8. 验证接入是否成功

```sh
make prepare WIFI=mtk                  # 正向/负向校验都过
make WIFI=mtk                          # 真正编译（首次会很久）
make image                             # 标签应为 ...-qmodem-mtk.img

# 换 Wi-Fi 片段不影响板级部分时，DTB 应当只在 pcie 子节点上不同：
#   换变体前 cp out/sd.dtb /tmp/before.dtb，构建后 dtc -I dtb -O dts 对比

# 上机后
cat /etc/c2000-variant
lsmod | grep -E 'mt_wifi|mtk_wlan|mt7993|warp|hnat'
```

---

## 9. `wifi/mt76hnat`：主线 mt76 + 厂商 HNAT

这是一个完整的 Wi-Fi 轴变体，不是把 HNAT 塞进 `wifi/mt76`：

| 贡献 | 位置 |
|---|---|
| 包选择（mt76 包 + `kmod-mediatek_hnat` + `kmod-dummy`） | `configs/variants/wifi/mt76hnat.config` |
| Wi-Fi 节点（与 `wifi/mt76` 相同） | `dts/wifi-mt76hnat.dtsi` |
| wireless 配置与 BSSID 脚本（从 `wifi/mt76` 复制） | `overlay/wifi/mt76hnat/` |
| HNAT 内核补丁、兼容头、`mtk_hnat/` 源码 | `srcoverlay/wifi/mt76hnat/target/linux/mediatek/` |
| KernelPackage 定义 | `patches/wifi/mt76hnat/0001-package-kernel-add-mtkhnat.patch` |
| 内核 config 片段（NETSYS v3、conntrack zones） | `kconf/wifi/mt76hnat.config` |
| `rxppd` 的 UCI 声明、模块加载、bridge-netfilter sysctl（`iptables/ip6tables=1`） | `overlay/wifi/mt76hnat/etc/` |
| `rxppd` 的启动创建与挂桥 | `overlay/wifi/mt76hnat/etc/hotplug.d/iface/99-c2000-hnat` |

`wifi/mt76hnat` 把 `wifi/mt76` 的包集合**全部再声明一遍**，因为选中
`wifi/mt76hnat` 时 `overlay/wifi/mt76/` 和 `dts/wifi-mt76.dtsi` 不会叠加。负向
校验已改为允许这种「选中变体自己声明的包」重叠；未选中变体独有的包仍会被拒绝。

该变体的 `overlay/wifi/mt76hnat/etc/uci-defaults/99-c2000-zz-hnat` 默认关闭
nft 软件流分载（`flow_offloading=0`、`flow_offloading_hw=0`），让厂商 HNAT
成为 LAN→USB WAN 的数据面；默认 `WIFI=mt76` 变体仍保留软件流分载。反向 PPE
表项绑定和实测见 [`HNAT.md`](HNAT.md)。
