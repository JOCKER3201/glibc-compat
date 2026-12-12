pkgname = "glibc-compat"
pkgver = "0.0.1_p202612120909"
pkgrel = 0
archs = ["x86_64"]
# gcompat puts its own loader at the glibc loader's path. vmware-workstation
# up to r3 registers a libcrypt.so.1 of its own (crypt only) through
# ld.so.conf.d, which ld.so.cache would put before the complete one here:
# programs that need crypt_r and the rest of the old API would then fail.
# glibc-compat-nvidia is the separate NVIDIA package of older releases, which
# update-nvidia replaces; update-nvidia downloads NVIDIA's installer with curl
# and unpacks it with bsdtar.
depends = [
    "!gcompat",
    "!glibc-compat-nvidia",
    "!vmware-workstation<25.0.0_p24995812-r4",
    "curl",
    "libarchive-progs",
]
# The trigger runs update-nvidia (it follows the host's NVIDIA driver) and
# rebuilds ld.so.cache: when glibc-compat itself is installed or upgraded,
# when a package registers or removes library directories in ld.so.conf.d,
# and when the host's NVIDIA driver package (Chimera's nvidia*-libs, which
# fills /usr/lib/nvidia/wine and /usr/lib/gbm) is installed, upgraded or
# removed. pre-deinstall removes what update-nvidia set up. Keep this list in
# step with package-apk.sh.
triggers = [
    "/usr/lib/glibc-compat/ld.so.conf.d",
    "/usr/lib/nvidia/wine",
    "/usr/lib/gbm",
]
pkgdesc = "Native glibc runtime for glibc programs on musl"
license = "custom:multiple"
url = "https://flathub.org"
# The tree that build.sh of glibc-compat (~/.git/glibc-compat) assembles from
# the flatpak runtimes installed on this machine, plus libcrypt.so.1 from Arch
# Linux's libxcrypt-compat packages (pinned there; license texts in
# /usr/lib/glibc-compat/licenses/libxcrypt). There is no download here: its
# cports-sources.sh packs the tree into sources/glibc-compat-<ver>/ and
# prints the pkgver and sha256 to put here.
source = f"./glibc-compat-{pkgver}.tar.zst"
sha256 = "32b1aa22fdd1ce39c518e5eff2fbfb8fb5042efea1d6299317ab27822a1cceb3"
# The runtimes stay at the very paths glibc and the libraries were built for,
# /usr/libexec and /usr/lib/locale included; nothing in the tree is a musl
# ELF. No metadata is generated from the files: an automatic so:, pc: or
# cmd: provider would let apk satisfy musl dependencies with glibc files.
options = [
    "!autosplit",
    "!check",
    "!lintlibexec",
    "!lintliblocale",
    "!scancmd",
    "!scandevelif",
    "!scanpkgconf",
    "!scanrundeps",
    "!scanservices",
    "!scanshlibs",
    "!scantrigdeps",
    "!strip",
    "etcfiles",
    "foreignelf",
    # keep the tree as assembled, empty directories included (the trigger
    # watches ld.so.conf.d, which update-nvidia fills)
    "keepempty",
    # prebuilt 32-bit libraries (ffmpeg, for one) relocate text
    "textrels",
]


def install(self):
    self.install_files("usr", ".")
    # ld.so.preload, the ld.so.cache link and the TLS trust links
    self.install_files("etc", ".")
    # Python bytecode that the Mesa extensions keep next to their license
    # texts (generator scripts); nothing runs it
    self.uninstall(
        "usr/lib/*/GL/default/share/licenses/**/__pycache__", glob=True
    )
    self.install_license("LICENSE")
