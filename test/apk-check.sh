#!/bin/sh
# test/apk-check.sh — install, upgrade and remove the package with apk in a throwaway root.
#
# apk-tools works on a scratch root (build/apk-check) inside a bubblewrap user
# namespace that maps us to root with full capabilities, so apk can chroot
# into the scratch root to run glibc-compat's scripts. A minimal musl
# userland copied from the host serves the scripts (bsdtar among it). Empty
# dummy packages stand in for glibc-compat's dependencies curl and
# libarchive-progs, and another one for the host's NVIDIA driver package
# (Chimera's nvidia<N>-libs): it installs /usr/lib/libGLX_nvidia.so.<version>
# and files in the directories that glibc-compat's trigger watches. NVIDIA's
# installer of that version, from build/downloads, is put into the root's
# /var/cache/glibc-compat, where update-nvidia takes it instead of
# downloading it.
#
# Checked: the package metadata (no dependency on any NVIDIA package, no
# NVIDIA file, the trigger and the pre-deinstall script); the trigger sets up
# NVIDIA's userspace when the driver package comes, keeps it on a new release
# of the same driver, replaces it on a driver update (NVIDIA's installer with
# only the version in its header changed stands in for the new version's)
# and removes it with the driver package, and keeps ld.so.cache right all
# along (it must match build/cache.txt or, with NVIDIA's userspace,
# build/cache-nvidia.txt, both verified by ./build.sh); upgrades from older
# glibc-compat packages work, also from the pair glibc-compat +
# glibc-compat-nvidia, which apk only replaces when told to remove
# glibc-compat-nvidia; and removing everything leaves nothing behind.
#
# Run it on the host as a normal user — not inside glibc-run, whose /bin/sh
# and /usr differ from the host's — after ./build.sh and ./package-apk.sh.
# The scratch root needs a few GB in build/ for a short time.
#
# Usage: test/apk-check.sh [--pkgdir=DIR] [--old=PACKAGE.apk[,PACKAGE.apk]]...
#   --pkgdir=DIR   where the package of the current build is (default build/)
#   --old=FILES    also check the upgrade from these older packages, installed
#                  together (a comma-separated list, e.g. an older
#                  glibc-compat with its glibc-compat-nvidia)
set -u

SCRIPT_DIR=$(cd "$(dirname "$0")/.." && pwd)
BUILD="$SCRIPT_DIR/build"
T="$BUILD/apk-check"
PKGDIR=$BUILD
OLD=
for arg in "$@"; do
    case $arg in
        --pkgdir=*) PKGDIR=${arg#--pkgdir=} ;;
        --old=?*) OLD="$OLD ${arg#--old=}" ;;
        *)
            echo "usage: test/apk-check.sh [--pkgdir=DIR] [--old=PACKAGE.apk[,PACKAGE.apk]]..." >&2
            exit 2
            ;;
    esac
done

failures=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() {
    printf 'FAIL  %s\n' "$*"
    failures=$((failures + 1))
}
info() { printf '      %s\n' "$*"; }
die() {
    echo "apk-check.sh: $*" >&2
    exit 2
}

if [ -n "${GLIBC_RUN_NS:-}" ] || [ -e /usr/.musl-lib ]; then
    die "this shell runs inside glibc-run; start the test from a plain host shell"
fi
for t in apk bwrap; do
    command -v "$t" >/dev/null 2>&1 || die "$t is required"
done
MUSL_LD=/lib/ld-musl-x86_64.so.1
[ -x "$MUSL_LD" ] || die "no musl loader at $MUSL_LD"

