// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 JOCKER3201
/*
 * glibc-compat-preload: loaded into every glibc process through
 * /etc/ld.so.preload. Only glibc reads that file; musl programs never load
 * this library.
 *
 * glibc and musl programs share one process tree, and the environment
 * crosses the boundary unchanged. Two things break on the way:
 *
 *  1. glibc programs hand glibc libraries in LD_PRELOAD to their children
 *     (Steam does this with its overlay for every game). A musl child loads
 *     them as well and dies in its dynamic linker before main() ("Error
 *     relocating ...: symbol not found"). Usually that child is /bin/sh
 *     running a "#!/bin/sh" script.
 *  2. glibc's system() runs "/bin/sh -c -- COMMAND". The system shell takes
 *     the "--" for the command string and fails with "--: not found".
 *
 * Both are fixed on the glibc side of the boundary:
 *
 *  - execve() and the other exec functions, posix_spawn() and posix_spawnp():
 *    when LD_PRELOAD names glibc libraries and the new program would not run
 *    under glibc,
 *      - the system shell itself (Steam starts every game with
 *        "/bin/sh -c ...") and a script for sh or bash ("#!/bin/sh",
 *        "#!/usr/bin/env bash", ...) run under glibc-compat's glibc bash
 *        instead, so they still see the glibc libraries and hand them on,
 *        just as on a glibc system;
 *      - env that runs a program runs as glibc-compat's glibc (GNU) env for
 *        the same reason: launchers such as mangohud and gamemoderun hand
 *        LD_PRELOAD on through it ("exec env LD_PRELOAD=$LD_PRELOAD:...
 *        PROGRAM"), and the musl env would give the glibc libraries to a
 *        musl PROGRAM (env_runs_program() says when);
 *      - any other program gets LD_PRELOAD without the glibc entries.
 *    In the other direction, a glibc program, glibc-compat's shell
 *    included, gets LD_PRELOAD without musl libraries named by their path,
 *    which would kill it just the same.
 *  - system() and popen() run the command with that glibc shell; pclose()
 *    and fclose() wait for it like glibc's.
 *
 * An entry counts as a library of one C library or the other only when it is
 * a path to an ELF file whose needs say so (DT_NEEDED, symbol versions).
 * Bare names, missing files and, towards glibc, paths with tokens such as
 * $LIB pass unchanged: each loader resolves them in its own way. Nothing can
 * help when a musl program hands musl libraries to a glibc one, as musl has
 * no counterpart of /etc/ld.so.preload; such entries belong in LD_PRELOAD as
 * bare names or behind $LIB.
 *
 * Everything else passes through unchanged. The library stays inactive in
 * setuid/setgid processes and inside glibc-run, which has its own glibc
 * /bin/sh.
 *
 * No libc headers are used: glibc-compat is built without a glibc SDK, so
 * the few glibc interfaces needed are declared here for the x86_64 and i386
 * ABIs. The library has no DT_NEEDED entries; its symbols bind to the
 * libc.so.6 that every dynamically linked glibc program has loaded anyway.
 * Unversioned references bind to the oldest version of a symbol, so
 * functions that have older compat versions (fdopen and fclose on i386) are
 * looked up with dlsym(), which returns the current one; dlsym itself comes
 * from dlvsym(), past any dlsym that an LD_PRELOAD library exports. The
 * exec paths can run in a child between fork() and exec(), so they use only
 * async-signal-safe calls and the stack (no malloc, no locks).
 */

#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>

#ifndef GLIBC_COMPAT_SH
#define GLIBC_COMPAT_SH "/usr/lib/glibc-compat/libexec/sh"
#endif
#ifndef GLIBC_COMPAT_BASH
#define GLIBC_COMPAT_BASH "/usr/lib/glibc-compat/libexec/bash"
#endif
#ifndef GLIBC_COMPAT_ENV
#define GLIBC_COMPAT_ENV "/usr/lib/glibc-compat/libexec/env"
#endif

#define EXPORT __attribute__((visibility("default")))

/* --- glibc ABI (x86_64 and i386) ------------------------------------------ */

typedef int pid_t;
typedef long ssize_t;

typedef struct {
    unsigned long val[1024 / (8 * sizeof(unsigned long))];
} sigset_t_;

struct sigaction_ {
    void (*handler)(int);
    sigset_t_ mask;
    int flags;
    void (*restorer)(void);
};

_Static_assert(sizeof(sigset_t_) == 128, "glibc sigset_t is 128 bytes");
_Static_assert(sizeof(struct sigaction_) == (sizeof(void *) == 8 ? 152 : 140),
               "glibc struct sigaction layout");

/* Opaque glibc objects, sized generously (glibc uses 336, 80 and 40 bytes). */
typedef struct {
    _Alignas(16) unsigned char opaque[512];
} spawnattr_;
typedef struct {
    _Alignas(16) unsigned char opaque[256];
} spawn_actions_;
typedef struct {
    _Alignas(16) unsigned char opaque[64]; /* all zero: PTHREAD_MUTEX_INITIALIZER */
} mutex_;
typedef struct file_ FILE_;

/* struct statx is the kernel's, the same on every architecture. */
struct statx_timestamp_ {
    int64_t sec;
    uint32_t nsec;
    int32_t reserved;
};
struct statx_ {
    uint32_t mask, blksize;
    uint64_t attributes;
    uint32_t nlink, uid, gid;
    uint16_t mode, spare0;
    uint64_t ino, size, blocks, attributes_mask;
    struct statx_timestamp_ atime, btime, ctime, mtime;
    uint32_t rdev_major, rdev_minor, dev_major, dev_minor;
    uint64_t spare[14];
};
_Static_assert(sizeof(struct statx_) == 256, "struct statx is 256 bytes");

extern char **environ;
extern int *__errno_location(void);
extern void *dlsym(void *, const char *);
extern void *dlvsym(void *, const char *, const char *);
extern unsigned long getauxval(unsigned long);
extern int open64(const char *, int, ...);
extern ssize_t pread64(int, void *, size_t, int64_t);
extern int close(int);
extern int access(const char *, int);
extern int faccessat(int, const char *, int, int);
extern int statx(int, const char *, int, unsigned, struct statx_ *);
extern int fcntl(int, int, ...);
extern int pipe2(int *, int);
extern pid_t waitpid(pid_t, int *, int);
extern int sigaction(int, const struct sigaction_ *, struct sigaction_ *);
extern int sigprocmask(int, const sigset_t_ *, sigset_t_ *);
extern int sigemptyset(sigset_t_ *);
extern int sigaddset(sigset_t_ *, int);
extern int posix_spawnattr_init(spawnattr_ *);
extern int posix_spawnattr_destroy(spawnattr_ *);
extern int posix_spawnattr_setflags(spawnattr_ *, short);
extern int posix_spawnattr_setsigmask(spawnattr_ *, const sigset_t_ *);
extern int posix_spawnattr_setsigdefault(spawnattr_ *, const sigset_t_ *);
extern int posix_spawn_file_actions_init(spawn_actions_ *);
extern int posix_spawn_file_actions_destroy(spawn_actions_ *);
extern int posix_spawn_file_actions_adddup2(spawn_actions_ *, int, int);
extern int posix_spawn_file_actions_addclose(spawn_actions_ *, int);
extern int pthread_mutex_lock(mutex_ *);
extern int pthread_mutex_unlock(mutex_ *);
extern int pthread_setcancelstate(int, int *);
extern void pthread_testcancel(void);
extern int __register_atfork(void (*)(void), void (*)(void), void (*)(void), void *);

#define ERRNO (*__errno_location())
#define RTLD_NEXT_ ((void *)-1l)
#define AT_SECURE_ 23
#define AT_FDCWD_ (-100)
#define AT_EACCESS_ 0x200
#define STATX_INO_ 0x100u
#define O_RDONLY_ 0
#define O_NOCTTY_ 0400
#define O_NONBLOCK_ 04000
#define O_CLOEXEC_ 02000000
#define F_SETFD_ 2
#define X_OK_ 1
#define SIGINT_ 2
#define SIGQUIT_ 3
#define SIGCHLD_ 17
#define SIG_BLOCK_ 0
#define SIG_SETMASK_ 2
#define SIG_IGN_ ((void (*)(int))1)
#define POSIX_SPAWN_SETSIGDEF_ 0x04
#define POSIX_SPAWN_SETSIGMASK_ 0x08
#define PTHREAD_CANCEL_DISABLE_ 1

enum {
    ENOENT_ = 2,
    EINTR_ = 4,
    ENOEXEC_ = 8,
    EACCES_ = 13,
    ENODEV_ = 19,
    ENOTDIR_ = 20,
    EINVAL_ = 22,
    EMFILE_ = 24,
    ENAMETOOLONG_ = 36,
    ENOSYS_ = 38,
    ETIMEDOUT_ = 110,
    ESTALE_ = 116,
};

/* --- the real functions ------------------------------------------------------ */

