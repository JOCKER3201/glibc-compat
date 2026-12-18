#!/bin/sh
# test/nvidia-check.sh — update-nvidia against the flatpak NVIDIA extensions,
# and against what can go wrong.
#
# Runs files/update-nvidia on a scratch copy of the directories of build/root
# it touches, with NVIDIA's installer of the driver that build/root-nvidia
# was assembled for, and compares the result with build/root-nvidia, which
# holds the same driver from the flatpak GL.nvidia and GL32.nvidia
# extensions. Every library and data file must be there with the same
# content (they are NVIDIA's files, unmodified, in both). Known differences:
# the extensions' flatpak metadata (.ref, manifest.json), the names flathub
# gives two files (10_nvidia.json is NVIDIA's 10_nvidia_wayland.json) and the
# content of one (nvidia.icd names libnvidia-opencl.so.1 in NVIDIA's
# installer), and which development symlinks (lib*.so) exist. Then it checks
# that a second run changes nothing and that --remove restores the GL
# directories exactly, and where the installer comes from without --run (with
# a stand-in for curl, no network): from a directory listed in
# /etc/glibc-compat/nvidia-installer-dirs when it matches NVIDIA's checksum,
# from the cache for a repair without network, never from a symlink or
# without NVIDIA's checksum.
#
# After that, the cases update-nvidia must survive: an interrupted run, a
# record without its version, leftover links into another driver version,
# several driver versions in /usr/lib, a held lock, a stale work directory,
# a directory in the way of a driver update (the old version must stay), the
# driver update itself, the 32-bit part coming and going, a damaged record,
# and installers whose manifest or archive is not acceptable: paths with
# "..", unsafe links, unexpected modes, a destination listed twice, a member
# that is a symlink. None of these may change anything outside the record.
#
# Usage: test/nvidia-check.sh [--run=FILE]
#   --run=FILE   NVIDIA's installer (default: build/downloads/NVIDIA-Linux-x86_64-<version>.run,
#                with its .sha256sum from download.nvidia.com next to it)
set -u

SCRIPT_DIR=$(cd "$(dirname "$0")/.." && pwd)
BUILD="$SCRIPT_DIR/build"
RUN=
for arg in "$@"; do
    case $arg in
        --run=?*) RUN=${arg#--run=} ;;
        *)
            echo "usage: test/nvidia-check.sh [--run=FILE]" >&2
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
    echo "nvidia-check.sh: $*" >&2
    exit 2
}

[ -f "$BUILD/root/usr/lib/glibc-compat/buildinfo" ] || die "no build/root — run ./build.sh first"
NVINFO="$BUILD/root-nvidia/usr/lib/glibc-compat/buildinfo-nvidia"
[ -f "$NVINFO" ] || die "no build/root-nvidia — run ./build.sh on a machine with NVIDIA's driver (or with --nvidia=X.Y.Z)"
V=$(sed -n '1s/^NVIDIA \([0-9.]*\) .*/\1/p' "$NVINFO")
[ -n "$V" ] || die "cannot read the driver version from $NVINFO"
VD=$(echo "$V" | tr . -)
[ -n "$RUN" ] || RUN="$BUILD/downloads/NVIDIA-Linux-x86_64-$V.run"
[ -f "$RUN" ] || die "no $RUN — download it and its .sha256sum from https://download.nvidia.com/XFree86/Linux-x86_64/$V/"
command -v flock >/dev/null 2>&1 || die "flock is required"

