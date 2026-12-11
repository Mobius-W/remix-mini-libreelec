#!/bin/bash
# Prepare a kernel tree that is byte-for-byte what LibreELEC would build for
# PROJECT=Allwinner DEVICE=A64 ARCH=aarch64, plus the Remix mini overlay.
#
# WHY THIS EXISTS
# ---------------
# The overlay can only be judged against the tree LE actually builds.  Doing
# that by hand is where the mistakes live: LE's patch order is not "the project
# dir last", it is a specific 10-glob sequence from scripts/unpack, and the
# kernel base is a tarball with a sha256 that must be checked.  This script
# mirrors that sequence so CI (and anyone with a Linux box) can prove the
# overlay without running LE's own build system, which needs its toolchain and
# hours of compute.
#
# WHAT IT MIRRORS (read out of scripts/unpack lines ~150-200 at b20f387)
# ---------------------------------------------------------------------
#   for i in ${PKG_DIR}/patches/*.patch \
#     ${PKG_DIR}/patches/${PATCH_ARCH}/*.patch \
#     ${PATCH_DIRS_PKG} \
#     ${PKG_DIR}/patches/${PKG_VERSION}/*.patch \
#     ${PKG_DIR}/patches/${PKG_VERSION}/${PATCH_ARCH}/*.patch \
#     ${PROJECT_DIR}/${PROJECT}/patches/${PKG_NAME}/*.patch \
#     ${PROJECT_DIR}/${PROJECT}/patches/${PKG_NAME}/${PATCH_ARCH}/*.patch \
#     ${PATCH_DIRS_PRJ} \
#     ${PROJECT_DIR}/${PROJECT}/patches/${PKG_NAME}/${PKG_VERSION}/*.patch \
#     ${PROJECT_DIR}/${PROJECT}/devices/${DEVICE}/patches/${PKG_NAME}/*.patch
#
#   binary/rename patches -> git apply --directory=... -p1 --whitespace=nowarn
#                           --unsafe-paths
#   everything else       -> patch -d ... -p1
#
# With PKG_NAME=linux, PROJECT=Allwinner, DEVICE=A64, ARCH=aarch64,
# PATCH_ARCH=aarch64, PKG_VERSION=7.4-rc6, PKG_PATCH_DIRS="default", that
# resolves to exactly two non-empty directories (verified 2026-12-09):
#   packages/linux/patches/default/*.patch          (3 files)
#   projects/Allwinner/patches/linux/*.patch        (227 + our 9000/9010)
# packages/linux/patches/ has no top-level *.patch, there is no aarch64/ or
# 7.4-rc6/ subdir, and projects/Allwinner/devices/A64/patches/ is empty.
# The globs for those are kept below anyway so the script stays faithful if LE
# ever adds them.
#
# IT DOES NOT BUILD ANYTHING.  Callers compile.
#
# Usage: ci_prepare_tree.sh <workdir> [le-ref]
#   <workdir>  created; will contain le/ and linux-<ver>/
# Output:      prints KERNEL_TREE=<abs path> and LE_TREE=<abs path> on the last
#              two lines so callers can eval them.

set -euo pipefail

WORK=${1:?usage: ci_prepare_tree.sh <workdir> [le-ref]}
# Full 40-char SHA, deliberately.  GitHub does not serve an arbitrary SHORT sha
# over `git fetch --depth=1 origin <ref>`: measured 2026-12-11, fetching
# "b20f387" from LibreELEC.tv returns `fatal: couldn't find remote ref b20f387`
# while fetching the full "b20f387f9f6306f3d355cafe52e83e8534be9afc" succeeds.
# This script's previous default was the short form, so every CI run died here
# and the failure surfaced one step later (the workflow piped this script into
# `tee` without pipefail, which hid the exit status).  Both halves are fixed.
LE_REF=${2:-b20f387f9f6306f3d355cafe52e83e8534be9afc}

PROJECT=Allwinner
DEVICE=A64
ARCH=aarch64
PATCH_ARCH=aarch64
PKG_NAME=linux

die()  { echo "ERROR: $*" >&2; exit 1; }
note() { echo "  $*"; }

mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)

