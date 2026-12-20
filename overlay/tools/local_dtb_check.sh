#!/bin/sh
# Compile ONE board DTB locally and run the project's DTB gate on it — without
# Kbuild, without a cross toolchain, and without installing anything.
#
# WHY THIS EXISTS
# ---------------
# `make dtbs` is the authoritative check and it cannot run on this Mac:
# scripts/Kconfig.include:65 calls scripts/cc-version.sh, v7.4-rc6 demands
# Clang >= 17.0.1, and Apple clang 17 reports 17.0.0, so the build dies with
# "Sorry, this C compiler is not supported" and produces zero .dtb files
# (measured 2026-12-09, MAKE_EXIT=2).  Swapping in a newer clang from brew to
# get past that check would be "passing for the sake of passing" — a DTB built
# with a compiler combination the kernel does not support is worse than no
# answer at all.  So that route is refused, and documented in
# docs/移植对照表.md §5.3b.
#
# But refusing the compiler-version gate is NOT the same as refusing to prove
# anything.  scripts/dtc is a self-contained HOST tool: its sources, its
# flex/bison inputs and its build flags all live in the tree, and the exact
# command `make dtbs` runs is written down in scripts/Makefile.dtbs (`cmd_dtc`).
# So we compile the tree's own dtc as a plain host program and then copy that
# command verbatim.  Nothing in the kernel tree is modified, no compiler is
# replaced, nothing is installed.
#
# THIS IS WHAT IT CAUGHT
# ----------------------
# On its first run (2026-12-10) this found a real defect: the board DTS was
# missing its mandatory `/dts-v1/;` header, so dtc refused the whole tree with
#     Error: arch/arm64/boot/dts/allwinner/sun50i-a64.dtsi:16.1-2 syntax error
#     FATAL ERROR: Unable to parse input tree
# — an error pointing at an *included* file, far from the cause.  Without this
# script that defect would have stayed on the "unverified" list until CI ran,
# and CI had not run.  Full write-up: docs/移植对照表.md §3.1.
#
# WHAT IT DOES **NOT** PROVE  (do not over-read a green run)
# ----------------------------------------------------------
#   * `make dtbs` as a whole — that compiles EVERY arm64 DTB, and LE's 227
#     patches could break a different board while ours stays fine.
#   * `make modules` / rtw88_8723bs.ko — a different toolchain path entirely.
#   * that `dtb-y` is actually picked up by Kbuild (the Makefile line is there;
#     "Kbuild will choose it" is an inference, not a measurement).
#   * anything about the device.  A DTB that compiles is not a DTB that boots.
#   * one unmeasured assumption: cmd_dtc uses $(HOSTCC) -E, which on Linux is
#     gcc; here it is Apple clang.  For DTS input (only #include and macro
#     constants) the two should be equivalent, but that is reasoning, not a
#     measurement.  CI remains the final judge.
#
# Usage:  local_dtb_check.sh <kernel-tree> [board-name]
#           <kernel-tree>   a tree prepared by ci_prepare_tree.sh
#           [board-name]    default: sun50i-h64-remix-mini
#
# Env overrides:
#   HOSTCC      C compiler for the `cpp` step and for building dtc  (default: clang)
#   FLEX        (default: flex)
#   BISON       (default: bison)
#   DTC_BIN     reuse an already-built dtc instead of compiling one
#   DTC_CACHE   where to keep the built dtc          (default: ${TMPDIR:-/tmp}/remix-mini-dtc)
#
# Exit: 0 = the DTB built and every assertion passed.  Non-zero otherwise.

set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
OVERLAY=$(cd "$HERE/.." && pwd)

BOARD=${2:-sun50i-h64-remix-mini}
REL=arch/arm64/boot/dts/allwinner
HOSTCC=${HOSTCC:-clang}
FLEX=${FLEX:-flex}
BISON=${BISON:-bison}
DTC_CACHE=${DTC_CACHE:-${TMPDIR:-/tmp}/remix-mini-dtc}

die()  { echo "ERROR: $*" >&2; exit 1; }
note() { echo "  $*"; }

# ---- 0. inputs ------------------------------------------------------------
TREE=${1:?usage: local_dtb_check.sh <kernel-tree> [board-name]}
[ -d "$TREE" ] || die "no such kernel tree: $TREE"
TREE=$(cd "$TREE" && pwd)
[ -f "$TREE/Makefile" ] || die "$TREE has no Makefile — not a kernel tree"
[ -d "$TREE/scripts/dtc" ] || die "$TREE has no scripts/dtc — cannot build a dtc"
[ -f "$TREE/$REL/$BOARD.dts" ] || die "no $TREE/$REL/$BOARD.dts"

for t in "$HOSTCC" "$FLEX" "$BISON" python3; do
	command -v "$t" >/dev/null 2>&1 || die "missing required tool: $t"
done

IPFX=$TREE/scripts/dtc/include-prefixes
[ -d "$IPFX" ] || die "no $IPFX (include-prefixes symlinks missing)"

echo "== local DTB check: $BOARD =="
note "tree    : $TREE"
note "board   : $REL/$BOARD.dts"
note "hostcc  : $HOSTCC ($("$HOSTCC" --version 2>&1 | head -1))"

# Consistency, not correctness: the tree's copy should be what the overlay
# ships.  A mismatch means the tree is stale or hand-edited, and then this
# script is proving something other than the overlay.
if [ -f "$OVERLAY/kernel/$BOARD.dts" ]; then
	if cmp -s "$TREE/$REL/$BOARD.dts" "$OVERLAY/kernel/$BOARD.dts"; then
		note "tree copy == overlay source: identical"
	else
		note "WARNING: the tree's $BOARD.dts DIFFERS from overlay/kernel/$BOARD.dts."
		note "         Re-run ci_prepare_tree.sh (delete the .remix-mini-prepared"
		note "         stamp first) so this proves the overlay and not a hand edit."
	fi