typedef void *dlsym_fn(void *, const char *);
typedef int exec_fn(const char *, char *const[], char *const[]);
typedef int fexec_fn(int, char *const[], char *const[]);
typedef int spawn_fn(pid_t *, const char *, const spawn_actions_ *, const spawnattr_ *,
                     char *const[], char *const[]);
typedef int system_fn(const char *);
typedef FILE_ *popen_fn(const char *, const char *);
typedef int fclose_fn(FILE_ *);
typedef FILE_ *fdopen_fn(int, const char *);

static exec_fn *real_execve;
static exec_fn *real_execvpe;
static fexec_fn *real_fexecve;
static spawn_fn *real_posix_spawn;
static spawn_fn *real_posix_spawnp;
static system_fn *real_system;
static popen_fn *real_popen;
static fclose_fn *real_pclose;
static fclose_fn *real_fclose;
static fdopen_fn *real_fdopen;
static int resolved;

/* Done by the constructor (through is_active()); called again on every
 * entry in case a constructor of another library calls in before ours.
 *
 * dlsym itself is taken from glibc by its version. An earlier LD_PRELOAD
 * library may export a dlsym of its own that calls glibc's from inside
 * itself (MangoHud's OpenGL shim does). glibc starts an RTLD_NEXT lookup
 * after the object that called it, so through such a dlsym every function
 * below would resolve to this library's own wrapper, which would then call
 * itself without end. */
static void resolve(void)
{
    if (__atomic_load_n(&resolved, __ATOMIC_ACQUIRE))
        return;
    dlsym_fn *next = (dlsym_fn *)dlvsym(RTLD_NEXT_, "dlsym", "GLIBC_2.34");
    if (!next)
        next = dlsym; /* a glibc older than 2.34 */
    real_execve = (exec_fn *)next(RTLD_NEXT_, "execve");
    real_execvpe = (exec_fn *)next(RTLD_NEXT_, "execvpe");
    real_fexecve = (fexec_fn *)next(RTLD_NEXT_, "fexecve");
    real_posix_spawn = (spawn_fn *)next(RTLD_NEXT_, "posix_spawn");
    real_posix_spawnp = (spawn_fn *)next(RTLD_NEXT_, "posix_spawnp");
    real_system = (system_fn *)next(RTLD_NEXT_, "system");
    real_popen = (popen_fn *)next(RTLD_NEXT_, "popen");
    real_pclose = (fclose_fn *)next(RTLD_NEXT_, "pclose");
    real_fclose = (fclose_fn *)next(RTLD_NEXT_, "fclose");
    real_fdopen = (fdopen_fn *)next(RTLD_NEXT_, "fdopen");
    __atomic_store_n(&resolved, 1, __ATOMIC_RELEASE);
}

/* --- small string helpers (no libc calls) ------------------------------------ */

static size_t s_len(const char *s)
{
    size_t n = 0;
    while (s[n])
        n++;
    return n;
}

static int s_eq(const char *a, const char *b)
{
    while (*a && *a == *b) {
        a++;
        b++;
    }
    return *a == *b;
}

static int s_prefix(const char *s, const char *prefix)
{
    while (*prefix)
        if (*s++ != *prefix++)
            return 0;
    return 1;
}

static void s_copy(char *dst, const char *src, size_t n)
{
    for (size_t i = 0; i < n; i++)
        dst[i] = src[i];
}

static int has_char(const char *s, char c)
{
    for (; *s; s++)
        if (*s == c)
            return 1;
    return 0;
}

static int has_slash(const char *s)
{
    return has_char(s, '/');
}

/* Value of NAME in an environment block, or NULL. */
static const char *env_value(char *const *envp, const char *name)
{
    size_t n = s_len(name);
    for (; envp && *envp; envp++) {
        const char *e = *envp;
        size_t i = 0;
        while (i < n && e[i] == name[i])
            i++;
        if (i == n && e[i] == '=')
            return e + n + 1;
    }
    return NULL;
}

/* --- on or off --------------------------------------------------------------------- */

static int state; /* 0: not decided yet, 1: active, 2: inactive */

/* Decided on first use rather than in the constructor: constructors of the
 * program's own libraries run before ours and may already start programs. */
static int is_active(void)
{
    int s = __atomic_load_n(&state, __ATOMIC_ACQUIRE);
    if (s)
        return s == 1;
    resolve();
    s = 2;
    if (!getauxval(AT_SECURE_) &&
        !env_value(environ, "GLIBC_RUN_NS") && /* glibc-run has a glibc /bin/sh of its own */
        real_execve && real_execvpe && real_fexecve && real_posix_spawn && real_posix_spawnp &&
        real_system && real_popen && real_pclose && real_fclose && real_fdopen)
        s = 1;
    __atomic_store_n(&state, s, __ATOMIC_RELEASE);
    return s == 1;
}

/* --- ELF inspection ------------------------------------------------------------ */

#define MAX_PHDRS 32
#define MAX_LOADS 8
#define MAX_DYN 4096   /* dynamic entries examined (real objects have < 200) */
#define DYN_CHUNK 64   /* dynamic entries read at a time */
#define MAX_VERNEED 64  /* Elf_Verneed entries (one per library) */
#define MAX_VERNAUX 256 /* Elf_Vernaux entries (versions), in total */

enum { LIBC_UNKNOWN, LIBC_GLIBC, LIBC_MUSL };

struct elf_facts {
    int cls;          /* 1: ELFCLASS32, 2: ELFCLASS64, 0: not an ELF file */
    int has_interp;   /* a dynamically linked program (PT_INTERP) */
    int glibc_interp; /* ... whose interpreter is a glibc loader */
    int libc;         /* the C library its DT_NEEDED and version needs point to */
};

static uint64_t le(const unsigned char *p, int size)
{
    uint64_t v = 0;
    for (int i = size - 1; i >= 0; i--)
        v = (v << 8) | p[i];
    return v;
}

static size_t read_at(int fd, void *buf, size_t n, uint64_t off)
{
    ssize_t r;
    do
        r = pread64(fd, buf, n, (int64_t)off);
    while (r < 0 && ERRNO == EINTR_);
    return r > 0 ? (size_t)r : 0;
}

/* Never blocks (FIFOs) and never acquires a controlling terminal. */
static int open_ro(const char *path)
{
    int fd;
    do
        fd = open64(path, O_RDONLY_ | O_NOCTTY_ | O_NONBLOCK_ | O_CLOEXEC_);
    while (fd < 0 && ERRNO == EINTR_);
    return fd;
}

static int is_glibc_loader(const char *path)
{
    const char *base = path;
    for (const char *p = path; *p; p++)
        if (*p == '/')
            base = p + 1;
    return s_prefix(base, "ld-linux");
}

/* glibc's own libraries. musl is a single libc.so (it maps libm,
 * libpthread, libdl and the like to itself), so it never needs them. */
static int is_glibc_soname(const char *name)
{
    static const char *const names[] = {
        "libc.so.6",   "ld-linux-x86-64.so.2", "ld-linux.so.2",  "libm.so.6",
        "libpthread.so.0", "libdl.so.2",       "librt.so.1",     "libutil.so.1",
        "libresolv.so.2", "libanl.so.1",       "libnsl.so.1",    "libmvec.so.1",
        "libBrokenLocale.so.1",
    };
    for (size_t i = 0; i < sizeof names / sizeof *names; i++)
        if (s_eq(name, names[i]))
            return 1;
    return 0;
}

/* GCC's C++ runtime. Chimera's musl world uses LLVM's libc++ instead, so
 * there it means glibc; musl distributions built with GCC have it too, which
 * is why a direct need of musl's libc wins. (libgcc_s.so.1 does not count:
 * Chimera has a musl one, a shim over LLVM's libunwind.) */
static int is_gnu_runtime_soname(const char *name)
{
    return s_eq(name, "libstdc++.so.6");
}

/* musl's soname: libc.so on Chimera, libc.musl-<arch>.so.1 elsewhere. */
static int is_musl_soname(const char *name)
{
    return s_eq(name, "libc.so") || s_prefix(name, "libc.musl-");
}

/* Symbol versions that glibc, libstdc++ and libgcc_s define. A library that
 * reaches glibc only through other libraries still requires them. */
static int is_glibc_version(const char *name)
{
    return s_prefix(name, "GLIBC_") || s_prefix(name, "GLIBCXX_") ||
           s_prefix(name, "CXXABI_") || s_prefix(name, "GCC_");
}

struct load_seg {
    uint64_t vaddr, off, filesz;
};

/* File offset of a virtual address that some PT_LOAD maps from the file. */
static int vaddr_off(const struct load_seg *load, int nload, uint64_t vaddr, uint64_t *off)
{
    for (int i = 0; i < nload; i++) {
        if (vaddr >= load[i].vaddr && vaddr - load[i].vaddr < load[i].filesz) {
            *off = vaddr - load[i].vaddr + load[i].off;
            return 1;
        }
    }
    return 0;
}

/* Does the version-needs chain at file offset pos (num entries) require a
 * glibc, libstdc++ or libgcc_s version? Names are in the string table at
 * stroff (strsz bytes, 0 if unknown). */
