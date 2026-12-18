#!/bin/sh
# test/sandbox-check.sh — try the assembled trees against the live system without installing them.
#
# Every check runs in a bubblewrap sandbox where build/root (glibc-compat) and,
# if it was built, build/root-nvidia (NVIDIA's userspace as update-nvidia sets
# it up; test/nvidia-check.sh checks that the two match) are overlaid on the
# real /usr and /etc, which is what the system looks like after installation.
# First ld.so.cache is rebuilt there with update-ld-cache, as apk's trigger
# does after installing the package. musl programs must behave
# identically inside and outside the sandbox; glibc programs must resolve and
# run natively inside it.
#
# Run it on the host as a normal user — not inside glibc-run or any other
# namespace that already changes /usr. Needs bubblewrap >= 0.11 (overlay
# options; it must not be setuid).
#
# Programs of one machine to check in addition (its desktop, its glibc
# applications) go into test/local.conf, which git ignores. It is read by
# sh and may set:
#   MUSL_PROGRAMS   musl programs whose libraries must stay the same
#   GLIBC_PROGRAMS  glibc programs whose libraries must all be found
#   GUI_PROGRAM     a glibc GUI program for --apps (ideally WebKit-based)
#   GUI_READY       text in its log that says its window was painted
#   GUI_BUSY        text in its log that says a running instance took over
#
# Usage: test/sandbox-check.sh [--apps] [--base-only] [--appimage=FILE]
#   --apps        also start GUI_PROGRAM for a short GUI smoke test
#   --base-only   leave build/root-nvidia out (glibc-compat alone, as on a
#                 machine without an NVIDIA GPU)
#   --appimage=FILE
#                 also mount FILE, a classic AppImage (AppImageKit's runtime,
#                 which needs libfuse.so.2), with the tree's libfuse.so.2.
#                 This runs outside the sandbox, as FUSE needs the setuid
#                 fusermount3, so glibc-compat has to be installed already.
set -u

SCRIPT_DIR=$(cd "$(dirname "$0")/.." && pwd)
TREE="$SCRIPT_DIR/build/root"
NVTREE="$SCRIPT_DIR/build/root-nvidia"
WITH_APPS=0
BASE_ONLY=0
APPIMAGE=
for arg in "$@"; do
    case $arg in
        --apps) WITH_APPS=1 ;;
        --base-only) BASE_ONLY=1 ;;
        --appimage=?*) APPIMAGE=${arg#--appimage=} ;;
        *)
            echo "usage: test/sandbox-check.sh [--apps] [--base-only] [--appimage=FILE]" >&2
            exit 2
            ;;
    esac
done
[ "$BASE_ONLY" -eq 0 ] && [ -d "$NVTREE" ] || NVTREE=
MUSL_PROGRAMS=
GLIBC_PROGRAMS=
GUI_PROGRAM=
GUI_READY=
GUI_BUSY=
# shellcheck source=/dev/null
[ ! -f "$SCRIPT_DIR/test/local.conf" ] || . "$SCRIPT_DIR/test/local.conf"

failures=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() {
    printf 'FAIL  %s\n' "$*"
    failures=$((failures + 1))
}
skip() { printf 'SKIP  %s\n' "$*"; }
info() { printf '      %s\n' "$*"; }

[ -f "$TREE/usr/lib/glibc-compat/buildinfo" ] && [ -f "$SCRIPT_DIR/build/cache.txt" ] || {
    echo "no complete build/root — run ./build.sh first" >&2
    exit 2
}
if [ -n "$NVTREE" ]; then
    [ -f "$NVTREE/usr/lib/glibc-compat/buildinfo-nvidia" ] && [ -f "$SCRIPT_DIR/build/cache-nvidia.txt" ] || {
        echo "build/root-nvidia is incomplete — run ./build.sh again (or test with --base-only)" >&2
        exit 2
    }
fi
if [ -n "${GLIBC_RUN_NS:-}" ] || [ -e /usr/.musl-lib ]; then
    echo "this shell runs inside glibc-run; start the test from a plain host shell" >&2
    exit 2
fi
# An installed glibc-compat (an earlier build) is hidden inside the sandbox:
# the directories that belong to it alone show the assembled trees and
# nothing else, so exactly the new build is tested. The musl checks then
# compare the system as it is with the system after the upgrade. A glibc
# loader from anything else would make the comparison meaningless.
INSTALLED=0
if [ -d /usr/lib/glibc-compat ]; then
    INSTALLED=1
elif [ -e /usr/lib/ld-linux-x86-64.so.2 ] || [ -e /etc/ld.so.cache ]; then
    echo "a glibc loader or /etc/ld.so.cache that is not glibc-compat's exists here; the comparison would be meaningless" >&2
    exit 2
fi

# SANDBOX_NO_PRELOAD=1 hides /etc/ld.so.preload (control runs without the
# glibc → musl handoff library). Once CACHE_DIR is set, it replaces
# /usr/lib/glibc-compat (read-only unless CACHE_BIND=--bind).
CACHE_DIR=
CACHE_BIND=--ro-bind
sandbox() {
    set -- -- "$@"
    if [ "$INSTALLED" -eq 1 ]; then
        # Mounted after the /usr overlay, on the directories only glibc-compat
        # uses, and on /usr/libexec, which on Chimera only it fills.
        for d in usr/lib/x86_64-linux-gnu usr/lib/i386-linux-gnu usr/lib/locale usr/libexec; do
            if [ -n "$NVTREE" ] && [ -d "$NVTREE/$d" ]; then
                set -- --overlay-src "$TREE/$d" --overlay-src "$NVTREE/$d" --ro-overlay "/$d" "$@"
            elif [ -d "$TREE/$d" ]; then
                set -- --ro-bind "$TREE/$d" "/$d" "$@"
            elif [ -d "/$d" ]; then
                set -- --tmpfs "/$d" "$@"
            fi
        done
    fi
    # SANDBOX_TIMEOUT=N kills the sandbox after N seconds, with everything
    # started in it: it gets its own PID namespace, which dies with bwrap.
    # shellcheck disable=SC2086
    ${SANDBOX_TIMEOUT:+timeout -s KILL $SANDBOX_TIMEOUT} bwrap --die-with-parent \
        ${SANDBOX_TIMEOUT:+--unshare-pid} --dev-bind / / \
        --overlay-src /usr --overlay-src "$TREE/usr" ${NVTREE:+--overlay-src "$NVTREE/usr"} --ro-overlay /usr \
        --overlay-src /etc --overlay-src "$TREE/etc" --ro-overlay /etc \
        ${CACHE_DIR:+$CACHE_BIND "$CACHE_DIR" /usr/lib/glibc-compat} \
        ${SANDBOX_NO_PRELOAD:+--ro-bind /dev/null /etc/ld.so.preload} \
        "$@"
}

# Run a shell snippet outside and inside the sandbox; the outputs must match
# once run-specific noise is removed (ASLR load addresses, clang temp files).
normalize() {
    sed -e 's/ (0x[0-9a-f]*)//g' -e 's|/tmp/[A-Za-z0-9_.-]*\.o|/tmp/TMP.o|g'
}
same() { # <description> <shell snippet>
    out_a=$(sh -c "$2" 2>&1 | normalize)
    out_b=$(sandbox sh -c "$2" 2>&1 | normalize)
    if [ "$out_a" = "$out_b" ]; then
        pass "musl unchanged: $1"
    else
        fail "musl unchanged: $1"
        printf '%s\n' "$out_a" > "$SCRIPT_DIR/build/check-outside.txt"
        printf '%s\n' "$out_b" > "$SCRIPT_DIR/build/check-inside.txt"
        info "diff: build/check-outside.txt vs build/check-inside.txt"
    fi
}