# A scratch root with what update-nvidia reads and writes.
T="$BUILD/nvidia-check"
cleanup() { rm -rf "$T"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
rm -rf "$T"
mkdir -p "$T/usr/lib"
cp -a "$BUILD/root/usr/lib/glibc-compat" "$T/usr/lib/"
cp "$SCRIPT_DIR/files/update-nvidia" "$T/usr/lib/glibc-compat/libexec/update-nvidia"
for a in x86_64-linux-gnu i386-linux-gnu; do
    [ -d "$BUILD/root/usr/lib/$a/GL" ] || continue
    mkdir -p "$T/usr/lib/$a"
    cp -a "$BUILD/root/usr/lib/$a/GL" "$T/usr/lib/$a/"
done
STATE="$T/usr/lib/glibc-compat/nvidia"
CONF="$T/usr/lib/glibc-compat/ld.so.conf.d/nvidia.conf"
GL64="$T/usr/lib/x86_64-linux-gnu/GL"
GL32="$T/usr/lib/i386-linux-gnu/GL"
OUT=
RC=0
UN() { # update-nvidia on the scratch root; output in OUT, status in RC
    OUT=$(sh "$SCRIPT_DIR/files/update-nvidia" --root="$T" "$@" 2>&1)
    RC=$?
}

# Paths and resolved content: "<path> <sha256 of what it resolves to>" for
# files and symlinks, "<path>/" for directories.
contents() { # <dir>
    (cd "$1" && find . -mindepth 1 | while IFS= read -r p; do
        if [ -d "$p" ] && [ ! -L "$p" ]; then
            echo "${p#./}/"
        elif [ -e "$p" ]; then
            echo "${p#./} $(sha256sum < "$p" | cut -c1-16)"
        else
            echo "${p#./} DANGLING"
        fi
    done | LC_ALL=C sort)
}
listing() { # <dir>: the exact tree, symlink targets included
    (cd "$1" && find . | while IFS= read -r p; do
        if [ -L "$p" ]; then echo "L $p -> $(readlink "$p")"; else echo "- $p"; fi
    done | LC_ALL=C sort)
}
# Everything update-nvidia may touch: both GL directories, ld.so.conf.d, the
# record and anything else in glibc-compat's directory.
snapshot() {
    for d in "$GL64" "$GL32" "$T/usr/lib/glibc-compat/ld.so.conf.d"; do
        [ -d "$d" ] && echo "== $d" && listing "$d"
    done
    ls -A "$T/usr/lib/glibc-compat"
}
snapshot > "$T/before.txt"
check_clean() { # <label>: everything as before the first run
    snapshot > "$T/now.txt"
    if cmp -s "$T/before.txt" "$T/now.txt"; then
        pass "$1: everything is as before"
    else
        fail "$1: the tree differs from before"
        LC_ALL=C diff "$T/before.txt" "$T/now.txt" | head -n 6 | while IFS= read -r l; do info "$l"; done
    fi
}
check_set_up() { # <label> <version> [64]: exactly this version is set up
    vd=$(echo "$2" | tr . -)
    want="$GL64/nvidia-$vd"
    [ "${3:-}" = 64 ] || want="$want $GL32/nvidia-$vd"
    got=$(find "$GL64" "$GL32" -maxdepth 1 -name 'nvidia-*' | LC_ALL=C sort | tr '\n' ' ')
    want=$(echo "$want" | tr ' ' '\n' | LC_ALL=C sort | tr '\n' ' ')
    if [ "$RC" -eq 0 ] && [ "$got" = "$want" ] && [ "$(cat "$STATE/version" 2>/dev/null)" = "$2" ] &&
        [ -f "$STATE/files" ] && [ ! -e "$STATE/files.new" ] &&
        grep -qx "/usr/lib/x86_64-linux-gnu/GL/nvidia-$vd/lib" "$CONF" 2>/dev/null; then
        pass "$1: driver $2 is set up${3:+ (64-bit only)}, nothing else"
    else
        fail "$1: driver $2 is not set up as expected (exit status $RC, trees: $got)"
        printf '%s\n' "$OUT" | tail -n 4 | while IFS= read -r l; do info "$l"; done
    fi
    if [ "${3:-}" = 64 ]; then
        ! grep -q i386 "$CONF" 2>/dev/null && pass "$1: nvidia.conf registers no 32-bit directory" ||
            fail "$1: nvidia.conf still registers a 32-bit directory"
    fi
}
expect_fail() { # <label> <part of the message>
    if [ "$RC" -ne 0 ] && printf '%s\n' "$OUT" | grep -qF -- "$2"; then
        pass "$1: refused (\"$2\")"
    else
        fail "$1: exit status $RC, expected a refusal with \"$2\""
        printf '%s\n' "$OUT" | tail -n 4 | while IFS= read -r l; do info "$l"; done
    fi
    leftover=$(find "$GL64" "$GL32" -maxdepth 1 -name '.nvidia-*.work' 2>/dev/null)
    [ -z "$leftover" ] || fail "$1: a work directory was left: $leftover"
}

for a in x86_64-linux-gnu i386-linux-gnu; do
    [ -d "$T/usr/lib/$a/GL" ] && listing "$T/usr/lib/$a/GL" > "$T/before-$a.txt"
done

echo "== update-nvidia $V from $(basename "$RUN") =="
UN --version="$V" --run="$RUN"
printf '%s\n' "$OUT" | while IFS= read -r l; do info "$l"; done
[ "$RC" -eq 0 ] && pass "update-nvidia set up driver $V" || fail "update-nvidia failed (exit status $RC)"

for a in x86_64-linux-gnu i386-linux-gnu; do
    want="$BUILD/root-nvidia/usr/lib/$a/GL/nvidia-$VD"
    got="$T/usr/lib/$a/GL/nvidia-$VD"
    [ -d "$want" ] || continue
    if [ ! -d "$got" ]; then
        fail "$a: update-nvidia made no GL/nvidia-$VD"
        continue
    fi
    contents "$want" | grep -v -e '^\.ref ' -e '^manifest\.json ' -e '^OpenCL/vendors/nvidia\.icd ' |
        sed 's|^egl/egl_external_platform.d/10_nvidia\.json |egl/egl_external_platform.d/10_nvidia_wayland.json |' |
        LC_ALL=C sort > "$T/want-$a.txt"
    contents "$got" | grep -v -e '^OpenCL/vendors/nvidia\.icd ' > "$T/got-$a.txt"
    # development symlinks (lib/<name>.so) may differ either way
    missing=$(LC_ALL=C comm -23 "$T/want-$a.txt" "$T/got-$a.txt" | grep -v -E '^lib/[^/]*\.so [0-9a-f]+$')
    extra=$(LC_ALL=C comm -13 "$T/want-$a.txt" "$T/got-$a.txt" | grep -v -E '^lib/[^/]*\.so [0-9a-f]+$')
    if [ -z "$missing$extra" ]; then
        pass "$a: the same libraries and files as the flatpak extension ($(grep -c ' ' "$T/got-$a.txt") files and links)"
    else
        fail "$a: the tree differs from the flatpak extension"
        printf '%s\n' "$missing" | head -n 8 | while IFS= read -r l; do [ -z "$l" ] || info "missing: $l"; done
        printf '%s\n' "$extra" | head -n 8 | while IFS= read -r l; do [ -z "$l" ] || info "extra:   $l"; done
    fi
    if grep -q DANGLING "$T/got-$a.txt"; then
        fail "$a: dangling symlinks: $(grep DANGLING "$T/got-$a.txt" | head -n 3 | tr '\n' ' ')"
    fi
    icd="$got/OpenCL/vendors/nvidia.icd"
    [ -f "$icd" ] && [ -e "$got/lib/$(cat "$icd")" ] && pass "$a: nvidia.icd names a library that is there ($(cat "$icd"))" ||
        fail "$a: nvidia.icd is missing or names a missing library"
done

want_conf="/usr/lib/x86_64-linux-gnu/GL/nvidia-$VD/lib"
[ -f "$CONF" ] && grep -qx "$want_conf" "$CONF" && pass "ld.so.conf.d/nvidia.conf registers the NVIDIA libraries" ||
    fail "ld.so.conf.d/nvidia.conf is missing or lacks $want_conf"
links=$(find "$GL64" -maxdepth 3 -type l -lname "*nvidia-$VD/*" | wc -l | tr -d ' ')
[ "$links" -gt 0 ] && pass "$links manifests linked into the shared GL directories" || fail "no manifest linked into GL/"
[ -s "$STATE/LICENSE" ] && pass "NVIDIA's license is kept in the record directory" || fail "no NVIDIA license in $STATE"
kept=$(ls -A "$T/var/cache/glibc-compat" 2>/dev/null | LC_ALL=C sort | tr '\n' ' ')
[ "$kept" = ".update-nvidia-downloads NVIDIA-Linux-x86_64-$V.run NVIDIA-Linux-x86_64-$V.run.sha256sum " ] &&
    pass "the download cache keeps this installer with its checksum, nothing else" ||
    fail "the download cache holds: $kept"

listing "$GL64" > "$T/after1.txt"
UN --version="$V" --run="$RUN"
listing "$GL64" > "$T/after2.txt"
[ -z "$OUT" ] && cmp -s "$T/after1.txt" "$T/after2.txt" && pass "a second run changes nothing" ||
    fail "a second run changed something: $OUT"

UN --remove
[ "$RC" -eq 0 ] || fail "update-nvidia --remove failed: $OUT"
for a in x86_64-linux-gnu i386-linux-gnu; do
    [ -f "$T/before-$a.txt" ] || continue
    listing "$T/usr/lib/$a/GL" > "$T/after-$a.txt"
    if cmp -s "$T/before-$a.txt" "$T/after-$a.txt"; then
        pass "$a: --remove restores GL/ exactly"
    else
        fail "$a: GL/ differs after --remove"
        LC_ALL=C diff "$T/before-$a.txt" "$T/after-$a.txt" | head -n 6 | while IFS= read -r l; do info "$l"; done
    fi
done
[ ! -e "$CONF" ] && [ ! -e "$STATE" ] && pass "--remove takes nvidia.conf and its record away" ||
    fail "--remove left nvidia.conf or its record"
[ ! -e "$T/var/cache/glibc-compat" ] && pass "--remove empties and removes the download cache" ||
    fail "--remove left the download cache: $(ls -A "$T/var/cache/glibc-compat" | tr '\n' ' ')"
check_clean "--remove"

echo "== where the installer comes from without --run =="
# A stand-in for curl, as update-nvidia calls it: it serves the files of
# FAKE_SERVER by name, notes every URL in FAKE_LOG and, with FAKE_OFFLINE=1,
# fails every request the way a missing network does. The server has
# NVIDIA's checksum file of the installer, not the installer itself.
NAME="NVIDIA-Linux-x86_64-$V.run"
FAKE="$T/fake-server"
mkdir -p "$FAKE" "$T/fakebin"
echo "$(sha256sum < "$RUN" | cut -d' ' -f1)  $NAME" > "$FAKE/$NAME.sha256sum"
cat > "$T/fakebin/curl" <<'EOF'
#!/bin/sh
out= url=
while [ $# -gt 0 ]; do
    case $1 in
        -o) out=$2; shift 2 ;;
        --proto | --proto-redir | --retry | --connect-timeout | --speed-limit | --speed-time) shift 2 ;;
        -*) shift ;;
        *) url=$1; shift ;;
    esac
