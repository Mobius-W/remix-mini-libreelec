# Remix mini — LibreELEC UMS 刷机指南

> 建立于 2026-12-30；2026-12-30 17:55 重编对齐后更新。本文档补齐从 Android 5.1 / Armbian 刷入 LibreELEC 的完整资源链，并审计回退路径。
>
> **⚠️ 旧产物已隔离**：12-11 的 full/minimal 镜像与未修 BL31 的 `uboot-toc0-le.bin`（`22cdee75…`）已移入 `../.trash-le-prealign-20261230/`，**禁止再刷**。新权威镜像来自重编后的 `build-le-remix-mini` full 路线（与 Armbian 6.18.64 成功内核完成对照，见 `docs/Armbian内核对照-20261230.md`）；**严禁把独立内核 Image 与旧 SYSTEM squashfs 混搭**（vermagic 不匹配会直接导致 WiFi 识别不了）。

## 0. 资源清单（除镜像外还需要什么）

| 资产 | 权威位置 | SHA256 | 用途 |
|---|---|---|---|
| **LibreELEC full 镜像** | `libreelec-artifacts/full-run52725153767/LibreELEC-A64.aarch64-*.img`（CI 完成后回填实际文件名） | 以该目录 `SHA256SUMS` 为准 | 整盘 dd 写入 eMMC（同源 KERNEL + SYSTEM + DTB） |
| **LE TOC0 引导件** | `libreelec-artifacts/toc0-le-uboot/uboot-toc0-le.bin` | `d4d4922a2791fe35777163c3fd90788c9884a76ac9e0267d66d493f6e889efbc` | BL31 修 DMA 门控+复位后再写 `DMA_SEC=0xff`（`CCU+0x60 bit6` \| `CCU+0x2c0 bit6` → dsb → `DMA_SEC=0xff`，2026-12-31 实测 `DMA_SEC=0xFF`、双声卡 `aplay` rc=0、IRQ 15 增长）；覆盖 eMMC LBA16，BOOTCOMMAND 走 sysboot extlinux.conf |
| **UMS TOC0 引导件** | `ums-build/` release v1.0 / `armbian-dist/bootloaders/verified-release/uboot-ums-toc0.bin` | `794ffc4c35f66c1fe342885bae2d2358296c911c579421d186589fbe83a92ea6` | 阶段 A：从 Android/Armbian 写入，暴露 eMMC 为 UMS disk 0 |
| **Armbian TOC0-DTB 引导件** | `ums-build/` release v1.0 / `armbian-dist/bootloaders/verified-release/uboot-toc0-dtb.bin` | `3319177bae410fafa164264af06438f822119eb51eef3d98c9f9929fc7b95fad` | 回退：刷回 Armbian 时覆盖 LBA16 |
| **Armbian 镜像** | `armbian-dist/47509821078/Armbian-unofficial_27.02.0-trunk_Remix-mini_trixie_current_6.18.64_minimal.img` | 见该目录 SHA256SUMS | 回退目标 |
| **刷机脚本（LE）** | `tools/flash_ums_libreelec.sh` | — | 阶段 B：整盘写 LE + TOC0-LE 覆盖 LBA16 |
| **刷机脚本（Armbian）** | `tools/flash_armbian_macos.sh` | — | 回退：整盘写 Armbian + TOC0-DTB 覆盖 LBA16 |
| **阶段 A 脚本** | `ums-build/tools/write_ums_android.sh` | — | 从 Android 5.1 root 写 UMS TOC0 |

**镜像**：LE 镜像已解压为 `.img`（549 MB），SHA256 `3d1e4a2dfc4b6a90de97165851d753575273bc9132d70a70259582bf87b4c645`。原始 `.img.gz`（171 MB）保留作为备份，SHA256 `66bd2ae622be4ac86dbbf5c7cc9bdd82d6e94a26aa37596eb92c50beccced714`。

## 1. 刷入 LibreELEC 的完整步骤

### 阶段 A：让 eMMC 暴露为 UMS disk 0

**前提**：设备当前跑 Android 5.1（已 root）或 Armbian（已 root SSH）。

#### 从 Android 5.1 root：
```sh
cd /Volumes/HDD/Project/HomeDev/Armbian/RemixMini/ums-build
export ANDROID_SERIAL=<你的设备序列号>
bash tools/write_ums_android.sh /path/to/uboot-ums-toc0.bin
# 脚本会校验 SHA、备份 LBA0、要求输入 WRITE-REMIX-MINI-UMS，然后写 sector16
```

