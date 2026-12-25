#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <unistd.h>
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
  if (mkdir("/tmp/io-test", 0700)) return 11;
  int fd = open("/tmp/io-test/a", O_RDWR | O_CREAT, 0600);
  if (fd < 0 || pwrite(fd, "abc", 3, 1) != 3) return 12;
  if (pread(fd, buf, 3, 1) != 3 || memcmp(buf, "abc", 3)) return 13;
  struct pollfd p = {.fd = fd, .events = POLLIN};
  if (poll(&p, 1, 100) != 1 || !(p.revents & POLLIN)) return 14;
  struct timespec delay = {0, 2000000};
  if (nanosleep(&delay, NULL)) return 15;
  if (ftruncate(fd, 1) || close(fd)) return 16;
  if (rename("/tmp/io-test/a", "/tmp/io-test/b")) return 17;
  if (unlink("/tmp/io-test/b") || rmdir("/tmp/io-test")) return 18;
  fprintf(stderr, "procfs OK\n");
  return 7;
}
