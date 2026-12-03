// Fuji PC AutoSave discovery. Adapted from libfuji discovery.c (Daniel Cook, 2024).
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include "fuji.h"

#define FUJI_AUTOSAVE_REGISTER 51542
#define FUJI_AUTOSAVE_CONNECT 51541
#define FUJI_AUTOSAVE_NOTIFY 51540

static struct sockaddr_in endpoint(in_addr_t ip, int port) {
    return (struct sockaddr_in){.sin_family = AF_INET, .sin_addr.s_addr = ip, .sin_port = htons(port)};
}

static int open_socket(int type) {
    int fd = socket(AF_INET, type, 0);
    if (fd < 0) return -1;
    int yes = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes)) ||
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes)) ||
        fcntl(fd, F_SETFL, O_NONBLOCK) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int bound_socket(int type, int port) {
    int fd = open_socket(type);
    if (fd < 0) return -1;
    struct sockaddr_in address = endpoint(INADDR_ANY, port);
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) ||
        (type == SOCK_STREAM && listen(fd, 4))) {
        close(fd);
        return -1;
    }
    return fd;
}

static int ready(struct PtpRuntime *r, int fd, short events, int ticks) {
    struct pollfd item = {.fd = fd, .events = events};
    while (ticks-- > 0 && !fuji_discovery_check_cancel(r)) {
        int result = poll(&item, 1, 200);
        if (result > 0) return (item.revents & events) != 0;
        if (result < 0 && errno != EINTR) break;
    }
    return 0;
}

static int send_message(struct PtpRuntime *r, int fd, const char *message) {
    size_t left = strlen(message);
    while (left && ready(r, fd, POLLOUT, 15)) {
        ssize_t count = send(fd, message, left, 0);
        if (count <= 0) return -1;
        left -= (size_t)count;
        message += count;
    }
    return left ? -1 : 0;
}

static int receive_message(struct PtpRuntime *r, int fd, char *message, size_t capacity) {
    // The camera messages may omit the final blank line. Allow a short inter-packet gap.
    size_t offset = 0;
    while (offset + 1 < capacity && ready(r, fd, POLLIN, offset ? 1 : 15)) {
        ssize_t count = recv(fd, message + offset, capacity - offset - 1, 0);
        if (count <= 0) break;
        offset += (size_t)count;
        message[offset] = 0;
        if (strstr(message, "\r\n\r\n")) break;
    }
    message[offset] = 0;
    return offset && offset + 1 < capacity ? 0 : -1;
}

static void field(const char *message, const char *header, char *value, size_t capacity) {
    const char *start = strstr(message, header);
    if (!start) return;
    start += strlen(header);
    while (*start == ' ') start++;
    size_t length = strcspn(start, "\r\n");
    if (length >= capacity) return;
    memcpy(value, start, length);
    value[length] = 0;
}

