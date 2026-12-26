#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

int main(void) {
  char buf[128];
  int fd = open("/etc/alpine-release", O_RDONLY);
  if (fd < 0 || read(fd, buf, 2) != 2) return 1;
  if (lseek(fd, -1, SEEK_CUR) != 1) return 2;
  if (read(fd, buf, 1) != 1 || buf[0] != buf[1]) return 3;
  if (lseek(fd, -3, SEEK_CUR) != -1 || errno != EINVAL) return 4;
  off_t end = lseek(fd, 0, SEEK_END);
  if (end < 2 || lseek(fd, -1, SEEK_END) != end - 1) return 5;
  if (close(fd)) return 6;

  // Closing a buffered stream with unread lines makes libc seek backwards.
  FILE *file = fopen("/proc/meminfo", "r");
  if (!file || !fgets(buf, sizeof(buf), file)) return 7;
  if (fclose(file)) return 8;
  return 0;
}
