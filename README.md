<div align="center">

# Remix mini LibreELEC

**Jide Remix mini RM1G（Allwinner H64）的 LibreELEC 专用构建仓库**

[![CI](https://img.shields.io/github/actions/workflow/status/Mobius-W/remix-mini-libreelec/kernel-proof.yml?branch=main&style=flat-square)](https://github.com/Mobius-W/remix-mini-libreelec/actions/workflows/kernel-proof.yml)
![Device](https://img.shields.io/badge/Device-Allwinner%20H64-0A84FF?style=flat-square)
![LibreELEC](https://img.shields.io/badge/LibreELEC-13.0--devel-5E5CE6?style=flat-square)
![Kernel](https://img.shields.io/badge/Kernel-7.4--rc6-5E5CE6?style=flat-square)
![Status](https://img.shields.io/badge/Status-%E6%9C%AA%E4%B8%8A%E6%9C%BA%E6%B5%8B%E8%AF%95-D1242F?style=flat-square)

[硬件与状态](#硬件与状态) · [打包逻辑](#打包逻辑) · [依赖](#依赖) · [两条编译路线](#两条编译路线) · [刷机方法](#刷机方法) · [安全边界](#安全边界) · [文档索引](#文档索引) · [致谢](#致谢)

</div>

---

本仓库在固定基线的 LibreELEC 上叠加板级 overlay，产出 Remix mini 专用的 kernel（`minimal`）与完整可刷镜像（`full`），复用 [remix-mini-armbian](https://github.com/Mobius-W/remix-mini-armbian) 已实机验证的硬件成果：板级 DTS、双路音频、AC200 EPHY 以太网、RTL8723BS 蓝牙。Wi-Fi 用 LE 主线 `rtw88_8723bs`（不再需要 staging backport）。硬解使用 LE 主线 `cedrus` 驱动。产物经 CI 硬断言后发布到 Release。

> [!IMPORTANT]
> **未上机测试。** 本仓库所有"✅"均为编译/静态层面证据（CI 断言、产物字节、分区表、md5），**没有任何一次真机启动记录**。刷机方法一节存在未闭环的引导链整合项，动手前务必读完该节与 [docs/移植对照表.md](docs/移植对照表.md)。

## 硬件与状态

状态列只写证据等级：`编译断言` = CI 检查通过；`编译行` = 构建日志/配置实证；`未证` = 没有任何证据。

| 部件 | 硬件 | 驱动 | 状态 |
| --- | --- | --- | --- |
| SoC | Allwinner H64 / A64（`sun50iw1p1`），4×Cortex-A53 | 主线 kernel 7.4-rc6 + 板级 DTS | 编译断言：DTB 闸门（9 节点 / CMA 320 MiB / AC200 / sound-hdmi okay） |
| 视频解码 | 全志 VE（H.264） | `cedrus`（LE 主线驱动） | 编译断言：`CONFIG_VIDEO_SUNXI_CEDRUS` 启用且绑定 `allwinner,sun50i-a64-video-engine` |
| Wi-Fi | Realtek RTL8723BS（SDIO `024c:b723`） | `rtw88_8723bs.ko`（主线） | 编译断言：CI 产物证明主线 rtw88 在 v7.4-rc6 编出；LE config 已开 `CONFIG_RTW88_8723BS=m`。9010 staging backport 已于 2026-12-19 移除（两驱动注册同一 SDIO ID，且 backport 从未上机）。⚠️ 未上机，等 7.4 正式内核推送后编译测试 |
| 蓝牙 | RTL8723BS（UART） | `hci_h5` + `btusb` | 编译断言：BT 配置链完整且 `hci_h5.c` 声明 `realtek,rtl8723bs-bt` |
| 有线网卡 | X-Powers AC200，10/100 Mbps，RMII | `dwmac-sunxi.ko` + DTS AC200 EPHY 节点 | 编译断言：DTB 内 AC200 24 MHz 时钟 / 42 ns 延时节点 |
| 模拟音频 | 全志内置 codec（3.5 mm） | `simple-card` + `sun4i/sun8i-codec(.analog)` + `sun4i-i2s`（全 =y 内置） | 编译行实证 |
| HDMI 音频 | 全志 HDMI audio（i2s2） | `sunxi-hdmi` + `dw-hdmi-i2s-audio`（=y） | 编译行实证 |
| 显示 | DesignWare HDMI TX | `dw-hdmi` | extlinux.conf 写入 `video=HDMI-A-1:1920x1080@60`；未证 |
| 整机启动 | — | — | ❌ **未上机**，零启动记录 |

## 打包逻辑

一切改动都在 `overlay/`，由 `overlay/tools/apply_overlay.sh` 四段式装进干净的 LibreELEC 检出（只动 LE 树内文件、打印改动、`git checkout`/`git clean` 可整体回退，脚本本身永不构建）：

1. **[1/4] `scripts/uboot_helper`**：注册 `remix-mini` → DTB `sun50i-h64-remix-mini.dtb`、u-boot config `pine64_plus_defconfig`。reverse-check 先行（防重复插入）+ 块数断言（恰好 1 块）+ 经 uboot_helper 本体解析回读。
2. **[2/4] `projects/Allwinner/patches/linux/`**：`9000` 板级 DTS（从 Armbian 实机验证过的 DTS 移植，含 `hdmi_sound`/`#sound-dai-cells` 依赖顺序说明）；9xxx 保证排在 LE 包补丁之后应用。Wi-Fi 无需 patch —— LE 主线 `rtw88_8723bs` 已启用；原 `9010` staging backport 于 2026-12-19 移除。
3. **[3/4] `packages/debug/strace/patches/`**：`0003`/`0004` 两个 linux-7.4 uapi 头补丁（io_uring/bpf），byte-identical vendor 自上游 LE `d45d242`；skip-if-identical，上游若改名则硬报错而非静默丢失修复。
4. **[4/4] `projects/Allwinner/linux/linux.aarch64.conf`**：config fragment 合并（现为纯审计清单：LE 已开齐全部所需符号，包括 `CONFIG_RTW88_8723BS=m`，无需追加任何符号），带冲突检测与"LE 已显式禁用"提示。

CI 侧 `overlay/tools/ci_prepare_tree.sh` 镜像 LE `scripts/unpack` 的补丁 glob 顺序，并清掉 LE 每个 project conf 自带的 `CONFIG_INITRAMFS_SOURCE="@INITRAMFS_SOURCE@"` 占位符（裸 make 会死在 `gen_initramfs.sh`）。

发布前硬校验（任一不满足直接 fail，不产出"看起来成功"的镜像）：

- 六项硬件断言：`rtw88_8723bs.ko` 产出 / BT 链 / `cedrus` 绑定 / 板级 DTB（magic `d00dfeed` + `assert_board_dtb.py`，正则容忍 LE 构建 `__symbols__` 的 label 前缀，selftest 8 例）/ kernel `Image` / 模块清单；
- full 路线另有镜像断言：分区表、boot 分区内 `extlinux/extlinux.conf` 存在；
- 全部产物 `SHA256SUMS`，随 Release body 发布。

## 依赖

| 依赖 | 固定值 | 说明 |
| --- | --- | --- |
| LibreELEC.tv | `b20f387f9f6306f3d355cafe52e83e8534be9afc` | 全 SHA 钉死（GitHub 拒绝 short SHA 的 `git fetch --depth=1`） |
| Linux kernel | `linux-7.4-rc6`（sha256 `82992140…eb825`） | LE `projects/Allwinner` 的 `LINUX="default"` 底座；主源 git.kernel.org，GitHub tag archive（`v7.4-rc6`）兜底，LE 镜像站无此文件 |
| 构建环境 | GitHub Actions `ubuntu-latest` | `PROJECT=Allwinner DEVICE=A64 ARCH=aarch64 UBOOT_SYSTEM=remix-mini` |
| u-boot | `pine64_plus_defconfig`（经 uboot_helper 解析） | `overlay/u-boot/remix-mini-le_defconfig` **未接入**构建，boot 脚本落点是开放项（见 `tools/inspect_le_image.sh` Q1） |
| busybox | `vendor/sources/busybox-1.38.0.tar.bz2` | vendor 入库，规避镜像站瞬时 404（`seed_sources.sh` + `seed-manifest.tsv`） |
| 板级 DTS 来源 | [remix-mini-armbian](https://github.com/Mobius-W/remix-mini-armbian) | 实机验证过的 `sun50i-h64-remix-mini.dts` 移植基线 |

## 两条编译路线

同一套 overlay 与断言，差别只在构建范围：

| 路线 | 命令 | 产物 | Release 标签 | 耗时 |
| --- | --- | --- | --- | --- |
| `minimal` | `./scripts/build_mt linux` | kernel `Image` + 模块 + DTB + `rtw88_8723bs.ko` | `le-remix-mini-minimal-latest` | run 总时 ≈2 h |
| `full` | `make image` | 完整可刷 `.img.gz`（含上述全部） | `le-remix-mini-full-latest` | run 总时 ≈5 h |

触发：Actions → `build` → `Run workflow`，填 `profile`（`minimal`/`full`）与可选 `le_ref`。full 路线受磁盘探针与 opt-in 门槛保护（遵循 LibreELEC `AGENTS.md` 的"不自主跑全量镜像构建"约定）。

当前基线（2026-12-11/12）：

- full：[run 48849633843](https://github.com/Mobius-W/remix-mini-libreelec/actions/runs/48849633843) 成功，镜像解压后 575,668,224 B，`.img.gz` sha256 `66bd2ae6…beccced714`，[Release](https://github.com/Mobius-W/remix-mini-libreelec/releases/tag/le-remix-mini-full-latest)；
- minimal：[run 48849938810](https://github.com/Mobius-W/remix-mini-libreelec/actions/runs/48849938810) 成功，[Release](https://github.com/Mobius-W/remix-mini-libreelec/releases/tag/le-remix-mini-minimal-latest)。

镜像结构（已逐字节核验）：MBR@0；`eGON.BT0`@8 KiB；U-Boot@16 KiB；p1 FAT32 512 MiB@4 MiB = `KERNEL` + `SYSTEM`（squashfs 根文件系统）+ 板级 DTB + `extlinux/extlinux.conf` + `overlays/`（含 `sun50i-a64-pine64-wifi-bt.dtbo`）；p2 ext4 32 MiB@516 MiB = `STORAGE`。`KERNEL`/`SYSTEM` 自带 md5 旁证文件。

## 刷机方法

> [!WARNING]
> **本节未闭环，且从未上机验证。** 直接整盘 raw dd 本仓库镜像会因引导链不被 BROM 接受而无法启动。

设备烧了 secure boot eFuse，BROM **只认原厂签名 TOC0**（eMMC 用户区 8 KiB / SD 卡 sector 16）。而 LE 镜像 @8 KiB 是自产的**标准 `eGON.BT0`（未签名）**——整镜像写入后 BROM 会拒绝加载。FEL 始终可用（`sunxi-fel uboot` → UMS），刷坏可救。

已验证的参照路径是 Armbian 的四步法（[remix-mini-armbian](https://github.com/Mobius-W/remix-mini-armbian) 快速开始 + [remix-mini-ums-uboot](https://github.com/Mobius-W/remix-mini-ums-uboot)）：Android 5.1 root → UMS 写 TOC0 引导件到 sector 16 → 写 OS 镜像 → 冷启。搬到 LE 还差两步整合，**均未完成**：

1. 把 LE 镜像的 boot0/U-Boot 区替换为 TOC0 引导链（或等价方案），使 BROM 放行；
2. 验证现有 TOC0 U-Boot 能否按 LE 的 `extlinux.conf`（`LINUX /KERNEL`、`FDT /sun50i-h64-remix-mini.dtb`、`disk=UUID→STORAGE`）直接 distro-boot。

上机前先在 Linux 主机跑 [`tools/inspect_le_image.sh`](tools/inspect_le_image.sh)（需要 losetup/mount，macOS 不行）核对 boot 脚本落点与 overlay 生效情况；结论回填 [docs/移植对照表.md](docs/移植对照表.md)。

## 安全边界

不重建签名链、不烧写 `rotpk.bin` 或 eFuse、不写 eMMC 硬件 `boot0`/`boot1`/`boot2`、保持 Jide `burn_key=1` 不变。只使用带 SHA256 校验的产物。**刷机永远是人工步骤**：本仓库 CI 只构建与发布，从不接触设备。

## 文档索引

- [docs/移植对照表.md](docs/移植对照表.md) —— Armbian → LE 移植逐项对照，每项标证据等级，未证项不写成已证；
- [docs/upstream-pc-vs-overlay.diff](docs/upstream-pc-vs-overlay.diff) —— 与上游参照实现的差异；
- [tools/inspect_le_image.sh](tools/inspect_le_image.sh) —— Linux 侧镜像检视（boot 落点 / overlay 生效两问）；
- `overlay/` —— 全部板级改动与工具（`apply_overlay.sh` / `ci_prepare_tree.sh` / `assert_board_dtb.py` / `seed_sources.sh`）。

## 致谢

[LibreELEC.tv](https://github.com/LibreELEC/LibreELEC.tv)、[Armbian build](https://github.com/armbian/build)、[ayufan-pine64/boot-tools](https://github.com/ayufan-pine64/boot-tools)、[r4nd3l/revived_remix_mini_pc](https://github.com/r4nd3l/revived_remix_mini_pc)，以及 Linux sunxi、U-Boot、TF-A 与 Realtek 驱动社区；同作者的 [remix-mini-armbian](https://github.com/Mobius-W/remix-mini-armbian)（实机验证基线）与 [remix-mini-ums-uboot](https://github.com/Mobius-W/remix-mini-ums-uboot)（TOC0 引导链）。

## 支持作者

本 README 内容均由作者的 AI 助手完成。如果这个项目帮到了你，欢迎通过下方二维码支持作者。

![微信收款码](assets/wechat-pay.png)