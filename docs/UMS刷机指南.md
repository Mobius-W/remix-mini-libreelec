# Remix mini — LibreELEC UMS 刷机指南（2026-12-31 定稿）

> 建立于 2026-12-30；**2026-12-31 按定稿结果全面更新**（LE full run `52937803627` + `uboot-toc0-le.bin` `d4d4922a…` 已实机冷启验证）。
>
> **旧产物一律作废，禁止再刷**：12-11 full/minimal 镜像（`3d1e4a2d…` / `66bd2ae6…`）与未修 BL31 的 `uboot-toc0-le.bin`（`22cdee75…`、`937caef6…`）已移入 `../.trash-le-prealign-20261230/`。**严禁把独立内核 `Image` 与旧 SYSTEM squashfs 混搭**（vermagic 不匹配会直接导致 Wi-Fi 识别不了）。

## 0. 资源清单

| 资产 | 权威位置 | SHA-256 | 用途 |
|---|---|---|---|
| **LibreELEC full 镜像（解压，刷写输入）** | `/Users/wcg/Downloads/Armbian/Remix mini/LibreELEC-A64.aarch64-13.0-devel-20261231091927-b20f387-remix-mini.img`；工作区 `libreelec-artifacts/full-run52937803627/`（仅 `.img.gz`，解压即得） | `a9d76145fc26aed89ec5f818b04c8fe903abf3d570144d24e13ba5c9e9fe7edd`（575,668,224 B） | 整盘 dd 写入 eMMC（同源 KERNEL + SYSTEM + DTB） |
| **LibreELEC full 镜像（压缩，发布原件）** | 同上 `.img.gz`；Release `le-remix-mini-full-latest` | `8b9ebf9ab8f548e91fc4e86cacd3f1239ad3df9147ba568c4e462908951e795c`（179,524,990 B） | 存档 / 分发 |
| **LE TOC0 引导件** | `/Users/wcg/Downloads/Armbian/Remix mini/uboot-toc0-le.bin`；工作区 `libreelec-artifacts/toc0-le-uboot/`；Release `remix-mini-ums-uboot` `v1.1` | `d4d4922a2791fe35777163c3fd90788c9884a76ac9e0267d66d493f6e889efbc`（921,021 B） | 覆盖 eMMC LBA16；BL31 先置 `CCU+0x60` bit6（门控）+ `CCU+0x2c0` bit6（释放 DMA 复位）→ `dsb` → `DMA_SEC=0xff`；BOOTCOMMAND 走 sysboot extlinux.conf |
| **UMS TOC0 引导件** | 本地定稿文件夹 / `ums-build/`；Release `v1.1`（v1.0 同值） | `794ffc4c35f66c1fe342885bae2d2358296c911c579421d186589fbe83a92ea6`（904,509 B） | 阶段 A：从现有 root 系统写入，暴露 eMMC 为 UMS disk 0 |
| **Armbian TOC0-DTB 引导件** | 同上 | `dcc7d2115f2d9f600c5ca1490b5890c6c515a1fb83c5bc2c7d0a35965570d03b`（921,021 B，Release `v1.2`，2027-01-01 重编 v2 BL31） | 回退：刷回 Armbian 时覆盖 LBA16 |
| **Armbian 镜像（基线）** | `/Users/wcg/Downloads/Armbian/Remix mini/Armbian-unofficial_27.02.0-trunk_Remix-mini_trixie_current_6.18.64_minimal.img.zst`；Release `remix-mini-armbian` `armbian-baseline-20261207` | `e59974fc4ad1e26e5cc76c27b512229a5a24e7090d35e9d865f78367cd07cde4`（732,013,156 B） | 回退目标 |
| **刷机脚本（LE）** | `tools/flash_ums_libreelec.sh` | — | 阶段 B：整盘写 LE + TOC0-LE 覆盖 LBA16（`EXPECT_BOOT_SHA256` 默认即 `d4d4922a…`） |
| **刷机脚本（Armbian）** | `tools/flash_armbian_macos.sh` | — | 回退：整盘写 Armbian + TOC0-DTB 覆盖 LBA16 |
| **阶段 A 脚本** | `ums-build/tools/write_ums_android.sh` | — | 从 Android 5.1 root 写 UMS TOC0 |

> 校验清单：`/Users/wcg/Downloads/Armbian/Remix mini/SHA256SUMS-定稿-20261231.txt`（6 项：LE `.img`/`.img.gz`、三个引导件、Armbian `.zst`）。

