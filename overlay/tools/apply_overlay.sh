#!/bin/sh
# Apply the Remix mini overlay to a LibreELEC checkout.
#
# Everything here is local and reversible: the script only touches files inside
# the LE tree, prints what it changed, and `git checkout -- <path>` /
# `git clean` restores the pristine tree.  It never runs a build.
#
# Usage:
#   apply_overlay.sh [path-to-libreelec.tv]
#
# Defaults to the current directory.  Set LE_REF to record the base revision
# into the tree (informational only).

set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
OVERLAY=$(cd "$HERE/.." && pwd)
LE=${1:-$PWD}

die() { echo "ERROR: $*" >&2; exit 1; }
note() { echo "  $*"; }

[ -d "$LE" ] || die "no such directory: $LE"
LE=$(cd "$LE" && pwd)

# ---- 0. is this actually a LibreELEC tree? -------------------------------
[ -f "$LE/scripts/uboot_helper" ] || die "$LE does not look like a LibreELEC checkout (no scripts/uboot_helper)"
[ -d "$LE/projects/Allwinner" ]   || die "$LE has no projects/Allwinner"
[ -f "$LE/projects/Allwinner/linux/linux.aarch64.conf" ] || die "missing projects/Allwinner/linux/linux.aarch64.conf"

echo "== LibreELEC tree: $LE =="
if [ -d "$LE/.git" ]; then
	note "base revision: $(git -C "$LE" rev-parse --short HEAD) $(git -C "$LE" log -1 --pretty=%s | cut -c1-60)"
	note "dirty files before overlay: $(git -C "$LE" status --porcelain | wc -l | tr -d ' ')"
else
	note "not a git tree — overlay is still applied, but reverting means manual edits"
fi

# ---- 1. uboot_helper: board registration ---------------------------------
echo
echo "== [1/4] scripts/uboot_helper: register remix-mini =="
UH_PATCH="$OVERLAY/scripts/9000-uboot_helper-add-remix-mini.patch"
[ -f "$UH_PATCH" ] || die "missing $UH_PATCH"
# git apply rejects a patch whose last line is unterminated ("corrupt patch at
# line N+1") while GNU patch silently accepts it — which would make the two
# branches of this script disagree.  Enforce the stricter rule up front.
[ -z "$(tail -c1 "$UH_PATCH")" ] \
	|| die "$UH_PATCH has no trailing newline — append one before applying"

if [ -d "$LE/.git" ]; then
	# Reverse must be tested FIRST.  Measured 2026-12-10 on this tree: for a
	# pure-addition hunk, `git apply --check` succeeds BOTH on a pristine file
	# and on one that already carries the block, because git only needs the
	# anchor context to match — it never asks whether the added lines are
	# already there.  So a forward-first test classifies "already applied" as
	# "not yet applied" and re-inserts on every single run.  That is not
	# theoretical: the tree had accumulated six identical 'remix-mini' blocks
	# before this was caught.  (Python dict literals make duplicate keys
	# harmless at runtime, so uboot_helper kept resolving correctly while the
	# file silently rotted — exactly the kind of defect a passing sanity check
	# hides.)  Reverse-check is the discriminating test: it fails on pristine,
	# succeeds once applied.
	if git -C "$LE" apply --reverse --check "$UH_PATCH" 2>/dev/null; then
		note "already applied — skipped (reverse-check matched)"
	elif git -C "$LE" apply --check "$UH_PATCH" 2>/dev/null; then
		git -C "$LE" apply "$UH_PATCH"
		note "applied (git apply)"
	else
		die "uboot_helper patch neither applies nor is already applied; the file has drifted"
	fi
	# Belt and braces: assert the block count, so a future regression shows up
	# as a hard failure here instead of as quiet duplication.
	blocks=$(grep -c "'remix-mini':" "$LE/scripts/uboot_helper")
	[ "$blocks" = 1 ] \
		|| die "expected exactly 1 'remix-mini' block in uboot_helper, found $blocks"
	note "uboot_helper block count: $blocks (expected 1)"