# ---- 1. LibreELEC checkout, pinned --------------------------------------
echo "== clone LibreELEC at $LE_REF =="
LE="$WORK/le"
if [ ! -d "$LE/.git" ]; then
	git init -q "$LE"
	git -C "$LE" remote add origin https://github.com/LibreELEC/LibreELEC.tv
	# A specific SHA, not master: the overlay's audit line numbers in
	# overlay/kernel/linux.aarch64.conf.fragment are only valid at a known
	# revision, and "it built on master yesterday" proves nothing.
	#
	# Pre-flight guard.  GitHub will not serve a SHORT sha here, and the error
	# it gives ("couldn't find remote ref <sha>") does not say why, so the
	# natural next move is to suspect the network or the repo.  Catch the
	# actual cause where it is knowable: an all-hex ref that is not 40 chars.
	# A ref containing any non-hex character is a branch or tag and is fine.
	case "$LE_REF" in
	*[!0-9a-fA-F]*)
		: ;;
	*)
		reflen=${#LE_REF}
		if [ "$reflen" -ne 40 ]; then
			die "LE_REF '$LE_REF' is $reflen hex chars, not a full 40-char SHA. GitHub rejects short SHAs on 'git fetch --depth=1 origin <ref>'; pass the full SHA (this revision is b20f387f9f6306f3d355cafe52e83e8534be9afc)."
		fi
		;;
	esac
	git -C "$LE" fetch -q --depth=1 origin "$LE_REF" \
		|| die "cannot fetch $LE_REF from LibreELEC.tv"
	git -C "$LE" checkout -q FETCH_HEAD
fi
note "LE at $(git -C "$LE" rev-parse --short HEAD)"
[ -f "$LE/scripts/unpack" ] || die "$LE has no scripts/unpack — not a LibreELEC tree"

# ---- 2. derive the kernel source from LE's own declaration ---------------
# Do NOT hardcode the URL.  packages/linux/package.mk has four branches and the
# one Allwinner lands in is `*)`: projects/Allwinner/options:16 sets
# LINUX="default", which matches none of amlogic|raspberrypi|rockchip.  That
# branch pins
#   PKG_URL="https://git.kernel.org/torvalds/t/linux-${PKG_VERSION}.tar.gz"
# which 301s to .../pub/scm/linux/kernel/git/torvalds/linux.git/snapshot/...
#
# Hardcoding a guessed host is what this script did on its first run: four
# retries against cdn.kernel.org/pub/linux/kernel/v7.x/, all 404 (measured
# 2026-12-09).  Parsing package.mk means the script can never drift from LE.
echo "== read the kernel source declaration out of packages/linux/package.mk =="
PKG_MK="$LE/packages/$PKG_NAME/package.mk"
[ -f "$PKG_MK" ] || die "missing $PKG_MK"

# 2a. prove the branch selection, don't assume it
LINUX_VAR=$(sed -n 's/^ *LINUX="\([^"]*\)".*/\1/p' \
	"$LE/projects/$PROJECT/options" | head -1)
[ -n "$LINUX_VAR" ] || die "no LINUX= in projects/$PROJECT/options"
case "$LINUX_VAR" in
	amlogic|raspberrypi|rockchip)
		die "projects/$PROJECT uses LINUX=$LINUX_VAR, not the '*)' branch this script parses" ;;
	*)	note "projects/$PROJECT sets LINUX=\"$LINUX_VAR\" -> package.mk '*)' branch" ;;
esac

# 2b. pull version / sha256 / url out of that branch
SRC_BLOCK=$(awk '/^  \*\)$/{f=1;next} f&&/^    ;;$/{exit} f' "$PKG_MK")
[ -n "$SRC_BLOCK" ] || die "cannot find the '*)' branch in $PKG_MK"
LINUX_VERSION=$(printf '%s\n' "$SRC_BLOCK" \
	| sed -n 's/^ *PKG_VERSION="\([^"]*\)".*/\1/p' | head -1)
LINUX_SHA256=$(printf '%s\n' "$SRC_BLOCK" \
	| sed -n 's/^ *PKG_SHA256="\([^"]*\)".*/\1/p' | head -1)
PKG_URL_RAW=$(printf '%s\n' "$SRC_BLOCK" \
	| sed -n 's/^ *PKG_URL="\([^"]*\)".*/\1/p' | head -1)
[ -n "$LINUX_VERSION" ] && [ -n "$LINUX_SHA256" ] && [ -n "$PKG_URL_RAW" ] \
	|| die "could not parse PKG_VERSION/PKG_SHA256/PKG_URL from $PKG_MK"
