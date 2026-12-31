<div align="center">

# Remix mini LibreELEC

**Jide Remix mini RM1G（Allwinner H64）的 LibreELEC 专用构建仓库**

[![CI](https://img.shields.io/github/actions/workflow/status/Mobius-W/remix-mini-libreelec/kernel-proof.yml?branch=main&style=flat-square)](https://github.com/Mobius-W/remix-mini-libreelec/actions/workflows/kernel-proof.yml)
![Device](https://img.shields.io/badge/Device-Allwinner%20H64-0A84FF?style=flat-square)
![LibreELEC](https://img.shields.io/badge/LibreELEC-13.0--devel-5E5CE6?style=flat-square)
![Kernel](https://img.shields.io/badge/Kernel-7.4--rc6-5E5CE6?style=flat-square)
![Status](https://img.shields.io/badge/Status-%E5%B7%B2%E4%B8%8A%E6%9C%BA%E9%AA%8C%E8%AF%81-2EA043?style=flat-square)

[硬件与状态](#硬件与状态) · [打包逻辑](#打包逻辑) · [依赖](#依赖) · [两条编译路线](#两条编译路线) · [刷机方法](#刷机方法) · [安全边界](#安全边界) · [文档索引](#文档索引) · [致谢](#致谢)

</div>

---

本仓库在固定基线的 LibreELEC 上叠加板级 overlay，产出 Remix mini 专用的 kernel（`minimal`）与完整可刷镜像（`full`），复用 [remix-mini-armbian](https://github.com/Mobius-W/remix-mini-armbian) 已实机验证的硬件成果：板级 DTS、双路音频、AC200 EPHY 以太网、RTL8723BS 蓝牙。Wi-Fi 用 LE 主线 `rtw88_8723bs`（不再需要 staging backport）。硬解使用 LE 主线 `cedrus` 驱动。产物经 CI 硬断言后发布到 Release。

> [!NOTE]
> **2026-12-31 定稿：已上机验证。** full 镜像（run [52937803627](https://github.com/Mobius-W/remix-mini-libreelec/actions/runs/52937803627)，`.img.gz` sha256 `8b9ebf9a…`）+ TOC0-LE 引导件 `uboot-toc0-le.bin`（`d4d4922a…`，BL31 先释放 DMA 门控与复位再写 `DMA_SEC=0xff`）已在真机冷启进入 Kodi，**全部外设实测通过**：以太网（AC200）、Wi-Fi（rtw88_8723bs）、蓝牙（hci0）、3.5 mm + HDMI 音频、H.264 硬解（cedrus）、HDMI 1080p、IR/USB/RTC、调频与温控。下文"编译断言"等表述是验证过程的历史记录，最终结论以本节为准；完整证据矩阵见 [docs/定稿-20261231.md](docs/定稿-20261231.md)。

## 硬件与状态

状态列写的是**实机证据**（2026-12-31，LE 7.4-rc6，冷启后采集）；括号内是验证时的关键证据。

| 部件 | 硬件 | 驱动 | 状态 |
| --- | --- | --- | --- |
| SoC | Allwinner H64 / A64（`sun50iw1p1`），4×Cortex-A53 | 主线 kernel 7.4-rc6 + 板级 DTS | ✅ 实机：4×A53，648–1152 MHz（schedutil），2 热区 55–57 °C |
| 视频解码 | 全志 VE（H.264） | `cedrus`（LE 主线驱动） | ✅ 实机：`/dev/video0`，Kodi `CDVDVideoCodecDRMPRIME::Open - using decoder H.264` |
| Wi-Fi | Realtek RTL8723BS（SDIO `024c:b723`） | `rtw88_8723bs.ko`（主线） | ✅ 实机：`wlan0` 上线，`connmanctl connect` 获取 IP 并 ping 通；9010 staging backport 已于 2026-12-19 移除 |
| 蓝牙 | RTL8723BS（UART） | `hci_h5` + `btusb` | ✅ 实机：`hci0` UP RUNNING，加载 `rtl8723bs_fw.bin` / `rtl8723bs_config.bin` |
| 有线网卡 | X-Powers AC200，10/100 Mbps，RMII | `dwmac-sunxi.ko` + DTS AC200 EPHY 节点 | ✅ 实机：`eth0` 100 Mb/s，收发正常 |
| 模拟音频 | 全志内置 codec（3.5 mm） | `simple-card` + `sun4i/sun8i-codec(.analog)` + `sun4i-i2s`（全 =y 内置） | ✅ 实机：card1，停 Kodi 后 `aplay -D hw:1,0` rc=0 |
| HDMI 音频 | 全志 HDMI audio（i2s2） | `sunxi-hdmi` + `dw-hdmi-i2s-audio`（=y） | ✅ 实机：card0，`aplay -D hw:0,0` rc=0；`DMA_SEC=0xFF`、IRQ 15 持续增长 |
| 显示 | DesignWare HDMI TX | `dw-hdmi` | ✅ 实机：HDMI-A-1 connected 1920×1080 |
| 红外 / USB / RTC | sunxi-ir / EHCI+OHCI / AXP803 | 主线 | ✅ 实机：rc0/input4、lefant 遥控器、`/dev/rtc0` |
| eMMC | 15.26 GB | `mmcblk2` | ✅ 实机：p1 FAT 512 MiB（`boot=UUID=3112-2131`）+ p2 ext4 14.7 GiB（`disk=UUID=ccd94970-…`） |
| 整机启动 | TOC0 → sysboot extlinux → booti → Kodi | — | ✅ **已上机，冷启进 Kodi** |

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
| `minimal` | `./scripts/build_mt linux` | kernel `Image` + 模块 + DTB + `rtw88_8723bs.ko` | 自动发布到 run 级标签 `le-remix-mini-minimal-run<RUN_ID>`；`-latest` 仅人工收录 | run 总时 ≈2 h |
| `full` | `make image` | 完整可刷 `.img.gz`（含上述全部） | 自动发布到 run 级标签 `le-remix-mini-full-run<RUN_ID>`；已验证定稿在 `le-remix-mini-full-latest` | run 总时 ≈5 h |

> 2026-12-31 起 CI 只写 run 级标签（不可变），不再自动删改 `-latest`；`-latest` 只收录经上机验证的定稿（当前 `le-remix-mini-full-latest` = run 52937803627）。

触发：Actions → `build` → `Run workflow`，填 `profile`（`minimal`/`full`）与可选 `le_ref`。full 路线受磁盘探针与 opt-in 门槛保护（遵循 LibreELEC `AGENTS.md` 的"不自主跑全量镜像构建"约定）。

当前基线（2026-12-31 定稿）：

- full：[run 52937803627](https://github.com/Mobius-W/remix-mini-libreelec/actions/runs/52937803627) 成功（5h08m），`.img.gz` 179,524,990 B / sha256 `8b9ebf9a…951e795c`，解压 `.img` 575,668,224 B / sha256 `a9d76145…c9e9fe7edd`，`Image` `b597a328…`，板级 DTB `bd11dbcc…`；[Release](https://github.com/Mobius-W/remix-mini-libreelec/releases/tag/le-remix-mini-full-latest)。**已真机冷启验证**；
- minimal：[run 48849938810](https://github.com/Mobius-W/remix-mini-libreelec/actions/runs/48849938810) 成功，[Release](https://github.com/Mobius-W/remix-mini-libreelec/releases/tag/le-remix-mini-minimal-latest)；
- 引导件：`remix-mini-ums-uboot` [v1.1](https://github.com/Mobius-W/remix-mini-ums-uboot/releases/tag/v1.1) 的 `uboot-toc0-le.bin`（921,021 B，sha256 `d4d4922a…889efbc`）；
- 本地定稿文件夹（LE 镜像 + Armbian 基线 + 引导件 + 校验清单）：`/Users/wcg/Downloads/Armbian/Remix mini/`。

镜像结构（已逐字节核验）：MBR@0；`eGON.BT0`@8 KiB；U-Boot@16 KiB；p1 FAT32 512 MiB@4 MiB = `KERNEL` + `SYSTEM`（squashfs 根文件系统）+ 板级 DTB + `extlinux/extlinux.conf` + `overlays/`（含 `sun50i-a64-pine64-wifi-bt.dtbo`）；p2 ext4 32 MiB@516 MiB = `STORAGE`。`KERNEL`/`SYSTEM` 自带 md5 旁证文件。

## 刷机方法

> [!IMPORTANT]
> **整条引导链已在真机验证。** 设备烧了 secure boot eFuse，BROM **只认原厂签名 TOC0**（eMMC 用户区 8 KiB / SD 卡 sector 16）；LE 镜像 @8 KiB 是自产的标准 `eGON.BT0`（未签名），整镜像写入后 BROM 会拒绝加载。因此必须先用 `uboot-toc0-le.bin`（TOC0 格式、含签名的引导封装）覆盖 eMMC sector 16，再由它 `sysboot` 读 LE 的 `extlinux/extlinux.conf`、`booti` 引导 `KERNEL`。该件 `d4d4922a…` 已验证可冷启进 Kodi。

刷机沿用 Armbian 已实机验证的 UMS 四步法（[remix-mini-armbian](https://github.com/Mobius-W/remix-mini-armbian) + [remix-mini-ums-uboot](https://github.com/Mobius-W/remix-mini-ums-uboot)）：从现有 root 系统（Android 5.1 root 或 Armbian/LE root SSH）写 `uboot-ums-toc0.bin` 到 sector 16 → 冷启出 `UMS disk 0` → `tools/flash_ums_libreelec.sh` 整盘写 LE 镜像并把 `uboot-toc0-le.bin` 覆盖到 LBA16 → 冷启进 LE。

1. ✅ **LE 专用 TOC0 引导件**：`remix-mini-ums-uboot` 的 `configs/remix-mini-le_defconfig` + `.github/workflows/toc0-le.yml` 产出 `uboot-toc0-le.bin`。第一步沿用已验证的 U 盘 `rescue.scr` 逃生口；第二步 `sysboot mmc 1:1 any ${scriptaddr} /extlinux/extlinux.conf` 读 LE 启动脚本，由 pxe_utils 走 `booti`。BL31 补丁在写 `DMA_SEC=0xff` 前先置 `CCU+0x60` bit6（门控）与 `CCU+0x2c0` bit6（释放复位），音频通路由此成立。
2. ✅ **boot 脚本落点与交接已实机成立**：p1 = FAT16 卷标 `LIBREELEC` `@LBA8192`，`/extlinux/extlinux.conf` 为 `LINUX /KERNEL` + `FDT /sun50i-h64-remix-mini.dtb` + `APPEND boot=UUID=3112-2131 disk=UUID=ccd94970-…`。
3. ✅ **整机冷启进桌面**，外设全量实测通过（见上方状态表与 [docs/定稿-20261231.md](docs/定稿-20261231.md)）。

刷机时把四步法里的引导件换成 `uboot-toc0-le.bin`（OS 镜像用本仓库 full 路线的 `.img`/`.img.gz`），其余步骤与 Armbian 相同。逃生口不变：插带 `rescue.scr` 的 U 盘冷启可进 U-Boot 提示符、eMMC 仍可见。逐步命令、回退路径（LE SSH 写回 `uboot-ums-toc0.bin` 或 U 盘 `rescue.scr`）与校验值见 [docs/UMS刷机指南.md](docs/UMS刷机指南.md)。

## 安全边界

不重建签名链、不烧写 `rotpk.bin` 或 eFuse、不写 eMMC 硬件 `boot0`/`boot1`/`boot2`、保持 Jide `burn_key=1` 不变。只使用带 SHA256 校验的产物。**刷机永远是人工步骤**：本仓库 CI 只构建与发布，从不接触设备。

## 文档索引

- [docs/定稿-20261231.md](docs/定稿-20261231.md) —— **权威定稿记录**：产物哈希、release 指针、硬件实测矩阵、根因更正；
- [docs/UMS刷机指南.md](docs/UMS刷机指南.md) —— UMS 刷机/回退逐步命令与校验值（已按定稿更新）；
- [docs/移植对照表.md](docs/移植对照表.md) —— Armbian → LE 移植逐项对照，含 2026-12-31 上机结论汇总；
- [docs/upstream-pc-vs-overlay.diff](docs/upstream-pc-vs-overlay.diff) —— 与上游参照实现的差异；
- [tools/inspect_le_image.sh](tools/inspect_le_image.sh) —— Linux 侧镜像检视（boot 落点 / overlay 生效两问）；
- `overlay/u-boot/remix-mini-le_defconfig` —— LE 版 TOC0 引导件的 defconfig，副本与构建 workflow 在 `remix-mini-ums-uboot` 的 `configs/remix-mini-le_defconfig` 与 `.github/workflows/toc0-le.yml`；
- `overlay/` —— 全部板级改动与工具（`apply_overlay.sh` / `ci_prepare_tree.sh` / `assert_board_dtb.py` / `seed_sources.sh`）。

## 致谢

[LibreELEC.tv](https://github.com/LibreELEC/LibreELEC.tv)、[Armbian build](https://github.com/armbian/build)、[ayufan-pine64/boot-tools](https://github.com/ayufan-pine64/boot-tools)、[r4nd3l/revived_remix_mini_pc](https://github.com/r4nd3l/revived_remix_mini_pc)，以及 Linux sunxi、U-Boot、TF-A 与 Realtek 驱动社区；同作者的 [remix-mini-armbian](https://github.com/Mobius-W/remix-mini-armbian)（实机验证基线）与 [remix-mini-ums-uboot](https://github.com/Mobius-W/remix-mini-ums-uboot)（TOC0 引导链）。

## 支持作者

本 README 内容均由作者的 AI 助手完成。如果这个项目帮到了你，欢迎通过下方二维码支持作者。

![微信收款码](assets/wechat-pay.png)