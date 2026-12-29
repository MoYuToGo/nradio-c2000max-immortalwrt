# GitHub Actions：自动构建与发布

`.github/workflows/build-release.yml` 在 GitHub 的 Ubuntu 24.04 runner 上构建
**五个变体**：四个 modem 变体（`WIFI=mt76`）加 `qmodem` + `WIFI=mt76hnat`
组合。每个变体都开启 `ALL_KMODS=1`，产出 5 个文件：

| 变体 | 整盘镜像（约 54 MiB） | 系统内升级 | 全量 kmods 源 | 分离签名 | kmods 公钥 |
|---|---|---|---|---|---|
| `qmodem`（默认） | `...-qmodem.img` | `...-qmodem-sysupgrade.tar` | `nradio_c2000-max-kmods_25.12-qmodem-<kver>.tar.gz` | `...tar.gz.sig` | `...-qmodem-public-key.pem` |
| `mt5700` | `...-mt5700.img` | `...-mt5700-sysupgrade.tar` | `...-kmods_25.12-mt5700-<kver>.tar.gz` | `...tar.gz.sig` | `...-mt5700-public-key.pem` |
| `5gmodem` | `...-5gmodem.img` | `...-5gmodem-sysupgrade.tar` | `...-kmods_25.12-5gmodem-<kver>.tar.gz` | `...tar.gz.sig` | `...-5gmodem-public-key.pem` |
| `simple` | `...-simple.img` | `...-simple-sysupgrade.tar` | `...-kmods_25.12-simple-<kver>.tar.gz` | `...tar.gz.sig` | `...-simple-public-key.pem` |
| `qmodem` + `mt76hnat` | `...-qmodem-mt76hnat.img` | `...-qmodem-mt76hnat-sysupgrade.tar` | `...-kmods_25.12-qmodem-mt76hnat-<kver>.tar.gz` | `...tar.gz.sig` | `...-qmodem-mt76hnat-public-key.pem` |

共 **25 个资产**。四个 modem 变体固定 `WIFI=mt76`，另有一个 `qmodem` +
`mt76hnat` 组合；全部 `PWM_FAN=0`。镜像名里的 `25.12` 是本次基线版本，标签
规则与本地构建完全一致（见 [`VARIANTS.md`](VARIANTS.md) §4）。`<kver>` 是
内核标识，形如 `6.12.122-1-<vermagic>`。

---

## 1. 触发方式

| 触发 | 行为 |
|---|---|
| push 一个 `v*` 标签 | 构建 5 个变体，全部成功后发布该标签的 release |
| Actions → **Run workflow** | 构建 5 个变体；`publish` 默认勾选，取消则留作 draft |

同一时间只跑一条发布流水线：新的 tag push / 手动运行会排队（不取消正在跑的
构建），避免两个任务同时往同一条 draft 上传资产。

手动运行时可以填 release 标签；留空会自动生成
`v25.12-<UTC 日期>-r<run number>`。标签只允许字母、数字和 `. _ + / -`，
且不能以 `-` 开头。

**标签必须指向本次构建的提交。** 手动运行时如果填的标签已经存在且指向别的提交，
工作流会在 prepare 阶段直接失败，避免把新镜像挂到旧 tag 上。要重发同一个标签，
先删掉旧 release 和标签，或者换一个新标签。

```sh
# 推荐：在要发布的提交上打标签
git tag v25.12.0
git push origin v25.12.0        # 触发构建并发布
```

> 用 `GITHUB_TOKEN` 推送标签不会触发新的 workflow（GitHub 的防递归规则），
> 用人的凭据或 PAT 推送才会。

---

## 2. 构建任务

矩阵在 workflow 里写死为：

```yaml
matrix:
  include:
    - { modem: qmodem,  wifi: mt76,     label: qmodem }
    - { modem: mt5700,  wifi: mt76,     label: mt5700 }
    - { modem: 5gmodem, wifi: mt76,     label: 5gmodem }
    - { modem: simple,  wifi: mt76,     label: simple }
    - { modem: qmodem,  wifi: mt76hnat, label: qmodem-mt76hnat }
```

每个任务执行的就是本地同一条命令：

```sh
make JOBS=4 MODEM_MANAGER=<modem> WIFI=<wifi> PWM_FAN=0 \
  ALL_KMODS=1 SIGN_KEY="$RUNNER_TEMP/apk-signing/private-key.pem"
```

`label` 是 `build.sh` 算出的镜像标签（只写非默认值），用于产物名、构建日志和
日志 artifact 名；同一 modem 的两个任务因此不会冲突。

