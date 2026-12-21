// SDL2 viewer. The VM owns guest memory. This helper only receives copies
// of the framebuffer and returns keyboard and pointer events over fd 0.
#include <SDL.h>
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static int transfer(void *buf, size_t length, int sending) {
    uint8_t *p = buf;
    while (length) {
        ssize_t n = sending ? write(0, p, length) : read(0, p, length);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return 0;
        p += n;
        length -= n;
    }
    return 1;
}

static void input(uint8_t kind, int a, int b, int dx, int dy) {
    uint8_t header[] = {0, 17, kind};
    uint32_t values[] = {SDL_SwapLE32(a), SDL_SwapLE32(b), SDL_SwapLE32(dx), SDL_SwapLE32(dy)};
    if (!transfer(header, sizeof header, 1) || !transfer(values, sizeof values, 1)) exit(0);
}

// SDL scancodes describe physical keys. kwinput takes Linux evdev codes.
static int key(SDL_Scancode k) {
    static const int letters[] = {30,48,46,32,18,33,34,35,23,36,37,38,50,49,24,25,16,19,31,20,22,47,17,45,21,44};
    if (k >= SDL_SCANCODE_A && k <= SDL_SCANCODE_Z) return letters[k - SDL_SCANCODE_A];
    if (k >= SDL_SCANCODE_1 && k <= SDL_SCANCODE_0) return 2 + k - SDL_SCANCODE_1;
    if (k >= SDL_SCANCODE_F1 && k <= SDL_SCANCODE_F10) return 59 + k - SDL_SCANCODE_F1;
    static const int codes[SDL_NUM_SCANCODES] = {
        [SDL_SCANCODE_ESCAPE]=1, [SDL_SCANCODE_MINUS]=12, [SDL_SCANCODE_EQUALS]=13,
        [SDL_SCANCODE_BACKSPACE]=14, [SDL_SCANCODE_TAB]=15, [SDL_SCANCODE_LEFTBRACKET]=26,
        [SDL_SCANCODE_RIGHTBRACKET]=27, [SDL_SCANCODE_RETURN]=28, [SDL_SCANCODE_LCTRL]=29,
        [SDL_SCANCODE_SEMICOLON]=39, [SDL_SCANCODE_APOSTROPHE]=40, [SDL_SCANCODE_GRAVE]=41,
        [SDL_SCANCODE_LSHIFT]=42, [SDL_SCANCODE_BACKSLASH]=43, [SDL_SCANCODE_COMMA]=51,
        [SDL_SCANCODE_PERIOD]=52, [SDL_SCANCODE_SLASH]=53, [SDL_SCANCODE_RSHIFT]=54,
        [SDL_SCANCODE_LALT]=56, [SDL_SCANCODE_SPACE]=57, [SDL_SCANCODE_CAPSLOCK]=58,
        [SDL_SCANCODE_F11]=87, [SDL_SCANCODE_F12]=88, [SDL_SCANCODE_RCTRL]=97,
        [SDL_SCANCODE_RALT]=100, [SDL_SCANCODE_HOME]=102, [SDL_SCANCODE_UP]=103,
        [SDL_SCANCODE_PAGEUP]=104, [SDL_SCANCODE_LEFT]=105, [SDL_SCANCODE_RIGHT]=106,
        [SDL_SCANCODE_END]=107, [SDL_SCANCODE_DOWN]=108, [SDL_SCANCODE_PAGEDOWN]=109,
        [SDL_SCANCODE_INSERT]=110, [SDL_SCANCODE_DELETE]=111,
        [SDL_SCANCODE_LGUI]=125, [SDL_SCANCODE_RGUI]=126
    };
    return (unsigned)k < SDL_NUM_SCANCODES ? codes[k] : 0;
}

static int absolute(int pos, int size) {
    if (pos <= 0 || size < 2) return 0;
    return pos >= size - 1 ? 32767 : (int)((int64_t)pos * 32767 / (size - 1));
}

static void motion(SDL_Window *window, SDL_MouseMotionEvent *move) {
    int w, h;
    SDL_GetWindowSize(window, &w, &h);
    input(3, absolute(move->x, w), absolute(move->y, h), move->xrel, move->yrel);
}

