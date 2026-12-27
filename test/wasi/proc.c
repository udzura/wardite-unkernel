/* A short /proc reader. Validates the guest counters before printing. */
#include <stdio.h>
#include <string.h>
int main(void) {
    char line[1024];
    unsigned long long usr=0, nice=0, sys=0, idle=0, rx=0, tx=0;
    unsigned total=0, avail=0, devs=0;
    FILE *fp=fopen("/proc/stat","r");
    if(!fp || !fgets(line,sizeof(line),fp) ||
       sscanf(line,"cpu %llu %llu %llu %llu",&usr,&nice,&sys,&idle)!=4) return 1;
    /* Drain the stream before fclose. Keep the same I/O on both targets. */
    while(fgets(line,sizeof(line),fp)) {}
    fclose(fp);
    fp=fopen("/proc/meminfo","r");
    if(!fp) return 2;
    while(fgets(line,sizeof(line),fp)){
        if(!strncmp(line,"MemTotal:",9)) sscanf(line+9,"%u",&total);
        if(!strncmp(line,"MemAvailable:",13)) sscanf(line+13,"%u",&avail);
    }
    fclose(fp);
    if(!avail || avail>total) return 3;
    fp=fopen("/proc/net/dev","r");
    if(!fp || !fgets(line,sizeof(line),fp) || !strstr(line,"Receive")) return 4;
    while(fgets(line,sizeof(line),fp)) {
        char *p=strchr(line,':');
        if(!p) continue;
        unsigned long long in=0, out=0;
        if(sscanf(p+1,"%llu %*u %*u %*u %*u %*u %*u %*u %llu",&in,&out)!=2) return 5;
        rx+=in; tx+=out; devs++;
    }
    fclose(fp);
    printf("%llu %llu %u %u %u %llu %llu\n",usr+nice+sys,idle,total,total-avail,devs,rx,tx);
    return 0;
}