sandbox true || {
    echo "cannot create the overlay sandbox (bubblewrap >= 0.11, not setuid, with unprivileged overlayfs needed)" >&2
    exit 2
}

if [ -n "$NVTREE" ]; then
    echo "(testing glibc-compat with NVIDIA's userspace; --base-only tests glibc-compat alone)"
else
    echo "(testing glibc-compat alone)"
fi
[ "$INSTALLED" -eq 0 ] ||
    echo "(the installed $(sed -n 1p /usr/lib/glibc-compat/buildinfo 2>/dev/null || echo glibc-compat) is hidden in the sandbox; musl is compared with the system as it is)"
echo "== ld.so.cache: rebuilt by update-ld-cache, as apk's trigger does =="
# A writable copy of /usr/lib/glibc-compat as it is once installed (and
# NVIDIA's userspace set up); every later check uses the cache built here,
# read-only.
CACHE_DIR=$(mktemp -d) && [ -n "$CACHE_DIR" ] || {
    echo "cannot create a temporary directory" >&2
    exit 2
}
tmp=
lc_dir=
am_dir=
fwd_dir=
gui_pid=
trap '[ -z "$gui_pid" ] || kill -KILL -- "-$gui_pid" 2>/dev/null
    rm -rf "$CACHE_DIR" ${tmp:+"$tmp"} ${lc_dir:+"$lc_dir"} ${am_dir:+"$am_dir"} ${fwd_dir:+"$fwd_dir"}' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
cp -a "$TREE/usr/lib/glibc-compat/." "$CACHE_DIR/"
[ -z "$NVTREE" ] || cp -a "$NVTREE/usr/lib/glibc-compat/." "$CACHE_DIR/"
# Without the shipped cache, only one that update-ld-cache wrote can match.
rm -f "$CACHE_DIR/ld.so.cache"
CACHE_BIND=--bind
out=$(sandbox /usr/lib/glibc-compat/libexec/update-ld-cache 2>&1)
rc=$?
CACHE_BIND=--ro-bind
want_list="$SCRIPT_DIR/build/cache.txt"
[ -z "$NVTREE" ] || want_list="$SCRIPT_DIR/build/cache-nvidia.txt"
got=$("$CACHE_DIR/bin/ldconfig.real" -p -C "$CACHE_DIR/ld.so.cache" 2>&1 | grep ' => ')
leftovers=$(cd "$CACHE_DIR" && ls -A | grep -e '^\.ld\.so\.cache\.' -e '~$')
if [ "$rc" -ne 0 ] || [ ! -f "$CACHE_DIR/ld.so.cache" ]; then
    fail "update-ld-cache failed (exit status $rc): $out"
elif case $out in *"rebuilt ld.so.cache"*) false ;; *) true ;; esac; then
    fail "update-ld-cache did not report a rebuilt cache: $out"
elif [ "$got" != "$(cat "$want_list")" ]; then
    fail "update-ld-cache built a cache that differs from ${want_list#"$SCRIPT_DIR/"}"
    printf '%s\n' "$got" > "$SCRIPT_DIR/build/check-cache.txt"
    info "diff: build/check-cache.txt vs ${want_list#"$SCRIPT_DIR/"}"
elif [ -n "$leftovers" ]; then
    fail "update-ld-cache left temporary files: $leftovers"
else
    pass "update-ld-cache rebuilds exactly the cache build.sh verified ($(printf '%s\n' "$got" | wc -l | tr -d ' ') entries; $out)"
fi
# The cache must hold no NVIDIA library without NVIDIA's userspace, and
# NVIDIA's for both ABIs with it.
nv64=$(printf '%s\n' "$got" | grep -c 'libGLX_nvidia\.so\.0 (libc6,x86-64)')
nv32=$(printf '%s\n' "$got" | grep -c 'libGLX_nvidia\.so\.0 (libc6)')
if [ -z "$NVTREE" ]; then
    [ "$nv64$nv32" = 00 ] && pass "without NVIDIA's userspace the cache lists no NVIDIA library" ||
        fail "the cache of glibc-compat alone lists NVIDIA libraries"
elif [ "$nv64" -eq 1 ] && { [ "$nv32" -eq 1 ] || [ ! -d "$NVTREE/usr/lib/i386-linux-gnu" ]; }; then
    pass "with NVIDIA's userspace the cache lists libGLX_nvidia.so.0 (64-bit: $nv64, 32-bit: $nv32)"
else
    fail "with NVIDIA's userspace the cache lists libGLX_nvidia.so.0 $nv64 time(s) (64-bit) and $nv32 (32-bit)"
fi

echo "== musl side: nothing may change =="
MUSL_LD=/lib/ld-musl-x86_64.so.1
for bin in /usr/bin/sh /usr/bin/bash /usr/bin/python3 /usr/bin/apk /usr/bin/clang \
    /usr/bin/flatpak /usr/bin/dbus-daemon /usr/bin/glib-compile-schemas $MUSL_PROGRAMS; do
    [ -x "$bin" ] || continue
    same "libraries of $bin" "$MUSL_LD --list $bin"
done
same "python ctypes.util.find_library" \
    "python3 -c 'import ctypes.util as u; print([u.find_library(n) for n in (\"c\", \"z\", \"ssl\", \"GL\", \"vulkan\", \"X11\", \"gtk-3\", \"glib-2.0\")])'"
same "ldconfig -p" "ldconfig -p; echo rc=\$?"
same "getconf GNU_LIBC_VERSION" "getconf GNU_LIBC_VERSION; echo rc=\$?"
same "clang library search dirs" "clang -print-search-dirs"
same "clang link command" "clang -### -x c /dev/null -o /dev/null 2>&1 | tail -n 1"
if command -v pkg-config >/dev/null 2>&1; then
    same "pkg-config packages" "pkg-config --list-all | sort"
fi
if command -v gsettings >/dev/null 2>&1; then
    same "host gsettings schemas" "gsettings list-schemas | sort"
fi
maps=$(sandbox python3 -c 'import ssl, zlib, ctypes; print(open("/proc/self/maps").read())' 2>&1)
rc=$?
# The musl loader shows up under its real name, e.g. /usr/lib/libc.so.
if [ "$rc" -ne 0 ] || ! printf '%s\n' "$maps" | grep -q -e 'ld-musl' -e '/libc\.so$'; then
    fail "could not inspect a running musl python (rc=$rc)"
elif printf '%s\n' "$maps" | grep -q -e x86_64-linux-gnu -e ld-linux; then
    fail "a running musl python maps glibc files"
else
    pass "a running musl python maps no glibc file"
fi

echo "== glibc side: native without glibc-run =="
search=$(sandbox /usr/lib/ld-linux-x86-64.so.2 --help 2>&1 | grep 'system search path' | sed 's/^[[:space:]]*//' || true)
if [ "$search" = "/usr/lib/x86_64-linux-gnu (system search path)" ]; then
    pass "glibc loader: only /usr/lib/x86_64-linux-gnu is searched"
else
    fail "glibc loader search path: $(echo ${search:-<none>})"
fi

