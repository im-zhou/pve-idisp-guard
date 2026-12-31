/* SPDX-License-Identifier: GPL-2.0-only */
#define _GNU_SOURCE
#include "guard.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <time.h>

static volatile sig_atomic_t stopping;
static void stop_handler(int signal_number) { (void)signal_number; stopping = 1; }

/* guard/health defer to a pending PVE reboot. At the final start gate an
 * operator stop may also cancel the request with this status. */
enum { RUNTIME_CANCELLED = 75 };

/* QMP names and reasons are short identifiers. Never pass arbitrary strings,
 * control characters or serialized objects through to the journal. */
static const char *qmp_token(json_object *obj, const char *key)
{
    json_object *value;
    if (!json_object_object_get_ex(obj, key, &value) || !json_object_is_type(value, json_type_string))
        return NULL;
    const char *text = json_object_get_string(value);
    size_t len = json_object_get_string_len(value);
    if (!len || len > 64 || strspn(text, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-") != len)
        return NULL;
    return text;
}

static void log_qmp_event(const struct settings *s, json_object *event)
{
    json_object *data, *guest;
    const char *name = qmp_token(event, "event"), *reason = NULL, *source = "";
    if (json_object_object_get_ex(event, "data", &data) && json_object_is_type(data, json_type_object)) {
        reason = qmp_token(data, "reason");
        if (json_object_object_get_ex(data, "guest", &guest) && json_object_is_type(guest, json_type_boolean))
            source = json_object_get_boolean(guest) ? " guest=true" : " guest=false";
    }
    event_log(s, "qmp-event", json_object_to_json_string_ext(event, JSON_C_TO_STRING_PLAIN),
              "QMP %s%s%s%s", name ? name : "unknown", reason ? " reason=" : "", reason ? reason : "", source);
}

static void expire_attempts(const struct settings *s, const char *log)
{
    if (runtime_call(s, "expire-attempts", NULL, log))
        event_log(s, "history-cleanup-failed", "attempt", "Failed to prune recovery history");
}

static int save_phase(const struct settings *s, struct policy *p, const char *path, const char *phase)
{
    snprintf(p->phase, sizeof(p->phase), "%s", phase);
    if (policy_save(path, p)) {
        event_log(s, "state-write-failed", phase, "Failed to save recovery state (phase=%s)", phase);
        return -1;
    }
    return 0;
}

static int latch(const struct settings *s, struct policy *p, const char *path, const char *reason)
{
    p->locked = true;
    snprintf(p->reason, sizeof(p->reason), "%s", reason);
    event_log(s, "locked", reason, "Recovery locked (reason=%s)", reason);
    return save_phase(s, p, path, "locked");
}

static int status_running(struct qmp *q)
{
    json_object *reply = NULL, *status;
    if (qmp_command(q, "query-status", NULL, &reply)) return -1;
    bool ok = json_object_object_get_ex(reply, "status", &status) &&
              !strcmp(json_object_get_string(status), "running");
    json_object_put(reply);
    return ok ? 0 : -1;
}

static int recover(const struct settings *s, struct policy *p, const char *state_path,
                   struct identity old, const char *token, json_object *event)
{
    char dir[8192], log[8192], record[8192], current_token[512];
    unsigned delay = policy_delay(p, s);
    uint64_t begin = boot_seconds(), ready_at = begin + delay;
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts)) return latch(s, p, state_path, "read-clock-failed");
    snprintf(dir, sizeof(dir), "%s/attempt/%010lld%09ld-idXXXXXX", s->snapshots, (long long)ts.tv_sec, ts.tv_nsec);
    if (!mkdtemp(dir)) return latch(s, p, state_path, "cannot-create-attempt-log");
    if (snprintf(log, sizeof(log), "%s/runtime.log", dir) >= (int)sizeof(log) ||
        snprintf(record, sizeof(record), "%s/trigger.json", dir) >= (int)sizeof(record) ||
        atomic_json(record, event)) return latch(s, p, state_path, "cannot-save-trigger");
    int rc = runtime_call(s, "guard", NULL, log);
    if (rc == RUNTIME_CANCELLED) goto pve_reboot;
    if (rc) return latch(s, p, state_path, "configuration-or-kernel-changed");
    policy_prune(p, begin, s->window);
    if (p->count >= s->limit) return latch(s, p, state_path, "restart-rate-limit");
    if (save_phase(s, p, state_path, "backoff")) return -1;
    char detail[100]; snprintf(detail, sizeof(detail), "delay=%u recent=%u limit=%u", delay, p->count, s->limit);
    event_log(s, "reset-request", detail, "Reset requested, waiting %us (%u/%u starts used in %us)",
              delay, p->count, s->limit, s->window);
    if (runtime_call(s, "snapshot", dir, log)) return latch(s, p, state_path, "snapshot-or-scope-failed");
    while (!stopping) {
        struct identity now;
        int present = identity_current(s->pidfile, &now);
        if (present < 0 || stop_token(s->vmid, current_token, sizeof(current_token))) return latch(s, p, state_path, "identity-or-task-read-failed");
        if (strcmp(token, current_token)) {
            event_log(s, "restart-cancelled", "operator-stop-request", "Restart cancelled by operator stop request");
            return save_phase(s, p, state_path, "idle");
        }
        if (present && !identity_equal(now, old)) {
            event_log(s, "restart-cancelled", "new-process-started-externally", "Restart cancelled, VM already started externally");
            return save_phase(s, p, state_path, "idle");
        }
        rc = runtime_call(s, "guard", NULL, log);
        if (rc == RUNTIME_CANCELLED) goto pve_reboot;
        if (rc) return latch(s, p, state_path, "configuration-or-kernel-changed");
        struct identity old_check;
        bool old_gone = identity_read(old.pid, &old_check) || !identity_equal(old_check, old);
        if (!present && old_gone && boot_seconds() >= ready_at && !runtime_call(s, "ready", NULL, log)) break;
        if (boot_seconds() - begin >= s->close_timeout + delay) return latch(s, p, state_path, "native-return-timeout");
        sleep(1);
    }
    if (stopping) return save_phase(s, p, state_path, "idle");
    if (save_phase(s, p, state_path, "health"))
        return latch(s, p, state_path, "native-health-check-failed");
    rc = runtime_call(s, "health", dir, log);
    if (rc == RUNTIME_CANCELLED) goto pve_reboot;
    if (rc) return latch(s, p, state_path, "native-health-check-failed");
    if (stop_token(s->vmid, current_token, sizeof(current_token))) return latch(s, p, state_path, "task-read-failed");
    if (strcmp(token, current_token) || stopping) {
        event_log(s, "restart-cancelled", "operator-stop-after-health", "Restart cancelled after health check due to stop request");
        return save_phase(s, p, state_path, "idle");
    }
    if (policy_reserve(p, s, boot_seconds())) return latch(s, p, state_path, "restart-rate-limit");
    /* Reserve and fsync the attempt before launching a CLI. Never resume an
     * interrupted launch automatically after a daemon or host restart. */
    if (save_phase(s, p, state_path, "start")) return -1;
    rc = runtime_call(s, "start", token, log);
    if (rc == RUNTIME_CANCELLED) {
        event_log(s, "restart-cancelled", "operator-stop-or-pve-reboot-at-start-gate",
                  "Restart cancelled before launch due to operator stop or PVE reboot");
        return save_phase(s, p, state_path, "idle");
    }
    if (rc) return latch(s, p, state_path, "qm-start-failed-no-retry");
    struct identity next;
    if (identity_current(s->pidfile, &next) != 1 || identity_equal(next, old) || runtime_call(s, "live", "watch", log))
        return latch(s, p, state_path, "new-process-health-failed");
    event_log(s, "recovered", dir, "Recovery complete, VM restarted (logs=%s)", dir);
    return save_phase(s, p, state_path, "watch");

pve_reboot:
    event_log(s, "restart-cancelled", "pve-owns-reboot", "Restart cancelled, PVE is handling the reboot");
    return save_phase(s, p, state_path, "idle");
}

