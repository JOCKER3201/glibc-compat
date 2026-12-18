#!/bin/sh
# build.sh — assemble the glibc-compat system trees from installed flatpak runtimes.
#
# The runtimes are copied unmodified to exactly the paths they were built for,
# which a musl system does not use:
#   GNOME Platform lib/x86_64-linux-gnu  -> /usr/lib/x86_64-linux-gnu
#   GNOME Platform libexec               -> /usr/libexec
#   GNOME Platform lib/locale (+Locale)  -> /usr/lib/locale
#   GL extensions (Mesa, NVIDIA)         -> /usr/lib/x86_64-linux-gnu/GL/<name>
#   Compat.i386 (+ GL32 extensions)      -> /usr/lib/i386-linux-gnu (/GL/<name>)
# plus the loader symlinks /usr/lib/ld-linux{-x86-64.so.2,.so.2}, a glibc-only
# ld.so.cache (/etc/ld.so.cache -> /usr/lib/glibc-compat/ld.so.cache) and TLS
# trust links in /etc/pki.
#
# Two trees come out; nothing else changes:
#   build/root         the package glibc-compat. It carries no NVIDIA file:
#                      on a machine with NVIDIA's driver its update-nvidia
#                      sets up NVIDIA's userspace from NVIDIA's installer.
#   build/root-nvidia  for tests only: the NVIDIA userspace of the flatpak
#                      GL.nvidia extensions, the same files update-nvidia
#                      sets up (test/sandbox-check.sh, test/nvidia-check.sh),
#                      when an NVIDIA kernel module is loaded or --nvidia
#                      asks for one. Its library directories are registered
#                      in /usr/lib/glibc-compat/ld.so.conf.d.
set -eu
umask 022

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
OUT="$SCRIPT_DIR/build"
ROOT="$OUT/root"
NVROOT="$OUT/root-nvidia"
VERSION=$(cat "$SCRIPT_DIR/VERSION")
ARCH=x86_64
LIB64=usr/lib/x86_64-linux-gnu
LIB32=usr/lib/i386-linux-gnu
OWN=usr/lib/glibc-compat

# merge-dirs of the org.freedesktop.Platform.GL extension point
# (see the [Extension org.freedesktop.Platform.GL] section of the runtime metadata)
MERGE_DIRS="vulkan/icd.d glvnd/egl_vendor.d egl/egl_external_platform.d OpenCL/vendors lib/dri lib/d3d lib/gbm vulkan/explicit_layer.d vulkan/implicit_layer.d vdpau"

usage() {
    cat <<'EOF'
Usage: ./build.sh [--gnome=BRANCH] [--nvidia=auto|none|X.Y.Z] [--no-i386]

Assembles build/root (package glibc-compat) from the flatpak runtimes
installed for this user or system-wide and, for tests, build/root-nvidia from
the flatpak GL.nvidia extensions. Run it as your normal user; it never
touches the live system. Needs clang and ld.lld (or CC=<clang>) for the
glibc → musl handoff library. build/root does not depend on the NVIDIA
driver or on --nvidia.

libcrypt.so.1 (glibc's old libcrypt API, which the runtimes lack) comes from
Arch Linux's libxcrypt-compat and lib32-libxcrypt-compat packages, pinned by
checksum. They are downloaded with curl into build/downloads, where they stay
for later builds; packages with the right checksum put there by hand are used
without a download. libfuse.so.2 (FUSE 2, which classic AppImages load) comes
the same way from Arch Linux's fuse2 package.

  --gnome=BRANCH     GNOME Platform branch to use (default: newest numeric one).
  --nvidia=...       NVIDIA userspace for the test tree build/root-nvidia:
                     auto (match the loaded kernel module, default), none, or
                     an explicit version such as 620.70.06.
  --no-i386          Leave out the 32-bit libraries.
  -h, --help         Show this help.

Required runtimes (flatpak install --user flathub <ref>):
  org.gnome.Platform//<BRANCH>
  org.freedesktop.Platform.GL.default//<GL branch of that platform>
  org.freedesktop.Platform.GL.nvidia-X-Y-Z//1.4      (NVIDIA test tree only)
  org.freedesktop.Platform.Compat.i386//<GL branch>  (32-bit)
  org.freedesktop.Platform.GL32.default//<GL branch> (32-bit)
  org.freedesktop.Platform.GL32.nvidia-X-Y-Z//1.4    (32-bit, NVIDIA test tree)
Optional:
  org.gnome.Platform.Locale//<BRANCH>   glibc locales for your languages
  any flatpak app bundling a glibc libdconfsettings.so (e.g.
  ca.desrt.dconf-editor)                dconf GSettings backend
  org.freedesktop.Platform.VAAPI.nvidia, ...codecs-extra
EOF
}

log() { printf '==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '    WARNING: %s\n' "$*" >&2; }
die() {
    echo "build.sh: $*" >&2
    exit 1
}

GNOME_BRANCH=
NVIDIA=auto
WITH_I386=1
for arg in "$@"; do
    case $arg in
        --gnome=*) GNOME_BRANCH=${arg#--gnome=} ;;
        --nvidia=*) NVIDIA=${arg#--nvidia=} ;;
        --no-i386) WITH_I386=0 ;;
        -h | --help)
            usage
            exit 0
            ;;
        *) die "unknown option: $arg (see --help)" ;;
    esac
done
# Results of an earlier build must not survive a failed one, not even one
# that stops before assembling anything.
rm -f "$OUT/pkginfo" "$OUT/pkginfo-nvidia" "$OUT/cache.txt" "$OUT/cache-nvidia.txt" \
    "$OUT/ldconfig.log" "$OUT"/glibc-compat-*.apk
rm -rf "$ROOT" "$NVROOT" "$OUT/cache-nvidia.d" "$OUT"/libxcrypt.?????? "$OUT"/fuse2.??????

CC=${CC:-clang}
for tool in flatpak bwrap readelf strings "$CC" ld.lld sha256sum tar; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done

# The glibc → musl handoff library (preload/glibc-compat-preload.c). It uses
# no libc headers, so clang builds it for both ABIs without a glibc SDK.
PRELOAD=libglibc-compat-preload.so
build_preload() { # <clang target> <output>
    # Functions that glibc also keeps in older compat versions are exported
    # only as the current version, so programs linked against the old one
    # keep reaching glibc's old implementation unchanged. Everything else is
    # unversioned and so interposes every version.
    map="$OUT/preload-$1.map"
    case $1 in
        i686-*) printf 'GLIBC_2.1 { global: popen; pclose; fclose; };\nGLIBC_2.15 { global: posix_spawn; posix_spawnp; } GLIBC_2.1;\n' > "$map" ;;
        *) printf 'GLIBC_2.15 { global: posix_spawn; posix_spawnp; };\n' > "$map" ;;
    esac
    "$CC" --target="$1" -std=c11 -O2 -fPIC -shared -nostdlib -nostdinc \
        -isystem "$("$CC" -print-resource-dir)/include" -ffreestanding \
        -fno-stack-protector -fvisibility=hidden -fasynchronous-unwind-tables \
        -Wall -Wextra -Werror \
        -DGLIBC_COMPAT_SH="\"/$OWN/libexec/sh\"" -DGLIBC_COMPAT_BASH="\"/$OWN/libexec/bash\"" \
        -DGLIBC_COMPAT_ENV="\"/$OWN/libexec/env\"" \
        -fuse-ld=lld -Wl,-soname,"$PRELOAD" -Wl,--version-script="$map" -Wl,-z,relro -Wl,--build-id \
        -o "$2" "$SCRIPT_DIR/preload/glibc-compat-preload.c" || die "building $PRELOAD for $1 failed"
    # It must bind to the libc.so.6 of the process and nothing else.
    ! readelf -d "$2" | grep -q '(NEEDED)' || die "$2 must not have DT_NEEDED entries"
}

