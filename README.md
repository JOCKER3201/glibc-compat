# glibc-compat

Run glibc programs **natively** on a musl system (developed on Chimera Linux):
no container, no namespace, no wrapper. A glibc program and a musl program can
start each other freely; each one simply uses its own C library.

## Quick start (Chimera Linux)

```sh
# tools
doas apk add git flatpak bubblewrap curl llvm-clang llvm-lld llvm-binutils
# the flatpak runtimes the package is assembled from
flatpak install --user flathub org.gnome.Platform//51 \
    org.freedesktop.Platform.GL.default//26.08 \
    org.freedesktop.Platform.Compat.i386//26.08 \
    org.freedesktop.Platform.GL32.default//26.08
# build (as your normal user) and install
git clone https://github.com/JOCKER3201/glibc-compat && cd glibc-compat
./build.sh && ./package-apk.sh
doas apk add --allow-untrusted build/glibc-compat-*.apk
```

- NVIDIA: nothing to do. On a machine with NVIDIA's proprietary driver the
  installation takes NVIDIA's installer of that driver version (from its
  cache, a directory listed in `/etc/glibc-compat/nvidia-installer-dirs` or a
  download) and sets up its userspace for glibc programs, and every driver
  update does it again (see "NVIDIA" below).
- Optional, installed the same way before `./build.sh`:
  `org.gnome.Platform.Locale//51` (glibc locales for your languages),
  `org.freedesktop.Platform.codecs-extra//26.08-extra` (more codecs),
  `org.freedesktop.Platform.VAAPI.nvidia//26.08` (VA-API on NVIDIA GPUs) and
  the app `ca.desrt.dconf-editor` (its dconf module lets glibc GTK programs
  follow the desktop's settings).
- Remove: `doas apk del glibc-compat`.

The rest of this file explains how it works and what to expect.

## How it works

Every dynamically linked program names its loader in its ELF header
(`PT_INTERP`), and the kernel starts that loader on every `exec`:

| program | loader it asks for | where that loader looks for libraries |
|---|---|---|
| musl | `/lib/ld-musl-x86_64.so.1` | `/lib`, `/usr/local/lib`, `/usr/lib` |
| glibc | `/lib64/ld-linux-x86-64.so.2` | `/etc/ld.so.cache`, `/usr/lib/x86_64-linux-gnu` |

A musl system has nothing at the glibc paths. glibc-compat fills those paths
with the flatpak GNOME/Freedesktop runtimes, **unmodified** and at the very
paths they were compiled for, so every compiled-in path (GIO modules, GStreamer
plugins, Mesa drivers, WebKit helpers, ...) is valid as is:

- `/usr/lib/ld-linux-x86-64.so.2`, `/usr/lib/ld-linux.so.2` — symlinks to the
  real glibc loaders (64- and 32-bit; `/lib64` and `/lib` point to `/usr/lib`
  on Chimera).
- `/usr/lib/x86_64-linux-gnu` — the GNOME Platform libraries. GPU drivers sit
  in `GL/<name>` below it, laid out the way flatpak lays out its GL
  extensions: Mesa in `GL/default` and, on a machine with NVIDIA's driver,
  NVIDIA's userspace of exactly that driver version in `GL/nvidia-X-Y-Z`,
  which `update-nvidia` sets up there (see "NVIDIA" below).
- `/usr/lib/i386-linux-gnu` — the same for 32-bit (Compat.i386 + GL32).
- `/usr/libexec` — helper programs with hardcoded paths (WebKit's web and
  network processes, ...). Chimera itself does not use `/usr/libexec`.
- `/usr/lib/locale` — glibc locales: C.utf8, English, and the languages of the
  installed `org.gnome.Platform.Locale` extension. musl does not read it.
- `/usr/lib/glibc-compat` — `ld.so.cache` (generated from the directories
  above only; `/etc/ld.so.cache` is a symlink to it) with `ld.so.conf` and
  `ld.so.conf.d/`, the directories it is built from; the build information,
  the license texts, private tools (see Steam below) and, in `libexec/`, a
  glibc bash and a glibc (GNU) env for the handoff below, `update-ld-cache`,
  which rebuilds the cache, and `update-nvidia`.
- `/etc/ld.so.preload` — names `libglibc-compat-preload.so`, which sits in
  both library directories above (64- and 32-bit). Only glibc reads this
  file; see "Handing over from glibc to musl" below.
- `/etc/pki/tls/{cert.pem,certs}` and
  `/etc/pki/ca-trust/source/anchors/host-ca-bundle.crt` — symlinks to the
  host's CA bundle. The runtime's OpenSSL looks in `/etc/pki/tls` and its
  p11-kit trust module (GnuTLS, NSS, WebKit) in `/etc/pki/ca-trust/source`;
  this way glibc programs trust exactly what the host trusts and follow its
  updates. Other programs that happen to look there get the same bundle.

The glibc loader never searches `/usr/lib`, and the musl loader never searches
`/usr/lib/x86_64-linux-gnu` or reads `/etc/ld.so.cache`, so neither side can
load the other side's libraries. No environment variable is set, because
environment variables are inherited by every child process and would leak
from one world into the other.

## NVIDIA

`./build.sh` assembles `build/root` and `./package-apk.sh` makes the package
`glibc-compat` of it: everything above, with Mesa for Intel, AMD and the
other GPUs Mesa drives, and the free VA-API driver for NVIDIA GPUs
(`nvidia-vaapi-driver`, MIT). It contains no file of NVIDIA's and depends on
no driver; it conflicts with `gcompat`, with `glibc-compat-nvidia` (the
separate NVIDIA package of the development builds, which it replaces) and
with `vmware-workstation` packages older than `25.0.0_p24995812-r4` (they
register a `libcrypt.so.1` of their own that would come first in the cache),
and depends on `curl` and `libarchive-progs` for `update-nvidia`.

NVIDIA's userspace for glibc programs comes from NVIDIA, on the machine
that uses it. `/usr/lib/glibc-compat/libexec/update-nvidia` finds the
NVIDIA driver by the library that its userspace package installs and names
after the driver version (`/usr/lib/libGLX_nvidia.so.620.70.06` from
`nvidia620-libs`, for one). It needs NVIDIA's installer of exactly that
version, `NVIDIA-Linux-x86_64-<version>.run` (about 525 MB), and looks for it
before it downloads it (see below). It
checks the installer against the SHA-256 sum NVIDIA publishes next to it and
unpacks the glibc libraries,
64- and 32-bit and unmodified, into `GL/nvidia-X-Y-Z` of both library
directories: the same files in the same layout as flatpak's
`GL.nvidia-X-Y-Z` and `GL32.nvidia-X-Y-Z` extensions, which flathub builds
from the same installer (`test/nvidia-check.sh` compares the two). It links
their manifests (Vulkan, EGL, GBM, OpenCL) into the shared `GL`
directories as flatpak's merge directories do, registers the library
directories in `/usr/lib/glibc-compat/ld.so.conf.d/nvidia.conf` and rebuilds
the cache. Every path is recorded in
`/usr/lib/glibc-compat/nvidia/files` before it is created, next to the
version, the installer's URL and checksum and NVIDIA's license, so a driver
update or removal takes exactly those paths away, also after an interrupted
run.

glibc-compat's apk trigger runs `update-nvidia` and then `update-ld-cache`:

- when glibc-compat is installed or upgraded;
- when a package adds, replaces or removes files in `/usr/lib/nvidia/wine`
  or `/usr/lib/gbm`, which the host's NVIDIA driver package fills: a driver
  update sets up the new version (downloading its installer), a new release
  of the same driver changes nothing, the removal of the driver removes
  NVIDIA's userspace;
- when a package adds or removes files in
  `/usr/lib/glibc-compat/ld.so.conf.d`.

Without an NVIDIA driver `update-nvidia` does nothing. It follows the
installed driver package (the version `/usr/lib/libGLX_nvidia.so.0` points
to), not the loaded kernel module, which stays loaded until a reboot, also
after a driver update or removal. If it fails (no network, for one), the apk
transaction still succeeds and glibc programs keep what they had: Mesa or,
after a driver update, the previous driver's userspace, which matches the
kernel module only until the reboot into the new driver. Run
`update-nvidia` as root to try again. glibc-compat's pre-deinstall script
removes NVIDIA's userspace and the download cache.

`update-nvidia` takes the installer of the needed version from the first of:

1. `/var/cache/glibc-compat`. After a setup it keeps the installer it used
   there with its checksum (and nothing else), so a repair, for example after
   a library was deleted, needs no download. An installer put there by hand
   together with its `.sha256sum` is used the same way.
2. The directories listed in `/etc/glibc-compat/nvidia-installer-dirs`, one
   absolute path per line, and their subdirectories one level down. A cports
   checkout that builds the NVIDIA driver package keeps the installer in
   `sources/<package>-<version>/`, so listing its `sources` directory spares
   the second download. A file found there is used only when it matches the
   SHA-256 sum NVIDIA publishes for it, which needs the network; it is
   checked where it lies, copied into the cache and checked again. No
   symlink is followed (neither a listed directory, nor a subdirectory, nor
   the file), only regular files of at most 2 GiB count, which is told from
   their metadata without opening them, and reading one ends after ten
   minutes: a file swapped for a FIFO or a huge one cannot hold up the apk
   transaction. The file lists no directory by default, and apk keeps a
   changed one on upgrades.
3. A download from `download.nvidia.com`.

Without network, put the installer and its `.sha256sum`, both from
`https://download.nvidia.com/XFree86/Linux-x86_64/<version>/`, into
`/var/cache/glibc-compat` before installing, or run
`update-nvidia --run=FILE`, which copies FILE into that directory first and
checks it against `FILE.sha256sum` when that is there (and warns when it is
not). A file from a listed directory is not used without network: nothing
would vouch for it, and other users may be able to write there.

Without a driver, what `update-nvidia` put into the cache itself goes.
`update-nvidia --version=X.Y.Z` sets up another version once; the trigger
follows the installed driver again the next time it runs.
`update-nvidia --remove` removes everything it set up, the cached installer
included.

`ld.so.conf` includes `ld.so.conf.d` first, so NVIDIA's libraries take
precedence over Mesa's the way flatpak orders its GL extensions.
glibc-compat ships an `ld.so.cache` for itself alone. Its trigger rebuilds
it with `/usr/lib/glibc-compat/libexec/update-ld-cache`, which runs glibc's
`ldconfig` and replaces the old cache only if every entry, and every file
an entry resolves to, lies in `/usr/lib/x86_64-linux-gnu` or
`/usr/lib/i386-linux-gnu`. `apk add --no-scripts` skips the trigger; run
`update-nvidia` (on an NVIDIA machine) and `update-ld-cache` as root
afterwards.

For tests only, `./build.sh` also assembles `build/root-nvidia` from the
flatpak `GL.nvidia-X-Y-Z` and `GL32.nvidia-X-Y-Z` extensions when an NVIDIA
kernel module is loaded (or `--nvidia=X.Y.Z` asks for a driver). It is never
packaged.

## Handing over from glibc to musl

Both kinds of programs share one process tree, and the environment crosses
from one to the other. Two things would break on the way:

- glibc programs pass glibc libraries in `LD_PRELOAD` on to their children;
  Steam does this with its overlay for every game. A musl child, typically
  `/bin/sh` running a `#!/bin/sh` script, loads them too and dies in its
  dynamic linker before `main()` ("Error relocating ...: symbol not found").
- glibc's `system()` runs `/bin/sh -c -- COMMAND`. Chimera's `/bin/sh` takes
  the `--` for the command string and fails with `--: not found`.

`libglibc-compat-preload.so` (source in `preload/`) is loaded into every
glibc process through `/etc/ld.so.preload`, which musl never reads, and
fixes both on the glibc side:

- `execve()` and the other exec functions, `posix_spawn()` and
  `posix_spawnp()`: when `LD_PRELOAD` names glibc libraries and the new
  program would not run under glibc, the system shell itself (Steam starts
  every game with `/bin/sh -c COMMAND`) and a `#!/bin/sh` or `#!/bin/bash`
  script run under glibc-compat's glibc bash instead (in POSIX mode in place
  of `sh`, whatever name it is started under), so they still see the glibc
  libraries and pass them on as on a glibc system. `env` that runs a program
  becomes glibc-compat's GNU `env` for the same reason: launchers such as
  `mangohud` and `gamemoderun` pass `LD_PRELOAD` on through it
  (`exec env LD_PRELOAD="$LD_PRELOAD:..." PROGRAM`), and the musl `env` would
  give the glibc libraries to a musl `PROGRAM`. That holds for the system
  `env` under any of its paths (`/usr/sbin/env`, `/sbin/env`, a link named
  `env`), but only where both implementations behave alike, so that for
  launcher lines (assignments, `-u`, `-C`, `-v`, then a program) `env` has
  the same effect and exit status whatever `LD_PRELOAD` holds (its messages
  and `-v` output differ). The system `env` stays when it only prints the
  environment (GNU `env` shell-quotes names and values with special
  characters); with an option or value only one of them takes (`-P`; `-a`
  and the long options; an assignment without a name, `-u` with an empty
  name or one with `=`); when the program gets no `LD_PRELOAD` (`-i`, `-`,
  `-u LD_PRELOAD`) or is looked up without `PATH` (also `-u PATH`, or no
  `PATH` in the caller's environment); and with `-S`. An assignment that
  sets `LD_PRELOAD` for a program, also in the string of `-S`, always brings
  in GNU `env`, also when the caller's own `LD_PRELOAD` is empty or holds no
  glibc library (the musl `env` would hand what it sets to a musl program
  unchecked), and so does a `-S` string that sets it even where `env` only
  prints. Under GNU `env`, a program file without `#!` runs with `sh`, as on
  glibc systems, where the system `env` fails with exit status 126. Any other
  program gets `LD_PRELOAD` without the glibc entries.
  `fexecve()` filters the same way, but it has no path to hand to another
  shell, so a script started through it keeps the system shell and loses the
  glibc entries.
- In the other direction, a glibc program, glibc-compat's bash included,
  gets `LD_PRELOAD` without musl libraries named by their path, which would
  kill it just the same ("invalid ELF header", exit status 127).
- `system()` and `popen()` run the command with that glibc shell.

An entry counts as one C library's when it is a path to an ELF file whose
needs say so: a `DT_NEEDED` on `libc.so` is musl; one on `libc.so.6` or
another glibc library, or on `libstdc++.so.6` (Chimera's musl world uses
LLVM's libc++), or a required `GLIBC_`, `GLIBCXX_`, `CXXABI_` or `GCC_`
symbol version is glibc, and so is a library in glibc-compat's own
directories that says nothing. (`libgcc_s.so.1` says nothing: Chimera has
one for musl as well.) Libraries of the other ELF class never reach musl
programs; leaving out only those does not bring in glibc-compat's shell.
Everything else passes unchanged: bare names (each loader searches only its
own directories), missing files (glibc warns and goes on, musl ignores them)
and, towards glibc programs, paths with tokens such as `$LIB`, which glibc
expands to another file than the literal path that musl opens. An
`LD_PRELOAD` too long to check (over 8 KiB) is passed on as it is.

Nothing can help when a musl program hands a musl library to a glibc one:
musl has no counterpart of `/etc/ld.so.preload`. So never put a musl library
into `LD_PRELOAD` by its plain path. Use its bare name, or a path through a
directory literally named `$LIB` (for example `/usr/local/$LIB/mangohud`
with the glibc build in `/usr/local/lib/x86_64-linux-gnu/mangohud`): glibc
expands the token, musl opens the path as written. A mixed list that reaches
glibc-compat's bash or env loses its musl entries below it. In the same way,
glibc libraries that a glibc program hands to a musl one in its arguments
instead of the environment reach that program's children unchecked. `env`
started by a glibc program is the only such case glibc-compat covers. Not
covered are `sudo VAR=VALUE`, `bwrap --setenv`, `env -P`, a link to `env`
under another name, a musl program that runs `env` itself (such as `nice`,
`timeout` or `xargs` in front of `env LD_PRELOAD=...`), an `LD_PRELOAD`
assignment in the string of `env -S` that is quoted or built from
variables, and a `#!/usr/bin/env` line that sets `LD_PRELOAD` to a glibc
library itself (such a script fails on any musl system).

The library has no dependencies of its own (it binds to the process's
`libc.so.6`), uses only async-signal-safe calls on the exec paths, and stays
inactive in setuid/setgid programs and inside glibc-run. It finds glibc's
exec, spawn and stdio functions past any `LD_PRELOAD` library that exports
a `dlsym` of its own (MangoHud's OpenGL shim does).

Small additions to the runtime files themselves:

- the dconf GSettings backend (`gio/modules/libdconfsettings.so` and
  `libdconf.so.1`), copied from an installed flatpak app because the GNOME
  runtime does not ship it; without it glibc GTK apps ignore the desktop's
  theme and button settings;
- symlinks to the codecs-extra GStreamer plugins in `gstreamer-1.0`, which
  flatpak would add through `GST_PLUGIN_SYSTEM_PATH`;
- the cwd-relative RPATH (`lib/x86_64-linux-gnu`) of three libwoff2 libraries
  is removed, so they never search the current directory;
- `libcrypt.so.1`, 64- and 32-bit, which the runtimes do not have: they only
  ship libxcrypt's `libcrypt.so.2`, which leaves out the API of glibc's old
  libcrypt (`crypt`, `crypt_r`, `encrypt`, `encrypt_r`, `setkey`,
  `setkey_r` and `fcrypt` at version `GLIBC_2.2.5`, `GLIBC_2.0` on i386).
  Programs linked against that library still need it (VMware Workstation,
  the APR that DaVinci Resolve bundles, ...). It is libxcrypt's compatibility
  build (`--enable-obsolete-api=glibc`, hashes `strong,glibc`) from Arch
  Linux's `libxcrypt-compat` and `lib32-libxcrypt-compat` 4.5.2-1, pinned by
  checksum (see `build.sh`); it needs nothing but `libc.so.6`. `build.sh`
  checks that it defines the whole API and binds to the runtime's glibc, and
  installs libxcrypt's license texts in `/usr/lib/glibc-compat/licenses/libxcrypt`;
- `libfuse.so.2`, the library of FUSE 2 (64-bit), which the runtimes do not
  have either. Classic AppImages need it: their runtime (AppImageKit's, which
  electron-builder still uses) is a glibc program that `dlopen()`s it to mount
  the AppImage, and without it fails with "dlopen(): error loading
  libfuse.so.2". It is libfuse 2.9.9 from Arch Linux's `fuse2` 2.9.9-6,
  unmodified and pinned by checksum; it needs nothing but `libc.so.6`. It
  mounts and unmounts through the setuid helper `/usr/bin/fusermount`, which
  Chimera's `fuse` package provides as a link to FUSE 3's `fusermount3` (that
  takes FUSE 2's calls), so classic AppImages need `fuse` installed.
  `build.sh` checks the library's API and helper and that it binds to the
  runtime's glibc, and installs libfuse's license, authors and a notice in
  `/usr/lib/glibc-compat/licenses/fuse2`. Newer AppImages with the static
  runtime use FUSE 3 by themselves and never need it.

The host's `/usr/share` (themes, icons, fonts, X11 and xkb data, ALSA and
PipeWire configuration, GSettings schemas) is shared as is: it is plain data
that both worlds read. GPU discovery works without environment variables:
glibc's EGL reads vendors only from `/usr/lib/x86_64-linux-gnu/GL`, and Vulkan
uses the host's NVIDIA manifest, which names the driver by soname and thus
resolves to the glibc driver (a second manifest would list the GPU twice).

## Why a copy in /opt does not work

1. glibc programs hardcode `/lib64/ld-linux-x86-64.so.2`. Without a loader at
   that exact path the kernel reports `No such file or directory`, wherever
   the libraries are.
2. The glibc loader hardcodes `/etc/ld.so.cache` and its own default library
   directory. Libraries in `/opt` are invisible to it unless
   `LD_LIBRARY_PATH` points there — and that variable is inherited by musl
   children, which then load glibc libraries and crash. A loader taken from a
   non-multiarch distribution is worse: its default directories `/lib64` and
   `/usr/lib64` are musl's `/usr/lib` on Chimera.
3. GLib, GTK, GStreamer, Mesa, WebKit and friends hardcode dozens of module
   and helper paths under the prefix they were built for. A copy in `/opt`
   breaks every one of them.

glibc-compat avoids all three by using a multiarch-built glibc at the paths it
was built for, which a musl system happens to leave empty.

## Safety

- `build.sh` checks the assembled tree against an allowlist of the paths
  above, and that it carries no NVIDIA file. It generates `ld.so.cache` in a
  sandbox that only sees the glibc tree (and fails if the cache references
  anything else), checks the cache with the NVIDIA test tree laid over it as
  well (no entry may disappear, and NVIDIA may only add entries from its own
  directories), and rejects setuid/setgid or group/world-writable files and
  absolute symlinks other than the `/etc/pki` ones.
- `update-nvidia` downloads over HTTPS only (redirects too, without the
  caller's curl configuration) and takes only an installer that matches the
  SHA-256 sum NVIDIA publishes next to it and whose embedded version is the
  driver's. The sum comes from the same server, so it catches damaged
  downloads; that the installer is NVIDIA's rests on HTTPS. The installer is
  checked and unpacked in a directory only root can change, and its
  manifest and license are read as data, whatever kind of archive entry
  holds them. From the manifest it takes only the files of the GL
  extensions, and only entries whose paths are plain names (no `..`), whose
  links stay in their directory, whose modes are 0444, 0644, 0555 or 0755,
  whose destinations are unique and, for the library directories that
  `ld.so.conf.d` puts before the runtime's, whose names are NVIDIA's
  library names; every archive member must be a regular file. It unpacks
  without the owners and modes the archive records (NVIDIA's build user,
  uid 1000, would otherwise own the files), refuses a tree that is not
  root's or holds anything but files, directories and such links, and makes
  the soname links itself after checking every soname (glibc's `ldconfig`
  would make a link wherever a library's soname points). Before it removes
  the previous version it checks that nothing can stop that halfway and that
  the new trees fit in, works next to the destination and moves the result
  into place; it records every path before it creates it, so an interrupted
  run is cleaned up by the next one. It removes only what it recorded, and
  outside its own `nvidia-*` trees only its links into them, the
  directories it made when they are empty and `nvidia.conf` as it wrote it.
  It never replaces a name in the shared `GL` directories that is not a
  leftover link into an `nvidia-*` tree (Mesa's stay), never touches a
  `GL/nvidia-X-Y-Z` or `nvidia.conf` it did not create, and runs one at a
  time under a lock that the kernel drops when the process ends;
  `update-ld-cache` has its own.
- Nothing is installed in `/usr/bin`, `/usr/sbin`, `/usr/share` (except the
  license file of the cports package), `/usr/include` or `/etc/profile.d`;
  no `/etc/ld.so.conf` or environment files (the only loader configuration,
  `/etc/ld.so.preload`, is read by glibc alone; the other file in `/etc` of
  its own, `/etc/glibc-compat/nvidia-installer-dirs`, by `update-nvidia`
  alone); no D-Bus, desktop, udev or polkit files. `update-nvidia` writes
  only below the two `GL` directories
  and `/usr/lib/glibc-compat`, and into `/var/cache/glibc-compat`, where it
  keeps only the installer of the version set up, with its checksum.
- `package-apk.sh` builds the package with `apk mkpkg` and explicit metadata
  only (no automatic `so:` provides that could make apk think a glibc library
  satisfies a musl package), records every file as root:root and refuses to
  keep a package that says otherwise.
- `install.sh` never overwrites an existing path, records every path before it
  creates it (an interrupted installation can still be removed) and keeps the
  manifest if `--uninstall` finds directories that are no longer empty.
- `/usr/lib/glibc-compat/bin/ldconfig` refuses to let root rebuild the system
  cache by accident (that would drop the GPU and 32-bit libraries);
  `update-ld-cache` is the way to rebuild it.

`test/sandbox-check.sh` proves the rules on the live system before anything
is installed (an installed older glibc-compat is hidden in the sandbox, so
only the new build is tested): it overlays the assembled trees (`build/root`, and
`build/root-nvidia` unless `--base-only`) on `/usr` and `/etc` inside a
bubblewrap sandbox, first rebuilds `ld.so.cache` there with `update-ld-cache`
as apk's trigger would (the result must match the cache `build.sh`
verified), and checks that musl programs (shells, python, apk, clang,
pkg-config, the desktop) resolve exactly the same libraries as without it,
and that glibc programs resolve and run natively: GIO, GSettings with dconf,
fontconfig, OpenSSL and p11-kit trust, Vulkan, locales, the old libcrypt API
of `libcrypt.so.1` in both ABIs (`test/libcrypt-check.c`, known answers),
`libfuse.so.2` (loads, is FUSE 2.9, names `/usr/bin/fusermount` as its
helper, which has to be the setuid `fusermount3`) and the private tools.
`--apps` adds a 30-second GUI smoke test of a glibc GUI program, ideally a
WebKit-based one. Which program, and which extra musl and glibc programs to
check on a given machine, is set in `test/local.conf`, which git ignores (the
variables are described at the top of `test/sandbox-check.sh`).
`--appimage=FILE` mounts a classic AppImage with the tree's `libfuse.so.2`,
checks that its runtime loaded that very file, and unmounts it again
(`test/appimage-mount.py`, which gives up after a minute and cleans up
whatever happens). This runs outside the sandbox, because FUSE needs the
setuid `fusermount3`, so glibc-compat has to be installed already.

`test/apk-check.sh` installs, upgrades and removes the package with apk in a
throwaway root (a user namespace, no real root needed). A dummy package
stands in for the host's NVIDIA driver package, and NVIDIA's installer from
`build/downloads` is put into the root's download cache. It checks that the
trigger sets up and removes NVIDIA's userspace as the driver package comes
and goes, keeps `ld.so.cache` right in every step, and that removing the
package leaves nothing behind. Given older glibc-compat packages (also
`glibc-compat` with `glibc-compat-nvidia` of the development builds), it
checks the upgrade from them.

`test/nvidia-check.sh` runs `update-nvidia` on a scratch copy of the tree
with NVIDIA's installer and compares the result with `build/root-nvidia`,
the same driver from the flatpak extensions: the same libraries and files
with the same content, the manifests linked, a second run changing nothing,
and `--remove` restoring the `GL` directories exactly. Then it puts
`update-nvidia` through what can go wrong: an interrupted run, a record
without its version, leftover links into another driver version, several
driver versions in `/usr/lib`, a held lock, a stale work directory, a
directory in the way of a driver update, a foreign file in the installed
tree, a shared `GL` directory that is a symlink, a changed `nvidia.conf`
and an unwritable `GL` directory (in each the old version must stay and
the run must say so), the update itself, the 32-bit part coming and going,
a damaged record, files changed after the setup, the download cache
without a driver, and crafted installers: paths with `..`, unsafe links,
mode 0777, a destination listed twice, a member that is a symlink, a
library that is not NVIDIA's, a manifest that is a FIFO, sonames with `..`
or of another library (built with clang), and an acceptable 64-bit-only
one whose LICENSE is a symlink. None of the refused ones may change
anything.

## Requirements

- x86_64, a musl system with `/lib -> usr/lib` and `/lib64 -> lib`
  (Chimera Linux), bubblewrap >= 0.11 (overlay options; not setuid),
  apk-tools 3 (packages and `test/apk-check.sh`), flatpak, `readelf`, `clang` and
  `ld.lld` (they build the handoff library for both ABIs without a glibc
  SDK), `sha256sum`, a `tar` that reads `.tar.zst` (bsdtar, or GNU tar with
  zstd), and `patchelf` (optional; see the RPATH note above).
- `curl` and access to `archive.archlinux.org` for the first build: it
  downloads the two libxcrypt-compat packages and `fuse2` into
  `build/downloads`, where they stay for later builds. Packages with the right
  checksum put there by hand are used without a download.
- Installed flatpak runtimes (for your user or system-wide):
  `org.gnome.Platform`, the matching `org.freedesktop.Platform.GL.default`
  branch; for 32-bit programs `org.freedesktop.Platform.Compat.i386` and
  `...GL32.default` (preferably the branch the GL extension uses). Only for
  the NVIDIA tests: `org.freedesktop.Platform.GL.nvidia-X-Y-Z` and
  `...GL32.nvidia-X-Y-Z` matching the loaded kernel module, and NVIDIA's
  installer of that version with its `.sha256sum` in `build/downloads`.
- Optional: `org.gnome.Platform.Locale` (your languages),
  any flatpak app that bundles a glibc `libdconfsettings.so` (for example
  `ca.desrt.dconf-editor`), `org.freedesktop.Platform.VAAPI.nvidia`,
  `org.freedesktop.Platform.codecs-extra`.

## Usage

```sh
./build.sh                         # assemble build/root (+ the NVIDIA test tree), as your user
test/sandbox-check.sh              # verify it on the live system (host shell)
./package-apk.sh                   # Chimera: build the package in build/
test/apk-check.sh                  # optional: try the package with apk (host shell)
test/nvidia-check.sh               # optional: update-nvidia against the flatpak NVIDIA extensions
./cports-sources.sh --cports=DIR   # or: sources for the cports template (below)
```

`./package-apk.sh` writes `build/glibc-compat-<version>-r<release>.apk`,
where the release is the `pkgrel` of `cports/user/glibc-compat/template.py`.
It does not overwrite an existing package of that version: a changed
package needs a higher `pkgrel`, or apk would not install it over the old
one.

`build/root` is the same on every machine with the same flatpak runtimes,
so the package built on an NVIDIA machine also serves machines with Intel
or AMD GPUs. Each build removes the package left in `build/`; move it
elsewhere to keep it.

Before installing or removing, quit every application that runs through
glibc-run (an older namespace-based launcher): a running glibc-run namespace
would see `/usr/lib` change underneath it. Then, as root:

```sh
apk add --allow-untrusted glibc-compat-<version>-r<release>.apk
apk del glibc-compat
```

On a machine with NVIDIA's driver the installation takes NVIDIA's installer
from the cache, a listed directory or a download (see "NVIDIA" above), and
so does every driver update.

Versions start over at 0.0.1 with the published packages. The earlier
development builds (0.1.0 to 0.2.4) compare as newer, so apk never replaces
them by itself: install the new package explicitly, with `apk add` of the
file or `apk add 'glibc-compat=<version>'` from a repository (apk then
downgrades by version number), and remove the old builds from any local
repository. Packages that require one of those versions
(`glibc-compat>=0.2.3`, say) have to be rebuilt with a dependency the new
versions satisfy first. Where the development builds' `glibc-compat-nvidia`
is installed, remove it in the same transaction:

```sh
apk add --allow-untrusted glibc-compat-<version>-r<release>.apk '!glibc-compat-nvidia'
```

### As a cports template

The package can also be built by cbuild from the template in
`cports/user/glibc-compat` of this repository, copied into `user/` of a
cports checkout, so that other templates can depend on glibc-compat. The
tree cannot be downloaded, so `./cports-sources.sh --cports=DIR` packs
`build/root` into the source cache of that checkout
(`sources/glibc-compat-<version>/`) and prints the `pkgver` and `sha256` to
put into the template. Then, in the checkout:

```sh
./cbuild pkg user/glibc-compat
```

The template needs two options that cports' lint does not know by itself:
`!lintlibexec` and `!lintliblocale` let a package ship `/usr/libexec` and
`/usr/lib/locale`, which Chimera forbids but the glibc runtime hardcodes;
they come with a small change to `src/cbuild/core/template.py` and
`src/cbuild/hooks/pkg/098_lint.py` (`cports/cbuild-lint-libexec-locale.patch`;
`git apply` it in the checkout). The package lands in `packages/user` and is
signed with the cbuild key:

```sh
apk add --repository DIR/packages/user glibc-compat
```

cbuild builds packages without install scripts other than triggers (a
policy of Chimera's), so the cports package lacks the pre-deinstall script:
before `apk del glibc-compat`, run
`/usr/lib/glibc-compat/libexec/update-nvidia --remove` as root, or NVIDIA's
userspace (about 1 GB) and the cached installer (about 525 MB) stay behind,
and with the package goes the `update-nvidia` that could remove them. The
package of `./package-apk.sh` has the script. While packages of the development builds' `glibc-compat-nvidia`
in `packages/user` require `glibc-compat-runtime`, which glibc-compat no
longer provides, cbuild keeps the new package staged in `pkgstage/user`;
remove those packages (and the `user/glibc-compat-nvidia` template) from the
checkout to let it through.

Without apk (other musl systems):

```sh
./install.sh --prefix=/usr --dry-run    # conflict check only
doas ./install.sh --prefix=/usr         # install
doas ./install.sh --prefix=/usr --uninstall
```

`install.sh` runs `update-nvidia` after the installation. Without apk
there is no trigger: run `update-nvidia` as root again after every NVIDIA
driver update. `--uninstall` removes what `update-nvidia` set up, too.

`install.sh` supports only `--prefix=/usr`: glibc binaries and the glibc
loader hardcode `/lib64`, `/usr/lib/x86_64-linux-gnu`, `/usr/libexec` and
`/etc/ld.so.cache`, so any other prefix (including `~/.local`) cannot work.
This is a deliberate exception to the usual prefix convention; `--destdir`
stages the tree elsewhere for inspection or packaging.

## Behaviour changes to expect

- **Locales:** glibc programs now find your locale (e.g. `pl_PL.UTF-8`) and
  use its translations and number format (decimal comma). A program that
  assumes C number formatting after `setlocale()` may misbehave; start it with
  `LC_NUMERIC=C` in that case.
- **The shell of glibc programs:** `system()` and `popen()` of glibc
  programs run glibc bash (as POSIX `sh`) instead of the system `/bin/sh`,
  and so do `/bin/sh` (or `bash`) and `#!/bin/sh` scripts that a glibc
  program starts while glibc libraries are in `LD_PRELOAD` (see the handoff
  above). The installed `/bin/sh` stays musl. `LD_LIBRARY_PATH` is passed
  on unchanged.
- **env started by glibc programs:** while glibc libraries are in
  `LD_PRELOAD`, `env` that runs a program is usually GNU `env` (see the
  handoff above for when). Its error messages and `-v` output read
  differently from the system `env`'s. For launcher lines, what it runs and
  its exit status do not change. One difference remains: a program file
  without `#!` runs with `sh`, as on glibc systems.
- **AddressSanitizer:** glibc programs built with gcc's dynamic ASan runtime
  refuse to start when another library is preloaded before it, which
  `/etc/ld.so.preload` does. Run them with
  `ASAN_OPTIONS=verify_asan_link_order=0`.
- **glibc-run sessions** started after the installation see the new
  directories too (its loader searches `/usr/lib/x86_64-linux-gnu` by
  default, and the locales and `/etc/pki` links become visible). They keep
  working, but behave like native glibc programs in these respects.
  glibc-run copies the host's `/etc` into its namespace, so its runtime must
  shadow `/etc/ld.so.preload` with an empty file, or every program in it
  reports that the handoff library cannot be preloaded. glibc-run's
  `setup-runtime.sh` creates that file; for an existing runtime:
  `: > ~/.glibc-run/runtime/etc/ld.so.preload`.
- **NVIDIA:** installing glibc-compat and every update of the NVIDIA driver
  package download NVIDIA's installer (about 525 MB) during the apk
  transaction, unless `update-nvidia` finds it first (see "NVIDIA"). The
  cache then keeps it, about 525 MB on disk.
  glibc programs get the new driver version at the same time as the host's
  userspace, so both need the reboot into the new kernel module.
- **apk audit** lists `/usr/lib/glibc-compat/ld.so.cache` as changed (the
  trigger rebuilt it on purpose) and, with `--system`, NVIDIA's userspace
  as files that no package owns (`update-nvidia` set them up).

## Steam

Steam's own client and games run in its pressure-vessel containers; only
its launcher scripts run on the host. Start it with `/usr/lib/glibc-compat/bin`
first in `PATH` (pressure-vessel takes `ldconfig` from there, and Steam's
scripts need the GNU `getopt`, `realpath`, `tar` and `grep`) and with
`VALVE_SKIP_RUNTIME_SAFETY=1` for SteamVR (the legacy scout runtime decides
between its own and the host's libraries from `/sbin/ldconfig -XNv`, which
is musl's no-op on this host). The overlay's `LD_PRELOAD` reaches the games
through the handoff library.

With Mesa (Intel, AMD), also point Vulkan at the glibc drivers.
pressure-vessel looks for Vulkan drivers only in the standard directories,
which list the host's musl Mesa, and a glibc container cannot load that.
NVIDIA works without this, because its manifest names the driver by
soname, which resolves to the glibc build. For Intel:

```sh
VK_DRIVER_FILES=/usr/lib/x86_64-linux-gnu/GL/vulkan/icd.d/intel_icd.x86_64.json:/usr/lib/x86_64-linux-gnu/GL/vulkan/icd.d/intel_hasvk_icd.x86_64.json:/usr/lib/i386-linux-gnu/GL/vulkan/icd.d/intel_icd.i686.json:/usr/lib/i386-linux-gnu/GL/vulkan/icd.d/intel_hasvk_icd.i686.json
```

For AMD use `radeon_icd.x86_64.json` and `radeon_icd.i686.json`. Set it for
Steam only: musl programs that inherit it find no Vulkan driver.

## Licensing

Copyright (C) 2026 JOCKER3201. The scripts and the handoff library in this
repository are free software: you can redistribute them and/or modify them
under the terms of the GNU General Public License as published by the Free
Software Foundation, either version 2 of the License, or (at your option)
any later version (GPL-2.0-or-later; the text is in `LICENSE`). They come
without any warranty; see the license for details.

glibc-compat installs the license texts of what it contains: the GNOME
Platform's and the freedesktop SDK's in
`/usr/lib/glibc-compat/licenses/runtime`, libxcrypt's and libfuse's next to
it, and those of the GL extensions and codecs-extra in their own
`share/licenses` directories. The assembled tree and the package contain
third-party software from the flatpak runtimes: glibc and libraries under
LGPL/GPL and other free licenses (plus the codecs of codecs-extra, if
installed, and libxcrypt's `libcrypt.so.1` from Arch Linux,
LGPL-2.1-or-later with BSD-style and public-domain parts, whose license
texts `files/libxcrypt` holds, and libfuse's `libfuse.so.2` from Arch Linux,
LGPL-2.1, whose license, authors and notice `files/fuse2` holds). Whoever
passes the package on has to make the corresponding sources available as
those licenses require.

The package contains no NVIDIA file. `update-nvidia` downloads NVIDIA's
installer from NVIDIA on the machine that uses it and installs NVIDIA's
files unmodified; they come under NVIDIA's license, which the installer
carries and `update-nvidia` keeps in `/usr/lib/glibc-compat/nvidia/LICENSE`.
