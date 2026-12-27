#!/usr/bin/env python3
"""Relay one THP1 session with optional transfer faults for acceptance tests."""

import argparse
import fcntl
import json
import struct
import subprocess
import sys
import time
from pathlib import Path


HEADER = struct.Struct(">4sIQ")
CHUNK = 64 * 1024


def read_exact(stream, size, allow_eof=False):
    data = bytearray()
    while len(data) < size:
        part = stream.read(size - len(data))
        if not part:
            if allow_eof and not data:
                return None
            raise EOFError("short THP1 frame")
        data.extend(part)
    return data


def read_frame(stream):
    header = read_exact(stream, HEADER.size, allow_eof=True)
    if header is None:
        return None
    magic, json_size, blob_size = HEADER.unpack(header)
    if magic != b"THP1" or not 0 < json_size <= 1024 * 1024 or blob_size > 4 * 1024**3:
        raise ValueError("invalid THP1 frame header")
    envelope = read_exact(stream, json_size)
    message = json.loads(envelope)
    if not isinstance(message, dict) or not isinstance(message.get("type"), str):
        raise ValueError("invalid THP1 envelope")
    return envelope, message, blob_size


def write_chunks(stream, data, chunk_size):
    limit = chunk_size or CHUNK
    view = memoryview(data)
    for offset in range(0, len(data), limit):
        part = view[offset : offset + limit]
        while part:
            written = stream.write(part)
            if not written:
                raise OSError("short THP1 write")
            part = part[written:]
        stream.flush()
        if chunk_size:
            # Give the recipient a chance to read before the next pipe write.
            time.sleep(0.001)


def note_frame(path, direction, kind, blob_bytes):
    if path is None:
        return
    # A build may open multiple proxy connections against the same stats file.
    # Publish a complete snapshot under a separate lock, even if the client
    # exits during a fault test.
    with path.with_suffix(path.suffix + ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        stats = json.loads(path.read_text()) if path.exists() else {
            "frames": [],
            "uploaded_blob_bytes": {"put_source": 0, "put_record": 0},
            "downloaded_blob_bytes": {"get_record": 0},
            "build_requests": 0,
        }
        stats["frames"].append({"direction": direction, "type": kind, "blob_bytes": blob_bytes})
        if direction == "request" and kind in stats["uploaded_blob_bytes"]:
            stats["uploaded_blob_bytes"][kind] += blob_bytes
        if direction == "response" and kind == "record":
            stats["downloaded_blob_bytes"]["get_record"] += blob_bytes
        if direction == "request" and kind == "build":
            stats["build_requests"] += 1
        scratch = path.with_suffix(path.suffix + ".tmp")
        scratch.write_text(json.dumps(stats, indent=2) + "\n")
        scratch.replace(path)


def relay(source, target, frame, direction, options):
    envelope, message, blob_size = frame
    kind = message["type"]
    record = direction == "response" and kind == "record"
    tamper = options.tamper if record else None
    if tamper in ("identity", "digest", "references"):
        meta = message["body"]["record"]
        if tamper == "identity":
            meta["identity"]["action"]["name"] += "-tampered"
        elif tamper == "digest":
            meta["digest"] = ("1" if meta["digest"][0] == "0" else "0") + meta["digest"][1:]
        else:
            meta["runtime"].append("0" * 64 + "-tampered")
        envelope = json.dumps(message, separators=(",", ":")).encode()

    if direction == "response" and kind == "built" and options.drop_after_build_ok:
        note_frame(options.stats, direction, kind, 0)
        return False

    header = HEADER.pack(b"THP1", len(envelope), blob_size)
    target_size = blob_size // 2 if record and options.drop_mid_transfer else blob_size
    sent = 0
    try:
        write_chunks(target, header, options.chunk_size)
        write_chunks(target, envelope, options.chunk_size)
        while sent < target_size:
            part = read_exact(source, min(CHUNK, target_size - sent))
            if tamper == "blob" and sent == 0:
                part[0] ^= 1
            write_chunks(target, part, options.chunk_size)
            sent += len(part)
    finally:
        note_frame(options.stats, direction, kind, sent)
    return sent == blob_size


def run_proxy(options):
    child = subprocess.Popen(options.command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    try:
        while (request := read_frame(sys.stdin.buffer)) is not None:
            relay(sys.stdin.buffer, child.stdin, request, "request", options)
            while True:
                reply = read_frame(child.stdout)
                if reply is None:
                    raise EOFError("builder closed before responding")
                if not relay(child.stdout, sys.stdout.buffer, reply, "response", options):
                    return 0
                if reply[1]["type"] not in ("progress", "log"):
                    break
    finally:
        child.stdin.close()
        child.stdout.close()
        try:
            child.wait(timeout=2)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
    return child.returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stats", type=Path, metavar="FILE")
    parser.add_argument("--chunk-size", type=int, metavar="N")
    parser.add_argument("--tamper", choices=("identity", "digest", "blob", "references"))
    drops = parser.add_mutually_exclusive_group()
    drops.add_argument("--drop-after-build-ok", action="store_true")
    drops.add_argument("--drop-mid-transfer", action="store_true")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    options = parser.parse_args()
    if options.chunk_size is not None and options.chunk_size < 1:
        parser.error("--chunk-size must be positive")
    if options.command[:1] == ["--"]:
        options.command.pop(0)
    if not options.command:
        parser.error("expected a child command after --")
    try:
        return run_proxy(options)
    except (OSError, EOFError, ValueError, KeyError) as error:
        print(f"peer-proxy: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
