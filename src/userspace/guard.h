/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef IDISP_GUARD_H
#define IDISP_GUARD_H
#include <json-c/json.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>
#define IDISP_MAX_EVENTS 128
struct identity { pid_t pid; unsigned long long start; };
struct settings {
    unsigned vmid, history_keep, limit, window, delay, delay_max, stable, close_timeout, start_timeout;
    char config[4096], state[4096], snapshots[4096], runtime[4096], socket[108], pidfile[4096];
};
struct policy {
    bool locked;
    char reason[256], phase[32], boot[80];
    unsigned streak, count;
    uint64_t attempts[IDISP_MAX_EVENTS];
};
struct qmp {
    int fd, id;
    char buffer[131072];
    size_t used;
    json_object *events[IDISP_MAX_EVENTS];
    unsigned count;
};
bool help_flag(const char *);
bool version_flag(const char *);
uint64_t boot_seconds(void);
int read_text(const char *, char *, size_t);
int identity_read(pid_t, struct identity *);
int identity_current(const char *, struct identity *);
bool identity_equal(struct identity, struct identity);
int settings_load(const char *, struct settings *);
int secure_dir(const char *);
int atomic_json(const char *, json_object *);
json_object *load_json(const char *);
void event_log(const struct settings *, const char *, const char *, const char *, ...)
    __attribute__((format(printf, 4, 5)));
int runtime_call(const struct settings *, const char *, const char *, const char *);
int stop_token(unsigned, char *, size_t);
/* Strings borrow the JSON frame's lifetime. A missing guest flag is distinct from false. */
struct qmp_event {
    const char *name, *reason;
    enum { UNKNOWN_SOURCE, HOST, GUEST } source;
};
const char *qmp_token(json_object *, const char *);
struct qmp_event parse_event(json_object *);
bool reset_intent(struct qmp_event);
unsigned policy_delay(const struct policy *, const struct settings *);
void policy_prune(struct policy *, uint64_t, unsigned);
int policy_reserve(struct policy *, const struct settings *, uint64_t);
int policy_load(const char *, struct policy *);
int policy_save(const char *, const struct policy *);
int qmp_open(struct qmp *, const struct settings *, struct identity);
void qmp_close(struct qmp *);
int qmp_next(struct qmp *, json_object **, unsigned);
int qmp_command(struct qmp *, const char *, json_object *, json_object **);
int qmp_action(struct qmp *, const char *);
#endif