`scripts/build.sh` 负责解析变体、回滚/应用补丁、装 feed、编译、打 SD 镜像、
sysupgrade 包和签名 kmods 源；workflow 不重复实现这些逻辑。

| 任务 | 说明 |
|---|---|
| `prepare` | 解析标签、建 draft release、生成 notes；校验标签提交 |
| `build`（×5） | 生成该变体自己的临时密钥并 `add-mask`；装依赖、必要时装 Rust target、`make`（`ALL_KMODS=1`）、删除私钥、校验 5 个产物、上传到 draft |
| `publish` | 下载 25 个资产、逐个验证 kmods 签名、生成合并的 `SHA256SUMS`、按需把 draft 转为正式 release |

### 为什么直接传到 draft release，而不是用 artifact？

5 套镜像约 0.5 GB，再加 5 套 kmods 源，远超 GitHub Free 私有仓库 500 MB 的
Actions artifact 配额；重跑一次就可能超出。构建任务直接把固件资产传到 release，
`publish` 再从 draft 下载并算校验和；release 资产不占用 Actions artifact 配额。
只有构建日志走 artifact，体积很小。

---

## 3. 全量 kmod 与每个变体独立的临时签名密钥

### 全量 kmod

五个任务都打开 `ALL_KMODS=1`：在 `.config` 里打开 `CONFIG_ALL_KMODS`，让所有
能在当前内核配置下编译的 kmod 都编出来（默认 `=m`，**不会**进镜像）。

`configs/config` 是一份完整配置，默认把大多数 kmod 显式写成
`# CONFIG_PACKAGE_kmod-... is not set`；显式 `n` 会压过 `ALL_KMODS` 的默认
`m`。所以 `build.sh` 在打开 `ALL_KMODS` 时会先删掉这些负行，否则只能编到默认
的 238 个 kmod，而不是约 1000 个。

每个变体的 kmods 集合基本相同（内核相同，modem 变体只增加用户态包），但**签名
密钥不同**，因此每个变体各发布一套 kmods 源。

### 每个变体一把新密钥

`build` 任务在编译前生成自己的 EC 密钥：

1. `openssl ecparam -name prime256v1` 生成私钥，`openssl pkey -pubout` 导出公钥；
2. 立即对私钥的 base64 整体和每一行 PEM 执行 `::add-mask::`，防止任何后续
   输出把密钥打进日志；
3. 通过 `SIGN_KEY=` 交给 `scripts/build.sh`：镜像的 APK 包索引和该变体的
   kmods 源都用它签名；公钥写进镜像的 `/etc/apk/keys/public-key.pem`；
4. 构建步骤返回后（此时镜像索引和 kmods 源都已签完），**立即删除** runner
   上的私钥和源码树里的副本；
5. `Check` 步骤从 `out/rootfs.squashfs` 读回公钥，与本次构建的指纹比对，并
   验证 kmods tar 的分离签名；确认无误后才上传。

因此：

- **不需要**在 GitHub 配置签名密钥 secret；
- 没有跨 job 传递密钥：每个变体完全独立；
- 私钥只存在于该 build job 的 runner 临时目录和源码树中，签名后立即删除；
- 公钥随镜像、kmods tar 和 release 发布。

> 因为每个变体的密钥不同，**kmods 包必须和镜像使用同一个 `<label>`、来自
> 同一条 release**。`qmodem` 的 kmods 源不会被 `mt5700` 镜像信任；换到新
> release 后旧 kmods 源也不会被新镜像信任。如果确实要混用，把目标 kmods 包里
> 的 `public-key.pem` 复制到 `/etc/apk/keys/` 再 `apk update`。

本地构建不生成临时密钥：不传 `SIGN_KEY` 时继续使用源码树里已有的
`private-key.pem` / `public-key.pem`（没有就由 OpenWrt 自动生成），方便本机
反复构建。

---

## 4. 权限与仓库设置

workflow 顶层只申请 `contents: read`；`prepare` / `build` / `publish` 申请
`contents: write`。不需要 PAT，也不需要签名密钥 secret，也不需要
`actions: write`（没有要删除的 artifact）。

如果仓库/组织把默认 token 权限设成了只读，请确认
**Settings → Actions → General → Workflow permissions** 允许 workflow 申请
写权限（至少不要用组织策略把 `contents: write` 完全禁掉）。release 需要：

- 创建/编辑 release；
- 上传/覆盖 release 资产；
- 读取 draft release 的资产。

---

## 5. 资源与时间

