/* SPDX-License-Identifier: GPL-2.0-only */
#define _GNU_SOURCE
#include "guard.h"
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

struct verb { uint32_t verb, response; };
#define HDA_VERSION _IOR('H', 0x10, int)
#define HDA_VERB _IOWR('H', 0x11, struct verb)

static int codec(const char *bdf, const char *expected0, const char *expected2)
{
    char pattern[256];
    glob_t cards = {0};
    json_object *array = json_object_new_array();
    bool found0 = false, found2 = false;
    uint32_t wanted0 = (uint32_t)strtoul(expected0, NULL, 0), wanted2 = (uint32_t)strtoul(expected2, NULL, 0);
    if (strcmp(bdf, "0000:00:1f.3")) { json_object_put(array); return 2; }
    snprintf(pattern, sizeof(pattern), "/sys/bus/pci/devices/%s/sound/card*", bdf);
    int rc = glob(pattern, 0, NULL, &cards);
    if (rc) { globfree(&cards); json_object_put(array); puts("[]"); return 1; }
    for (size_t i = 0; i < cards.gl_pathc; i++) {
        char *card = strrchr(cards.gl_pathv[i], '/') + 5;
        glob_t nodes = {0};
        snprintf(pattern, sizeof(pattern), "/dev/snd/hwC%sD*", card);
        if (glob(pattern, 0, NULL, &nodes)) { globfree(&nodes); continue; }
        for (size_t j = 0; j < nodes.gl_pathc; j++) {
            json_object *entry = json_object_new_object();
            struct verb v = {.verb = 0xf0000};
            int version = 0, fd = open(nodes.gl_pathv[j], O_RDWR | O_NONBLOCK | O_CLOEXEC);
            json_object_object_add(entry, "device", json_object_new_string(nodes.gl_pathv[j]));
            if (fd >= 0 && !ioctl(fd, HDA_VERSION, &version) && !ioctl(fd, HDA_VERB, &v)) {
                char vendor[20]; snprintf(vendor, sizeof(vendor), "0x%08x", v.response);
                json_object_object_add(entry, "vendor_response", json_object_new_string(vendor));
                if (v.response == wanted0) found0 = true;
                if (v.response == wanted2) found2 = true;
            } else json_object_object_add(entry, "error", json_object_new_string(strerror(errno)));
            if (fd >= 0) close(fd);
            json_object_array_add(array, entry);
        }
        globfree(&nodes);
    }
    globfree(&cards);
    puts(json_object_to_json_string_ext(array, JSON_C_TO_STRING_PRETTY));
    json_object_put(array);
    return found0 && found2 ? 0 : 1;
}

static int pci_command(const char *bdf, const char *mode)
{
    char path[160];
    unsigned char command[2];
    if (strcmp(bdf, "0000:00:02.0") && strcmp(bdf, "0000:00:1f.3")) return 2;
    snprintf(path, sizeof(path), "/sys/bus/pci/devices/%s/config", bdf);
    int fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0 || pread(fd, command, 2, 4) != 2) { if (fd >= 0) close(fd); return 1; }
    unsigned value = command[0] | ((unsigned)command[1] << 8);
    value &= ~4U;
    if (!strcmp(mode, "memory")) value |= 2U;
    else if (strcmp(mode, "clear-master")) { close(fd); return 2; }
    command[0] = value & 255U; command[1] = value >> 8;
    int rc = pwrite(fd, command, 2, 4) == 2 ? 0 : 1;
    close(fd); return rc;
}

static int descendant(pid_t ancestor, unsigned long long start)
{
    struct identity expected = {.pid = ancestor, .start = start}, now;
    if (identity_read(ancestor, &now) || !identity_equal(expected, now)) return 1;
    pid_t pid = getppid();
    for (unsigned i = 0; i < 128 && pid > 1; i++) {
        if (pid == ancestor) return 0;
        char path[80], text[8192], *p, state;
        long parent;
        snprintf(path, sizeof(path), "/proc/%ld/stat", (long)pid);
        if (read_text(path, text, sizeof(text)) || !(p = strrchr(text, ')')) || sscanf(p + 2, "%c %ld", &state, &parent) != 2) return 1;
        if (parent <= 0 || parent >= INT_MAX || parent == pid) return 1;
        pid = (pid_t)parent;
    }
    return 1;
}

#ifndef IDISP_FUNCTIONS_PATH
#define IDISP_FUNCTIONS_PATH "/usr/libexec/pve-idisp-guard/idisp-functions.sh"
#endif
#ifndef IDISP_CTL_PATH
#define IDISP_CTL_PATH "/usr/sbin/idisp-ctl"
#endif
#ifndef IDISP_DAEMON_PATH
#define IDISP_DAEMON_PATH "/usr/libexec/pve-idisp-guard/idisp-daemon"
#endif

