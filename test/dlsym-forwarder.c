/* A stand-in for hook libraries such as MangoHud's OpenGL shim: it exports
 * dlsym and calls glibc's from inside itself, so glibc starts every
 * RTLD_NEXT lookup after this library. test/sandbox-check.sh preloads it to
 * check that the handoff library still finds the real exec, spawn and stdio
 * functions. Linked against glibc's libc.so.6 without headers. */

typedef void *dlsym_fn(void *, const char *);
extern void *dlvsym(void *, const char *, const char *);

__attribute__((visibility("default"))) void *dlsym(void *handle, const char *name)
{
    static dlsym_fn *real;
    if (!real)
        real = (dlsym_fn *)dlvsym((void *)-1l, "dlsym", "GLIBC_2.34");
    void *found = real(handle, name);
    /* no tail call: glibc goes by the return address, which has to lie in
     * this library */
    __asm__ volatile("" ::: "memory");
    return found;
}
