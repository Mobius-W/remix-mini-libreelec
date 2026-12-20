#!/bin/sh
# Inspect a built LibreELEC image for the Remix mini overlay.
#
# LINUX ONLY.  It needs losetup/mount and a kernel that can read ext4 and
# squashfs; macOS cannot mount either natively, so run this on a Linux host
# (a CI runner, or the WF7000A board over ssh) — not on the Mac.
#
# It answers exactly two questions, and both are open items in this project:
#
#   Q1 (the one that decides whether the board boots):
#       Where does LibreELEC put its boot script, on which partition and which
#       filesystem?  overlay/u-boot/remix-mini-le_defconfig currently GUESSES
#       (ext4/fat x partitions 1..4 x boot.scr|extlinux/boot.scr|boot/boot.scr).
#       This script prints the truth so the guess can be replaced.
#
#   Q2 (the one that decides whether the overlay took effect):
#       Did our patches actually land — board DTB present with the two audio
#       paths enabled, AC200 wired, mainline rtw88_8723bs.ko built?
#
# Usage: inspect_le_image.sh <image.img|image.img.gz> [--rootfs-dir DIR]
#
#   --rootfs-dir  use an already-mounted/extracted rootfs instead of the image
#                 (handy when you only want the Q2 assertions)

set -eu

IMG=${1:-}
[ -n "$IMG" ] || { echo "usage: $0 <image.img[.gz]> [--rootfs-dir DIR]" >&2; exit 2; }

ROOTFS_DIR=""
while [ $# -gt 0 ]; do
	case "$1" in
		--rootfs-dir) ROOTFS_DIR=${2:-}; shift 2 ;;
		*) shift ;;
	esac
done

[ "$(uname -s)" = "Linux" ] || {
	echo "ERROR: this script requires Linux (needs losetup/mount + ext4/squashfs)." >&2
	echo "       Run it on a CI runner or on the WF7000A board, not on macOS." >&2
	exit 1
}

WORK=$(mktemp -d)
trap '
  [ -n "${MNT:-}" ] && umount "$MNT" 2>/dev/null || true
  [ -n "${LOOP:-}" ] && losetup -d "$LOOP" 2>/dev/null || true
  rm -rf "$WORK"
' EXIT INT TERM

# ---- Q1: partition layout -------------------------------------------------
echo "=== Q1: partition layout ==="
RAW="$WORK/image.img"
case "$IMG" in
	*.gz) gzip -dc "$IMG" > "$RAW" ;;
	*)    cp "$IMG" "$RAW" ;;
esac
ls -l "$RAW"

if command -v sfdisk >/dev/null 2>&1; then
	sfdisk -d "$RAW" 2>/dev/null || fdisk -l "$RAW"
else
	fdisk -l "$RAW"
fi

LOOP=$(losetup -fP --show "$RAW") || { echo "ERROR: losetup failed" >&2; exit 1; }
echo
echo "loop device: $LOOP"
lsblk "$LOOP" 2>/dev/null || true

# Try to mount the first partition that looks like a Linux root/boot.
MNT="$WORK/mnt"
mkdir -p "$MNT"
mounted=""
for p in "${LOOP}p1" "${LOOP}p2" "${LOOP}p3" "${LOOP}p4"; do
	[ -b "$p" ] || continue
	if mount -o ro "$p" "$MNT" 2>/dev/null; then
		echo
		echo "=== mounted $p at $MNT ==="
		mounted="$p"
		break
	fi
done

if [ -z "$mounted" ]; then
	echo
	echo "WARNING: no partition mounted read-only; skipping boot-script discovery."
	echo "         (LE may use squashfs+overlay — inspect with 'unsquashfs' instead.)"
else
	echo
	echo "--- boot-script candidates present on $mounted ---"
	for s in boot.scr extlinux/boot.scr boot/boot.scr script.bin script.bin.fex; do
		if [ -e "$MNT/$s" ]; then
			echo "  FOUND  $s  ($(stat -c%s "$MNT/$s" 2>/dev/null || echo '?') bytes)"
		else
			echo "  absent $s"
		fi
	done
	echo
	echo "--- top-level layout of $mounted ---"
	ls -la "$MNT" | head -30
	echo
	echo "--- kernel / dtb locations ---"
	find "$MNT" -maxdepth 3 \( -name 'Image*' -o -name '*.dtb' -o -name 'vmlinuz*' \) 2>/dev/null | head -20
fi

