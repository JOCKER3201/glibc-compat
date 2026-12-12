#!/bin/sh
# glibc-compat was installed or upgraded, the host's NVIDIA driver package
# changed, or a package added or removed library directories in
# /usr/lib/glibc-compat/ld.so.conf.d: follow the NVIDIA driver with
# update-nvidia, then rebuild ld.so.cache.

# nothing needs the cache in a cbuild build root
[ -f /.cbuild_chroot_init ] && exit 0

# A failure (no network, for one) does not fail the transaction: glibc
# programs keep what they had, Mesa or the previous driver's userspace, and
# update-nvidia says what to do.
/usr/lib/glibc-compat/libexec/update-nvidia --auto --no-ld-cache ||
    echo "glibc-compat: update-nvidia failed (see above); run /usr/lib/glibc-compat/libexec/update-nvidia as root to try again" >&2
exec /usr/lib/glibc-compat/libexec/update-ld-cache
