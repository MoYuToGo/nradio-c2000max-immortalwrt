# GitHub Actions：自动构建与发布

`.github/workflows/build-release.yml` 在 GitHub 的 Ubuntu 24.04 runner 上构建
**四个 modem 变体**，每个变体产出 2 个包，全部挂到同一条 release：

| 变体 | 整盘镜像（约 63.5 MiB） | 系统内升级 |
|---|---|---|
| `qmodem`（默认） | `...-qmodem.img` | `...-qmodem-sysupgrade.tar` |
| `mt5700` | `...-mt5700.img` | `...-mt5700-sysupgrade.tar` |
| `5gmodem` | `...-5gmodem.img` | `...-5gmodem-sysupgrade.tar` |
| `simple` | `...-simple.img` | `...-simple-sysupgrade.tar` |

第一版固定 `WIFI=mt76`、`PWM_FAN=0`；Wi-Fi 私有驱动和风扇变体还没有进矩阵。
镜像名里的 `25.12` 是本次基线版本，标签规则与本地构建完全一致
（见 [`VARIANTS.md`](VARIANTS.md) §4）。

---

## 1. 触发方式

| 触发 | 行为 |
|---|---|
| push 一个 `v*` 标签 | 构建 4 个变体，全部成功后发布该标签的 release |
| Actions → **Run workflow** | 构建 4 个变体；`publish` 默认勾选，取消则留作 draft |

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

## 2. 四个构建任务

矩阵在 workflow 里写死为：

```yaml
matrix:
  modem: [qmodem, mt5700, 5gmodem, simple]
```

每个任务执行的就是本地同一条命令：

```sh
make JOBS=4 MODEM_MANAGER=<变体> WIFI=mt76 PWM_FAN=0
```

`scripts/build.sh` 负责解析变体、回滚/应用补丁、装 feed、编译、打 SD 镜像和
sysupgrade 包；workflow 不重复实现这些逻辑。

| 任务 | 说明 |
|---|---|
| `prepare` | 解析标签、建 draft release、生成 release notes；校验标签提交 |
| `build`（×4） | 装依赖、必要时装 Rust target、`make`、校验 2 个产物、上传到 draft |
| `publish` | 下载 8 个固件资产、生成合并的 `SHA256SUMS`、按需把 draft 转为正式 release |

### 为什么直接传到 draft release，而不是用 artifact？

4 套镜像约 0.4 GB（每个镜像 63.5 MiB + 34 MiB 升级包）。GitHub Free 的私有仓库
只有 500 MB Actions artifact 配额，重跑一次就可能超出；构建任务直接把资产传到
release，`publish` 再从 draft 下载并算校验和；release 资产不占用 Actions
artifact 配额。构建日志仍然用 artifact 保存 7 天，体积很小。

---

## 3. 权限与仓库设置

workflow 顶层只申请 `contents: read`，`prepare` / `build` / `publish` 三个
job 各自申请 `contents: write`。不需要 PAT，使用自动注入的 `GITHUB_TOKEN`。

如果仓库/组织把默认 token 权限设成了只读，请确认
**Settings → Actions → General → Workflow permissions** 允许 workflow 申请
写权限（至少不要用组织策略把 `contents: write` 完全禁掉）。release 需要：

- 创建/编辑 release；
- 上传/覆盖 release 资产；
- 读取 draft release 的资产。

---

## 4. 资源与时间

GitHub 标准 runner 是 4 vCPU / 16 GB / 约 75 GB 磁盘。workflow 在构建前删除
Android SDK、.NET、CodeQL、GHC、Swift、Boost 等预装工具链，要求清理后至少
**28 GiB** 空闲；ImmortalWrt 全量构建约需 25 GB。磁盘不足会在
`Free disk space` 步骤直接报错，不会编到一半才失败。

- 单个变体首次全量构建约 1.5–3 小时；`5gmodem`（ModemManager/glib/QMI/MBIM）
  最慢，`mt5700` 还要编译 Rust 后端。
- job 超时设为 **350 分钟**，低于 GitHub 单 job 的 6 小时硬上限。
- 四个构建并行，总墙钟时间取决于最慢的 `5gmodem`。
- 公开仓库的 Actions 分钟数和 artifact 存储免费；私有仓库按 Free 额度
  （2000 分钟/月）计算，一次 release 约消耗 4 × 2–3 小时，发布前留意额度。
- 单个 release 资产上限 2 GiB，本项目的完整镜像约 250–300 MB，远低于上限。

