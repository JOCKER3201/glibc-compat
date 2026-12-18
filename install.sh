#!/bin/sh
# install.sh — install (or remove) the tree assembled by ./build.sh.
#
# The installer only ever ADDS paths: it refuses to run when any destination
# already exists, so it cannot replace a file that belongs to the host system.
# Every path is recorded in a manifest BEFORE it is created, so even an
# interrupted installation can be removed with --uninstall. NVIDIA's userspace
# is set up afterwards by update-nvidia, which records its own paths.
set -eu
umask 022

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
OWN_REL=usr/lib/glibc-compat
UPDATE_NVIDIA=/$OWN_REL/libexec/update-nvidia
MANIFEST_REL=$OWN_REL/manifest
# manifest of the "nvidia" part of older releases, removed with --uninstall
LEGACY_NV_REL=$OWN_REL/manifest-nvidia

usage() {
    cat <<'EOF'
Usage: ./install.sh --prefix=/usr [--destdir=DIR] [--dry-run]
       ./install.sh --prefix=/usr --uninstall [--destdir=DIR] [--dry-run]

Installs the glibc compatibility layer assembled by ./build.sh (build/root):
the real glibc dynamic loaders, the libraries of the flatpak GNOME/Freedesktop
runtimes with Mesa in /usr/lib/x86_64-linux-gnu and /usr/lib/i386-linux-gnu,
their helper programs in /usr/libexec, glibc locales in /usr/lib/locale, a
glibc-only ld.so.cache and TLS trust links in /etc/pki. glibc programs then
run natively. musl programs never look at any of these paths.

On a machine with NVIDIA's proprietary driver, the installation then runs
/usr/lib/glibc-compat/libexec/update-nvidia, which downloads NVIDIA's
installer of that driver version and sets up its userspace for glibc
programs; run it again after a driver update. --uninstall removes what it set
up as well.

The installer never overwrites anything: if a destination path already exists
it lists the conflicts and stops before changing anything. Every installed
path is recorded in /usr/lib/glibc-compat/manifest for --uninstall.

Options:
  --prefix=PATH   Installation prefix. Only /usr works: glibc programs hardcode
                  /lib64/ld-linux-x86-64.so.2, the glibc loader hardcodes
                  /etc/ld.so.cache and /usr/lib/x86_64-linux-gnu, and WebKit
                  hardcodes /usr/libexec. Configuration goes to /etc.
  --destdir=DIR   Stage the installation under DIR instead of / (packaging or
                  inspection; no root needed). update-nvidia does not run
                  there: run it once the files are in place.
  --uninstall     Remove every path recorded in the manifest.
  --dry-run       Only check for conflicts and report what would happen.
  -h, --help      Show this help.

Examples:
  ./install.sh --prefix=/usr --dry-run           # check for conflicts first
  doas ./install.sh --prefix=/usr                # install system-wide (or sudo)
  ./install.sh --prefix=/usr --destdir=/tmp/stage
  doas ./install.sh --prefix=/usr --uninstall    # remove it again
  ./install.sh --prefix=~/.local                 # refused, see --prefix

On Chimera Linux prefer the apk package built by ./package-apk.sh: apk tracks
every file, refuses conflicts with other packages, runs update-nvidia and
rebuilds ld.so.cache by itself, and removes everything with
'apk del glibc-compat'.
EOF
}

die() {
    echo "install.sh: $*" >&2
    exit 1
}

expand_tilde() {
    case $1 in
        "~") printf '%s\n' "$HOME" ;;
        "~/"*) printf '%s/%s\n' "$HOME" "${1#"~/"}" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

nearest_existing() {
    p=$1
    while [ ! -e "$p" ] && [ "$p" != / ]; do
        p=$(dirname "$p")
    done
    printf '%s\n' "$p"
}

PREFIX=
DESTDIR=
UNINSTALL=0
DRYRUN=0
ORIG_ARGS="$*"
while [ $# -gt 0 ]; do
    case $1 in
        --prefix=*) PREFIX=${1#--prefix=} ;;
        --prefix)
            [ $# -ge 2 ] || die "--prefix needs a value"
            PREFIX=$2
            shift
            ;;
        --destdir=*) DESTDIR=${1#--destdir=} ;;
        --destdir)
            [ $# -ge 2 ] || die "--destdir needs a value"
            DESTDIR=$2
            shift
            ;;
        --uninstall) UNINSTALL=1 ;;
        --dry-run) DRYRUN=1 ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "install.sh: unknown option: $1" >&2
            echo "Run ./install.sh --help for usage." >&2
            exit 2
            ;;
    esac
    shift
done

if [ -z "$PREFIX" ]; then
    usage
    exit 2
fi

PREFIX=$(expand_tilde "$PREFIX")
[ "$PREFIX" = / ] || PREFIX=${PREFIX%/}
if [ "$PREFIX" != /usr ]; then
    die "prefix '$PREFIX' cannot work: glibc programs and the glibc loader hardcode /lib64, /usr/lib/x86_64-linux-gnu, /usr/libexec and /etc/ld.so.cache. Use --prefix=/usr (add --destdir=DIR to stage elsewhere)."