# The package of the current build, by the version ./build.sh recorded.
[ -f "$BUILD/pkginfo" ] && [ -f "$BUILD/cache.txt" ] || die "no build — run ./build.sh and ./package-apk.sh first"
PKGVER=$(. "$BUILD/pkginfo" && printf '%s\n' "$PKGVER")
# the release number of package-apk.sh's package: the template's pkgrel
PKGREL=$(sed -n 's/^pkgrel = \([0-9][0-9]*\)$/\1/p' "$SCRIPT_DIR/cports/user/glibc-compat/template.py")
[ -n "$PKGREL" ] || die "cports/user/glibc-compat/template.py has no pkgrel"
BASE_APK="$PKGDIR/glibc-compat-$PKGVER-r$PKGREL.apk"
[ -f "$BASE_APK" ] || die "$BASE_APK is missing — run ./package-apk.sh (or pass --pkgdir)"
for set in $OLD; do
    for f in $(echo "$set" | tr , ' '); do
        [ -f "$f" ] || die "no such package: $f"
    done
done

# The NVIDIA driver the test tree build/root-nvidia was made for, and its installer.
NV_VERSION=
NV_RUN=
NVINFO="$BUILD/root-nvidia/usr/lib/glibc-compat/buildinfo-nvidia"
if [ -f "$NVINFO" ] && [ -f "$BUILD/cache-nvidia.txt" ]; then
    NV_VERSION=$(sed -n '1s/^NVIDIA \([0-9.]*\) .*/\1/p' "$NVINFO")
    NV_RUN="$BUILD/downloads/NVIDIA-Linux-x86_64-$NV_VERSION.run"
    [ -f "$NV_RUN" ] && [ -f "$NV_RUN.sha256sum" ] || {
        info "(no $NV_RUN with its .sha256sum: the NVIDIA steps are skipped)"
        NV_VERSION=
    }
fi
NV_DRIVER=
[ -z "$NV_VERSION" ] || NV_DRIVER="nvidia${NV_VERSION%%.*}-libs"

as_root() { # <command...> — uid 0 with full capabilities in a user namespace
    bwrap --dev-bind / / --unshare-user --uid 0 --gid 0 --cap-add ALL -- "$@"
}

APK_OUT=
apk_root() { # <apk arguments...>; output in APK_OUT, status returned
    APK_OUT=$(bwrap --dev-bind / / --dev-bind /dev "$T/dev" --bind /proc "$T/proc" \
        --unshare-user --uid 0 --gid 0 --cap-add ALL -- \
        apk --root "$T" --allow-untrusted --network=no --cache=no --logfile=no \
        --interactive=no --progress=no "$@" 2>&1)
}

