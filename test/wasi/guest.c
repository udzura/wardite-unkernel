#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

static volatile unsigned ticks;

int main(int argc, char **argv) {
  if (argc == 2 && !strcmp(argv[1], "spin")) {
    FILE *ready = fopen("/tmp/ready", "w");
    if (!ready || fclose(ready)) return 10;
    for (;;) ticks++;
  }

  if (argc != 2 || strcmp(argv[1], "hello") || !getenv("FROM_GUEST")) return 1;
  printf("guest %s %s\n", argv[1], getenv("FROM_GUEST"));
  struct timespec tp;
  if (clock_gettime(CLOCK_MONOTONIC, &tp)) return 2;

  FILE *file = fopen("/proc/net/tcp", "r");
  if (!file) return 3;
  char buf[200];
  if (!fgets(buf, sizeof(buf), file) || !strstr(buf, "local_address")) return 4;
  fclose(file);
  if (fopen("/no-such-file", "r") || errno != ENOENT) return 5;
  DIR *dir = opendir("/proc");
  if (!dir) return 6;
  struct dirent *entry;
  int found = 0;
  while ((entry = readdir(dir))) {
    if (!strcmp(entry->d_name, "meminfo")) found++;
  }
  closedir(dir);
  if (found != 1) return 8;
  struct stat st;
  if (stat("/proc", &st) || !S_ISDIR(st.st_mode)) return 9;
  fprintf(stderr, "procfs OK\n");
  return 7;
}
