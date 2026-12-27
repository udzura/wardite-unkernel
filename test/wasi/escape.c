/* A fixed-point Mandelbrot scan. Width 0 runs the same command without the scan. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    int n = argc > 1 ? atoi(argv[1]) : 0;
    if (n < 0 || n > 512) return 1;
    uint32_t total = 0;
    for (int j = 0; j < n; j++) {
        int ci = (j * 16384) / n - 8192;
        for (int i = 0; i < n; i++) {
            int cr = (i * 24576) / n - 16384;
            int x = 0, y = 0, count = 0;
            while (count < 64) {
                int xx = x*x, yy = y*y;
                if (xx + yy >= 4*8192*8192) break;
                y = ((x*y) >> 12) + ci;
                x = ((xx-yy) >> 13) + cr;
                count++;
            }
            total += (uint32_t)count;
        }
    }
    printf("%u\n", total);
    return 0;
}