DUMMIES="$BUILD/apk-check-dummies"
cleanup() {
    as_root rm -rf "$T" "$DUMMIES"
    rm -f "$BUILD/apk-check.before" "$BUILD/apk-check.after" "$BUILD/apk-check.base"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
rm -rf "$DUMMIES"
mkdir -p "$DUMMIES"

mkdummy() { # <name> <version> <files dir>
    as_root apk mkpkg --info name:"$1" --info version:"$2" --info arch:x86_64 \
        --info license:MIT --info description:"test stand-in for the host package" \
        --files "$3" --output "$DUMMIES/$1-$2.apk" || die "cannot build the dummy $1-$2"
}
# glibc-compat's dependencies; the tools it uses from them are copied below.
mkdir -p "$DUMMIES/empty"
mkdummy curl 99.0.0-r99 "$DUMMIES/empty"
mkdummy libarchive-progs 99.0.0-r99 "$DUMMIES/empty"
# The host's NVIDIA driver package: what update-nvidia and the trigger look at.
mkdriver() { # <driver version> <package release>
    d="$DUMMIES/driver-$1-$2"
    mkdir -p "$d/usr/lib/nvidia/wine" "$d/usr/lib/gbm"
    : > "$d/usr/lib/libGLX_nvidia.so.$1"
    ln -sf "libGLX_nvidia.so.$1" "$d/usr/lib/libGLX_nvidia.so.0"
    : > "$d/usr/lib/nvidia/wine/nvngx.dll"
    : > "$d/usr/lib/gbm/nvidia-drm_gbm.so"
    mkdummy "$NV_DRIVER" "$1-r$2" "$d"
}
DRIVER_APK=
if [ -n "$NV_VERSION" ]; then
    mkdriver "$NV_VERSION" 99
    mkdriver "$NV_VERSION" 100
    DRIVER_APK="$DUMMIES/$NV_DRIVER-$NV_VERSION-r99.apk"
    # A driver update to another version: NVIDIA's installer with only the
    # version in its header changed stands in for that version's installer,
    # with the checksum file NVIDIA would publish for it.
    NV_VERSION2=${NV_VERSION%.*}.99
    [ "$NV_VERSION2" != "$NV_VERSION" ] || NV_VERSION2=${NV_VERSION%.*}.98
    mkdriver "$NV_VERSION2" 0
    NV_RUN2="$DUMMIES/NVIDIA-Linux-x86_64-$NV_VERSION2.run"
    skip=$(head -n 40 "$NV_RUN" | tr -d '\0' | sed -n 's/^skip=\([0-9][0-9]*\)$/\1/p' | head -n 1)
    [ -n "$skip" ] || die "$NV_RUN has no skip= line"
    {
        head -n $((skip - 1)) "$NV_RUN" | sed "s/^version_string=$NV_VERSION\$/version_string=$NV_VERSION2/"
        tail -n +"$skip" "$NV_RUN"
    } > "$NV_RUN2"
    (cd "$DUMMIES" && sha256sum "${NV_RUN2##*/}" > "${NV_RUN2##*/}.sha256sum")
    # what ld.so.cache has to list then
    sed "s|/GL/nvidia-$(echo "$NV_VERSION" | tr . -)/|/GL/nvidia-$(echo "$NV_VERSION2" | tr . -)/|" \
        "$BUILD/cache-nvidia.txt" > "$DUMMIES/cache-nvidia-$NV_VERSION2.txt"
fi

# "name~version" dependencies of a package (an NVIDIA driver pin).
pins_of() { # <package file>
    apk adbdump "$1" | awk '
        /^  depends:/ { on = 1; next }
        on && /^    - / { sub(/^    - /, ""); gsub(/\047/, ""); if ($0 ~ /~/) print; next }
        on { on = 0 }'
}

# A fresh scratch root with the musl userland the package scripts need.
TOOLS="sh mktemp rm rmdir sed grep tr xargs realpath readlink mv chmod head tail wc cat ls cp ln mkdir sort awk find cut dirname id sha256sum tar bsdtar flock"
fresh_root() {
    as_root rm -rf "$T"
    mkdir -p "$T/usr/bin" "$T/usr/lib" "$T/etc/apk" "$T/dev" "$T/proc" "$T/tmp" "$T/var/cache"
    chmod 1777 "$T/tmp"
    ln -s usr/bin "$T/bin"
    ln -s usr/bin "$T/sbin"
    ln -s usr/lib "$T/lib"
    ln -s lib "$T/lib64"
    for t in $TOOLS; do
        src=$(command -v "$t") || die "host tool $t is missing"
        case $src in /*) ;; *) src=/usr/bin/$t ;; esac
        cp -L "$src" "$T/usr/bin/$t"
        "$MUSL_LD" --list "$src" 2>/dev/null | awk '$2 == "=>" { print $1, $3 }' | while read -r soname path; do
            [ -e "$T/usr/lib/$soname" ] || cp -L "$path" "$T/usr/lib/$soname"
        done
    done
    [ -e "$T/usr/lib/libc.so" ] || cp -L /usr/lib/libc.so "$T/usr/lib/libc.so"
    ln -sf libc.so "$T/usr/lib/ld-musl-x86_64.so.1"
    apk_root add --initdb --arch x86_64 || die "apk --initdb failed: $APK_OUT"
    apk_root add "$DUMMIES/curl-99.0.0-r99.apk" "$DUMMIES/libarchive-progs-99.0.0-r99.apk" ||
        die "cannot install the dummy dependencies: $APK_OUT"
    # What a clean removal must return to (apk's own database aside).
    snapshot > "$BUILD/apk-check.before"
}
snapshot() {
    (cd "$T" && find . | sed 's|^\./||' | grep -v -e '^usr/lib/apk' -e '^etc/apk' | LC_ALL=C sort)
}
# NVIDIA's installer where update-nvidia looks first (after a setup it keeps
# the one it used there, and only that one).
seed_installer() { # [installer, by default the one of NV_VERSION]
    [ -n "$NV_VERSION" ] || return 0
    run=${1:-$NV_RUN}
    mkdir -p "$T/var/cache/glibc-compat"
    ln -f "$run" "$T/var/cache/glibc-compat/"
    ln -f "$run.sha256sum" "$T/var/cache/glibc-compat/"
}

cache_listing() {
    "$T/usr/lib/glibc-compat/bin/ldconfig.real" -p -C "$T/usr/lib/glibc-compat/ld.so.cache" 2>&1 | grep ' => '
}
# NVIDIA's installer (update-nvidia) and flathub's GL.nvidia extensions (the
# test tree behind build/cache-nvidia.txt) differ in which development links
# (lib<name>.so) they have; their cache entries are left out of comparisons.
no_dev_links() {
    grep -v -E '^[[:space:]]+lib[^ ]*\.so \(.* => /usr/lib/[^/]*/GL/nvidia-[^/]*/lib/'
}
# After a transaction: the trigger ran, the cache is the expected one, and
# nothing temporary is left over.
check_state() { # <label> <expected listing file>
    label=$1
    want=$2
    case $APK_OUT in
        *"rebuilt ld.so.cache"*) pass "$label: the trigger rebuilt ld.so.cache" ;;
        *) fail "$label: the trigger did not run update-ld-cache" ;;
    esac
    if [ "$(cache_listing | no_dev_links)" = "$(no_dev_links < "$want")" ]; then
        pass "$label: ld.so.cache = ${want#"$BUILD/"} ($(cache_listing | wc -l | tr -d ' ') entries; development links aside)"
    else
        fail "$label: ld.so.cache differs from ${want#"$BUILD/"}"
        cache_listing > "$BUILD/apk-check-cache.txt"
        info "diff: build/apk-check-cache.txt vs ${want#"$BUILD/"}"
    fi
    left=$(
        [ ! -e "$T/var/cache/ldconfig" ] || echo /var/cache/ldconfig
        find "$T/usr/lib/x86_64-linux-gnu/GL" -maxdepth 1 -name '.nvidia-*.work' 2>/dev/null
        cd "$T/usr/lib/glibc-compat" && ls -A | grep -e '^\.ld\.so\.cache\.' -e '~$'
    )
    [ -z "$left" ] && pass "$label: no temporary files, work directory or ldconfig aux cache left" ||
        fail "$label: left behind: $(echo $left)"
}
check_nvidia() { # <label> <driver version that must be set up, "" for none>
    label=$1
    if [ -n "$2" ]; then
        # exactly this version's trees, no other one
        vd=$(echo "$2" | tr . -)
        want_trees=
        for a in i386-linux-gnu x86_64-linux-gnu; do
            [ ! -d "$T/usr/lib/$a" ] || want_trees="$want_trees /usr/lib/$a/GL/nvidia-$vd"
        done
        trees=$(find "$T/usr/lib/x86_64-linux-gnu/GL" "$T/usr/lib/i386-linux-gnu/GL" -maxdepth 1 -name 'nvidia-*' 2>/dev/null |
            while IFS= read -r t; do printf ' %s' "${t#"$T"}"; done | tr ' ' '\n' | LC_ALL=C sort | tr '\n' ' ')
        want_trees=$(echo "$want_trees" | tr ' ' '\n' | LC_ALL=C sort | tr '\n' ' ')
        if [ "$trees" = "$want_trees" ] &&
            [ "$(cat "$T/usr/lib/glibc-compat/nvidia/version" 2>/dev/null)" = "$2" ]; then
            pass "$label: update-nvidia set up NVIDIA's userspace $2 (and nothing of another version)"
        else
            fail "$label: NVIDIA's userspace $2 is not set up as the only one (trees:$trees)"
            printf '%s\n' "$APK_OUT" | grep -i -e nvidia -e error | tail -n 5 | while IFS= read -r l; do info "$l"; done
        fi
        other=$(ls -A "$T/var/cache/glibc-compat" 2>/dev/null | grep -v -x -F \
            -e "NVIDIA-Linux-x86_64-$2.run" -e "NVIDIA-Linux-x86_64-$2.run.sha256sum" -e .update-nvidia-downloads)
        [ -z "$other" ] &&
            pass "$label: the download cache holds nothing but the installer of $2 with its checksum" ||
            fail "$label: /var/cache/glibc-compat also holds: $(echo $other)"
    else
        nv=$(find "$T/usr/lib/x86_64-linux-gnu/GL" "$T/usr/lib/i386-linux-gnu/GL" -maxdepth 1 -name 'nvidia-*' 2>/dev/null
            [ ! -e "$T/usr/lib/glibc-compat/ld.so.conf.d/nvidia.conf" ] || echo nvidia.conf
            [ ! -e "$T/usr/lib/glibc-compat/nvidia" ] || echo glibc-compat/nvidia)
        [ -z "$nv" ] && pass "$label: no NVIDIA userspace" || fail "$label: NVIDIA files present: $(echo $nv)"
    fi
}
# After a setup: its installer stays in the cache with its checksum, so a
# repair needs no download.
check_kept() { # <label> <driver version>
    c=$T/var/cache/glibc-compat/NVIDIA-Linux-x86_64-$2.run
    [ -f "$c" ] && [ -f "$c.sha256sum" ] &&
        pass "$1: the cache keeps the installer of $2 with its checksum" ||
        fail "$1: the installer of $2 is not kept in the cache"
}
check_clean() { # <label> [snapshot file]
    label=$1
    base=${2:-"$BUILD/apk-check.before"}
    snapshot > "$BUILD/apk-check.after"
    extra=$(LC_ALL=C comm -13 "$base" "$BUILD/apk-check.after")
    missing=$(LC_ALL=C comm -23 "$base" "$BUILD/apk-check.after")
    if [ -z "$extra$missing" ]; then
        pass "$label: nothing is left behind"
    else
        fail "$label: the root differs"
        printf '%s\n' "$extra" | head -n 10 | while IFS= read -r l; do [ -z "$l" ] || info "left: /$l"; done
        printf '%s\n' "$missing" | head -n 10 | while IFS= read -r l; do [ -z "$l" ] || info "gone: /$l"; done
    fi
}
step() { # <label> <apk arguments...>
    label=$1
    shift
    if apk_root "$@"; then
        return 0
    fi
    fail "$label: apk $* failed"
    printf '%s\n' "$APK_OUT" | tail -n 8 | while IFS= read -r l; do info "$l"; done
    return 1
}

