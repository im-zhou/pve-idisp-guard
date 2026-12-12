/* SPDX-License-Identifier: GPL-2.0-only */
#define _GNU_SOURCE
#include "guard.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static unsigned checks;
static const char *old_stop = "UPID:fixture:00000010:00000020:6FFFFFF0:qmstop:9001:root@pam:";
static const char *new_stop = "UPID:fixture:00000011:00000021:6FFFFFF1:qmshutdown:9001:root@pam:";

static void put(const char *path, const char *text)
{
    FILE *f = fopen(path, "we"); assert(f);
    assert(fputs(text, f) >= 0); assert(fputc('\n', f) != EOF);
    assert(!fclose(f));
}

static void expect(const struct settings *s, const char *value)
{
    char token[512];
    assert(!stop_token(s, token, sizeof(token)));
    assert(!strcmp(token, value)); checks++;
}

int main(void)
{
    char dir[] = "/var/tmp/idisp-task-test.XXXXXXXX";
    char active[256], index[256], rotated[256];
    struct settings s = {.vmid = 9001};
    assert(mkdtemp(dir)); assert(!setenv("IDISP_TEST_TASK_DIR", dir, 1));
    snprintf(active, sizeof(active), "%s/active", dir);
    snprintf(index, sizeof(index), "%s/index", dir);
    snprintf(rotated, sizeof(rotated), "%s/index.1", dir);
    put(active, "");
    expect(&s, "none"); /* New task history has no archive yet. */
    put(index, old_stop); expect(&s, old_stop);
    assert(!rename(index, rotated));
    expect(&s, old_stop); /* index is absent after rotation. */
    put(active, new_stop); expect(&s, new_stop);
    put(index, "UPID:fixture:00000099:00000099:7FFFFFF0:qmstop:9002:root@pam:");
    expect(&s, new_stop); /* Another VM must not cancel this request. */
    put(index, new_stop); put(active, ""); expect(&s, new_stop);
    assert(!unlink(index)); expect(&s, old_stop);
    assert(!unlink(active));
    char token[512]; assert(stop_token(&s, token, sizeof(token))); checks++;
    put(active, "");
    assert(!mkdir(index, 0700));
    assert(stop_token(&s, token, sizeof(token))); checks++; /* Read errors fail closed. */
    assert(!rmdir(index));
    assert(!unlink(rotated)); expect(&s, "none");
    printf("task rotation checks passed: %u; evidence: %s\n", checks, dir);
    return 0;
}
