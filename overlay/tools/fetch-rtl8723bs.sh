#!/bin/sh
# Backport drivers/staging/rtl8723bs/ into LibreELEC's kernel base.
#
# WHY THIS EXISTS
# ---------------
# The Remix mini's Wi-Fi is a Realtek RTL8723BS on SDIO.  Its only in-kernel
# driver lived in drivers/staging/rtl8723bs/.  That directory was REMOVED from
# mainline between v7.2 (still present) and v7.4-rc6 (gone) — and v7.4-rc6 is
# exactly what LibreELEC builds for the Allwinner project
# (packages/linux/package.mk, the LINUX="default" branch:
#     PKG_VERSION="7.4-rc6"
#     PKG_URL="https://git.kernel.org/torvalds/t/linux-7.4-rc6.tar.gz"
# ).  Verified 2026-12-09: api.github.com/repos/torvalds/linux/contents/
# drivers/staging/rtl8723bs?ref=v7.4-rc6 -> HTTP 404.  So CONFIG_RTL8723BS does
# not exist as a symbol until we put the driver back.
#
# SOURCE REF
# ----------
# We backport from 7595a62d45ee1a2297eafa5f2ef5d0a45142d84d (Linux 7.3.4), the
# newest tree that still carries the driver and is temporally closest to
# 7.4-rc6 — closest means the fewest cfg80211/mac80211 API deltas to fix.
#
# RTL8723BS_BACKPORT_REF=v7.2 is accepted, but it is NOT a remedy for API drift:
# measured 2026-12-11, every tree from v7.2 through 7.3.4 declares the same
# `bool pairwise` in cfg80211_ops, so no older ref changes the outcome against a
# v7.4-rc6 target.  Drift is handled by step 3b instead.  Pick an older ref only
# if a *newer* one ever stops carrying the driver at all.
#
# WHAT IT EMITS
# -------------
# overlay/kernel/9010-staging-rtl8723bs-backport.patch, containing:
#   * every file under drivers/staging/rtl8723bs/ as a new-file hunk
#     (context-free, so it cannot drift)
#   * the two wiring lines, as hunks produced by `diff -u` against the real
#     v7.4-rc6 files:
#       drivers/staging/Makefile : obj-$(CONFIG_RTL8723BS)  += rtl8723bs/
#                                  (inserted after the SPDX header, line 1)
#       drivers/staging/Kconfig  : source "drivers/staging/rtl8723bs/Kconfig"
#                                  (inserted after "if STAGING", so the symbol
#                                   stays inside the STAGING guard)
#
# WHY `diff -u` AND NOT HAND-BUILT HUNKS
# --------------------------------------
# The first version of this script hand-wrote the wiring hunks as
# "@@ -1 +1,2 @@" — one context line, no trailing context.  Measured 2026-12-09
# against the real v7.4-rc6 files on macOS (Apple patch 2.0-12u11) *and* with
# git apply: both rejected that hunk ("patch failed: drivers/staging/Makefile:1")
# while accepting the identical change rendered by `diff -u` with 3 lines of
# context.  Hand-computed hunk headers are the fragile part, so they are no
# longer computed by hand: `diff -u` derives them from the actual file pair,
# which is self-consistent by construction and matches the shape LibreELEC's
# own patch series use.
#
# IT DOES NOT PROVE THE DRIVER COMPILES
# -------------------------------------
# A staging driver removed upstream may well not build against 7.4-rc6.  This
# script only proves the patch *applies*.  Compilation is proven (or not) by
# the CI build, and a missing r8723bs.ko is caught afterwards by
# tools/inspect_le_image.sh (rootfs side) and by the assert steps in
# .github/workflows/build.yml and kernel-proof.yml (tree side).
#
# (This comment used to name "tools/verify_le_image.sh", which has never
# existed — a typo, not a missing tool.  Corrected 2026-12-11.)
#
# THE cfg80211 DRIFT IS REAL, AND AN OLDER BACKPORT REF CANNOT FIX IT
# -------------------------------------------------------------------
# Measured 2026-12-11 (CI run 48683240165, job "kernel modules + r8723bs.ko"):
# `make modules` died with three -Werror=incompatible-pointer-types errors in
# os_dep/ioctl_cfg80211.c, at the .add_key / .get_key / .del_key initialisers
# of rtw_cfg80211_ops.  The cause was read out of the two real headers, not
# guessed:
#
#   v7.3      include/net/cfg80211.h  ->  int link_id, u8 key_index, bool pairwise, ...
#   v7.4-rc6  include/net/cfg80211.h  ->  int link_id, u8 key_index,
#                                         enum nl80211_key_type type, ...
#
# A whole-struct diff of cfg80211_ops between those two tags gives exactly:
#   3 CHANGED  add_key, get_key, del_key   (bool pairwise -> enum nl80211_key_type)
#   5 ADDED    update_beacon, get_station_unlocked, dump_station_unlocked,
#              mgmt_tx_unlocked, nan_set_non_evac_channels  (all optional ops;
#              a driver that does not implement them is not an error)
#   0 REMOVED
# So this one API change is the complete set of ops-struct drift, and there is
# no fourth mismatch hiding behind it.
#
# WHY THE "RE-RUN WITH v7.2" FALLBACK THIS FILE USED TO RECOMMEND IS WRONG:
# the drift is TARGET-side and NEWER than the backport source.  v7.3 (and
# therefore v7.2, and the 7.3.4 commit this script defaults to) all still
# declare `bool pairwise`, so an older ref produces the same incompatible
# pointer types against the same v7.4-rc6 target.  Changing SRC_REF cannot
# help.  Step 3b below is the fix: it detects what the TARGET header declares
# and adapts the fetched source to match, asserting the substitution count.
#
# Usage: fetch-rtl8723bs.sh [output.patch]