#### 从 Armbian root（SSH）：
```sh
# 把 uboot-ums-toc0.bin scp 到设备 /root/
scp uboot-ums-toc0.bin root@<设备IP>:/root/
# SSH 进去，dd 写 sector16
ssh root@<设备IP> 'dd if=/root/uboot-ums-toc0.bin of=/dev/mmcblk2 bs=512 seek=16 conv=notrunc && sync'
```

**写完后**：断电，拔 OTG，重新接 OTG 到 Mac，再上电。Mac 应出现 `UMS disk 0`（约 15.6 GB）。

### 阶段 B：整盘写入 LibreELEC + TOC0-LE 引导件

```sh
cd /Volumes/HDD/Project/HomeDev/Armbian/RemixMini

# 1. 取新产物（CI run 52725153767 完成后从 Release le-remix-mini-full-latest 或 artifact 下载）
IMG=$(ls libreelec-artifacts/full-run52725153767/LibreELEC-A64.aarch64-*.img | head -1)
EXPECT_SHA256=$(grep " $(basename "$IMG")$" libreelec-artifacts/full-run52725153767/SHA256SUMS | cut -d' ' -f1)
shasum -a 256 "$IMG"
# 必须与 EXPECT_SHA256 一致

# 2. 确认 UMS 盘号
diskutil list | grep "UMS disk 0"
# 假设是 /dev/disk9

# 3. 刷机（需要 sudo，显式指定盘号）
sudo DISK=/dev/disk9 RAW=/dev/rdisk9 \
  IMG="$IMG" EXPECT_SHA256="$EXPECT_SHA256" \
  bash tools/flash_ums_libreelec.sh

# 脚本会：校验镜像 SHA → 校验 TOC0-LE SHA → 确认 UMS 盘身份 → 整盘 dd → 回读校验 → TOC0-LE 覆盖 LBA16 → 回读校验
```

**写完后**：断电，拔 OTG，接 HDMI + 网线（AC200），上电。应进 LibreELEC。

## 2. 回退路径审计：能否从 LE 刷回 Armbian？

### 结论：**可以，不需要 Android 5.1 做跳板。**

**证据链**：

1. **UMS 路线的本质**：阶段 A 写入的 `uboot-ums-toc0.bin` 的 BOOTCOMMAND 是 `ums 0 mmc 1`，它把 eMMC 暴露为 USB mass storage。这个引导件**与操作系统无关** —— 只要 LBA16 是它，冷启就出 UMS disk 0。

2. **LE 刷入后 LBA16 是什么**：阶段 B 的 `flash_ums_libreelec.sh` 最后一步用 `uboot-toc0-le.bin` 覆盖 LBA16。这个引导件的 BOOTCOMMAND 是 sysboot extlinux.conf，**不再暴露 UMS**。

3. **回退怎么做**：
   - **路径 1（推荐）**：从 LibreELEC 内部 SSH（LE 默认开 SSH，root/libreelec），直接 dd 写 `uboot-ums-toc0.bin` 到 `/dev/mmcblk2` sector16。LE 内核有 `CONFIG_MMC_SUNXI`，设备节点是 `/dev/mmcblk2`（与 Armbian 相同）。
     ```sh
     # SSH 进 LE 后
     scp uboot-ums-toc0.bin root@<LE-IP>:/root/
     ssh root@<LE-IP> 'dd if=/root/uboot-ums-toc0.bin of=/dev/mmcblk2 bs=512 seek=16 conv=notrunc && sync'
     # 断电冷启 → UMS disk 0 出现 → 阶段 B 刷 Armbian
     ```
   - **路径 2（保底）**：如果 LE 没起来（HDMI 无输出、网络不通），用 **U 盘 rescue.scr** 冷启。LE TOC0 引导件的 BOOTCOMMAND 第一步就是 `usb start; if fatload usb 0:1 ${loadaddr} rescue.scr; then source ${loadaddr}; fi`，与已验证的 Armbian 引导件逐字节相同。U 盘上有 `rescue.scr` 就能进 U-Boot 提示符，eMMC 仍可见，可以从 U-Boot 直接写 sector16。
   - **路径 3（最后手段）**：Android 5.1 线刷。如果上面两条都失败（比如 LBA16 被写坏、BROM 都进不去），才需要 PhoenixSuit/PhoenixUSBPro 线刷 Android 5.1 恢复原厂，再走阶段 A。

4. **为什么不需要 Android 5.1 做跳板**：
   - `ums-build/README.md` 明确记录："eMMC 用户区 LBA16 可从 **Android 5.1 root** 或 **Armbian root** 任一环境直接写入，两条路径都实测成功刷机"。
   - LibreELEC 同样是 Linux，有 root SSH、有 `/dev/mmcblk2`、有 `dd` —— 写 sector16 的能力与 Armbian 完全等价。
   - 唯一的前提是 **LE 能启动且 SSH 可达**。如果 LE 镜像本身有问题（比如 sysboot 交接失败），走路径 2（U 盘 rescue.scr）或路径 3（线刷 Android）。