else
	blocks=$(grep -c "'remix-mini':" "$LE/scripts/uboot_helper")
	if [ "$blocks" -ge 1 ]; then
		[ "$blocks" = 1 ] \
			|| die "expected exactly 1 'remix-mini' block, found $blocks — de-duplicate manually"
		note "already present — skipped (block count = $blocks)"
	else
		patch -d "$LE" -p1 < "$UH_PATCH" >/dev/null || die "patch failed"
		note "applied (patch -p1)"
		blocks=$(grep -c "'remix-mini':" "$LE/scripts/uboot_helper")
		[ "$blocks" = 1 ] || die "after patch -p1 found $blocks blocks, expected 1"
	fi
fi

# sanity: the entry must resolve through uboot_helper itself
if command -v python3 >/dev/null 2>&1; then
	got=$(python3 "$LE/scripts/uboot_helper" Allwinner A64 remix-mini dtb 2>/dev/null || true)
	[ "$got" = "sun50i-h64-remix-mini.dtb" ] \
		|| die "uboot_helper does not resolve remix-mini -> sun50i-h64-remix-mini.dtb (got '${got:-empty}')"
	note "uboot_helper resolves: Allwinner A64 remix-mini dtb = $got"
	got=$(python3 "$LE/scripts/uboot_helper" Allwinner A64 remix-mini config 2>/dev/null || true)
	note "uboot_helper resolves: Allwinner A64 remix-mini config = ${got:-EMPTY}"
	[ -n "$got" ] || die "empty u-boot config for remix-mini"
fi

# ---- 2. kernel patches ---------------------------------------------------
echo
echo "== [2/4] projects/Allwinner/patches/linux: board DTS =="
# Wi-Fi needs no patch: LE enables the mainline rtw88_8723bs driver already.
# The former 9010 staging backport was removed 2026-12-19.  Only 9000- (the
# board DTS) remains in overlay/kernel/9*.patch.
PATCH_DST="$LE/projects/Allwinner/patches/linux"
mkdir -p "$PATCH_DST"

for p in "$OVERLAY"/kernel/9*.patch; do
	[ -f "$p" ] || continue
	base=$(basename "$p")
	[ -z "$(tail -c1 "$p")" ] \
		|| die "$base has no trailing newline — append one before installing"
	if [ -f "$PATCH_DST/$base" ]; then
		if cmp -s "$p" "$PATCH_DST/$base"; then
			note "$base — already present, identical"
			continue
		fi
		note "$base — REFRESHED (was different)"
	fi
	cp "$p" "$PATCH_DST/$base"
	note "$base — installed ($(wc -l < "$p" | tr -d ' ') lines)"
done

# LE applies projects/<P>/patches/linux/*.patch in lexical order, after the
# package patches.  9xxx therefore lands last — which is what we want, because
# the board DTS must see the a64.dtsi that patch 0507 already modified
# (it adds the hdmi_sound node and &hdmi's #sound-dai-cells).
nboard=0
for f in "$PATCH_DST"/9*.patch; do
	[ -f "$f" ] || continue
	bn=$(basename "$f")
	case "$bn" in
		9000-*) nboard=$((nboard + 1)) ;;
		*) note "WARNING: $bn is not a 9000- patch — check it still applies last" ;;
	esac
done
[ "$nboard" -ge 1 ] || die "no 9000- board DTS patch installed in $PATCH_DST"
note "board DTS patches: $nboard (expected 1; Wi-Fi uses mainline rtw88, no patch)"

