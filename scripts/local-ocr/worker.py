"""Resident OCR worker speaking a length-prefixed protocol on stdio.

Input frame  : 4-byte big-endian PNG byte count followed by the PNG bytes.
Output frame : one UTF-8 JSON line terminated by a newline.
                 success -> {"lines":[{"text":"订单已确认","box":[x,y,w,h]}]}
                 failure -> {"error":"ocr"}

stdout carries protocol bytes only. The real stdout descriptor is saved
for the protocol and descriptor 1 is redirected to stderr, so stray
library output can never corrupt a frame. Diagnostics go to stderr and
never contain image bytes or recognized text.
"""
import json
import logging
import math
import os
import struct
import sys
import threading
import time

def protect_stdout():
    """Reserve fd 1 for the protocol and send stray output to stderr.

    Must run before importing server (or any OCR library) so import-time
    prints from those modules land on stderr, never on the protocol pipe.
    Returns a writer bound to the saved real stdout descriptor.
    """
    try:
        sys.stdout.flush()
    except (ValueError, OSError):
        pass
    try:
        saved_fd = os.dup(1)
    except OSError:
        return sys.stdout.buffer
    protocol_writer = os.fdopen(saved_fd, "wb", buffering=0)
    try:
        os.dup2(2, 1)
    except OSError:
        pass
    return protocol_writer


logger = logging.getLogger("local-ocr-worker")

MAX_INPUT_BYTES = 32 * 1024 * 1024
MAX_OUTPUT_BYTES = 1024 * 1024
HEADER_BYTES = 4
ERROR_LINE = b'{"error":"ocr"}\n'


def read_exactly(reader, size):
    """Read up to size bytes, returning fewer only at EOF."""
    buffer = bytearray()
    while len(buffer) < size:
        chunk = reader.read(size - len(buffer))
        if not chunk:
            break
        buffer.extend(chunk)
    return bytes(buffer)


def sanitize_lines(raw_lines):
    """Keep only well-formed lines with finite box coordinates."""
    lines = []
    for item in raw_lines or []:
        try:
            text = item["text"]
            box = item["box"]
        except (TypeError, KeyError, IndexError):
            continue
        if not isinstance(text, str) or not text.strip():
            continue
        try:
            box_len = len(box)
        except TypeError:
            continue
        if isinstance(box, (str, bytes)) or box_len != 4:
            continue
        values = []
        valid = True
        for value in box:
            try:
                number = float(value)
            except (TypeError, ValueError, OverflowError):
                valid = False
                break
            if not math.isfinite(number):
                valid = False
                break
            values.append(number)
        if valid:
            lines.append({"text": text, "box": values})
    return lines


def encode_payload(payload):
    """Encode one JSON line, falling back to the fixed error line."""
    try:
        data = json.dumps(
            payload, ensure_ascii=False, allow_nan=False, separators=(",", ":")
        ).encode("utf-8") + b"\n"
    except (ValueError, TypeError, OverflowError):
        return ERROR_LINE
    if len(data) > MAX_OUTPUT_BYTES:
        return ERROR_LINE
    return data


def write_frame(writer, payload):
    """Write one flushed frame. Returns False when the peer is gone."""
    try:
        writer.write(encode_payload(payload))
        writer.flush()
    except (BrokenPipeError, OSError):
        return False
    return True


def serve(reader, writer, engine, decode_png=None, recognize_fn=None):
    """Serve frames until EOF. Returns a process exit code."""
    if decode_png is None or recognize_fn is None:
        import server
    if decode_png is None:
        decode_png = server.decode_png
    if recognize_fn is None:
        recognize_fn = server.recognize
    while True:
        header = read_exactly(reader, HEADER_BYTES)
        if len(header) < HEADER_BYTES:
            # Clean EOF at a frame boundary, or a peer that vanished
            # mid-header. Either way there is nobody left to answer.
            return 0
        (size,) = struct.unpack(">I", header)
        if size == 0:
            if not write_frame(writer, {"error": "ocr"}):
                return 0
            continue
        if size > MAX_INPUT_BYTES:
            # The frame boundary is unrecoverable without reading an
            # unbounded payload, so answer once and stop.
            logger.warning("oversized input frame rejected")
            write_frame(writer, {"error": "ocr"})
            return 2
        body = read_exactly(reader, size)
        if len(body) < size:
            return 0
        try:
            image = decode_png(body)
            lines = recognize_fn(engine, image)
        except Exception as exc:
            logger.warning("ocr request failed (%s)", type(exc).__name__)
            if not write_frame(writer, {"error": "ocr"}):
                return 0
            continue
        if not write_frame(writer, {"lines": sanitize_lines(lines)}):
            return 0


def parent_changed(initial_ppid, current_ppid):
    return current_ppid != initial_ppid


def start_parent_watcher(interval=0.5):
    """Exit when the spawning process disappears, avoiding orphans."""
    initial_ppid = os.getppid()

    def watch():
        while True:
            time.sleep(interval)
            try:
                current_ppid = os.getppid()
            except OSError:
                os._exit(0)
            if parent_changed(initial_ppid, current_ppid):
                os._exit(0)

    thread = threading.Thread(target=watch, name="parent-watcher", daemon=True)
    thread.start()
    return thread


def main():
    logging.basicConfig(
        level=logging.INFO,
        stream=sys.stderr,
        format="%(levelname)s %(name)s: %(message)s",
    )
    try:
        os.umask(0o077)
    except OSError:
        pass
    with protect_stdout() as protocol_writer:
        return run_worker(protocol_writer)


def run_worker(protocol_writer):
    import server
    start_parent_watcher()
    try:
        engine = server.create_engine()
    except Exception as exc:
        logger.warning("ocr engine init failed (%s)", type(exc).__name__)
        return 1
    try:
        protocol_writer.write(b"READY\n")
        protocol_writer.flush()
    except (BrokenPipeError, OSError):
        return 1
    try:
        return serve(sys.stdin.buffer, protocol_writer, engine)
    except KeyboardInterrupt:
        return 0
    except BrokenPipeError:
        return 0


if __name__ == "__main__":
    sys.exit(main())
