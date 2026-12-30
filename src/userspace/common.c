/* SPDX-License-Identifier: GPL-2.0-only */
#define _GNU_SOURCE
#include "guard.h"
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

bool help_flag(const char *arg)
{
    return !strcmp(arg, "-h") || !strcmp(arg, "--help");
}

bool version_flag(const char *arg)
{
    return !strcmp(arg, "-v") || !strcmp(arg, "--version");
}

uint64_t boot_seconds(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_BOOTTIME, &ts)) abort();
    return (uint64_t)ts.tv_sec;
}

int read_text(const char *path, char *out, size_t size)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    ssize_t n;
    if (fd < 0) return -1;
    n = read(fd, out, size - 1);
    close(fd);
    if (n < 0 || (size_t)n >= size - 1) return -1;
    out[n] = 0;
    while (n > 0 && isspace((unsigned char)out[n - 1])) out[--n] = 0;
    return 0;
}

int identity_read(pid_t pid, struct identity *out)
{
    char path[80], line[8192], *p, *end;
    unsigned field = 3;
    snprintf(path, sizeof(path), "/proc/%ld/stat", (long)pid);
    if (read_text(path, line, sizeof(line))) return -1;
    p = strrchr(line, ')');
    if (!p || p[1] != ' ') return -1;
    p += 2;
    if (*p == 'Z' || *p == 'X') { errno = ESRCH; return -1; }
    while (field < 22) {
        p = strchr(p, ' ');
        if (!p) return -1;
        p++; field++;
    }
    errno = 0;
    out->start = strtoull(p, &end, 10);
    if (errno || end == p || (*end && *end != ' ')) return -1;
    out->pid = pid;
    return 0;
}

int identity_current(const struct settings *s, struct identity *out)
{
    char line[64], *end;
    long pid;
    memset(out, 0, sizeof(*out));
    if (read_text(s->pidfile, line, sizeof(line))) return errno == ENOENT ? 0 : -1;
    errno = 0; pid = strtol(line, &end, 10);
    if (errno || *end || pid <= 1 || pid > INT_MAX) return -1;
    if (identity_read((pid_t)pid, out)) {
        memset(out, 0, sizeof(*out));
        return errno == ENOENT || errno == ESRCH ? 0 : -1;
    }
    return 1;
}

bool identity_equal(struct identity a, struct identity b)
{
    return a.pid == b.pid && a.start == b.start;
}

static int text_setting(char *out, size_t size, const char *value)
{
    if (value[0] != '/' || strlen(value) >= size || strstr(value, "..")) return -1;
    for (const char *p = value; *p; p++)
        if (!isalnum((unsigned char)*p) && !strchr("/._-", *p)) return -1;
    strcpy(out, value);
    return 0;
}

static int number(const char *value, unsigned *out)
{
    char *end;
    unsigned long n;
    errno = 0; n = strtoul(value, &end, 10);
    if (errno || !*value || *end || n > 999999) return -1;
    *out = (unsigned)n;
    return 0;
}