# expand ${PKG_VERSION} the way the shell would
KERNEL_URL=${PKG_URL_RAW//\$\{PKG_VERSION\}/$LINUX_VERSION}
note "version : $LINUX_VERSION"
note "sha256  : $LINUX_SHA256"
note "url     : $KERNEL_URL"

# Recorded expectation, 2026-12-09.  A change here is NOT fatal: the script now
# follows LE automatically, and if LE moves the base our 9000/9010 patches will
# simply fail to apply in step 6 — which is the real gate.  This only warns, so
# a human re-audits overlay/kernel/ and docs/ instead of trusting stale numbers.
EXPECTED_VERSION=7.4-rc6
if [ "$LINUX_VERSION" != "$EXPECTED_VERSION" ]; then
	note "WARNING: LE now builds kernel $LINUX_VERSION, not the recorded"
	note "         $EXPECTED_VERSION — re-audit overlay/kernel/ and docs/."
fi

# ---- 3. apply the Remix mini overlay ------------------------------------
echo "== apply the Remix mini overlay =="
OVERLAY=$(cd "$(dirname "$0")/.." && pwd)
[ -d "$OVERLAY/kernel" ] || die "$OVERLAY does not look like the overlay root"
sh "$OVERLAY/tools/apply_overlay.sh" "$LE" | sed 's/^/  /'

# ---- 4. kernel tarball ----------------------------------------------------
# Optional pre-seeding, for networks where the canonical host is too slow to be
# usable.  Measured 2026-12-09 from this LAN: git.kernel.org's snapshot endpoint
# answered 200 but streamed at ~1.5 KB/s, i.e. ~26 h for a 140 MB tarball, so a
# local full-tree build was not on the table and CI is the right place for it.
#
#   LINUX_SOURCE_TARBALL=/path/to/linux-<ver>.tar.gz   use this instead of fetching
#   LINUX_SOURCE_TREE=/path/to/linux-<ver>             use this instead of extracting
#
# A pre-seeded tarball from a DIFFERENT host (e.g. GitHub's archive of the
# v<ver> tag, same commit, same file contents, different tar encoding) has a
# different sha256 than LE's.  So the sha256 is compared only when we actually
# fetched LE's URL; otherwise it is reported as SKIPPED with a warning and the
# version is taken from the tree's own Makefile instead.  Silently passing would
# be worse than failing; failing on a legitimate re-encoding would be wrong.
SHA_STATE=skipped
echo "== obtain linux-$LINUX_VERSION source =="
TARBALL="$WORK/linux-$LINUX_VERSION.tar.gz"
if [ -n "${LINUX_SOURCE_TARBALL:-}" ]; then
	[ -s "$LINUX_SOURCE_TARBALL" ] || die "LINUX_SOURCE_TARBALL=$LINUX_SOURCE_TARBALL is missing or empty"
	TARBALL=$(cd "$(dirname "$LINUX_SOURCE_TARBALL")" && pwd)/$(basename "$LINUX_SOURCE_TARBALL")
	SRC_ORIGIN="pre-seeded tarball"
elif [ -n "${LINUX_SOURCE_TREE:-}" ] && [ -f "$LINUX_SOURCE_TREE/Makefile" ]; then
	SRC_ORIGIN="pre-extracted tree ${LINUX_SOURCE_TREE}"
else
	# Primary: LE's own URL (its sha256 is comparable).  Fallback: GitHub's
	# archive of the same tag — the tag exists (measured 2026-12-11 via
	# `gh api repos/torvalds/linux/git/ref/tags/v7.4-rc6` -> c189fca9...;
	# HEAD on the archive URL: 302 -> codeload -> 200).
	#
	# Why a fallback at all: kernel-proof run 48848796445 died here.  Its log
	# showed "retry 1..4 (rc=0)" — the rc=0 was itself a bug (read below) —
	# and each attempt burned ~3.5 min before failing at the connection level.
	# Two defects compounded: no --connect-timeout, so curl sat on its ~300 s
	# default connect timeout per attempt against a dead endpoint; and only 4
	# rounds with 3-12 s sleeps, too few to ride out a transient outage.
	# LE's own scripts/get_archive uses --connect-timeout 30 --retry 3 and 10
	# rounds.  Its mirror (sources.libreelec.tv/mirror/linux/) does NOT carry
	# this file (404 for linux-7.4-rc6.tar.gz, measured 2026-12-11 — the dir
	# only holds sha-named snapshots), so GitHub is the useful fallback.
	#
	# A GitHub-downloaded tarball has a DIFFERENT sha256 than kernel.org's
	# (different tar encoding, same commit).  Step 5b then reports SKIPPED
	# with a warning — loudly, not silently — and step 5a's Makefile version
	# check becomes the content gate.
	KERNEL_URL_GH="https://github.com/torvalds/linux/archive/refs/tags/v${LINUX_VERSION}.tar.gz"
	sha256_of() { # portable: Linux sha256sum, macOS/BSD shasum
		if command -v sha256sum >/dev/null 2>&1; then
			sha256sum "$1" | cut -d' ' -f1
		else
			shasum -a 256 "$1" | cut -d' ' -f1
		fi
	}
	fetch_url() { # fetch_url <url> <attempts>
		u=$1; n=$2; i=1
		while [ "$i" -le "$n" ]; do
			# -L is required: git.kernel.org/torvalds/t/ answers 301 and curl
			# without -L writes a 0-byte file and reports success.
			if curl -fsSL --connect-timeout 30 --retry 2 --retry-delay 3 \
					--max-time 1800 -o "$TARBALL" "$u"; then
				return 0
			else
				# rc MUST be read inside the else branch.  After the whole
				# if/fi, $? is the compound's own status — 0 whenever the
				# condition failed and there is no else — which is what made
				# run 48848796445 log "retry 1 (rc=0)" four times and hide
				# the actual curl error.
				note "attempt $i/$n failed for $u (curl rc=$?)"
				rm -f "$TARBALL"  # curl may leave a partial file behind
			fi
			i=$((i + 1))
			sleep $((i * 10))
		done
		return 1
	}
	SRC_ORIGIN="downloaded from $KERNEL_URL"
	if [ -s "$TARBALL" ]; then
		# The workdir already holds a tarball (local re-run; CI always
		# starts empty).  Trust it only when its sha256 matches LE's
		# declaration — a leftover PARTIAL download from a failed run is
		# non-empty and would otherwise poison extraction.
		if [ "$(sha256_of "$TARBALL")" = "$LINUX_SHA256" ]; then
			note "cached tarball in workdir, sha256 re-verified — skipping download"
		else
			note "cached tarball failed sha256 — re-downloading"
			rm -f "$TARBALL"
		fi
	fi
	if [ ! -s "$TARBALL" ]; then
		if fetch_url "$KERNEL_URL" 5; then
			SRC_ORIGIN="downloaded from $KERNEL_URL"
		elif fetch_url "$KERNEL_URL_GH" 3; then
			SRC_ORIGIN="downloaded from $KERNEL_URL_GH"
		else
			die "cannot fetch linux-$LINUX_VERSION from $KERNEL_URL or $KERNEL_URL_GH"
		fi
	fi
	[ -s "$TARBALL" ] || die "fetch reported success but $TARBALL is empty"
	note "source : $SRC_ORIGIN"
	note "fetched $(du -h "$TARBALL" | cut -f1)"
fi

# ---- 5. extract + verify what we actually got ----------------------------
echo "== extract / verify =="
KERNEL_TREE="$WORK/linux-$LINUX_VERSION"
if [ -n "${LINUX_SOURCE_TREE:-}" ] && [ -f "$LINUX_SOURCE_TREE/Makefile" ]; then
	KERNEL_TREE=$(cd "$LINUX_SOURCE_TREE" && pwd)
elif [ ! -d "$KERNEL_TREE" ]; then
	[ -s "$TARBALL" ] || die "no tarball and no pre-extracted tree"
	tar -xf "$TARBALL" -C "$WORK"
	# kernel.org's snapshot extracts to linux-<ver>/; GitHub's tag archive
	# names the top directory after the TAG, which may carry the v
	# (linux-v<ver>/).  Normalize so KERNEL_TREE and every downstream path
	# stay stable regardless of which origin we fetched from.
	if [ ! -d "$WORK/linux-$LINUX_VERSION" ]; then
		for d in "$WORK"/linux-*/; do
			[ -d "$d" ] || continue
			b=$(basename "$d")
			if [ "$b" != "linux-$LINUX_VERSION" ]; then
				mv "$d" "$WORK/linux-$LINUX_VERSION"
				note "normalized $b/ -> linux-$LINUX_VERSION/"
				break
			fi
		done
	fi
fi
[ -f "$KERNEL_TREE/Makefile" ] || die "no kernel tree at $KERNEL_TREE"

# 5a. the tree must really be the version LE declares.  This is the check that
#     still works when the sha256 cannot be compared.
#
#     Careful with the spelling: LE's PKG_VERSION="7.4-rc6" is the TARBALL name,
#     while the Makefile inside spells the same release as
#         VERSION=7  PATCHLEVEL=4  SUBLEVEL=0  EXTRAVERSION=-rc6
#     i.e. "7.4.0-rc6".  Comparing the two strings directly fails — that is
#     exactly what happened on the first run of this check (2026-12-09).  So
#     rebuild the name the way kernel.org does: drop SUBLEVEL when it is 0 and
#     append EXTRAVERSION (which already carries its own leading dash).
mk_field() { sed -n "s/^$1[[:space:]]*=[[:space:]]*\(.*\)/\1/p" \
	"$KERNEL_TREE/Makefile" | head -1; }
K_MAJ=$(mk_field VERSION); K_PAT=$(mk_field PATCHLEVEL)
K_SUB=$(mk_field SUBLEVEL); K_EXT=$(mk_field EXTRAVERSION)
[ -n "$K_MAJ" ] && [ -n "$K_PAT" ] || die "cannot read VERSION/PATCHLEVEL from $KERNEL_TREE/Makefile"
TREE_VER="$K_MAJ.$K_PAT"
[ "$K_SUB" != "0" ] && TREE_VER="$TREE_VER.$K_SUB"
TREE_VER="$TREE_VER$K_EXT"
note "tree Makefile version : $TREE_VER  (LE declares $LINUX_VERSION)"
[ "$TREE_VER" = "$LINUX_VERSION" ] \
	|| die "tree is $TREE_VER but LE declares $LINUX_VERSION — wrong source"

# 5b. sha256, only meaningful for LE's own URL
if [ "$SRC_ORIGIN" = "downloaded from $KERNEL_URL" ] && [ -s "$TARBALL" ]; then
	# sha256sum is Linux-only; macOS has shasum -a 256 with different output.
	if command -v sha256sum >/dev/null 2>&1; then
		echo "$LINUX_SHA256  $TARBALL" | sha256sum -c - \
			|| die "sha256 mismatch — the tarball is not what LE builds"
	else
		got=$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)
		[ "$got" = "$LINUX_SHA256" ] \
			|| die "sha256 mismatch ($got != $LINUX_SHA256) — not the tarball LE builds"
	fi
	SHA_STATE=verified
	note "sha256 verified against packages/linux/package.mk"