# Every library of a glibc ELF file must resolve: exit status 0, at least one
# resolved entry and no loader error.
resolve() { # <loader> <file as seen inside the sandbox>
    if ! sandbox test -e "$2"; then
        skip "$2 is not present"
        return
    fi
    out=$(sandbox "$1" --list "$2" 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -q '=>' &&
        ! printf '%s\n' "$out" | grep -q -e 'not found' -e 'error while loading' -e 'wrong ELF class' -e 'cannot open'; then
        pass "all libraries found for $2"
    else
        fail "libraries of $2 (rc=$rc)"
        printf '%s\n' "$out" | grep -e 'not found' -e 'error' -e 'wrong' -e 'cannot' | head -n 5 | while IFS= read -r l; do info "$l"; done
    fi
}
for bin in /usr/libexec/webkit2gtk-4.1/WebKitWebProcess /usr/libexec/webkit2gtk-4.1/WebKitNetworkProcess \
    $GLIBC_PROGRAMS; do
    resolve /usr/lib/ld-linux-x86-64.so.2 "$bin"
done
if [ -e "$TREE/usr/lib/ld-linux.so.2" ]; then
    for bin in "$HOME/.local/share/Steam/ubuntu12_32/steam" "$HOME/.local/share/Steam/ubuntu12_32/steamerrorreporter"; do
        resolve /usr/lib/ld-linux.so.2 "$bin"
    done
fi

# Programs shipped in the GNOME runtime, run from the flatpak deployment but
# loaded by the overlaid loader and libraries.
gnome_ref=$(sed -n 2p "$TREE/usr/lib/glibc-compat/buildinfo" | cut -d' ' -f1)
loc=$(flatpak info --show-location "$gnome_ref" 2>/dev/null) || loc=
GN=
[ -z "$loc" ] || [ ! -d "$loc/files/bin" ] || GN="$loc/files"
if [ -z "$GN" ]; then
    fail "cannot locate $gnome_ref; the runtime-based checks below are skipped"
fi
have() { [ -n "$GN" ] && [ -x "$GN/bin/$1" ]; }

if have gio; then
    v=$(sandbox "$GN/bin/gio" version 2>&1) && pass "runtime gio runs natively ($v)" || fail "runtime gio: $v"
else skip "gio"; fi
if have gsettings; then
    n=$(sandbox "$GN/bin/gsettings" list-schemas 2>/dev/null | wc -l | tr -d ' ')
    [ "$n" -gt 0 ] && pass "runtime gsettings sees $n schemas" || fail "runtime gsettings sees no schemas"
    # Without the dconf backend GLib falls back to the 'memory' backend and says so.
    msg=$(sandbox env GSETTINGS_BACKEND=dconf "$GN/bin/gsettings" get org.gnome.desktop.interface gtk-theme 2>&1 >/dev/null)
    case $msg in
        *"'memory' GSettings backend"* | *"memory"*backend*) fail "glibc GSettings has no dconf backend" ;;
        *)
            glibc_theme=$(sandbox "$GN/bin/gsettings" get org.gnome.desktop.interface gtk-theme 2>/dev/null)
            pass "glibc GSettings uses dconf (gtk-theme $glibc_theme)"
            ;;
    esac
else skip "gsettings"; fi
if have fc-list; then
    n=$(sandbox "$GN/bin/fc-list" 2>/dev/null | wc -l | tr -d ' ')
    [ "$n" -gt 0 ] && pass "runtime fontconfig finds $n host fonts" || fail "runtime fontconfig finds no fonts"
else skip "fc-list"; fi
if have python3; then
    # OpenSSL loads the CA directory lazily, so count what its default paths offer.
    n=$(sandbox "$GN/bin/python3" -I -c '
import glob, os, ssl
p = ssl.get_default_verify_paths()
n = len(glob.glob(os.path.join(p.capath or "/nonexistent", "*.[0-9]")))
if p.cafile and os.path.exists(p.cafile):
    n += open(p.cafile).read().count("BEGIN CERTIFICATE")
print(n, p.cafile, p.capath)' 2>&1)
    case ${n%% *} in
        '' | 0 | *[!0-9]*) fail "OpenSSL default CA paths offer no certificates: $n" ;;
        *) pass "OpenSSL default CA paths offer certificates: $n" ;;
    esac
else skip "python3 (OpenSSL, Vulkan, locale checks)"; fi
if have trust; then
    n=$(sandbox "$GN/bin/trust" list --filter=ca-anchors 2>/dev/null | grep -c '^pkcs11:' || true)
    [ "$n" -gt 0 ] && pass "p11-kit trust (GnuTLS, NSS, WebKit) has $n CA anchors" || fail "p11-kit trust has no CA anchors"
else skip "trust"; fi

