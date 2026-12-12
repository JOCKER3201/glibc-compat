# LD_PRELOAD handoff: known gaps

Status: **fixed in glibc-compat 0.2.1** (2026-11-19); see "Resolution"
below. The G1 fix of 0.2.1 broke launchers that pass `LD_PRELOAD` on through
env; that is fixed in 0.2.2 (see "Regression after 0.2.1"). Found on
2026-11-19 against glibc-compat 0.2.0, while checking
whether a musl build of MangoHud can coexist with the glibc build. Every gap
below was reproduced on the live system; the script is in the appendix. G5
was added later the same day and is the most severe.

## Resolution (0.2.1)

- **G5:** `resolve()` takes `dlsym` itself from glibc with
  `dlvsym(RTLD_NEXT, "dlsym", "GLIBC_2.34")` and looks up the real functions
  through it, so a `dlsym` exported by an `LD_PRELOAD` library is never
  called. Checked with MangoHud's shim from the Flathub extension (25.08) and
  with `test/dlsym-forwarder.c`, which does the same: glibc bash execs a
  child, `realpath` closes stdout, and Python's `system()`, `posix_spawn()`
  and `popen()` all return at once. The library without this fix (the same
  `resolve()` as 0.2.0) hangs in the same test. Not covered: a library that
  also exports `dlvsym` and answers a
  lookup of `dlsym` with its own (none is known).
- **G1:** glibc-compat's shell gets `LD_PRELOAD` without musl entries. It
  takes over only when glibc libraries had to be left out for the musl
  target; an entry of the wrong ELF class alone leaves the system shell in
  place.
- **G2:** `elf_inspect()` reads every `DT_NEEDED` entry (in chunks, without
  a count limit) and the `DT_VERNEED` chain. glibc means a glibc soname
  (`libc.so.6`, the loaders, `libm.so.6`, `libpthread.so.0`, `libdl.so.2`,
  `librt.so.1`, `libutil.so.1`, `libresolv.so.2`, `libanl.so.1`,
  `libnsl.so.1`, `libmvec.so.1`, `libBrokenLocale.so.1`), `libstdc++.so.6`,
  or a needed `GLIBC_`, `GLIBCXX_`, `CXXABI_` or `GCC_` version; a direct
  need of musl's `libc.so` wins. `libgcc_s.so.1` is no signal: Chimera has a
  musl one.
- **G3:** glibc and static targets get `LD_PRELOAD` without musl entries on
  every path (exec, `posix_spawn`, the shell of `system()` and `popen()`).
  The musl-to-glibc direction cannot be fixed; the README documents the
  bare-name and `$LIB` convention.
- **G4:** `test/sandbox-check.sh` checks every row of the table below and
  observes what the child actually gets (its `LD_PRELOAD`, not only its exit
  status). It also checks POSIX mode of the replacement `sh` under another
  `argv[0]`, the system shell kept for wrong-class-only lists, and execvp's
  `/bin/sh` fallback with an `LD_PRELOAD` too long to filter. Each check was
  run against the old library too and fails there.

Fixed in the same pass, from a review: glibc-compat's `sh` in place of
`/bin/sh` runs with `-o posix` (bash goes by `argv[0]` otherwise); `popen()`
works out its shell's environment before it claims a slot (the checks hit
cancellation points); execvp's `/bin/sh` fallback also applies when
`LD_PRELOAD` is too long to filter.

Line numbers in the G sections below refer to `preload/glibc-compat-preload.c`
as of 2026-11-18 (1372 lines). The file has grown since (0.2.1, 0.2.2), so
search by function name.

## Regression after 0.2.1: env (fixed in 0.2.2)

Found on 2026-11-19 at 15:13 on the live system. Cyberpunk 2077, started from
Steam with the launch option `PROTON_LOG=1 ~/.bin/cyberpunk2077 %command%`,
exited at once with status 127; Steam's console log has the musl loader's
"Error relocating .../steamrt64/gameoverlayrenderer.so: dlvsym: symbol not
found". With `LD_PRELOAD=""` in front it started. Under 0.2.0 the same
launch option worked (last at 11:08 that day).