int settings_load(const char *path, struct settings *s)
{
    struct stat st;
    FILE *f;
    char line[8192];
    memset(s, 0, sizeof(*s));
    s->limit = 3; s->window = 600; s->delay = 5; s->delay_max = 120;
    s->stable = 300; s->close_timeout = 120; s->start_timeout = 180;
    s->history_keep = 3;
    strcpy(s->runtime, "/opt/pve-idisp-guard/bin/idisp-ctl");
    if (text_setting(s->config, sizeof(s->config), path) || lstat(path, &st) ||
        !S_ISREG(st.st_mode) || st.st_uid || (st.st_mode & 022)) return -1;
    f = fopen(path, "re");
    if (!f) return -1;
    while (fgets(line, sizeof(line), f)) {
        char *eq, *end = line + strlen(line);
        while (end > line && isspace((unsigned char)end[-1])) *--end = 0;
        if (!*line || *line == '#') continue;
        eq = strchr(line, '=');
        if (!eq) { fclose(f); return -1; }
        *eq++ = 0;
#define TEXT(k, dst) if (!strcmp(line, k)) { if (text_setting(s->dst, sizeof(s->dst), eq)) goto bad; continue; }
#define NUM(k, dst) if (!strcmp(line, k)) { if (number(eq, &s->dst)) goto bad; continue; }
        NUM("VMID", vmid) NUM("RESTART_LIMIT", limit) NUM("RESTART_WINDOW", window)
        NUM("BACKOFF_INITIAL", delay) NUM("BACKOFF_MAX", delay_max)
        NUM("STABLE_SECONDS", stable) NUM("CLOSE_TIMEOUT", close_timeout) NUM("START_TIMEOUT", start_timeout)
        NUM("HISTORY_KEEP", history_keep)
#ifdef IDISP_TESTING
        TEXT("RUNTIME", runtime) TEXT("QMP_SOCKET", socket) TEXT("PID_FILE", pidfile)
#endif
        /* The CLI validates hardware fields. GATEWAY is accepted only for legacy configs. */
        if (!strcmp(line, "PROFILE") || !strcmp(line, "GPU_BDF") || !strcmp(line, "HDA_BDF") ||
            !strcmp(line, "STORAGE") || !strcmp(line, "GATEWAY")) continue;
        goto bad;
#undef TEXT
#undef NUM
    }
    fclose(f);
    if (s->vmid < 100 || s->vmid > 999999 || !s->limit || s->limit > IDISP_MAX_EVENTS ||
        !s->window || !s->delay || s->delay > s->delay_max || !s->stable ||
        !s->close_timeout || !s->start_timeout || !s->history_keep || s->history_keep > 99 ||
        s->window > 86400 || s->delay_max > 86400 || s->stable > 86400 ||
        s->close_timeout > 3600 || s->start_timeout > 3600) return -1;
    const char *home = "/opt/pve-idisp-guard";
#ifdef IDISP_TESTING
    if (getenv("IDISP_TEST_HOME")) home = getenv("IDISP_TEST_HOME");
#endif
    if (snprintf(s->state, sizeof(s->state), "%s/vm/%u/runtime", home, s->vmid) >= (int)sizeof(s->state) ||
        snprintf(s->snapshots, sizeof(s->snapshots), "%s/vm/%u/snapshots", home, s->vmid) >= (int)sizeof(s->snapshots)) return -1;
    if (!*s->socket && snprintf(s->socket, sizeof(s->socket), "%s/idisp-qmp", s->state) >= (int)sizeof(s->socket)) return -1;
    if (!*s->pidfile) snprintf(s->pidfile, sizeof(s->pidfile), "/run/qemu-server/%u.pid", s->vmid);
    if (lstat(s->runtime, &st) || !S_ISREG(st.st_mode) || st.st_uid || (st.st_mode & 022) ||
        !(st.st_mode & 0111)) return -1;
    return 0;
bad:
    fclose(f);
    return -1;
}

int secure_dir(const char *path)
{
    struct stat st;
    return lstat(path, &st) || !S_ISDIR(st.st_mode) || st.st_uid || (st.st_mode & 022) ? -1 : 0;
}

json_object *load_json(const char *path)
{
    char buffer[65536];
    json_tokener *tok;
    json_object *obj;
    if (read_text(path, buffer, sizeof(buffer))) return NULL;
    tok = json_tokener_new();
    if (!tok) return NULL;
    json_tokener_set_flags(tok, JSON_TOKENER_STRICT);
    obj = json_tokener_parse_ex(tok, buffer, (int)strlen(buffer) + 1);
    if (json_tokener_get_error(tok) != json_tokener_success) {
        if (obj) json_object_put(obj);
        obj = NULL;
        errno = EINVAL;
    }
    json_tokener_free(tok);
    return obj;
}

int atomic_json(const char *path, json_object *obj)
{
    char temp[4096], parent[4096], *slash;
    const char *text = json_object_to_json_string_ext(obj, JSON_C_TO_STRING_PRETTY);
    int fd, dirfd, rc = -1;
    size_t size = strlen(text), done = 0;
    /* A retained temporary file from a reused PID must not block startup. */
    if (snprintf(temp, sizeof(temp), "%s.tmp.%ld.XXXXXX", path, (long)getpid()) >= (int)sizeof(temp)) return -1;
    fd = mkostemp(temp, O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -1;
    while (done < size) {
        ssize_t n = write(fd, text + done, size - done);
        if (n <= 0) goto out;
        done += (size_t)n;
    }
    if (write(fd, "\n", 1) != 1 || fsync(fd)) goto out;
    if (rename(temp, path)) goto out;
    snprintf(parent, sizeof(parent), "%s", path);
    slash = strrchr(parent, '/');
    if (!slash) goto out;
    *slash = 0;
    dirfd = open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dirfd < 0) goto out;
    rc = fsync(dirfd);
    close(dirfd);
out:
    close(fd);
    if (rc) unlink(temp);
    return rc;
}

int run_program(char *const argv[], const char *log, unsigned timeout)
{
    pid_t pid;
    int status;
    uint64_t deadline = boot_seconds() + timeout;
    pid = fork();
    if (pid < 0) return -1;
    if (!pid) {
        int fd = open(log ? log : "/dev/null", O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0600);
        int in = open("/dev/null", O_RDONLY);
        if (fd < 0 || in < 0) _exit(126);
        dup2(in, 0); dup2(fd, 1); dup2(fd, 2);
        close(in); close(fd);
        execv(argv[0], argv);
        _exit(127);
    }
    for (;;) {
        pid_t got = waitpid(pid, &status, WNOHANG);
        if (got == pid) return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
        if (got < 0 && errno != EINTR) return -1;
        if (boot_seconds() >= deadline) {
            /* Signal only our unreaped CLI child, never a VM or process group. */
            kill(pid, SIGTERM);
            for (unsigned i = 0; i < 50; i++) {
                if (waitpid(pid, &status, WNOHANG) == pid) return 124;
                usleep(100000);
            }
            kill(pid, SIGKILL);
            while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
            return 124;
        }
        usleep(100000);
    }
}