set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
OVERLAY=$(cd "$HERE/.." && pwd)
OUT=${1:-"$OVERLAY/kernel/9010-staging-rtl8723bs-backport.patch"}

SRC_REF=${RTL8723BS_BACKPORT_REF:-7595a62d45ee1a2297eafa5f2ef5d0a45142d84d}
TARGET_REF=${RTL8723BS_TARGET_REF:-v7.4-rc6}
DRV=drivers/staging/rtl8723bs

WORK=$(mktemp -d)
# Keep the artifacts when a gate fails: "patch does not apply" with the patch
# deleted is the worst possible outcome for debugging.
ok=0
trap '[ "$ok" = 1 ] && rm -rf "$WORK"' EXIT

note() { echo "  $*"; }
die()  { echo "ERROR: $*" >&2; echo "  artifacts kept in $WORK (patch: $WORK/patch.txt)" >&2; exit 1; }

fetch() { # fetch <url> <dest>
	i=1
	while [ "$i" -le 5 ]; do
		if curl -fsSL --retry 2 --retry-delay 3 --max-time 90 -o "$2" "$1" && [ -s "$2" ]; then
			return 0
		fi
		note "retry $i for $1"
		i=$((i + 1))
		sleep $((i * 2))
	done
	die "cannot fetch $1 after 5 attempts"
}

# ---- 1. get the driver directory ----------------------------------------
echo "== sparse-checkout $DRV at $SRC_REF =="
mkdir -p "$WORK/src"
(
	set -e
	cd "$WORK/src"
	git init -q
	git remote add origin https://github.com/torvalds/linux.git
	# blob:none + sparse keeps this to a few MB instead of a full history
	git fetch -q --depth=1 --filter=blob:none origin "$SRC_REF"
	git sparse-checkout init --cone
	git sparse-checkout set "$DRV"
	git checkout -q FETCH_HEAD
)
[ -d "$WORK/src/$DRV" ] || die "$DRV not present at $SRC_REF"
NFILES=$(cd "$WORK/src" && find "$DRV" -type f | wc -l | tr -d ' ')
NBYTES=$(cd "$WORK/src" && find "$DRV" -type f -exec cat {} + | wc -c | tr -d ' ')
note "$NFILES files, $NBYTES bytes"
[ "$NFILES" -gt 10 ] || die "suspiciously few files"