The chain: Steam runs `/bin/sh -c` with its overlay in `LD_PRELOAD`;
glibc-compat's sh takes over and, since the G1 fix, keeps the overlay from
there on (0.2.0 dropped it at this point). `~/.bin/cyberpunk2077`
(`#!/bin/bash`) runs under the glibc bash, and so does `mangohud`
(`#!/bin/sh`), which ends in `exec env MANGOHUD=1 LD_PRELOAD="${LD_PRELOAD}"
"$@"`. env is a musl program: the handoff library filters env's own
environment, but env sets `LD_PRELOAD` again from its arguments, overlay
included, and runs `~/.bin/modules/wayland` (`#!/bin/bash`) with the musl
bash, which dies of the overlay. gamemoderun ends in the same kind of
`exec env LD_PRELOAD=...` line.

Fix: env that runs a program is replaced the way the shell is, by
glibc-compat's GNU env (`/usr/lib/glibc-compat/libexec/env`, from the GNOME
runtime), when glibc libraries would otherwise have to be left out for it.
The handoff library in that env then filters for the program env runs. The
system env is recognised under any of its paths: `/usr/sbin/env` and
`/sbin/env`, as Chimera merges them into `/usr/bin`, and other paths whose
last component is `env` by the file itself (`statx`). The same now goes for
`/bin/sh` and `/bin/bash`, also as `#!` interpreters, and for
`#!/usr/sbin/env bash` and the like when glibc-compat's shell is chosen.

GNU env stands in only where both implementations behave alike, so that for
launcher lines (assignments, `-u`, `-C`, `-v`, then a program) env has the
same effect and exit status whatever `LD_PRELOAD` holds; its messages and
`-v` output differ. The system env stays when it only prints the
environment (GNU env 9.12 shell-quotes names and values with special
characters). It also stays with an option or value only one of them takes:
`-P`, `-a` and the long options, an assignment without a name, and `-u` with
an empty name or one with `=`. The chimerautils env rejects `-L` and `-U`
although its usage lists them. It stays when the program gets no
`LD_PRELOAD` (`-i`, `-`, `-u LD_PRELOAD`) or is looked up without `PATH`
(also `-u PATH`, or no `PATH` in the caller's environment; musl also
searches `/usr/local/bin`), and with `-S`, whose string the two do not split
quite alike. As in both implementations, a lone `-` ends the options, also
right after `--`. An assignment that sets `LD_PRELOAD` for a program, in the
arguments or in the string of `-S`, always brings in GNU env: the system env
would hand what it sets to a musl program unchecked. Remaining differences:
a `-S` string that sets `LD_PRELOAD` goes to GNU env also when env only
prints or rejects the string (exit status 125 instead of 1), and under GNU
env a program file without `#!` runs with `sh`, as on glibc systems, where
the system env fails with exit status 126.

Checked by reproducing the launch chain in a sandbox with the real overlay.
0.2.1 gives the same errors as Steam's log. 0.2.0 starts the game, but the
overlay never reaches it. 0.2.2 starts it, and the glibc programs at the end
get both the overlay and MangoHud's shim. All 63 Steam launch options on the
machine (8 of them empty; 42 distinct) were run in a read-only sandbox with
the overlay and without `LD_PRELOAD=""`. 11 of them fail under 0.2.1 with the
loader error, plus `mangohud gamemoderun` when a stand-in replaces the
uninstalled gamemoderun, and all of them work under 0.2.2. None works under
0.2.1 and fails under 0.2.2. New checks in `test/sandbox-check.sh` cover
this, with `test/dlsym-forwarder.c` standing in for the overlay (it also
exports `dlsym` and needs `dlvsym`), and they check which env runs, and with
what exit status, case by case.

