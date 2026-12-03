# Architecture

FujiSync uses SwiftUI’s `MenuBarExtra` with an accessory application bundle. Settings and Import History are separate SwiftUI windows. System services handle folder selection, notifications, Bluetooth scanning and launch at login.

```mermaid
flowchart LR
    UI[Menu bar and settings] --> Core[FujiCore]
    CLI[Diagnostics CLI] --> Core
    Core --> C[libfuji bridge]
    Core --> Demo[Simulated camera]
    C --> Camera[Fujifilm camera]
    Core --> History[(SQLite history)]
    Core --> Folder[Import destination]
```

`CameraProvider` exposes discovery, connection, heartbeat, enumeration and streaming transfer. The app selects a provider by mode. libfuji owns the Fujifilm protocol session and runs on a private serial dispatch queue. Swift cancellation is forwarded to discovery and camera I/O. Only one transfer uses a camera session at a time. On reconnect, the engine enumerates again and matches objects by their available metadata before reusing a handle.

The preview uses PTP capture time, then camera modification time when capture time is missing. For downloaded candidates the importer prefers available EXIF DateTimeOriginal and checks the date again before publication. Thus the preview can overestimate, and date-filtered candidates missing a usable PTP date are excluded before their full EXIF can be read. Use **All photographs** to include undated objects. Camera timestamps without an offset use the configured camera timezone or the Mac timezone. **Today** and other day presets use Mac calendar boundaries. Ambiguous fall-back times use Foundation’s local-time resolution. Nonexistent or unparseable times are treated as missing. Folder dates use the configured camera timezone.

A temporary file on the destination volume is checked for its basic format signature, known byte count and SHA-256. A no-replace rename publishes validated bytes. If the filesystem supports hard links instead, publication still refuses to replace an existing path. Unavailable volumes cause the current import to stop. Existing filenames are preserved by placing colliding files in numbered subfolders. RAW/JPEG pairs in the same batch share the selected folder when they have corresponding capture metadata. User cancellation removes the in-progress file. A forced termination during a stream can leave a hidden `.FujiSync-*.part` file in the destination root.

SQLite records sessions, imported files, skipped files and failures. Duplicate detection checks camera identity plus storage, filename, size and capture time, with SHA-256 confirmation when metadata cannot identify a previous import. The app checks that a stored destination still exists and matches the recorded size before using a metadata match. File publication and SQLite execution are separate I/O boundaries. If publication succeeds but SQLite fails, the original stays on disk and the error is surfaced.

UserDefaults stores preferences and non-secret registration identities. PC AutoSave uses a public desktop name chosen locally and does not require credentials from the Mac. All file transfers are local. When automatic import is enabled, a registered camera and a new preview are required. The session gate prevents repeated imports of the same selection during an app run.