done
echo "$url" >> "$FAKE_LOG"
[ "$FAKE_OFFLINE" -eq 0 ] || exit 6
[ -f "$FAKE_SERVER/${url##*/}" ] || exit 22
cp "$FAKE_SERVER/${url##*/}" "$out"
EOF
chmod +x "$T/fakebin/curl"
# A run that hangs (on a FIFO, say) is killed after 5 minutes.
LIMIT=
! command -v timeout >/dev/null 2>&1 || LIMIT="timeout 300"
UNN() { # <0 online, 1 offline> <arguments>: update-nvidia with the stand-in
    offline=$1
    shift
    : > "$T/fake.log"
    OUT=$(env PATH="$T/fakebin:$PATH" FAKE_SERVER="$FAKE" FAKE_LOG="$T/fake.log" \
        FAKE_OFFLINE="$offline" $LIMIT sh "$SCRIPT_DIR/files/update-nvidia" --root="$T" "$@" 2>&1)
    RC=$?
}
asked() { # <file name>: a URL that ends in it was requested
    awk -v n="/$1" 'substr($0, length($0) - length(n) + 1) == n { f = 1 } END { exit !f }' "$T/fake.log"
}
mkdir -p "$T/etc/glibc-compat" "$T/srv/a" "$T/srv/b/nvidia-$V"
DIRS="$T/etc/glibc-compat/nvidia-installer-dirs"
# The first listed directory has a damaged file of that name, the second one
# the installer one level down, as in a cports sources directory.
printf 'not an installer\n' > "$T/srv/a/$NAME"
ln "$RUN" "$T/srv/b/nvidia-$V/$NAME" 2>/dev/null || cp "$RUN" "$T/srv/b/nvidia-$V/$NAME"
printf '%s\n' "# installers of the NVIDIA driver" "/srv/a" "" "  /srv/b/  " > "$DIRS"
UNN 0 --version="$V"
check_set_up "installer in a listed directory" "$V"
printf '%s\n' "$OUT" | grep -qF "$T/srv/a/$NAME does not match NVIDIA's SHA-256 sum; not used" &&
    pass "listed directory: a file that does not match NVIDIA's checksum is passed over" ||
    fail "listed directory: no word on the damaged file"