### 回退到 Armbian 的完整步骤

```sh
# 1. 从 LE SSH 进去，写 UMS TOC0 到 sector16
scp ums-build/release/uboot-ums-toc0.bin root@<LE-IP>:/root/
ssh root@<LE-IP> 'dd if=/root/uboot-ums-toc0.bin of=/dev/mmcblk2 bs=512 seek=16 conv=notrunc && sync'

# 2. 断电冷启 → Mac 出 UMS disk 0

# 3. 整盘写 Armbian + TOC0-DTB
sudo DISK=/dev/disk9 RAW=/dev/rdisk9 \
  IMG=armbian-dist/47509821078/Armbian-unofficial_27.02.0-trunk_Remix-mini_trixie_current_6.18.64_minimal.img \
  EXPECT_SHA256=<见 armbian-dist/47509821078/SHA256SUMS> \
  EXPECT_BOOT_SHA256=3319177bae410fafa164264af06438f822119eb51eef3d98c9f9929fc7b95fad \
  bash tools/flash_armbian_macos.sh
```

## 3. 未证项与风险（诚实边界）

| 项 | 状态 | 影响 | 兜底 |
|---|---|---|---|
| LE TOC0 引导件的 sysboot→booti 交接 | ⚠️ 静态实测（离线解析镜像确认 extlinux.conf 存在），**未上机** | 如果 sysboot 不工作，LE 不启动 | U 盘 rescue.scr 冷启进 U-Boot，eMMC 仍暴露 |
| LE 镜像的 busybox init 用 `disk=UUID` 挂 STORAGE | ⚠️ 未上机 | 如果挂不上，LE 可能掉进 initramfs shell | 同上 |
| AC200 有线网在 LE 上通 | ⚠️ DTS 写法与上游同构，未实测 | 网络不通则 SSH 不可达 | HDMI + 键盘本地操作，或走路径 2/3 |
| HDMI 音频 | ❌ LE 用 `hdmi_sound`，本板零实测 | 无声 | 3.5 mm 耳机口（已验证） |
| Wi-Fi RTL8723BS | ⚠️ 编译已证（rtw88_8723bs.ko 在 modules-list.txt），未上机 | 无线不可用 | 有线网（AC200） |

**核心结论**：刷入 LE 的风险是**可恢复的** —— 引导件第一步与已验证的 Armbian 引导件逐字节相同（U 盘 rescue.scr），即使 LE 交接写错，插 U 盘冷启动仍能进 U-Boot 提示符、eMMC 仍可见。回退到 Armbian 不需要 Android 5.1 做跳板，从 LE 内部 SSH 直接写 sector16 即可（与 Armbian 等价）。

## 4. 快速参考

```sh
# 资源根目录
ROOT=/Volumes/HDD/Project/HomeDev/Armbian/RemixMini

# LE 镜像（已解压）
LE_IMG=$ROOT/libreelec-artifacts/full-run48849633843/LibreELEC-A64.aarch64-13.0-devel-20261211184445-b20f387-remix-mini.img
LE_SHA=3d1e4a2dfc4b6a90de97165851d753575273bc9132d70a70259582bf87b4c645

# LE TOC0 引导件
LE_TOC0=$ROOT/libreelec-artifacts/toc0-le-uboot/uboot-toc0-le.bin
LE_TOC0_SHA=d4d4922a2791fe35777163c3fd90788c9884a76ac9e0267d66d493f6e889efbc

# UMS TOC0 引导件（阶段 A）
UMS_TOC0=$ROOT/armbian-dist/bootloaders/verified-release/uboot-ums-toc0.bin
UMS_TOC0_SHA=794ffc4c35f66c1fe342885bae2d2358296c911c579421d186589fbe83a92ea6

# Armbian TOC0-DTB 引导件（回退）
ARM_TOC0=$ROOT/armbian-dist/bootloaders/verified-release/uboot-toc0-dtb.bin
ARM_TOC0_SHA=3319177bae410fafa164264af06438f822119eb51eef3d98c9f9929fc7b95fad

# Armbian 镜像（回退）
ARM_IMG=$ROOT/armbian-dist/47509821078/Armbian-unofficial_27.02.0-trunk_Remix-mini_trixie_current_6.18.64_minimal.img
ARM_SHA=c866a1f21faf58cf7a8071cb4e23d6cc79f6d1bde30a8256e67b941d4612cc10
```