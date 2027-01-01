# CI 改造说明与维护指南

本文件记录参照 [P3TERX/Actions-OpenWrt](https://github.com/P3TERX/Actions-OpenWrt) 对仓库 CI 的整理改造，以及后续日常修改的落点。

## 一、为什么这样改

改造前的问题：

1. `build-ont-unified.yml`（601 行）与 `build-ont-immortalwrt-xxmesh.yml`（643 行）约 **75% 内容重复**，改一次公共逻辑要同步改两处。
2. 源码断言、defconfig 强制包、镜像负载断言全部内联在 workflow 的 `run: |` 中，单步长达 170 行，无法本地复测、难以定位。
3. `wb-build-common.sh` 与 `wb-cache.sh` 存在重复的 `emit` / `jobs` / `diagnose`。
4. README 宣称「3 条 workflow」，实际已有 4 条（xxmesh 入口未记录）；脚本注释残留「三机型」「rtw89-h10/」等历史措辞。
5. 修改预装包、基线、板型需要同时翻多个 workflow 与脚本，没有单一事实源。

参照上游 P3TERX 的规范做如下对齐：

| P3TERX/Actions-OpenWrt | 本仓库改造后 |
|---|---|
| `env:` 集中所有可调参数 | `build-ont-core.yml` 顶部集中 `BUILD_ROOT` / `DIY_P1_SH` / `DIY_P2_SH` 等；变体参数外置到 `scripts/build-variants.sh` |
| `diy-part1.sh`（feeds 更新前） | `scripts/diy-part1.sh` + `scripts/wf-feeds-update.sh` |
| `diy-part2.sh`（feeds 安装后） | `scripts/diy-part2.sh` |
| `.config` 独立配置文件 | `scripts/Config-common.txt` + `scripts/config-*.txt` + `scripts/packages-*.txt` |
| 单一 `openwrt-builder.yml` | 单一 `build-ont-core.yml`（`workflow_call`），两条原 dispatch 入口保留为薄入口 |
| 步骤短小、职责单一 | core 中每个 `run` 基本为一行脚本调用，业务断言全部在 `scripts/` |

## 二、改造后 workflow 层级

```
build-ont-openwrt-xxmesh.yml (dispatch, variant=openwrt-xxmesh) ─────┐
                                                                     ├─> build-ont-core.yml (workflow_call)
build-ont-immortalwrt-xxmesh.yml (dispatch, variant=immortalwrt-xxmesh) ┘
build-uboot-youhua.yml (dispatch, 独立 U-Boot)
  select → scripts/uboot-select-boards.sh + BUILD_TS
  build  → scripts/uboot-clone.sh（pin 来自 scripts/uboot-pin.sh）
           → scripts/uboot-resolve-board.sh → 上游 build/verify → Release（ensure + cleanup）
tools-regtool.yml (dispatch, 独立工具)
ci-lint.yml (push / PR / dispatch, 离线护栏) → scripts/ci-lint.sh (+ check-upstream.py advisory)
```

两条固件入口均默认集成 xxmesh（`xxmesh_ref` 均为可选输入），仅上游基座不同；`build-ont-unified.yml` 已更名为 `build-ont-openwrt-xxmesh.yml`。产物沿用上游镜像名并追加北京时间后缀 `BUILD_TS`（`scripts/ci-resolve-params.sh` 生成，`wf-build-firmware.sh` 落盘，core 同步用于 artifact 与 Release tag）。

core 的执行阶段（对应 P3TERX 的顺序）：

1. `select` → `scripts/ci-select-boards.sh`（板型清单来自 `scripts/board-variants.sh`）
2. `Resolve variant and board parameters` → `scripts/ci-resolve-params.sh`
3. `Free disk space` → `Install build dependencies` → `Clone upstream source and verify baseline`（`scripts/$VARIANT_CLONE_SH` + `scripts/wf-verify-source.sh`）
4. 恢复缓存（toolchain / ccache / dl，键由 `scripts/wb-cache.sh key` 生成：build 键按工具链定义文件指纹确定性生成；`dl` 全仓共享一份，主键为「运行-尝试-板型」唯一键、`restore-keys: wb-dl-` 始终取全仓最新快照，**不再按周换键**，没有跨周回退窗口；构建后由 `Record restored dl manifest` / `Compare dl manifest` 比对 dl 清单，只有出现新下载才另存新快照，`scripts/wb-cache.sh prune` 只留最新 1 份 dl 与每变体 1 份 build/ccache）
   - `wb-cache.sh prepare` 含**指纹护栏**：build 缓存里存有 `build_dir/stamp/.wb-toolchain-fp`，恢复后与当前源码指纹比对，不一致（例如 `restore-keys` 前缀回退拿到旧指纹工具链）就整块丢弃 `build_dir/toolchain-*` + `staging_dir/toolchain-*`，让 make 从 dl 重建；无标记的旧缓存只有「精确键命中」（workflow 传入 `BUILD_CACHE_HIT=true`）才沿用，前缀回退命中的无标记缓存一律丢弃。
   - 同一份 `prepare` 还兜住 **gcc `Host/Prepare` 不可重入**问题：上游 `include/download.mk` 让 `.prepared` 戳记依赖 `dl/<源码包>` 文件（`DOWNLOAD_RDEP`），若 `dl/` 缺少 gcc 源码包（如首次无 dl 缓存、上游换了 gcc 版本或旧快照不全），make 会在构建中现场下载该包 → 文件 mtime 新于刷新后的 `.prepared` → 重跑 gcc prepare；而恢复出来的共享源码树 `gcc-<ver>` 已打过补丁、`rm -rf` 只删 `gcc-<ver>-initial/-final`，重打补丁必然 `Hunk FAILED`。因此 `prepare` 会：① 把 `dl/*` 的 mtime 一并老化为 2020-01-01，保证早于刷新后的戳记；② 若存在工具链缓存但 `.config` 对应版本的 `dl/gcc-<ver>.tar.xz` 缺失或为空，直接丢弃工具链 build/staging（告警后从干净源码重建，宁慢勿挂）；③ 对完整的恢复工具链强制确定性戳记顺序 `源码/dl(2020-01-01) < .prepared < .configured < .built < staging_dir/toolchain-*/stamp/*`，并补齐丢失的 gcc 戳记，避免 make 重入 prepare/configure。
5. `Load custom feeds (before update)` → `scripts/wf-feeds-update.sh`（调用 `diy-part1.sh` + `feeds update -a`，保留失败诊断 trap）
6. `Install feeds and apply feed fixes` → `scripts/wf-feeds.sh`（`feeds install -a` + 校验与修复）
7. `Load custom configuration (diy-part2.sh)` → `scripts/diy-part2.sh`（`board-apply.sh` + `apply-common-system.sh` + xxmesh 注入）
8. `Configure` → `scripts/wf-configure.sh`
9. `Verify board assets` → `scripts/board-verify.sh` + `scripts/wb-cache.sh check-packages`
10. `Prepare restored cache`（`wb-cache.sh prepare`：时间戳老化（含 `dl/*`）+ info.mk 同步 + 工具链指纹护栏 + gcc 源码包缺失护栏 + 工具链戳记确定性排序）→ `Upload config (test_only)` → `Build toolchain` → `Build firmware and verify image`（`scripts/wf-build-firmware.sh`）
11. 上传产物与日志、保存缓存（`Save toolchain` 仅在未命中确定性键且工具链成功时保存；`Save ccache` 仅在固件构建成功时保存；`Save dl` 仅在 dl 清单相对恢复时有变化时保存，并以本次尝试唯一键另存新快照；`Prune stale caches` 每变体仅留 1 份 build/ccache、全仓仅留 1 份 dl）→ 生成并发布 Release（`wf-release-body.sh` → `Publish release` → `wf-release-ensure.sh` 草稿自愈 → `wf-release-cleanup.sh` 自动清理同家族旧 Release/tag）

`ci-lint.yml` 与 `.github/dependabot.yml`（weekly 检查 GitHub Actions 大版本）构成仓库级护栏；`LICENSE` 为 MIT（仅覆盖本仓库自身资产）。U-Boot workflow 复用同一套发布自愈/清理脚本（`RELEASE_TAG` + `RELEASE_ASSET_DIR` 模式），标签为 `<TAG_BASE>-<YYYYMMDD-HHMM>`，与固件一致按家族清理旧版。

## 三、断言等价性核对

原 workflow 中所有硬断言均已迁入脚本，无删减：

| 原位置 | 迁入脚本 |
|---|---|
| Clone 步骤：rtw89 5G 补丁新旧命名、`rtw89_phy_cap_wiphy_txpwr`、`rtl9617c-wfo.h`、两板 WiFi SSID/不加密 | `scripts/wf-verify-source.sh` |
| Configure 步骤：两次 defconfig、强制包 re-assert、profile、QoS v1 冲突、时区/NTP、uboot-envtools、无私有 `rtl_ax_ap`、`CONFIG_UIMAGE_FIT_BLK`、Config-final.txt | `scripts/wf-configure.sh`（包列表来自 `scripts/packages-required.txt`；xxmesh 追加 `packages-xxmesh.txt` 与 `config-assert-xxmesh.txt`） |
| Build firmware 步骤：apk 三公钥、双镜像源、时区/NTP/LAN IP、首页、LAN+DHCP、WiFi、fullcone | `scripts/wf-verify-image.sh`（原已存在部分 + 合并 workflow 内联部分） |
| Build firmware 步骤：Argon、IPTV v2 文件与 zh-cn `.lmo`、QoS v2 r10+ OAF/PFC、board.d 注册、R10 面板灯、rtw89 AP 固件 | `scripts/wf-verify-image.sh`（新增段） |
| xxmesh workflow：zmeshd/zmesh-ctl/libzmeshd_ir.so/zmesh.config enabled=0/LuCI 视图与菜单/luci.zmesh/zh-cn `.lmo` | `scripts/wf-verify-xxmesh.sh` |
| Release 正文 | `scripts/wf-release-body.sh`（文案由 `scripts/build-variants.sh` 提供） |

> 说明：原 `Configure` 分两步断言「re-assert 33 个包」与「断言 17 个包」，现统一为对 `packages-required.txt`（33 个）+ 变体清单在 defconfig 后全量断言，属于等价且更严格的收口。

## 四、日常修改流程

1. **按修改速查表改文件**（见根目录 README），不要往 workflow 里加内联脚本。
2. **本地离线护栏**（仓库根目录，秒级）：
   ```bash
   bash scripts/ci-lint.sh
   ```
   覆盖：全部 `.sh` 的 `bash -n`、全部 `.py` 的 `ast.parse`、全部文本文件的行尾 LF 检查（禁止 CRLF —— CRLF 的 `packages-required.txt` / `config-xxmesh.txt` 曾让 `=y\r` 与 kconfig/grep 失配，导致全部包被误判为 dropped）、全部 workflow `.yml`（含 `dependabot.yml`）的 YAML 解析与顶层 `permissions` 检查、workflow/脚本内 `scripts/*.sh|py` 引用存在性、`ci-select-boards.sh` / `uboot-select-boards.sh` / `uboot-pin.sh` / 板型与变体数据表自测。CI 中由 `ci-lint.yml` 对 push / PR 自动执行。`wf-configure.sh` 读取配置/包清单时也会归一化 `\r`，并在断言失败时打印 `.config` 现状与 Kconfig `depends` 块便于定位。
3. **CI 护栏验证**：运行对应固件入口，`test_only=true`、`board=all`。确认两板 job 成功且日志出现 `ALL ASSERTIONS PASSED`，检查下载的 `Config-final.txt`。
4. **正式编译**：`test_only=false`（按需 `create_release=true`）。
5. **实机回归**：刷机前备份 `factory`，观察温度与 `dmesg | grep -i rtw89`，按 `docs/UPSTREAM-SYNC-POLICY.md` 的清单逐项核对。

## 五、新增构建变体（示例）

1. 在 `scripts/build-variants.sh` 增加一个 `case` 分支，设置 `VARIANT_*` 变量。
2. 按需新增 `scripts/config-<variant>.txt`、`scripts/config-assert-<variant>.txt`、`scripts/packages-<variant>.txt`、`scripts/wf-verify-<variant>.sh`。
3. 若需要新 clone 脚本，在 `scripts/` 增加 `wf-clone-<variant>.sh`（需输出 `SOURCE_HASH` / `SOURCE_REF` 到 `GITHUB_ENV`；`SOURCE_HASH` 用于 Release 溯源，`wb-cache.sh` 仅在上游工具链定义文件缺失时以其作缓存键回退）。
4. 新增一个薄入口 `.github/workflows/build-<variant>.yml`，`uses: ./.github/workflows/build-ont-core.yml` 并传 `variant: <variant>`。

## 六、本地验证镜像断言

`scripts/wf-verify-image.sh` 不依赖 GitHub Actions，可对已解包的 rootfs 目录直接运行公共与板级断言：

```bash
bash scripts/wf-verify-image.sh <rootfs-dir> pt1570-r10 youhua,pt1570-r10-4ge
bash scripts/wf-verify-image.sh <rootfs-dir> pt1570-h10-cu youhua,pt1570-h10-cu-2p5g scripts/wf-verify-xxmesh.sh
```

注意该脚本断言的是本仓库当前基线（含 `rtw8852c_ap_fw.bin`、Argon、IPTV v2、QoS v2 等），用于验证本仓构建产物，而非任意第三方固件。