static int events(SDL_Window *window, int *redraw) {
    SDL_Event e;
    SDL_MouseMotionEvent move = {0};
    while (SDL_PollEvent(&e)) {
        // Merge adjacent motions only. Flush before any button or key.
        if (move.type && e.type != SDL_MOUSEMOTION) {
            motion(window, &move);
            move.type = 0;
        }
        switch (e.type) {
        case SDL_QUIT: input(5, 0, 0, 0, 0); return 0;
        case SDL_WINDOWEVENT:
            if (e.window.event == SDL_WINDOWEVENT_EXPOSED ||
                e.window.event == SDL_WINDOWEVENT_SIZE_CHANGED) *redraw = 1;
            if (e.window.event == SDL_WINDOWEVENT_FOCUS_LOST) input(5, 0, 0, 0, 0);
            break;
        case SDL_KEYDOWN: case SDL_KEYUP: {
            int code = key(e.key.keysym.scancode);
            if (code && !e.key.repeat) input(1, code, e.type == SDL_KEYDOWN, 0, 0);
            break;
        }
        case SDL_MOUSEBUTTONDOWN: case SDL_MOUSEBUTTONUP: {
            int b = e.button.button;
            int code = b == SDL_BUTTON_LEFT ? 272 : b == SDL_BUTTON_RIGHT ? 273 : b == SDL_BUTTON_MIDDLE ? 274 : 0;
            if (code) input(2, code, e.type == SDL_MOUSEBUTTONDOWN, 0, 0);
            break;
        }
        case SDL_MOUSEMOTION: {
            if (move.type) {
                int64_t dx = (int64_t)move.xrel + e.motion.xrel;
                int64_t dy = (int64_t)move.yrel + e.motion.yrel;
                if (dx < INT32_MIN || dx > INT32_MAX || dy < INT32_MIN || dy > INT32_MAX) {
                    motion(window, &move);
                } else {
                    e.motion.xrel = (Sint32)dx;
                    e.motion.yrel = (Sint32)dy;
                }
            }
            move = e.motion;
            break;
        }
        case SDL_MOUSEWHEEL: input(4, e.wheel.y, 0, 0, 0); break;
        }
    }
    if (move.type) motion(window, &move);
    return 1;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    if (SDL_Init(SDL_INIT_VIDEO) != 0) goto fail;
    SDL_Window *window = SDL_CreateWindow("Wardite Linux", SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED,
                                          640, 480, SDL_WINDOW_RESIZABLE);
    if (!window) goto fail;
    SDL_Renderer *renderer = SDL_CreateRenderer(window, -1, 0);
    if (!renderer) goto fail;
    SDL_Texture *texture = NULL;
    unsigned width = 0, height = 0;
    uint8_t *pixels = malloc(4194304);
    if (!pixels) return 1;
    input(0, 0, 0, 0, 0);
    int redraw = 0;
    while (events(window, &redraw)) {
        if (redraw && texture) {
            if (SDL_RenderCopy(renderer, texture, NULL, NULL) != 0) goto fail;
            SDL_RenderPresent(renderer);
            redraw = 0;
        }
        struct pollfd channel = {0, POLLIN, 0};
        int ready = poll(&channel, 1, (SDL_GetWindowFlags(window) & SDL_WINDOW_INPUT_FOCUS) ? 4 : 16);
        if (ready < 0 && errno != EINTR) return 1;
        if (ready <= 0) continue;
        uint32_t header[6];
        if (!transfer(header, sizeof header, 0)) break;
        unsigned w = SDL_SwapLE32(header[0]), h = SDL_SwapLE32(header[1]), stride = SDL_SwapLE32(header[2]);
        if (!w || !h || w > 4096 || h > 4096 || stride < w * 4 || stride > 4194304 / h) return 1;
        unsigned y = SDL_SwapLE32(header[3]), rows = SDL_SwapLE32(header[4]);
        if (!rows || y >= h || rows > h - y) return 1;
        if (!transfer(pixels, stride * rows, 0)) break;
        if (width != w || height != h) {
            if (y || rows != h) return 1;
            SDL_DestroyTexture(texture);
            texture = SDL_CreateTexture(renderer, SDL_PIXELFORMAT_RGB888, SDL_TEXTUREACCESS_STREAMING, w, h);
            if (!texture) goto fail;
            width = w;
            height = h;
        }
        SDL_Rect rect = {0, (int)y, (int)w, (int)rows};
        if (SDL_UpdateTexture(texture, &rect, pixels, stride) != 0) goto fail;
        if (!header[5]) continue;
        if (SDL_RenderCopy(renderer, texture, NULL, NULL) != 0) goto fail;
        SDL_RenderPresent(renderer);
    }
    free(pixels);
    SDL_DestroyTexture(texture);
    SDL_DestroyRenderer(renderer);
    SDL_DestroyWindow(window);
    SDL_Quit();
    return 0;
fail:
    fprintf(stderr, "kwdisplay: %s\n", SDL_GetError());
    return 1;
}
