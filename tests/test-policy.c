/* SPDX-License-Identifier: GPL-2.0-only */
#define _GNU_SOURCE
#include "guard.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static unsigned checks;
#define CHECK(expr) do { checks++; if (!(expr)) { fprintf(stderr,"line %d: %s\n",__LINE__,#expr); exit(1); } } while (0)
static void intent(const char *text, bool expected)
{
    json_object *event = json_tokener_parse(text);
    CHECK(reset_intent(event) == expected);
    if (event) json_object_put(event);
}
int main(void)
{
    intent("{\"event\":\"SHUTDOWN\",\"data\":{\"guest\":true,\"reason\":\"guest-reset\"}}", true);
    intent("{\"data\":{\"reason\":\"host-qmp-system-reset\",\"guest\":false},\"event\":\"SHUTDOWN\"}", true);
    const char *ordinary[] = {"guest-shutdown", "host-qmp-quit", "host-signal", "guest-panic", "subsystem-reset"};
    for (unsigned i = 0; i < sizeof(ordinary)/sizeof(*ordinary); i++) {
        char text[256]; snprintf(text, sizeof(text), "{\"event\":\"SHUTDOWN\",\"data\":{\"guest\":true,\"reason\":\"%s\"}}", ordinary[i]); intent(text,false);
    }
    intent("{\"event\":\"RESET\",\"data\":{\"guest\":true,\"reason\":\"guest-reset\"}}", false);
    intent("{\"event\":\"SHUTDOWN\",\"data\":{\"guest\":false,\"reason\":\"guest-reset\"}}", false);
    intent("{\"event\":\"SHUTDOWN\",\"data\":{\"guest\":1,\"reason\":\"guest-reset\"}}", false);
    intent("{}", false); intent("{\"event\":\"SHUTDOWN\"}", false);
    struct settings s = {.limit=3,.window=600,.delay=5,.delay_max=120};
    struct policy p = {0};
    CHECK(policy_delay(&p,&s)==5);
    CHECK(!policy_reserve(&p,&s,100)); CHECK(policy_delay(&p,&s)==15);
    CHECK(!policy_reserve(&p,&s,101)); CHECK(policy_delay(&p,&s)==45);
    CHECK(!policy_reserve(&p,&s,102)); CHECK(policy_delay(&p,&s)==120);
    CHECK(policy_reserve(&p,&s,103)<0); CHECK(p.count==3);
    policy_prune(&p,700,600); CHECK(p.count==2);
    policy_prune(&p,702,600); CHECK(p.count==0);
    p.locked=true; CHECK(policy_reserve(&p,&s,703)<0); CHECK(!p.count);
    char dir[]="build/idisp-policy-test-XXXXXX"; CHECK(mkdtemp(dir)!=NULL);
    char path[256]; snprintf(path,sizeof(path),"%s/state.json",dir);
    char previous[300]; snprintf(previous,sizeof(previous),"%s.tmp.%ld.ABC123",path,(long)getpid());
    FILE *busy=fopen(previous,"wx"); CHECK(busy!=NULL);
    strcpy(p.phase,"locked"); strcpy(p.reason,"health-failed"); strcpy(p.boot,"test-boot");
    p.streak=3; p.count=2; p.attempts[0]=100; p.attempts[1]=200;
    CHECK(!policy_save(path,&p)); struct policy loaded; CHECK(!policy_load(path,&loaded));
    CHECK(!fclose(busy)); CHECK(!unlink(previous));
    CHECK(loaded.locked && !strcmp(loaded.reason,p.reason) && loaded.count==2 && loaded.attempts[1]==200);
    FILE *f=fopen(path,"w"); CHECK(f!=NULL); fputs("{broken",f); fclose(f); CHECK(policy_load(path,&loaded)<0);
    CHECK(!unlink(path)); CHECK(policy_load(path,&loaded)==1); CHECK(!rmdir(dir));
    struct identity me; CHECK(!identity_read(getpid(),&me)); CHECK(me.pid==getpid() && me.start>0);
    struct identity other=me; other.start++; CHECK(!identity_equal(me,other));
    printf("policy checks passed: %u\n",checks);
    return 0;
}