# ---- 3. strace header patches (linux-7.4 compatibility) -------------------
echo
echo "== [3/4] packages/debug/strace/patches: linux-7.4 header fixes =="
# LE b20f387 pins strace 7.3, whose bundled io_uring/bpf headers predate the
# linux-7.4-rc6 kernel LE builds.  The full image run died at strace:target
# (seq 205/311) with:
#     io_uring.c:511: error: 'struct io_uring_rsrc_update2' has no member named 'resv'
# (measured 2026-12-11, run 48821975135).  Upstream fixed exactly this in
# commit d45d242 (2026-12-08, three days after our pin): two strace commits
# updating the bundled headers to v7.4-rc3/rc6 and adapting io_uring.c.
# packages/debug/strace/patches/*.patch are applied by LE's unpack step
# automatically, so installing them here is sufficient.  Verified 2026-12-12:
# all four patches (LE's own 0001-autoreconf + 0002-fix-autoconf-archive, plus
# these two) apply cleanly to the sha256-matched strace-7.3.tar.xz, zero
# rejects.  The copies in overlay/strace/ are byte-identical to LE master.
STRACE_DST="$LE/packages/debug/strace/patches"
mkdir -p "$STRACE_DST"
for p in "$OVERLAY"/strace/*.patch; do
	[ -f "$p" ] || continue
	base=$(basename "$p")
	[ -z "$(tail -c1 "$p")" ] \
		|| die "$base has no trailing newline — append one before installing"
	if [ -f "$STRACE_DST/$base" ]; then
		if cmp -s "$p" "$STRACE_DST/$base"; then
			note "$base — already present, identical"
			continue
		fi
		note "$base — REFRESHED (was different)"
	fi
	cp "$p" "$STRACE_DST/$base"
	note "$base — installed ($(wc -l < "$p" | tr -d ' ') lines)"
done
# If LE ever ships these itself (pin moved past d45d242), the identical copies
# are skipped above and these assertions still hold.  If LE RENAMED them, fail
# loudly here so the maintainer re-audits instead of silently losing the fix.
for must in 0003-bundled-update-linux-io-uring-h.patch \
	    0004-bundled-update-linux-bpf-h-to-v7-4-rc3.patch; do
	[ -f "$STRACE_DST/$must" ] \
		|| die "strace patch $must not present in $STRACE_DST — the linux-7.4 build fix would be lost"
done
note "strace patch dir: $(ls "$STRACE_DST" | tr '\n' ' ')"

# ---- 4. kernel config ----------------------------------------------------
echo
echo "== [4/4] projects/Allwinner/linux/linux.aarch64.conf =="
CONF="$LE/projects/Allwinner/linux/linux.aarch64.conf"
FRAG="$OVERLAY/kernel/linux.aarch64.conf.fragment"
[ -f "$FRAG" ] || die "missing $FRAG"

added=0
skipped=0
# Only uncommented CONFIG_* assignments are actionable; the rest of the
# fragment is the audit list (see its header).  Filtered into a temp file first
# so the loop below stays POSIX sh (no <(...) process substitution).
FRAG_LINES="$LE/.remix-mini-frag.lines"
grep -E '^CONFIG_' "$FRAG" > "$FRAG_LINES" || true
while IFS= read -r line; do
	sym=${line%%=*}
	val=${line#*=}
	if grep -qE "^${sym}=" "$CONF"; then
		cur=$(sed -n "s/^${sym}=//p" "$CONF" | head -1)
		if [ "$cur" = "$val" ]; then
			skipped=$((skipped + 1))
		else
			note "CONFLICT: $sym is '$cur' in LE, fragment wants '$val' — left alone"
		fi
		continue
	fi
	if grep -qE "^# ${sym} is not set" "$CONF"; then
		note "NOTE: $sym is explicitly disabled in LE; appending $sym=$val may be overridden by olddefconfig"
	fi
	printf '%s\n' "$line" >> "$CONF"
	added=$((added + 1))
	note "appended $line"
done < "$FRAG_LINES"
rm -f "$FRAG_LINES"

note "config: $added appended, $skipped already correct"

# ---- 5. report -----------------------------------------------------------
echo
echo "== overlay applied =="
if [ -d "$LE/.git" ]; then
	git -C "$LE" status --porcelain | sed 's/^/  /'
fi

cat <<EOF

Next steps (run these yourself — the overlay script never builds):

  # 1. prove the kernel patches apply to the real base
  PROJECT=Allwinner ARCH=aarch64 ./scripts/clean linux
  PROJECT=Allwinner ARCH=aarch64 ./scripts/unpack linux
  #    then confirm the board DTS landed and dtc accepts it:
  #      ls build.*/build/linux-*/arch/arm64/boot/dts/allwinner/sun50i-h64-remix-mini.dts
  #      make -C build.*/build/linux-* arch/arm64/boot/dts/allwinner/sun50i-h64-remix-mini.dtb

  # 2. build only what we changed, not the whole image
  PROJECT=Allwinner DEVICE=A64 ARCH=aarch64 UBOOT_SYSTEM=remix-mini \\
    ./scripts/build_mt linux

  # 3. full image is opt-in and takes hours (see agents.md guardrails)
EOF