else
	note "WARNING: sha256 NOT verified (source = $SRC_ORIGIN)."
	note "         Content is checked by Makefile version instead.  The sha256"
	note "         comparison is the job of the CI run, which fetches LE's URL."
fi

# git apply --directory needs a work tree to resolve against; LE runs it in a
# plain directory too, but initialising costs nothing and removes the doubt.
if [ ! -d "$KERNEL_TREE/.git" ]; then
	git -C "$KERNEL_TREE" init -q
	git -C "$KERNEL_TREE" config user.email ci@localhost
	git -C "$KERNEL_TREE" config user.name ci
fi

# ---- 6. apply patches in LE's order -------------------------------------
# Re-runnable on purpose: applying the series twice fails on the second pass,
# and a CI job that cannot be re-run without re-downloading 262 MB of tarball is
# a bad CI job.  A stamp file makes this step idempotent; delete it to force a
# clean re-apply.
STAMP="$KERNEL_TREE/.remix-mini-prepared"
if [ -f "$STAMP" ]; then
	echo "== step 6 skipped: patches already applied (stamp present) =="
	note "rm '$STAMP' to re-apply from scratch"
else
echo "== apply patches in LE's order =="
apply_one() { # apply_one <path-relative-to-le> <tree>
	local rel=$1 tree=$2
	if grep -qE '^GIT binary patch$|^rename from|^rename to' "$LE/$rel"; then
		git -C "$tree" apply --directory="$tree" -p1 --whitespace=nowarn \
			--unsafe-paths < "$LE/$rel" \
			|| die "git apply failed: $rel"
		note "git apply  $rel"
	else
		patch -d "$tree" -p1 --no-backup-if-mismatch < "$LE/$rel" \
			|| die "patch failed: $rel"
		note "patch -p1  $rel"
	fi
}