else
	note "WARNING: no overlay/kernel/$BOARD.dts to compare against"
fi

mkdir -p "$DTC_CACHE"

# ---- 1. build the tree's own dtc -----------------------------------------
DTC=${DTC_BIN:-$DTC_CACHE/dtc}
if [ -n "${DTC_BIN:-}" ]; then
	[ -x "$DTC" ] || die "DTC_BIN=$DTC_BIN is not executable"
	note "dtc      : $DTC (from DTC_BIN, not rebuilt)"
else
	# Rebuild only when the binary is missing or older than any dtc source.
	# `find -newer` gives that without parsing mtimes by hand.
	need=1
	if [ -x "$DTC" ]; then
		newest=$(find "$TREE/scripts/dtc" \
			\( -name '*.c' -o -name '*.h' -o -name '*.l' -o -name '*.y' \) \
			-newer "$DTC" -print -quit 2>/dev/null)
		[ -z "$newest" ] && need=0 && note "dtc      : $DTC (cached, sources unchanged)"
	fi
	if [ "$need" = 1 ]; then
		note "dtc      : building from $TREE/scripts/dtc ..."
		"$FLEX"  -o "$DTC_CACHE/dtc-lexer.lex.c"   "$TREE/scripts/dtc/dtc-lexer.l"
		"$BISON" -d -o "$DTC_CACHE/dtc-parser.tab.c" "$TREE/scripts/dtc/dtc-parser.y"
		# Flags mirror scripts/dtc/Makefile: HOST_EXTRACFLAGS += -I $(src)/libfdt
		# and -DNO_YAML, plus -I $(src) for the two generated files.
		# shellcheck disable=SC2086
		( cd "$TREE/scripts/dtc" && "$HOSTCC" -O1 -w -std=gnu11 \
			-I. -I"$DTC_CACHE" -Ilibfdt -I"$TREE/include" -DNO_YAML \
			-o "$DTC_CACHE/dtc" \
			dtc.c flattree.c fstree.c data.c livetree.c treesource.c \
			srcpos.c checks.c util.c \
			"$DTC_CACHE/dtc-lexer.lex.c" "$DTC_CACHE/dtc-parser.tab.c" ) \
			|| die "could not build dtc from the tree's own sources"
		note "dtc      : $($DTC --version 2>&1 | head -1)"
	fi
fi

# ---- 2. compile the DTB, copying scripts/Makefile.dtbs `cmd_dtc` verbatim ---
#   cmd_dtc = $(HOSTCC) -E $(dtc_cpp_flags) -x assembler-with-cpp -o $(dtc-tmp) $< ;
#             $(DTC) -o $@ -b 0 -i $(dir $<) $(DTC_INCLUDE) $(DTC_FLAGS) -d ... $(dtc-tmp)
# with dtc_cpp_flags = -nostdinc -I $(DTC_INCLUDE) -undef -D__DTS__
# and DTC_FLAGS = -Wno-unique_unit_address plus the KBUILD_EXTRA_WARN silencers.
# `-@` is deliberately NOT added: this board is a primitive DTB, not a base for
# overlays, so Makefile.dtbs leaves it off.
DTS_TMP="$DTC_CACHE/$BOARD.dts.tmp"
DTB="$DTC_CACHE/$BOARD.dtb"
BOARD_DTS="$TREE/$REL/$BOARD.dts"

echo "== compile =="
"$HOSTCC" -E -nostdinc -I "$IPFX" -undef -D__DTS__ -x assembler-with-cpp \
	-o "$DTS_TMP" "$BOARD_DTS" || die "cpp failed on $BOARD_DTS"
[ -s "$DTS_TMP" ] || die "cpp produced an empty file"

"$DTC" -o "$DTB" -b 0 -i "$TREE/$REL" -i "$IPFX" \
	-Wno-unique_unit_address -Wno-unit_address_vs_reg \
	-Wno-avoid_unnecessary_addr_size -Wno-alias_paths \
	-Wno-interrupt_map -Wno-simple_bus_reg \
	"$DTS_TMP" || die "dtc refused $BOARD_DTS (see the error above)"

# 1. real DTB, not an error page: magic is 0xd00dfeed
magic=$(od -An -tx1 -N4 "$DTB" | tr -d ' \n')
[ "$magic" = "d00dfeed" ] || die "output is not a DTB (magic=$magic)"
note "dtb      : $DTB ($(wc -c < "$DTB" | tr -d ' ') bytes, magic $magic)"

# ---- 3. the gate ----------------------------------------------------------
# Same script CI uses, and it proves itself first.
echo "== gate =="
python3 "$OVERLAY/tools/assert_board_dtb.py" --selftest || die "selftest failed"
DECOMPILED="$DTC_CACHE/$BOARD.decompiled.dts"
"$DTC" -I dtb -O dts -o "$DECOMPILED" "$DTB" 2>/dev/null \
	|| "$DTC" -I dtb -O dts -o "$DECOMPILED" "$DTB" \
	|| die "could not decompile $DTB"
python3 "$OVERLAY/tools/assert_board_dtb.py" "$DECOMPILED" \
	|| die "the DTB does not carry what this board needs"

echo
echo "RESULT: PASS — $BOARD.dtb compiles and carries every asserted node/value."
echo "Remember what this does NOT prove (see the header of this script):"
echo "  make dtbs as a whole, make modules / rtw88_8723bs.ko, Kbuild picking up dtb-y,"
echo "  and above all: nothing about the device."