/* The controller lock serializes both log writers. Rotate on the next
 * open, so an active CLI always finishes writing to the file it opened. */
static void rotate_log(const struct settings *s, const char *name, const char *path)
{
    struct stat st;
    char from[8192], to[8192];
    if (lstat(path, &st) || !S_ISREG(st.st_mode) || st.st_size < 4 * 1024 * 1024) return;
    for (unsigned i = s->history_keep; i; i--) {
        snprintf(to, sizeof(to), "%s/%s.%u", s->snapshots, name, i);
        if (i == 1) {
            if (rename(path, to)) perror("rotate log");
        } else {
            snprintf(from, sizeof(from), "%s/%s.%u", s->snapshots, name, i-1);
            if (rename(from, to) && errno != ENOENT) { perror("rotate log"); return; }
        }
    }
}

/* systemd captures stdout. Keep the stable event codes and full diagnostics
 * in events.jsonl, and print only the caller's summary to the journal. */
void event_log(const struct settings *s, const char *event, const char *message,
               const char *summary, ...)
{
    va_list args;
    printf("VM %u | ", s->vmid);
    va_start(args, summary);
    vprintf(summary, args);
    va_end(args);
    putchar('\n');
    fflush(stdout);

    json_object *obj = json_object_new_object();
    char path[8192];
    int fd;
    json_object_object_add(obj, "time", json_object_new_int64((int64_t)time(NULL)));
    json_object_object_add(obj, "boottime", json_object_new_int64((int64_t)boot_seconds()));
    json_object_object_add(obj, "vmid", json_object_new_int((int)s->vmid));
    json_object_object_add(obj, "event", json_object_new_string(event));
    json_object_object_add(obj, "message", json_object_new_string(message));
    const char *text = json_object_to_json_string_ext(obj, JSON_C_TO_STRING_PLAIN);
    snprintf(path, sizeof(path), "%s/events.jsonl", s->state);
    rotate_log(s, "events.jsonl", path);
    fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd >= 0) { dprintf(fd, "%s\n", text); fsync(fd); close(fd); }
    json_object_put(obj);
}

int runtime_call(const struct settings *s, const char *action, const char *arg, const char *log)
{
    char *argv[] = {(char *)s->runtime, "--config", (char *)s->config,
                    (char *)action, (char *)arg, NULL};
    if (!arg) argv[4] = NULL;
    if (log && !strcmp(strrchr(log, '/') ? strrchr(log, '/')+1 : log, "control.log"))
        rotate_log(s, "control.log", log);
    return run_program(argv, log, s->start_timeout + 30);
}

int stop_token(const struct settings *s, char *out, size_t size)
{
    char path[4096], line[32768], best[512] = "none";
    const char *root = "/var/log/pve/tasks";
#ifdef IDISP_TESTING
    if (getenv("IDISP_TEST_TASK_DIR")) root = getenv("IDISP_TEST_TASK_DIR");
#endif
    unsigned long long best_time = 0, best_start = 0, best_pid = 0;
    /* PVE keeps current/recent tasks in active. Archive rotation can leave
     * index absent until the next append; the newest archive is index.1. */
    const char *files[] = {"active", "index", "index.1"};
    for (unsigned i = 0; i < sizeof(files) / sizeof(files[0]); i++) {
        snprintf(path, sizeof(path), "%s/%s", root, files[i]);
        FILE *f = fopen(path, "re");
        if (!f) {
            if (i && errno == ENOENT) continue;
            perror(path); return -1;
        }
        while (fgets(line, sizeof(line), f)) {
            char upid[512], node[128], type[80], vm[40];
            unsigned long long pid, start, when;
            if (sscanf(line, "%511s", upid) != 1 ||
                sscanf(upid, "UPID:%127[^:]:%llx:%llx:%llx:%79[^:]:%39[^:]:", node, &pid, &start, &when, type, vm) != 6) continue;
            char wanted[40]; snprintf(wanted, sizeof(wanted), "%u", s->vmid);
            if (strcmp(vm, wanted) || (strcmp(type, "qmstop") && strcmp(type, "qmshutdown") && strcmp(type, "hastop"))) continue;
            if (when > best_time || (when == best_time && (start > best_start || (start == best_start && pid > best_pid)))) {
                best_time = when; best_start = start; best_pid = pid;
                snprintf(best, sizeof(best), "%s", upid);
            }
        }
        if (ferror(f)) { int saved = errno; fclose(f); errno = saved; perror(path); return -1; }
        if (fclose(f)) { perror(path); return -1; }
    }
    if (strlen(best) >= size) return -1;
    strcpy(out, best);
    return 0;
}