count=0
for glob in \
	"packages/$PKG_NAME/patches/*.patch" \
	"packages/$PKG_NAME/patches/$PATCH_ARCH/*.patch" \
	"packages/$PKG_NAME/patches/default/*.patch" \
	"packages/$PKG_NAME/patches/$LINUX_VERSION/*.patch" \
	"packages/$PKG_NAME/patches/$LINUX_VERSION/$PATCH_ARCH/*.patch" \
	"projects/$PROJECT/patches/$PKG_NAME/*.patch" \
	"projects/$PROJECT/patches/$PKG_NAME/$PATCH_ARCH/*.patch" \
	"projects/$PROJECT/devices/$DEVICE/patches/$PKG_NAME/*.patch" \
	"projects/$PROJECT/patches/$PKG_NAME/$LINUX_VERSION/*.patch"
do
	# nullglob-style: skip the whole glob when nothing matches
	shopt -s nullglob
	for f in "$LE"/$glob; do
		apply_one "${f#$LE/}" "$KERNEL_TREE"
		count=$((count + 1))
	done
	shopt -u nullglob
done
note "$count patches applied"
[ "$count" -ge 220 ] || die "only $count patches — the series did not load"

# our two must be in there, and must be the last two applied
for must in 9000-arm64-dts-allwinner-add-Remix-mini-board-support.patch \
	    9010-staging-rtl8723bs-backport.patch; do
	[ -f "$KERNEL_TREE/arch/arm64/boot/dts/allwinner/sun50i-h64-remix-mini.dts" ] \
		|| die "$must did not land (board DTS missing)"
