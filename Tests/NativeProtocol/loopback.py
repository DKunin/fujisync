#!/usr/bin/env python3
"""Exercise the native bridge against a deterministic, local-only camera peer."""
import datetime
import hashlib
import pathlib
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

HOST = "127.0.0.1"
MEDIA = {
    1: ("NATIVE01.JPG", 0x3801, b"\xff\xd8\xff" + b"wire-jpeg" * 160_000),
    2: ("NATIVE01.RAF", 0x3800, b"FUJIFILMCCD-RAW " + b"wire-raw" * 100),
}

def packet(kind, code, transaction, body=b""):
    return struct.pack("<IHHI", 12 + len(body), kind, code, transaction) + body

def point(value):
    return struct.pack("<I", value & 0xFFFFFFFF)

def camera_string(value):
    if not value:
        return b"\x00"
    text = (value + "\0").encode("utf-16le")
    return bytes([len(text) // 2]) + text

def read_exact(connection, length):
    middle = bytearray()
    while len(middle) < length:
        piece = connection.recv(length - len(middle))
        if not piece:
            if middle:
                raise AssertionError("Truncated client request")
            return b""
        middle.extend(piece)
    return bytes(middle)

def read_frame(connection):
    size = read_exact(connection, 4)
    if not size:
        return b""
    length = struct.unpack("<I", size)[0]
    assert 8 <= length <= 2048, length
    return size + read_exact(connection, length - 4)

def listener(port):
    result = socket.socket()
    result.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    result.settimeout(12)
    result.bind((HOST, port))
    result.listen()
    return result

def announce(pair):
    port = 51542 if pair else 51541
    with listener(51540) as notify, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
        request = f"DISCOVER {'*' if pair else 'FujiSyncCLI'} HTTP/1.1\r\nDSCADDR:{HOST}\r\nSERVICE:PCAUTOSAVE/1.0\r\n"
        for _ in range(60):
            sender.sendto(request.encode(), (HOST, port))
            notify.settimeout(0.1)
            try:
                connection, _ = notify.accept()
                break
            except TimeoutError:
                continue
        else:
            raise AssertionError("No notification request")
        with connection:
            connection.settimeout(3)
            assert b"IMPORTER: FujiSyncCLI" in connection.recv(1024)
            connection.sendall(b"HTTP/1.1 200 OK\r\n\r\n")
        with socket.create_connection((HOST, port), timeout=3) as client:
            start = "REGISTER *" if pair else "IMPORT /guest"
            client.sendall(f"{start} HTTP/1.1\r\nDSCNAME:Test Fuji\r\nDSCMODEL:X-T30\r\n\r\n".encode())
            reply = client.recv(1024)
            assert reply.startswith(b"HTTP/1.1 200 OK"), reply
            if pair:
                assert b"FOLDER: guest" in reply, reply

def object_info(handle):
    name, file_type, payload = MEDIA[handle]
    today = datetime.datetime.now().strftime("%Y%m%dT%H%M%S")
    return (struct.pack("<IHHI", 1, file_type, handle == 2, len(payload)) + bytes(40)
            + camera_string(name) + camera_string(today) + camera_string("") + camera_string(""))

def device_info():
    return (struct.pack("<HIH", 100, 0xE, 1) + camera_string("") + bytes(2 + 5 * 4)
            + b"".join(camera_string(name) for name in ("FUJIFILM", "X-T30", "Fixture", "LOOPBACK-0001")))

def serve_ptp(server, autosave, log):
    with server.accept()[0] as connection:
        connection.settimeout(5)
        init = read_frame(connection)
        assert len(init) == 82 and struct.unpack_from("<I", init, 4)[0] == 1
        tail = bytes(20) + "Fuji Test\0".encode("utf-16le")
        reply = struct.pack("<II", 8 + len(tail), 2) + tail
        connection.sendall(reply[:2])
        time.sleep(0.02)
        connection.sendall(reply[2:])
        while request := read_frame(connection):
            if request == b"\x08\x00\x00\x00\xff\xff\xff\xff":
                break
            kind, code, transaction = struct.unpack_from("<HHI", request, 4)
            assert kind == 1, (kind, code)
            params = [value[0] for value in struct.iter_unpack("<I", request[12:])]
            log.append(code)
            response = None
            if code in (0x1002, 0x1003):
                pass
            elif code == 0x1001:
                response = device_info()
            elif code == 0x1015:
                prop = params[0]
                if prop == 0xD212:
                    response = struct.pack("<HHIHI", 2, 0xDF00, 3 if autosave else 2, 0xD222, len(MEDIA))
                elif prop in (0xDF24, 0xDF25):
                    response = point(-1)
                else:
                    response = point(1)
            elif code == 0x1016:
                assert struct.unpack_from("<H", read_frame(connection), 4)[0] == 2
            elif code == 0x1008:
                response = object_info(params[0])
            elif code == 0x101B:
                handle, offset, maximum = params
                response = MEDIA[handle][2][offset:offset + maximum]
            else:
                raise AssertionError(f"Unexpected PTP operation {code:04x}")
            if response is not None:
                frame = packet(2, code, transaction, response)
                connection.sendall(frame[:5])
                connection.sendall(frame[5:])
            connection.sendall(packet(3, 0x2001, transaction))

def check_cli(cli, arguments, peer, expected):
    errors = []

    def drive():
        try:
            peer()
        except BaseException as error:
            errors.append(error)

    thread = threading.Thread(target=drive, daemon=True)
    thread.start()
    result = subprocess.run([cli, *arguments], capture_output=True, text=True, timeout=25)
    thread.join(12)
    if errors:
        raise errors[0]
    assert not thread.is_alive(), "Camera peer did not exit"
    assert result.returncode == 0 and expected in result.stdout, (arguments, result.stdout, result.stderr)
    return result.stdout

def main():
    cli = sys.argv[1]
    check_cli(cli, ["pair", "--mode", "autosave", "--wait", "10"], lambda: announce(True), "Registered: Test Fuji")
    with listener(55740) as server:
        log = []
        output = check_cli(cli, ["list", "--address", HOST], lambda: serve_ptp(server, False, log), "2 camera objects.")
        assert "NATIVE01.JPG" in output and "NATIVE01.RAF" in output and 0x1008 in log
    with tempfile.TemporaryDirectory(prefix="fujisync-native-") as root, listener(55740) as server:
        log = []
        history = str(pathlib.Path(root) / "history.sqlite")

        def autosave():
            announce(False)
            serve_ptp(server, True, log)
        check_cli(cli, ["download", "--mode", "autosave", "--destination", root, "--history", history, "--all"], autosave, "Imported 2")
        for filename, _, data in MEDIA.values():
            exported = list(pathlib.Path(root).rglob(filename))
            assert len(exported) == 1 and hashlib.sha256(exported[0].read_bytes()).digest() == hashlib.sha256(data).digest()
        assert log.count(0x101B) >= 3, log
        assert not list(pathlib.Path(root).glob("*.part"))
    print("Native loopback passed: PC AutoSave registration, Wi-Fi metadata, LAN JPEG/RAF byte-for-byte import.")

if __name__ == "__main__":
    main()
