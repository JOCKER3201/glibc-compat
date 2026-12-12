/*
 * test/libcrypt-check.c — glibc's old libcrypt API, called the way programs
 * linked against glibc's own libcrypt.so.1 call it: through the symbol
 * version GLIBC_2.2.5 (GLIBC_2.0 on i386). Every result is compared with a
 * known answer (the hashes agree with musl's crypt, the DES block is the
 * textbook example).
 *
 * test/sandbox-check.sh builds it for both ABIs without libc headers or start
 * files, linked against the libc.so.6 and libcrypt.so.1 of the assembled
 * tree. The entry point writes one line per check and exits with status 0
 * when every check passed, 1 otherwise.
 */

#if defined(__x86_64__)
#define API "GLIBC_2.2.5"
#elif defined(__i386__)
#define API "GLIBC_2.0"
#else
#error "x86_64 and i386 only"
#endif

typedef __SIZE_TYPE__ size_t;

long write(int fd, const void *buf, size_t count);
void exit(int status) __attribute__((noreturn));

/* references to the old versions, as in programs linked before glibc 2.28 */
char *old_crypt(const char *key, const char *salt);
char *old_crypt_r(const char *key, const char *salt, void *data);
char *old_fcrypt(const char *key, const char *salt);
void old_setkey(const char *key);
void old_setkey_r(const char *key, void *data);
void old_encrypt(char *block, int edflag);
void old_encrypt_r(char *block, int edflag, void *data);
__asm__(".symver old_crypt, crypt@" API);
__asm__(".symver old_crypt_r, crypt_r@" API);
__asm__(".symver old_fcrypt, fcrypt@" API);
__asm__(".symver old_setkey, setkey@" API);
__asm__(".symver old_setkey_r, setkey_r@" API);
__asm__(".symver old_encrypt, encrypt@" API);
__asm__(".symver old_encrypt_r, encrypt_r@" API);

/*
 * The struct crypt_data of glibc's libcrypt took 131232 bytes (x86_64);
 * programs pass buffers of that size. Zeroed, as the API requires before the
 * first call. One for crypt_r, one for setkey_r and encrypt_r.
 */
static char crypt_r_data[131232] __attribute__((aligned(16)));
static char des_r_data[131232] __attribute__((aligned(16)));

static int failures;

static size_t length(const char *s)
{
    size_t n = 0;
    while (s[n])
        n++;
    return n;
}

static void say(const char *s)
{
    write(1, s, length(s));
}

static int same(const char *a, const char *b)
{
    if (!a || !b)
        return 0;
    while (*a && *a == *b) {
        a++;
        b++;
    }
    return *a == *b;
}

static void check(const char *what, const char *got, const char *want)
{
    if (same(got, want)) {
        say("ok   ");
        say(what);
        say("\n");
        return;
    }
    failures++;
    say("FAIL ");
    say(what);
    say(": got ");
    say(got ? got : "(null)");
    say(", want ");
    say(want);
    say("\n");
}

/* 16 hex digits <-> the 64 "bits" (one char each, 0 or 1) of a DES block */
static void to_bits(const char *hex, char *bits)
{
    for (int i = 0; i < 16; i++) {
        int c = hex[i];
        int v = c <= '9' ? c - '0' : c - 'A' + 10;
        for (int b = 0; b < 4; b++)
            bits[i * 4 + b] = (char)((v >> (3 - b)) & 1);
    }
}

static const char *to_hex(const char *bits)
{
    static char hex[17];
    for (int i = 0; i < 16; i++) {
        int v = 0;
        for (int b = 0; b < 4; b++)
            v = (v << 1) | (bits[i * 4 + b] & 1);
        hex[i] = (char)(v < 10 ? '0' + v : 'A' + v - 10);
    }
    hex[16] = 0;
    return hex;
}

static const char SHA512[] =
    "$6$saltsalt$qFmFH.bQmmtXzyBY0s9v7Oicd2z4XSIecDzlB5KiA2/jctKu9YterLp8wwnSq.qc.eoxqOmSuNp2xS0ktL3nh/";
static const char SHA256[] = "$5$saltsalt$gOjOtoMpVhru2uyjeJSEc/JaLQWOXMNmlOnj6T4AtC.";
static const char MD5[] = "$1$saltsalt$qjXMvbEw8oaL.CzflDtaK/";
static const char DES[] = "abJnggxhB/yWI";
static const char BCRYPT[] = "$2b$05$abcdefghijklmnopqrstuuWG29KuyeAicPCJODk1zjyGvyQUU2awu";

/* key 133457799BBCDFF1, plaintext 0123456789ABCDEF */
static const char DES_KEY[] = "133457799BBCDFF1";
static const char DES_PLAIN[] = "0123456789ABCDEF";
static const char DES_CIPHER[] = "85E813540F0AB405";

__attribute__((force_align_arg_pointer, noreturn, used)) void libcrypt_check(void)
{
    char key[64], block[64];

    check("crypt sha512crypt", old_crypt("password", "$6$saltsalt$"), SHA512);
    check("crypt sha256crypt", old_crypt("password", "$5$saltsalt$"), SHA256);
    check("crypt md5crypt", old_crypt("password", "$1$saltsalt$"), MD5);
    check("crypt descrypt", old_crypt("password", "ab"), DES);
    check("crypt bcrypt", old_crypt("password", "$2b$05$abcdefghijklmnopqrstuu"), BCRYPT);
    check("crypt_r sha512crypt", old_crypt_r("password", "$6$saltsalt$", crypt_r_data), SHA512);
    check("crypt_r descrypt", old_crypt_r("password", "ab", crypt_r_data), DES);
    check("fcrypt descrypt", old_fcrypt("password", "ab"), DES);

    to_bits(DES_KEY, key);
    to_bits(DES_PLAIN, block);
    old_setkey(key);
    old_encrypt(block, 0);
    check("setkey + encrypt", to_hex(block), DES_CIPHER);
    old_encrypt(block, 1);
    check("encrypt (decrypt)", to_hex(block), DES_PLAIN);

    to_bits(DES_PLAIN, block);
    old_setkey_r(key, des_r_data);
    old_encrypt_r(block, 0, des_r_data);
    check("setkey_r + encrypt_r", to_hex(block), DES_CIPHER);
    old_encrypt_r(block, 1, des_r_data);
    check("encrypt_r (decrypt)", to_hex(block), DES_PLAIN);

    exit(failures ? 1 : 0);
}