echo "== package metadata =="
deps_of() { # <package file>
    apk adbdump "$1" | awk '
        /^  depends:/ { on = 1; next }
        on && /^    - / { sub(/^    - /, ""); gsub(/\047/, ""); print; next }
        on { on = 0 }'
}
# Every path in a package: adbdump lists directories with their path and
# the files in them by name only.
paths_of() { # <package file>
    apk adbdump "$1" | awk '/^  - name: / { d = $3; print d; next } /^      - name: / { print d "/" $3 }'
}
# Exactly these: the conflicts (vmware-workstation older than r4 registers a
# libcrypt.so.1 of its own), and what update-nvidia needs (curl, bsdtar).
deps=$(deps_of "$BASE_APK" | LC_ALL=C sort | tr '\n' ' ')
want_deps='!gcompat !glibc-compat-nvidia !vmware-workstation<25.0.0_p24995812-r4 curl libarchive-progs '
[ "$deps" = "$want_deps" ] && pass "glibc-compat depends on no NVIDIA package: $deps" ||
    fail "glibc-compat depends on '$deps' instead of '$want_deps'"
# NVIDIA's own files; the free VA-API driver for NVIDIA GPUs and Mesa's
# NVPTX bitcode are not.
nv_files=$(paths_of "$BASE_APK" | grep -E '/(libGLX_nvidia|libEGL_nvidia|libcuda|libnvidia-|libnvcuvid|libnvoptix|nvidia_icd)[^/]*$|/GL/nvidia-' | head -n 3)
[ -z "$nv_files" ] && pass "glibc-compat contains no NVIDIA file" || fail "glibc-compat contains NVIDIA files: $(echo $nv_files)"
paths_of "$BASE_APK" | grep -qx 'usr/lib/glibc-compat/libexec/update-nvidia' &&
    pass "glibc-compat contains update-nvidia" || fail "glibc-compat lacks libexec/update-nvidia"
