// Run-length encode 256 KiB of alternating runs, then checksum the output.
#include <stdint.h>
#include <stdio.h>

enum { length = 256 * 1024 };
static uint8_t input[length], output[2 * length];

int main(void) {
    for (unsigned i = 0; i < length; i++) input[i] = (i / 32) % 256;

    unsigned used = 0;
    for (unsigned i = 0; i < length;) {
        uint8_t byte = input[i];
        unsigned start = i++;
        while (i < length && input[i] == byte && i - start < 255) i++;
        output[used++] = i - start;
        output[used++] = byte;
    }
    uint32_t hash = 0;
    for (unsigned i = 0; i < used; i++) hash = hash * 31 + output[i];
    printf("%u %u\n", used, hash);
    return 0;
}
