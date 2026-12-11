#!/bin/sh
# Seed pre-fetched upstream tarballs into LibreELEC's sources/ tree, so the
# build never has to reach a host the CI runner cannot.
#
# WHY THIS EXISTS
# ---------------
# GitHub's hosted runners cannot reach busybox.net.  Measured 2026-12-11 on
# runs 48688201231 (minimal) and 48688206877 (full): every attempt died with
#
#     curl: (28) Failed to connect to busybox.net port 443 after 30002 ms
#
# five times per run, and the build gave up at busybox:init (seq 69 of 79).
# The URL itself is fine — the identical tarball was fetched and sha-verified
# from a developer machine the same day — so this is runner egress, not a dead
# upstream, and no amount of retrying fixes it.
#
# LibreELEC's mirror fallback cannot rescue it either.  DISTRO_MIRROR comes
# from distributions/LibreELEC/options and is https://sources.libreelec.tv/mirror.
# That mirror's /busybox/ directory carries 1.24.2 through 1.31.1 plus one git
# snapshot and nothing newer: verified 2026-12-11 by listing it, and by probing
# 1.35.0 / 1.36.0 / 1.36.1 / 1.38.0 directly (all HTTP 404).  So
# PACKAGE_MIRROR (scripts/get_archive:23) can never answer for this package.
#
# WHAT IT DOES
# ------------
# For each line of seed-manifest.tsv — "<pkgname><TAB><filename>" — it
#
#   1. locates that package's package.mk under $LE/packages and reads PKG_NAME,
#      PKG_VERSION, PKG_SHA256 and PKG_URL out of it.  The manifest carries no
#      hash of its own, so expectation and check share one source;
#   2. sha256's the seeded file and refuses to install it on any mismatch;
#   3. checks the archive really is that package's source tree (top-level dir
#      "<pkg>-<version>/"), so a hash-matching but wrong file cannot slip in;
#   4. installs it as $LE/sources/<pkg>/<filename> together with the two stamp
#      files scripts/get expects: <file>.url and <file>.sha256.
#
# With all three present and the stamp equal to PKG_SHA256,
# _get_file_already_downloaded() (scripts/get_archive:4-11) returns 0 and the
# package is never fetched — the build needs no network access to busybox.net.
#
# The .url stamp's CONTENT is never read by LibreELEC (only its existence is,
# get_archive:5), but the real upstream URL is written anyway so provenance is
# visible in the tree instead of implied.  ${PKG_NAME} and ${PKG_VERSION} are
# expanded textually; a PKG_URL using any other variable would be written
# unexpanded, which is cosmetic only.
#
# WHAT IT DOES NOT PROVE
# ----------------------
# It removes one known network dependency.  Other packages may have their own
# unreachable hosts — the 2026-12-11 runs died at seq 69, so seq 78-79 never
# ran and their sources were never exercised.  This script is where such a case
# gets added: one manifest line, each with its own measured evidence.
#
# Usage: seed_sources.sh <le-root> <seed-dir>
#   e.g. seed_sources.sh le vendor/sources

set -eu

LE=${1:?"usage: $0 <le-root> <seed-dir>"}
SEED=${2:?"usage: $0 <le-root> <seed-dir>"}
HERE=$(cd "$(dirname "$0")" && pwd)
MANIFEST=${SEED_MANIFEST:-"$HERE/seed-manifest.tsv"}
TAB=$(printf '\t')

[ -d "$LE" ]   || { echo "ERROR: no such LibreELEC tree: $LE" >&2; exit 1; }
[ -d "$SEED" ] || { echo "ERROR: no such seed dir: $SEED" >&2; exit 1; }
[ -f "$MANIFEST" ] || { echo "ERROR: no such manifest: $MANIFEST" >&2; exit 1; }

