/* SPDX-License-Identifier: GPL-2.0-only */
#define _GNU_SOURCE
#include "guard.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static int frame(struct qmp *q, json_object **out, unsigned timeout)
{
    uint64_t end = boot_seconds() + timeout;
    for (;;) {
        char *newline = memchr(q->buffer, '\n', q->used);
        if (newline) {
            size_t size = (size_t)(newline - q->buffer) + 1;
            json_tokener *tok = json_tokener_new();
            if (!tok) return -1;
            json_tokener_set_flags(tok, JSON_TOKENER_STRICT);
            *out = json_tokener_parse_ex(tok, q->buffer, (int)size);
            bool ok = *out && json_tokener_get_error(tok) == json_tokener_success &&
                      json_object_is_type(*out, json_type_object);
            json_tokener_free(tok);
            memmove(q->buffer, q->buffer + size, q->used - size);
            q->used -= size;
            if (!ok) { if (*out) json_object_put(*out); *out = NULL; return -1; }
            return 1;
        }
        if (q->used == sizeof(q->buffer)) return -1;
        struct pollfd p = {.fd = q->fd, .events = POLLIN};
        int ms = boot_seconds() >= end ? 0 : 200;
        int rc = poll(&p, 1, ms);
        if (rc < 0) { if (errno == EINTR) continue; return -1; }
        if (!rc) { if (boot_seconds() >= end) return 0; continue; }
        ssize_t n = recv(q->fd, q->buffer + q->used, sizeof(q->buffer) - q->used, 0);
        if (!n) return -2;
        if (n < 0) { if (errno == EINTR || errno == EAGAIN) continue; return -1; }
        q->used += (size_t)n;
    }
}

void qmp_close(struct qmp *q)
{
    if (q->fd >= 0) close(q->fd);
    for (unsigned i = 0; i < q->count; i++) json_object_put(q->events[i]);
    memset(q, 0, sizeof(*q)); q->fd = -1;
}

int qmp_command(struct qmp *q, const char *name, json_object *args, json_object **result)
{
    json_object *request = json_object_new_object(), *obj, *v;
    int id = ++q->id;
    json_object_object_add(request, "execute", json_object_new_string(name));
    json_object_object_add(request, "id", json_object_new_int(id));
    if (args) json_object_object_add(request, "arguments", json_object_get(args));
    const char *text = json_object_to_json_string_ext(request, JSON_C_TO_STRING_PLAIN);
    size_t size = strlen(text), done = 0;
    while (done < size) {
        ssize_t n = send(q->fd, text + done, size - done, MSG_NOSIGNAL);
        if (n <= 0) { json_object_put(request); return -1; }
        done += (size_t)n;
    }
    if (send(q->fd, "\r\n", 2, MSG_NOSIGNAL) != 2) { json_object_put(request); return -1; }
    json_object_put(request);
    uint64_t end = boot_seconds() + 5;
    while (boot_seconds() <= end) {
        int rc = frame(q, &obj, 1);
        if (!rc) continue;
        if (rc < 0) return -1;
        if (json_object_object_get_ex(obj, "event", &v)) {
            if (q->count == IDISP_MAX_EVENTS) { json_object_put(obj); return -1; }
            q->events[q->count++] = obj;
            continue;
        }
        if (json_object_object_get_ex(obj, "id", &v) && json_object_is_type(v, json_type_int) && json_object_get_int(v) == id) {
            bool ok = json_object_object_get_ex(obj, "return", &v);
            if (ok && result) *result = json_object_get(v);
            json_object_put(obj);
            return ok ? 0 : -1;
        }
        json_object_put(obj);
    }
    return -1;
}

int qmp_action(struct qmp *q, const char *action)
{
    json_object *args = json_object_new_object();
    json_object_object_add(args, "reboot", json_object_new_string(action));
    int rc = qmp_command(q, "set-action", args, NULL);
    json_object_put(args);
    return rc;
}

int qmp_open(struct qmp *q, const struct settings *s, struct identity expected)
{
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    struct ucred peer;
    struct identity actual;
    socklen_t length = sizeof(peer);
    json_object *obj = NULL, *greeting;
    const char *stage = "connect-or-peer";
    memset(q, 0, sizeof(*q)); q->fd = -1;
    if (strlen(s->socket) >= sizeof(addr.sun_path)) return -1;
    strcpy(addr.sun_path, s->socket);
    q->fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (q->fd < 0) return -1;
    struct timeval timeout = {.tv_sec = 5};
    setsockopt(q->fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    if (connect(q->fd, (struct sockaddr *)&addr, sizeof(addr)) ||
        getsockopt(q->fd, SOL_SOCKET, SO_PEERCRED, &peer, &length) || peer.uid ||
        peer.pid != expected.pid || identity_read(peer.pid, &actual) || !identity_equal(actual, expected)) goto bad;
    stage = "greeting";
    if (frame(q, &obj, 5) != 1 || !json_object_object_get_ex(obj, "QMP", &greeting)) goto bad;
    json_object_put(obj); obj = NULL;
    stage = "capabilities";
    if (qmp_command(q, "qmp_capabilities", NULL, NULL)) goto bad;
    return 0;
bad:
    fprintf(stderr, "QMP open failed at %s for PID %ld: %s\n", stage, (long)expected.pid, strerror(errno));
    if (obj) json_object_put(obj);
    qmp_close(q);
    return -1;
}

int qmp_next(struct qmp *q, json_object **out, unsigned timeout)
{
    json_object *v;
    if (q->count) {
        *out = q->events[0];
        memmove(q->events, q->events + 1, sizeof(q->events[0]) * --q->count);
        return 1;
    }
    int rc = frame(q, out, timeout);
    if (rc == 1 && !json_object_object_get_ex(*out, "event", &v)) {
        json_object_put(*out); *out = NULL; return -1;
    }
    return rc;
}