meta=$(apk adbdump "$BASE_APK" | sed -n '/^scripts:/,/^# data block/p')
ok=1
for t in /usr/lib/glibc-compat/ld.so.conf.d /usr/lib/nvidia/wine /usr/lib/gbm; do
    printf '%s\n' "$meta" | grep -qx "  - $t" || ok=0
done
printf '%s\n' "$meta" | grep -q 'update-nvidia --auto' || ok=0
printf '%s\n' "$meta" | grep -q 'update-nvidia --remove' || ok=0
[ "$ok" -eq 1 ] && pass "glibc-compat has its trigger (ld.so.conf.d and the driver's directories) and its pre-deinstall script" ||
    fail "glibc-compat lacks parts of its trigger or pre-deinstall script"

echo "== fresh installation =="
fresh_root
if step "glibc-compat" add "$BASE_APK"; then
    check_state "glibc-compat" "$BUILD/cache.txt"
    check_nvidia "glibc-compat" ""
    [ "$(readlink "$T/etc/ld.so.cache")" = ../usr/lib/glibc-compat/ld.so.cache ] &&
        pass "glibc-compat: /etc/ld.so.cache points to its cache" ||
        fail "glibc-compat: /etc/ld.so.cache is $(readlink "$T/etc/ld.so.cache")"
    dirs_conf="$T/etc/glibc-compat/nvidia-installer-dirs"
    [ -f "$dirs_conf" ] && ! grep -q -v -e '^#' -e '^$' "$dirs_conf" &&
        pass "glibc-compat: /etc/glibc-compat/nvidia-installer-dirs is there and lists no directory" ||
        fail "glibc-compat: /etc/glibc-compat/nvidia-installer-dirs is missing or lists a directory"