static int needs_glibc_version(int fd, uint64_t pos, uint64_t num, uint64_t stroff,
                               uint64_t strsz)
{
    int naux = 0;
    for (uint64_t e = 0; e < num && e < MAX_VERNEED; e++) {
        unsigned char vn[16]; /* Elf32_Verneed and Elf64_Verneed are alike */
        if (read_at(fd, vn, sizeof vn, pos) != sizeof vn || le(vn, 2) != 1)
            return 0;
        uint64_t cnt = le(vn + 2, 2), aux = le(vn + 8, 4), next = le(vn + 12, 4);
        uint64_t apos = pos + aux;
        for (uint64_t a = 0; a < cnt && naux < MAX_VERNAUX; a++, naux++) {
            unsigned char va[16]; /* Elf32_Vernaux and Elf64_Vernaux are alike */
            if (read_at(fd, va, sizeof va, apos) != sizeof va)
                return 0;
            uint64_t name = le(va + 8, 4), anext = le(va + 12, 4);
            if (!strsz || name < strsz) {
                char v[16];
                size_t n = read_at(fd, v, sizeof v - 1, stroff + name);
                v[n] = 0;
                if (is_glibc_version(v))
                    return 1;
            }
            if (!anext)
                break;
            apos += anext;
        }
        if (!next)
            break;
        pos += next;
    }
    return 0;
}

/* hdr holds the first len bytes of the open file fd. With want_libc, the
 * dynamic section is read as well, to find which C library the object
 * needs. */
static void elf_inspect(int fd, const unsigned char *hdr, size_t len, struct elf_facts *f,
                        int want_libc)
{
    f->cls = f->has_interp = f->glibc_interp = 0;
    f->libc = LIBC_UNKNOWN;
    if (len < 52 || hdr[0] != 0x7f || hdr[1] != 'E' || hdr[2] != 'L' || hdr[3] != 'F' ||
        hdr[5] != 1)
        return;
    int c = hdr[4];
    if ((c != 1 && c != 2) || (c == 2 && len < 64))
        return;
    f->cls = c;

    uint64_t phoff = c == 2 ? le(hdr + 32, 8) : le(hdr + 28, 4);
    size_t phentsize = (size_t)le(hdr + (c == 2 ? 54 : 42), 2);
    size_t phnum = (size_t)le(hdr + (c == 2 ? 56 : 44), 2);
    if (phentsize < (c == 2 ? 56u : 32u) || phentsize > 64 || phnum == 0 || phnum > MAX_PHDRS)
        return;
    unsigned char ph[MAX_PHDRS * 64];
    if (read_at(fd, ph, phnum * phentsize, phoff) != phnum * phentsize)
        return;

    uint64_t dyn_off = 0, dyn_size = 0;
    struct load_seg load[MAX_LOADS];
    int nload = 0;
    for (size_t i = 0; i < phnum; i++) {
        const unsigned char *p = ph + i * phentsize;
        uint32_t type = (uint32_t)le(p, 4);
        uint64_t off, vaddr, filesz;
        if (c == 2) {
            off = le(p + 8, 8);
            vaddr = le(p + 16, 8);
            filesz = le(p + 32, 8);
        } else {
            off = le(p + 4, 4);
            vaddr = le(p + 8, 4);
            filesz = le(p + 16, 4);
        }
        if (type == 3) { /* PT_INTERP */
            char interp[256];
            size_t n = filesz < sizeof interp - 1 ? (size_t)filesz : sizeof interp - 1;
            n = read_at(fd, interp, n, off);
            interp[n] = 0;
            f->has_interp = 1;
            f->glibc_interp = is_glibc_loader(interp);
        } else if (type == 2) { /* PT_DYNAMIC */
            dyn_off = off;
            dyn_size = filesz;
        } else if (type == 1 && nload < MAX_LOADS) { /* PT_LOAD */
            load[nload].vaddr = vaddr;
            load[nload].off = off;
            load[nload].filesz = filesz;
            nload++;
        }
    }
    if (!want_libc || !dyn_size)
        return;

    /* Two passes over the dynamic section, read a chunk at a time: the
     * string table first, then every DT_NEEDED (musl's libc.so tends to be
     * the last of them). */
    size_t entsz = c == 2 ? 16 : 8;
    size_t ndyn = dyn_size / entsz;
    if (ndyn > MAX_DYN)
        ndyn = MAX_DYN;
    unsigned char dyn[DYN_CHUNK * 16];
    uint64_t strtab = 0, strsz = 0, verneed = 0, verneednum = 0, stroff = 0;
    int have_strtab = 0, musl = 0, gnu_runtime = 0;
    for (int pass = 0; pass < 2; pass++) {
        for (size_t base = 0; base < ndyn; base += DYN_CHUNK) {
            size_t want = ndyn - base < DYN_CHUNK ? ndyn - base : DYN_CHUNK;
            size_t got = read_at(fd, dyn, want * entsz, dyn_off + base * entsz) / entsz;
            for (size_t i = 0; i < got; i++) {
                const unsigned char *d = dyn + i * entsz;
                int64_t tag = c == 2 ? (int64_t)le(d, 8) : (int64_t)(int32_t)le(d, 4);
                uint64_t val = c == 2 ? le(d + 8, 8) : le(d + 4, 4);
                if (tag == 0) /* DT_NULL */
                    goto pass_done;
                if (pass == 0) {
                    if (tag == 5) { /* DT_STRTAB */
                        strtab = val;
                        have_strtab = 1;
                    } else if (tag == 10) /* DT_STRSZ */
                        strsz = val;
                    else if (tag == 0x6ffffffe) /* DT_VERNEED */
                        verneed = val;
                    else if (tag == 0x6fffffff) /* DT_VERNEEDNUM */
                        verneednum = val;
                } else if (tag == 1 && (!strsz || val < strsz)) { /* DT_NEEDED */
                    char name[64];
                    size_t n = read_at(fd, name, sizeof name - 1, stroff + val);
                    name[n] = 0;
                    if (is_glibc_soname(name)) {
                        f->libc = LIBC_GLIBC;
                        return;
                    }
                    musl |= is_musl_soname(name);
                    gnu_runtime |= is_gnu_runtime_soname(name);
                }
            }
            if (got < want)
                break;
        }
    pass_done:
        if (pass == 0 && (!have_strtab || !vaddr_off(load, nload, strtab, &stroff)))
            return;
    }
    if (musl) {
        f->libc = LIBC_MUSL;
        return;
    }
    uint64_t vnoff;
    if (gnu_runtime ||
        (verneed && verneednum && vaddr_off(load, nload, verneed, &vnoff) &&
         needs_glibc_version(fd, vnoff, verneednum, stroff, strsz)))
        f->libc = LIBC_GLIBC;
}

/* --- what is about to be executed ---------------------------------------------- */

enum target {
    T_PASS,        /* glibc or static program, or something exec will reject anyway */
    T_FOREIGN,     /* dynamically linked with another loader (musl) */
    T_SH_SCRIPT,   /* a script for sh */
    T_BASH_SCRIPT, /* a script for bash */
    T_NO_FORMAT,   /* neither ELF nor script: execve fails with ENOEXEC */
    T_ENV,         /* env: only from stand_in_kind(), never from classify() */
};

#define MAX_OPTS 8

struct shebang {
    char interp[128];
    char arg[128];
    int has_arg;
    /* For a script that glibc-compat's shell will run: its argv[0] and the
     * options before the script path (pointers into this structure). */
    const char *argv0;
    char *opts[MAX_OPTS];
    int nopts;
    char words[128];
};

static int classify(const char *path, struct shebang *sb, int *cls, int depth);

/* Is path the system program /usr/bin/NAME? Chimera merges /bin, /sbin and
 * /usr/sbin into /usr/bin, so a PATH search reaches it under each of these
 * names; any other path that ends in NAME (a link, "..", a relative path) is
 * compared by the file itself. */
static int is_system_program(const char *path, const char *name)
{
    size_t len = s_len(path), n = s_len(name);
    if (len < n || !s_eq(path + len - n, name))
        return 0;
    if (len > n) {
        size_t dir = len - n - 1;
        if (path[dir] != '/')
            return 0;
        if ((dir == 8 && s_prefix(path, "/usr/bin")) || (dir == 4 && s_prefix(path, "/bin")) ||
            (dir == 5 && s_prefix(path, "/sbin")) || (dir == 9 && s_prefix(path, "/usr/sbin")))
            return 1;
    }
    char sys[32] = "/usr/bin/";
    if (n >= sizeof sys - 9)
        return 0;
    s_copy(sys + 9, name, n + 1);
    struct statx_ a, b;
    return statx(AT_FDCWD_, path, 0, STATX_INO_, &a) == 0 &&
           statx(AT_FDCWD_, sys, 0, STATX_INO_, &b) == 0 && a.ino == b.ino &&
           a.dev_major == b.dev_major && a.dev_minor == b.dev_minor;
}

static int shell_by_path(const char *p)
{
    if (is_system_program(p, "sh"))
        return T_SH_SCRIPT;
    if (is_system_program(p, "bash"))
        return T_BASH_SCRIPT;
    return T_PASS;
}