note() { echo "  $*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }

sha256_of() {
  # sha256sum is coreutils (what the runner has); shasum is perl (macOS).
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# Read one "KEY=value" out of a package.mk.  Values are quoted in LE's
# recipes, so strip one layer of quotes.
pkg_var() { # pkg_var <file> <key>
  sed -n "s/^$2=//p" "$1" | head -1 | sed -e 's/^"//' -e 's/"$//'
}

n=0
while IFS="$TAB" read -r pkg file || [ -n "$pkg" ]; do
  case "$pkg" in ''|'#'*) continue ;; esac
  [ -n "$file" ] || die "manifest line for '$pkg' has no filename"

  echo "== seeding $pkg from $file =="

  # ---- 1. the recipe is the authority ---------------------------------
  mk=$(find "$LE/packages" -type f -path "*/$pkg/package.mk" -print 2>/dev/null)
  nmks=$(printf '%s\n' "$mk" | grep -c . || true)
  [ "$nmks" -ge 1 ] || die "no package.mk found for '$pkg' under $LE/packages"
  if [ "$nmks" -gt 1 ]; then
    printf '%s\n' "$mk" | sed 's/^/       /'
    die "$nmks packages named '$pkg' — cannot tell which recipe to trust"
  fi
  mk=$(printf '%s\n' "$mk" | head -1)

  p_name=$(pkg_var "$mk" PKG_NAME)
  p_ver=$(pkg_var "$mk" PKG_VERSION)
  p_sha=$(pkg_var "$mk" PKG_SHA256)
  p_url=$(pkg_var "$mk" PKG_URL)

  [ -n "$p_name" ] || die "$mk has no PKG_NAME"
  [ "$p_name" = "$pkg" ] || die "$mk declares PKG_NAME=$p_name, manifest says $pkg"
  [ -n "$p_ver" ] || die "$mk has no PKG_VERSION"
  [ -n "$p_sha" ] || die "$mk has no PKG_SHA256 — cannot verify the seed"

  # LE derives PKG_SOURCE_NAME as "<pkg>-<version>.<ext>" for an https URL
  # (config/functions:1420-1448).  Assert our filename matches that shape, so
  # the path we install to is the path scripts/get will look for.
  case "$file" in
    "$pkg-$p_ver".*) : ;;
    *) die "$mk's PKG_VERSION is $p_ver but the seed file is '$file'" ;;
  esac

  src="$SEED/$pkg/$file"
  [ -f "$src" ] || die "seed file not found: $src"

  # ---- 2. the hash must equal what the recipe demands -----------------
  got=$(sha256_of "$src")
  [ "$got" = "$p_sha" ] || {
    echo "       recipe wants: $p_sha" >&2
    echo "       seed has    : $got" >&2
    die "$pkg: sha256 mismatch — refusing to seed"
  }
  note "sha256 ok: $got"

  # ---- 3. the archive must be that package's source tree --------------
  # A hash match already proves bit-identity with what the recipe expects, so
  # this gate is belt-and-braces: it catches a seed dir that was populated
  # correctly but pointed at the wrong package.
  if tar -tf "$src" >/tmp/.seedtar.$$ 2>/dev/null; then
    if grep -qx "$pkg-$p_ver/" "/tmp/.seedtar.$$"; then
      note "archive top level: $pkg-$p_ver/"
    else
      head -3 "/tmp/.seedtar.$$" | sed 's/^/       /' >&2
      die "$file does not contain a top-level '$pkg-$p_ver/' directory"
    fi
    rm -f "/tmp/.seedtar.$$"
  else
    note "WARNING: 'tar -t' could not read $file (no bzip2/xz support?) — skipping the content gate"
  fi

  # ---- 4. install, with the stamps scripts/get looks for --------------
  dst_dir="$LE/sources/$pkg"
  mkdir -p "$dst_dir"
  cp "$src" "$dst_dir/$file"

  # Expand only the two variables busybox-style URLs use; see header.
  url=$(printf '%s' "$p_url" | sed -e "s|\${PKG_NAME}|$pkg|g" -e "s|\${PKG_VERSION}|$p_ver|g")
  printf '%s\n' "$url"  > "$dst_dir/$file.url"
  printf '%s\n' "$p_sha" > "$dst_dir/$file.sha256"

  # Prove the install the way LibreELEC will read it back: all three files
  # present, and the stamp byte-equal to PKG_SHA256 once $() strips the newline.
  [ -f "$dst_dir/$file" ]      || die "install failed: $dst_dir/$file"
  [ -f "$dst_dir/$file.url" ]  || die "install failed: $dst_dir/$file.url"
  [ -f "$dst_dir/$file.sha256" ] || die "install failed: $dst_dir/$file.sha256"
  [ "$(cat "$dst_dir/$file.sha256")" = "$p_sha" ] \
    || die "stamp does not read back as PKG_SHA256"

  note "installed: ${dst_dir#$LE/}/$file (+ .url, + .sha256)"
  n=$((n + 1))
done < "$MANIFEST"

[ "$n" -gt 0 ] || die "manifest $MANIFEST seeded nothing"
echo "== seeded $n package(s) into ${LE}/sources =="