fi

ROOT=
if [ -n "$DESTDIR" ]; then
    DESTDIR=$(expand_tilde "$DESTDIR")
    case $DESTDIR in
        /*) ;;
        *) die "--destdir must be an absolute path" ;;
    esac
    ROOT=${DESTDIR%/}
fi

[ "$(uname -m)" = x86_64 ] || die "this layer is built for x86_64 only"

# Do not fight a package manager that already owns the files.
if [ -z "$ROOT" ] && command -v apk >/dev/null 2>&1 &&
    { apk info -e glibc-compat >/dev/null 2>&1 || apk info -e glibc-compat-nvidia >/dev/null 2>&1; }; then
    die "glibc-compat is installed as an apk package; manage it with apk (apk del glibc-compat removes it)"
fi

# Privileges: without root the prefix (or its nearest existing parent) must be writable.
if [ "$DRYRUN" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
    for target in "$ROOT/usr" "$ROOT/etc"; do
        if [ ! -w "$(nearest_existing "$target")" ]; then
            echo "Installing into ${ROOT}/usr and ${ROOT}/etc requires elevated privileges." >&2
            echo "Re-run it as root, for example: doas ./install.sh $ORIG_ARGS (or with sudo)" >&2
            exit 1
        fi
    done
fi

TREE="$SCRIPT_DIR/build/root"
PARTIAL="$ROOT/$MANIFEST_REL.partial"

# --- uninstall -------------------------------------------------------------
uninstall_manifest() { # <manifest> <description>
    manifest=$1
    count=$(wc -l < "$manifest" | tr -d ' ')
    if [ "$DRYRUN" -eq 1 ]; then
        echo "Would remove $count paths of $2 listed in ${manifest#"$ROOT"}."
        return
    fi
    kept=$(mktemp)
    # Deepest paths first, so directories are already empty when reached.
    # Our own directory holds the manifests and is removed last, after it
    # the parents created for it (a fresh --destdir has no /usr/lib).
    LC_ALL=C sort -r "$manifest" | while IFS= read -r p; do
        case $p in "/$OWN_REL" | /usr/lib | /usr) continue ;; esac
        t="$ROOT$p"
        if [ -L "$t" ] || [ -f "$t" ]; then
            rm -f "$t"
        elif [ -d "$t" ]; then
            rmdir "$t" 2>/dev/null || printf '%s\n' "$p" >> "$kept"
        fi
    done
    if [ -s "$kept" ]; then
        echo "install.sh: these directories of $2 were not empty and were kept:" >&2
        sed 's/^/  /' "$kept" >&2
        rm -f "$kept"
        echo "Remove their extra content and run --uninstall again; the manifest was kept." >&2
        exit 1
    fi
    rm -f "$kept"
}

if [ "$UNINSTALL" -eq 1 ]; then
    manifest="$ROOT/$MANIFEST_REL"
    [ -f "$manifest" ] || manifest="$PARTIAL"
    [ -f "$manifest" ] || die "nothing to uninstall: no manifest under $ROOT/$OWN_REL"
    # NVIDIA's userspace that update-nvidia set up is not in the manifest.
    if [ "$DRYRUN" -eq 1 ]; then
        nv=$(cat "$ROOT/$OWN_REL/nvidia/version" 2>/dev/null || :)
        [ -z "$nv" ] || echo "Would remove NVIDIA's userspace $nv that update-nvidia set up."
    elif [ -x "$ROOT$UPDATE_NVIDIA" ]; then
        "$ROOT$UPDATE_NVIDIA" ${ROOT:+--root="$ROOT"} --remove --no-ld-cache ||
            die "update-nvidia --remove failed; nothing else was removed"
    fi
    # The separate NVIDIA part of older releases sits in our directories.
    if [ -f "$ROOT/$LEGACY_NV_REL" ]; then
        uninstall_manifest "$ROOT/$LEGACY_NV_REL" "the nvidia part of an older release"
        [ "$DRYRUN" -eq 1 ] || rm -f "$ROOT/$LEGACY_NV_REL"
    fi
    uninstall_manifest "$manifest" "glibc-compat"
    [ "$DRYRUN" -eq 0 ] || exit 0
    count=$(wc -l < "$manifest" | tr -d ' ')
    created_dirs=$(grep -x -e "/$OWN_REL" -e /usr/lib -e /usr "$manifest" || true)
    if printf '%s\n' "$created_dirs" | grep -qx "/$OWN_REL"; then
        # Temporary files of an update-ld-cache run that was killed outright.
        rm -f "$ROOT/$OWN_REL"/.ld.so.cache.?????? "$ROOT/$OWN_REL"/.ld.so.cache.??????~
        extra=$(cd "$ROOT/$OWN_REL" && ls -A | grep -v -x -e manifest -e manifest.partial || true)
        if [ -n "$extra" ]; then
            echo "install.sh: /$OWN_REL still holds files that are not glibc-compat's and was kept:" >&2
            printf '%s\n' "$extra" | sed 's/^/  /' >&2
            echo "Remove them and run --uninstall again; the manifest was kept." >&2
            exit 1
        fi
    fi
    rm -f "$ROOT/$MANIFEST_REL" "$PARTIAL"
    for d in "/$OWN_REL" /usr/lib /usr; do
        printf '%s\n' "$created_dirs" | grep -qx "$d" || continue
        rmdir "$ROOT$d" 2>/dev/null || true
    done
    echo "Removed glibc-compat ($count paths)."
    exit 0
fi

# --- install ---------------------------------------------------------------
[ -d "$TREE" ] || die "no assembled tree at $TREE — run ./build.sh first (as your normal user)"
[ -f "$TREE/$OWN_REL/buildinfo" ] || die "$TREE looks incomplete (no buildinfo) — re-run ./build.sh"
[ ! -e "$ROOT/$MANIFEST_REL" ] || die "already installed (/$MANIFEST_REL exists); uninstall first"
[ ! -e "$PARTIAL" ] || die "an earlier installation was interrupted; run with --uninstall first"

# Conflict check: any file or symlink of a tree that already exists at the
# destination, and any directory of a tree whose destination is not a directory.
conflicts=$(cd "$TREE" && find . -mindepth 1 -print | while IFS= read -r rel; do
    rel=${rel#./}
    dst="$ROOT/$rel"
    if [ -d "$rel" ] && [ ! -L "$rel" ]; then
        if { [ -e "$dst" ] || [ -L "$dst" ]; } && [ ! -d "$dst" ]; then
            printf '/%s (exists and is not a directory)\n' "$rel"
        fi
    elif [ -e "$dst" ] || [ -L "$dst" ]; then
        printf '/%s\n' "$rel"
    fi
done)

if [ -n "$conflicts" ]; then
    echo "install.sh: these paths already exist; nothing was changed:" >&2
    printf '%s\n' "$conflicts" | head -n 50 >&2
    n=$(printf '%s\n' "$conflicts" | wc -l)
    [ "$n" -le 50 ] || echo "  ... and $((n - 50)) more" >&2
    exit 1
fi

files=$(cd "$TREE" && find . -mindepth 1 ! -type d | wc -l | tr -d ' ')
size=$(du -sh "$TREE" | cut -f1)
if [ "$DRYRUN" -eq 1 ]; then
    echo "No conflicts. Would add $files files and symlinks ($size) under ${ROOT:-/}."
    exit 0
fi

# Copy an entry that does not exist at the destination, as a whole subtree.
# A system-wide install must never preserve the build user's ownership, not
# even briefly: root's copy (without -p) creates root-owned files directly.
copy_new() {
    (cd "$TREE" && find "./$1" -print) | sed 's|^\./|/|' >> "$PARTIAL"
    if [ -n "$ROOT" ]; then
        cp -a "$TREE/$1" "$ROOT/$1"
    else
        cp -RP "$TREE/$1" "$ROOT/$1"
        chown -R -h 0:0 "$ROOT/$1"
    fi
}

# Walk a directory that exists on both sides; only new entries are copied.
merge_dir() {
    (cd "$TREE/$1" && find . -mindepth 1 -maxdepth 1 -print) | while IFS= read -r e; do
        rel="${1:+$1/}${e#./}"
        if [ -d "$TREE/$rel" ] && [ ! -L "$TREE/$rel" ] && [ -d "$ROOT/$rel" ]; then
            merge_dir "$rel"
        else
            copy_new "$rel"
        fi
    done
}

# The manifest lives in our own directory: create it, and the parents it
# lacks (a fresh --destdir has no /usr/lib), first; those are recorded right
# away and every other path before it is created.
mkdir -p "${ROOT:-/}"
created=
for d in usr usr/lib "$OWN_REL"; do
    [ ! -d "$ROOT/$d" ] || continue
    mkdir "$ROOT/$d"
    [ -n "$ROOT" ] || chown 0:0 "$ROOT/$d"
    chmod 755 "$ROOT/$d"
    created="$created /$d"
done
: > "$PARTIAL"
for d in $created; do
    printf '%s\n' "$d" >> "$PARTIAL"
done
chmod 644 "$PARTIAL"
merge_dir ""
mv "$PARTIAL" "$ROOT/$MANIFEST_REL"
echo "Installed glibc-compat: $files files and symlinks ($size) under ${ROOT:-/}."

# NVIDIA's userspace, when the machine has NVIDIA's driver. Its failure (no
# network, for one) leaves glibc programs with Mesa and is not fatal.
if [ -n "$ROOT" ]; then
    echo "Note: on a machine with NVIDIA's driver, run $UPDATE_NVIDIA once the files are in place."
elif ! "$UPDATE_NVIDIA" --auto; then
    echo "install.sh: NVIDIA's userspace for glibc programs was not set up; run $UPDATE_NVIDIA as root to try again." >&2
fi