if have python3; then
    gpus=$(sandbox "$GN/bin/python3" -I "$SCRIPT_DIR/test/vulkan-devices.py" 2>&1)
    printf '%s\n' "$gpus" | while IFS= read -r l; do [ -z "$l" ] || info "$l"; done
    real=$(printf '%s\n' "$gpus" | grep 'vendor 0x' | grep -vc 'type 4)' || true)
    # glibc-compat alone has nothing to drive an NVIDIA GPU with.
    nv_tree=0
    [ -z "$NVTREE" ] || nv_tree=1
    mesa_gpu=0
    for d in /sys/class/drm/card[0-9]*/device/driver; do
        [ -e "$d" ] || continue
        case $(basename "$(readlink -f "$d")") in
            i915 | xe | amdgpu | radeon | nouveau | virtio_gpu | vmwgfx) mesa_gpu=1 ;;
        esac
    done
    if [ "$real" -eq 0 ]; then
        if [ "$nv_tree" -eq 0 ] && [ "$mesa_gpu" -eq 0 ]; then
            skip "Vulkan hardware device: this tree has no NVIDIA driver and no GPU here is driven by Mesa (CPU rendering works)"
        else
            fail "Vulkan finds no hardware device"
        fi
    elif [ "$nv_tree" -eq 1 ] && [ -r /proc/driver/nvidia/version ]; then
        nv_vk=$(printf '%s\n' "$gpus" | grep -c 'vendor 0x10de' || true)
        nv_hw=$(ls -d /proc/driver/nvidia/gpus/* 2>/dev/null | wc -l | tr -d ' ')
        if [ "$nv_vk" -eq 0 ]; then
            fail "Vulkan does not see the NVIDIA GPU"
        elif [ "$nv_hw" -gt 0 ] && [ "$nv_vk" -gt "$nv_hw" ]; then
            fail "Vulkan lists $nv_vk NVIDIA devices for $nv_hw GPU(s) (duplicate ICD manifests)"
        else
            pass "Vulkan works natively ($nv_vk NVIDIA device(s) for $nv_hw GPU(s))"
        fi
    else
        pass "Vulkan works natively ($real hardware device(s))"
    fi

    # Prefer the user's own locale when it was built in, else any non-default one.
    want=
    lang=${LC_ALL:-${LANG:-}}
    lang=${lang%%.*}
    [ -z "$lang" ] || [ ! -d "$TREE/usr/lib/locale/$lang.utf8" ] || want=$lang.utf8
    [ -n "$want" ] || want=$(cd "$TREE/usr/lib/locale" && ls -d [a-z]*_[A-Z]*.utf8 2>/dev/null | grep -v '^en_US' | head -n 1)
    want=${want:-C.utf8}
    want=${want%.utf8}.UTF-8
    got=$(sandbox "$GN/bin/python3" -I -c "import locale; print(locale.setlocale(locale.LC_ALL, '$want'))" 2>&1)
    [ "$got" = "$want" ] && pass "glibc locale $want is available" || fail "glibc locale $want: $got"
fi

echo "== libcrypt.so.1 (glibc's old libcrypt API) =="
# Programs linked against glibc's own libcrypt.so.1 (VMware, the APR of
# DaVinci Resolve, ...) call it through the symbol version GLIBC_2.2.5
# (GLIBC_2.0 on i386). test/libcrypt-check.c does the same with every
# function of that API and compares the results with known answers.
lc_dir=$(mktemp -d) && [ -n "$lc_dir" ] || {
    echo "cannot create a temporary directory" >&2
    exit 2
}
# the cache that update-ld-cache rebuilt above
lc_cache=$("$CACHE_DIR/bin/ldconfig.real" -p -C "$CACHE_DIR/ld.so.cache" 2>&1 | grep ' => ')
for abi in x86_64 i386; do
    case $abi in
        x86_64) target=x86_64-linux-gnu dir=/usr/lib/x86_64-linux-gnu cls=libc6,x86-64 ;;
        *) target=i686-linux-gnu dir=/usr/lib/i386-linux-gnu cls=libc6 ;;
    esac
    if [ ! -e "$TREE$dir/libc.so.6" ]; then
        skip "$abi libcrypt.so.1: the tree has no $abi glibc"
        continue
    fi
    entry=$(printf '%s\n' "$lc_cache" | grep -F "libcrypt.so.1 ($cls) =>" | sed 's/.* => //')
    if [ "$entry" = "$dir/libcrypt.so.1" ]; then
        pass "$abi: ld.so.cache maps libcrypt.so.1 to $entry"
    else
        fail "$abi: ld.so.cache maps libcrypt.so.1 to '$(echo ${entry:-nothing})'"
    fi
    prog="$lc_dir/libcrypt-check-$abi"
    if ! clang --target="$target" -O2 -fPIE -pie -nostdlib -nostdinc -ffreestanding -fno-stack-protector \
        -fuse-ld=lld -Wl,-e,libcrypt_check -Wl,-z,noexecstack -o "$prog" "$SCRIPT_DIR/test/libcrypt-check.c" \
        "$TREE$dir/libc.so.6" "$TREE$dir/libcrypt.so.1" 2>/dev/null; then
        skip "clang cannot build test/libcrypt-check.c for $abi"
        continue
    fi
    out=$(SANDBOX_TIMEOUT=20 && sandbox "$prog" 2>&1)
    rc=$?
    n=$(printf '%s\n' "$out" | grep -c '^ok ' || true)
    if [ "$rc" -eq 0 ] && [ "$n" -gt 0 ] && ! printf '%s\n' "$out" | grep -q -v '^ok '; then
        pass "$abi: crypt, crypt_r, fcrypt, setkey(_r) and encrypt(_r) of the old API give the known answers ($n checks)"
    else
        fail "$abi: the old libcrypt API (exit status $rc):"
        printf '%s\n' "$out" | grep -v '^ok ' | while IFS= read -r l; do info "$l"; done
    fi
done
rm -rf "$lc_dir"

echo "== libfuse.so.2 (FUSE 2, for classic AppImages) =="
# The runtime of classic AppImages dlopen()s libfuse.so.2 and mounts through
# it. The library runs the setuid helper /usr/bin/fusermount, which Chimera's
# fuse package links to FUSE 3's fusermount3.
entry=$(printf '%s\n' "$lc_cache" | grep -F "libfuse.so.2 (libc6,x86-64) =>" | sed 's/.* => //')
if [ "$entry" = /usr/lib/x86_64-linux-gnu/libfuse.so.2 ]; then
    pass "ld.so.cache maps libfuse.so.2 to $entry"
else
    fail "ld.so.cache maps libfuse.so.2 to '$(echo ${entry:-nothing})'"
fi
if have python3; then
    out=$(sandbox "$GN/bin/python3" -I -c 'import ctypes; print(ctypes.CDLL("libfuse.so.2").fuse_version())' 2>&1)
    [ "$out" = 29 ] && pass "libfuse.so.2 loads in a glibc program and is FUSE 2.9" ||
        fail "libfuse.so.2 in a glibc program: $out"
else
    skip "python3 (libfuse.so.2 loading check)"
fi
lf="$TREE/usr/lib/x86_64-linux-gnu/libfuse.so.2"
# the paths among its strings that name the helper (BSD grep cannot search
# binaries, so strings lists them)
helpers=$(strings -a "$lf" 2>/dev/null | grep '^/.*fusermount' | tr '\n' ' ')
if [ "$helpers" = "/usr/bin/fusermount " ]; then
    pass "libfuse.so.2 names /usr/bin/fusermount as its mount helper"
else
    fail "libfuse.so.2 names its mount helper as '$helpers', not /usr/bin/fusermount"
fi
fm=$(readlink -f /usr/bin/fusermount 2>/dev/null)
if [ -n "$fm" ] && [ -u "$fm" ] && [ -x "$fm" ]; then
    pass "/usr/bin/fusermount is the setuid $fm"
else
    skip "/usr/bin/fusermount is missing or not setuid: classic AppImages need Chimera's fuse package"
fi
if [ -n "$APPIMAGE" ]; then
    if [ ! -f "$APPIMAGE" ]; then
        fail "--appimage: $APPIMAGE does not exist"
    elif ! have python3; then
        skip "python3 (AppImage mount)"
    else
        am_dir=$(mktemp -d) && [ -n "$am_dir" ] || {
            echo "cannot create a temporary directory" >&2
            exit 2
        }
        ln -s "$(readlink -f "$lf")" "$am_dir/libfuse.so.2"
        out=$(timeout -s KILL 90 "$GN/bin/python3" -I "$SCRIPT_DIR/test/appimage-mount.py" "$APPIMAGE" "$am_dir" 2>&1)
        case $out in
            "mounted and unmounted: "*) pass "$(basename "$APPIMAGE") mounts with the tree's libfuse.so.2 and unmounts (${out#*: })" ;;
            *)
                fail "$(basename "$APPIMAGE") with the tree's libfuse.so.2:"
                printf '%s\n' "$out" | while IFS= read -r l; do info "$l"; done
                ;;
        esac
        rm -rf "$am_dir"
    fi
fi

echo "== private tools for Steam (/usr/lib/glibc-compat/bin) =="
T=/usr/lib/glibc-compat/bin
out=$(printf 'a1b2\n' | sandbox "$T/grep" -oP '\d+' 2>&1 | tr '\n' ' ')
[ "$out" = "1 2 " ] && pass "GNU grep -P" || fail "GNU grep -P: $out"
out=$(sandbox "$T/getopt" -o '' --long foo: -- --foo bar 2>&1)
[ "$out" = " --foo 'bar' --" ] && pass "GNU getopt --long" || fail "GNU getopt --long: $out"
out=$(sandbox "$T/tar" --version 2>&1 | head -n 1)
case $out in *"GNU tar"*) pass "GNU tar ($out)" ;; *) fail "GNU tar: $out" ;; esac
out=$(sandbox "$T/realpath" --no-symlinks /usr/lib/../lib 2>&1)
[ "$out" = /usr/lib ] && pass "GNU realpath --no-symlinks" || fail "GNU realpath: $out"
out=$(sandbox "$T/ldconfig" -p 2>&1 | head -n 1)
case $out in *"libs found in cache"*) pass "glibc ldconfig for pressure-vessel ($out)" ;; *) fail "glibc ldconfig: $out" ;; esac

echo "== glibc → musl handoff (/etc/ld.so.preload) =="
P=libglibc-compat-preload.so
out=$(sandbox /usr/lib/glibc-compat/libexec/env --version 2>&1 | head -n 1)
case $out in
    *"GNU coreutils"*) pass "glibc env that stands in for the musl one ($out)" ;;
    *) fail "glibc env that stands in for the musl one: $out" ;;
esac
out=$(sandbox /usr/lib/ld-linux-x86-64.so.2 --list /usr/lib/glibc-compat/libexec/bash 2>&1)
case $out in
    *"cannot be preloaded"*) fail "64-bit: $(printf '%s\n' "$out" | grep -m1 'cannot be preloaded')" ;;
    *"$P => /usr/lib/x86_64-linux-gnu/$P"*) pass "64-bit glibc programs load $P" ;;
    *) fail "64-bit glibc programs do not load $P" ;;
esac
if [ -e "$TREE/usr/lib/ld-linux.so.2" ]; then
    out=$(sandbox /usr/lib/ld-linux.so.2 --list /usr/lib/i386-linux-gnu/libz.so.1 2>&1)
    case $out in
        *"cannot be preloaded"*) fail "32-bit: $(printf '%s\n' "$out" | grep -m1 'cannot be preloaded')" ;;
        *"$P => /usr/lib/i386-linux-gnu/$P"*) pass "32-bit glibc programs load the 32-bit $P" ;;
        *) fail "32-bit glibc programs do not load $P" ;;
    esac
fi
if have python3; then
    # Steam's game launch in small: a glibc program with glibc libraries in
    # LD_PRELOAD (one 64-bit, one 32-bit, like the overlay) runs a "#!/bin/sh"
    # script, which runs a musl program and then a glibc one.
    PRE=/usr/lib/x86_64-linux-gnu/libsqlite3.so.0
    [ ! -e "$TREE/usr/lib/i386-linux-gnu/libz.so.1" ] || PRE="$PRE:/usr/lib/i386-linux-gnu/libz.so.1"
    tmp=$(mktemp -d) && [ -n "$tmp" ] || {
        echo "cannot create a temporary directory" >&2
        exit 2
    }
    cat > "$tmp/launch.sh" <<EOF
#!/bin/sh
printf 'script sees LD_PRELOAD=%s\n' "\${LD_PRELOAD-}"
/usr/bin/true && echo 'musl child runs'
exec "$GN/bin/python3" -I -c 'print("glibc grandchild " + ("has the preload" if "libsqlite3" in open("/proc/self/maps").read() else "lost the preload"))'
EOF
    chmod 755 "$tmp/launch.sh"
    launch() {
        sandbox env LD_PRELOAD="$PRE" "$GN/bin/python3" -I -c "import os; os.execv('$tmp/launch.sh', ['launch.sh'])" 2>/dev/null
    }
    want="script sees LD_PRELOAD=$PRE
musl child runs
glibc grandchild has the preload"
    out=$(launch)
    if [ "$out" = "$want" ]; then
        pass "a \"#!/bin/sh\" script started by glibc with glibc LD_PRELOAD keeps it and runs musl and glibc children"
    else
        fail "script launch with glibc LD_PRELOAD:"
        printf '%s\n' "$out" | while IFS= read -r l; do info "$l"; done
    fi
    ctl=$(SANDBOX_NO_PRELOAD=1 launch)
    case $ctl in
        *"musl child runs"*) info "(control: the musl /bin/sh survives this LD_PRELOAD even without the library)" ;;
        *) info "control: without the library the same launch dies in the musl /bin/sh" ;;
    esac

    out=$(sandbox env LD_PRELOAD="$PRE" "$GN/bin/python3" -I -c '
import os, subprocess
w = lambda pid: os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
print(subprocess.run(["/usr/bin/true"]).returncode,
      w(os.posix_spawn("/usr/bin/true", ["true"], os.environ)),
      w(os.posix_spawnp("true", ["true"], os.environ)))' 2>/dev/null)
    [ "$out" = "0 0 0" ] && pass "musl programs started by glibc with glibc LD_PRELOAD run (exec, posix_spawn, posix_spawnp)" ||
        fail "musl children with glibc LD_PRELOAD (exec, posix_spawn, posix_spawnp): ${out:-<nothing>}"

    # A glibc program with no LD_PRELOAD runs env, which sets a glibc one
    # for a musl program: glibc-compat's GNU env stands in, as the musl env
    # would hand the glibc library to the musl program, which dies of it.
    out=$(sandbox env -u LD_PRELOAD "$GN/bin/python3" -I -c '
import os, subprocess
argv = ["env", "LD_PRELOAD=/usr/lib/x86_64-linux-gnu/libsqlite3.so.0", "/usr/bin/true"]
env = {k: v for k, v in os.environ.items() if k != "LD_PRELOAD"}
w = lambda pid: os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
print(subprocess.run(["/usr/bin/env"] + argv[1:], env=env).returncode,
      w(os.posix_spawn("/usr/bin/env", argv, env)),
      w(os.posix_spawnp("env", argv, env)))' 2>/dev/null)
    [ "$out" = "0 0 0" ] && pass "env that sets a glibc LD_PRELOAD for a musl program, started by glibc without one, runs it (exec, posix_spawn, posix_spawnp)" ||
        fail "env that sets a glibc LD_PRELOAD, started by glibc without one: ${out:-<nothing>}"

    # The glibc shell must not run what the kernel would refuse: a
    # non-executable "#!/bin/sh" file early in PATH is skipped, as by glibc.
    # "#!/usr/bin/env bash" scripts keep LD_PRELOAD like "#!/bin/sh" ones.
    mkdir "$tmp/a" "$tmp/b"
    printf '#!/bin/sh\necho wrong-tool\n' > "$tmp/a/tool"
    printf '#!/bin/sh\necho right-tool\n' > "$tmp/b/tool"
    chmod 644 "$tmp/a/tool"
    chmod 755 "$tmp/b/tool"
    printf '#!/usr/bin/env bash\necho "env-bash sees LD_PRELOAD=${LD_PRELOAD-}"\n' > "$tmp/envbash"
    chmod 755 "$tmp/envbash"
    out=$(sandbox env LD_PRELOAD="$PRE" PATH="$tmp/a:$tmp/b:/usr/bin" "$GN/bin/python3" -I -c '
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
def run(name, *args):
    sys.stdout.flush()
    pid = os.fork()
    if pid == 0:
        argv = (ctypes.c_char_p * (len(args) + 2))(name.encode(), *[a.encode() for a in args], None)
        libc.execvp(name.encode(), argv)
        os._exit(100 + ctypes.get_errno())
    os.waitpid(pid, 0)
run("tool")
run(sys.argv[1])' "$tmp/envbash" 2>/dev/null)
    want="right-tool
env-bash sees LD_PRELOAD=$PRE"
    [ "$out" = "$want" ] && pass "execvp skips non-executable scripts; \"#!/usr/bin/env bash\" keeps LD_PRELOAD" || {
        fail "execvp with non-executable / env scripts:"
        printf '%s\n' "$out" | while IFS= read -r l; do info "$l"; done
    }

    out=$(sandbox "$GN/bin/python3" -I -c '
import ctypes, os
libc = ctypes.CDLL(None)
libc.popen.restype = ctypes.c_void_p
libc.popen.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
libc.fgets.restype = ctypes.c_char_p
libc.fgets.argtypes = [ctypes.c_char_p, ctypes.c_int, ctypes.c_void_p]
libc.pclose.argtypes = [ctypes.c_void_p]
libc.fclose.argtypes = [ctypes.c_void_p]
f = libc.popen(b"echo popen-ok; exit 4", b"r")
buf = ctypes.create_string_buffer(64)
line = libc.fgets(buf, 64, f) or b""
print(os.system("exit 3") >> 8, line.decode().strip(), libc.pclose(f) >> 8, end=" ")
# glibc also waits for the command when a popen() stream is closed with fclose()
marker = "'"$tmp"'/fclose-marker"
f = libc.popen(("sleep 1; touch " + marker).encode(), b"w")
libc.fclose(f)
print(os.path.exists(marker))' 2>&1)
    [ "$out" = "3 popen-ok 4 True" ] && pass "system(), popen()/pclose() and fclose() on a popen() stream work" ||
        fail "system()/popen(): $out"

    # Steam starts every game with "/bin/sh -c COMMAND" from a glibc program:
    # glibc-compat's shell has to take over, so the glibc libraries reach the
    # glibc programs the command starts (exec and posix_spawn).
    printf '%s\n' "/usr/bin/true && echo 'musl child runs'; exec \"$GN/bin/python3\" -I -c 'print(\"glibc grandchild \" + (\"has the preload\" if \"libsqlite3\" in open(\"/proc/self/maps\").read() else \"lost the preload\"))'" > "$tmp/command"
    want="musl child runs
glibc grandchild has the preload"
    out=$(sandbox env LD_PRELOAD="$PRE" /usr/lib/glibc-compat/libexec/bash -c "exec /bin/sh -c \"\$(cat '$tmp/command')\"" 2>/dev/null)
    out2=$(sandbox env LD_PRELOAD="$PRE" "$GN/bin/python3" -I -c "
import os
pid = os.posix_spawn('/bin/sh', ['sh', '-c', open('$tmp/command').read()], os.environ)
os.waitpid(pid, 0)" 2>/dev/null)
    if [ "$out" = "$want" ] && [ "$out2" = "$want" ]; then
        pass "\"/bin/sh -c\" started by glibc with glibc LD_PRELOAD hands it on to glibc programs (exec, posix_spawn)"
    else
        fail "\"/bin/sh -c\" with glibc LD_PRELOAD (exec, then posix_spawn):"
        printf '%s\n' "$out" "--" "$out2" | while IFS= read -r l; do info "$l"; done
    fi

    # LD_PRELOAD entries of every kind, handed by a glibc program
    # (glibc-compat's bash, itself without LD_PRELOAD) to the program it
    # starts. An entry that names the other C library's file by its path
    # would kill that program (exit status 127); it has to be left out, and
    # everything else has to arrive unchanged.
    GB=/usr/lib/glibc-compat/libexec/bash
    GLZ=/usr/lib/x86_64-linux-gnu/libz.so.1
    MLZ=/usr/lib/libz.so.1
    handoff() { # <LD_PRELOAD> <program> [arguments...]: its output, then "exit=N"
        hpre=$1
        shift
        sandbox env -u LD_PRELOAD "$GB" \
            -c 'LD_PRELOAD="$1" "${@:2}"; echo "exit=$?"' bash "$hpre" "$@" 2>&1
    }
    musl_sees() { # <LD_PRELOAD>: the LD_PRELOAD a musl program gets, then "exit=N"
        hout=$(handoff "$1" /usr/bin/env)
        printf '%s\n' "$hout" | grep -q '^LD_PRELOAD=' || echo 'LD_PRELOAD=<unset>'
        printf '%s\n' "$hout" | grep -E '^(LD_PRELOAD|exit)='
    }
    glibc_sees() { # <LD_PRELOAD>: the LD_PRELOAD a glibc program gets, then "exit=N"
        handoff "$1" "$GB" -c 'printf "LD_PRELOAD=%s\n" "${LD_PRELOAD-<unset>}"' |
            grep -E '^(LD_PRELOAD|exit)='
    }
    expect() { # <description> <wanted output> <actual output>
        if [ "$3" = "$2" ]; then
            pass "$1"
        else
            fail "$1:"
            printf '%s\n' "$3" | while IFS= read -r l; do info "$l"; done
        fi
    }
    printf '#!/bin/sh\necho "script sees LD_PRELOAD=${LD_PRELOAD-}"\n' > "$tmp/kinds.sh"
    chmod 755 "$tmp/kinds.sh"
    if [ -e "$MLZ" ]; then
        expect "glibc + musl library to a \"#!/bin/sh\" script: glibc-compat's shell runs it without the musl one" \
            "script sees LD_PRELOAD=$GLZ
exit=0" "$(handoff "$GLZ:$MLZ" "$tmp/kinds.sh")"
        expect "glibc + musl library to a \"#!/bin/sh\" script through posix_spawn" \
            "script sees LD_PRELOAD=$GLZ" "$(sandbox env -u LD_PRELOAD "$GN/bin/python3" -I -c "
import os
env = dict(os.environ, LD_PRELOAD='$GLZ:$MLZ')
pid = os.posix_spawn('$tmp/kinds.sh', ['kinds.sh'], env)
os.waitpid(pid, 0)" 2>&1)"
        expect "musl library to a glibc program: left out" \
            "LD_PRELOAD=<unset>
exit=0" "$(glibc_sees "$MLZ")"
        out=$(sandbox env -u LD_PRELOAD "$GN/bin/python3" -I -c '
import ctypes, os
os.environ["LD_PRELOAD"] = "'"$MLZ"'"
libc = ctypes.CDLL(None)
libc.popen.restype = ctypes.c_void_p
libc.popen.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
libc.fgets.restype = ctypes.c_char_p
libc.fgets.argtypes = [ctypes.c_char_p, ctypes.c_int, ctypes.c_void_p]
libc.pclose.argtypes = [ctypes.c_void_p]
f = libc.popen(b"echo popen-ok", b"r")
buf = ctypes.create_string_buffer(64)
line = libc.fgets(buf, 64, f) or b""
print(os.system("exit 3") >> 8, line.decode().strip(), libc.pclose(f) >> 8)' 2>&1)
        expect "musl library in the environment of system() and popen(): left out for their shell" "3 popen-ok 0" "$out"
        # A musl file in a directory literally named $LIB: glibc expands
        # $LIB (and only warns when nothing is there), musl opens the
        # literal path. Both get the entry as it is.
        mkdir -p "$tmp/lit/\$LIB"
        cp "$MLZ" "$tmp/lit/\$LIB/libz.so.1"
        expect "\$LIB path to a glibc program: passed on as it is" \
            "LD_PRELOAD=$tmp/lit/\$LIB/libz.so.1
exit=0" "$(glibc_sees "$tmp/lit/\$LIB/libz.so.1")"
        out=$(handoff "$tmp/lit/\$LIB/libz.so.1" /bin/sh -c 'grep -c "lit/\$LIB/libz" /proc/self/maps')
        case $out in
            [1-9]*"exit=0") pass "\$LIB path to a musl program: passed on (musl maps the literal file)" ;;
            *) fail "\$LIB path to a musl program: $(echo $out)" ;;
        esac
        # Only the wrong ELF class left out, no glibc library: the system
        # shell stays (and keeps the musl library).
        if [ -e "$TREE/usr/lib/i386-linux-gnu/$P" ]; then
            cp "$TREE/usr/lib/i386-linux-gnu/$P" "$tmp/other-class.so"
            out=$(handoff "$MLZ:$tmp/other-class.so" /bin/sh -c \
                'echo "${BASH_VERSION:-no-bash} $LD_PRELOAD"; grep -q /usr/lib/libz.so.1 /proc/$$/maps && echo mapped')
            expect "musl library + library of the other ELF class to the system shell: no glibc shell" \
                "no-bash $MLZ
mapped
exit=0" "$out"
        fi
    else
        skip "musl $MLZ is missing (musl-library handoff checks)"
    fi
    # glibc-compat's sh in place of /bin/sh runs as POSIX sh whatever name
    # it is given (bash goes by its name otherwise).
    out=$(sandbox env -u LD_PRELOAD "$GB" -c \
        'export LD_PRELOAD="$1"; exec -a launcher /bin/sh -c "echo \"\$0 \$SHELLOPTS\""' bash "$GLZ" 2>&1)
    out2=$(sandbox env -u LD_PRELOAD "$GN/bin/python3" -I -c "
import os
env = dict(os.environ, LD_PRELOAD='$GLZ')
pid = os.posix_spawn('/bin/sh', ['launcher', '-c', 'echo \"\$0 \$SHELLOPTS\"'], env)
os.waitpid(pid, 0)" 2>&1)
    case "$out|$out2" in
        "launcher "*posix*"|launcher "*posix*) pass "glibc-compat's sh in place of /bin/sh runs in POSIX mode under any name (exec, posix_spawn)" ;;
        *) fail "glibc-compat's sh under another name: $out | $out2" ;;
    esac
    ind=$(cd "$TREE/usr/lib/x86_64-linux-gnu" && ls libabsl_log_severity.so.* 2>/dev/null | head -n 1)
    if [ -n "$ind" ]; then
        # a copy outside the glibc directories: told apart by its ELF alone
        cp "$TREE/usr/lib/x86_64-linux-gnu/$ind" "$tmp/$ind"
        expect "glibc library that needs glibc only through libstdc++, to a musl program: left out" \
            "LD_PRELOAD=<unset>
exit=0" "$(musl_sees "$tmp/$ind")"
    else
        skip "no library that reaches glibc only indirectly (libabsl_log_severity) in this tree"
    fi
    expect "bare library name to a musl program: passed on" "LD_PRELOAD=libz.so.1
exit=0" "$(musl_sees libz.so.1)"
    expect "bare library name to a glibc program: passed on" "LD_PRELOAD=libz.so.1
exit=0" "$(glibc_sees libz.so.1)"
    expect "missing library to a musl program: passed on" "LD_PRELOAD=$tmp/missing.so
exit=0" "$(musl_sees "$tmp/missing.so")"
    expect "missing library to a glibc program: passed on (glibc only warns)" "LD_PRELOAD=$tmp/missing.so
exit=0" "$(glibc_sees "$tmp/missing.so")"
    if [ -e "$TREE/usr/lib/i386-linux-gnu/libz.so.1" ]; then
        expect "32-bit glibc library to a 64-bit musl program: left out" "LD_PRELOAD=<unset>
exit=0" "$(musl_sees /usr/lib/i386-linux-gnu/libz.so.1)"
    fi
    # An LD_PRELOAD too long to check is passed on as it is, but execvp
    # still runs a file without "#!" with /bin/sh.
    printf 'echo no-hashbang-ran\n' > "$tmp/no-hashbang"
    chmod 755 "$tmp/no-hashbang"
    out=$(sandbox env -u LD_PRELOAD "$GN/bin/python3" -I -c '
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
sys.stdout.flush()
pid = os.fork()
if pid == 0:
    os.environ["LD_PRELOAD"] = ":".join(["libz.so.1"] * 1000)
    env = [(k + "=" + v).encode() for k, v in os.environ.items()]
    envp = (ctypes.c_char_p * (len(env) + 1))(*env, None)
    argv = (ctypes.c_char_p * 2)(b"no-hashbang", None)
    libc.execvpe(sys.argv[1].encode(), argv, envp)
    os._exit(100 + ctypes.get_errno())
print("status", os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))' "$tmp/no-hashbang" 2>/dev/null)
    expect "execvp with an LD_PRELOAD too long to check still runs a file without \"#!\" with /bin/sh" \
        "no-hashbang-ran
status 0" "$out"
    rm -rf "$tmp"
else skip "python3 (handoff checks)"; fi

# A hook library early in LD_PRELOAD that exports dlsym and calls glibc's
# from inside itself (MangoHud's OpenGL shim does) must not lead the handoff
# library to its own wrappers, which would then call themselves without end
# in exec, posix_spawn, system(), popen() and fclose(). A hang is the
# failure, so every run is killed after 20 seconds.
fwd_dir=$(mktemp -d) && [ -n "$fwd_dir" ] || {
    echo "cannot create a temporary directory" >&2
    exit 2
}
fwd="$fwd_dir/libdlsym-forwarder.so"
if clang --target=x86_64-linux-gnu -O2 -fPIC -shared -nostdlib -nostdinc -ffreestanding \
    -fuse-ld=lld -o "$fwd" "$SCRIPT_DIR/test/dlsym-forwarder.c" \
    "$TREE/usr/lib/x86_64-linux-gnu/libc.so.6" 2>/dev/null; then
    # a musl child, then GNU realpath, which closes stdout with fclose()
    out=$(SANDBOX_TIMEOUT=20 && sandbox env LD_PRELOAD="$fwd" /usr/lib/glibc-compat/libexec/bash \
        -c '/usr/bin/true && /usr/lib/glibc-compat/bin/realpath /usr' 2>&1; echo "status=$?")
    if [ "$out" = "/usr
status=0" ]; then
        pass "LD_PRELOAD library with its own dlsym: glibc bash execs, realpath closes stdout"
    else
        fail "LD_PRELOAD library with its own dlsym (exec, fclose): $(echo $out)"
    fi
    if have python3; then
        out=$(SANDBOX_TIMEOUT=20 && sandbox env LD_PRELOAD="$fwd" "$GN/bin/python3" -I -c '
import os
w = lambda pid: os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
print(os.system("exit 3") >> 8, w(os.posix_spawn("/usr/bin/true", ["true"], os.environ)),
      os.popen("echo popen-ok").read().strip())' 2>&1; echo "status=$?")
        if [ "$out" = "3 0 popen-ok
status=0" ]; then
            pass "LD_PRELOAD library with its own dlsym: system(), posix_spawn() and popen() work"
        else
            fail "LD_PRELOAD library with its own dlsym (system, posix_spawn, popen): $(echo $out)"
        fi
    fi

    # Steam's overlay is such a library as well (it exports dlsym and
    # dlopen), and like the forwarder it needs dlvsym, so it kills any musl
    # program it is preloaded into. Launchers such as mangohud and gamemoderun
    # hand LD_PRELOAD on through env ("exec env LD_PRELOAD=$LD_PRELOAD:...
    # PROGRAM"); started from glibc-compat's shell, env must be glibc's as
    # well, or the musl env gives the library to a musl PROGRAM (here the
    # musl bash of a "#!/bin/bash" script). The glibc program at the end of
    # the chain keeps it.
    printf '#!/bin/sh\nexec env MARK=1 LD_PRELOAD="${LD_PRELOAD:+$LD_PRELOAD:}libz.so.1" "$@"\n' \
        > "$fwd_dir/launcher"
    printf '#!/bin/bash\nexec "$@"\n' > "$fwd_dir/module"
    chmod 755 "$fwd_dir/launcher" "$fwd_dir/module"
    cat > "$fwd_dir/command" <<EOF
"$fwd_dir/launcher" "$fwd_dir/module" /usr/bin/true && echo 'musl program after env: runs'
"$fwd_dir/launcher" "$fwd_dir/module" /usr/lib/glibc-compat/libexec/bash -c 'case \$LD_PRELOAD in *libdlsym-forwarder.so*) echo "glibc program after env: has the library" ;; *) echo "glibc program after env: lost the library" ;; esac'
EOF
    out=$(SANDBOX_TIMEOUT=20 && sandbox env LD_PRELOAD="$fwd" /usr/lib/glibc-compat/libexec/bash \
        -c 'exec /bin/sh -c "$(cat "$1")"' bash "$fwd_dir/command" 2>&1)
    if [ "$out" = "musl program after env: runs
glibc program after env: has the library" ]; then
        pass "\"exec env LD_PRELOAD=\$LD_PRELOAD:... PROGRAM\" (mangohud, gamemoderun) with Steam's overlay: musl programs run, glibc ones keep it"
    else
        fail "env handing on LD_PRELOAD with a glibc-only library:"
        printf '%s\n' "$out" | while IFS= read -r l; do info "$l"; done
    fi
    if have python3; then
        out=$(SANDBOX_TIMEOUT=20 && sandbox env -u LD_PRELOAD "$GN/bin/python3" -I -c '
import os, sys
env = dict(os.environ, LD_PRELOAD=sys.argv[1])
args = ["env", "LD_PRELOAD=" + sys.argv[1], sys.argv[2], "/usr/bin/true"]
w = lambda pid: os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
print(w(os.posix_spawn("/usr/bin/env", args, env)), w(os.posix_spawnp("env", args, env)))' \
            "$fwd" "$fwd_dir/module" 2>&1)
        [ "$out" = "0 0" ] && pass "env handing on a glibc-only library, started with posix_spawn and posix_spawnp" ||
            fail "env with a glibc-only library through posix_spawn, posix_spawnp: $(echo $out)"
    fi
    # GNU env stands in only where both implementations behave alike, so
    # that env has the same effect and exit status whatever LD_PRELOAD holds;
    # -v tells which one ran (the system env writes "#env ..."). It stands in
    # however the path names the system env (/usr/sbin/env, /sbin/env, a link
    # named env), and whenever an assignment, one in the string of -S or
    # after a "-" that ends the options included, sets LD_PRELOAD for a
    # program. It does not for -i, "-" or -u LD_PRELOAD (nothing to hand on),
    # for a lookup without PATH (-u PATH, none in env's environment: musl's
    # lookup differs), options or values that only one of the two takes (-P,
    # -a, =x), -S without LD_PRELOAD, or printing the environment (GNU env
    # quotes values with special characters).
    ln -s /usr/bin/env "$fwd_dir/env"
    cat > "$fwd_dir/which-env" <<'EOF'
F=$1
w() { # <label> <command...>: "<label> GNU|system <exit status>"
    l=$1
    shift
    o=$(LD_PRELOAD="$F" "$@" 2>&1 < /dev/null)
    s=$?
    case ${o%%$'\n'*} in
        "#env"* | *"unrecognized option"* | *"setenv =x"*) who=system ;;
        "") who=none ;;
        *) who=GNU ;;
    esac
    echo "$l $who $s"
}
w plain /usr/bin/env -v /usr/bin/true
w usr-sbin /usr/sbin/env -v /usr/bin/true
w sbin /sbin/env -v /usr/bin/true
w link "$2" -v /usr/bin/true
w chdir /usr/bin/env -v -C / /usr/bin/true
w clear-set /usr/bin/env -v -i LD_PRELOAD="$F" /usr/bin/true
w split-set /usr/bin/env -v -S "LD_PRELOAD=$F /usr/bin/true"
w clear /usr/bin/env -v -i /usr/bin/true
w unset /usr/bin/env -v -u LD_PRELOAD /usr/bin/true
w no-path /usr/bin/env -v -u PATH true
w split /usr/bin/env -v -S /usr/bin/true
w altpath /usr/bin/env -v -P /usr/bin true
w argv0 /usr/bin/env -v -a x /usr/bin/true
w no-name /usr/bin/env -v =x /usr/bin/true
(unset PATH; w no-path-caller /usr/bin/env -v true)
w dash-after-dashdash /usr/bin/env -v -- - /usr/bin/true
w assign-after-dash /usr/bin/env -v - -a=1 LD_PRELOAD="$F" /usr/bin/true
LD_PRELOAD="$F" MARK='a$b' /usr/bin/env | grep '^MARK='
LD_PRELOAD="$F" /usr/bin/env -i -S "MARK='a b'"
EOF
    out=$(SANDBOX_TIMEOUT=20 && sandbox env -u LD_PRELOAD /usr/lib/glibc-compat/libexec/bash \
        "$fwd_dir/which-env" "$fwd" "$fwd_dir/env" 2>&1)
    if [ "$out" = 'plain GNU 0
usr-sbin GNU 0
sbin GNU 0
link GNU 0
chdir GNU 0
clear-set GNU 0
split-set GNU 0
clear system 0
unset system 0
no-path system 0
split system 0
altpath system 0
argv0 system 1
no-name system 1
no-path-caller system 0
dash-after-dashdash system 0
assign-after-dash GNU 0
MARK=a$b
MARK=a b' ]; then
        pass "GNU env stands in for env under every name, only where both env implementations agree, and the programs run"
    else
        fail "which env ran and its exit status (see the expected table in the test), then printing:"
        printf '%s\n' "$out" | while IFS= read -r l; do info "$l"; done
    fi
else
    skip "clang cannot build test/dlsym-forwarder.c (LD_PRELOAD library with its own dlsym)"
fi
rm -rf "$fwd_dir"

if [ "$WITH_APPS" -eq 1 ]; then
    if [ -z "$GUI_PROGRAM" ]; then
        skip "GUI smoke test: test/local.conf sets no GUI_PROGRAM"
    elif [ ! -x "$GUI_PROGRAM" ]; then
        skip "GUI smoke test: $GUI_PROGRAM is not installed"
    else
        echo "== GUI smoke test: $GUI_PROGRAM for 30 s =="
        log="$SCRIPT_DIR/build/gui-smoke.log"
        # Its own process group, so the program and its helper processes
        # (WebKit's, for one) all end with the test (they would outlive bwrap
        # otherwise).
        set -m
        sandbox "$GUI_PROGRAM" > "$log" 2>&1 &
        gui_pid=$!
        set +m
        sleep 30
        kill -TERM -- "-$gui_pid" 2>/dev/null
        sleep 2
        kill -KILL -- "-$gui_pid" 2>/dev/null
        gui_pid=
        if [ -n "$GUI_BUSY" ] && grep -qF -- "$GUI_BUSY" "$log"; then
            skip "GUI smoke test: a running instance took over (quit it to run this test)"
        else
            if [ -z "$GUI_READY" ]; then
                skip "GUI smoke test: test/local.conf sets no GUI_READY to recognise a painted window"
            elif grep -qF -- "$GUI_READY" "$log"; then
                pass "$GUI_PROGRAM painted its window"
            else
                fail "$GUI_PROGRAM did not paint (see build/gui-smoke.log)"
            fi
            n=$(grep -c 'zero trusted certificates' "$log" || true)
            [ "$n" -eq 0 ] && pass "WebKit TLS trust store loaded" || fail "WebKit reports an empty TLS trust store ($n times)"
        fi
    fi
fi

echo
if [ "$failures" -eq 0 ]; then
    echo "All checks passed."
else
    echo "$failures check(s) failed."
fi
exit "$failures"
