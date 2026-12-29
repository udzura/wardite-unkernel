// IPv4 user-mode networking. A private socket on fd 0 carries Ethernet
// frames with a two-byte big-endian length in each direction.
#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <libslirp.h>

struct sockets {
    struct pollfd *fds;
    size_t count, capacity;
};

static int add_socket(slirp_os_socket fd, int events, void *opaque) {
    struct sockets *s = opaque;
    if (s->count == s->capacity) {
        s->capacity = s->capacity ? s->capacity * 2 : 64;
        struct pollfd *more = realloc(s->fds, s->capacity * sizeof(*more));
        if (!more) exit(1);
        s->fds = more;
    }
    short flags = 0;
    if (events & SLIRP_POLL_IN) flags |= POLLIN;
    if (events & SLIRP_POLL_OUT) flags |= POLLOUT;
    if (events & SLIRP_POLL_PRI) flags |= POLLPRI;
    s->fds[s->count] = (struct pollfd){fd, flags, 0};
    return (int)s->count++;
}

static int get_events(int index, void *opaque) {
    struct sockets *s = opaque;
    short flags = s->fds[index].revents;
    int events = 0;
    if (flags & POLLIN) events |= SLIRP_POLL_IN;
    if (flags & POLLOUT) events |= SLIRP_POLL_OUT;
    if (flags & POLLPRI) events |= SLIRP_POLL_PRI;
    if (flags & (POLLERR | POLLNVAL)) events |= SLIRP_POLL_ERR;
    if (flags & POLLHUP) events |= SLIRP_POLL_HUP;
    return events;
}

static int64_t clock_ns(void *unused) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static void change_socket(slirp_os_socket fd, void *unused) {}
static void notify(void *unused) {}
static void guest_error(const char *msg, void *unused) {
    fprintf(stderr, "kwnet: %s\n", msg);
}

static int transfer(void *data, size_t size, int sending) {
    unsigned char *p = data;
    while (size) {
        ssize_t n = sending ? write(0, p, size) : read(0, p, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return 0;
        p += n;
        size -= n;
    }
    return 1;
}

static slirp_ssize_t send_frame(const void *data, size_t size, void *unused) {
    if (size > 1518) return -1;
    uint16_t len = htons((uint16_t)size);
    if (!transfer(&len, 2, 1) || !transfer((void *)data, size, 1)) exit(0);
    return (slirp_ssize_t)size;
}

static int parse_port(const char *value) {
    if (!*value || strspn(value, "0123456789") != strlen(value)) return -1;
    long n = strtol(value, NULL, 10);
    return n >= 1 && n <= 65535 ? (int)n : -1;
}

static int guest_forward(Slirp *net, const char *addr, const char *service, const char *path) {
    struct in_addr ip;
    struct stat st;
    int port = parse_port(service);
    if (inet_pton(AF_INET, addr, &ip) != 1 || port < 0) return 0;
    // Keep virtual services above libslirp's aliases and DHCP pool.
    uint32_t host = ntohl(ip.s_addr) & 255;
    if (host < 32 || host == 255) return 0;
    if (path[0] != '/' || strlen(path) >= sizeof(((struct sockaddr_un *)0)->sun_path) ||
        lstat(path, &st) || !S_ISSOCK(st.st_mode)) return 0;
    // libslirp checks the subnet and rejects duplicate address/port pairs.
    return slirp_add_unix(net, path, &ip, port) == 0;
}

// Finish all bindings before acknowledging startup. A nonzero status
// names a busy host port. Any other registration failure closes the socket.
static int forward_ports(Slirp *net, const SlirpConfig *cfg, int argc, char **argv) {
    if (!cfg->restricted && argc == 0) return 1;
    struct in_addr loopback = {.s_addr = htonl(INADDR_LOOPBACK)};
    for (int i = 0; i < argc;) {
        if (cfg->restricted && strcmp(argv[i], "--guestfwd") == 0) {
            if (i + 3 >= argc || !guest_forward(net, argv[i + 1], argv[i + 2], argv[i + 3])) {
                fprintf(stderr, "kwnet: cannot register guest forward\n");
                return 0;
            }
            i += 4;
            continue;
        }
        if (i + 2 >= argc || strcmp(argv[i], "--forward") != 0) return 0;
        int from = parse_port(argv[i + 1]);
        int to = parse_port(argv[i + 2]);
        if (from < 0 || to < 0) return 0;
        if (slirp_add_hostfwd(net, 0, loopback, from, cfg->vdhcp_start, to) < 0) {
            uint16_t failed = htons((uint16_t)from);
            transfer(&failed, sizeof(failed), 1);
            return 0;
        }
        i += 3;
    }
    // Preserve the two-byte status for existing --forward clients.
    char ready[] = "\0\0R1";
    return transfer(ready, cfg->restricted ? 4 : 2, 1);
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    SlirpConfig cfg = {.version = 6, .in_enabled = true};
    int first = 1;
    cfg.disable_host_loopback = true;
    if (argc > 1 && strcmp(argv[1], "--loopback") == 0) {
        cfg.disable_host_loopback = false;
        first++;
    } else if (argc > 1 && strcmp(argv[1], "--restricted") == 0) {
        cfg.restricted = 1;
        cfg.disable_dns = true;
        first++;
    }
    inet_pton(AF_INET, "10.0.2.0", &cfg.vnetwork);
    inet_pton(AF_INET, "255.255.255.0", &cfg.vnetmask);
    inet_pton(AF_INET, "10.0.2.2", &cfg.vhost);
    inet_pton(AF_INET, "10.0.2.3", &cfg.vnameserver);
    inet_pton(AF_INET, "10.0.2.15", &cfg.vdhcp_start);
    // The RA timer is only used for IPv6.
    SlirpCb callbacks = {
        .send_packet = send_frame, .guest_error = guest_error,
        .clock_get_ns = clock_ns, .notify = notify,
        .register_poll_socket = change_socket,
        .unregister_poll_socket = change_socket
    };
    Slirp *net = slirp_new(&cfg, &callbacks, NULL);
    if (!net) return 1;
    if (!forward_ports(net, &cfg, argc - first, argv + first)) {
        slirp_cleanup(net);
        return 1;
    }
    struct sockets sockets = {0};
    for (;;) {
        sockets.count = 0;
        add_socket(0, SLIRP_POLL_IN, &sockets);
        uint32_t timeout = 1000;
        slirp_pollfds_fill_socket(net, &timeout, add_socket, &sockets);
        int ready = poll(sockets.fds, sockets.count, (int)timeout);
        if (ready < 0 && errno == EINTR) continue;
        slirp_pollfds_poll(net, ready < 0, get_events, &sockets);
        if (ready < 0) return 1;
        if (sockets.fds[0].revents) {
            uint16_t length;
            unsigned char frame[1518];
            if (!transfer(&length, 2, 0)) break;
            length = ntohs(length);
            if (length < 14 || length > sizeof(frame) || !transfer(frame, length, 0)) return 1;
            slirp_input(net, frame, length);
        }
    }
    slirp_cleanup(net);
    free(sockets.fds);
    return 0;
}