static int shell_by_name(const char *name)
{
    if (s_eq(name, "sh"))
        return T_SH_SCRIPT;
    if (s_eq(name, "bash"))
        return T_BASH_SCRIPT;
    return T_PASS;
}

/* "#!/usr/bin/env sh" or "#!/usr/bin/env -S bash -e": the shell env would
 * run. Anything env would treat specially (options, assignments, quoting)
 * is left to env. */
static int env_shell(struct shebang *sb)
{
    const char *a = sb->arg;
    if (!(a[0] == '-' && a[1] == 'S')) {
        int kind = shell_by_name(a);
        if (kind) {
            sb->argv0 = sb->arg;
            sb->nopts = 0;
        }
        return kind;
    }
    a += 2;
    char *word[MAX_OPTS + 1];
    int n = 0;
    size_t o = 0;
    for (;;) {
        while (*a == ' ' || *a == '\t')
            a++;
        if (!*a || *a == '#') /* env -S: a word starting with # begins a comment */
            break;
        if (n == MAX_OPTS + 1)
            return T_PASS;
        word[n++] = sb->words + o;
        while (*a && *a != ' ' && *a != '\t') {
            if (*a == '"' || *a == '\'' || *a == '\\' || *a == '$' ||
                o >= sizeof sb->words - 1)
                return T_PASS;
            sb->words[o++] = *a++;
        }
        sb->words[o++] = 0;
    }
    if (!n)
        return T_PASS;
    int kind = shell_by_name(word[0]);
    if (!kind)
        return T_PASS;
    sb->argv0 = word[0];
    sb->nopts = n - 1;
    for (int i = 1; i < n; i++)
        sb->opts[i - 1] = word[i];
    return kind;
}

/* The interpreter line, split the way the kernel does it: the interpreter,
 * then everything else up to the end of the line as one optional argument. */
static int classify_script(const unsigned char *buf, size_t n, struct shebang *sb, int *cls,
                           int depth)
{
    size_t end = n;
    for (size_t i = 2; i < n; i++) {
        if (buf[i] == '\n') {
            end = i;
            break;
        }
    }
    size_t i = 2;
    while (i < end && (buf[i] == ' ' || buf[i] == '\t'))
        i++;
    size_t start = i;
    while (i < end && buf[i] != ' ' && buf[i] != '\t')
        i++;
    size_t len = i - start;
    if (!len || len >= sizeof sb->interp)
        return T_PASS;
    s_copy(sb->interp, (const char *)buf + start, len);
    sb->interp[len] = 0;
    while (i < end && (buf[i] == ' ' || buf[i] == '\t'))
        i++;
    size_t aend = end;
    while (aend > i && (buf[aend - 1] == ' ' || buf[aend - 1] == '\t'))
        aend--;
    sb->has_arg = aend > i;
    if (sb->has_arg) {
        if (aend - i >= sizeof sb->arg)
            return T_PASS;
        s_copy(sb->arg, (const char *)buf + i, aend - i);
        sb->arg[aend - i] = 0;
    }

    /* argv as the kernel builds it: interpreter, optional argument, script */
    sb->argv0 = sb->interp;
    sb->nopts = 0;
    if (sb->has_arg)
        sb->opts[sb->nopts++] = sb->arg;
    int kind = shell_by_path(sb->interp);
    if (kind)
        return kind;
    if (sb->has_arg && is_system_program(sb->interp, "env")) {
        kind = env_shell(sb);
        if (kind)
            return kind;
    }
    if (depth >= 4)
        return T_PASS;
    struct shebang inner;
    kind = classify(sb->interp, &inner, cls, depth + 1);
    return kind == T_PASS || kind == T_NO_FORMAT ? T_PASS : T_FOREIGN;
}

static int classify(const char *path, struct shebang *sb, int *cls, int depth)
{
    int fd = open_ro(path);
    if (fd < 0)
        return T_PASS; /* exec fails in its own way */
    unsigned char buf[256];
    size_t n = read_at(fd, buf, sizeof buf, 0);
    if (n >= 2 && buf[0] == '#' && buf[1] == '!') {
        close(fd);
        return classify_script(buf, n, sb, cls, depth);
    }
    struct elf_facts f;
    elf_inspect(fd, buf, n, &f, 0);
    close(fd);
    if (!f.cls)
        return T_NO_FORMAT;
    if (!f.has_interp || f.glibc_interp)
        return T_PASS;
    *cls = f.cls;
    return T_FOREIGN;
}

/* Would the kernel execute this file? The glibc shell only needs to read a
 * script, so the execute bit and noexec mounts must be checked first. */
static int may_exec(const char *path)
{
    return faccessat(AT_FDCWD_, path, X_OK_, AT_EACCESS_) == 0;
}

/* --- LD_PRELOAD ------------------------------------------------------------------- */

#define MAX_ENTRY 4096
#define MAX_PRELOAD 8192
#define MAX_ENV 2048
#define MAX_ARGS 2048

/* glibc-compat's library directories, which musl never uses. */
static int in_glibc_dir(const char *path)
{
    return s_prefix(path, "/usr/lib/x86_64-linux-gnu/") ||
           s_prefix(path, "/usr/lib/i386-linux-gnu/") || s_prefix(path, "/lib/x86_64-linux-gnu/") ||
           s_prefix(path, "/lib/i386-linux-gnu/");
}

enum { DROP_GLIBC = 1, DROP_OTHER };

/* Would this LD_PRELOAD entry kill a program of the other C library before
 * main()? An entry that names the other library's file by its path does: for
 * a musl program (musl != 0) of ELF class cls, a library that needs glibc
 * (DROP_GLIBC) or has the other class (DROP_OTHER); for a glibc program, a
 * library that needs musl (DROP_OTHER). All else stays (0): bare names (each
 * loader searches only its own directories), missing files (glibc warns,
 * musl is silent), libraries whose C library is not known, and, for glibc,
 * paths with dynamic string tokens such as $LIB, which glibc expands to
 * another file than the literal path musl opens. */
static int unloadable_entry(const char *s, size_t len, int cls, int musl)
{
    int slash = 0, token = 0;
    for (size_t i = 0; i < len; i++) {
        if (s[i] == '/')
            slash = 1;
        else if (s[i] == '$')
            token = 1;
    }
    if (!slash || len >= MAX_ENTRY || (token && !musl))
        return 0;
    char path[MAX_ENTRY];
    s_copy(path, s, len);
    path[len] = 0;
    int fd = open_ro(path);
    if (fd < 0)
        return 0;
    unsigned char hdr[64];
    size_t n = read_at(fd, hdr, sizeof hdr, 0);
    struct elf_facts f;
    elf_inspect(fd, hdr, n, &f, 1);
    close(fd);
    if (!f.cls)
        return 0;
    if (!musl)
        return f.libc == LIBC_MUSL ? DROP_OTHER : 0;
    /* glibc's own directories hold glibc libraries even when nothing in
     * the file says so (a library that only needs other libraries there). */
    if (f.libc == LIBC_GLIBC || (f.libc == LIBC_UNKNOWN && in_glibc_dir(path)))
        return DROP_GLIBC;
    return f.cls != cls ? DROP_OTHER : 0;
}

static int is_sep(char c)
{
    return c == ':' || c == ' ' || c == '\t' || c == '\n';
}

/* Copies the entries that a program of the given C library (musl or glibc,
 * see unloadable_entry) and ELF class can load to out (":"-separated; out
 * holds s_len(v) + 1 bytes). Returns how many were dropped; *glibc, if
 * given, gets how many of them were glibc libraries. */
static int filter_preload(const char *v, int cls, int musl, char *out, int *glibc)
{
    int dropped = 0;
    if (glibc)
        *glibc = 0;
    size_t o = 0;
    while (*v) {
        while (*v && is_sep(*v))
            v++;
        const char *s = v;
        while (*v && !is_sep(*v))
            v++;
        size_t len = (size_t)(v - s);
        if (!len)
            continue;
        int why = unloadable_entry(s, len, cls, musl);
        if (why) {
            dropped++;
            if (glibc && why == DROP_GLIBC)
                ++*glibc;
            continue;
        }
        if (o)
            out[o++] = ':';
        s_copy(out + o, s, len);
        o += len;
    }
    out[o] = 0;
    return dropped;
}

/* envp with its LD_PRELOAD replaced by "LD_PRELOAD=kept" (built in buf) or
 * removed when kept is empty; out holds as many pointers as envp. */
static void build_env(char **out, char *const envp[], const char *kept, char *buf)
{
    size_t k = 0;
    int done = 0;
    for (size_t i = 0; envp[i]; i++) {
        if (s_prefix(envp[i], "LD_PRELOAD=")) {
            if (done || !*kept)
                continue;
            s_copy(buf, "LD_PRELOAD=", 11);
            s_copy(buf + 11, kept, s_len(kept) + 1);
            out[k++] = buf;
            done = 1;
            continue;
        }
        out[k++] = envp[i];
    }
    out[k] = NULL;
}