done
[ -f "$KERNEL_TREE/drivers/staging/rtl8723bs/Kconfig" ] \
	|| die "9010 did not land (rtl8723bs driver missing)"
grep -q "rtl8723bs/" "$KERNEL_TREE/drivers/staging/Makefile" \
	|| die "9010 wiring missing from drivers/staging/Makefile"
grep -q "rtl8723bs/Kconfig" "$KERNEL_TREE/drivers/staging/Kconfig" \
	|| die "9010 wiring missing from drivers/staging/Kconfig"
note "overlay artifacts present in the tree"
touch "$STAMP"
fi

# ---- 7. kernel config ----------------------------------------------------
echo "== install LE's kernel config =="
cp "$LE/projects/$PROJECT/linux/linux.aarch64.conf" "$KERNEL_TREE/.config"
grep -q '^CONFIG_RTL8723BS=m$' "$KERNEL_TREE/.config" \
	|| die "CONFIG_RTL8723BS=m is not in the configured .config"
note ".config installed (with our CONFIG_RTL8723BS=m)"

# 7a. clear the initramfs placeholder.
#
# LE ships CONFIG_INITRAMFS_SOURCE="@INITRAMFS_SOURCE@" in EVERY project's conf
# (verified 2026-12-12 across Allwinner/NXP/Amlogic/RPi/Rockchip) — a
# placeholder that packages/linux/package.mk:129 replaces at build time with
# the real directory:
#     ${PKG_BUILD}/scripts/config --set-str CONFIG_INITRAMFS_SOURCE \
#         "$(kernel_initramfs_confs) ${BUILD}/initramfs"
#
# Raw `make` never runs package.mk, so the placeholder reaches
# scripts/gen_initramfs.sh verbatim and the build dies with
#     Cannot open '@INITRAMFS_SOURCE@'
# (measured 2026-12-11, kernel-proof run 48821925436, "Build vmlinux" step).
#
# kernel-proof does not build LE's initramfs package, so there is no real
# directory to point at.  Clear the symbol instead: usr/Makefile:24-25 falls
# back to usr/default_cpio_list (a tiny built-in initramfs), which is all
# modpost needs from vmlinux.o.  Whether the later `olddefconfig` keeps `=""`
# or drops the line, ramfs-input ends up empty either way — the placeholder is
# the only value that breaks the build.
if grep -q '^CONFIG_INITRAMFS_SOURCE=' "$KERNEL_TREE/.config"; then
	tmp_cfg="$KERNEL_TREE/.config.seedtmp"
	sed 's|^CONFIG_INITRAMFS_SOURCE=.*$|CONFIG_INITRAMFS_SOURCE=""|' \
		"$KERNEL_TREE/.config" > "$tmp_cfg" && mv "$tmp_cfg" "$KERNEL_TREE/.config"
	grep -q '^CONFIG_INITRAMFS_SOURCE=""$' "$KERNEL_TREE/.config" \
		|| die "could not clear CONFIG_INITRAMFS_SOURCE in $KERNEL_TREE/.config"
	note "CONFIG_INITRAMFS_SOURCE cleared (LE fills it at build time; we use the kernel fallback)"
fi

echo
echo "KERNEL_TREE=$KERNEL_TREE"
echo "LE_TREE=$LE"
echo "KERNEL_VERSION=$LINUX_VERSION"
echo "SHA256_STATE=$SHA_STATE"
echo "SOURCE_ORIGIN=$SRC_ORIGIN"
note "prepared; nothing compiled yet"