static int shell_dispatch(const char *mode, int argc, char **argv)
{
#ifndef IDISP_TESTING
    if (geteuid()) { fprintf(stderr, "root required\n"); return 2; }
#endif
    char **args = calloc((size_t)argc + 4, sizeof(*args));
    if (!args) return 1;
    args[0] = "/bin/bash";
    args[1] = IDISP_FUNCTIONS_PATH;
    args[2] = (char *)mode;
    for (int i = 1; i < argc; i++) args[i + 2] = argv[i];
    if (setenv("IDISP_CTL", IDISP_CTL_PATH, 1) ||
        setenv("IDISP_DAEMON", IDISP_DAEMON_PATH, 1)) { free(args); return 1; }
    execv(args[0], args);
    perror("control dispatch"); free(args); return 1;
}
int main(int argc, char **argv)
{
    if (argc > 1 && !strcmp(argv[1], "--config")) return shell_dispatch("runtime", argc, argv);
    if (argc > 1 && !strcmp(argv[1], "hook")) return shell_dispatch("hook", argc - 1, argv + 1);
    const char *actions[] = {"check", "prepare", "activate", "re-enroll", "enable", "disable", "inhibit", "status", "unlock", "rollback", "dkms-install", "dkms-status", "dkms-remove", "kernel-auto", "kernel-status", "kernel-approve", "driver-update"};
    for (size_t i = 0; i < sizeof(actions) / sizeof(actions[0]); i++)
        if (argc > 1 && !strcmp(argv[1], actions[i])) return shell_dispatch("admin", argc, argv);
    if (argc == 2 && !strcmp(argv[1], "--help")) {
        puts("usage: idisp-ctl ACTION CONFIG [ARG]\n"
             "actions: check prepare activate re-enroll enable disable inhibit status unlock rollback\n"
             "DKMS: dkms-install CONFIG SOURCE_ROOT | dkms-status CONFIG | dkms-remove CONFIG VERSION\n"
             "stopped VM: driver-update CONFIG [--check | --rollback] (current boot only)\n"
             "kernel selection: kernel-auto CONFIG | kernel-status CONFIG | kernel-approve CONFIG VALIDATED_MODULE\n"
             "internal interfaces: --config CONFIG ACTION [ARG]; hook CONFIG VMID PHASE\n"
             "native query: codec BDF VENDOR0 VENDOR2");
        return 0;
    }
    if (argc == 3 && !strcmp(argv[1], "identity")) {
        struct settings s = {0}; struct identity id;
        if (strlen(argv[2]) >= sizeof(s.pidfile)) return 2;
        strcpy(s.pidfile, argv[2]);
        int rc = identity_current(&s, &id);
        if (rc < 0) return 1;
        printf("%ld %llu\n", (long)id.pid, id.start); return 0;
    }
    if (argc == 3 && !strcmp(argv[1], "proc")) {
        struct identity id;
        if (identity_read((pid_t)strtol(argv[2], NULL, 10), &id)) return 1;
        printf("%ld %llu\n", (long)id.pid, id.start); return 0;
    }
    if (argc == 4 && !strcmp(argv[1], "descendant")) return descendant((pid_t)strtol(argv[2], NULL, 10), strtoull(argv[3], NULL, 10));
    if (argc == 3 && !strcmp(argv[1], "stop-token")) {
        struct settings s = {.vmid = (unsigned)strtoul(argv[2], NULL, 10)}; char token[512];
        if (s.vmid < 100 || stop_token(&s, token, sizeof(token))) return 1;
        puts(token); return 0;
    }
    if (geteuid()) { fprintf(stderr, "root required\n"); return 2; }
    if (argc == 5 && !strcmp(argv[1], "codec")) return codec(argv[2], argv[3], argv[4]);
    if (argc == 4 && !strcmp(argv[1], "pci-command")) return pci_command(argv[2], argv[3]);
    if (argc == 4 && !strcmp(argv[1], "action")) {
        struct settings s; struct identity id; struct qmp q;
        if (settings_load(argv[2], &s) || identity_current(&s, &id) != 1 || qmp_open(&q, &s, id)) return 1;
        int rc = (!strcmp(argv[3], "reset") || !strcmp(argv[3], "shutdown")) ? qmp_action(&q, argv[3]) : -1;
        qmp_close(&q); return rc ? 1 : 0;
    }
    fprintf(stderr, "usage: idisp-ctl identity PIDFILE | proc PID | descendant PID START | stop-token VMID | codec BDF VENDOR0 VENDOR2 | pci-command BDF MODE | action CONFIG reset|shutdown\n");
    return 2;
}
