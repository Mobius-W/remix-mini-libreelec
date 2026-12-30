#!/bin/bash
# Assert the kernel .config carries every hardware-enabling symbol proved on
# the Armbian 6.18.64 minimal baseline (plus LE's mainline Wi-Fi/HDMI idiom).
#
# Single source of truth for both build.yml and kernel-proof.yml so the two
# routes cannot drift apart.  Usage: assert_kernel_config.sh <path-to-.config>

set -euo pipefail

CONF=${1:?usage: assert_kernel_config.sh <path-to-.config>}
[ -f "$CONF" ] || { echo "FAIL: no kernel .config at $CONF"; exit 1; }

echo "== Assert Armbian-parity kernel config: $CONF =="

# Required =y (builtin) or =m: (symbol, expected exact value or 'y|m').
# Differences from Armbian are called out in docs/Armbian内核对照-20261230.md:
#   * Wi-Fi uses LE's mainline rtw88_8723bs.ko (Armbian: staging rtl8723bs)
#   * HDMI audio uses LE's sunxi-hdmi machine driver (Armbian: sun9i-hdmi-audio)
#   * AC200 EPHY uses LE's ephy-ctl clock/reset provider (Armbian: ACx00 package)
check_set() {
	local sym=$1 val=$2 cur
	cur=$(sed -n "s/^${sym}=//p" "$CONF" | head -1)
	if [ "$val" = "y|m" ]; then
		case "$cur" in y|m) ;; *) echo "FAIL: $sym=$cur, expected y or m"; exit 1 ;; esac
	elif [ "$cur" != "$val" ]; then
		echo "FAIL: $sym=$cur, expected $val"
		exit 1
	fi
	echo "  ok: $sym=$cur"
}

# AC200 MFD + EPHY control + clock/reset provider (9001 creates the MFD cell)
for s in CONFIG_MFD_AC200 CONFIG_MFD_AC200_EPHY_CTL CONFIG_AC200_PHY \
         CONFIG_XPOWERS_ACX00_PHY CONFIG_COMMON_CLK_PWM CONFIG_PWM_SUN4I \
         CONFIG_CMA CONFIG_DMA_SUN6I CONFIG_SND_SUN8I_CODEC \
         CONFIG_SND_SUN8I_CODEC_ANALOG CONFIG_SND_SUN4I_I2S \
         CONFIG_SND_SIMPLE_CARD CONFIG_SND_SOC_SUNXI_HDMI \
         CONFIG_DRM_DW_HDMI_I2S_AUDIO CONFIG_VIDEO_SUNXI_CEDRUS \
         CONFIG_DRM_SUN4I CONFIG_MMC_SUNXI CONFIG_SUNXI_RSB \
         CONFIG_MFD_AXP20X_RSB CONFIG_PWRSEQ_SIMPLE; do
	check_set "$s" y
done

check_set CONFIG_PWM y
check_set CONFIG_RTW88_8723BS m

# CMA fallback must never be smaller than the Armbian-proven 320 MiB DTB pool
cma=$(sed -n 's/^CONFIG_CMA_SIZE_MBYTES=//p' "$CONF" | head -1)
[ -n "$cma" ] && [ "$cma" -ge 320 ] || {
	echo "FAIL: CONFIG_CMA_SIZE_MBYTES=$cma, expected >= 320"; exit 1; }
echo "  ok: CONFIG_CMA_SIZE_MBYTES=$cma (>= 320)"

echo "Armbian-parity kernel config: PASS"
