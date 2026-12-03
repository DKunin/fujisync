#include "CFuji.h"
#include <fuji.h>
#include <arpa/inet.h>
#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

struct FSConnection {
    struct PtpRuntime *runtime;
    struct PtpDeviceInfo device;
    void *context;
    FSLog log;
    FSCancel cancel;
    char camera_name[128];
    unsigned port;
    bool connected;
};

void fuji_ptp_close(struct PtpRuntime *r);

static struct FSConnection *bridge(struct PtpRuntime *r) { return r->userdata; }

static void log_message(struct PtpRuntime *r, const char *format, va_list args) {
    if (!r || !bridge(r) || !bridge(r)->log) return;
    char buffer[400];
    vsnprintf(buffer, sizeof(buffer), format, args);
    bridge(r)->log(bridge(r)->context, buffer);
}

void ptp_error_log(struct PtpRuntime *r, const char *format, ...) {
    va_list args;
    va_start(args, format);
    log_message(r, format, args);
    va_end(args);
}
void ptp_verbose_log(struct PtpRuntime *r, const char *format, ...) {}
void ptp_panic(const char *format, ...) { abort(); }
void plat_dbg(char *format, ...) {}
void app_print(struct PtpRuntime *r, char *format, ...) {
    va_list args;
    va_start(args, format);
    log_message(r, format, args);
    va_end(args);
}
void app_send_cam_name(struct PtpRuntime *r, const char *name) {
    strlcpy(bridge(r)->camera_name, name, sizeof(bridge(r)->camera_name));
}
void app_update_storage_info(struct PtpRuntime *r) {}
void app_report_download_speed(struct PtpRuntime *r, long time, size_t size) {}
int plat_update_object_info(struct PtpRuntime *r, int handle, const struct PtpObjectInfo *oi) { return 0; }
int app_queue_file_for_download(struct PtpRuntime *r, int handle) { return FS_CAMERA_SELECTED; }
int app_ptp_download_file(struct PtpRuntime *r, struct PtpObjectInfo *oi, int id, unsigned int chunk, int index) {
    return FS_CAMERA_SELECTED;
}
int app_check_thread_cancel(struct PtpRuntime *r) {
    FSConnection *connection = bridge(r);
    return connection && connection->cancel && connection->cancel(connection->context);
}
int fuji_discovery_check_cancel(struct PtpRuntime *r) { return app_check_thread_cancel(r); }

static int socket_settings(struct PtpRuntime *r, int fd) {
    int yes = 1;
    return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
}

FSConnection *fs_create(void *context, FSLog log, FSCancel cancel) {
    FSConnection *connection = calloc(1, sizeof(*connection));
    if (!connection) return NULL;
    connection->runtime = fuji_ptp_new(PTP_IP_USB);
    connection->context = context;
    connection->log = log;
    connection->cancel = cancel;
    connection->runtime->userdata = connection;
    connection->runtime->set_extra_socket_settings = socket_settings;
    connection->runtime->should_cancel_io = app_check_thread_cancel;
    return connection;
}

void fs_destroy(FSConnection *connection) {
    if (!connection) return;
    struct PtpRuntime *r = connection->runtime;
    if (connection->connected && !r->io_kill_switch && !app_check_thread_cancel(r))
        ptp_report_error(r, NULL, 0);
    if (r->comm_priv) ptpip_device_close(r);
    fuji_ptp_close(r);
    free(connection);
}

const char *fs_default_address(void) { return FUJI_PTP_IP; }

bool fs_camera_wifi_route(void) {
    unsigned candidate;
    inet_pton(AF_INET, FUJI_PTP_IP, &candidate);
    struct ifaddrs *interfaces;
    if (getifaddrs(&interfaces)) return false;
    bool found = false;
    for (struct ifaddrs *item = interfaces; item; item = item->ifa_next) {
        if (!item->ifa_addr || !item->ifa_netmask || item->ifa_addr->sa_family != AF_INET ||
            !(item->ifa_flags & IFF_UP) || (item->ifa_flags & (IFF_LOOPBACK | IFF_POINTOPOINT))) continue;
        unsigned address = ((struct sockaddr_in *)item->ifa_addr)->sin_addr.s_addr;
        unsigned mask = ((struct sockaddr_in *)item->ifa_netmask)->sin_addr.s_addr;
        if (address != candidate && (address & mask) == (candidate & mask)) { found = true; break; }
    }
    freeifaddrs(interfaces);
    return found;
}

int fs_listen(FSConnection *connection, const char *client, bool allow_registration, FSIdentity *identity) {
    struct DiscoverInfo info = {0};
    int result = fuji_discover_thread(connection->runtime, &info, client, allow_registration);
    if (result == FUJI_D_CANCELED) return FS_TIMEOUT;
    if (result != FUJI_D_REGISTERED && result != FUJI_D_GO_PTP) return FS_PROTOCOL_ERROR;
    strlcpy(identity->name, info.camera_name, sizeof(identity->name));
    strlcpy(identity->model, info.camera_model, sizeof(identity->model));
    strlcpy(identity->address, info.camera_ip, sizeof(identity->address));
    identity->autosave = true;
    connection->port = info.camera_port;
    return result == FUJI_D_REGISTERED ? FS_REGISTERED : 0;
}

