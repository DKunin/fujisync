#ifndef FS_BRIDGE_H
#define FS_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct FSConnection FSConnection;
typedef struct FSIdentity {
    char name[128];
    char model[128];
    char serial[128];
    char address[64];
    bool autosave;
} FSIdentity;

typedef struct FSObject {
    uint32_t handle;
    uint32_t storage;
    uint32_t size;
    uint16_t protection;
    char filename[64];
    char created[32];
    char modified[32];
} FSObject;

typedef void (*FSLog)(void *, const char *);
typedef bool (*FSCancel)(void *);
typedef bool (*FSProgress)(void *, uint64_t);
typedef bool (*FSObjectVisitor)(void *, const FSObject *);

enum { FS_REGISTERED = 1, FS_TIMEOUT = 2, FS_CANCELLED = 3,
       FS_PROTOCOL_ERROR = -100, FS_CAMERA_SELECTED = -101, FS_WRITE_ERROR = -102 };

FSConnection *fs_create(void *context, FSLog log, FSCancel cancel);
void fs_destroy(FSConnection *connection);
const char *fs_default_address(void);
int fs_listen(FSConnection *connection, const char *client, bool allow_registration, FSIdentity *identity);
int fs_connect(FSConnection *connection, const char *client, FSIdentity *identity);
int fs_ping(FSConnection *connection);
int fs_list(FSConnection *connection, FSObjectVisitor visitor, void *context);
int fs_download(FSConnection *connection, uint32_t handle, int output, FSProgress progress, void *context);
int fs_response(FSConnection *connection);
bool fs_camera_wifi_route(void);

#endif