## 1. 刷入 LibreELEC 的完整步骤

### 阶段 A：让 eMMC 暴露为 UMS disk 0

**前提**：设备当前跑 Android 5.1（已 root）或 Armbian/LE（已 root SSH）。

从 Android 5.1 root：
```sh
cd /Volumes/HDD/Project/HomeDev/Armbian/RemixMini/ums-build
export ANDROID_SERIAL=<你的设备序列号>
bash tools/write_ums_android.sh /path/to/uboot-ums-toc0.bin
```

从 Armbian / LibreELEC root（SSH）：
```sh
scp "/Users/wcg/Downloads/Armbian/Remix mini/uboot-ums-toc0.bin" root@<设备IP>:/storage/
ssh root@<设备IP> 'dd if=/storage/uboot-ums-toc0.bin of=/dev/mmcblk2 bs=512 seek=16 conv=notrunc && sync'
```

**写完后**：断电，拔 OTG，重新接 OTG 到 Mac，再上电。Mac 应出现 `UMS disk 0`（15,634,268,160 B）。

### 阶段 B：整盘写入 LibreELEC + TOC0-LE 引导件

```sh
D="/Users/wcg/Downloads/Armbian/Remix mini"
ROOT=/Volumes/HDD/Project/HomeDev/Armbian/RemixMini

IMG="$D/LibreELEC-A64.aarch64-13.0-devel-20261231091927-b20f387-remix-mini.img"
shasum -a 256 "$IMG"
# 必须 = a9d76145fc26aed89ec5f818b04c8fe903abf3d570144d24e13ba5c9e9fe7edd

diskutil list | grep "UMS disk 0"        # 假设是 /dev/disk9

sudo DISK=/dev/disk9 RAW=/dev/rdisk9 \
  IMG="$IMG" \
  EXPECT_SHA256=a9d76145fc26aed89ec5f818b04c8fe903abf3d570144d24e13ba5c9e9fe7edd \
  BOOT="$D/uboot-toc0-le.bin" \
  bash "$ROOT/tools/flash_ums_libreelec.sh"
# 脚本：校验镜像 SHA → 校验 TOC0-LE SHA → 确认 UMS 盘身份 → 整盘 dd → 回读校验 → TOC0-LE 覆盖 LBA16 → 回读校验
```

**写完后**：断电，拔 OTG，接 HDMI + 网线（AC200），上电。应进 LibreELEC。**已实机验证可进 Kodi，外设全通过。**

## 2. 回退路径：从 LE 刷回 Armbian（不需要 Android 跳板）

**结论：可以。** 阶段 A 写入的 `uboot-ums-toc0.bin` 与操作系统无关，只要 LBA16 是它，冷启就出 UMS disk 0。LE 刷入后 LBA16 是 `uboot-toc0-le.bin`（BOOTCOMMAND 走 sysboot，不暴露 UMS）。

- **路径 1（推荐）**：从 LE SSH 把 `uboot-ums-toc0.bin` dd 回 `/dev/mmcblk2` sector16 → 冷启出 UMS → 用 `flash_armbian_macos.sh` 写 Armbian + `uboot-toc0-dtb.bin`。
- **路径 2（保底）**：LE 起不来时用 U 盘 `rescue.scr` 冷启进 U-Boot 提示符（LE TOC0 引导件第一步 `usb start; fatload usb 0:1 … rescue.scr; source` 与 Armbian 引导件逐字节相同），eMMC 仍可见，可从 U-Boot 直接写 sector16。
- **路径 3（最后手段）**：Android 5.1 线刷（PhoenixSuit/PhoenixUSBPro）恢复原厂。