static void show_help(FILE *out)
{
    fputs("idisp-daemon - Monitor a Proxmox VE VM for display audio recovery\n\n"
          "Usage: idisp-daemon --config FILE [--unlock [--reset-budget]]\n"
          "       idisp-daemon help | -h | --help\n"
          "       idisp-daemon -v | --version\n\n"
          "Recovery options (root required)\n"
          "  --config FILE   Absolute path to a root-owned VM configuration file.\n"
          "  --unlock        Run health checks, clear the recovery lock and exit.\n"
          "  --reset-budget  Also clear the restart count. Requires --unlock.\n", out);
}

int main(int argc, char **argv)
{
    struct settings s;
    struct policy p;
    struct qmp q = {.fd = -1};
    struct identity watched = {0}, ignored = {0};
    char state_path[8192], lock_path[8192], boot[80], token[512] = "none", log[8192];
    bool unlock = false, reset_budget = false;
    if (argc == 2 && (help_flag(argv[1]) || !strcmp(argv[1], "help"))) {
        show_help(stdout);
        return 0;
    }
    if (argc == 2 && version_flag(argv[1])) {
        puts("idisp-daemon " IDISP_VERSION);
        return 0;
    }
    if (argc < 3 || strcmp(argv[1], "--config") || geteuid() || settings_load(argv[2], &s)) {
        show_help(stderr);
        return 2;
    }
    for (int i = 3; i < argc; i++) {
        if (!strcmp(argv[i], "--unlock")) unlock = true;
        else if (!strcmp(argv[i], "--reset-budget")) reset_budget = true;
        else return 2;
    }
    if (reset_budget && !unlock) return 2;
    umask(077);
    if (secure_dir(s.state) || secure_dir(s.snapshots) || read_text("/proc/sys/kernel/random/boot_id", boot, sizeof(boot))) return 2;
    snprintf(state_path, sizeof(state_path), "%s/recovery-state.json", s.state);
    snprintf(lock_path, sizeof(lock_path), "%s/recoverd.lock", s.state);
    snprintf(log, sizeof(log), "%s/control.log", s.state);
    int lock = open(lock_path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) { fprintf(stderr, "controller already running\n"); return 2; }
    /* Only the controller writes state and trigger JSON. Sweep before the
     * first write, while holding the same lock as recovery and unlock. */
    if (!unlock && runtime_call(&s, "cleanup-temporary", NULL, log))
        event_log(&s, "temporary-cleanup-failed", "startup", "Temporary file cleanup failed, see control.log");
    expire_attempts(&s, log);
    int loaded = policy_load(state_path, &p);
    if (loaded < 0) {
        event_log(&s, "state-invalid", "operator repair required; state retained",
                  "Invalid recovery state, repair %s manually", state_path);
        return 2;
    }
    if (loaded > 0) { snprintf(p.boot, sizeof(p.boot), "%s", boot); strcpy(p.phase, "idle"); }
    if (strcmp(p.boot, boot)) {
        p.count = 0; p.streak = 0; snprintf(p.boot, sizeof(p.boot), "%s", boot);
        if (!p.locked) strcpy(p.phase, "idle");
    }
    if (!strcmp(p.phase, "backoff") || !strcmp(p.phase, "health") || !strcmp(p.phase, "start"))
        if (latch(&s, &p, state_path, "interrupted-recovery")) return 2;
    if (unlock) {
        if (runtime_call(&s, "unlock-check", NULL, log)) {
            event_log(&s, "unlock-refused", "health gate failed", "Unlock refused, health check failed");
            return 2;
        }
        p.locked = false; p.reason[0] = 0; p.streak = 0;
        if (reset_budget) p.count = 0;
        event_log(&s, "unlocked", reset_budget ? "budget-reset-by-operator" : "budget-retained",
                  "Recovery unlocked, restart count %s", reset_budget ? "reset" : "retained");
        return save_phase(&s, &p, state_path, "idle") ? 2 : 0;
    }
    if (policy_save(state_path, &p)) return 2;
    struct sigaction action = {.sa_handler = stop_handler};
    sigemptyset(&action.sa_mask);
    sigaction(SIGTERM, &action, NULL); sigaction(SIGINT, &action, NULL);
    signal(SIGPIPE, SIG_IGN);
    if (p.locked)
        event_log(&s, "started", "persistent-lock-active", "Daemon started, recovery remains locked");
    else
        event_log(&s, "started", "waiting-for-running-vm", "Daemon started, waiting for VM to run");
    uint64_t armed_at = 0, guard_at = 0;
    while (!stopping) {
        if (p.locked) { sleep(1); continue; }
        struct identity current;
        int present = identity_current(s.pidfile, &current);
        if (present < 0) { if (latch(&s, &p, state_path, "pidfile-invalid")) break; continue; }
        if (!present || identity_equal(current, ignored)) {
            if (q.fd >= 0) { qmp_close(&q); watched.pid = 0; }
            if (strcmp(p.phase, "idle") && save_phase(&s, &p, state_path, "idle")) break;
            sleep(1); continue;
        }
        if (!watched.pid || !identity_equal(watched, current)) {
            qmp_close(&q); watched.pid = 0;
            /* Startup is already protected by the installed QEMU -action
             * argument; reconnecting here is not the pre-reset barrier. */
            if (runtime_call(&s, "guard", "watch", log)) { if (latch(&s, &p, state_path, "initial-guard-failed")) break; continue; }
            if (qmp_open(&q, &s, current)) { sleep(1); continue; }
            if (qmp_action(&q, "shutdown")) {
                qmp_close(&q); if (latch(&s, &p, state_path, "cannot-arm-qmp")) break; continue;
            }
            if (stop_token(s.vmid, token, sizeof(token))) {
                qmp_close(&q); if (latch(&s, &p, state_path, "task-read-failed")) break; continue;
            }
            watched = current; ignored.pid = 0; armed_at = boot_seconds(); guard_at = armed_at;
            if (save_phase(&s, &p, state_path, "watch")) break;
            event_log(&s, "armed", s.socket, "Monitoring QEMU (pid=%ld, reboot=shutdown)", (long)watched.pid);
        }
        json_object *event = NULL, *kind;
        int rc = qmp_next(&q, &event, 1);
        if (rc < 0) {
            qmp_close(&q); ignored = watched; watched.pid = 0;
            event_log(&s, "connection-closed", "no-reset-event-no-restart",
                      "QMP disconnected without a reset request, skipping restart");
            if (save_phase(&s, &p, state_path, "idle")) break;
            continue;
        }
        if (rc == 1) {
            log_qmp_event(&s, event);
            if (reset_intent(event)) {
                struct identity old = watched;
                qmp_close(&q); watched.pid = 0; ignored = old;
                int recovered = recover(&s, &p, state_path, old, token, event);
                json_object_put(event);
                expire_attempts(&s, log);
                if (recovered < 0) break;
                continue;
            }
            if (json_object_object_get_ex(event, "event", &kind) && json_object_is_type(kind, json_type_string) &&
                !strcmp(json_object_get_string(kind), "SHUTDOWN")) {
                ignored = watched; watched.pid = 0; qmp_close(&q);
                event_log(&s, "stopped", "ordinary-shutdown-no-restart", "Shutdown without a reset request, skipping restart");
                if (save_phase(&s, &p, state_path, "idle")) { json_object_put(event); break; }
            }
            json_object_put(event);
        }
        if (watched.pid && boot_seconds() - guard_at >= 5) {
            guard_at = boot_seconds();
            if (runtime_call(&s, "live", "watch", log)) {
                qmp_close(&q); watched.pid = 0;
                if (latch(&s, &p, state_path, "live-health-check-failed")) break;
            }
        }
        if (watched.pid && p.streak && boot_seconds() - armed_at >= s.stable && !status_running(&q)) {
            p.streak = 0;
            if (policy_save(state_path, &p)) break;
            event_log(&s, "stable", "backoff-streak-cleared-window-budget-retained",
                      "VM stable for %us, backoff reset, restart count retained", s.stable);
        }
    }
    /* Keep the safe shutdown action across a service restart. Explicit
     * idisp-ctl disable restores reset through a short QMP session. */
    if (q.fd >= 0 && watched.pid)
        event_log(&s, "policy-retained", "reboot=shutdown; explicit disable restores reset",
                  "Keeping reboot=shutdown until explicitly disabled");
    qmp_close(&q);
    event_log(&s, "exited", "no-VM-stop-or-start-issued-on-service-exit", "Daemon exiting without stopping or starting the VM");
    close(lock);
    return stopping ? 0 : 2;
}
