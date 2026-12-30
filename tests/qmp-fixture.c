/* SPDX-License-Identifier: GPL-2.0-only */
#define _GNU_SOURCE
#include <json-c/json.h>
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    if (argc != 4) return 2;
    const char *path=argv[1], *pidfile=argv[2], *trigger=argv[3];
    struct sockaddr_un addr={.sun_family=AF_UNIX};
    if (strlen(path)>=sizeof(addr.sun_path)) return 2;
    strcpy(addr.sun_path,path); unlink(path);
    int server=socket(AF_UNIX,SOCK_STREAM,0);
    if (server<0 || bind(server,(struct sockaddr *)&addr,sizeof(addr)) || listen(server,4)) return 2;
    FILE *pf=fopen(pidfile,"w"); if(!pf)return 2; fprintf(pf,"%ld\n",(long)getpid());fclose(pf);
    signal(SIGPIPE,SIG_IGN);
    int client=accept(server,NULL,NULL); if(client<0)return 2;
    const char *greeting="{\"QMP\":{\"version\":{},\"capabilities\":[]}}\r\n";
    /* Deliberately split greeting across reads. */
    send(client,greeting,7,MSG_NOSIGNAL);usleep(10000);send(client,greeting+7,strlen(greeting)-7,MSG_NOSIGNAL);
    FILE *stream=fdopen(dup(client),"r"); char line[16384];
    for (;;) {
        FILE *t=fopen(trigger,"r");
        if (t) {
            char kind[40];
            int fields = fscanf(t, "%39s", kind);
            if (ferror(t)) { perror("read trigger"); fclose(t); return 2; }
            fclose(t);
            /* The writer may have opened the file but not written the event yet. */
            if (fields != 1) { usleep(10000); continue; }
            unlink(trigger);
            const char *event=!strcmp(kind,"mixed")?
                "{\"event\":\"STOP\"}\r\n"
                "{\"event\":\"RESET\",\"data\":{\"guest\":false,\"reason\":\"host-qmp-system-reset\",\"extra\":\"file-only\"}}\r\n"
                "{\"event\":\"RESUME\",\"data\":{\"reason\":\"bad\\nline\",\"guest\":\"true\"}}\r\n"
                "{\"event\":null,\"data\":{\"reason\":{\"private\":1}}}\r\n":
                !strcmp(kind,"reset")?"{\"event\":\"SHUTDOWN\",\"data\":{\"reason\":\"guest-reset\",\"guest\":true}}\r\n":
                !strcmp(kind,"normal")?"{\"event\":\"SHUTDOWN\",\"data\":{\"reason\":\"guest-shutdown\",\"guest\":true}}\r\n":"";
            send(client,event,strlen(event),MSG_NOSIGNAL);
            /* Keep the PID file and connection alive for non-shutdown events. */
            if (!strcmp(kind,"mixed")) continue;
            break;
        }
        struct pollfd p={.fd=client,.events=POLLIN};
        if(poll(&p,1,100)<=0)continue;
        if(!fgets(line,sizeof(line),stream))break;
        json_object *obj=json_tokener_parse(line),*id,*name;
        if(!obj || !json_object_object_get_ex(obj,"id",&id) || !json_object_object_get_ex(obj,"execute",&name))return 3;
        json_object *reply=json_object_new_object(),*result=json_object_new_object();
        if(!strcmp(json_object_get_string(name),"query-status"))json_object_object_add(result,"status",json_object_new_string("running"));
        json_object_object_add(reply,"return",result);json_object_object_add(reply,"id",json_object_get(id));
        const char *text=json_object_to_json_string_ext(reply,JSON_C_TO_STRING_PLAIN);
        send(client,text,strlen(text),MSG_NOSIGNAL);send(client,"\r\n",2,MSG_NOSIGNAL);
        json_object_put(reply);json_object_put(obj);
    }
    fclose(stream);close(client);close(server);unlink(pidfile);unlink(path);return 0;
}
