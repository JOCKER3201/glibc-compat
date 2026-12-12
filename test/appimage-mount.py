#!/usr/bin/env python3
# test/appimage-mount.py — mount a classic AppImage with a given libfuse.so.2.
#
# Usage: test/appimage-mount.py APPIMAGE LIBDIR
#
# Runs "APPIMAGE --appimage-mount" with LD_LIBRARY_PATH=LIBDIR, the directory
# with the libfuse.so.2 under test, so the AppImage's runtime (AppImageKit's,
# a glibc program) dlopen()s that library and mounts through its helper. It
# waits for the mount point, checks that the runtime has that very library
# mapped (an AppImage with the static runtime would mount without it) and
# that the AppImage's files are there, stops the runtime and checks that the
# mount is gone. On success it prints "mounted and unmounted: <filesystem
# type>"; otherwise it exits with 1.
#
# Whatever happens (a silent runtime, an error, SIGTERM or SIGINT), it gives
# up after LIMIT seconds, kills the runtime's whole process group and lazily
# unmounts anything it left mounted.
#
# FUSE needs the setuid helper, so run it outside any user namespace.
import os
import selectors
import signal
import subprocess
import sys
import time

LIMIT = 60  # seconds for the whole run


class Abort(Exception):
    pass


def on_signal(signum, frame):
    raise Abort("stopped by signal %d" % signum)


def mounted_at(path):
    with open("/proc/self/mounts") as f:
        return [fields for fields in (line.split() for line in f) if fields[1] == path]


def kill_group(pgid, sig):
    try:
        os.killpg(pgid, sig)
    except ProcessLookupError:
        pass


def read_mount_point(runtime, deadline, output):
    """The first line of the runtime's output that is a directory, or None."""
    sel = selectors.DefaultSelector()
    sel.register(runtime.stdout, selectors.EVENT_READ)
    pending = b""
    while True:
        left = deadline - time.monotonic()
        if left <= 0:
            raise Abort("no mount point after %d seconds" % LIMIT)
        if not sel.select(timeout=min(left, 0.5)):
            continue
        chunk = os.read(runtime.stdout.fileno(), 4096)
        if not chunk:
            return None  # end of output: the runtime is gone
        pending += chunk
        while b"\n" in pending:
            line, pending = pending.split(b"\n", 1)
            text = line.decode(errors="replace").strip()
            if text.startswith("/") and os.path.isdir(text):
                return text
            if text:
                output.append(text)


def check(runtime, mount_point, library):
    """Problems with the mounted AppImage, as a list of messages."""
    problems = []
    entries = mounted_at(mount_point)
    fstype = entries[0][2] if entries else "?"
    if not fstype.startswith("fuse"):
        problems.append("%s is not a FUSE mount (%s)" % (mount_point, fstype))
    if not os.path.exists(os.path.join(mount_point, "AppRun")):
        problems.append("no AppRun in %s" % mount_point)
    try:
        with open("/proc/%d/maps" % runtime.pid) as f:
            mapped = any(line.rstrip("\n").endswith(" " + library) for line in f)
    except OSError as e:
        mapped = False
        problems.append("cannot read the runtime's maps: %s" % e)
    if not mapped:
        problems.append("the runtime did not load %s (not a classic AppImage?)" % library)
    return fstype, problems


def main():
    if len(sys.argv) != 3:
        print("usage: appimage-mount.py APPIMAGE LIBDIR", file=sys.stderr)
        return 2
    appimage, libdir = sys.argv[1], sys.argv[2]
    library = os.path.realpath(os.path.join(libdir, "libfuse.so.2"))
    if not os.path.isfile(library):
        print("no libfuse.so.2 in %s" % libdir)
        return 1
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGALRM):
        signal.signal(sig, on_signal)
    signal.alarm(LIMIT + 15)  # a backstop for anything that blocks
    deadline = time.monotonic() + LIMIT

    env = dict(os.environ, LD_LIBRARY_PATH=libdir)
    runtime = subprocess.Popen([appimage, "--appimage-mount"], env=env, stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, start_new_session=True)
    pgid = runtime.pid
    mount_point = None
    output = []
    try:
        mount_point = read_mount_point(runtime, deadline, output)
        if mount_point is None:
            print("no mount point (exit status %s):" % runtime.wait(timeout=5))
            for line in output:
                print("  " + line)
            return 1
        fstype, problems = check(runtime, mount_point, library)
        kill_group(pgid, signal.SIGTERM)
        try:
            runtime.wait(timeout=max(1, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            problems.append("the runtime did not stop on SIGTERM")
        while mounted_at(mount_point) and time.monotonic() < deadline:
            time.sleep(0.25)
        if mounted_at(mount_point):
            problems.append("%s is still mounted after the runtime stopped" % mount_point)
        for problem in problems:
            print(problem)
        if problems:
            return 1
        print("mounted and unmounted: %s" % fstype)
        return 0
    except Abort as e:
        print("%s; output so far:" % e)
        for line in output:
            print("  " + line)
        return 1
    finally:
        signal.alarm(0)
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(sig, signal.SIG_IGN)
        if runtime.poll() is None:
            kill_group(pgid, signal.SIGTERM)
            try:
                runtime.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
        # the FUSE process may outlive the runtime in its group
        kill_group(pgid, signal.SIGKILL)
        if runtime.poll() is None:
            runtime.wait()
        if mount_point and mounted_at(mount_point):
            subprocess.run(["/usr/bin/fusermount", "-u", "-z", mount_point],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


if __name__ == "__main__":
    sys.exit(main())