fi
if [ -n "$NV_VERSION" ]; then
    snapshot > "$BUILD/apk-check.base"
    seed_installer
    if step "+ $NV_DRIVER" add "$DRIVER_APK"; then
        check_state "+ $NV_DRIVER" "$BUILD/cache-nvidia.txt"
        check_nvidia "+ $NV_DRIVER" "$NV_VERSION"
        check_kept "+ $NV_DRIVER" "$NV_VERSION"
    fi
    # A new release of the driver package with the same driver: the trigger
    # fires, update-nvidia keeps what it has (nothing is downloaded).
    label="$NV_DRIVER -r99 -> -r100"
    if step "$label" add "$DUMMIES/$NV_DRIVER-$NV_VERSION-r100.apk"; then
        check_state "$label" "$BUILD/cache-nvidia.txt"
        check_nvidia "$label" "$NV_VERSION"
        case $APK_OUT in
            *download*) fail "$label: update-nvidia downloaded something" ;;
            *) pass "$label: nothing was downloaded" ;;
        esac
    fi
    # A driver update: the new version replaces the old one.
    seed_installer "$NV_RUN2"
    label="$NV_DRIVER $NV_VERSION -> $NV_VERSION2"
    if step "$label" add "$DUMMIES/$NV_DRIVER-$NV_VERSION2-r0.apk"; then
        check_state "$label" "$DUMMIES/cache-nvidia-$NV_VERSION2.txt"
        check_nvidia "$label" "$NV_VERSION2"
        check_kept "$label" "$NV_VERSION2"
    fi
    if step "- $NV_DRIVER" del "$NV_DRIVER"; then
        check_state "- $NV_DRIVER" "$BUILD/cache.txt"
        check_nvidia "- $NV_DRIVER" ""
        check_clean "- $NV_DRIVER: exactly glibc-compat's files" "$BUILD/apk-check.base"
    fi
    seed_installer
    if step "+ $NV_DRIVER again" add "$DRIVER_APK"; then
        check_nvidia "+ $NV_DRIVER again" "$NV_VERSION"
        check_kept "+ $NV_DRIVER again" "$NV_VERSION"
    fi
    step "removal" del glibc-compat "$NV_DRIVER" && check_clean "apk del glibc-compat $NV_DRIVER"
