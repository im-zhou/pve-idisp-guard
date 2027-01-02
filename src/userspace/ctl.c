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

static int codec(const char *bdf)
{
    if (strcmp(bdf, "0000:00:1f.3")) return 2;
    char pattern[128];
    snprintf(pattern, sizeof(pattern), "/sys/bus/pci/devices/%s/sound/card*/hwC*D2", bdf);
    glob_t nodes = {0};
    if (glob(pattern, 0, NULL, &nodes) || nodes.gl_pathc != 1) {
        globfree(&nodes);
        puts("[]");
        return 1;
    }
    char device[PATH_MAX];
    snprintf(device, sizeof(device), "/dev/snd/%s", strrchr(nodes.gl_pathv[0], '/') + 1);
    globfree(&nodes);

    json_object *array = json_object_new_array();
    json_object *entry = json_object_new_object();
    json_object_object_add(entry, "device", json_object_new_string(device));
    struct verb v = {.verb = 0xf0000};
    int version, fd = open(device, O_RDWR | O_NONBLOCK | O_CLOEXEC);
    bool queried = fd >= 0 && !ioctl(fd, HDA_VERSION, &version) && !ioctl(fd, HDA_VERB, &v);
    if (queried) {
        char vendor[20];
        snprintf(vendor, sizeof(vendor), "0x%08x", v.response);
        json_object_object_add(entry, "vendor_response", json_object_new_string(vendor));
    } else json_object_object_add(entry, "error", json_object_new_string(strerror(errno)));
    if (fd >= 0) close(fd);
    json_object_array_add(array, entry);
    puts(json_object_to_json_string_ext(array, JSON_C_TO_STRING_PRETTY));
    json_object_put(array);
    return queried && v.response == 0x8086281c ? 0 : 1;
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
#define IDISP_FUNCTIONS_PATH "/opt/pve-idisp-guard/bin/idisp-functions.sh"
#endif
#ifndef IDISP_CTL_PATH
#define IDISP_CTL_PATH "/opt/pve-idisp-guard/bin/idisp-ctl"
#endif
#ifndef IDISP_DAEMON_PATH
#define IDISP_DAEMON_PATH "/opt/pve-idisp-guard/bin/idisp-daemon"
#endif

enum argument_kind { VM_CONFIG, HOST_REQUIRED, HOST_OPTIONAL, HOST_NONE };
struct admin_action {
    enum argument_kind kind;
    const char *name, *args, *description;
};

static const struct admin_action actions[] = {
    {VM_CONFIG,     "status",        "CONFIG",                 "Show service and recovery state."},
    {VM_CONFIG,     "check",         "CONFIG",                 "Check kernel, driver selection and PCI profile."},
    {VM_CONFIG,     "prepare",       "CONFIG",                 "Prepare boot state with the VM stopped."},
    {VM_CONFIG,     "activate",      "CONFIG [--replace-hook]", "Set up passthrough, QEMU and the VM hook."},
    {VM_CONFIG,     "re-enroll",     "CONFIG",                 "Review changes and update the VM baseline."},
    {VM_CONFIG,     "enable",        "CONFIG",                 "Enable and start the recovery service."},
    {VM_CONFIG,     "disable",       "CONFIG",                 "Stop and disable the recovery service."},
    {VM_CONFIG,     "inhibit",       "CONFIG",                 "Suspend recovery until unlocked."},
    {VM_CONFIG,     "unlock",        "CONFIG [--reset-budget]", "Unlock recovery. Keep the budget by default."},
    {HOST_NONE,     "hardware-check", "",                      "Check native host hardware before DKMS or VM setup."},
    {HOST_REQUIRED, "dkms-install",  "SOURCE_ROOT",            "Install or upgrade the host driver from source."},
    {HOST_NONE,     "dkms-status",   "",                       "Show installed, selected and loaded drivers."},
    {HOST_REQUIRED, "dkms-remove",   "VERSION",                "Remove from all kernels and delete source."},
    {HOST_OPTIONAL, "driver-update", "[--force] [--check]",    "Check or switch the host driver for this boot."},
};

static void show_help(FILE *out, const struct admin_action *action)
{
    if (action) {
        fprintf(out, "Usage: idisp-ctl %s%s%s\n%s\n", action->name, *action->args ? " " : "",
                action->args, action->description);
    } else {
        fputs("idisp-ctl - Manage Intel display audio recovery on Proxmox VE\n\n"
              "Usage: idisp-ctl ACTION [ARGS]\n"
              "       idisp-ctl help [ACTION]\n"
              "       idisp-ctl -h | --help\n"
              "       idisp-ctl -v | --version\n\n"
              "VM commands (root required)\n", out);
        for (size_t i = 0; i < sizeof(actions) / sizeof(actions[0]); i++) {
            const struct admin_action *a = &actions[i];
            if (i && actions[i - 1].kind == VM_CONFIG && a->kind != VM_CONFIG)
                fputs("\nHost driver commands (root required)\n", out);
            fprintf(out, "  %s %-*s  %s\n", a->name, 31 - (int)strlen(a->name), a->args, a->description);
        }
    }
    if (!action || action->kind == VM_CONFIG)
        fputs("\nCONFIG is a VMID (100..999999, no leading zeros) or a file path.\n"
              "A VMID selects /opt/pve-idisp-guard/config/<VMID>.conf and must match\n"
              "the VMID inside. Both activate and enable require this default path.\n"
              "Stop the VM before prepare, activate or re-enroll.\n", out);
    if (action && !strcmp(action->name, "hardware-check"))
        fputs("\nRun as root with no arguments. Stop guests using the pair, confirm native\n"
              "driver ownership and turn on an external display. No DKMS module or VM\n"
              "configuration is required. The check never resets or rebinds devices.\n"
              "\nChecks\n"
              "  PVE kernel, GPU and HDA PCI IDs, HDA IOMMU group and native drivers\n"
              "  PCI reset methods, display codec at address 2, GPU render node and\n"
              "  enabled DRM connectors\n"
              "\nResults\n"
              "  PASS   The host meets this prerequisite.\n"
              "  FAIL   Resolve the reported issue and rerun the check.\n"
              "  SKIP   A failed prerequisite prevented this check.\n"
              "\nExit status\n"
              "  0  Host preflight passed. Verify display routing and guest resets separately.\n"
              "  1  One or more checks failed.\n"
              "  2  Invalid arguments or missing root privileges.\n"
              "\nHelp\n"
              "  idisp-ctl hardware-check -h | --help\n"
              "  idisp-ctl help hardware-check\n", out);
    if (!action || !strcmp(action->name, "driver-update"))
        fputs("Before driver-update, stop guests using the pair and wait for recovery to be idle.\n"
              "--force recaptures native state and reloads an idle driver. --check only runs preflight.\n", out);
    if (!action)
        fputs("\nExamples\n"
              "  idisp-ctl hardware-check\n"
              "  idisp-ctl status 102\n"
              "  idisp-ctl status /opt/pve-idisp-guard/config/102.conf\n"
              "  idisp-ctl dkms-install .\n"
              "  idisp-ctl driver-update --check\n"
              "\nNative query: codec BDF (HDMI codec at address 2)\n"
              "Internal interfaces: --config FILE ACTION [ARG] | hook FILE VMID PHASE\n", out);
}

static int shell_dispatch(const char *mode, int argc, char **argv)
{
#ifndef IDISP_TESTING
    if (geteuid()) { fprintf(stderr, "root required\n"); return 2; }
#endif
    char **args = calloc((size_t)argc + 3, sizeof(*args));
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
    if (argc < 2 || (argc == 2 && (help_flag(argv[1]) || !strcmp(argv[1], "help")))) {
        show_help(stdout, NULL);
        return 0;
    }
    if (argc == 2 && version_flag(argv[1])) {
        puts("idisp-ctl " IDISP_VERSION);
        return 0;
    }
    if (!strcmp(argv[1], "--config")) return shell_dispatch("runtime", argc, argv);
    if (!strcmp(argv[1], "hook")) return shell_dispatch("hook", argc - 1, argv + 1);
    bool topic = argc == 3 && !strcmp(argv[1], "help");
    const char *name = topic ? argv[2] : argv[1];
    for (size_t i = 0; i < sizeof(actions) / sizeof(actions[0]); i++) {
        if (strcmp(name, actions[i].name)) continue;
        if (argc == 2 && (actions[i].kind == VM_CONFIG || actions[i].kind == HOST_REQUIRED)) {
            show_help(stderr, &actions[i]);
            return 2;
        }
        bool help = topic;
        for (int j = 2; j < argc; j++) {
            if (help_flag(argv[j])) help = true;
        }
        if (help) {
            show_help(stdout, &actions[i]);
            return 0;
        }
        return shell_dispatch("admin", argc, argv);
    }
    if (argc == 3 && !strcmp(argv[1], "identity")) {
        struct identity id;
        if (strlen(argv[2]) >= PATH_MAX) return 2;
        int rc = identity_current(argv[2], &id);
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
        unsigned vmid = (unsigned)strtoul(argv[2], NULL, 10);
        char token[512];
        if (vmid < 100 || stop_token(vmid, token, sizeof(token))) return 1;
        puts(token); return 0;
    }
    if (strcmp(argv[1], "codec") && strcmp(argv[1], "pci-command") && strcmp(argv[1], "action")) {
        fprintf(stderr, "Unknown command or invalid arguments: %s\nTry 'idisp-ctl help'.\n", name);
        return 2;
    }
    if (geteuid()) { fprintf(stderr, "root required\n"); return 2; }
    if (argc == 3 && !strcmp(argv[1], "codec")) return codec(argv[2]);
    if (argc == 4 && !strcmp(argv[1], "pci-command")) return pci_command(argv[2], argv[3]);
    if (argc == 4 && !strcmp(argv[1], "action")) {
        struct settings s; struct identity id; struct qmp q;
        if (settings_load(argv[2], &s) || identity_current(s.pidfile, &id) != 1 || qmp_open(&q, &s, id)) return 1;
        int rc = (!strcmp(argv[3], "reset") || !strcmp(argv[3], "shutdown")) ? qmp_action(&q, argv[3]) : -1;
        qmp_close(&q); return rc ? 1 : 0;
    }
    fprintf(stderr, "usage: idisp-ctl identity PIDFILE | proc PID | descendant PID START | stop-token VMID | codec BDF | pci-command BDF MODE | action CONFIG reset|shutdown\n");
    return 2;
}