GitHub 标准 runner 是 4 vCPU / 16 GB / 约 75 GB 磁盘。workflow 在构建前删除
Android SDK、.NET、CodeQL、GHC、Swift、Boost 等预装工具链，要求清理后至少
**36 GiB** 空闲；每个变体的全量 kmod（约 1000 个包）比只编镜像多占约 5–8 GB。
磁盘不足会在 `Free disk space` 步骤直接报错，不会编到一半才失败。

- **五个任务都要编全量 kmod**，单个变体首次构建约 2–4 小时；`5gmodem`
  （ModemManager/glib/QMI/MBIM）和 `mt5700`（Rust 后端）更慢。
- job 超时设为 **360 分钟**（GitHub 单 job 硬上限 6 小时）。如果 `5gmodem`
  接近超时，优先换更大的 runner，而不是关掉 `ALL_KMODS`。
- 五个构建并行，总墙钟时间取决于最慢的任务。
- 公开仓库的 Actions 分钟数和 artifact 存储免费；私有仓库按 Free 额度
  （2000 分钟/月）计算，一次 release 约消耗 5 × 2–4 小时，发布前留意额度。
- 单个 release 资产上限 2 GiB；镜像约 54 MiB，单套 kmods 源可能 100–300 MB，
  远低于上限。

如果使用更大的 runner，可以设置仓库变量 `C2000_BUILD_JOBS`（例如 `8`），
`make` 会用它作为并行度，不必改 workflow。

---

## 6. 下载、校验与安装 kmods

```sh
gh release download v25.12.0 --pattern 'nradio_c2000-max-*'
gh release download v25.12.0 --pattern 'SHA256SUMS'
sha256sum -c SHA256SUMS

# 写卡
sudo dd if=nradio_c2000-max-SD_25.12-qmodem.img of=/dev/sdX bs=4M conv=fsync status=progress
sync
```

镜像约 54 MiB（只写到 squashfs 末尾）；卡比镜像大时**不用**手工 `sgdisk -e`
或扩分区。首次启动 `c2000-growfs` 会把 rootfs 扩到卡尾、清掉 overlay 位置的旧数据，
libfstools 随即在整张卡上建 f2fs overlay（见 `TROUBLESHOOTING.md` 的
「overlay 只有 177 MB」）。

- **首次**必须写完整 `.img`；`sysupgrade.tar` 只能用于已经在跑本适配的卡。
- 跨蜂窝栈升级必须 `sysupgrade -n`，否则旧的 UCI 默认项可能让新系统起不来。
- 只写 SD 卡，**任何情况下都不要写 SPI NOR**。

### kmods 源

以 `qmodem` 为例；`mt5700` / `5gmodem` / `simple` 把文件名里的 `qmodem` 换成
对应标签：

```sh
tar xzf nradio_c2000-max-kmods_25.12-qmodem-<kver>.tar.gz

# 路由器上：把解出来的目录放到 /www/kmods，或用任意 HTTP 服务器提供
echo "http://<host>/nradio_c2000-max-kmods_25.12-qmodem-<kver>/packages.adb" \
  >> /etc/apk/repositories.d/customfeeds.list
apk update
apk add kmod-<name>
```

镜像已经信任本次构建的公钥，所以 `apk update` 会直接验证 `packages.adb` 的
签名；每个 `.apk` 也单独签过名，可以逐个检查：

```sh
apk verify --keys-dir /etc/apk/keys <file>.apk
apk adbdump --keys-dir /etc/apk/keys packages.adb   # 不应出现 UNTRUSTED
```

校验 tar 包和公钥：

```sh
openssl dgst -sha256 -verify nradio_c2000-max-kmods_25.12-qmodem-public-key.pem \
  -signature nradio_c2000-max-kmods_25.12-qmodem-<kver>.tar.gz.sig \
  nradio_c2000-max-kmods_25.12-qmodem-<kver>.tar.gz

# 应与镜像内的公钥一致
openssl pkey -pubin -in /etc/apk/keys/public-key.pem -outform DER | sha256sum
```

镜像只写到 squashfs 末尾（overlay 起点），所以不再区分 `bootonly`：写卡后
首次启动会自动扩容。旧版本发布里的 `...-bootonly.img` 仍能启动，但里面没有
扩容钩子，要扩容请用新镜像。

---

## 7. 扩展矩阵

当前矩阵已经用 `matrix.include` 列出每个组合（四个 modem 变体 +
`qmodem` + `mt76hnat`）。再增加 Wi-Fi 或风扇变体时：