asked "$NAME.sha256sum" && ! asked "$NAME" &&
    pass "listed directory: only NVIDIA's checksum was downloaded, not the installer" ||
    fail "listed directory: requests were: $(tr '\n' ' ' < "$T/fake.log")"
grep -qF "/srv/b/nvidia-$V/$NAME (listed in /etc/glibc-compat/nvidia-installer-dirs)" "$STATE/source" 2>/dev/null &&
    pass "listed directory: the record names where the installer came from" ||
    fail "listed directory: the record says: $(cat "$STATE/source" 2>/dev/null)"
cmp -s "$RUN" "$T/var/cache/glibc-compat/$NAME" && [ -f "$T/var/cache/glibc-compat/$NAME.sha256sum" ] &&
    pass "listed directory: the cache keeps a copy with its checksum" ||
    fail "listed directory: the cache has no complete copy"

# A repair (a library gone) without network: the installer in the cache.
rm -f "$GL64/nvidia-$VD/lib/libGLX_nvidia.so.$V"
UNN 1 --version="$V"
check_set_up "repair without network" "$V"
[ ! -s "$T/fake.log" ] && printf '%s\n' "$OUT" | grep -qF "using $T/var/cache/glibc-compat/$NAME" &&
    pass "repair without network: it takes the installer from the cache and asks for nothing" ||
    fail "repair without network: requests were: $(tr '\n' ' ' < "$T/fake.log")"
[ -f "$GL64/nvidia-$VD/lib/libGLX_nvidia.so.$V" ] && pass "repair without network: the library is back" ||
    fail "repair without network: the library is still missing"
UN --remove

# Without network a file from a listed directory is not used: nothing
# vouches for it.
UNN 1 --version="$V"
expect_fail "listed directory without network" "cannot download NVIDIA's SHA-256 sum"
printf '%s\n' "$OUT" | grep -qF -- "$T/srv/b/nvidia-$V/$NAME" &&
    printf '%s\n' "$OUT" | grep -qF -- "--run=FILE" &&
    pass "listed directory without network: it names the files found and --run for using one anyway" ||
    fail "listed directory without network: no word on the files found or on --run"
check_clean "listed directory without network"

# A symlink in a listed directory is not taken, not even to the installer.
rm -rf "$T/srv/a" "$T/srv/b"
mkdir -p "$T/srv/a"
ln -s "$RUN" "$T/srv/a/$NAME"
UNN 0 --version="$V"
expect_fail "a symlink in a listed directory" "cannot download"
asked "$NAME" && pass "a symlink in a listed directory: passed over, the installer was asked for" ||
    fail "a symlink in a listed directory: requests were: $(tr '\n' ' ' < "$T/fake.log")"
check_clean "a symlink in a listed directory"