/* envp with LD_PRELOAD cut down to what a program of the given C library
 * and ELF class can load: envp itself when nothing has to go, otherwise
 * built in out (as many pointers as envp), buf (s_len(pre) + 12 bytes) and
 * kept (s_len(pre) + 1 bytes). *glibc, if given, gets the number of glibc
 * libraries left out. */
static char *const *preload_env(char *const envp[], const char *pre, int cls, int musl,
                                char **out, char *buf, char *kept, int *glibc)
{
    if (!filter_preload(pre, cls, musl, kept, glibc))
        return envp;
    build_env(out, envp, kept, buf);
    return out;
}

/* The argument vector for glibc-compat's shell: argv[0] and options from
 * the interpreter line, the script, then the script's own arguments. For
 * "#!/bin/sh" argv[0] is "/bin/sh", so bash runs as POSIX sh. out holds
 * argc + MAX_OPTS + 3 pointers. */
static void script_argv(char **out, const struct shebang *sb, const char *path, char *const argv[],
                        size_t argc)
{
    size_t k = 0;
    out[k++] = (char *)sb->argv0;
    for (int i = 0; i < sb->nopts; i++)
        out[k++] = sb->opts[i];
    out[k++] = (char *)path;
    for (size_t i = 1; i < argc; i++)
        out[k++] = argv[i];
    out[k] = NULL;
}

static size_t count(char *const v[])
{
    size_t n = 0;
    while (v[n])
        n++;
    return n;
}

/* --- exec ------------------------------------------------------------------------ */

static int has_text(const char *s, const char *text)
{
    for (; *s; s++)
        if (s_prefix(s, text))
            return 1;
    return 0;
}

/* Does env, called with these arguments and this environment, run a program
 * and hand it glibc libraries from LD_PRELOAD, in a way that GNU env and the
 * system (FreeBSD) env handle alike? Only then does glibc-compat's GNU env
 * stand in, so that for launcher lines env has the same effect and exit
 * status whatever LD_PRELOAD holds (its messages and -v output differ).
 * Everything else stays with the system env:
 *  - printing the environment (GNU env quotes names and values with special
 *    characters);
 *  - options that only one of the two has (-L, -P, -U; -a and the long
 *    options), and values the system env refuses (an assignment without a
 *    name, -u with an empty name or one with "=");
 *  - a program that gets no LD_PRELOAD (-i, -, -u LD_PRELOAD) or is looked
 *    up without PATH (-i, -, -u PATH, or none in envp: musl also searches
 *    /usr/local/bin), unless an assignment sets LD_PRELOAD;
 *  - -S, whose string the two do not split quite alike, unless the string
 *    sets LD_PRELOAD.
 * An assignment that sets LD_PRELOAD, in the arguments or in the string of
 * -S, always brings in GNU env when a program follows: the system env would
 * hand what it sets to a musl program unchecked. inherited says whether the
 * caller's own LD_PRELOAD holds glibc libraries to hand on; without them only
 * such an assignment counts. */
static int env_runs_program(char *const argv[], size_t argc, char *const envp[], int inherited)
{
    int preload = inherited;                     /* env's LD_PRELOAD reaches the program */
    int path = env_value(envp, "PATH") != NULL; /* the program is looked up through PATH */
    int split = 0;                               /* -S without LD_PRELOAD in its string */
    size_t i = 1;
    while (i < argc) {
        const char *a = argv[i];
        if (a[0] != '-')
            break;
        i++;
        if (a[1] == '-' && a[2])
            return 0; /* a long option */
        if (a[1] == '-') {
            /* "--" ends the options; a "-" right after it is still -i */
            if (i < argc && s_eq(argv[i], "-")) {
                i++;
                preload = path = 0;
            }
            break;
        }
        if (!a[1]) { /* "-" is -i and ends the options */
            preload = path = 0;
            break;
        }
        for (const char *o = a + 1; *o; o++) {
            if (*o == 'i') {
                preload = path = 0;
            } else if (*o == 'C' || *o == 'S' || *o == 'u') {
                const char *v = o + 1; /* the value, here or in the next argument */
                if (!*v) {
                    if (i == argc)
                        return 0;
                    v = argv[i++];
                }
                if (*o == 'S') {
                    if (has_text(v, "LD_PRELOAD="))
                        return 1;
                    split = 1;
                } else if (*o == 'u') {
                    if (!*v || has_char(v, '='))
                        return 0;
                    if (s_eq(v, "LD_PRELOAD"))
                        preload = 0;
                    else if (s_eq(v, "PATH"))
                        path = 0;
                }
                break;
            } else if (*o != '0' && *o != 'v') {
                return 0;
            }
        }
    }
    int assigned = 0; /* an assignment sets LD_PRELOAD to something */
    for (; i < argc && has_char(argv[i], '='); i++) {
        const char *v = argv[i];
        if (v[0] == '=')
            return 0;
        if (s_prefix(v, "LD_PRELOAD=")) {
            assigned = v[sizeof "LD_PRELOAD=" - 1] != 0;
            preload = 0;
        } else if (s_prefix(v, "PATH=")) {
            path = 1;
        }
    }
    if (assigned)
        return i < argc || split;
    if (split || i == argc)
        return 0;
    return preload && (path || has_slash(argv[i]));
}

/* The system program at path that glibc-compat has a glibc stand-in for:
 * sh and bash (Steam starts every game with "/bin/sh -c"), and env when it
 * runs a program: launchers such as mangohud and gamemoderun hand LD_PRELOAD
 * on through it with their own library added ("exec env
 * LD_PRELOAD=$LD_PRELOAD:... PROGRAM"), and the musl env would give the
 * glibc libraries that arrive that way to a musl PROGRAM, which dies of
 * them. */
static int stand_in_kind(const char *path, char *const argv[], size_t argc,
                         char *const envp[])
{
    if (is_system_program(path, "env"))
        return env_runs_program(argv, argc, envp, 1) ? T_ENV : T_PASS;
    return shell_by_path(path);
}

/* Does an argument after argv[0] mention "LD_PRELOAD="? A cheap test that
 * comes before anything else when the caller hands on no glibc library. */
static int mentions_preload(char *const argv[])
{
    if (!argv[0])
        return 0;
    for (size_t i = 1; argv[i]; i++)
        if (has_text(argv[i], "LD_PRELOAD="))
            return 1;
    return 0;
}

/* The caller hands on no glibc library in LD_PRELOAD (it has none, or only
 * musl libraries), but path is the system env and its own arguments set
 * LD_PRELOAD for the program it runs: glibc-compat's GNU env stands in all
 * the same. It is a glibc program, so this library looks after the
 * LD_PRELOAD that it sets when it runs the program. */
static int env_sets_preload(const char *path, char *const argv[], char *const envp[])
{
    return mentions_preload(argv) && is_system_program(path, "env") &&
           env_runs_program(argv, count(argv), envp, 0);
}

/* glibc-compat's glibc program in place of the system one of this kind
 * (T_SH_SCRIPT: sh, T_BASH_SCRIPT: bash, T_ENV: env). */
static const char *stand_in(int kind)
{
    if (kind == T_SH_SCRIPT)
        return GLIBC_COMPAT_SH;
    if (kind == T_ENV)
        return GLIBC_COMPAT_ENV;
    return GLIBC_COMPAT_BASH;
}

/* The arguments for glibc-compat's program in place of the system one:
 * unchanged, but bash standing in for sh runs as POSIX sh whatever argv[0]
 * is (bash goes by its name otherwise). out holds argc + 3 pointers. */
static char *const *shell_argv(char **out, int kind, char *const argv[], size_t argc)
{
    if (kind != T_SH_SCRIPT || !argc)
        return argv;
    size_t k = 0;
    out[k++] = argv[0];
    out[k++] = (char *)"-o";
    out[k++] = (char *)"posix";
    for (size_t i = 1; i < argc; i++)
        out[k++] = argv[i];
    out[k] = NULL;
    return out;
}

/* The care path: LD_PRELOAD is set, or env's arguments set it (envp and argv
 * are not NULL). sh_fallback reproduces execvp's "run it with the shell" on
 * ENOEXEC. */