else
    info "(no NVIDIA test tree or installer: NVIDIA steps skipped)"
    step "removal" del glibc-compat && check_clean "apk del glibc-compat"
fi

for set in $OLD; do
    files=$(echo "$set" | tr , ' ')
    names=$(for f in $files; do basename "$f"; done | tr '\n' ' ')
    echo "== upgrade from $names=="
    fresh_root
    nvidia_old=0
    with_nv_pkg=0
    for f in $files; do
        [ -z "$(pins_of "$f")" ] || nvidia_old=1
        apk adbdump "$f" | grep -qx '  name: glibc-compat-nvidia' && with_nv_pkg=1
    done
    set --
    if [ "$nvidia_old" -eq 1 ]; then
        [ -n "$NV_VERSION" ] || {
            info "(an NVIDIA build, but no NVIDIA test tree or installer: skipped)"
            continue
        }
        # shellcheck disable=SC2086
        step "old packages" add $files "$DRIVER_APK" || continue
        want="$BUILD/cache-nvidia.txt"
    else
        # shellcheck disable=SC2086
        step "old packages" add $files || continue
        want="$BUILD/cache.txt"
    fi
    seed_installer
    if [ "$with_nv_pkg" -eq 1 ]; then
        # glibc-compat replaces glibc-compat-nvidia, which apk does not remove by itself.
        if apk_root add "$BASE_APK"; then
            fail "apk installed glibc-compat next to glibc-compat-nvidia"
        else
            pass "apk refuses glibc-compat next to glibc-compat-nvidia without '!glibc-compat-nvidia'"
        fi
        set -- '!glibc-compat-nvidia'
    fi
    if step "upgrade" add "$BASE_APK" "$@"; then
        check_state "upgrade" "$want"
        if [ "$nvidia_old" -eq 1 ]; then
            check_nvidia "upgrade" "$NV_VERSION"
        else
            check_nvidia "upgrade" ""
        fi
        case $APK_OUT in
            *"Upgrading glibc-compat ("* | *"Downgrading glibc-compat ("* | *"Replacing glibc-compat ("*)
                pass "upgrade: apk replaced glibc-compat in place" ;;
            *) fail "upgrade: no replacement of glibc-compat in the output" ;;
        esac
    fi
    if [ "$nvidia_old" -eq 1 ]; then
        step "removal" del glibc-compat "$NV_DRIVER" && check_clean "upgrade, then removal"
    else
        step "removal" del glibc-compat && check_clean "upgrade, then removal"
    fi
done

echo
if [ "$failures" -eq 0 ]; then
    echo "All checks passed."
else
    echo "$failures check(s) failed."
fi
exit "$failures"