1. 在 `matrix.include` 里加一项，写清楚 `modem`、`wifi` 和唯一的 `label`
   （与 `scripts/build.sh` 算出的标签一致）；
2. `scripts/build.sh` 已经支持这些轴，镜像标签会自动带上非默认值；
3. 更新 release notes 的资产表；
4. 注意 release 资产名必须全局唯一，否则 `gh release upload` 会互相覆盖；
5. 新变体默认也会 `ALL_KMODS=1` 并生成自己的密钥；如果它的 kmods 与别的
   变体冲突，需要单独处理。

增加 modem 变体只需要：

1. 按 [`VARIANTS.md`](VARIANTS.md) §6 加 `configs/variants/modem/<id>.*` 等文件；
2. 把 `<id>` 加进 workflow 的 `matrix.include`（同时写好 `modem`/`wifi`/`label`）
   和 release notes 表格；
3. 本地先跑 `make prepare MODEM_MANAGER=<id>` 确认变体校验通过。

---

## 8. 排错

| 现象 | 处理 |
|---|---|
| `Free disk space` 报不足 36 GiB | runner 镜像变大或清理列表失效；补充删除项或换更大 runner |
| `no kmods feed was produced for <variant>` | 该任务的 `ALL_KMODS=1` 或 `make-kmods.sh` 失败；看 `build-<variant>.log` |
| `missing detached signature` | `make-kmods.sh` 没走到签名步骤；看构建日志 |
| `the image trusts a different APK key than this build` | 镜像里的公钥和本次构建不一致；检查 `base-files` 是否用了旧密钥重建 |
| `openssl dgst -verify` 失败 | 公钥和签名不是同一次构建；不要混用不同变体/release 的资产 |
| `expected 25 firmware assets` | 旧 draft 里有上一版矩阵的残留资产；删掉多余资产或整条 draft 后重跑 |
| kmods 在路由器上 `UNTRUSTED` | kmods 包和镜像的 `<label>`/release 不匹配；换用同一变体的包，或把包里的 `public-key.pem` 放进 `/etc/apk/keys/` |
| `mt5700` 在 `Install Rust target` 失败 | 检查 `aarch64-unknown-linux-musl` 是否装到；脚本有 rsproxy 回退 |
| 标签提交不匹配 | 删掉旧 tag/release，或换新标签；不要强行把新镜像挂到旧标签 |
| 构建失败后留下 draft | 修复后 **Re-run all jobs**；prepare 会复用该 draft 并覆盖同名资产 |
| 重跑时无法覆盖已发布资产 | 仓库启用了 release immutability；已发布 release 的资产不可改，换新标签重发 |
| `5gmodem` 接近 360 分钟超时 | 用更大的 runner，或把它拆成单独 workflow / 降低并行度 |

`publish` 任务即使 `publish=false` 也会运行：它会下载 25 个资产、逐个验证
kmods 签名、生成 `SHA256SUMS` 并上传，只是最后不把 draft 转正。所以手动构建
留下的 draft 也是完整的。

---

## 9. 本地先验证

推送标签之前，至少跑一遍与 CI 相同的变体解析和全量 kmod 配置：

```sh
make prepare MODEM_MANAGER=qmodem
make prepare MODEM_MANAGER=mt5700
make prepare MODEM_MANAGER=5gmodem
make prepare MODEM_MANAGER=simple
make prepare MODEM_MANAGER=qmodem WIFI=mt76hnat
make prepare ALL_KMODS=1 MODEM_MANAGER=qmodem   # 确认 CONFIG_ALL_KMODS 生效
```

`make prepare` 只解析/校验变体，不编译，几秒钟即可；它能提前发现变体文件、
feed、互斥符号的问题，避免 CI 跑到编译阶段才报错。

完整验证一次签名 kmods 源（会真正编译全量 kmod，耗时较长）：

```sh
make ALL_KMODS=1 MODEM_MANAGER=qmodem
# 使用源码树里已有的密钥；也可以显式指定
make ALL_KMODS=1 MODEM_MANAGER=qmodem SIGN_KEY=/path/to/private-key.pem

# 检查产物（文件名带变体标签）
ls -lh out/*kmods*
tar tzf out/nradio_c2000-max-kmods_25.12-qmodem-*.tar.gz | head
openssl dgst -sha256 -verify out/apk-signing-public-key.pem \
  -signature out/nradio_c2000-max-kmods_25.12-qmodem-*.tar.gz.sig \
  out/nradio_c2000-max-kmods_25.12-qmodem-*.tar.gz
```

本地构建不会丢弃源码树里的密钥；CI 才会在构建后立即删除私钥。