static int exchange(struct PtpRuntime *r, struct DiscoverInfo *info,
                    const struct sockaddr_in *peer, int port, int listener) {
    int notify = open_socket(SOCK_STREAM);
    if (notify < 0) return FUJI_D_IO_ERR;
    struct sockaddr_in address = endpoint(peer->sin_addr.s_addr, FUJI_AUTOSAVE_NOTIFY);
    int status = connect(notify, (struct sockaddr *)&address, sizeof(address));
    int failure = 0;
    socklen_t failure_size = sizeof(failure);
    char request[256], reply[1024];
    snprintf(request, sizeof(request), "NOTIFY * HTTP/1.1\r\nHOST: %s:%d\r\nIMPORTER: %s\r\n",
             info->camera_ip, FUJI_AUTOSAVE_NOTIFY, info->client_name);
    bool acknowledged = (status == 0 || errno == EINPROGRESS) &&
        ready(r, notify, POLLOUT, 15) &&
        !getsockopt(notify, SOL_SOCKET, SO_ERROR, &failure, &failure_size) && !failure &&
        !send_message(r, notify, request) && !receive_message(r, notify, reply, sizeof(reply)) &&
        !strncmp(reply, "HTTP/1.1 200 OK", 15);
    close(notify);
    if (!acknowledged) return FUJI_D_IO_ERR;

    if (!ready(r, listener, POLLIN, 30)) return FUJI_D_IO_ERR;
    struct sockaddr_in sender = {0};
    socklen_t sender_size = sizeof(sender);
    int invite = accept(listener, (struct sockaddr *)&sender, &sender_size);
    if (invite < 0) return FUJI_D_IO_ERR;
    int yes = 1;
    setsockopt(invite, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    bool registering = port == FUJI_AUTOSAVE_REGISTER;
    const char *response = registering ?
        "HTTP/1.1 200 OK\r\nFOLDER: guest\r\nServiceName: PCAUTOSAVE/1.0\r\n" :
        "HTTP/1.1 200 OK\r\n";
    bool accepted = sender.sin_addr.s_addr == peer->sin_addr.s_addr &&
        !receive_message(r, invite, reply, sizeof(reply)) &&
        !strncmp(reply, registering ? "REGISTER " : "IMPORT ", registering ? 9 : 7) &&
        !send_message(r, invite, response);
    close(invite);
    if (!accepted) return FUJI_D_IO_ERR;
    field(reply, "\nDSCNAME:", info->camera_name, sizeof(info->camera_name));
    field(reply, "\nDSCMODEL:", info->camera_model, sizeof(info->camera_model));
    info->camera_port = FUJI_CMD_IP_PORT;
    return registering ? FUJI_D_REGISTERED : FUJI_D_GO_PTP;
}

int fuji_discover_thread(struct PtpRuntime *r, struct DiscoverInfo *info, const char *client_name, bool allow_registration) {
    memset(info, 0, sizeof(*info));
    strlcpy(info->client_name, client_name, sizeof(info->client_name));
    info->transport = FUJI_FEATURE_AUTOSAVE;
    const int ports[] = {FUJI_AUTOSAVE_REGISTER, FUJI_AUTOSAVE_CONNECT};
    struct pollfd listeners[] = {{.fd = -1, .events = POLLIN}, {.fd = -1, .events = POLLIN}};
    int result = FUJI_D_CANCELED;
    for (int i = 0; i < 2; i++) {
        if (i == 0 && !allow_registration) continue;
        listeners[i].fd = bound_socket(SOCK_DGRAM, ports[i]);
        if (listeners[i].fd < 0) { result = FUJI_D_IO_ERR; goto done; }
    }
    while (!fuji_discovery_check_cancel(r)) {
        int count = poll(listeners, 2, 200);
        if (count < 0 && errno != EINTR) { result = FUJI_D_IO_ERR; break; }
        if (count <= 0) continue;
        for (int i = 0; i < 2; i++) {
            if (!(listeners[i].revents & POLLIN)) continue;
            struct sockaddr_in peer = {0};
            socklen_t length = sizeof(peer);
            char packet[1024], advertised[64] = {0}, expected[80];
            ssize_t size = recvfrom(listeners[i].fd, packet, sizeof(packet) - 1, 0,
                                    (struct sockaddr *)&peer, &length);
            if (size <= 0 || size >= sizeof(packet) - 1) continue;
            packet[size] = 0;
            snprintf(expected, sizeof(expected), "DISCOVER %s ", i ? client_name : "*");
            if (strncmp(packet, expected, strlen(expected)) || !strstr(packet, "PCAUTOSAVE/1.0"))
                continue;
            field(packet, "\nDSCADDR:", advertised, sizeof(advertised));
            if (!inet_ntop(AF_INET, &peer.sin_addr, info->camera_ip, sizeof(info->camera_ip)) ||
                strcmp(advertised, info->camera_ip)) continue;
            app_print(r, "PC AutoSave request received.");
            int invite = bound_socket(SOCK_STREAM, ports[i]);
            if (invite < 0) { result = FUJI_D_IO_ERR; goto done; }
            result = exchange(r, info, &peer, ports[i], invite);
            close(invite);
            goto done;
        }
    }
done:
    for (int i = 0; i < 2; i++) if (listeners[i].fd >= 0) close(listeners[i].fd);
    return result;
}