int fs_connect(FSConnection *connection, const char *client, FSIdentity *identity) {
    struct sockaddr_in address = {0};
    struct PtpRuntime *r = connection->runtime;
    if (inet_pton(AF_INET, identity->address, &address.sin_addr) != 1) return FS_PROTOCOL_ERROR;
    if (strnlen(client, 27) > 26) return FS_PROTOCOL_ERROR;
    r->priv->transport = identity->autosave ? FUJI_FEATURE_AUTOSAVE : FUJI_FEATURE_WIRELESS_COMM;
    strlcpy(r->priv->ip_address, identity->address, sizeof(r->priv->ip_address));
    if (identity->autosave) usleep(200000);
    int rc = ptpip_connect(r, identity->address, connection->port ? connection->port : FUJI_CMD_IP_PORT, 0);
    if (rc) return rc;
    rc = fuji_setup(r, client);
    if (rc) return rc;
    if (r->priv->camera_state == FUJI_MULTIPLE_TRANSFER) return FS_CAMERA_SELECTED;
    if (connection->camera_name[0] && !identity->name[0])
        strlcpy(identity->name, connection->camera_name, sizeof(identity->name));

    struct PtpDeviceInfo *device = &connection->device;
    rc = ptp_get_device_info(r, device);
    if (rc && (rc != PTP_CHECK_CODE || r->io_kill_switch)) return rc;
    if (!rc) {
        if (device->model[0]) strlcpy(identity->model, device->model, sizeof(identity->model));
        strlcpy(identity->serial, device->serial_number, sizeof(identity->serial));
    }
    connection->connected = true;
    return 0;
}

int fs_ping(FSConnection *connection) {
    return connection->connected ? fuji_get_events(connection->runtime) : FS_PROTOCOL_ERROR;
}

int fs_list(FSConnection *connection, FSObjectVisitor visitor, void *context) {
    struct PtpRuntime *r = connection->runtime;
    if (!connection->connected) return FS_PROTOCOL_ERROR;
    int rc = fuji_get_events(r);
    if (rc) return rc;
    int count = r->priv->num_objects;
    if (count < 0 || count > 1000000) return FS_PROTOCOL_ERROR;
    if (!count) return 0;
    bool correct_size = true;
    if (r->priv->transport == FUJI_FEATURE_WIRELESS_COMM) {
        rc = ptp_set_prop_value16(r, PTP_DPC_FUJI_EnableCorrectFileSize_D227, 1);
        if (rc && rc != PTP_CHECK_CODE) return rc;
        correct_size = !rc;
    }
    struct PtpArray *handles = NULL;
    rc = ptp_fuji_get_object_handles(r, &handles);
    if (rc) return rc;
    for (unsigned i = 0; i < handles->length; i++) {
        struct PtpObjectInfo oi = {0};
        uint32_t handle = handles->data[i];
        if (app_check_thread_cancel(r)) { rc = FS_CANCELLED; break; }
        rc = ptp_get_object_info(r, handle, &oi);
        if (rc == PTP_CHECK_CODE && ptp_get_return_code(r) == PTP_RC_InvalidObjectHandle) {
            rc = 0;
            continue;
        }
        if (rc) break;
        if (oi.obj_format == PTP_OF_Association) continue;
        FSObject object = {.handle = handle, .storage = oi.storage_id,
                           .size = correct_size || oi.obj_format != PTP_OF_JPEG ? oi.compressed_size : 0,
                           .protection = oi.protection};
        strlcpy(object.filename, oi.filename, sizeof(object.filename));
        strlcpy(object.created, oi.date_created, sizeof(object.created));
        strlcpy(object.modified, oi.date_modified, sizeof(object.modified));
        if (!visitor(context, &object)) { rc = FS_CANCELLED; break; }
    }
    free(handles);
    return rc;
}

struct Download {
    int fd;
    int error;
    FSProgress progress;
    void *context;
    uint64_t received;
    uint64_t expected;
};

static int start_download(void *raw, struct PtpObjectInfo *oi) {
    struct Download *download = raw;
    download->expected = oi->compressed_size;
    return 0;
}

static int write_chunk(void *raw, void *buffer, unsigned length, unsigned offset, unsigned total) {
    struct Download *download = raw;
    if (!length || offset != download->received || (uint64_t)offset + length > total) {
        download->error = FS_PROTOCOL_ERROR;
        return -1;
    }
    const char *bytes = buffer;
    while (length) {
        ssize_t written = write(download->fd, bytes, length);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) { download->error = FS_WRITE_ERROR; return -1; }
        bytes += written;
        length -= (unsigned)written;
        download->received += (uint64_t)written;
    }
    if (download->progress && !download->progress(download->context, download->received)) {
        download->error = FS_CANCELLED;
        return -1;
    }
    return 0;
}

int fs_download(FSConnection *connection, uint32_t handle, int output, FSProgress progress, void *context) {
    if (!connection->connected) return FS_PROTOCOL_ERROR;
    struct Download download = {.fd = output, .progress = progress, .context = context};
    int rc = fuji_download_file_ex(connection->runtime, (int)handle, start_download, write_chunk, &download);
    if (download.error) return download.error;
    if (rc) return rc;
    return download.expected && download.received == download.expected ? 0 : FS_PROTOCOL_ERROR;
}

int fs_response(FSConnection *connection) {
    struct PtpRuntime *r = connection->runtime;
    return r->data_filled_length >= 12 ? ptp_get_return_code(r) : 0;
}
