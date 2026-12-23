// SPDX-License-Identifier: GPL-3.0-or-later
// Linux/glibc probe fixture. Static ikernel and real CPU capabilities are unaffected.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/utsname.h>
#include <unistd.h>

static const char *overlay(const char *path, char *storage) {
    if (strcmp(path, "/proc/cpuinfo") && strcmp(path, "/proc/version") &&
        strcmp(path, "/system/build.prop") && strcmp(path, "/proc/sys/kernel/osrelease"))
        return path;
    const char *root = getenv("A17_PROFILE");
    if (!root) root = "build/spoof_fs";
    int n = snprintf(storage, PATH_MAX, "%s%s", root, path);
    if (n < 0 || n >= PATH_MAX) {
        errno = ENAMETOOLONG;
        return NULL;
    }
    return storage;
}

int uname(struct utsname *info) {
    if (syscall(SYS_uname, info)) return -1;
    char buf[PATH_MAX], release[sizeof info->release + 1];
    const char *path = overlay("/proc/sys/kernel/osrelease", buf);
    if (!path) return -1;
    int fd = syscall(SYS_openat, AT_FDCWD, path, O_RDONLY | O_CLOEXEC, 0);
    if (fd < 0) return -1;
    ssize_t n = read(fd, release, sizeof release);
    int saved = errno;
    close(fd);
    if (n < 0) {
        errno = saved;
        return -1;
    }
    while (n && (release[n-1] == '\n' || release[n-1] == '\r')) n--;
    if (!n || (size_t)n >= sizeof info->release) {
        errno = EINVAL;
        return -1;
    }
    memcpy(info->release, release, n);
    info->release[n] = 0;
    strcpy(info->machine, "aarch64");
    return 0;
}

static int redirected_open(int dir, const char *path, int flags, va_list args) {
    mode_t mode = __OPEN_NEEDS_MODE(flags) ? va_arg(args, mode_t) : 0;
    char buf[PATH_MAX];
    if (!(flags & (O_ACCMODE | O_CREAT | O_TRUNC))) {
        path = overlay(path, buf);
        if (!path) return -1;
        if (path == buf) dir = AT_FDCWD;
    }
    return syscall(SYS_openat, dir, path, flags, mode);
}

int openat(int dir, const char *path, int flags, ...) {
    va_list args;
    va_start(args, flags);
    int fd = redirected_open(dir, path, flags, args);
    va_end(args);
    return fd;
}

int open(const char *path, int flags, ...) {
    va_list args;
    va_start(args, flags);
    int fd = redirected_open(AT_FDCWD, path, flags, args);
    va_end(args);
    return fd;
}

FILE *fopen(const char *path, const char *mode) {
    FILE *(*next)(const char *, const char *) = dlsym(RTLD_NEXT, "fopen");
    if (!next) {
        errno = ENOSYS;
        return NULL;
    }
    char buf[PATH_MAX];
    if (*mode == 'r' && !strchr(mode, '+')) path = overlay(path, buf);
    return path ? next(path, mode) : NULL;
}

extern __typeof(open) open64 __attribute__((alias("open"), copy(open)));
extern __typeof(openat) openat64 __attribute__((alias("openat"), copy(openat)));
extern __typeof(fopen) fopen64 __attribute__((alias("fopen"), copy(fopen)));
