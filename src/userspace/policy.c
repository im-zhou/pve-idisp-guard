/* SPDX-License-Identifier: GPL-2.0-only */
#include "guard.h"
#include <errno.h>
#include <stdio.h>
#include <string.h>

/* QMP names and reasons are short identifiers. Never pass arbitrary strings,
 * control characters or serialized objects through to the journal. */
const char *qmp_token(json_object *obj, const char *key)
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

struct qmp_event parse_event(json_object *obj)
{
    struct qmp_event event = {.name = qmp_token(obj, "event")};
    json_object *data, *guest;
    if (json_object_object_get_ex(obj, "data", &data) && json_object_is_type(data, json_type_object)) {
        event.reason = qmp_token(data, "reason");
        if (json_object_object_get_ex(data, "guest", &guest) && json_object_is_type(guest, json_type_boolean))
            event.source = json_object_get_boolean(guest) ? GUEST : HOST;
    }
    return event;
}

bool reset_intent(struct qmp_event event)
{
    if (!event.name || strcmp(event.name, "SHUTDOWN") || !event.reason) return false;
    return (event.source == GUEST && !strcmp(event.reason, "guest-reset")) ||
           (event.source == HOST && !strcmp(event.reason, "host-qmp-system-reset"));
}

unsigned policy_delay(const struct policy *p, const struct settings *s)
{
    uint64_t delay = s->delay;
    for (unsigned i = 0; i < p->streak && delay < s->delay_max; i++) delay *= 3;
    return delay > s->delay_max ? s->delay_max : (unsigned)delay;
}

void policy_prune(struct policy *p, uint64_t now, unsigned window)
{
    unsigned n = 0;
    for (unsigned i = 0; i < p->count; i++)
        if (p->attempts[i] <= now && now - p->attempts[i] < window) p->attempts[n++] = p->attempts[i];
    p->count = n;
}

int policy_reserve(struct policy *p, const struct settings *s, uint64_t now)
{
    policy_prune(p, now, s->window);
    if (p->locked || p->count >= s->limit || p->count >= IDISP_MAX_EVENTS) return -1;
    p->attempts[p->count++] = now;
    if (p->streak < IDISP_MAX_EVENTS) p->streak++;
    return 0;
}

int policy_load(const char *path, struct policy *p)
{
    json_object *root = load_json(path), *v, *a;
    memset(p, 0, sizeof(*p));
    if (!root) return errno == ENOENT ? 1 : -1;
#define FIELD(k, t) if (!json_object_object_get_ex(root, k, &v) || !json_object_is_type(v, t)) goto bad
    FIELD("version", json_type_int); if (json_object_get_int(v) != 1) goto bad;
    FIELD("locked", json_type_boolean); p->locked = json_object_get_boolean(v);
    FIELD("reason", json_type_string); snprintf(p->reason, sizeof(p->reason), "%s", json_object_get_string(v));
    FIELD("phase", json_type_string); snprintf(p->phase, sizeof(p->phase), "%s", json_object_get_string(v));
    FIELD("boot", json_type_string); snprintf(p->boot, sizeof(p->boot), "%s", json_object_get_string(v));
    FIELD("streak", json_type_int);
    if (json_object_get_int64(v) < 0 || json_object_get_int64(v) > IDISP_MAX_EVENTS) goto bad;
    p->streak = (unsigned)json_object_get_int(v);
    if (!json_object_object_get_ex(root, "attempts", &a) || !json_object_is_type(a, json_type_array) ||
        json_object_array_length(a) > IDISP_MAX_EVENTS) goto bad;
    p->count = (unsigned)json_object_array_length(a);
    for (unsigned i = 0; i < p->count; i++) {
        v = json_object_array_get_idx(a, i);
        if (!json_object_is_type(v, json_type_int) || json_object_get_int64(v) < 0) goto bad;
        p->attempts[i] = (uint64_t)json_object_get_int64(v);
    }
    json_object_put(root);
    return 0;
bad:
    json_object_put(root);
    return -1;
#undef FIELD
}

int policy_save(const char *path, const struct policy *p)
{
    json_object *root = json_object_new_object(), *a = json_object_new_array();
    json_object_object_add(root, "version", json_object_new_int(1));
    json_object_object_add(root, "locked", json_object_new_boolean(p->locked));
    json_object_object_add(root, "reason", json_object_new_string(p->reason));
    json_object_object_add(root, "phase", json_object_new_string(p->phase));
    json_object_object_add(root, "boot", json_object_new_string(p->boot));
    json_object_object_add(root, "streak", json_object_new_int((int)p->streak));
    for (unsigned i = 0; i < p->count; i++) json_object_array_add(a, json_object_new_int64((int64_t)p->attempts[i]));
    json_object_object_add(root, "attempts", a);
    int rc = atomic_json(path, root);
    json_object_put(root);
    return rc;
}
