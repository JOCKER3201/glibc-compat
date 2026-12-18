#!/bin/sh
# package-apk.sh — wrap the tree assembled by ./build.sh into the apk 3
# package glibc-compat.
#
# Built with `apk mkpkg` directly: Chimera's cports lint forbids /usr/libexec
# and /usr/lib/locale, but the glibc runtime is hardcoded to use them. mkpkg
# adds no automatic metadata (no so: provides that could make apk believe a
# glibc library satisfies a musl package's dependency). The package scripts
# are those of the cports template in cports/user/glibc-compat.
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
BUILD="$SCRIPT_DIR/build"
OWN=usr/lib/glibc-compat

usage() {
    cat <<'EOF'
Usage: ./package-apk.sh [--outdir=DIR] [--sign-key=KEYFILE]

Builds build/glibc-compat-<version>-r<release>.apk from build/root (run
./build.sh first); the release number is the pkgrel of the cports template in
cports/user/glibc-compat.

glibc-compat conflicts with gcompat (both provide the glibc loader path) and
with glibc-compat-nvidia (the separate NVIDIA package of older releases,
which it replaces). It carries no NVIDIA file. Its trigger runs
update-nvidia, which sets up NVIDIA's userspace for glibc programs from
NVIDIA's installer on a machine with NVIDIA's driver, and rebuilds
ld.so.cache: on glibc-compat's own installation and upgrades, whenever the
host's NVIDIA driver package changes, and whenever a package adds or removes
library directories in /usr/lib/glibc-compat/ld.so.conf.d. Its pre-deinstall
script removes what update-nvidia set up.

Options:
  --outdir=DIR         Write the package to DIR (default: build/).
  --sign-key=KEYFILE   Sign the package with this private RSA key.
  -h, --help           Show this help.

Install on Chimera Linux (as root):
  apk add --allow-untrusted build/glibc-compat-<version>-r<release>.apk
Remove:
  apk del glibc-compat
EOF
}

die() {
    echo "package-apk.sh: $*" >&2
    exit 1
}

OUTDIR=$BUILD
SIGN_KEY=
for arg in "$@"; do
    case $arg in
        --outdir=*) OUTDIR=${arg#--outdir=} ;;
        --sign-key=*) SIGN_KEY=${arg#--sign-key=} ;;
        -h | --help)
            usage
            exit 0
            ;;
        *) die "unknown option: $arg (see --help)" ;;
    esac
done
case $OUTDIR in
    /*) ;;
    *) OUTDIR="$PWD/$OUTDIR" ;;
esac
[ -d "$OUTDIR" ] || die "output directory $OUTDIR does not exist"

command -v apk >/dev/null 2>&1 || die "apk (apk-tools 3) is required"
command -v bwrap >/dev/null 2>&1 || die "bwrap is required (to record root ownership)"

# Build one package from a tree and the metadata ./build.sh wrote for it.
package() { # <tree> <pkginfo> [extra apk mkpkg arguments...]
    tree=$1
    info=$2
    shift 2
    PKGNAME=
    PKGVER=
    PKGDESC=
    PKGDEPENDS=
    PKGPROVIDES=
    # shellcheck source=/dev/null
    . "$info"
    [ -n "$PKGNAME" ] && [ -n "$PKGVER" ] && [ -n "$PKGDESC" ] && [ -n "$PKGDEPENDS" ] || die "$info is incomplete"

    # The package must not carry anything that root could be tricked by.
    special=$(find "$tree" ! -type l \( -perm -4000 -o -perm -2000 -o -perm -0020 -o -perm -0002 \))
    [ -z "$special" ] || die "setuid/setgid or group/world-writable entries in $tree: $special"

    version=$PKGVER-r$PKGREL
    output="$OUTDIR/$PKGNAME-$version.apk"
    # A changed package needs a new version, or apk would not install it over
    # the old one: raise pkgrel for each release.
    [ ! -e "$output" ] ||
        die "$output exists already; raise pkgrel in cports/user/glibc-compat/template.py for a new release (or remove the file to build this one again)"
    set -- \
        --info name:"$PKGNAME" \
        --info version:"$version" \
        --info description:"$PKGDESC" \
        --info arch:x86_64 \
        --info license:"custom:multiple" \
        --info origin:glibc-compat \
        --info depends:"$PKGDEPENDS" \
        --compression zstd \
        --files "$tree" \
        --output "$output" \
        "$@"
    [ -z "$PKGPROVIDES" ] || set -- "$@" --info provides:"$PKGPROVIDES"
    [ -z "$SIGN_KEY" ] || set -- "$@" --sign-key "$SIGN_KEY"

    # apk records the owner it sees; inside a user namespace that maps us to
    # root the files are packaged as root:root, so they install owned by root.
    echo "Packaging $PKGNAME ($(du -sh "$tree" | cut -f1)) into $output ..."
    bwrap --dev-bind / / --unshare-user --uid 0 --gid 0 -- apk mkpkg "$@"

    non_root=$(apk adbdump "$output" | grep -E '^[[:space:]]+(user|group): ' | grep -v -E ': root$' | sort -u || true)
    if [ -n "$non_root" ]; then
        rm -f "$output"
        die "$output records non-root owners ($(echo $non_root)); refusing to keep it"
    fi
    echo "Done: $output ($(du -h "$output" | cut -f1)), depends: $PKGDEPENDS${PKGPROVIDES:+, provides: $PKGPROVIDES}"
}

[ -d "$BUILD/root" ] && [ -f "$BUILD/pkginfo" ] && [ -f "$BUILD/root/$OWN/buildinfo" ] ||
    die "no complete build/root — run ./build.sh first"
for f in update-ld-cache update-nvidia; do
    [ -x "$BUILD/root/$OWN/libexec/$f" ] || die "build/root has no $OWN/libexec/$f — run ./build.sh again"
done
TEMPLATE="$SCRIPT_DIR/cports/user/glibc-compat"
for f in glibc-compat.trigger glibc-compat.pre-deinstall template.py; do
    [ -f "$TEMPLATE/$f" ] || die "$TEMPLATE/$f is missing"
done
# The release number of the package, the same as the template's.
PKGREL=$(sed -n 's/^pkgrel = \([0-9][0-9]*\)$/\1/p' "$TEMPLATE/template.py")
[ -n "$PKGREL" ] || die "$TEMPLATE/template.py has no pkgrel"
# The trigger fires on glibc-compat's own installation and upgrades and
# whenever a package adds or removes a file in one of these directories: the
# library directories of ld.so.conf.d, and two that the host's NVIDIA driver
# package fills (Chimera's nvidia*-libs). Keep them in step with the
# template's "triggers".
package "$BUILD/root" "$BUILD/pkginfo" \
    --script trigger:"$TEMPLATE/glibc-compat.trigger" \
    --script pre-deinstall:"$TEMPLATE/glibc-compat.pre-deinstall" \
    --trigger "/$OWN/ld.so.conf.d" --trigger /usr/lib/nvidia/wine --trigger /usr/lib/gbm