# ---- Q2: did the overlay land? -------------------------------------------
echo
echo "=== Q2: overlay assertions ==="

if [ -z "$ROOTFS_DIR" ] && [ -n "$mounted" ]; then
	ROOTFS_DIR="$MNT"
fi

fail=0
chk() { # chk <description> <condition-already-evaluated>
	if [ "$2" = "0" ]; then echo "  OK   $1"; else echo "  FAIL $1"; fail=$((fail + 1)); fi
}

if [ -n "$ROOTFS_DIR" ] && [ -d "$ROOTFS_DIR" ]; then
	# board DTB
	DTB=$(find "$ROOTFS_DIR" -name 'sun50i-h64-remix-mini.dtb' 2>/dev/null | head -1)
	if [ -n "$DTB" ]; then
		chk "board DTB present: $DTB" 0
		if command -v dtc >/dev/null 2>&1; then
			OUT="$WORK/dtb.dts"
			dtc -I dtb -O dts -o "$OUT" "$DTB" 2>/dev/null && {
				grep -q 'sun50i-a64-hdmi-audio\|allwinner,sun8i-a83t-hdmi-audio' "$OUT" \
					&& chk "HDMI audio node (LE hdmi_sound) compiled in" 0 \
					|| chk "HDMI audio node (LE hdmi_sound) compiled in" 1
				grep -q 'simple-audio-card' "$OUT" \
					&& chk "analog audio card (simple-audio-card) compiled in" 0 \
					|| chk "analog audio card (simple-audio-card) compiled in" 1
				grep -q 'x-powers,ac200' "$OUT" \
					&& chk "AC200 MFD node compiled in" 0 \
					|| chk "AC200 MFD node compiled in" 1
				grep -q 'ethernet-phy-id0044.1400' "$OUT" \
					&& chk "AC200 EPHY (0044.1400) compiled in" 0 \
					|| chk "AC200 EPHY (0044.1400) compiled in" 1
				grep -q 'pwm-clock' "$OUT" \
					&& chk "CKI_24M pwm-clock (R_PWM ch0, 42 ns) compiled in" 0 \
					|| chk "CKI_24M pwm-clock (R_PWM ch0, 42 ns) compiled in" 1
			} || chk "dtc could not decode the DTB" 1
		else
			echo "  SKIP dtc not installed — DTB content not verified"
		fi
	else
		chk "board DTB present" 1
	fi

	# Wi-Fi module: mainline rtw88 only (backport removed 2026-12-19)
	KO=$(find "$ROOTFS_DIR" -name 'rtw88_8723bs.ko' 2>/dev/null | head -1)
	if [ -n "$KO" ]; then
		chk "Wi-Fi module built: $KO" 0
	else
		echo "  FAIL mainline rtw88_8723bs.ko not found"
		fail=$((fail + 1))
	fi

	# kernel config
	KCONF=$(find "$ROOTFS_DIR" -name 'config*' -path '*boot*' 2>/dev/null | head -1)
	[ -z "$KCONF" ] && KCONF=$(find "$ROOTFS_DIR" -name '.config' 2>/dev/null | head -1)
	if [ -n "$KCONF" ] && [ -f "$KCONF" ]; then
		if grep -q '^CONFIG_RTW88_8723BS=m' "$KCONF"; then
			chk "CONFIG_RTW88_8723BS=m in kernel config (mainline)" 0
		else
			chk "no Wi-Fi config (CONFIG_RTW88_8723BS) in kernel config" 1
		fi
		grep -q '^CONFIG_SND_SOC_SUNXI_HDMI=y' "$KCONF" && chk "CONFIG_SND_SOC_SUNXI_HDMI=y" 0 \
			|| chk "CONFIG_SND_SOC_SUNXI_HDMI=y" 1
		grep -q '^CONFIG_MFD_AC200_EPHY_CTL=y' "$KCONF" && chk "CONFIG_MFD_AC200_EPHY_CTL=y" 0 \
			|| chk "CONFIG_MFD_AC200_EPHY_CTL=y" 1
	else
		echo "  SKIP no kernel config found inside the image"
	fi
else
	echo "  SKIP no rootfs available — pass --rootfs-dir DIR to run the Q2 assertions"
fi

echo
if [ "$fail" -eq 0 ]; then
	echo "VERDICT: PASS (all assertions that could run)"
else
	echo "VERDICT: FAIL ($fail assertion(s) failed)"
fi
exit "$fail"