// Keep the data and addition identical for fixed and runtime loop bounds.
// Separate entry points let us identify each loop in Wardite's trace.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint8_t bytes[1024 * 1024];

static inline uint32_t sum(uint32_t size) {
    uint32_t total = 0;
    for (uint32_t i = 0; i < size; i++) total += bytes[i];
    return total;
}

__attribute__((noinline)) static uint32_t small(void) { return sum(4096); }
__attribute__((noinline)) static uint32_t medium(void) { return sum(65536); }
__attribute__((noinline)) static uint32_t large(void) { return sum(sizeof(bytes)); }
__attribute__((noinline)) static uint32_t variable(uint32_t n) { return sum(n); }

int main(int argc, char **argv) {
    if (argc != 3 && argc != 4) return 1;
    unsigned n = atoi(argv[1]);
    if (n == 0 || n > sizeof(bytes)) return 2;
    memset(bytes, atoi(argv[2]), n);
    uint32_t result;
    if (argc == 4) result = variable(n);
    else if (n == 4096) result = small();
    else if (n == 65536) result = medium();
    else if (n == sizeof(bytes)) result = large();
    else return 3;
    printf("%u\n", result);
    return 0;
}
