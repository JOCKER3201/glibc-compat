#!/bin/sh
# cports-sources.sh — pack the tree assembled by ./build.sh as the source of
# the cports template user/glibc-compat (a copy is in cports/ here).
#
# The tree comes from the flatpak runtimes installed on the build machine, so
# there is nothing to download: the template takes a tarball that this script
# writes into the source cache of cports (sources/<package>-<version>/),
# where cbuild finds it by name and checksum. The script then prints the
# values the template needs for that build.
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
BUILD="$SCRIPT_DIR/build"

usage() {
    cat <<'EOF'
Usage: ./cports-sources.sh --cports=DIR

Packs build/root (glibc-compat) into
DIR/sources/<package>-<version>/<package>-<version>.tar.zst and prints
pkgver, sha256 and the dependencies for the template DIR/user/glibc-compat.
Run ./build.sh first.

  --cports=DIR          the cports checkout, for example ../cports
  -h, --help            show this help

Then build the package with cbuild:
  ./cbuild pkg user/glibc-compat
EOF
}

die() {
    echo "cports-sources.sh: $*" >&2
    exit 1
}

CPORTS=
for arg in "$@"; do
    case $arg in
        --cports=*) CPORTS=${arg#--cports=} ;;
        -h | --help)
            usage
            exit 0
            ;;
        *) die "unknown option: $arg (see --help)" ;;
    esac
done
[ -n "$CPORTS" ] || {
    usage
    exit 2
}
case $CPORTS in
    "~") CPORTS=$HOME ;;
    "~/"*) CPORTS="$HOME/${CPORTS#"~/"}" ;;
esac
[ -x "$CPORTS/cbuild" ] && [ -d "$CPORTS/user" ] || die "$CPORTS is not a cports checkout"
# -s with flags and --uname/--gname are bsdtar (libarchive) features.
tar --version 2>/dev/null | grep -q bsdtar || die "bsdtar (libarchive's tar) is required"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required"

# Pack one tree: <tree> <pkginfo> <template>
pack() {
    PKGNAME=
    PKGVER=
    PKGDEPENDS=
    PKGPROVIDES=
    # shellcheck source=/dev/null
    . "$2"
    [ -n "$PKGNAME" ] && [ -n "$PKGVER" ] || die "$2 is incomplete"
    name="$PKGNAME-$PKGVER"
    dir="$CPORTS/sources/$name"
    out="$dir/$name.tar.zst"
    mkdir -p "$dir"
    echo "Packing $1 into $out ..."
    # Member names start with <package>-<version>/, cbuild's default source
    # directory; symlink targets stay as they are (the S flag).
    tar -c --zstd --options zstd:threads=0 -f "$out.tmp" \
        --uid 0 --gid 0 --uname root --gname root \
        -s ",^${1##*/},$name,S" -s ",^LICENSE\$,$name/LICENSE,S" \
        -C "$(dirname "$1")" "${1##*/}" -C "$SCRIPT_DIR" LICENSE
    mv -f "$out.tmp" "$out"
    sum=$(sha256sum "$out" | cut -d' ' -f1)
    echo "  $3/template.py:"
    echo "    pkgver = \"$PKGVER\""
    echo "    sha256 = \"$sum\""
    echo "    depends: $PKGDEPENDS"
    [ -z "$PKGPROVIDES" ] || echo "    provides: $PKGPROVIDES"
}

[ -d "$BUILD/root" ] && [ -f "$BUILD/pkginfo" ] || die "no complete build/root — run ./build.sh first"
pack "$BUILD/root" "$BUILD/pkginfo" user/glibc-compat