# the driver's own Kconfig must exist, else CONFIG_RTL8723BS is unbuildable
[ -f "$WORK/src/$DRV/Kconfig" ] || die "no Kconfig in $DRV"
grep -q "^config RTL8723BS" "$WORK/src/$DRV/Kconfig" \
	|| die "RTL8723BS symbol not defined by $DRV/Kconfig"

# ---- 2. fetch the two files we have to wire into -------------------------
echo "== fetching $TARGET_REF drivers/staging/{Makefile,Kconfig} =="
mkdir -p "$WORK/orig"
for name in Makefile Kconfig; do
	fetch "https://raw.githubusercontent.com/torvalds/linux/$TARGET_REF/drivers/staging/$name" \
		"$WORK/orig/$name"
done
# Both anchors must exist, or the insertion point is meaningless.
grep -q "^# SPDX-License-Identifier:" "$WORK/orig/Makefile" \
	|| die "no SPDX header at line 1 of drivers/staging/Makefile"
grep -q "^if STAGING$" "$WORK/orig/Kconfig" \
	|| die "no 'if STAGING' guard in drivers/staging/Kconfig"

# ---- 3. build the patched copies ----------------------------------------
echo "== building patched copies =="
mkdir -p "$WORK/mod"

# Makefile: insert after line 1.  Position is irrelevant to make; line 1 is the
# most stable anchor in the kernel tree.
{ sed -n '1p' "$WORK/orig/Makefile"; printf 'obj-$(CONFIG_RTL8723BS)\t\t+= rtl8723bs/\n'; sed -n '2,$p' "$WORK/orig/Makefile"; } \
	> "$WORK/mod/Makefile"

# Kconfig: insert after "if STAGING" so the symbol stays inside the guard.
# (`inserted`, not `done` — `done` is an awk reserved word.)
awk '/^if STAGING$/ && !inserted { print; print "source \"drivers/staging/rtl8723bs/Kconfig\""; inserted=1; next } { print }' \
	"$WORK/orig/Kconfig" > "$WORK/mod/Kconfig"

grep -q "rtl8723bs/" "$WORK/mod/Makefile" || die "Makefile insertion failed"
grep -q "rtl8723bs/Kconfig" "$WORK/mod/Kconfig" || die "Kconfig insertion failed"
note "Makefile: $(wc -l < "$WORK/mod/Makefile" | tr -d ' ') lines (was $(wc -l < "$WORK/orig/Makefile" | tr -d ' '))"
note "Kconfig:  $(wc -l < "$WORK/mod/Kconfig" | tr -d ' ') lines (was $(wc -l < "$WORK/orig/Kconfig" | tr -d ' '))"

# ---- 3b. adapt the driver to the TARGET kernel's cfg80211 key-op API ------
# Measured 2026-12-11: against a v7.4-rc6 target the backported driver failed to
# compile with three -Werror=incompatible-pointer-types errors at the .add_key /
# .get_key / .del_key initialisers of rtw_cfg80211_ops, because v7.4-rc6 changed
# those three from `bool pairwise` to `enum nl80211_key_type type` (v7.3 and
# everything older still says `bool pairwise`).  See the header comment for the
# whole-struct diff, which shows this is the ONLY ops-struct drift.
#
# The form is READ FROM THE TARGET HEADER rather than assumed, so this step stays
# correct if TARGET_REF moves: a target that still declares `bool pairwise`
# needs no adaptation at all.
#
# The substitution is deliberately type-only.  cfg80211_rtw_add_key never read
# its `pairwise` argument — it sets `param->u.crypt.set_tx = 1` unconditionally
# ("for wpa/wpa2 pairwise key") — so renaming the parameter to `key_type` and
# leaving the body alone preserves the driver's existing behaviour exactly.
# Making the body honour key_type would be a behaviour change, not a backport
# fix, and belongs in a separate, tested commit if ever wanted.
echo "== adapt driver to $TARGET_REF cfg80211 key-op API =="
CFG="$WORK/orig/cfg80211.h"
fetch "https://raw.githubusercontent.com/torvalds/linux/$TARGET_REF/include/net/cfg80211.h" "$CFG"