```sh
# 1) 从 LE 写 UMS TOC0 到 sector16
scp "$D/uboot-ums-toc0.bin" root@<LE-IP>:/storage/
ssh root@<LE-IP> 'dd if=/storage/uboot-ums-toc0.bin of=/dev/mmcblk2 bs=512 seek=16 conv=notrunc && sync'
# 2) 断电冷启 → Mac 出 UMS disk 0
# 3) 整盘写 Armbian + TOC0-DTB（Armbian .zst 需先解压为 .img）
zstd -d "$D/Armbian-unofficial_27.02.0-trunk_Remix-mini_trixie_current_6.18.64_minimal.img.zst" -o /tmp/armbian-baseline.img
# 解压后 .img SHA 见 armbian-dist/47509821078/SHA256SUMS（c866a1f2…）
sudo DISK=/dev/disk9 RAW=/dev/rdisk9 \
  IMG=/tmp/armbian-baseline.img EXPECT_SHA256=c866a1f21faf58cf7a8071cb4e23d6cc79f6d1bde30a8256e67b941d4612cc10 \
  EXPECT_BOOT_SHA256=dcc7d2115f2d9f600c5ca1490b5890c6c515a1fb83c5bc2c7d0a35965570d03b \
  bash "$ROOT/tools/flash_armbian_macos.sh"
```

## 3. 验证状态（2026-12-31 全部通过，原"未证项"已关闭）

| 项 | 状态 | 证据 / 说明 |
|---|---|---|
| TOC0-LE 的 `sysboot → booti` 交接 | ✅ 已上机 | 冷启进 Kodi |
| busybox init 用 `disk=UUID` 挂 STORAGE | ✅ 已上机 | `extlinux.conf` `boot=UUID=3112-2131` / `disk=UUID=ccd94970-…`，系统正常运行 |
| AC200 有线网 | ✅ 已上机 | `eth0` 100 Mb/s 收发正常 |
| 3.5 mm 模拟音频 | ✅ 已上机 | card1，`aplay -D hw:1,0` rc=0 |
| HDMI 音频 | ✅ 已上机 | card0，`aplay -D hw:0,0` rc=0；`DMA_SEC=0xFF`、IRQ 15 持续增长 |
| Wi-Fi RTL8723BS（rtw88） | ✅ 已上机 | `wlan0` 上线并获取 IP、ping 通 |
| 蓝牙 | ✅ 已上机 | `hci0` UP RUNNING，固件已加载 |
| H.264 硬解 / 显示 | ✅ 已上机 | Kodi `CDVDVideoCodecDRMPRIME` H.264；HDMI-A-1 1920×1080 |
| 红外 / USB / RTC | ✅ 已上机 | rc0/input4、lefant 遥控器、`/dev/rtc0` |

完整证据矩阵见 [定稿-20261231.md](定稿-20261231.md)。逃生口不变：U 盘 `rescue.scr` 冷启动可进 U-Boot 提示符，eMMC 仍可见。

## 4. 快速参考

```sh
D="/Users/wcg/Downloads/Armbian/Remix mini"
ROOT=/Volumes/HDD/Project/HomeDev/Armbian/RemixMini

# LE 镜像（解压）
LE_IMG="$D/LibreELEC-A64.aarch64-13.0-devel-20261231091927-b20f387-remix-mini.img"
LE_SHA=a9d76145fc26aed89ec5f818b04c8fe903abf3d570144d24e13ba5c9e9fe7edd
# LE 镜像（压缩原件）
LE_GZ="$D/LibreELEC-A64.aarch64-13.0-devel-20261231091927-b20f387-remix-mini.img.gz"
LE_GZ_SHA=8b9ebf9ab8f548e91fc4e86cacd3f1239ad3df9147ba568c4e462908951e795c

# LE TOC0 引导件
LE_TOC0="$D/uboot-toc0-le.bin"
LE_TOC0_SHA=d4d4922a2791fe35777163c3fd90788c9884a76ac9e0267d66d493f6e889efbc

# UMS TOC0 引导件（阶段 A）
UMS_TOC0="$D/uboot-ums-toc0.bin"
UMS_TOC0_SHA=794ffc4c35f66c1fe342885bae2d2358296c911c579421d186589fbe83a92ea6

# Armbian TOC0-DTB 引导件（回退）
ARM_TOC0="$D/uboot-toc0-dtb.bin"
ARM_TOC0_SHA=dcc7d2115f2d9f600c5ca1490b5890c6c515a1fb83c5bc2c7d0a35965570d03b

# Armbian 基线（zst）
ARM_ZST="$D/Armbian-unofficial_27.02.0-trunk_Remix-mini_trixie_current_6.18.64_minimal.img.zst"
ARM_ZST_SHA=e59974fc4ad1e26e5cc76c27b512229a5a24e7090d35e9d865f78367cd07cde4
# 解压后 .img
ARM_IMG_SHA=c866a1f21faf58cf7a8071cb4e23d6cc79f6d1bde30a8256e67b941d4612cc10
```
