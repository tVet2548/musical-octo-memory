// SPDX-License-Identifier: GPL-3.0-or-later
// Exercise libc directly: some coreutils use stat or raw syscalls before reading.
#include <assert.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/utsname.h>
#include <unistd.h>

int main(void) {
    struct utsname host;
    assert(uname(&host) == 0);
    assert(!strcmp(host.release, "fixture") && !strcmp(host.machine, "aarch64"));
    char buf[16];
    int cpu = open("/proc/cpuinfo", O_RDONLY);
    int version = openat(AT_FDCWD, "/proc/version", O_RDONLY);
    FILE *prop = fopen("/system/build.prop", "r");
    assert(read(cpu, buf, sizeof buf) == 8 && !memcmp(buf, "fixture\n", 8));
    assert(read(version, buf, sizeof buf) == 8 && !memcmp(buf, "fixture\n", 8));
    assert(prop && fgets(buf, sizeof buf, prop) && !strcmp(buf, "fixture\n"));
    fclose(prop);
    close(cpu);
    close(version);
}