# Flatten the ops struct onto one line so a multi-line declaration can be
# matched without whitespace noise, then pull each key op's declaration out.
OPS1=$(awk '/^struct cfg80211_ops \{/,/^\};/' "$CFG" | tr '\n\t' '  ' | tr -s ' ')
[ -n "$OPS1" ] || die "cannot find 'struct cfg80211_ops' in $TARGET_REF cfg80211.h"

want=
for op in add_key get_key del_key; do
	sig=$(printf '%s\n' "$OPS1" | grep -o "int (\*$op)([^;]*);" | head -1)
	[ -n "$sig" ] || die "no $op declaration in $TARGET_REF cfg80211_ops"
	case "$sig" in
		*"enum nl80211_key_type"*) form=keytype ;;
		*"bool pairwise"*)         form=pairwise ;;
		*) die "unexpected $op signature in target header: $sig" ;;
	esac
	# All three must agree, or the driver cannot be adapted by one rule.
	[ -z "$want" ] || [ "$want" = "$form" ] \
		|| die "$TARGET_REF cfg80211_ops key ops disagree: add_key=$want but $op=$form"
	want=$form
	note "target $op: $form"
done

F="$WORK/src/$DRV/os_dep/ioctl_cfg80211.c"
[ -f "$F" ] || die "expected $DRV/os_dep/ioctl_cfg80211.c in the backport source"
before=$(grep -c 'bool pairwise' "$F" || true)
note "source declares 'bool pairwise' on $before line(s)"

if [ "$want" = pairwise ]; then
	note "target already uses 'bool pairwise' — source needs no adaptation"
elif [ "$before" -eq 0 ]; then
	note "source already uses the target's form — nothing to adapt"
else
	tmp="$WORK/keyops.c"
	sed 's/bool pairwise/enum nl80211_key_type key_type/g' "$F" > "$tmp"

	# Gate 1: nothing of the old form may survive.
	after=$(grep -c 'bool pairwise' "$tmp" || true)
	[ "$after" -eq 0 ] || die "$after 'bool pairwise' line(s) survived the substitution"

	# Gate 2: the substitution must be line-count neutral.  The patch emitter
	# writes a context-free "@@ -0,0 +1,N @@" hunk, so any change in line count
	# would silently desynchronise N and make the patch malformed.
	nl_before=$(awk 'END{print NR}' "$F")
	nl_after=$(awk 'END{print NR}' "$tmp")
	[ "$nl_before" = "$nl_after" ] \
		|| die "substitution changed the line count ($nl_before -> $nl_after); the hunk header would be wrong"

	# Gate 3: each of the three ops must now carry the target's parameter form.
	for fn in cfg80211_rtw_add_key cfg80211_rtw_get_key cfg80211_rtw_del_key; do
		grep -A2 "static int $fn(" "$tmp" | grep -q 'enum nl80211_key_type key_type' \
			|| die "$fn was not adapted to enum nl80211_key_type key_type"
	done

	cp "$tmp" "$F"
	note "adapted $before signature line(s): bool pairwise -> enum nl80211_key_type key_type"
	note "line count unchanged ($nl_before); all three key ops verified"
fi

# ---- 4. emit the patch ---------------------------------------------------
echo "== emitting patch =="
PATCH="$WORK/patch.txt"
: > "$PATCH"

# 4a. new files: context-free, sorted so the patch is deterministic
( cd "$WORK/src" && find "$DRV" -type f | LC_ALL=C sort ) > "$WORK/files.txt"
while IFS= read -r f; do
	# Normalise: guarantee a trailing newline, then count with awk (NR counts an
	# unterminated last line too).  wc -l undercounts such a file, and emitting
	# a "\ No newline at end of file" marker while sed had already added one
	# makes the hunk length wrong — that is how the first version of this script
	# produced "malformed patch at line 19".
	src="$WORK/src/$f"
	norm="$WORK/norm.txt"
	cp "$src" "$norm"
	[ -n "$(tail -c1 "$norm")" ] && printf '\n' >> "$norm"
	sed 's/^/+/' "$norm" > "$WORK/plus.txt"
	n=$(awk 'END{print NR}' "$WORK/plus.txt")
	[ "$n" -gt 0 ] || die "$f is empty after normalisation"
	{
		echo "diff --git a/$f b/$f"
		echo "new file mode 100644"
		echo "--- /dev/null"
		echo "+++ b/$f"
		echo "@@ -0,0 +1,$n @@"
		cat "$WORK/plus.txt"
	} >> "$PATCH"
