#!/usr/bin/env python3
"""Assert the Remix mini board DTB carries what this hardware needs.

Single source of truth for the DTB gate.  Two callers, so the checks can never
drift apart:

  .github/workflows/kernel-proof.yml   job `dtb`, on Linux CI, against the DTB
                                       that `make dtbs` really produced
  overlay/tools/local_dtb_check.sh     the same checks on a Mac, against a DTB
                                       built by a hand-compiled `dtc`

INPUT is a DTS **decompiled from a DTB** (`dtc -I dtb -O dts`), not a source
.dts.  That is deliberate: the compiled result is what the bootloader consumes,
and checking it catches things a source-level glance cannot — a reserved-memory
node the kernel would silently reject, a PWM period off by one, a node left
`status = "disabled"` by an inherited override.

WHY PARSE INSTEAD OF GREP
-------------------------
`dtc -O dts` emits property values in HEX: clock-frequency comes back as
0x16e3600 and the 42 ns PWM period as 0x2a.  Grepping for the decimal literals
24000000 / 42 would therefore fail on a perfectly good DTB.  int(tok, 0) below
accepts both bases.

WHY ANCHOR NODE NAMES
---------------------
A plain substring grep for `ethernet-phy@1` would also "pass" on a file that
only contains `ethernet-phy@1a`.  Measured 2026-12-10 with a deliberate
collision fixture.  So node names are matched against the node's OPENING line.
Every name here is a node name (`ac200-clock`, not `&ac200`) — a label is not
guaranteed to survive compilation, so matching on one can pass on nothing.

THE LABEL PREFIX IS OPTIONAL, NOT ABSENT
----------------------------------------
Whether `dtc -I dtb -O dts` re-emits a `label:` prefix depends on whether the
DTB was compiled with `dtc -@` (a __symbols__ section).  Measured 2026-12-11
on two real DTBs from the same tree:

  * LibreELEC's build (build_mt linux) compiles with symbols — its board.dts
    decompiles to `hdmi_sound: sound-hdmi {`, `ac200_pwm_clk: ac200-clock {`.
    Run 48821965078 failed 8/9 nodes against the old label-free regex.
  * a bare `make dtbs` (kernel-proof's dtb job) does not — same nodes come out
    as `sound-hdmi {`, `ac200-clock {`, and that job passes.

Both are the same node.  node_open_re() below therefore accepts an optional
`label:` prefix; the anchored name+`{` still cannot match a substring
collision, and a __symbols__ entry (`label = "/path";`) has no `{`, so it can
never masquerade as a node opening.  The selftest carries both cases.

VALIDATION (2026-12-10, real data, not inference)
------------------------------------------------
* Real DTB from the real v7.4-rc6 tree: 31943 bytes, magic d0 0d fe ed.  All 9
  node names present; CMA size 0x14000000 = 335544320 = 320 MiB;
  ac200-clock clock-frequency 24000000 with pwms period 42 (controller phandle
  0x55); sound-hdmi status "okay".  Exit 0.
* Six deliberately broken fixtures (`--selftest`): decimal literals instead of
  hex, CMA 384 MiB, PWM period 41, sound-hdmi disabled, node deleted.  Each one
  must fail with the matching message — i.e. the gate is not vacuous.

What this does NOT prove: that `make dtbs` as a whole succeeds (it compiles
every arm64 DTB), or that any of this works on the device.  See
docs/移植对照表.md §4.
"""

import re
import sys
import tempfile
import os

# Node names that must survive compilation.  Each was read out of the real base
# tree / LE patch 0507, not guessed:
#   ac200-clock         our board DTS — the CKI_24M pwm-clock (Armbian root-cause fix)
#   ethernet-phy-control our board DTS — LE's x-powers,ac200-ephy-ctl idiom
#   sound-hdmi          injected into sun50i-a64.dtsi by LE patch 0507
#   mfd@10              AXP803 PMIC on RSB
#   wifi@1              RTL8723BS on mmc1
#   ethernet-phy@1      AC200 EPHY under &mdio
#   pmic@3a3            AXP803 address on RSB
#   linux,cma           the 320 MiB reserved-memory pool
#   r-pwm-pin           a64.dtsi:1412 — PL10 / s_pwm, feeds CKI_24M
NODES = [
    "ac200-clock",
    "ethernet-phy-control",
    "sound-hdmi",
    "mfd@10",
    "wifi@1",
    "ethernet-phy@1",
    "pmic@3a3",
    "linux,cma",
    "r-pwm-pin",
]

