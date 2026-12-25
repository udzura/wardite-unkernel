// Decode synthetic /proc/net/tcp endpoints in memory. The loop has no I/O.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char rows[64][16];

static uint32_t decode(const char *p, unsigned width) {
  uint32_t x = 0;
  for (unsigned j = 0; j < width; ++j) {
    unsigned char c = p[j];
    x = x * 16 + (c <= '9' ? c - '0' : c - 'A' + 10);
  }
  return x;
}

__attribute__((noinline)) static unsigned count_matches(unsigned n) {
  unsigned total = 0;
  for (unsigned i = 0; i < n; ++i) {
    const char *s = rows[i % 64];
    uint32_t ip = decode(s, 8), port = decode(s + 9, 4);
    total += (ip == 0 || ip == 0x0F02000A) && port >= 8080 && port < 8112;
  }
  return total;
}

int main(int argc, char **argv) {
  if (argc != 2) return 2;
  unsigned n = (unsigned)atoi(argv[1]);
  const char *a[4] = {"0100007F:0000", "0F02000A:0000", "00000000:0000", "1002000A:0000"};
  const char digits[] = "0123456789ABCDEF";
  for (unsigned i = 0; i < 64; ++i) {
    memcpy(rows[i], a[i % 4], 14);
    for (unsigned j = 0; j < 4; ++j) rows[i][12 - j] = digits[((8064 + i) >> (4 * j)) & 15];
  }
  printf("%u\n", count_matches(n));
  return 0;
}