done < "$WORK/files.txt"
note "$(wc -l < "$WORK/files.txt" | tr -d ' ') new-file hunks"

# 4b. wiring: `diff -u` against the real file pair.  --label keeps the a/ b/
# prefixes that -p1 needs and removes the timestamps, so the patch is
# byte-reproducible across machines and runs.
for name in Makefile Kconfig; do
	{
		echo "diff --git a/drivers/staging/$name b/drivers/staging/$name"
		echo "--- a/drivers/staging/$name"
		echo "+++ b/drivers/staging/$name"
		diff -u --label "a/drivers/staging/$name" --label "b/drivers/staging/$name" \
			"$WORK/orig/$name" "$WORK/mod/$name" || true
	} >> "$PATCH"
done

# A patch must end with a newline or `git apply` calls it corrupt.
[ -z "$(tail -c1 "$PATCH")" ] || printf '\n' >> "$PATCH"

# ---- 5. dry-run against a reconstructed target tree ----------------------
echo "== dry-run against $TARGET_REF =="
TREE="$WORK/tree"
mkdir -p "$TREE/drivers/staging"
cp "$WORK/orig/Makefile" "$WORK/orig/Kconfig" "$TREE/drivers/staging/"

if command -v git >/dev/null 2>&1; then
	# git apply is the stricter of the two, and LibreELEC itself uses it for
	# binary/rename patches; passing here means the patch is well formed.
	rm -rf "$TREE/.git"
	( cd "$TREE" && git init -q . \
		&& git config user.email dryrun@localhost && git config user.name dryrun \
		&& git add -A && git -c commit.gpgsign=false commit -qm base ) >/dev/null 2>&1 \
		|| note "WARNING: could not seed a git repo for 'git apply --check'"
	if ( cd "$TREE" && git apply --check -p1 --whitespace=nowarn "$PATCH" ) >/dev/null 2>&1; then
		note "git apply --check: PASS"
	else
		die "git apply --check FAILED — patch is malformed or context drifted"
	fi
fi

( cd "$TREE" && patch -p1 --dry-run -F0 < "$PATCH" >/dev/null ) \
	|| die "patch -p1 --dry-run FAILED"
note "patch -p1 --dry-run -F0: PASS"

( cd "$TREE" && patch -p1 -F0 < "$PATCH" >/dev/null )
grep -q "rtl8723bs/" "$TREE/drivers/staging/Makefile" \
	|| die "Makefile wiring did not apply"
grep -q "rtl8723bs/Kconfig" "$TREE/drivers/staging/Kconfig" \
	|| die "Kconfig wiring did not apply"
[ -f "$TREE/$DRV/Kconfig" ] || die "driver dir not created"
NDROP=$(cd "$TREE" && find "$DRV" -type f | wc -l | tr -d ' ')
[ "$NDROP" = "$NFILES" ] || die "created $NDROP files, expected $NFILES"
note "applied: $NDROP files created, both wiring lines present"

# ---- 6. ship it ----------------------------------------------------------
mkdir -p "$(dirname "$OUT")"
cp "$PATCH" "$OUT"
[ -z "$(tail -c1 "$OUT")" ] || die "$OUT has no trailing newline"
echo "== wrote $OUT =="
note "$(wc -l < "$OUT" | tr -d ' ') lines, src ref $SRC_REF, target ref $TARGET_REF"
note "gates: git apply --check PASS (where git exists), patch -p1 -F0 PASS"
note "unproven: compilation against $TARGET_REF — CI is the judge"
ok=1