Still open: glibc libraries that a glibc program hands to a musl one in its
arguments by other means. These are `sudo VAR=VALUE`, `bwrap --setenv`,
`env -P`, a link to env under another name, a musl program that runs env
itself (such as `nice`, `timeout` or `xargs` in front of
`env LD_PRELOAD=...`), an `LD_PRELOAD` assignment in the string of `env -S`
that is quoted or built from variables, and a `#!/usr/bin/env` line that
sets `LD_PRELOAD` to a glibc library itself (such a script fails on any musl
system). A mixed `LD_PRELOAD` that reaches glibc-compat's env loses its musl
entries below it, as it already did with glibc-compat's bash.

## Ground rules the handoff library works with

These were verified on this machine and explain why each gap is fatal rather
than cosmetic:

- An `LD_PRELOAD` entry that names the **other** C library's library by an
  absolute path kills the process at startup, exit status 127, in both
  directions:
  - glibc loading a musl library resolves its `DT_NEEDED` `libc.so` (musl's
    soname) to the GNU ld script `/usr/lib/x86_64-linux-gnu/libc.so` and stops
    with `invalid ELF header`;
  - musl loading a glibc library fails on glibc-only symbols
    (`__snprintf_chk`, `__isoc23_*`, ...) or on missing glibc-world libraries
    (`libstdc++.so.6`, `libgcc_s.so.1`).
- A nonexistent entry is harmless: musl ignores it silently, glibc prints
  `ERROR: ld.so: object '...' from LD_PRELOAD cannot be preloaded (cannot open
  shared object file): ignored.` and continues.
- glibc expands `$LIB` to `lib/x86_64-linux-gnu` (64-bit) or
  `lib/i386-linux-gnu` (32-bit); musl never expands it and opens the path
  literally.
- The handoff library is loaded only into glibc processes (through
  `/etc/ld.so.preload`), so it can act only when a **glibc** process starts a
  program. Nothing on the musl side can filter anything.

## Summary