# libcrypt.so.1, glibc's old libcrypt. Programs linked against it (VMware
# Workstation, the APR that DaVinci Resolve bundles, ...) still need it, but
# the runtimes only have libxcrypt's libcrypt.so.2, which leaves out that API:
# crypt, crypt_r, encrypt, encrypt_r, setkey, setkey_r and fcrypt at version
# GLIBC_2.2.5 (GLIBC_2.0 on i386). libxcrypt's compatibility build
# (--enable-obsolete-api=glibc) provides all of it and needs nothing but
# libc.so.6. Arch Linux ships that build as libxcrypt-compat and
# lib32-libxcrypt-compat (also configured with --enable-hashes=strong,glibc
# and --disable-failure-tokens), and its archive keeps every release, so the
# packages are pinned by name and checksum. files/libxcrypt holds the license
# texts of that release.
LIBXCRYPT_VERSION=4.5.2-1
LIBXCRYPT64_PKG=libxcrypt-compat-$LIBXCRYPT_VERSION-x86_64.pkg.tar.zst
LIBXCRYPT64_SHA256=89476037bf6a96561b86b8b61a2b1d5c34ea2d07036bc9427abdf799d57e934c
LIBXCRYPT32_PKG=lib32-libxcrypt-compat-$LIBXCRYPT_VERSION-x86_64.pkg.tar.zst
LIBXCRYPT32_SHA256=3bb257499bf03a72046aded454fd11cf5a909e6fb719985cd2a28e53c4138110
# libfuse.so.2, the library of FUSE 2. The runtime of classic AppImages
# (AppImageKit's, which electron-builder still uses) is a glibc program that
# dlopen()s it to mount the AppImage. The runtimes have no FUSE library, and
# Chimera has only FUSE 3, for musl. Arch Linux's fuse2 package is pinned like
# libxcrypt-compat, and only its library is used, unmodified (64-bit:
# AppImages are). It mounts and unmounts through the setuid helper
# /usr/bin/fusermount, which Chimera's fuse package provides as a link to
# FUSE 3's fusermount3; that takes FUSE 2's calls. files/fuse2 holds the
# license, the authors and a notice.
FUSE2_VERSION=2.9.9-6
FUSE2_PKG=fuse2-$FUSE2_VERSION-x86_64.pkg.tar.zst
FUSE2_SHA256=9da48ac65195c414973c6e171e19d890784a739e28288cbaa44c54472bbe0c1d
ARCH_ARCHIVE=https://archive.archlinux.org/packages
# kept across builds; the start of a build does not clean it
DOWNLOADS=$OUT/downloads

sha256_of() {
    sha256sum "$1" | cut -d' ' -f1
}

# Make sure build/downloads holds <file>, a package of <name> from the Arch
# Linux archive, with the given sha256. A copy with that checksum is used as
# it is (it may have been put there by hand); anything else is downloaded.
fetch_arch_pkg() { # <name> <file> <sha256>
    f="$DOWNLOADS/$2"
    [ -f "$f" ] && [ "$(sha256_of "$f")" = "$3" ] && return 0
    command -v curl >/dev/null 2>&1 || die "curl is required to download $2 (or put the file into $DOWNLOADS)"
    mkdir -p "$DOWNLOADS"
    url="$ARCH_ARCHIVE/$(printf '%.1s' "$1")/$1/$2"
    note "downloading $url"
    # over HTTPS only (redirects too), without the caller's curl configuration;
    # the file takes its name only once its checksum is right
    curl -q -fsSL --proto =https --proto-redir =https --retry 3 -o "$f.part" "$url" || {
        rm -f "$f.part"
        die "cannot download $url (or put the file into $DOWNLOADS)"
    }
    [ "$(sha256_of "$f.part")" = "$3" ] || {
        rm -f "$f.part"
        die "$url does not have the sha256 $3"
    }
    mv -f "$f.part" "$f"
}

