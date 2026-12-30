#!/bin/sh
# Generate the LibreELEC kernel patch that adds the Remix mini board.
#
# Why generate instead of hand-writing: a patch that *creates* a file is
# context-free, but the hunk that touches arch/arm64/boot/dts/allwinner/Makefile
# is not.  Hand-written Makefile context goes stale the moment mainline or the
# LE patch series reorders that file, and LE's scripts/unpack fails the whole
# build with a confusing reject.  Generating from a known-good Makefile snapshot
# keeps the context reproducible and lets us dry-run it here.
#
# Usage:  make_kernel_patch.sh [output.patch]
#
#   KERNEL_MAKEFILE_LOCAL=/path/to/Makefile   preferred: build the Makefile hunk
#       against a snapshot you already have (extract it from the base tarball,
#       see step 2).  Offline, and pinned to the tree we actually build.
#   KERNEL_MAKEFILE_REF=v7.4-rc6              fallback: fetch that tag from
#       raw.githubusercontent.com.  Flaky from some networks and the tag may
#       not exist upstream, so this is the last resort, not the default.
#
# Emits: overlay/kernel/9000-arm64-dts-allwinner-add-Remix-mini-board-support.patch

set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
OVERLAY=$(cd "$HERE/.." && pwd)
DTS_SRC="$OVERLAY/kernel/sun50i-h64-remix-mini.dts"
OUT=${1:-"$OVERLAY/kernel/9000-arm64-dts-allwinner-add-Remix-mini-board-support.patch"}
REF=${KERNEL_MAKEFILE_REF:-v7.4-rc6}
DTB="sun50i-h64-remix-mini.dtb"
REL="arch/arm64/boot/dts/allwinner"

[ -f "$DTS_SRC" ] || { echo "ERROR: missing $DTS_SRC" >&2; exit 1; }