如果使用更大的 runner，可以设置仓库变量 `C2000_BUILD_JOBS`（例如 `8`），
`make` 会用它作为并行度，不必改 workflow。

---

## 5. 下载与校验

release 里的 `SHA256SUMS` 由 `publish` 任务对 8 个固件资产重新计算，格式与
`sha256sum -c` 兼容：

```sh
gh release download v25.12.0 --pattern 'nradio_c2000-max-SD_25.12-*'
gh release download v25.12.0 --pattern 'SHA256SUMS'
sha256sum -c SHA256SUMS

# 写卡
sudo dd if=nradio_c2000-max-SD_25.12-qmodem.img of=/dev/sdX bs=4M conv=fsync status=progress
sync
```

镜像约 63.5 MiB（只写到 squashfs 末尾）；卡比镜像大时**不用**手工 `sgdisk -e`
或扩分区。首次启动 `c2000-growfs` 会把 p6 扩到卡尾、清掉 overlay 位置的旧数据，
libfstools 随即在整张卡上建 f2fs overlay（见 `TROUBLESHOOTING.md` 的
「overlay 只有 177 MB」）。

- **首次**必须写完整 `.img`；`sysupgrade.tar` 只能用于已经在跑本适配的卡。
- 跨蜂窝栈升级必须 `sysupgrade -n`，否则旧的 UCI 默认项可能让新系统起不来。
- 只写 SD 卡，**任何情况下都不要写 SPI NOR**。

镜像只写到 squashfs 末尾（overlay 起点），所以不再区分 `bootonly`：写卡后
首次启动会自动扩容。旧版本发布里的 `...-bootonly.img` 仍能启动，但里面没有
扩容钩子，要扩容请用新镜像。

---

## 6. 扩展矩阵

第一版只做 modem 轴。增加 Wi-Fi 或风扇变体时：

1. 在 `matrix` 里加轴（例如 `wifi: [mt76, mtk]`），把 `WIFI` / `PWM_FAN`
   从固定 `env` 改成矩阵值或 `include` 组合；
2. `scripts/build.sh` 已经支持这些轴，镜像标签会自动带上非默认值；
3. 更新 release notes 的资产表；
4. 注意 release 资产名必须全局唯一，否则 `gh release upload` 会互相覆盖。

增加 modem 变体只需要：

1. 按 [`VARIANTS.md`](VARIANTS.md) §6 加 `configs/variants/modem/<id>.*` 等文件；
2. 把 `<id>` 加进 workflow 的 `matrix.modem` 和 release notes 表格；
3. 本地先跑 `make prepare MODEM_MANAGER=<id>` 确认变体校验通过。

---

## 7. 排错

| 现象 | 处理 |
|---|---|
| `Free disk space` 报不足 28 GiB | runner 镜像变大或清理列表失效；补充删除项或换更大 runner |
| `mt5700` 在 `Install Rust target` 失败 | 检查 `aarch64-unknown-linux-musl` 是否装到；脚本有 rsproxy 回退 |
| 标签提交不匹配 | 删掉旧 tag/release，或换新标签；不要强行把新镜像挂到旧标签 |
| 构建失败后留下 draft | 修复后 **Re-run all jobs**；prepare 会复用该 draft 并覆盖同名资产 |
| 重跑时无法覆盖已发布资产 | 仓库启用了 release immutability；已发布 release 的资产不可改，换新标签重发 |
| `expected 8 firmware assets` | 旧 draft 里有上一版矩阵的残留资产；删掉多余资产或整条 draft 后重跑 |
| `5gmodem` 接近 350 分钟超时 | 用更大的 runner，或把它拆成单独 workflow / 降低并行度 |
| release 是 draft，没自动发布 | 手动运行时 `publish` 没勾选；在 GitHub UI 里 Publish，或 `gh release edit <tag> --draft=false` |

`publish` 任务即使 `publish=false` 也会运行：它会下载 8 个资产、生成
`SHA256SUMS` 并上传，只是最后不把 draft 转正。所以手动构建留下的 draft 也是完整的。

---

## 8. 本地先验证

推送标签之前，至少跑一遍与 CI 相同的变体解析：

```sh
make prepare MODEM_MANAGER=qmodem
make prepare MODEM_MANAGER=mt5700
make prepare MODEM_MANAGER=5gmodem
make prepare MODEM_MANAGER=simple
```

`make prepare` 只解析/校验变体，不编译，几秒钟即可；它能提前发现变体文件、
feed、互斥符号的问题，避免 CI 跑到编译阶段才报错。