static int compat_execve(const char *path, char *const argv[], char *const envp[],
                         int sh_fallback)
{
    const char *pre = env_value(envp, "LD_PRELOAD");
    if (!pre || !*pre) {
        /* nothing to hand on: only env that sets LD_PRELOAD needs care */
        if (env_sets_preload(path, argv, envp))
            real_execve(GLIBC_COMPAT_ENV, argv, envp);
        if (sh_fallback)
            return real_execvpe(path, argv, envp);
        return real_execve(path, argv, envp);
    }
    size_t nenv = count(envp), argc = count(argv), plen = s_len(pre);
    if (nenv > MAX_ENV || argc > MAX_ARGS || plen > MAX_PRELOAD) {
        /* Too much to filter: unchanged, but with execvp's shell fallback
         * (path has a slash, so execvpe runs it directly). */
        if (sh_fallback)
            return real_execvpe(path, argv, envp);
        return real_execve(path, argv, envp);
    }

    /* One set of buffers serves both kinds of environment: an exec that
     * succeeds does not return, so they are only rebuilt after a failure. */
    char kept[plen + 1];
    char buf[plen + sizeof "LD_PRELOAD="];
    char *nenvp[nenv + 1];

    struct shebang sb;
    int cls = 2;
    int kind = classify(path, &sb, &cls, 0);
    int via_sh = 0;
    if (kind == T_PASS || kind == T_NO_FORMAT) {
        /* a glibc program (or a static one): without musl libraries */
        real_execve(path, argv, preload_env(envp, pre, cls, 0, nenvp, buf, kept, NULL));
        if (!sh_fallback || ERRNO != ENOEXEC_)
            return -1;
        /* execvp runs such a file with /bin/sh, like a "#!/bin/sh" script
         * (the kernel has already checked the execute permission) */
        s_copy(sb.interp, "/bin/sh", sizeof "/bin/sh");
        sb.argv0 = sb.interp;
        sb.nopts = 0;
        kind = T_SH_SCRIPT;
        via_sh = 1;
    }

    int glibc;
    char *const *clean = preload_env(envp, pre, cls, 1, nenvp, buf, kept, &glibc);
    if (kind == T_FOREIGN) {
        /* The system shell itself (Steam starts every game with "/bin/sh
         * -c") or env, with glibc libraries to hand on, or env that sets
         * LD_PRELOAD itself: glibc-compat's glibc program in its place keeps
         * them for what it starts. */
        int prog = glibc ? stand_in_kind(path, argv, argc, envp)
                         : env_sets_preload(path, argv, envp) ? T_ENV : T_PASS;
        if (!prog)
            return real_execve(path, argv, clean);
        char *sargv[argc + 3];
        real_execve(stand_in(prog), shell_argv(sargv, prog, argv, argc),
                    preload_env(envp, pre, cls, 0, nenvp, buf, kept, NULL));
        /* glibc-compat's program is missing: the system one, without the
         * glibc libraries */
        return real_execve(path, argv, preload_env(envp, pre, cls, 1, nenvp, buf, kept, NULL));
    }

    /* A script for the system shell. glibc-compat's shell gets LD_PRELOAD
     * without the musl libraries, which would kill it. */
    char *nargv[argc + MAX_OPTS + 3];
    script_argv(nargv, &sb, path, argv, argc);
    if (glibc && (via_sh || may_exec(path))) {
        real_execve(stand_in(kind), nargv, preload_env(envp, pre, cls, 0, nenvp, buf, kept, NULL));
        clean = preload_env(envp, pre, cls, 1, nenvp, buf, kept, NULL);
    }
    /* Not needed, not executable (the kernel reports why), or glibc-compat's
     * shell is missing: the usual way, without the glibc libraries. */
    if (via_sh)
        return real_execve("/bin/sh", nargv, clean);
    return real_execve(path, argv, clean);
}

static int do_execve(const char *path, char *const argv[], char *const envp[])
{
    resolve();
    if (!real_execve) {
        ERRNO = ENOSYS_;
        return -1;
    }
    const char *pre = envp ? env_value(envp, "LD_PRELOAD") : NULL;
    if (!path || !argv || ((!pre || !*pre) && (!envp || !mentions_preload(argv))) || !is_active())
        return real_execve(path, argv, envp);
    return compat_execve(path, argv, envp, 0);
}

/* execvpe's search, done here so that every candidate goes through
 * compat_execve; the rules follow glibc. */
static int compat_execvpe(const char *file, char *const argv[], char *const envp[])
{
    if (!*file) {
        ERRNO = ENOENT_;
        return -1;
    }
    if (has_slash(file))
        return compat_execve(file, argv, envp, 1);
    size_t flen = s_len(file);
    if (flen > 255) {
        ERRNO = ENAMETOOLONG_;
        return -1;
    }
    const char *path = env_value(environ, "PATH");
    if (!path)
        path = "/bin:/usr/bin";
    char buf[4096 + 256 + 2];
    int eacces = 0;
    for (const char *d = path;; d++) {
        const char *e = d;
        while (*e && *e != ':')
            e++;
        size_t dlen = (size_t)(e - d);
        if (dlen < 4096) {
            size_t k = 0;
            if (dlen) {
                s_copy(buf, d, dlen);
                k = dlen;
                buf[k++] = '/';
            }
            s_copy(buf + k, file, flen + 1);
            compat_execve(buf, argv, envp, 1);
            switch (ERRNO) {
            case EACCES_:
                eacces = 1;
                break;
            case ENOENT_:
            case ESTALE_:
            case ENOTDIR_:
            case ENODEV_:
            case ETIMEDOUT_:
                break;
            default:
                return -1;
            }
        }
        if (!*e)
            break;
        d = e;
    }
    if (eacces)
        ERRNO = EACCES_;
    return -1;
}

static int do_execvpe(const char *file, char *const argv[], char *const envp[])
{
    resolve();
    if (!real_execvpe) {
        ERRNO = ENOSYS_;
        return -1;
    }
    const char *pre = envp ? env_value(envp, "LD_PRELOAD") : NULL;
    if (!file || !argv || ((!pre || !*pre) && (!envp || !mentions_preload(argv))) || !is_active())
        return real_execvpe(file, argv, envp);
    return compat_execvpe(file, argv, envp);
}

EXPORT int execve(const char *path, char *const argv[], char *const envp[])
{
    return do_execve(path, argv, envp);
}

EXPORT int execv(const char *path, char *const argv[])
{
    return do_execve(path, argv, environ);
}

EXPORT int execvpe(const char *file, char *const argv[], char *const envp[])
{
    return do_execvpe(file, argv, envp);
}

EXPORT int execvp(const char *file, char *const argv[])
{
    return do_execvpe(file, argv, environ);
}

/* execl, execle and execlp collect their arguments on the stack like glibc. */
#define COLLECT_ARGS(arg, ap, argc)                                                  \
    do {                                                                             \
        va_start(ap, arg);                                                           \
        argc = 0;                                                                    \
        if (arg) {                                                                   \
            argc = 1;                                                                \
            while (va_arg(ap, const char *))                                         \
                argc++;                                                              \
        }                                                                            \
        va_end(ap);                                                                  \
    } while (0)

#define FILL_ARGS(arg, ap, argv, argc)                                               \
    do {                                                                             \
        va_start(ap, arg);                                                           \
        if (arg) {                                                                   \
            argv[0] = (char *)arg;                                                   \
            for (size_t i_ = 1; i_ < argc; i_++)                                     \
                argv[i_] = va_arg(ap, char *);                                       \
        }                                                                            \
        argv[argc] = NULL;                                                           \
        va_end(ap);                                                                  \
    } while (0)

EXPORT int execl(const char *path, const char *arg, ...)
{
    va_list ap;
    size_t argc;
    COLLECT_ARGS(arg, ap, argc);
    char *argv[argc + 1];
    FILL_ARGS(arg, ap, argv, argc);
    return do_execve(path, argv, environ);
}

EXPORT int execlp(const char *file, const char *arg, ...)
{
    va_list ap;
    size_t argc;
    COLLECT_ARGS(arg, ap, argc);
    char *argv[argc + 1];
    FILL_ARGS(arg, ap, argv, argc);
    return do_execvpe(file, argv, environ);
}

EXPORT int execle(const char *path, const char *arg, ...)
{
    va_list ap;
    size_t argc = 0;
    va_start(ap, arg);
    if (arg) {
        argc = 1;
        while (va_arg(ap, const char *))
            argc++;
    }
    char *const *envp = va_arg(ap, char *const *);
    va_end(ap);
    char *argv[argc + 1];
    FILL_ARGS(arg, ap, argv, argc);
    return do_execve(path, argv, envp);
}

EXPORT int fexecve(int fd, char *const argv[], char *const envp[])
{
    resolve();
    if (!real_fexecve) {
        ERRNO = ENOSYS_;
        return -1;
    }
    const char *pre = envp ? env_value(envp, "LD_PRELOAD") : NULL;
    if (fd < 0 || !argv || !pre || !*pre || !is_active())
        return real_fexecve(fd, argv, envp);
    size_t nenv = count(envp), plen = s_len(pre);
    if (nenv > MAX_ENV || plen > MAX_PRELOAD)
        return real_fexecve(fd, argv, envp);

    char path[32] = "/proc/self/fd/";
    char digits[12];
    int nd = 0;
    unsigned v = (unsigned)fd;
    do
        digits[nd++] = (char)('0' + v % 10);
    while ((v /= 10) && nd < 11);
    size_t k = sizeof "/proc/self/fd/" - 1;
    while (nd)
        path[k++] = digits[--nd];
    path[k] = 0;

    /* glibc (and static) programs lose the musl libraries, musl programs the
     * glibc ones. Scripts keep the system shell here (there is no path to
     * hand to another one), so they lose the glibc libraries as well. */
    struct shebang sb;
    int cls = 2;
    int kind = classify(path, &sb, &cls, 0);
    int musl = kind != T_PASS && kind != T_NO_FORMAT;
    char kept[plen + 1];
    char buf[plen + sizeof "LD_PRELOAD="];
    char *nenvp[nenv + 1];
    return real_fexecve(fd, argv, preload_env(envp, pre, cls, musl, nenvp, buf, kept, NULL));
}