# macOS `mktemp -d` ignores $TMPDIR and always uses /var/folders, which is a
# different volume from /Volumes/HDD and makes the final `mv "$TMP/patch.txt" "$OUT"`
# fail with EXDEV.  Pass an explicit template so the temp dir lands on the
# output volume when TMPDIR is set there.
TMP=$(mktemp -d "${TMPDIR:-/tmp}/remix-mini-patch.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# ---- 1. sanity: the DTS must actually parse -----------------------------
# A real `dtc -I dts` run needs the kernel include path, which only exists
# inside an unpacked tree, so here we do the cheap structural check instead.
# The authoritative dtc pass happens in CI right after scripts/unpack — but CI
# has not run for this repo yet, and that is precisely how a board DTS missing
# its mandatory `/dts-v1/;` header shipped unnoticed (caught 2026-12-10 by a
# hand-built dtc against the real v7.4-rc6 tree).  So these textual checks are
# the only gate until CI is green; keep them conservative, and treat a green CI
# dtb job as replacing them, not as a reason to drop them.
echo "== DTS structural check =="

python3 - "$DTS_SRC" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
# strip comments and strings before counting braces
import re
s2 = re.sub(r"/\*.*?\*/", "", s, flags=re.S)
s2 = re.sub(r"//[^\n]*", "", s2)
s2 = re.sub(r'"(?:[^"\\]|\\.)*"', '""', s2)
bal = s2.count("{") - s2.count("}")
par = s2.count("(") - s2.count(")")
print("   brace balance: %d (must be 0)" % bal)
print("   paren balance: %d (must be 0)" % par)
if bal or par:
    sys.exit("DTS is unbalanced — fix before generating the patch")

# dtc refuses a tree with no `/dts-v1/;` header, and it does not say so at the
# offending file: dtc-parser.y has `sourcefile: headers memreserves devicetree`
# with `headers: header | header headers`, so the parser fails on the first
# node token it sees — which lives in an *included* dtsi, pointing the error at
# sun50i-a64.dtsi:16 instead of here.  This file shipped without the directive
# once and only a real compile caught it (2026-12-10).  Catch it textually.
# Run on s2 (comments stripped) so a directive mentioned only in a comment does
# not count.
if not re.search(r"^\s*/dts-v1/\s*;", s2, re.M):
    bases = re.findall(r'#\s*include\s*[<"]([^">]+\.dts)[">]', s2)
    if bases:
        sys.exit("no /dts-v1/; here, but this file includes .dts base(s) %s — "
                 "confirm one of them supplies the directive (that is how "
                 "sun50i-a64-pine64-lts.dts gets away without it)"
                 % ", ".join(bases))
    sys.exit("missing /dts-v1/; — dtc will reject the tree; see the comment "
             "above the directive in the DTS")
print("   /dts-v1/ header: present")
PY

# ---- 2. obtain a known-good Makefile snapshot ----------------------------
# The Makefile hunk below is anchored on real context lines, so the snapshot has
# to be the PRISTINE base file — the one our patch lands on top of.  Two
# sources, local preferred:
#
#   KERNEL_MAKEFILE_LOCAL=/path/to/Makefile
#       use this file.  Offline, and pinnable to the exact tarball we build
#       against.  Extract it with:
#         tar -xOf linux-<ver>.tar.gz linux-<ver>/$REL/Makefile > /tmp/Makefile
#
#   (unset) fetch "$REF" from raw.githubusercontent.com
#
# Why local is the default preference: the network fetch is the fragile part of
# this script, and it fails for reasons that have nothing to do with the patch.
# Measured 2026-12-10 from this LAN, raw.githubusercontent.com timed out after
# 25 s having received 0 bytes; and the tag named in $REF is not guaranteed to
# exist upstream at all.  A generator that cannot run offline cannot be re-run
# to prove a fix.
# MK_SRC records where the snapshot actually came from, because the closing
# summary used to claim "ref: $REF" unconditionally — which is false when a
# local snapshot was used, and a generator that misreports its own input is the
# kind of thing that later gets trusted for the wrong tree.
MK="$TMP/Makefile"
MK_SRC=""
if [ -n "${KERNEL_MAKEFILE_LOCAL:-}" ]; then
	[ -s "$KERNEL_MAKEFILE_LOCAL" ] || {
		echo "ERROR: KERNEL_MAKEFILE_LOCAL=$KERNEL_MAKEFILE_LOCAL is missing or empty" >&2
		exit 1; }
	cp "$KERNEL_MAKEFILE_LOCAL" "$MK"
	MK_SRC="$KERNEL_MAKEFILE_LOCAL"
	echo "== Makefile snapshot: $MK_SRC (local) =="
else
	echo "== fetching $REL/Makefile at $REF =="
	for i in 1 2 3; do
		if curl -fsSL --max-time 30 \
			-o "$MK" \
			"https://raw.githubusercontent.com/torvalds/linux/$REF/$REL/Makefile"; then
			MK_SRC="$REF (fetched from raw.githubusercontent.com)"
			break
		fi
		[ "$i" = 3 ] && { echo "ERROR: cannot fetch Makefile at $REF" >&2; exit 1; }
		sleep 2
	done
fi
[ -s "$MK" ] || { echo "ERROR: empty Makefile" >&2; exit 1; }

# The snapshot must not already carry our dtb line, or the hunk would insert a
# duplicate and the dry-run below would still pass (patch does not check for an
# existing line).  This is the one way to feed it a half-patched tree.
if grep -q "$DTB" "$MK"; then
	echo "ERROR: the Makefile snapshot already lists $DTB — it is not pristine." >&2
	echo "       Re-extract it from the base tarball (see KERNEL_MAKEFILE_LOCAL above)." >&2
	exit 1
fi

# ---- 3. build a two-file git-style patch --------------------------------
# Guarantee the DTS ends with a newline: `wc -l` undercounts a file whose last
# line is unterminated, which would corrupt the @@ header, and the next diff
# header would be concatenated onto "+};" (seen once, it breaks patch).
cp "$DTS_SRC" "$TMP/dts.txt"
if [ -s "$TMP/dts.txt" ] && [ -n "$(tail -c1 "$TMP/dts.txt")" ]; then
	echo "" >> "$TMP/dts.txt"
	echo "   (note: source DTS had no trailing newline; one was added)"
fi

{
	# --- new file: context-free ---
	echo "diff --git a/$REL/sun50i-h64-remix-mini.dts b/$REL/sun50i-h64-remix-mini.dts"
	echo "new file mode 100644"
	echo "--- /dev/null"
	echo "+++ b/$REL/sun50i-h64-remix-mini.dts"
	NL=$(wc -l < "$TMP/dts.txt" | tr -d ' ')
	echo "@@ -0,0 +1,$NL @@"
	sed 's/^/+/' "$TMP/dts.txt"

	# --- Makefile: anchored on the pine64-plus line, which has been stable
	#     for years.  Insert our dtb right after it. ---
	anchor=$(grep -n "sun50i-a64-pine64-plus.dtb" "$MK" | head -1 | cut -d: -f1)
	[ -n "$anchor" ] || { echo "ERROR: anchor line not found in Makefile" >&2; exit 1; }

	start=$((anchor - 3)); [ "$start" -lt 1 ] && start=1
	# context window: 3 lines before, the anchor, 3 lines after
	end=$((anchor + 3))
	total=$((end - start + 1))

	echo "diff --git a/$REL/Makefile b/$REL/Makefile"
	echo "--- a/$REL/Makefile"
	echo "+++ b/$REL/Makefile"
	echo "@@ -${start},${total} +${start},$((total + 1)) @@"

	awk -v s="$start" -v e="$end" -v a="$anchor" -v dtb="$DTB" '
	  NR >= s && NR <= e {
	    if (NR == a) { print " " $0; print "+dtb-$(CONFIG_ARCH_SUNXI) += " dtb; next }
	    print " " $0
	  }
	' "$MK"
} > "$TMP/patch.txt"

# ---- 4. dry-run it against a fake tree ----------------------------------
mkdir -p "$TMP/tree/$REL"
cp "$MK" "$TMP/tree/$REL/Makefile"
( cd "$TMP/tree" && patch -p1 --dry-run -F3 < "$TMP/patch.txt" >/dev/null ) \
	|| { echo "ERROR: dry-run failed" >&2; exit 1; }
( cd "$TMP/tree" && patch -p1 -F3 < "$TMP/patch.txt" >/dev/null )
grep -q "$DTB" "$TMP/tree/$REL/Makefile" \
	|| { echo "ERROR: Makefile hunk did not apply" >&2; exit 1; }
[ -f "$TMP/tree/$REL/sun50i-h64-remix-mini.dts" ] \
	|| { echo "ERROR: DTS was not created" >&2; exit 1; }
# the applied file must be byte-identical to what we intended to ship
cmp -s "$TMP/tree/$REL/sun50i-h64-remix-mini.dts" "$TMP/dts.txt" \
	|| { echo "ERROR: applied DTS differs from source" >&2; exit 1; }

mv "$TMP/patch.txt" "$OUT"

echo "== wrote $OUT =="
echo "   lines: $(wc -l < "$OUT" | tr -d ' ')  dtb: $DTB"
echo "   Makefile snapshot: ${MK_SRC:-unknown}"
echo "   dry-run against that snapshot: PASS"