# Nor a subdirectory or a listed directory that is a symlink, a FIFO
# (opening one would block) or a file bigger than an installer can be (it
# would be read for nothing).
skipped() { # <label> <part of the warning>
    expect_fail "$1" "cannot download"
    printf '%s\n' "$OUT" | grep -qF -- "$2" && asked "$NAME" &&
        pass "$1: passed over (\"$2\"), the installer was asked for" ||
        fail "$1: not passed over as expected: $(printf '%s\n' "$OUT" | tail -n 2 | tr '\n' ' ')"
}
rm -rf "$T/srv/a"
mkdir -p "$T/srv/a" "$T/elsewhere"
ln "$RUN" "$T/elsewhere/$NAME" 2>/dev/null || cp "$RUN" "$T/elsewhere/$NAME"
ln -s "$T/elsewhere" "$T/srv/a/link"
UNN 0 --version="$V"
skipped "a subdirectory that is a symlink" "cannot download"
! printf '%s\n' "$OUT" | grep -qF "using $T/srv/a/link" &&
    pass "a subdirectory that is a symlink: not followed" || fail "a subdirectory that is a symlink: followed"
rm -f "$T/srv/a/link"
ln -s "$T/elsewhere" "$T/srv/c"
printf '%s\n' /srv/c > "$DIRS"
UNN 0 --version="$V"
skipped "a listed directory that is a symlink" "/srv/c is a symlink, skipped"
rm -rf "$T/srv/c" "$T/elsewhere"
printf '%s\n' /srv/a > "$DIRS"
mkfifo "$T/srv/a/$NAME"
UNN 0 --version="$V"
skipped "a FIFO in a listed directory" "$T/srv/a/$NAME is not a regular file of at most 2 GiB; skipped"
rm -f "$T/srv/a/$NAME"
dd if=/dev/zero of="$T/srv/a/$NAME" bs=1 count=0 seek=$((3 * 1024 * 1024 * 1024)) 2>/dev/null
UNN 0 --version="$V"
skipped "a 3 GiB file in a listed directory" "$T/srv/a/$NAME is not a regular file of at most 2 GiB; skipped"
check_clean "files a listed directory must not hand on"
rm -rf "$T/srv" "$T/etc" "$T/var/cache/glibc-compat" "$FAKE" "$T/fakebin" "$T/fake.log"

echo "== an interrupted run =="
# Killed after everything was recorded and created, before the record was
# finished: files.new and no version.
UN --version="$V" --run="$RUN"
mv "$STATE/files" "$STATE/files.new"
rm -f "$STATE/version"
UN --version="$V" --run="$RUN"
check_set_up "next run" "$V"
listing "$GL64" > "$T/after3.txt"
cmp -s "$T/after1.txt" "$T/after3.txt" &&
    pass "next run: the same tree as an uninterrupted one" || fail "next run: the tree differs from an uninterrupted run"
mv "$STATE/files" "$STATE/files.new"
UN --remove
check_clean "--remove with only an unfinished record"

echo "== a record without its version =="
UN --version="$V" --run="$RUN"
rm -f "$STATE/version"
UN --remove
check_clean "--remove"
UN --version="$V" --run="$RUN"
rm -f "$STATE/version"
UN
check_clean "no driver (auto)"

echo "== leftover links into another driver version =="
ln -s ../../nvidia-9-9-9/vulkan/icd.d/nvidia_icd.json "$GL64/vulkan/icd.d/nvidia_icd.json"
ln -s ../../nvidia-9-9-9/glvnd/egl_vendor.d/10_nvidia.json "$GL64/glvnd/egl_vendor.d/10_nvidia.json"
UN --version="$V" --run="$RUN"
check_set_up "with leftovers" "$V"
[ "$(readlink "$GL64/vulkan/icd.d/nvidia_icd.json")" = "../../nvidia-$VD/vulkan/icd.d/nvidia_icd.json" ] &&
    [ "$(readlink "$GL64/glvnd/egl_vendor.d/10_nvidia.json")" = "../../nvidia-$VD/glvnd/egl_vendor.d/10_nvidia.json" ] &&
    pass "with leftovers: both links now lead to driver $V" || fail "with leftovers: a leftover link was kept"
UN --remove
check_clean "--remove (the replaced leftovers go too)"

echo "== the driver version from /usr/lib =="
: > "$T/usr/lib/libGLX_nvidia.so.1.2.3"
: > "$T/usr/lib/libGLX_nvidia.so.$V"
UN --run="$RUN"
expect_fail "two versions, no libGLX_nvidia.so.0" "several NVIDIA driver versions"
ln -s "libGLX_nvidia.so.$V" "$T/usr/lib/libGLX_nvidia.so.0"
UN --run="$RUN"
check_set_up "libGLX_nvidia.so.0 -> libGLX_nvidia.so.$V" "$V"
rm -f "$T/usr/lib/libGLX_nvidia.so.1.2.3" "$T/usr/lib/libGLX_nvidia.so.$V" "$T/usr/lib/libGLX_nvidia.so.0"
UN
check_clean "driver gone (auto)"