/* --- posix_spawn ------------------------------------------------------------------ */

static int do_spawn(pid_t *pid, const char *path, const spawn_actions_ *fa,
                    const spawnattr_ *attr, char *const argv[], char *const envp[])
{
    const char *pre = envp ? env_value(envp, "LD_PRELOAD") : NULL;
    if (!path || !argv || !pre || !*pre || !is_active()) {
        /* nothing to hand on: only env that sets LD_PRELOAD needs care */
        if (path && argv && envp && env_sets_preload(path, argv, envp) && is_active() &&
            real_posix_spawn(pid, GLIBC_COMPAT_ENV, fa, attr, argv, envp) == 0)
            return 0;
        return real_posix_spawn(pid, path, fa, attr, argv, envp);
    }
    size_t nenv = count(envp), argc = count(argv), plen = s_len(pre);
    if (nenv > MAX_ENV || argc > MAX_ARGS || plen > MAX_PRELOAD)
        return real_posix_spawn(pid, path, fa, attr, argv, envp);

    char kept[plen + 1];
    char buf[plen + sizeof "LD_PRELOAD="];
    char *nenvp[nenv + 1];
    struct shebang sb;
    int cls = 2;
    int kind = classify(path, &sb, &cls, 0);
    /* a glibc program (or a static one): without musl libraries */
    if (kind == T_PASS || kind == T_NO_FORMAT)
        return real_posix_spawn(pid, path, fa, attr, argv,
                                preload_env(envp, pre, cls, 0, nenvp, buf, kept, NULL));
    int glibc;
    int dropped = filter_preload(pre, cls, 1, kept, &glibc);
    /* No glibc library to hand on, but env sets LD_PRELOAD itself:
     * glibc-compat's GNU env, without the musl libraries. */
    if (!glibc && kind == T_FOREIGN && env_sets_preload(path, argv, envp) &&
        real_posix_spawn(pid, GLIBC_COMPAT_ENV, fa, attr, argv,
                         preload_env(envp, pre, cls, 0, nenvp, buf, kept, NULL)) == 0)
        return 0;
    if (!dropped)
        return real_posix_spawn(pid, path, fa, attr, argv, envp);

    /* glibc libraries to hand on: glibc-compat's glibc program keeps them,
     * without the musl ones, in place of the system shell itself (Steam
     * starts every game with "/bin/sh -c") or env, and for a script for the
     * system shell. */
    if (glibc) {
        int prog = kind == T_FOREIGN ? stand_in_kind(path, argv, argc, envp) : T_PASS;
        if (prog) {
            char *sargv[argc + 3];
            if (real_posix_spawn(pid, stand_in(prog), fa, attr,
                                 shell_argv(sargv, prog, argv, argc),
                                 preload_env(envp, pre, cls, 0, nenvp, buf, kept, NULL)) == 0)
                return 0;
        }
        if ((kind == T_SH_SCRIPT || kind == T_BASH_SCRIPT) && may_exec(path)) {
            char *nargv[argc + MAX_OPTS + 3];
            script_argv(nargv, &sb, path, argv, argc);
            if (real_posix_spawn(pid, stand_in(kind), fa, attr, nargv,
                                 preload_env(envp, pre, cls, 0, nenvp, buf, kept, NULL)) == 0)
                return 0;
        }
    }
    /* None, or glibc-compat's program did not start: the usual way, without
     * the glibc libraries. */
    return real_posix_spawn(pid, path, fa, attr, argv,
                            preload_env(envp, pre, cls, 1, nenvp, buf, kept, NULL));
}

EXPORT int posix_spawn(pid_t *pid, const char *path, const spawn_actions_ *fa,
                       const spawnattr_ *attr, char *const argv[], char *const envp[])
{
    resolve();
    if (!real_posix_spawn)
        return ENOSYS_;
    return do_spawn(pid, path, fa, attr, argv, envp);
}

EXPORT int posix_spawnp(pid_t *pid, const char *file, const spawn_actions_ *fa,
                        const spawnattr_ *attr, char *const argv[], char *const envp[])
{
    resolve();
    if (!real_posix_spawnp || !real_posix_spawn)
        return ENOSYS_;
    const char *pre = envp ? env_value(envp, "LD_PRELOAD") : NULL;
    if (!file || !*file || !argv || ((!pre || !*pre) && (!envp || !mentions_preload(argv))) ||
        !is_active())
        return real_posix_spawnp(pid, file, fa, attr, argv, envp);
    if (has_slash(file))
        return do_spawn(pid, file, fa, attr, argv, envp);
    size_t flen = s_len(file);
    if (flen > 255)
        return ENAMETOOLONG_;
    const char *path = env_value(environ, "PATH");
    if (!path)
        path = "/bin:/usr/bin";
    char buf[4096 + 256 + 2];
    int eacces = 0;
    for (const char *d = path;; d++) {
        const char *e = d;
        while (*e && *e != ':')
            e++;
        size_t dlen = (size_t)(e - d);
        if (dlen < 4096) {
            size_t k = 0;
            if (dlen) {
                s_copy(buf, d, dlen);
                k = dlen;
                buf[k++] = '/';
            }
            s_copy(buf + k, file, flen + 1);
            if (access(buf, X_OK_) == 0) {
                int r = do_spawn(pid, buf, fa, attr, argv, envp);
                if (r == 0)
                    return 0;
                if (r == EACCES_)
                    eacces = 1;
                else if (r != ENOENT_ && r != ENOTDIR_ && r != ESTALE_ && r != ENODEV_ &&
                         r != ETIMEDOUT_)
                    return r;
            } else if (ERRNO == EACCES_) {
                eacces = 1;
            }
        }
        if (!*e)
            break;
        d = e;
    }
    return eacces ? EACCES_ : ENOENT_;
}

/* --- system() and popen() ---------------------------------------------------------- */

static mutex_ system_lock;
static int system_users;
static struct sigaction_ system_intr, system_quit;

static int have_shell(void)
{
    return access(GLIBC_COMPAT_SH, X_OK_) == 0;
}

/* glibc-compat's shell must not get musl libraries in LD_PRELOAD (they
 * would kill it). For a copy of env without them, which pre (env's
 * LD_PRELOAD) needs: returns the number of pointers and sets *plen, the
 * length of pre; returns 0 when env itself will do. */
static size_t shell_env_size(char *const *env, const char *pre, size_t *plen)
{
    *plen = 0;
    size_t n = pre ? s_len(pre) : 0;
    if (!n || n > MAX_PRELOAD)
        return 0;
    size_t nenv = count(env);
    if (nenv > MAX_ENV)
        return 0;
    *plen = n;
    return nenv + 1;
}

/* POSIX system(): SIGINT and SIGQUIT are ignored and SIGCHLD is blocked
 * while the command runs, as glibc does. Cancellation is held off until the
 * signal state is restored (glibc kills the child instead; either way the
 * process is left in order). */
EXPORT int system(const char *cmd)
{
    resolve();
    if (!is_active() || !have_shell())
        return real_system ? real_system(cmd) : -1;
    if (!cmd)
        return 1;

    int cancel;
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE_, &cancel);
    struct sigaction_ ign = {0};
    ign.handler = SIG_IGN_;
    sigemptyset(&ign.mask);
    sigset_t_ block, omask;
    sigemptyset(&block);
    sigaddset(&block, SIGCHLD_);

    pthread_mutex_lock(&system_lock);
    if (system_users++ == 0) {
        sigaction(SIGINT_, &ign, &system_intr);
        sigaction(SIGQUIT_, &ign, &system_quit);
    }
    pthread_mutex_unlock(&system_lock);
    sigprocmask(SIG_BLOCK_, &block, &omask);

    sigset_t_ reset;
    sigemptyset(&reset);
    if (system_intr.handler != SIG_IGN_)
        sigaddset(&reset, SIGINT_);
    if (system_quit.handler != SIG_IGN_)
        sigaddset(&reset, SIGQUIT_);
    spawnattr_ attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setsigmask(&attr, &omask);
    posix_spawnattr_setsigdefault(&attr, &reset);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGDEF_ | POSIX_SPAWN_SETSIGMASK_);

    char *argv[] = {(char *)"sh", (char *)"-c", (char *)"--", (char *)cmd, NULL};
    char *const *env = environ;
    const char *pre = env_value(env, "LD_PRELOAD");
    size_t plen, nptr = shell_env_size(env, pre, &plen);
    char kept[plen + 1];
    char buf[plen + sizeof "LD_PRELOAD="];
    char *nenvp[nptr ? nptr : 1];
    if (nptr)
        env = preload_env(env, pre, 2, 0, nenvp, buf, kept, NULL);
    pid_t pid;
    int status;
    int err = real_posix_spawn(&pid, GLIBC_COMPAT_SH, NULL, &attr, argv, env);
    posix_spawnattr_destroy(&attr);
    if (err == 0) {
        while (waitpid(pid, &status, 0) < 0) {
            if (ERRNO != EINTR_) {
                status = -1;
                break;
            }
        }
    } else {
        status = 127 << 8; /* the shell could not be started */
    }

    int saved = ERRNO;
    pthread_mutex_lock(&system_lock);
    if (--system_users == 0) {
        sigaction(SIGINT_, &system_intr, NULL);
        sigaction(SIGQUIT_, &system_quit, NULL);
    }
    pthread_mutex_unlock(&system_lock);
    sigprocmask(SIG_SETMASK_, &omask, NULL);
    pthread_setcancelstate(cancel, NULL);
    ERRNO = saved;
    pthread_testcancel();
    return status;
}