# Put the libcrypt.so.1 of an Arch package into the tree, under its own file
# name and with the soname link, once it has proved to be what programs
# linked against glibc's libcrypt.so.1 expect.
install_libcrypt1() { # <package file> <libdir in the package> <libdir in the tree> <ELF class> <API version>
    [ ! -e "$ROOT/$3/libcrypt.so.1" ] && [ ! -L "$ROOT/$3/libcrypt.so.1" ] ||
        die "the runtime in /$3 ships a libcrypt.so.1 of its own now: check its API and drop the one from $1"
    xdir=$(mktemp -d "$OUT/libxcrypt.XXXXXX") || die "cannot create a temporary directory in $OUT"
    tar -x -f "$DOWNLOADS/$1" -C "$xdir" "$2" || die "cannot unpack $2 from $1 (this needs a tar that reads .tar.zst)"
    lib=
    for f in "$xdir/$2"/libcrypt.so.1.*; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        [ -z "$lib" ] || die "$1 has more than one libcrypt.so.1.* in $2"
        lib=$f
    done
    [ -n "$lib" ] || die "$1 has no libcrypt.so.1.* in $2"
    readelf -h "$lib" | grep -q "Class:[[:space:]]*$4\$" || die "$1: $(basename "$lib") is not $4"
    dyn=$(readelf -d "$lib")
    soname=$(printf '%s\n' "$dyn" | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p')
    needed=$(printf '%s\n' "$dyn" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | tr '\n' ' ')
    [ "$soname" = libcrypt.so.1 ] || die "$1: the soname of $(basename "$lib") is '$soname'"
    [ "$needed" = "libc.so.6 " ] || die "$1: $(basename "$lib") needs '$needed', not only libc.so.6"
    ! printf '%s\n' "$dyn" | grep -q -e '(RPATH)' -e '(RUNPATH)' || die "$1: $(basename "$lib") has an RPATH"
    defined=$(readelf -W --dyn-syms "$lib" | awk '$7 != "UND" { print $8 }')
    for fn in crypt crypt_r encrypt encrypt_r setkey setkey_r fcrypt; do
        printf '%s\n' "$defined" | grep -qx "$fn@$5" || die "$1: $(basename "$lib") does not define $fn@$5"
    done
    ! readelf -W -l "$lib" | grep 'GNU_STACK' | grep -q 'RWE' || die "$1: $(basename "$lib") asks for an executable stack"
    cp "$lib" "$ROOT/$3/"
    chmod 755 "$ROOT/$3/$(basename "$lib")"
    ln -s "$(basename "$lib")" "$ROOT/$3/libcrypt.so.1"
    rm -rf "$xdir"
}

# Put the libfuse.so.2 of Arch's fuse2 into the tree, unmodified, with its
# soname link, once it has proved to be the FUSE 2 library that needs nothing
# but libc.so.6 and mounts through /usr/bin/fusermount (see FUSE2_PKG).
install_libfuse2() { # <package file>
    [ ! -e "$ROOT/$LIB64/libfuse.so.2" ] && [ ! -L "$ROOT/$LIB64/libfuse.so.2" ] ||
        die "the runtime in /$LIB64 ships a libfuse.so.2 of its own now: check it and drop the one from $1"
    xdir=$(mktemp -d "$OUT/fuse2.XXXXXX") || die "cannot create a temporary directory in $OUT"
    tar -x -f "$DOWNLOADS/$1" -C "$xdir" usr/lib || die "cannot unpack usr/lib from $1 (this needs a tar that reads .tar.zst)"
    lib=
    for f in "$xdir"/usr/lib/libfuse.so.2.*; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        [ -z "$lib" ] || die "$1 has more than one libfuse.so.2.* in usr/lib"
        lib=$f
    done
    [ -n "$lib" ] || die "$1 has no libfuse.so.2.* in usr/lib"
    name=$(basename "$lib")
    readelf -h "$lib" | grep -q "Class:[[:space:]]*ELF64\$" || die "$1: $name is not ELF64"
    dyn=$(readelf -d "$lib")
    soname=$(printf '%s\n' "$dyn" | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p')
    needed=$(printf '%s\n' "$dyn" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | tr '\n' ' ')
    [ "$soname" = libfuse.so.2 ] || die "$1: the soname of $name is '$soname'"
    [ "$needed" = "libc.so.6 " ] || die "$1: $name needs '$needed', not only libc.so.6"
    ! printf '%s\n' "$dyn" | grep -q -e '(RPATH)' -e '(RUNPATH)' || die "$1: $name has an RPATH"
    defined=$(readelf -W --dyn-syms "$lib" | awk '$7 != "UND" { print $8 }')
    # what the runtime of classic AppImages calls, and the current versions
    for fn in fuse_main_real@@FUSE_2.6 fuse_version@@FUSE_2.7 fuse_mount@@FUSE_2.6 \
        fuse_unmount@@FUSE_2.6 fuse_new@@FUSE_2.6 fuse_opt_parse@@FUSE_2.5; do
        printf '%s\n' "$defined" | grep -qx "$fn" || die "$1: $name does not define $fn"
    done
    ! readelf -W -l "$lib" | grep 'GNU_STACK' | grep -q 'RWE' || die "$1: $name asks for an executable stack"
    # the helper it runs (strings, not grep: BSD grep does not find text
    # between NUL bytes)
    helpers=$(strings -a "$lib" | grep '^/.*fusermount' | tr '\n' ' ')
    [ "$helpers" = "/usr/bin/fusermount " ] || die "$1: $name runs '$helpers' as its mount helper, not /usr/bin/fusermount"
    cp "$lib" "$ROOT/$LIB64/$name"
    chmod 755 "$ROOT/$LIB64/$name"
    ln -s "$name" "$ROOT/$LIB64/libfuse.so.2"
    rm -rf "$xdir"
}

# --- runtime discovery -----------------------------------------------------

# Installed branches of a runtime id for $ARCH, one per line, version-sorted.
branches() {
    flatpak list --runtime --columns=ref 2>/dev/null |
        awk -F/ -v id="$1" -v arch="$ARCH" '$1 == id && $2 == arch { print $3 }' |
        sort -uV
}

# Only release branches such as 51 or 25.08 (not master, beta or -extra).
numeric_branches() {
    branches "$1" | grep -E '^[0-9]+(\.[0-9]+)*$' || true
}

# Deployment directory (.../files) of an installed ref; prints nothing if absent.
files_of() {
    loc=$(flatpak info --show-location "$1" 2>/dev/null) || loc=
    if [ -n "$loc" ] && [ -d "$loc/files" ]; then
        printf '%s/files\n' "$loc"
    fi
}

# Like files_of, but a missing ref is fatal. Never build a path from an empty result.
need_files() {
    p=$(files_of "$1")
    [ -n "$p" ] || die "$1 is not installed (flatpak install --user flathub $1)"
    printf '%s\n' "$p"
}

# First installed ref of the arguments, or nothing.
first_installed() {
    for ref in "$@"; do
        if [ -n "$(files_of "$ref")" ]; then
            printf '%s\n' "$ref"
            return 0
        fi
    done
}

commit_of() {
    flatpak info --show-commit "$1" 2>/dev/null || echo unknown
}

# Value of KEY in [SECTION] of a flatpak metadata file.
metadata_value() {
    awk -v sec="[$2]" -v key="$3" '
        /^\[/ { insec = ($0 == sec) }
        insec && $0 ~ "^" key "[ \t]*=" {
            sub(/^[^=]*=[ \t]*/, ""); print; exit
        }' "$1"
}

[ -n "$GNOME_BRANCH" ] || GNOME_BRANCH=$(numeric_branches org.gnome.Platform | tail -n 1)
[ -n "$GNOME_BRANCH" ] || die "org.gnome.Platform is not installed (flatpak install --user flathub org.gnome.Platform)"
GNOME_REF="org.gnome.Platform/$ARCH/$GNOME_BRANCH"
GN=$(need_files "$GNOME_REF")
GN_META="$(dirname "$GN")/metadata"
[ -f "$GN_META" ] || die "no metadata next to $GN"

# GL branches the platform accepts, e.g. "26.08;26.08-extra;1.4".
GL_VERSIONS=$(metadata_value "$GN_META" "Extension org.freedesktop.Platform.GL" versions | tr ';' ' ')
[ -n "$GL_VERSIONS" ] || die "cannot read the GL extension versions from $GN_META"
# The freedesktop release branches among them (YY.MM), for the 32-bit side.
FD_BRANCHES=$(for v in $GL_VERSIONS; do
    case $v in [0-9][0-9].[0-9][0-9]) echo "$v" ;; esac
done)

# Mesa: the plain branch is preferred over -extra, which only adds
# patent-encumbered VA-API codecs for AMD/Intel; both deploy to GL/default.
GL_DEFAULT_REF=$(first_installed $(for v in $GL_VERSIONS; do
    echo "org.freedesktop.Platform.GL.default/$ARCH/$v" "org.freedesktop.Platform.GL.default/$ARCH/$v-extra"
done))
[ -n "$GL_DEFAULT_REF" ] || die "no org.freedesktop.Platform.GL.default branch matching '$GL_VERSIONS' is installed"
GL_DEFAULT_FILES=$(need_files "$GL_DEFAULT_REF")

if [ "$NVIDIA" = auto ]; then
    NVIDIA=none
    if [ -r /proc/driver/nvidia/version ]; then
        NVIDIA=$(awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+(\.[0-9]+)?$/) { print $i; exit } }' /proc/driver/nvidia/version)
    fi
fi
NV_NAME=
NV_REF=
NV_FILES=
if [ "$NVIDIA" != none ]; then
    NV_NAME="nvidia-$(echo "$NVIDIA" | tr . -)"
    NV_REF=$(first_installed $(for v in $GL_VERSIONS; do echo "org.freedesktop.Platform.GL.$NV_NAME/$ARCH/$v"; done))
    [ -n "$NV_REF" ] || die "org.freedesktop.Platform.GL.$NV_NAME is not installed (the userspace must match kernel driver $NVIDIA)"
    NV_FILES=$(need_files "$NV_REF")
fi

# The freedesktop runtime branch the libraries come from (e.g. 26.08), for
# the build information.
FD_BRANCH=
for v in $FD_BRANCHES; do
    FD_BRANCH=$v
    break
done
[ -n "$FD_BRANCH" ] || die "cannot tell the freedesktop runtime branch of $GNOME_REF from '$GL_VERSIONS'"

C32_REF=
C32_BRANCH=
C32_FILES=
GL32_DEFAULT_REF=
GL32_DEFAULT_FILES=
GL32_NV_REF=
GL32_NV_FILES=
if [ "$WITH_I386" -eq 1 ]; then
    C32_REF=$(first_installed $(for v in $FD_BRANCHES; do echo "org.freedesktop.Platform.Compat.i386/$ARCH/$v"; done))
    if [ -z "$C32_REF" ]; then
        C32_BRANCH=$(numeric_branches org.freedesktop.Platform.Compat.i386 | tail -n 1)
        [ -n "$C32_BRANCH" ] || die "org.freedesktop.Platform.Compat.i386 is not installed (or use --no-i386)"
        C32_REF="org.freedesktop.Platform.Compat.i386/$ARCH/$C32_BRANCH"
        warn "Compat.i386//$(echo $FD_BRANCHES) is not installed, using //$C32_BRANCH (older 32-bit glibc; works, but installing the matching branch is cleaner)"
    fi
    C32_BRANCH=${C32_REF##*/}
    C32_FILES=$(need_files "$C32_REF")
    GL32_DEFAULT_REF=$(first_installed \
        "org.freedesktop.Platform.GL32.default/$ARCH/$C32_BRANCH" \
        "org.freedesktop.Platform.GL32.default/$ARCH/$C32_BRANCH-extra")
    [ -n "$GL32_DEFAULT_REF" ] || die "org.freedesktop.Platform.GL32.default//$C32_BRANCH is not installed (or use --no-i386)"
    GL32_DEFAULT_FILES=$(need_files "$GL32_DEFAULT_REF")
    if [ -n "$NV_NAME" ]; then
        GL32_NV_REF=$(first_installed $(for v in $GL_VERSIONS; do echo "org.freedesktop.Platform.GL32.$NV_NAME/$ARCH/$v"; done))
        [ -n "$GL32_NV_REF" ] || die "org.freedesktop.Platform.GL32.$NV_NAME is not installed (or use --no-i386)"
        GL32_NV_FILES=$(need_files "$GL32_NV_REF")
    fi
fi

LOCALE_EXT=$(files_of "org.gnome.Platform.Locale/$ARCH/$GNOME_BRANCH")

# Before anything is assembled, so that a failed download stops the build early.
fetch_arch_pkg libxcrypt-compat "$LIBXCRYPT64_PKG" "$LIBXCRYPT64_SHA256"
[ "$WITH_I386" -eq 0 ] || fetch_arch_pkg lib32-libxcrypt-compat "$LIBXCRYPT32_PKG" "$LIBXCRYPT32_SHA256"
fetch_arch_pkg fuse2 "$FUSE2_PKG" "$FUSE2_SHA256"

# --- assemble ---------------------------------------------------------------

mkdir -p "$ROOT/$LIB64" "$ROOT/$OWN/bin" "$ROOT/etc"

log "GNOME Platform $GNOME_BRANCH from $GN"
cp -a "$GN/lib/x86_64-linux-gnu/." "$ROOT/$LIB64/"
cp -a "$GN/libexec" "$ROOT/usr/libexec"
ln -s x86_64-linux-gnu/ld-linux-x86-64.so.2 "$ROOT/usr/lib/ld-linux-x86-64.so.2"

install_libcrypt1 "$LIBXCRYPT64_PKG" usr/lib "$LIB64" ELF64 GLIBC_2.2.5
mkdir -p "$ROOT/$OWN/licenses/libxcrypt"
for f in AUTHORS COPYING.LIB LICENSING NOTICES; do
    cp "$SCRIPT_DIR/files/libxcrypt/$f" "$ROOT/$OWN/licenses/libxcrypt/$f"
done
note "libcrypt.so.1 (glibc's old libcrypt API) from $LIBXCRYPT64_PKG"

install_libfuse2 "$FUSE2_PKG"
mkdir -p "$ROOT/$OWN/licenses/fuse2"
for f in AUTHORS COPYING.LIB NOTICE; do
    cp "$SCRIPT_DIR/files/fuse2/$f" "$ROOT/$OWN/licenses/fuse2/$f"
done
note "libfuse.so.2 (FUSE 2, for classic AppImages) from $FUSE2_PKG"

# Private tools, never on the default PATH. ldconfig is what pressure-vessel
# (Steam) looks up through PATH under /usr; Steam's scripts also need the GNU
# getopt, realpath, tar and grep. zenity is only probed for, so a stub will do.
for t in getopt realpath tar grep; do
    cp -L "$GN/bin/$t" "$ROOT/$OWN/bin/$t"
done
printf '#!/bin/sh\n# Stub: Steam only probes for zenity to show optional dialogs.\nexit 0\n' > "$ROOT/$OWN/bin/zenity"
chmod 755 "$ROOT/$OWN/bin/zenity"

# ldconfig: the real binary is ldconfig.real (pressure-vessel uses an
# accompanying ldconfig.real directly). The wrapper refuses to let root rebuild
# the system cache by accident: without -C, glibc's ldconfig would regenerate
# /etc/ld.so.cache from its default directory only and drop the GL and i386
# entries. libexec/update-ld-cache rebuilds it correctly.
cp -L "$GN/bin/ldconfig" "$ROOT/$OWN/bin/ldconfig.real"
cat > "$ROOT/$OWN/bin/ldconfig" <<'EOF'
#!/bin/sh
# glibc-compat: guard for the glibc ldconfig (the real one is ldconfig.real).
# /etc/ld.so.cache is maintained by /usr/lib/glibc-compat/libexec/update-ld-cache;
# rebuilding it with the default arguments would drop the GPU and 32-bit
# libraries.
if [ "$(id -u)" -eq 0 ]; then
    safe=0
    for arg in "$@"; do
        case $arg in
            -C* | -p | --print-cache | -N | -n | -r* | -V | --version | -\? | --help | --usage) safe=1 ;;
        esac
    done
    if [ "$safe" -eq 0 ]; then
        echo "ldconfig (glibc-compat): refusing to rebuild /etc/ld.so.cache with the default arguments; run /usr/lib/glibc-compat/libexec/update-ld-cache instead, or pass -C FILE to write elsewhere." >&2
        exit 1
    fi
fi
# pressure-vessel copies this script into its containers as /sbin/ldconfig
# with ldconfig.real next to it (the Debian layout), so look there first.
real=${0%/*}/ldconfig.real
[ -x "$real" ] || real=/usr/lib/glibc-compat/bin/ldconfig.real
exec "$real" "$@"
EOF
chmod 755 "$ROOT/$OWN/bin/ldconfig"

# glibc → musl handoff (preload/glibc-compat-preload.c): a library that
# /etc/ld.so.preload loads into every glibc process (musl never reads that
# file), the glibc bash it runs "#!/bin/sh" scripts, system() and popen()
# with when the musl /bin/sh cannot be used, and the glibc (GNU) env it runs
# in place of the musl one for the same reason.
mkdir -p "$ROOT/$OWN/libexec"
cp -L "$GN/bin/bash" "$ROOT/$OWN/libexec/bash"
ln -s bash "$ROOT/$OWN/libexec/sh"
cp -L "$GN/bin/env" "$ROOT/$OWN/libexec/env"
build_preload x86_64-linux-gnu "$ROOT/$LIB64/$PRELOAD"
printf '%s\n' "$PRELOAD" > "$ROOT/etc/ld.so.preload"
note "handoff library $PRELOAD (64-bit) and /etc/ld.so.preload"

# glibc locales. The runtime's lib/locale holds C.utf8 and en_US and symlinks
# into share/runtime/locale/<lang>/lib, which flatpak fills from the Locale
# extension. Resolve those links here so everything stays in /usr/lib/locale
# (musl never reads it); links to languages that are not installed are dropped.
cp -a "$GN/lib/locale" "$ROOT/usr/lib/locale"
find "$ROOT/usr/lib/locale" -mindepth 1 -maxdepth 1 -type l | while IFS= read -r link; do
    target=$(readlink "$link")
    case $target in
        ../../share/runtime/locale/*)
            rm "$link"
            src=${target#../../share/runtime/locale/}
            if [ -n "$LOCALE_EXT" ] && [ -d "$LOCALE_EXT/$src" ]; then
                cp -a "$LOCALE_EXT/$src" "$link"
            fi
            ;;
    esac
done
note "locales: $(cd "$ROOT/usr/lib/locale" && ls -d *.utf8 2>/dev/null | tr '\n' ' ')"
[ -n "$LOCALE_EXT" ] || note "(org.gnome.Platform.Locale//$GNOME_BRANCH is not installed: C.utf8 and en_US only)"

# TLS trust. The runtime's OpenSSL uses OPENSSLDIR=/etc/pki/tls and its
# p11-kit trust module (GnuTLS, NSS, WebKit) reads /etc/pki/ca-trust/source;
# point both at the host's CA bundle so they follow its updates. The host's
# own (musl) TLS libraries keep their compiled paths and never read /etc/pki.
CA_BUNDLE=
for f in /etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem /etc/ssl/certs.pem; do
    if [ -z "$CA_BUNDLE" ] && [ -f "$f" ]; then CA_BUNDLE=$f; fi
done
[ -n "$CA_BUNDLE" ] || die "no CA bundle found on this system (looked for /etc/ssl/certs/ca-certificates.crt)"
mkdir -p "$ROOT/etc/pki/tls" "$ROOT/etc/pki/ca-trust/source/anchors"
ln -s "$CA_BUNDLE" "$ROOT/etc/pki/tls/cert.pem"
[ ! -d /etc/ssl/certs ] || ln -s /etc/ssl/certs "$ROOT/etc/pki/tls/certs"
ln -s "$CA_BUNDLE" "$ROOT/etc/pki/ca-trust/source/anchors/host-ca-bundle.crt"
note "TLS trust follows $CA_BUNDLE"

# License texts of the GNOME Platform and of the freedesktop SDK it is built
# on (glibc, GLib, GTK, ...; Compat.i386 is built from the same components),
# which copies of the libraries have to come with. Many files link into the
# runtime's shared store, share/licenses/common, by absolute
# /usr/share/licenses paths; here those links become relative ones.
LIC="$ROOT/$OWN/licenses/runtime"
mkdir -p "$LIC"
cp -a "$GN/share/licenses/." "$LIC/"
find "$LIC" -type l | while IFS= read -r l; do
    t=$(readlink "$l")
    case $t in
        /usr/share/licenses/*)
            up=$(printf '%s\n' "${l#"$LIC"/}" | sed 's|[^/]*$||; s|[^/][^/]*/|../|g')
            ln -sfn "$up${t#/usr/share/licenses/}" "$l"
            ;;
    esac
done
bad_links=$(find "$LIC" -type l \( -lname '/*' -o ! -exec test -e {} \; \) -print)
[ -z "$bad_links" ] || die "license links that leave the license tree or dangle: $bad_links"
note "license texts of the runtime: $(ls "$LIC" | wc -l | tr -d ' ') groups in /$OWN/licenses/runtime"

# dconf GSettings backend: the GNOME runtime does not ship it, but flatpak
# apps that need it bundle a glibc build. Without it glibc GTK apps ignore the
# desktop's theme and button layout. It comes from the active $ARCH deployment
# of the first such app (by name); buildinfo records which app and commit.
DCONF_MODULE=
DCONF_SOURCE=
for a in "$HOME"/.local/share/flatpak/app/*/"$ARCH"/*/active /var/lib/flatpak/app/*/"$ARCH"/*/active; do
    m="$a/files/lib/gio/modules/libdconfsettings.so"
    [ -f "$m" ] || continue
    app=${a%/"$ARCH"/*/active}
    branch=${a%/active}
    DCONF_MODULE=$m
    DCONF_SOURCE="${app##*/}/$ARCH/${branch##*/} $(readlink "$a")"
    break
done
if [ -n "$DCONF_MODULE" ]; then
    # checked like the libraries from Arch packages: the right ELF class, no
    # RPATH, no executable stack, and (below, with check_binds) every symbol
    # bound by the runtime's glibc
    readelf -h "$DCONF_MODULE" | grep -q "Class:[[:space:]]*ELF64\$" ||
        die "$DCONF_MODULE is not ELF64"
    dyn=$(readelf -d "$DCONF_MODULE")
    ! printf '%s\n' "$dyn" | grep -q -e '(RPATH)' -e '(RUNPATH)' || die "$DCONF_MODULE has an RPATH"
    ! readelf -W -l "$DCONF_MODULE" | grep 'GNU_STACK' | grep -q 'RWE' ||
        die "$DCONF_MODULE asks for an executable stack"
    cp -L "$DCONF_MODULE" "$ROOT/$LIB64/gio/modules/"
    # libdconf.so.1 too, when the app has it; it is required only when the
    # module needs it (some builds link the dconf client in)
    app_lib=${DCONF_MODULE%/gio/modules/libdconfsettings.so}
    for f in "$app_lib"/libdconf.so.1*; do
        [ -e "$f" ] || continue
        [ -e "$ROOT/$LIB64/$(basename "$f")" ] || cp -a "$f" "$ROOT/$LIB64/"
    done
    if printf '%s\n' "$dyn" | grep -q '(NEEDED).*\[libdconf\.so\.1\]'; then
        [ -e "$ROOT/$LIB64/libdconf.so.1" ] || die "libdconf.so.1, which $DCONF_MODULE needs, is not next to it"
    fi
    note "dconf GSettings backend from $DCONF_SOURCE"
else
    warn "no glibc libdconfsettings.so found (install e.g. ca.desrt.dconf-editor from flathub);"
    warn "glibc GTK apps will not follow the desktop theme settings"
fi

# ld.so.conf lists the directories of ld.so.cache besides the loader's own
# /usr/lib/x86_64-linux-gnu. update-nvidia adds NVIDIA's directories through
# ld.so.conf.d, included first so that they win, as flatpak gives the NVIDIA
# GL extension priority over Mesa. The cache is generated below for this tree
# alone; on the target machine glibc-compat's trigger rebuilds it with
# libexec/update-ld-cache.
LDCONF="$ROOT/$OWN/ld.so.conf"
mkdir -p "$ROOT/$OWN/ld.so.conf.d" "$ROOT/$OWN/libexec"
printf '%s\n' "# glibc-compat: directories of ld.so.cache (see libexec/update-ld-cache)" \
    "include /$OWN/ld.so.conf.d/*.conf" > "$LDCONF"
cp "$SCRIPT_DIR/files/update-ld-cache" "$ROOT/$OWN/libexec/update-ld-cache"
chmod 755 "$ROOT/$OWN/libexec/update-ld-cache"
# NVIDIA's userspace is set up on the target machine from NVIDIA's installer,
# which update-nvidia also looks for in the directories its configuration
# file lists (none by default; apk keeps a changed one on upgrades).
cp "$SCRIPT_DIR/files/update-nvidia" "$ROOT/$OWN/libexec/update-nvidia"
chmod 755 "$ROOT/$OWN/libexec/update-nvidia"
mkdir -p "$ROOT/etc/glibc-compat"
cp "$SCRIPT_DIR/files/nvidia-installer-dirs" "$ROOT/etc/glibc-compat/nvidia-installer-dirs"
chmod 644 "$ROOT/etc/glibc-compat/nvidia-installer-dirs"

NVCONF=
if [ -n "$NV_NAME" ]; then
    NVCONF="$NVROOT/$OWN/ld.so.conf.d/nvidia.conf"
    mkdir -p "$NVROOT/$OWN/ld.so.conf.d"
    printf '# glibc-compat: NVIDIA %s userspace (test tree)\n' "$NVIDIA" > "$NVCONF"
fi

# The glibc Vulkan loader reads the host's /usr/share/vulkan/icd.d as well (it
# is shared with the musl world). If the host's NVIDIA manifest names the
# driver by soname, it already resolves to the glibc driver through
# ld.so.cache, and a second manifest would list every NVIDIA GPU twice.
host_has_nvidia_icd() {
    f=/usr/share/vulkan/icd.d/nvidia_icd.json
    if [ -n "${GLIBC_RUN_NS:-}" ]; then
        # Inside glibc-run that directory shows glibc-run's own manifests.
        command -v apk >/dev/null 2>&1 && apk info --who-owns "$f" >/dev/null 2>&1
        return
    fi
    [ -f "$f" ] && grep -q '"libGLX_nvidia\.so\.0"' "$f"
}
SKIP_MERGE=
if [ -n "$NV_NAME" ] && host_has_nvidia_icd; then
    SKIP_MERGE=vulkan/icd.d/nvidia_icd.json
fi

# Copy a GL extension to <tree>/<libdir>/GL/<name> and register its lib/
# directory in <conf>.
add_gl_ext() { # <tree> <libdir> <name> <files dir> <conf>
    [ -n "$4" ] && [ -d "$4" ] || die "add_gl_ext: missing source for $3"
    dst="$1/$2/GL/$3"
    rm -rf "$dst"
    mkdir -p "$dst"
    cp -a "$4/." "$dst/"
    [ ! -d "$dst/lib" ] || echo "/$2/GL/$3/lib" >> "$5"
}

# Reproduce flatpak's merge-dirs: <libdir>/GL/<dir>/<file> -> ../<name>/<dir>/<file>.
# Each tree links only its own extension. Flatpak would let NVIDIA win when
# both extensions ship the same name, but two packages cannot own one path,
# so such a clash stops the build (none exists today; the NVIDIA tree is
# merged after build/root, which is what it is checked against).
merge_gl() { # <tree> <libdir> <name>
    for m in $MERGE_DIRS; do
        up=$(echo "$m" | sed 's|[^/][^/]*|..|g')
        src="$1/$2/GL/$3/$m"
        [ -d "$src" ] || continue
        mkdir -p "$1/$2/GL/$m"
        for f in "$src"/* "$src"/.[!.]*; do
            [ -e "$f" ] || [ -L "$f" ] || continue
            b=$(basename "$f")
            [ "$m/$b" != "$SKIP_MERGE" ] || continue
            link="$1/$2/GL/$m/$b"
            # A name the tree already has keeps its first entry, as in flatpak.
            [ ! -e "$link" ] && [ ! -L "$link" ] || continue
            if [ "$1" != "$ROOT" ] && { [ -e "$ROOT/$2/GL/$m/$b" ] || [ -L "$ROOT/$2/GL/$m/$b" ]; }; then
                die "/$2/GL/$m/$b exists in both Mesa and $3; the packages cannot share it"
            fi
            ln -s "$up/$3/$m/$b" "$link"
        done
    done
}

log "Mesa ($GL_DEFAULT_REF)"
add_gl_ext "$ROOT" "$LIB64" default "$GL_DEFAULT_FILES" "$LDCONF"
merge_gl "$ROOT" "$LIB64" default
if [ -n "$NV_NAME" ]; then
    log "NVIDIA $NVIDIA ($NV_REF) -> build/root-nvidia"
    add_gl_ext "$NVROOT" "$LIB64" "$NV_NAME" "$NV_FILES" "$NVCONF"
    merge_gl "$NVROOT" "$LIB64" "$NV_NAME"
    [ -z "$SKIP_MERGE" ] || note "Vulkan: using the host's soname-based nvidia_icd.json (avoids a duplicate GPU)"
fi

# Optional platform extensions with their flatpak mount points. The VA-API
# driver for NVIDIA GPUs (nvidia-vaapi-driver, MIT) is free software that
# decodes through NVIDIA's libcuda once update-nvidia has set that up. The
# ones taken are recorded in buildinfo (EXT_REFS).
EXT_REFS=
for spec in \
    "org.freedesktop.Platform.VAAPI.nvidia:dri/nvidia-vaapi-driver" \
    "org.freedesktop.Platform.codecs-extra:codecs-extra"; do
    id=${spec%%:*}
    subdir=${spec#*:}
    tree=$ROOT
    conf=$LDCONF
    want=$(metadata_value "$GN_META" "Extension $id" version)
    [ -n "$want" ] || continue
    src=$(files_of "$id/$ARCH/$want")
    if [ -z "$src" ]; then
        note "optional $id//$want is not installed — skipped"
        continue
    fi
    log "$id//$want"
    mkdir -p "$tree/$LIB64/$subdir"
    cp -a "$src/." "$tree/$LIB64/$subdir/"
    [ ! -d "$tree/$LIB64/$subdir/lib" ] || echo "/$LIB64/$subdir/lib" >> "$conf"
    EXT_REFS="$EXT_REFS $id/$ARCH/$want"
done

# Flatpak adds codecs-extra's GStreamer plugins through GST_PLUGIN_SYSTEM_PATH;
# without environment variables they have to sit in the default plugin dir.
if [ -d "$ROOT/$LIB64/codecs-extra/lib/gstreamer-1.0" ]; then
    for f in "$ROOT/$LIB64/codecs-extra/lib/gstreamer-1.0"/*.so; do
        [ -e "$f" ] || continue
        b=$(basename "$f")
        [ -e "$ROOT/$LIB64/gstreamer-1.0/$b" ] || ln -s "../codecs-extra/lib/gstreamer-1.0/$b" "$ROOT/$LIB64/gstreamer-1.0/$b"
    done
fi

if [ "$WITH_I386" -eq 1 ]; then
    log "32-bit: $C32_REF"
    mkdir -p "$ROOT/$LIB32"
    cp -a "$C32_FILES/." "$ROOT/$LIB32/"
    ln -s i386-linux-gnu/ld-linux.so.2 "$ROOT/usr/lib/ld-linux.so.2"
    install_libcrypt1 "$LIBXCRYPT32_PKG" usr/lib32 "$LIB32" ELF32 GLIBC_2.0
    note "32-bit libcrypt.so.1 from $LIBXCRYPT32_PKG"
    log "32-bit Mesa ($GL32_DEFAULT_REF)"
    add_gl_ext "$ROOT" "$LIB32" default "$GL32_DEFAULT_FILES" "$LDCONF"
    merge_gl "$ROOT" "$LIB32" default
    # After the GL directory, as for 64-bit, where the loader's default
    # directory comes last: Mesa's own libdrm and libgbm win over the copies
    # in Compat.i386.
    echo "/$LIB32" >> "$LDCONF"
    if [ -n "$NV_NAME" ]; then
        log "32-bit NVIDIA ($GL32_NV_REF) -> build/root-nvidia"
        add_gl_ext "$NVROOT" "$LIB32" "$NV_NAME" "$GL32_NV_FILES" "$NVCONF"
        merge_gl "$NVROOT" "$LIB32" "$NV_NAME"
    fi
    # 32-bit processes read the same /etc/ld.so.preload; their loader finds
    # the 32-bit build under the same name.
    build_preload i686-linux-gnu "$ROOT/$LIB32/$PRELOAD"
    note "handoff library $PRELOAD (32-bit)"
fi

# A few runtime libraries carry an RPATH relative to the process's current
# directory (libwoff2*: "lib/x86_64-linux-gnu"), so they would search
# <cwd>/lib/x86_64-linux-gnu first. Remove such entries (64-bit only;
# rewriting 32-bit libraries has made them unreadable for ldconfig before).
relative_rpath_files() {
    for t in "$ROOT" "$NVROOT"; do
        [ ! -d "$t/$LIB64" ] || find "$t/$LIB64" -type f -name '*.so*'
    done | while IFS= read -r f; do
        readelf -h "$f" 2>/dev/null | grep -q 'ELF64' || continue
        r=$(readelf -d "$f" 2>/dev/null | sed -n 's/.*(R\(UN\)\{0,1\}PATH).*\[\(.*\)\]/\2/p')
        [ -n "$r" ] || continue
        if printf '%s\n' "$r" | tr ':' '\n' | grep -q -v -e '^/' -e '^\$ORIGIN'; then
            printf '%s\n' "$f"
        fi
    done
}
rel=$(relative_rpath_files)
if [ -n "$rel" ]; then
    if command -v patchelf >/dev/null 2>&1; then
        printf '%s\n' "$rel" | while IFS= read -r f; do patchelf --remove-rpath "$f"; done
        note "removed a cwd-relative RPATH from $(printf '%s\n' "$rel" | wc -l | tr -d ' ') libraries"
    else
        warn "patchelf is missing: $(printf '%s\n' "$rel" | wc -l | tr -d ' ') libraries keep a cwd-relative RPATH"
    fi
fi

# --- ld.so.cache -------------------------------------------------------------
# Generated inside a sandbox that sees only the assembled /usr and /etc, so the
# cache can only ever list glibc libraries (the host's musl /usr/lib is not
# even visible) and the paths in it are the final ones. The file lives in
# /usr/lib/glibc-compat (not apk-protected like /etc, so upgrades replace it).
# glibc-compat ships the cache of build/root alone. The cache with the NVIDIA
# test tree on top is generated too, but only to check it: its listing,
# build/cache-nvidia.txt, is what update-ld-cache has to produce once
# update-nvidia has set up the same driver (test/sandbox-check.sh and
# test/apk-check.sh compare).
in_tree() {
    bwrap --ro-bind "$ROOT/usr" /usr --bind "$ROOT/etc" /etc \
        --symlink usr/lib /lib --symlink usr/lib /lib64 \
        --dev /dev --proc /proc "$@"
}
# The same view with build/root-nvidia installed on top.
in_full_tree() {
    bwrap --overlay-src "$ROOT/usr" --overlay-src "$NVROOT/usr" --ro-overlay /usr \
        --ro-bind "$ROOT/etc" /etc \
        --symlink usr/lib /lib --symlink usr/lib /lib64 \
        --dev /dev --proc /proc "$@"
}
# A cache listing may name glibc directories only and must have what every
# glibc program needs, including the handoff library that /etc/ld.so.preload
# names without a path.
check_cache() { # <listing> <description>
    outside=$(sed 's/.* => //' "$1" | grep -v -e "^/$LIB64/" -e "^/$LIB32/" || true)
    [ -z "$outside" ] || die "$2 points outside the glibc directories: $outside"
    for want in 'libc.so.6 (libc6,x86-64)' 'libGL.so.1 (libc6,x86-64)' 'libvulkan.so.1 (libc6,x86-64)' \
        'libcrypt.so.1 (libc6,x86-64)' "$PRELOAD (libc6,x86-64)"; do
        grep -qF "$want" "$1" || die "$2 lacks $want"
    done
    if [ "$WITH_I386" -eq 1 ]; then
        for want in 'libc.so.6 (libc6)' 'libcrypt.so.1 (libc6)' "$PRELOAD (libc6)"; do
            grep -qF "$want" "$1" || die "$2 lacks the 32-bit $want"
        done
    fi
}

log "ld.so.cache"
in_tree --bind "$ROOT/$OWN" /out -- \
    "/$OWN/bin/ldconfig.real" -i -X -f "/$OWN/ld.so.conf" -C /out/ld.so.cache 2> "$OUT/ldconfig.log" || {
    cat "$OUT/ldconfig.log" >&2
    die "ldconfig failed"
}
ln -s ../usr/lib/glibc-compat/ld.so.cache "$ROOT/etc/ld.so.cache"
unreadable=$(in_tree -- "/$OWN/bin/ldconfig.real" -v -N -X -f "/$OWN/ld.so.conf" 2>&1 | grep -c 'is truncated' || true)
[ "$unreadable" -eq 0 ] || die "$unreadable libraries are unreadable for ldconfig"
"$ROOT/$OWN/bin/ldconfig.real" -p -C "$ROOT/$OWN/ld.so.cache" | grep ' => ' > "$OUT/cache.txt" || true
check_cache "$OUT/cache.txt" "ld.so.cache"
! grep -q -e '/GL/nvidia-' -e 'libGLX_nvidia' "$OUT/cache.txt" || die "ld.so.cache of build/root lists NVIDIA libraries"
note "$(wc -l < "$OUT/cache.txt" | tr -d ' ') entries, all under /$LIB64 or /$LIB32"

# libcrypt.so.1 comes from another distribution: the runtime's glibc has to
# have every symbol and symbol version it needs. The loader relocates it
# completely (what "ldd -r" does) and reports anything missing.
check_binds() { # <loader> <library>
    out=$(in_tree --setenv LD_TRACE_LOADED_OBJECTS 1 --setenv LD_BIND_NOW 1 --setenv LD_WARN yes \
        -- "$1" "$2" 2>&1) || die "$2 does not load with the runtime's glibc: $out"
    ! printf '%s\n' "$out" | grep -q -e 'not found' -e 'undefined symbol' -e 'error' ||
        die "$2 does not bind to the runtime's glibc: $out"
}
check_binds /usr/lib/ld-linux-x86-64.so.2 "/$LIB64/libcrypt.so.1"
[ "$WITH_I386" -eq 0 ] || check_binds /usr/lib/ld-linux.so.2 "/$LIB32/libcrypt.so.1"
note "libcrypt.so.1 binds to the runtime's glibc"
check_binds /usr/lib/ld-linux-x86-64.so.2 "/$LIB64/libfuse.so.2"
note "libfuse.so.2 binds to the runtime's glibc"
if [ -n "$DCONF_MODULE" ]; then
    check_binds /usr/lib/ld-linux-x86-64.so.2 "/$LIB64/gio/modules/libdconfsettings.so"
    note "libdconfsettings.so binds to the runtime's glibc"
fi

if [ -n "$NV_NAME" ]; then
    log "ld.so.cache with NVIDIA's userspace (check only)"
    mkdir -p "$OUT/cache-nvidia.d"
    in_full_tree --bind "$OUT/cache-nvidia.d" /out -- \
        "/$OWN/bin/ldconfig.real" -i -X -f "/$OWN/ld.so.conf" -C /out/ld.so.cache 2>> "$OUT/ldconfig.log" || {
        cat "$OUT/ldconfig.log" >&2
        die "ldconfig failed with NVIDIA's userspace"
    }
    unreadable=$(in_full_tree -- "/$OWN/bin/ldconfig.real" -v -N -X -f "/$OWN/ld.so.conf" 2>&1 | grep -c 'is truncated' || true)
    [ "$unreadable" -eq 0 ] || die "$unreadable libraries are unreadable for ldconfig with NVIDIA's userspace"
    "$ROOT/$OWN/bin/ldconfig.real" -p -C "$OUT/cache-nvidia.d/ld.so.cache" | grep ' => ' > "$OUT/cache-nvidia.txt" || true
    rm -rf "$OUT/cache-nvidia.d"
    check_cache "$OUT/cache-nvidia.txt" "ld.so.cache with NVIDIA's userspace"
    grep -qF 'libGLX_nvidia.so.0 (libc6,x86-64)' "$OUT/cache-nvidia.txt" ||
        die "ld.so.cache with NVIDIA's userspace lacks libGLX_nvidia.so.0"
    [ -z "$GL32_NV_REF" ] || grep -qF 'libGLX_nvidia.so.0 (libc6)' "$OUT/cache-nvidia.txt" ||
        die "ld.so.cache with NVIDIA's userspace lacks the 32-bit libGLX_nvidia.so.0"
    # NVIDIA's userspace may only add entries, and only from the directories
    # it registers.
    LC_ALL=C sort "$OUT/cache.txt" > "$OUT/cache.sorted"
    LC_ALL=C sort "$OUT/cache-nvidia.txt" > "$OUT/cache-nvidia.sorted"
    lost=$(LC_ALL=C comm -23 "$OUT/cache.sorted" "$OUT/cache-nvidia.sorted")
    added=$(LC_ALL=C comm -13 "$OUT/cache.sorted" "$OUT/cache-nvidia.sorted")
    rm -f "$OUT/cache.sorted" "$OUT/cache-nvidia.sorted"
    [ -z "$lost" ] || die "entries of ld.so.cache disappear with NVIDIA's userspace: $(printf '%s\n' "$lost" | head -n 3)"
    nv_dirs=$(grep -v '^#' "$NVCONF")
    foreign=$(printf '%s\n' "$added" | sed -n 's/.* => //p' | while IFS= read -r p; do
        ok=0
        for d in $nv_dirs; do
            case $p in "$d"/*) ok=1 ;; esac
        done
        [ "$ok" -eq 1 ] || printf '%s\n' "$p"
    done)
    [ -z "$foreign" ] || die "NVIDIA's userspace adds cache entries outside its directories: $foreign"
    note "$(printf '%s\n' "$added" | grep -c ' => ') more entries with NVIDIA's userspace, all from its own directories"
fi

# The GIO module cache must list the added dconf backend; regenerate it with
# the runtime's own tool, running against the assembled tree.
if [ -n "$DCONF_MODULE" ]; then
    in_tree --bind "$ROOT/$LIB64/gio/modules" "/$LIB64/gio/modules" \
        --ro-bind "$GN/bin/gio-querymodules" /gio-querymodules \
        -- /gio-querymodules "/$LIB64/gio/modules" || die "gio-querymodules failed"
    grep -q '^libdconfsettings.so: gsettings-backend' "$ROOT/$LIB64/gio/modules/giomodule.cache" ||
        die "giomodule.cache does not list the dconf backend"
fi

# Python bytecode that the Mesa extensions keep next to their license texts
# (from generator scripts): nothing runs it. Both packages leave it out.
for d in "$ROOT/$LIB64/GL" "$ROOT/$LIB32/GL"; do
    [ -d "$d" ] || continue
    find "$d" -type d -name __pycache__ -prune -exec rm -rf {} +
done

# --- safety: what the tree may contain ------------------------------------------
bad=$(cd "$ROOT" && find . -mindepth 1 | sed 's|^\./||' | while IFS= read -r p; do
    case $p in
        etc | etc/ld.so.cache | etc/ld.so.preload | \
            etc/glibc-compat | etc/glibc-compat/nvidia-installer-dirs | \
            etc/pki | etc/pki/tls | etc/pki/tls/cert.pem | etc/pki/tls/certs | \
            etc/pki/ca-trust | etc/pki/ca-trust/source | etc/pki/ca-trust/source/anchors | \
            etc/pki/ca-trust/source/anchors/host-ca-bundle.crt | \
            usr | usr/lib | usr/lib/ld-linux-x86-64.so.2 | usr/lib/ld-linux.so.2 | \
            usr/lib/x86_64-linux-gnu | usr/lib/x86_64-linux-gnu/* | \
            usr/lib/i386-linux-gnu | usr/lib/i386-linux-gnu/* | \
            usr/lib/glibc-compat | usr/lib/glibc-compat/* | \
            usr/lib/locale | usr/lib/locale/* | \
            usr/libexec | usr/libexec/*) ;;
        *) echo "/$p" ;;
    esac
done)
[ -z "$bad" ] || die "unexpected paths in the tree: $bad"
for l in usr/lib/ld-linux-x86-64.so.2 etc/ld.so.cache etc/pki/tls/cert.pem etc/pki/ca-trust/source/anchors/host-ca-bundle.crt; do
    [ -L "$ROOT/$l" ] || die "/$l must be a symlink"
done
special=$(find "$ROOT" ! -type l \( -perm -4000 -o -perm -2000 -o -perm -0020 -o -perm -0002 \))
[ -z "$special" ] || die "setuid/setgid or group/world-writable entries: $special"
abs_links=$(find "$ROOT" -type l -lname '/*' ! -path "$ROOT/etc/pki/*")
[ -z "$abs_links" ] || die "absolute symlinks outside /etc/pki: $abs_links"
# Nothing of NVIDIA's in build/root (the free VA-API driver for NVIDIA GPUs
# in dri/nvidia-vaapi-driver is not NVIDIA's): update-nvidia sets that up.
nv_in_base=$({
    find "$ROOT/$LIB64/GL" "$ROOT/$LIB32/GL" -mindepth 1 -maxdepth 1 -name 'nvidia*'
    find "$ROOT" \( -name 'libGLX_nvidia*' -o -name 'libcuda.so*' -o -name 'libnvidia-*' \) -print
    grep -l 'nvidia' "$LDCONF"
} 2>/dev/null || true)
[ -z "$nv_in_base" ] || die "NVIDIA files in build/root: $nv_in_base"

if [ -n "$NV_NAME" ]; then
    bad=$(cd "$NVROOT" && find . -mindepth 1 | sed 's|^\./||' | while IFS= read -r p; do
        case $p in
            usr | usr/lib | usr/lib/x86_64-linux-gnu | usr/lib/i386-linux-gnu | \
                usr/lib/x86_64-linux-gnu/GL | usr/lib/x86_64-linux-gnu/GL/* | \
                usr/lib/i386-linux-gnu/GL | usr/lib/i386-linux-gnu/GL/* | \
                usr/lib/x86_64-linux-gnu/dri | usr/lib/x86_64-linux-gnu/dri/nvidia-vaapi-driver | \
                usr/lib/x86_64-linux-gnu/dri/nvidia-vaapi-driver/* | \
                usr/lib/glibc-compat | usr/lib/glibc-compat/ld.so.conf.d | \
                usr/lib/glibc-compat/ld.so.conf.d/nvidia.conf | usr/lib/glibc-compat/buildinfo-nvidia) ;;
            *) echo "/$p" ;;
        esac
    done)
    [ -z "$bad" ] || die "unexpected paths in build/root-nvidia: $bad"
    # Two packages cannot own the same file; a directory both have must be
    # a real directory in both.
    shared=$(cd "$NVROOT" && find . -mindepth 1 | sed 's|^\./||' | while IFS= read -r p; do
        if [ -d "$NVROOT/$p" ] && [ ! -L "$NVROOT/$p" ]; then
            if [ -L "$ROOT/$p" ] || { [ -e "$ROOT/$p" ] && [ ! -d "$ROOT/$p" ]; }; then echo "/$p"; fi
        elif [ -e "$ROOT/$p" ] || [ -L "$ROOT/$p" ]; then
            echo "/$p"
        fi
    done)
    [ -z "$shared" ] || die "build/root and build/root-nvidia would both own: $shared"
    special=$(find "$NVROOT" ! -type l \( -perm -4000 -o -perm -2000 -o -perm -0020 -o -perm -0002 \))
    [ -z "$special" ] || die "setuid/setgid or group/world-writable entries in build/root-nvidia: $special"
    abs_links=$(find "$NVROOT" -type l -lname '/*')
    [ -z "$abs_links" ] || die "absolute symlinks in build/root-nvidia: $abs_links"
    # apk keeps one set of permissions per directory, whichever package has it.
    odd_dirs=$(find "$NVROOT" -type d ! -perm 0755)
    [ -z "$odd_dirs" ] || die "directories in build/root-nvidia without mode 0755: $odd_dirs"
fi

# --- metadata ------------------------------------------------------------------
# One time stamp for both trees, so a pair from one build is recognisable.
ASSEMBLED=$(date -u '+%Y-%m-%dT%H:%MZ')
{
    echo "glibc-compat $VERSION, assembled $ASSEMBLED"
    echo "$GNOME_REF $(commit_of "$GNOME_REF")"
    echo "$GL_DEFAULT_REF $(commit_of "$GL_DEFAULT_REF")"
    [ -z "$C32_REF" ] || echo "$C32_REF $(commit_of "$C32_REF")"
    [ -z "$GL32_DEFAULT_REF" ] || echo "$GL32_DEFAULT_REF $(commit_of "$GL32_DEFAULT_REF")"
    echo "$LIBXCRYPT64_PKG $LIBXCRYPT64_SHA256"
    [ "$WITH_I386" -eq 0 ] || echo "$LIBXCRYPT32_PKG $LIBXCRYPT32_SHA256"
    echo "runtime-branch $FD_BRANCH"
    # appended after the lines that tests read by number
    echo "$FUSE2_PKG $FUSE2_SHA256"
    for r in $EXT_REFS; do
        echo "$r $(commit_of "$r")"
    done
    [ -z "$DCONF_SOURCE" ] || echo "dconf-module $DCONF_SOURCE"
} > "$ROOT/$OWN/buildinfo"

# The package version is the project's; its release number (-rN) is the
# pkgrel of the cports template, which package-apk.sh reads too.
PKGVER=$VERSION
{
    echo "PKGNAME='glibc-compat'"
    echo "PKGVER='$PKGVER'"
    echo "PKGDESC='glibc runtime for native glibc programs on musl (GNOME $GNOME_BRANCH, Mesa${C32_BRANCH:+, i386})'"
    # update-nvidia downloads NVIDIA's installer (curl) and unpacks it (bsdtar);
    # it replaces the separate glibc-compat-nvidia package of older releases.
    # vmware-workstation up to r3 registers a libcrypt.so.1 of its own (crypt
    # only) through ld.so.conf.d, which ld.so.cache would put first. The same
    # list as the cports template's depends.
    echo "PKGDEPENDS='!gcompat !glibc-compat-nvidia !vmware-workstation<25.0.0_p24995812-r4 curl libarchive-progs'"
} > "$OUT/pkginfo"

if [ -n "$NV_NAME" ]; then
    {
        echo "NVIDIA $NVIDIA test tree, assembled $ASSEMBLED"
        echo "$NV_REF $(commit_of "$NV_REF")"
        [ -z "$GL32_NV_REF" ] || echo "$GL32_NV_REF $(commit_of "$GL32_NV_REF")"
    } > "$NVROOT/$OWN/buildinfo-nvidia"
fi

log "Done: build/root ($(du -sh "$ROOT" | cut -f1)), glibc-compat $PKGVER"
[ -z "$NV_NAME" ] || log "Done: build/root-nvidia ($(du -sh "$NVROOT" | cut -f1)), NVIDIA $NVIDIA test tree"