echo "== a held lock and a stale work directory =="
mkdir -p "$GL64/.nvidia-1-2-3.work/x"
flock "$T/usr/lib/glibc-compat" sleep 3 &
lock_pid=$!
sleep 1
UN --remove
wait "$lock_pid"
case $OUT in
    *"waiting for another update-nvidia"*) [ "$RC" -eq 0 ] && pass "a second run waits for the lock, then goes on" ||
        fail "the waiting run failed: $OUT" ;;
    *) fail "a second run did not wait for the lock: $OUT" ;;
esac
[ ! -e "$GL64/.nvidia-1-2-3.work" ] && pass "the stale work directory is gone" || fail "the stale work directory is still there"

echo "== a driver update =="
V2=${V%.*}.99
[ "$V2" != "$V" ] || V2=${V%.*}.98
VD2=$(echo "$V2" | tr . -)
RUN2="$T/NVIDIA-Linux-x86_64-$V2.run"
skip=$(head -n 40 "$RUN" | tr -d '\0' | sed -n 's/^skip=\([0-9][0-9]*\)$/\1/p' | head -n 1)
{
    head -n $((skip - 1)) "$RUN" | sed "s/^version_string=$V\$/version_string=$V2/"
    tail -n +"$skip" "$RUN"
} > "$RUN2"
UN --version="$V" --run="$RUN"
mkdir "$GL64/nvidia-$VD2"
UN --version="$V2" --run="$RUN2"
expect_fail "a directory in the way" "nvidia-$VD2 exists but was not set up by update-nvidia"
printf '%s\n' "$OUT" | grep -qF "glibc programs keep NVIDIA's userspace $V" &&
    pass "a directory in the way: it says that $V stays" || fail "a directory in the way: no word on $V staying"
[ "$(cat "$STATE/version" 2>/dev/null)" = "$V" ] && [ -d "$GL64/nvidia-$VD/lib" ] && [ -f "$CONF" ] &&
    pass "a directory in the way: driver $V is still set up" || fail "a directory in the way: driver $V was touched"
rmdir "$GL64/nvidia-$VD2"
keeps() { # <label>: the run failed and driver V is still set up, and it says so
    printf '%s\n' "$OUT" | grep -qF "glibc programs keep NVIDIA's userspace $V" &&
        pass "$1: it says that $V stays" || fail "$1: no word on $V staying"
    [ "$(cat "$STATE/version" 2>/dev/null)" = "$V" ] && [ -e "$GL64/nvidia-$VD/lib/libGLX_nvidia.so.0" ] &&
        grep -qx "/usr/lib/x86_64-linux-gnu/GL/nvidia-$VD/lib" "$CONF" 2>/dev/null &&
        [ -L "$GL64/glvnd/egl_vendor.d/10_nvidia.json" ] &&
        pass "$1: driver $V is still set up" || fail "$1: driver $V was touched"
}
: > "$GL64/nvidia-$VD/lib/foreign"
UN --version="$V2" --run="$RUN2"
expect_fail "a foreign file in $V's tree" "nvidia-$VD/lib/foreign was not created by update-nvidia"
keeps "a foreign file in $V's tree"
rm -f "$GL64/nvidia-$VD/lib/foreign"
mv "$GL64/vulkan/icd.d" "$GL64/vulkan/icd.d.real"
ln -s icd.d.real "$GL64/vulkan/icd.d"
UN --version="$V2" --run="$RUN2"
expect_fail "a shared GL directory that is a symlink" "vulkan/icd.d is not a directory"
keeps "a shared GL directory that is a symlink"
rm -f "$GL64/vulkan/icd.d"
mv "$GL64/vulkan/icd.d.real" "$GL64/vulkan/icd.d"
cp "$CONF" "$T/nvidia.conf.saved"
echo "# mine" >> "$CONF"
sed -i '' '1d' "$CONF"
UN --version="$V2" --run="$RUN2"
expect_fail "a changed nvidia.conf" "nvidia.conf was changed"
mv "$T/nvidia.conf.saved" "$CONF"
[ "$(cat "$STATE/version" 2>/dev/null)" = "$V" ] && [ -e "$GL64/nvidia-$VD/lib/libGLX_nvidia.so.0" ] &&
    pass "a changed nvidia.conf: driver $V is still set up" || fail "a changed nvidia.conf: driver $V was touched"
# a failure outside update-nvidia's own checks (a work directory that cannot be made)
chmod a-w "$GL64"
UN --version="$V2" --run="$RUN2"
chmod u+w "$GL64"
[ "$RC" -ne 0 ] && pass "an unwritable GL directory: the run fails" || fail "an unwritable GL directory: exit status 0"
keeps "an unwritable GL directory"
UN --version="$V2" --run="$RUN2"
check_set_up "$V -> $V2" "$V2"
UN --remove
check_clean "--remove after the update"

echo "== the 32-bit part =="
mv "$GL32/default" "$T/default32"
UN --version="$V" --run="$RUN"
check_set_up "without glibc-compat's 32-bit part" "$V" 64
mv "$T/default32" "$GL32/default"
UN --version="$V" --run="$RUN"
check_set_up "with it again" "$V"
UN --remove
check_clean "--remove"