/* Open popen() streams. Lookups take no lock: fclose() looks here for every
 * stream, also in fork() children and signal handlers, where a lock held by
 * another thread (or by the interrupted code) would hang it. A slot is
 * claimed by moving f from NULL to SLOT_BUSY, filled, then published with
 * the stream; it is taken back by moving f from the stream to NULL.
 * popen() itself is serialised by popen_lock, like glibc's: from the scan of
 * the other streams to the publication of the new one, so that no shell
 * inherits a stream another popen() is still setting up. */
#define POPEN_SLOTS 4096
#define SLOT_BUSY ((FILE_ *)1)

static mutex_ popen_lock;

/* In a fork() child the locks may be held by a thread that does not exist
 * there any more, and the system() calls of other threads, which system_users
 * counts, do not go on there either. The child keeps the SIGINT and SIGQUIT
 * dispositions it was forked with. */
static void zero_bytes(void *v, size_t n)
{
    unsigned char *p = v;
    for (size_t i = 0; i < n; i++)
        p[i] = 0;
}
static void locks_reset_in_child(void)
{
    zero_bytes(&popen_lock, sizeof popen_lock);
    zero_bytes(&system_lock, sizeof system_lock);
    system_users = 0;
}

static struct {
    FILE_ *f;
    pid_t pid;
    int fd;
} popen_slots[POPEN_SLOTS];
static int popen_used;  /* slots ever used: lookups stop here */
static int popen_count; /* streams currently open: 0 means fclose() needs no lookup */

static int claim_slot(void)
{
    for (int i = 0; i < POPEN_SLOTS; i++) {
        FILE_ *expected = NULL;
        if (__atomic_compare_exchange_n(&popen_slots[i].f, &expected, SLOT_BUSY, 0,
                                        __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {
            int used = __atomic_load_n(&popen_used, __ATOMIC_RELAXED);
            while (used < i + 1 &&
                   !__atomic_compare_exchange_n(&popen_used, &used, i + 1, 1, __ATOMIC_RELEASE,
                                                __ATOMIC_RELAXED))
                ;
            return i;
        }
    }
    return -1;
}

/* The pid of popen() stream f, which is forgotten; 0 if f is not one. */
static pid_t take_stream(FILE_ *f)
{
    int used = __atomic_load_n(&popen_used, __ATOMIC_ACQUIRE);
    for (int i = 0; i < used; i++) {
        if (__atomic_load_n(&popen_slots[i].f, __ATOMIC_ACQUIRE) != f)
            continue;
        pid_t pid = popen_slots[i].pid;
        FILE_ *expected = f;
        if (__atomic_compare_exchange_n(&popen_slots[i].f, &expected, NULL, 0, __ATOMIC_ACQ_REL,
                                        __ATOMIC_RELAXED)) {
            __atomic_sub_fetch(&popen_count, 1, __ATOMIC_RELEASE);
            return pid;
        }
    }
    return 0;
}

EXPORT FILE_ *popen(const char *cmd, const char *mode)
{
    resolve();
    if (!cmd || !mode || !is_active() || !have_shell())
        return real_popen ? real_popen(cmd, mode) : NULL;
    int do_read = 0, do_write = 0, do_cloexec = 0;
    for (const char *m = mode; *m; m++) {
        if (*m == 'r')
            do_read = 1;
        else if (*m == 'w')
            do_write = 1;
        else if (*m == 'e')
            do_cloexec = 1;
        else {
            ERRNO = EINVAL_;
            return NULL;
        }
    }
    if (do_read == do_write) {
        ERRNO = EINVAL_;
        return NULL;
    }

    /* The shell's environment comes first: checking the LD_PRELOAD entries
     * opens and reads them (cancellation points), so nothing may be held
     * yet. */
    char *const *env = environ;
    const char *pre = env_value(env, "LD_PRELOAD");
    size_t plen, nptr = shell_env_size(env, pre, &plen);
    char kept[plen + 1];
    char buf[plen + sizeof "LD_PRELOAD="];
    char *nenvp[nptr ? nptr : 1];
    if (nptr)
        env = preload_env(env, pre, 2, 0, nenvp, buf, kept, NULL);

    int slot = claim_slot();
    if (slot < 0) {
        ERRNO = EMFILE_;
        return NULL;
    }
    int fds[2];
    if (pipe2(fds, O_CLOEXEC_) < 0) {
        __atomic_store_n(&popen_slots[slot].f, NULL, __ATOMIC_RELEASE);
        return NULL;
    }
    int parent = do_read ? fds[0] : fds[1];
    int child = do_read ? fds[1] : fds[0];
    int target = do_read ? 1 : 0;

    int cancel;
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE_, &cancel);
    pthread_mutex_lock(&popen_lock);
    spawn_actions_ fa;
    posix_spawn_file_actions_init(&fa);
    /* dup2 onto itself clears close-on-exec (glibc >= 2.29) */
    posix_spawn_file_actions_adddup2(&fa, child, target);
    /* POSIX: streams of earlier popen() calls are closed in the new child */
    int used = __atomic_load_n(&popen_used, __ATOMIC_ACQUIRE);
    for (int i = 0; i < used; i++) {
        FILE_ *o = __atomic_load_n(&popen_slots[i].f, __ATOMIC_ACQUIRE);
        if (o && o != SLOT_BUSY && popen_slots[i].fd != target)
            posix_spawn_file_actions_addclose(&fa, popen_slots[i].fd);
    }

    char *argv[] = {(char *)"sh", (char *)"-c", (char *)"--", (char *)cmd, NULL};
    pid_t pid;
    int err = real_posix_spawn(&pid, GLIBC_COMPAT_SH, &fa, NULL, argv, env);
    posix_spawn_file_actions_destroy(&fa);
    close(child);
    FILE_ *f = NULL;
    if (!err) {
        if (!do_cloexec)
            fcntl(parent, F_SETFD_, 0);
        f = real_fdopen(parent, do_read ? "r" : "w");
        err = f ? 0 : ERRNO;
        if (f) {
            popen_slots[slot].pid = pid;
            popen_slots[slot].fd = parent;
            __atomic_add_fetch(&popen_count, 1, __ATOMIC_RELEASE);
            __atomic_store_n(&popen_slots[slot].f, f, __ATOMIC_RELEASE);
        } else {
            close(parent);
            __atomic_store_n(&popen_slots[slot].f, NULL, __ATOMIC_RELEASE);
        }
        pthread_mutex_unlock(&popen_lock);
        if (!f) {
            int status;
            while (waitpid(pid, &status, 0) < 0 && ERRNO == EINTR_)
                ;
        }
    } else {
        close(parent);
        __atomic_store_n(&popen_slots[slot].f, NULL, __ATOMIC_RELEASE);
        pthread_mutex_unlock(&popen_lock);
    }
    pthread_setcancelstate(cancel, NULL);
    if (!f)
        ERRNO = err;
    return f;
}

/* Close a popen() stream and wait for its shell, as glibc's pclose() does. */
static int finish_popen(pid_t pid, FILE_ *f)
{
    real_fclose(f);
    int cancel, status;
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE_, &cancel);
    while (waitpid(pid, &status, 0) < 0) {
        if (ERRNO != EINTR_) {
            status = -1;
            break;
        }
    }
    pthread_setcancelstate(cancel, NULL);
    int saved = ERRNO;
    pthread_testcancel();
    ERRNO = saved;
    return status;
}

EXPORT int pclose(FILE_ *f)
{
    resolve();
    pid_t pid = f ? take_stream(f) : 0;
    if (!pid)
        return real_pclose ? real_pclose(f) : -1;
    return finish_popen(pid, f);
}

/* glibc's popen() streams also wait for the command when closed with
 * fclose(); programs rely on that. */
EXPORT int fclose(FILE_ *f)
{
    resolve();
    if (f && __atomic_load_n(&popen_count, __ATOMIC_ACQUIRE)) {
        pid_t pid = take_stream(f);
        if (pid)
            return finish_popen(pid, f);
    }
    if (!real_fclose) {
        ERRNO = ENOSYS_;
        return -1;
    }
    return real_fclose(f);
}

/* --- setup ------------------------------------------------------------------------- */

__attribute__((constructor)) static void glibc_compat_preload_init(void)
{
    is_active();
    /* no DSO handle: the library is never unloaded */
    __register_atfork(NULL, NULL, locks_reset_in_child, NULL);
}
