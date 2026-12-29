// Parse a fixed schema of compact NDJSON with unescaped ASCII names.
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define ROW(name, value) "{\"name\":\"" name "\",\"value\":" #value "}\n"
static const char batch[] =
    ROW("unspin.vm.memory.available_bytes", 12345)
    ROW("unspin.vm.cpu.enabled", 1)
    ROW("unspin.vm.memory.used_bytes", 987)
    ROW("unspin.vm.block_io.read_bytes", 64);
enum { copies = 1024 };
static char input[copies * (sizeof(batch) - 1) + 1];

int main(void) {
    for (size_t i = 0; i < copies; ++i)
        memcpy(input + i * (sizeof(batch) - 1), batch, sizeof(batch) - 1);

    const char *p = input;
    uint32_t count = 0, sum = 0;
    while (*p) {
        if (strncmp(p, "{\"name\":\"", 9)) return 1;
        p += 9;
        while (*p && *p != '"') ++p;
        if (strncmp(p, "\",\"value\":", 10)) return 2;
        p += 10;
        if (*p < '0' || *p > '9') return 3;
        uint32_t n = 0;
        do {
            n = 10 * n + (*p++ - '0');
        } while (*p >= '0' && *p <= '9');
        if (*p++ != '}' || *p++ != '\n') return 4;
        sum += n;
        ++count;
    }
    printf("%u %u\n", count, sum);
    return 0;
}