CMA_BYTES = 0x14000000          # 335544320 = 320 MiB, the Armbian-proven value
CMA_MIB = CMA_BYTES // (1024 * 1024)
AC200_HZ = 24000000             # CKI_24M
AC200_PERIOD_NS = 42            # load-bearing: clk-pwm.c wants DIV_ROUND_UP(1e9, 24e6)


def node_open_re(name):
    """Regex matching a node's OPENING line, with an optional `label:` prefix.

    `dtc -I dtb -O dts` re-emits labels only when the DTB carries __symbols__
    (compiled with `dtc -@`).  LE's build does; a bare `make dtbs` does not —
    see the module docstring.  The optional group consumes `label:` when
    present; the anchored `name{` still rejects substring collisions, and a
    __symbols__ assignment (`label = "/path";`) contains no `{` so it can never
    match.  block() uses the same shape anchored on a newline instead of ^.
    """
    label = r"(?:[A-Za-z_][A-Za-z0-9_]*:[ \t]*)?"
    return label + re.escape(name) + r"[ \t]*\{"


def block(text, name):
    """Return the body of the first `name { ... };` node, or None."""
    m = re.search(r"\n[ \t]*" + node_open_re(name), text)
    if not m:
        return None
    i = text.index("{", m.start())
    depth = 0
    for j in range(i, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[i:j + 1]
    raise ValueError("unbalanced braces in node '%s'" % name)


def cells(body, prop):
    """Return the integer cells of `<...>` for `prop`, or None if absent."""
    m = re.search(re.escape(prop) + r"\s*=\s*<([^>]*)>", body)
    if not m:
        return None
    return [int(tok, 0) for tok in re.findall(r"0x[0-9a-fA-F]+|\d+", m.group(1))]


def strings(body, prop):
    """Return the quoted strings of `prop`, or None."""
    m = re.search(re.escape(prop) + r"\s*=\s*([^;]*);", body)
    if not m:
        return None
    return re.findall(r'"([^"]*)"', m.group(1))


def check(text):
    """Return a list of failure messages.  Empty list == the DTB is good."""
    fails = []

    for name in NODES:
        if not re.search(r"^[ \t]*" + node_open_re(name), text, re.M):
            fails.append("MISSING NODE: %s" % name)

    # CMA must be the 320 MiB proved on Armbian, not LE's 384 MiB kernel
    # fallback.  A rejected reserved-memory node does not error — the kernel
    # silently falls back to CONFIG_CMA_SIZE_MBYTES, which on LE is *larger*,
    # so this can only be caught by reading the compiled DTB.
    cma_body = block(text, "linux,cma")
    if cma_body is None:
        pass  # already reported above
    else:
        cma = cells(cma_body, "size")
        if cma != [CMA_BYTES]:
            fails.append("CMA size = %s, expected [%d] (%d MiB) — the "
                         "reserved-memory node was rejected"
                         % (cma, CMA_BYTES, CMA_MIB))

    # The pwm-clock that feeds AC200's CKI_24M.  42 (not 41) is load-bearing:
    # clk-pwm.c rejects a clock-frequency that disagrees with
    # DIV_ROUND_UP(1e9, 24e6) = 42, and pwm-sun4i.c only sets bypass when
    # period * clk_rate lands in [1e9, 2e9) — 42 ns * 24 MHz = 1.008e9.
    clk_body = block(text, "ac200-clock")
    if clk_body is not None:
        freq = cells(clk_body, "clock-frequency")
        pwms = cells(clk_body, "pwms")
        if freq != [AC200_HZ]:
            fails.append("ac200-clock clock-frequency = %s, expected [%d]"
                         % (freq, AC200_HZ))
        elif not pwms or len(pwms) != 4 or pwms[2] != AC200_PERIOD_NS:
            fails.append("ac200-clock pwms = %s, expected 4 cells with period %d"
                         % (pwms, AC200_PERIOD_NS))

    # AC200 EPHY must consume the ephy-ctl clock/reset provider.  On 2026-12-30
    # 方案 A deleted these properties; eth0 appeared and the PHY ID read, but
    # `ip link set eth0 up` timed out with Link detected: no because
    # ac200_ephy_config_init() needs the ephy-ctl gate clock for analog tuning.
    # 9001 restores the MFD device creator; these properties must stay wired.
    phy_body = block(text, "ethernet-phy@1")
    if phy_body is not None:
        for prop in ("clocks", "resets"):
            val = cells(phy_body, prop)
            if not val or val[0] == 0:
                fails.append("ethernet-phy@1 %s = %s, expected a nonzero "
                             "ac200_ephy_ctl phandle" % (prop, val))
        names = strings(phy_body, "reset-names")
        if not names or "phy" not in names:
            fails.append("ethernet-phy@1 reset-names = %s, expected 'phy' "
                         "(phylib releases the reset by this name)"
                         % (names,))

    # HDMI audio must be enabled.  status is a string property, and an
    # inherited `status = "disabled"` from the base dtsi is the easy mistake.
    hdmi_body = block(text, "sound-hdmi")
    if hdmi_body is not None and "okay" not in hdmi_body:
        fails.append('sound-hdmi is not status = "okay"')

    return fails


def report(text):
    """Print a human-readable summary and return the failure list."""
    fails = check(text)
    ok_nodes = [n for n in NODES
                if re.search(r"^[ \t]*" + node_open_re(n), text, re.M)]
    print("  nodes present: %d/%d" % (len(ok_nodes), len(NODES)))
    for n in ok_nodes:
        print("    node ok: %s" % n)
    cma_body = block(text, "linux,cma")
    if cma_body is not None:
        cma = cells(cma_body, "size")
        if cma == [CMA_BYTES]:
            print("  CMA %d MiB ok" % CMA_MIB)
        else:
            print("  CMA size = %s (expected [%d])" % (cma, CMA_BYTES))
    clk_body = block(text, "ac200-clock")
    if clk_body is not None:
        freq = cells(clk_body, "clock-frequency")
        pwms = cells(clk_body, "pwms")
        if freq == [AC200_HZ] and pwms and len(pwms) == 4:
            print("  AC200 CKI_24M pwm-clock ok (%d Hz / %d ns, controller "
                  "phandle %#x)" % (freq[0], pwms[2], pwms[0]))
        else:
            print("  AC200 clock: freq=%s pwms=%s" % (freq, pwms))
    phy_body = block(text, "ethernet-phy@1")
    if phy_body is not None:
        clk = cells(phy_body, "clocks")
        rst = cells(phy_body, "resets")
        names = strings(phy_body, "reset-names")
        print("  AC200 EPHY ephy-ctl wiring: clocks=%s resets=%s reset-names=%s"
              % (clk, rst, names))
    hdmi_body = block(text, "sound-hdmi")
    if hdmi_body is not None and "okay" in hdmi_body:
        print("  sound-hdmi enabled ok")
    if fails:
        for f in fails:
            print("FAIL:", f)
    return fails


# ---------------------------------------------------------------------------
# selftest: prove the gate is not vacuous
# ---------------------------------------------------------------------------
GOOD = """\
/ {
	sound-hdmi {
		compatible = "allwinner,sun8i-a83t-hdmi-audio";
		status = "okay";
	};
	wifi@1 {
		reg = <1>;
	};
	mfd@10 {
		ethernet-phy-control {
			compatible = "x-powers,ac200-ephy-ctl";
		};
		ethernet-phy@1 {
			compatible = "ethernet-phy-id0044.1400", "ethernet-phy-ieee802.3-c22";
			reg = <1>;
			clocks = <0x43>;
			resets = <0x42>;
			reset-names = "phy";
			reset-assert-us = <0x2710>;
			reset-deassert-us = <0xc350>;
		};
	};
	pmic@3a3 {
		compatible = "x-powers,axp803";
	};
	r-pwm-pin {
		pins = "PL10";
		function = "s_pwm";
	};
	ac200-clock {
		compatible = "pwm-clock";
		clock-frequency = <0x16e3600>;
		pwms = <0x55 0x00 0x2a 0x00>;
	};
	linux,cma {
		compatible = "shared-dma-pool";
		reusable;
		size = <0x14000000>;
		linux,cma-default;
	};
};
"""


def selftest():
    """Each case: (name, mutated text, substring that must appear in failures)."""
    # The same tree the way LE's build decompiles it: every node that carries a
    # label in the source comes back with a `label:` prefix.  Label names copied
    # verbatim from run 48821965078's out/board.dts (hdmi_sound, ac200_pwm_clk,
    # rtl8723bs, ac200, axp803, ...).  linux,cma keeps no label there either.
    labeled = GOOD
    for _label, _node in [
        ("hdmi_sound", "sound-hdmi"),
        ("rtl8723bs", "wifi@1"),
        ("ac200", "mfd@10"),
        ("ac200_ephy_ctl", "ethernet-phy-control"),
        ("ac200_ephy", "ethernet-phy@1"),
        ("axp803", "pmic@3a3"),
        ("r_pwm_pin", "r-pwm-pin"),
        ("ac200_pwm_clk", "ac200-clock"),
    ]:
        labeled = re.sub(r"^([ \t]*)" + re.escape(_node) + r" \{",
                         r"\1" + _label + r": " + _node + " {",
                         labeled, flags=re.M)

    cases = [
        ("good (hex, as dtc emits it)", GOOD, None),
        # dtc emits hex; a hand-written decimal-literal doc must still pass,
        # which is what int(tok, 0) is for.
        ("decimal literals instead of hex",
         GOOD.replace("0x16e3600", "24000000").replace("0x2a", "42")
              .replace("0x14000000", "335544320"), None),
        # LE's kernel build compiles DTBs with __symbols__, so the decompile
        # carries `label:` prefixes.  Must pass — this is the case run
        # 48821965078 failed 8/9 on before node_open_re() existed.
        ("label-prefixed nodes (dtc -@ / __symbols__)", labeled, None),
        # ...and a surviving symbol must NOT resurrect a deleted node: the
        # assignment lines carry no `{`, so they can never match an opening.
        ("symbol survives, node deleted",
         re.sub(r"\tac200-clock \{.*?\n\t\};\n", "", GOOD, flags=re.S)
         + '\n__symbols__ {\n\tac200_pwm_clk = "/ac200-clock";\n};\n',
         "ac200-clock"),
        # LE's kernel fallback is 384 MiB, i.e. LARGER than what we want.  A
        # rejected reserved-memory node is silent, so only this catches it.
        ("CMA fell back to 384 MiB",
         GOOD.replace("0x14000000", "0x18000000"), "CMA size"),
        # 41 vs 42: clk-pwm.c rejects a frequency that disagrees with
        # DIV_ROUND_UP(1e9, 24e6).  Off by one, and AC200 has no crystal.
        ("PWM period 41 instead of 42",
         GOOD.replace("0x2a", "0x29"), "period 42"),
        ("sound-hdmi left disabled",
         GOOD.replace('status = "okay";\n\t};\n\twifi@1',
                      'status = "disabled";\n\t};\n\twifi@1'),
         'sound-hdmi is not status'),
        ("ac200-clock node deleted entirely",
         re.sub(r"\tac200-clock \{.*?\n\t\};\n", "", GOOD, flags=re.S),
         "ac200-clock"),
        # 方案 A (2026-12-30): deleting clocks/resets makes eth0 appear but
        # leaves Link detected: no.  The gate must reject this DTB.
        ("方案 A: PHY clocks/resets removed",
         GOOD.replace("\t\t\tclocks = <0x43>;\n", "")
             .replace("\t\t\tresets = <0x42>;\n", "")
             .replace('\t\t\treset-names = "phy";\n', ""),
         "ethernet-phy@1 clocks"),
        ("PHY reset-names missing 'phy'",
         GOOD.replace('reset-names = "phy";', 'reset-names = "wrong";'),
         "reset-names"),
    ]

    rc = 0
    for name, text, expect in cases:
        fails = check(text)
        if expect is None:
            verdict = "PASS" if not fails else "FAIL"
            if fails:
                rc = 1
                print("  %-38s %s :: unexpected %s" % (name, verdict, fails))
            else:
                print("  %-38s %s" % (name, verdict))
        else:
            hit = any(expect in f for f in fails)
            verdict = "PASS" if hit else "FAIL"
            if not hit:
                rc = 1
                print("  %-38s %s :: expected a failure mentioning %r, got %s"
                      % (name, verdict, expect, fails))
            else:
                print("  %-38s %s (rejected: %s)" % (name, verdict, fails[0]))
    return rc


def main(argv):
    if len(argv) == 2 and argv[1] == "--selftest":
        print("== assert_board_dtb.py --selftest ==")
        rc = selftest()
        print("selftest: %s" % ("PASS" if rc == 0 else "FAIL"))
        return rc
    if len(argv) != 2:
        sys.stderr.write("usage: %s <decompiled-board.dts> | --selftest\n"
                         % os.path.basename(argv[0]))
        return 2
    path = argv[1]
    if not os.path.isfile(path):
        sys.stderr.write("ERROR: no such file: %s\n" % path)
        return 2
    with open(path, encoding="utf-8", errors="replace") as fh:
        text = fh.read()
    print("== asserting %s ==" % path)
    fails = report(text)
    if fails:
        print("RESULT: FAIL (%d)" % len(fails))
        return 1
    print("RESULT: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))