echo "== a damaged record =="
UN --version="$V" --run="$RUN"
: > "$T/outside"
: > "$T/usr/lib/libfoo.so"
echo /outside >> "$STATE/files"
echo /usr/../outside >> "$STATE/files"
echo /usr/lib/../../outside >> "$STATE/files"
echo /usr/lib/libfoo.so >> "$STATE/files"
UN --remove
[ -e "$T/outside" ] && [ -e "$T/usr/lib/libfoo.so" ] &&
    pass "--remove leaves recorded paths outside the GL directories alone" ||
    fail "--remove deleted a recorded path outside the GL directories"
rm -f "$T/outside" "$T/usr/lib/libfoo.so"
check_clean "--remove with a damaged record"

echo "== files changed after the setup =="
UN --version="$V" --run="$RUN"
echo "# mine" > "$CONF"
rm -f "$GL64/glvnd/egl_vendor.d/10_nvidia.json"
echo '{}' > "$GL64/glvnd/egl_vendor.d/10_nvidia.json"
UN --remove
[ "$(cat "$CONF" 2>/dev/null)" = "# mine" ] && [ -f "$GL64/glvnd/egl_vendor.d/10_nvidia.json" ] &&
    [ ! -L "$GL64/glvnd/egl_vendor.d/10_nvidia.json" ] &&
    pass "--remove leaves a changed nvidia.conf and a file put in place of its link" ||
    fail "--remove deleted a changed nvidia.conf or a file in place of its link"
rm -f "$CONF" "$GL64/glvnd/egl_vendor.d/10_nvidia.json"
check_clean "--remove, then those two removed by hand"

echo "== the download cache without a driver =="
mkdir -p "$T/var/cache/glibc-compat"
: > "$T/var/cache/glibc-compat/NVIDIA-Linux-x86_64-9.9.9.run"
: > "$T/var/cache/glibc-compat/NVIDIA-Linux-x86_64-9.9.9.run.sha256sum"
UN
[ -e "$T/var/cache/glibc-compat/NVIDIA-Linux-x86_64-9.9.9.run" ] &&
    pass "an installer put there by hand stays" || fail "an installer put there by hand was removed"
printf '%s\n' NVIDIA-Linux-x86_64-9.9.9.run NVIDIA-Linux-x86_64-9.9.9.run.sha256sum \
    > "$T/var/cache/glibc-compat/.update-nvidia-downloads"
UN
[ ! -e "$T/var/cache/glibc-compat" ] && pass "what update-nvidia downloaded goes" ||
    fail "the download cache still holds $(ls -A "$T/var/cache/glibc-compat" | tr '\n' ' ')"

echo "== options =="
UN --version="$V" --auto --run="$RUN"
[ "$RC" -eq 0 ] && [ ! -e "$STATE" ] && pass "--auto after --version follows the (missing) driver" ||
    fail "--auto after --version set up $(cat "$STATE/version" 2>/dev/null)"
check_clean "--auto after --version"
out=$(sh "$SCRIPT_DIR/files/update-nvidia" --root=/ --remove 2>&1)
case $out in
    *"run it as root"*) pass "--root=/ is the live system (needs root)" ;;
    *) fail "--root=/ was taken as a test tree: $out" ;;
esac

echo "== installers that are not acceptable =="
# The header of NVIDIA's installer (version 1.0.1) in front of a crafted
# archive: <case> <manifest lines>, members from $T/craft/<case>.
craft() { # <case> <manifest line>...
    c=$1
    shift
    d="$T/craft/$c"
    mkdir -p "$d"
    { echo "crafted installer"; echo "1.0.1"; printf '%s\n' "$@"; } > "$d/.manifest"
    (cd "$d" && bsdtar --zstd -cf "$T/craft/$c.tar.zst" .manifest $(ls -A | grep -v -x -e .manifest))
    {
        head -n $((skip - 1)) "$RUN" | sed "s/^version_string=$V\$/version_string=1.0.1/"
        cat "$T/craft/$c.tar.zst"
    } > "$T/craft/$c.run"
}
try() { # <case> <label> <part of the message>
    UN --version=1.0.1 --run="$T/craft/$1.run"
    expect_fail "$2" "$3"
    check_clean "$2"
}
mkdir -p "$T/craft"
craft dotdot-member "../../../../outside 0755 OPENGL_LIB MODULE:opengl"
try dotdot-member "a member path with .." "not accepted (unsafe path"
craft dotdot-link "../../outside 0000 OPENGL_SYMLINK / libGLX_nvidia.so.1.0.1 MODULE:opengl"
try dotdot-link "a link name with .." "not accepted (unsafe link"
craft vulkan-dir "nvidia_icd.json 0644 VULKAN_ICD_JSON ../../../ MODULE:opengl"
try vulkan-dir "a Vulkan directory with .." "not accepted (unsafe path"
mkdir -p "$T/craft/mode-0777"
: > "$T/craft/mode-0777/libGLX_nvidia.so.1.0.1"
craft mode-0777 "libGLX_nvidia.so.1.0.1 0777 OPENGL_LIB MODULE:opengl"
try mode-0777 "mode 0777" "not accepted (unexpected mode"
mkdir -p "$T/craft/twice/a" "$T/craft/twice/b"
: > "$T/craft/twice/a/libGLX_nvidia.so.1.0.1"
: > "$T/craft/twice/b/libGLX_nvidia.so.1.0.1"
craft twice "a/libGLX_nvidia.so.1.0.1 0755 OPENGL_LIB MODULE:opengl" "b/libGLX_nvidia.so.1.0.1 0755 OPENGL_LIB MODULE:opengl"
try twice "one destination twice" "not accepted (destination listed twice"
mkdir -p "$T/craft/symlink-member"
ln -s /etc/hostname "$T/craft/symlink-member/libGLX_nvidia.so.1.0.1"
craft symlink-member "libGLX_nvidia.so.1.0.1 0755 OPENGL_LIB MODULE:opengl"
try symlink-member "a member that is a symlink" "is not a regular file"
printf '%s\n' "$OUT" | grep -qF "is used without a checksum" &&
    pass "an installer without a .sha256sum is used with a warning" || fail "no warning for an installer without a .sha256sum"