| ID | Gap | Effect | Severity |
|----|-----|--------|----------|
| G5 | The real functions are looked up through an **interposable `dlsym`** | with any `LD_PRELOAD` library that exports `dlsym` (MangoHud's GL shim), every glibc program loops forever or crashes on exec, spawn, `system`, `popen` and `fclose` | **high** |
| G1 | A `#!/bin/sh` script run by glibc-compat's shell gets the **unfiltered** environment | the glibc shell dies (127) when `LD_PRELOAD` also holds a musl library path | medium |
| G2 | glibc libraries are recognised only by a **direct** `DT_NEEDED` on `libc.so.6` or a glibc loader | a musl child dies (127) when it receives a glibc library that reaches libc indirectly | medium |
| G3 | musl entries reach glibc children unfiltered (the `T_PASS` path) | a glibc child dies (127) | low (design) |
| G4 | the test suite covers none of the entry kinds above | regressions go unnoticed | - |

G1 to G3 have no known trigger on this machine today. Steam's overlay entries
are glibc libraries that link `libc.so.6` directly. The MangoHud dual install
(`~/.git/mangohud-dual`) puts its musl library behind a `$LIB` path, which
stays harmless in all three cases. These three were reproduced synthetically.

G5 has a real trigger: MangoHud's OpenGL shim in `LD_PRELOAD`, as set by
`mangohud %command%` in Steam launch options. It is masked today only because
the installed `/usr/bin/mangohud` names a shim path that does not exist. The
MangoHud dual install keeps the glibc OpenGL preload switched off until a
probe at install time shows that G5 is fixed.

## G5: the real functions are looked up through an interposable `dlsym`

**Where.** `resolve()`: every `real_*` pointer comes from
`dlsym(RTLD_NEXT_, "...")`. This is unchanged in the 12:20 working copy.

**Mechanism.**
1. The preload library's reference to `dlsym` binds to the first definition
   in the global lookup scope.
2. Objects from `LD_PRELOAD` come before those from `/etc/ld.so.preload`, so
   any `LD_PRELOAD` library that exports its own `dlsym` receives the call.
3. MangoHud's GL shim (`libMangoHud_shim.so`) is such a library. This was
   checked in v0.8.4 and in git commit 060f935e of 2026-11-06; the source
   says "RTLD_NEXT is still broken" in both. The shim forwards the call to
   the real `dlsym` from inside itself.
4. glibc computes `RTLD_NEXT` from the caller's return address. The lookup
   therefore starts after the shim, and the next object defining `execve`,
   `fclose`, ... is `libglibc-compat-preload.so` itself.

Every `real_*` pointer then points back at the library's own wrapper. The
pass-through paths call `real_*` too, so the state of the handoff makes no
difference:
- `exec*`, `posix_spawn*`, `system()` and `popen()` recurse endlessly
  (`compat_execve` calling itself). A gdb backtrace showed 4600 frames before
  SIGSEGV; in other runs the process simply hangs.
- `fclose()` loops forever, for example at exit in GNU tools that close
  stdout through gnulib's `close_stdout` (`grep`, `tar`, `realpath`).

**Evidence** (shim: the Flathub extension
`org.freedesktop.Platform.VulkanLayer.MangoHud` 25.08, MangoHud v0.8.4, at
`~/.local/share/flatpak/runtime/org.freedesktop.Platform.VulkanLayer.MangoHud/x86_64/25.08/active/files/lib/x86_64-linux-gnu/libMangoHud_shim.so`,
or its copy in `~/.git/mangohud-dual/build/stage/glibc/`):

```
$ LD_DEBUG=bindings LD_PRELOAD=$SHIM /usr/lib/glibc-compat/bin/getopt --version 2>&1 | grep "normal symbol .dlsym"
binding file /usr/lib/x86_64-linux-gnu/libglibc-compat-preload.so [0] to .../libMangoHud_shim.so [0]: normal symbol `dlsym'
$ timeout 5 env LD_PRELOAD=$SHIM /usr/lib/glibc-compat/bin/realpath /usr; echo $?
124
$ env LD_PRELOAD=$SHIM /usr/lib/glibc-compat/libexec/bash -c /usr/bin/true
(never returns; had to be killed)
```

Control: with `/usr/lib/x86_64-linux-gnu/libz.so.1` as the preload, the
same commands return at once with exit status 0.

**Impact.** Steam launch options run on the host. `steam-launch-wrapper`
(64-bit glibc) and `reaper` (32-bit glibc) inherit the wrapper's `LD_PRELOAD`
and exec the next stage. With a working glibc shim path no game would start.
Any other hook library that exports `dlsym` and forwards `RTLD_NEXT` from its
own position triggers the same loop.

**Fix direction.** Look up the real `dlsym` without going through the global
scope, then call it with `RTLD_NEXT` from inside the library:

```c
typedef void *dlsym_fn(void *, const char *);
extern void *dlvsym(void *, const char *, const char *);

dlsym_fn *real_dlsym = (dlsym_fn *)dlvsym(RTLD_NEXT_, "dlsym", "GLIBC_2.34");
if (!real_dlsym)
    real_dlsym = dlsym; /* previous behaviour as a fallback */
real_execve = (exec_fn *)real_dlsym(RTLD_NEXT_, "execve");
/* ... the same for the other real_* pointers ... */
```

- Both glibc-compat C libraries define `dlsym@@GLIBC_2.34` and
  `dlvsym@@GLIBC_2.34` (2.44 for x86_64, 2.42 for i386; checked with
  `readelf --dyn-syms`).
- MangoHud does not export `dlvsym` (checked), and hook libraries rarely do.
  `RTLD_NEXT` in the `dlvsym` call is relative to
  `libglibc-compat-preload.so`, so earlier `LD_PRELOAD` objects are skipped,
  as intended.
- glibc derives the starting point of the second call from its return
  address, which lies inside `libglibc-compat-preload.so`. `real_execve` and
  the others therefore resolve to the next definition after the preload
  library, normally `libc.so.6`, as intended.
- An alternative, `dlopen("libc.so.6", RTLD_NOLOAD)` plus `dlsym(handle,
  ...)`, does not depend on the caller. It would, however, also skip
  legitimate interposers that come after the preload library, so the
  `RTLD_NEXT` form is preferable.

**Test.** Preload a library that exports `dlsym` and forwards it from its own
position (MangoHud's shim above, or a small test library doing the same).
Then check that `glibc bash -c /usr/bin/true` and `realpath /usr` return 0
within a timeout. The test must use `timeout`, because the failure mode is a
hang.

## G1: a script run by the glibc shell gets the unfiltered environment

**Where.** `compat_execve()`, `preload/glibc-compat-preload.c:771-772`:

```c
    if (dropped && (via_sh || may_exec(path)))
        real_execve(kind == T_SH_SCRIPT ? GLIBC_COMPAT_SH : GLIBC_COMPAT_BASH, nargv, envp);
```

`envp` is the original environment. The filtered one (`clean`, built at
lines 759-764) is used only for musl targets and for the fallback paths. When
`LD_PRELOAD` holds at least one glibc entry (so `dropped > 0`) **and** a musl
library given by an absolute path, glibc-compat's shell (a glibc program)
loads the musl library and dies before `main()`.

**Reproduction** (case "G1" in the appendix): a glibc bash without
`LD_PRELOAD` runs
`LD_PRELOAD=/usr/lib/x86_64-linux-gnu/libz.so.1:/usr/lib/libz.so.1 ./child-script.sh`:

```
/bin/sh: error while loading shared libraries: /usr/lib/x86_64-linux-gnu/libc.so: invalid ELF header
exit=127
```

Controls: the musl entry alone, and the glibc entry alone, both run the script
(exit 0).

**Fix directions.**

1. Hand the glibc shell an environment without the entries glibc cannot load.
   This needs the inverse of `glibc_only_entry()`: an ELF that opens, has the
   right class and lists musl's `libc.so` (that exact name) in `DT_NEEDED`
   (see G2 for a more robust signal).
2. Optionally keep those musl entries for the shell's musl grandchildren. For
   example, stash them in a private variable (such as
   `GLIBC_COMPAT_MUSL_PRELOAD`) that the handoff library inside the shell
   re-appends when it starts a `T_FOREIGN` program, and strips for glibc
   programs. Without this step, the musl entries are simply lost below the
   shell, which is still better than a dead shell.

Keep the exec path async-signal-safe and allocation-free (fixed buffers, as
today).

## G2: glibc libraries that reach libc only indirectly are not recognised

**Where.** `is_glibc_soname()`, lines 327-331, and the `DT_NEEDED` scan in
`elf_inspect()`, lines 428-438, used by `glibc_only_entry()` at line 648:

```c
static int is_glibc_soname(const char *name)
{
    return s_eq(name, "libc.so.6") || s_eq(name, "ld-linux-x86-64.so.2") ||
           s_eq(name, "ld-linux.so.2");
}
```

A glibc library whose `DT_NEEDED` list names only, say, `libstdc++.so.6` or
`libm.so.6` is classified as "not glibc". It is therefore passed to musl
children, which die. The installed runtime has such libraries, for example
`/usr/lib/x86_64-linux-gnu/libabsl_log_severity.so.2608.0.0` (needs only
`libstdc++.so.6`) and `libabsl_exponential_biased.so.2608.0.0` (needs only
`libm.so.6`).

**Reproduction** (case "G2"): a glibc bash runs
`LD_PRELOAD=/usr/lib/x86_64-linux-gnu/libabsl_log_severity.so.2608.0.0 /usr/bin/true`:

```
Error loading shared library libstdc++.so.6: No such file or directory (needed by /usr/lib/x86_64-linux-gnu/libabsl_log_severity.so.2608.0.0)
Error relocating /usr/lib/x86_64-linux-gnu/libabsl_log_severity.so.2608.0.0: _ZNSolsEi: symbol not found
Error relocating ...: _ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_PKS3_l: symbol not found
exit=127
```

Control: `/usr/lib/x86_64-linux-gnu/libz.so.1`, which links `libc.so.6`
directly, is dropped as intended and the musl child runs (exit 0).

**Fix directions.**

1. Widen the soname set to the glibc and GNU toolchain libraries: `libc.so.6`,
   `libm.so.6`, `libpthread.so.0`, `libdl.so.2`, `librt.so.1`,
   `libutil.so.1`, `libresolv.so.2`, `libanl.so.1`, `libstdc++.so.6`,
   `libgcc_s.so.1`, and the loaders. Note that musl maps `libc.*`, `libm.*`,
   `libdl.*`, `libpthread.*`, `librt.*`, `libutil.*` and `libxnet.*` to
   itself, so a library that needs only `libm.so.6` may occasionally load,
   but nothing guarantees it (glibc-only versioned symbols).
2. More robust: read `DT_VERNEED` / `DT_VERNEEDNUM` (the `.gnu.version_r`
   chain of `Elf*_Verneed` / `Elf*_Vernaux`, names in `DT_STRTAB`). Treat any
   version name starting with `GLIBC_`, `GLIBCXX_`, `CXXABI_` or `GCC_` as
   glibc. Objects linked against musl and LLVM's libc++ carry none of these.
   This fits the existing `pread`-based reader without allocation.
3. Mind the current limits while there: only the first `MAX_NEEDED` (32)
   `DT_NEEDED` entries are read, and names are read into a 32-byte buffer.

Libraries without any `DT_NEEDED` (pure data libraries) are harmless to keep.

## G3: musl entries reach glibc children unfiltered

**Where.** `compat_execve()`, lines 746-749: a `T_PASS` target (a glibc or
static program) is executed with the original `envp`; only `T_FOREIGN`
targets get the filtered environment (line 765-766).

**Reproduction** (case "G3"): a glibc bash runs
`LD_PRELOAD=/usr/lib/libz.so.1 /usr/lib/glibc-compat/bin/getopt --version`:

```
/usr/lib/glibc-compat/bin/getopt: error while loading shared libraries: /usr/lib/x86_64-linux-gnu/libc.so: invalid ELF header
exit=127
```

**Scope.** The handoff library can only help when a glibc parent builds such
an environment for a child (a parent that had the entry in its own
`LD_PRELOAD` would already be dead). The common case is a musl parent, for
example a `#!/bin/sh` wrapper run by musl `sh` or musl `env`, handing a musl
path to a glibc program. That case cannot be fixed here, because musl has no
equivalent of `/etc/ld.so.preload`.

**Fix directions.**

1. Filter the musl-only entries (the classifier from G1) on the `T_PASS`
   path too. This is cheap and covers glibc-to-glibc launches.
2. Document the convention in the README section "Handing over from glibc to
   musl": never put a musl library into `LD_PRELOAD` by a plain absolute
   path. Use either a bare file name (each loader searches only its own
   directories), or a path containing `$LIB` (glibc expands it, musl opens it
   literally), with the musl file in a directory literally named `$LIB`. The
   MangoHud dual install in `~/.git/mangohud-dual` relies on the `$LIB` form.

## G4: missing tests

`test/sandbox-check.sh` (around lines 378-446) covers glibc entries (64- and
32-bit, like Steam's overlay) passed to `#!/bin/sh` scripts, musl children
started through `exec`, `posix_spawn` and `posix_spawnp`, and
`#!/usr/bin/env bash` scripts. Nothing covers the following; each row should
become a `pass`/`fail` check in the same style:

| LD_PRELOAD | child | expected |
|---|---|---|
| glibc lib + musl lib (absolute) | `#!/bin/sh` script | script runs (G1) |
| indirect glibc lib (`libabsl_log_severity`) | musl program | dropped, child runs (G2) |
| musl lib (absolute) | glibc program | dropped or documented (G3) |
| `$LIB` path to a musl file in a literal `$LIB` directory | glibc program | warning only, runs |
| same | musl program | the literal file is mapped |
| bare name (`libz.so.1`) | musl and glibc programs | each loads its own library |
| nonexistent absolute path | musl and glibc programs | runs (musl silent, glibc warns) |
| 32-bit library of either libc | 64-bit musl program | dropped |
| a library exporting `dlsym` (MangoHud's shim) | glibc program that execs a child and closes stdout | returns 0 within a timeout (G5) |

## Invariants to preserve

The fixes must not change these behaviours, which were verified on
2026-11-19 and which the MangoHud dual install relies on:

- Entries containing `$LIB` or `${LIB}` pass unchanged in every direction.
  The classifier opens the literal string. A musl file inside a literal `$LIB`
  directory is classified as musl and kept for musl children. glibc children
  expand `$LIB` themselves and only warn when the expanded file is missing.
  Reproduced: the glibc child printed the "cannot be preloaded ... ignored"
  warning and exited 0; the musl child mapped the literal file.
- Bare names pass unchanged.
- Nonexistent paths pass unchanged.
- musl library paths are kept for musl children.
- The library stays inactive under `AT_SECURE` and when `GLIBC_RUN_NS` is
  set. The exec paths stay async-signal-safe. Its only dependency stays
  `libc.so.6`.

## Appendix: reproduction script

Run it from a host shell as a normal user. It needs only glibc-compat and the
musl base system, and it writes to a temporary directory.

```sh
#!/bin/sh
# Reproduces the LD_PRELOAD handoff gaps of glibc-compat-preload.c.
# Every case starts a glibc bash WITHOUT LD_PRELOAD, which then execs a child
# with LD_PRELOAD set in the child's environment only (as bash does for
# "VAR=value command"), so the handoff library in that bash decides.
set -u

work=$(mktemp -d "${TMPDIR:-/tmp}/handoff-gaps.XXXXXX")
glibc_bash=/usr/lib/glibc-compat/libexec/bash
glibc_lib=/usr/lib/x86_64-linux-gnu/libz.so.1
musl_lib=/usr/lib/libz.so.1
indirect_glibc_lib=$(ls /usr/lib/x86_64-linux-gnu/libabsl_log_severity.so.* 2>/dev/null | head -n 1)
glibc_child=/usr/lib/glibc-compat/bin/getopt

script="$work/child-script.sh"
printf '#!/bin/sh\necho "script ran, LD_PRELOAD=${LD_PRELOAD-<unset>}"\n' > "$script"
chmod +x "$script"

literal_dir="$work/literal"
mkdir -p "$literal_dir/\$LIB"
cp -f "$musl_lib" "$literal_dir/\$LIB/libz.so.1"
token_entry="$literal_dir/\$LIB/libz.so.1"

run_case() {
    title=$1
    preload=$2
    shift 2
    echo "--- $title"
    echo "    LD_PRELOAD=$preload"
    env -u LD_PRELOAD "$glibc_bash" -c 'LD_PRELOAD="$1" "${@:2}"; echo "    exit=$?"' bash "$preload" "$@" 2>&1 |
        sed 's/^/    /'
}

run_case "G1 mixed list (glibc + musl absolute path), #!/bin/sh script child" \
    "$glibc_lib:$musl_lib" "$script"
run_case "G1 control: musl entry only, #!/bin/sh script child" \
    "$musl_lib" "$script"
run_case "G1 control: glibc entry only, #!/bin/sh script child" \
    "$glibc_lib" "$script"
run_case "G2 glibc library reaching libc only through libstdc++, musl child" \
    "$indirect_glibc_lib" /usr/bin/true
run_case "G2 control: glibc library with direct libc.so.6, musl child" \
    "$glibc_lib" /usr/bin/true
run_case "G3 musl library by absolute path, glibc child" \
    "$musl_lib" "$glibc_child" --version
run_case "Invariant: \$LIB entry naming a musl file in a literal \$LIB directory, glibc child" \
    "$token_entry" "$glibc_child" --version
run_case "Invariant: same \$LIB entry, musl child (maps the literal file)" \
    "$token_entry" /bin/sh -c 'grep -c "literal/\$LIB/libz" /proc/self/maps'

rm -rf "$work"
```

Expected output today: G1 and G3 end with `invalid ELF header` and
`exit=127`, G2 with `Error loading shared library libstdc++.so.6` and
`exit=127`; all controls and invariants end with `exit=0` (the musl invariant
prints a non-zero count of mapped lines).