craft not-nvidia "libc.so.6 0755 OPENGL_LIB MODULE:opengl"
try not-nvidia "a library that is not NVIDIA's" "not accepted (unsafe path"
# .manifest as a FIFO: read as data, it is empty (and nothing blocks)
mkdir -p "$T/craft/fifo"
mkfifo "$T/craft/fifo/.manifest"
(cd "$T/craft/fifo" && bsdtar --zstd -cf "$T/craft/fifo.tar.zst" .manifest)
{
    head -n $((skip - 1)) "$RUN" | sed "s/^version_string=$V\$/version_string=1.0.1/"
    cat "$T/craft/fifo.tar.zst"
} > "$T/craft/fifo.run"
OUT=$(timeout -k 5 120 sh "$SCRIPT_DIR/files/update-nvidia" --root="$T" --version=1.0.1 --run="$T/craft/fifo.run" 2>&1)
RC=$?
expect_fail "a manifest that is a FIFO" "lists no libGLX_nvidia"
check_clean "a manifest that is a FIFO"

if command -v clang >/dev/null 2>&1 && command -v ld.lld >/dev/null 2>&1; then
    # libraries with a crafted DT_SONAME
    printf 'int nvidia_check_symbol;\n' > "$T/craft/lib.c"
    mklib() { # <case> <soname>
        mkdir -p "$T/craft/$1"
        clang -shared -nostdlib -fuse-ld=lld -Wl,-soname,"$2" -o "$T/craft/$1/libGLX_nvidia.so.1.0.1" "$T/craft/lib.c"
    }
    # from <work>/64/lib, seven levels up is the scratch root
    mklib soname-escape "../../../../../../../ESCAPED"
    craft soname-escape "libGLX_nvidia.so.1.0.1 0755 OPENGL_LIB MODULE:opengl"
    try soname-escape "a soname with .." "has an unexpected soname"
    [ -z "$(find "$T" -name ESCAPED)" ] && pass "a soname with ..: no link outside the tree" ||
        fail "a soname with ..: a link was made at $(find "$T" -name ESCAPED | head -n 1)"
    mklib soname-libc "libc.so.6"
    craft soname-libc "libGLX_nvidia.so.1.0.1 0755 OPENGL_LIB MODULE:opengl"
    try soname-libc "a soname that is not NVIDIA's" "has an unexpected soname"

    echo "== a crafted installer that is acceptable =="
    # 64-bit only, with a LICENSE that is a symlink to a file of root's
    mklib good "libGLX_nvidia.so.0"
    echo "not for everyone" > "$T/secret"
    chmod 600 "$T/secret"
    ln -s "$T/secret" "$T/craft/good/LICENSE"
    craft good "libGLX_nvidia.so.1.0.1 0755 OPENGL_LIB MODULE:opengl"
    UN --version=1.0.1 --run="$T/craft/good.run"
    check_set_up "64-bit only" 1.0.1 64
    printf '%s\n' "$OUT" | grep -qF "has no 32-bit libraries" &&
        pass "64-bit only: it says so" || fail "64-bit only: no warning about the missing 32-bit libraries"
    [ -L "$GL64/nvidia-1-0-1/lib/libGLX_nvidia.so.0" ] &&
        [ "$(readlink "$GL64/nvidia-1-0-1/lib/libGLX_nvidia.so.0")" = libGLX_nvidia.so.1.0.1 ] &&
        pass "64-bit only: the soname link is made" || fail "64-bit only: no soname link"
    ! grep -rqF "not for everyone" "$STATE" 2>/dev/null && pass "a LICENSE that is a symlink brings nothing along" ||
        fail "a LICENSE that is a symlink brought another file's content into $STATE"
    UN --remove
    check_clean "--remove of the crafted installer"
else
    info "(no clang and ld.lld: the soname checks are skipped)"
fi

echo
if [ "$failures" -eq 0 ]; then
    echo "All checks passed."
else
    echo "$failures check(s) failed."
fi
exit "$failures"
