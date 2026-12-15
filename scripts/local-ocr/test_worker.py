"""Tests for the resident OCR worker protocol (injected fake engine)."""
import io
import json
import struct
import subprocess
import sys
import threading
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import worker  # noqa: E402


def frame(payload):
    return struct.pack(">I", len(payload)) + payload


class FakeReader:
    def __init__(self, chunks):
        self._chunks = list(chunks)

    def read(self, size=-1):
        if not self._chunks:
            return b""
        chunk = self._chunks.pop(0)
        if size is not None and size >= 0 and len(chunk) > size:
            self._chunks.insert(0, chunk[size:])
            return chunk[:size]
        return chunk


def ok_decode(data):
    return ("image", data)


def order_lines(engine, image):
    return [{"text": "订单已确认", "box": [0.1, 0.2, 0.3, 0.05]}]


def run_serve(input_bytes, recognize_fn=order_lines, decode_fn=ok_decode):
    reader = io.BytesIO(input_bytes)
    writer = io.BytesIO()
    code = worker.serve(
        reader, writer, object(),
        decode_png=decode_fn, recognize_fn=recognize_fn,
    )
    return code, writer.getvalue()


class ServeProtocolTests(unittest.TestCase):
    def test_two_frames_one_connection(self):
        payload = frame(b"PNG-A") + frame(b"PNG-B")
        code, out = run_serve(payload)
        self.assertEqual(code, 0)
        rows = out.decode("utf-8").splitlines()
        self.assertEqual(len(rows), 2)
        self.assertEqual(
            json.loads(rows[0]),
            {"lines": [{"text": "订单已确认", "box": [0.1, 0.2, 0.3, 0.05]}]},
        )
        self.assertEqual(json.loads(rows[1]), json.loads(rows[0]))

    def test_fragmented_reads(self):
        payload = frame(b"PNG-fragmented")
        chunks = []
        while payload:
            chunks.append(payload[:1])
            payload = payload[1:]
        reader = FakeReader(chunks)
        writer = io.BytesIO()
        code = worker.serve(
            reader, writer, object(),
            decode_png=ok_decode, recognize_fn=order_lines,
        )
        self.assertEqual(code, 0)
        self.assertEqual(
            json.loads(writer.getvalue().decode("utf-8")),
            {"lines": [{"text": "订单已确认", "box": [0.1, 0.2, 0.3, 0.05]}]},
        )

    def test_bad_png_returns_error_and_recovers(self):
        def bad_decode(data):
            raise ValueError("not a png")

        code, out = run_serve(frame(b"not-a-png"), decode_fn=bad_decode)
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out.decode("utf-8")), {"error": "ocr"})

    def test_recognize_failure_returns_error_and_recovers(self):
        calls = {"count": 0}

        def flaky(engine, image):
            calls["count"] += 1
            if calls["count"] == 1:
                raise RuntimeError("model exploded")
            return [{"text": "运单已揽收", "box": [0.0, 0.0, 0.5, 0.1]}]

        code, out = run_serve(
            frame(b"PNG-1") + frame(b"PNG-2"), recognize_fn=flaky
        )
        self.assertEqual(code, 0)
        rows = [json.loads(line) for line in out.decode("utf-8").splitlines()]
        self.assertEqual(rows[0], {"error": "ocr"})
        self.assertEqual(rows[1]["lines"][0]["text"], "运单已揽收")

    def test_empty_frame_returns_error(self):
        code, out = run_serve(struct.pack(">I", 0))
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out.decode("utf-8")), {"error": "ocr"})

    def test_oversized_frame_rejected_without_reading_body(self):
        oversized = struct.pack(">I", worker.MAX_INPUT_BYTES + 1) + b"x" * 64
        code, out = run_serve(oversized)
        self.assertEqual(code, 2)
        self.assertEqual(json.loads(out.decode("utf-8")), {"error": "ocr"})

    def test_max_input_size_is_accepted_for_decode(self):
        seen = {}

        def recording_decode(data):
            seen["size"] = len(data)
            raise ValueError("stop after decode")

        body = b"\x89PNG\r\n\x1a\n" + b"0" * (worker.MAX_INPUT_BYTES - 8)
        code, out = run_serve(frame(body), decode_fn=recording_decode)
        self.assertEqual(code, 0)
        self.assertEqual(seen["size"], worker.MAX_INPUT_BYTES)
        self.assertEqual(json.loads(out.decode("utf-8")), {"error": "ocr"})

    def test_eof_at_start_exits_cleanly(self):
        code, out = run_serve(b"")
        self.assertEqual(code, 0)
        self.assertEqual(out, b"")

    def test_partial_header_exits_cleanly(self):
        code, out = run_serve(b"\x00\x00")
        self.assertEqual(code, 0)
        self.assertEqual(out, b"")

    def test_partial_body_exits_cleanly_without_reply(self):
        code, out = run_serve(struct.pack(">I", 10) + b"short")
        self.assertEqual(code, 0)
        self.assertEqual(out, b"")

    def test_invalid_lines_are_filtered(self):
        def messy(engine, image):
            return [
                {"text": "订单已确认", "box": [0.1, 0.2, 0.3, 0.05]},
                {"text": "   ", "box": [0.0, 0.0, 1.0, 1.0]},
                {"text": "金额 129.50 元", "box": [0.0, 0.0, float("nan"), 1.0]},
                {"text": "收货人 张伟", "box": None},
                {"text": "联系电话", "box": [0.0, 0.0, 0.2]},
                "not-a-dict",
            ]

        code, out = run_serve(frame(b"PNG-messy"), recognize_fn=messy)
        self.assertEqual(code, 0)
        rows = json.loads(out.decode("utf-8"))
        self.assertEqual(
            rows,
            {"lines": [{"text": "订单已确认", "box": [0.1, 0.2, 0.3, 0.05]}]},
        )

    def test_oversized_output_becomes_error(self):
        def huge(engine, image):
            return [
                {"text": "订单" + "号" * 100, "box": [0.0, 0.0, 0.1, 0.1]}
                for _ in range(5000)
            ]

        code, out = run_serve(frame(b"PNG-huge"), recognize_fn=huge)
        self.assertEqual(code, 0)
        self.assertLessEqual(len(out), worker.MAX_OUTPUT_BYTES + 1)
        self.assertEqual(json.loads(out.decode("utf-8")), {"error": "ocr"})

    def test_broken_pipe_stops_serving(self):
        class BrokenWriter(io.BytesIO):
            def write(self, data):
                raise BrokenPipeError("peer gone")

            def flush(self):
                raise BrokenPipeError("peer gone")

        writer = BrokenWriter()
        code = worker.serve(
            io.BytesIO(frame(b"PNG-1")), writer, object(),
            decode_png=ok_decode, recognize_fn=order_lines,
        )
        self.assertEqual(code, 0)


class HelperTests(unittest.TestCase):
    def test_parent_change_detection(self):
        self.assertFalse(worker.parent_changed(1234, 1234))
        self.assertTrue(worker.parent_changed(1234, 1))

    def test_encode_payload_falls_back_on_non_finite(self):
        data = worker.encode_payload(
            {"lines": [{"text": "订单", "box": [float("inf"), 0.0, 1.0, 1.0]}]}
        )
        self.assertEqual(data, worker.ERROR_LINE)

    def test_sanitize_rejects_scalar_box(self):
        lines = worker.sanitize_lines([{"text": "订单已确认", "box": 3}])
        self.assertEqual(lines, [])


class SubprocessProtocolTests(unittest.TestCase):
    """End-to-end checks against a tiny stub engine, no real model."""

    STUB = (
        "import sys, types\n"
        "sys.path.insert(0, '.')\n"
        "server = types.ModuleType('server')\n"
        "def create_engine():\n"
        "    return object()\n"
        "def decode_png(data):\n"
        "    if not data.startswith(b'\\x89PNG'):\n"
        "        raise ValueError('bad png')\n"
        "    return data\n"
        "def recognize(engine, image):\n"
        "    return [{'text': '订单已确认', 'box': [0.12, 0.34, 0.56, 0.07]}]\n"
        "server.create_engine = create_engine\n"
        "server.decode_png = decode_png\n"
        "server.recognize = recognize\n"
        "sys.modules['server'] = server\n"
        "import worker\n"
        "sys.exit(worker.main())\n"
    )

    def _spawn(self):
        workdir = str(Path(__file__).resolve().parent)
        return subprocess.Popen(
            [sys.executable, "-c", self.STUB],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=workdir,
        )

    def test_ready_then_frames_then_clean_eof(self):
        proc = self._spawn()
        try:
            ready = proc.stdout.readline()
            self.assertEqual(ready, b"READY\n")
            proc.stdin.write(frame(b"\x89PNG-stub-image"))
            proc.stdin.flush()
            reply = proc.stdout.readline()
            self.assertEqual(
                json.loads(reply.decode("utf-8")),
                {"lines": [{"text": "订单已确认",
                            "box": [0.12, 0.34, 0.56, 0.07]}]},
            )
            proc.stdin.write(frame(b"not-a-png"))
            proc.stdin.flush()
            self.assertEqual(
                json.loads(proc.stdout.readline().decode("utf-8")),
                {"error": "ocr"},
            )
            proc.stdin.close()
            self.assertEqual(proc.wait(timeout=10), 0)
            stderr_text = proc.stderr.read().decode("utf-8", "replace")
            self.assertNotIn("订单已确认", stderr_text)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
            proc.stdin.close()
            proc.stdout.close()
            proc.stderr.close()

    def test_stdout_stays_ascii_ready_even_if_engine_prints(self):
        noisy_stub = (
            "import sys, types\n"
            "sys.path.insert(0, '.')\n"
            "server = types.ModuleType('server')\n"
            "def create_engine():\n"
            "    print('engine noise on stdout')\n"
            "    return object()\n"
            "def decode_png(data):\n"
            "    return data\n"
            "def recognize(engine, image):\n"
            "    return []\n"
            "server.create_engine = create_engine\n"
            "server.decode_png = decode_png\n"
            "server.recognize = recognize\n"
            "sys.modules['server'] = server\n"
            "import worker\n"
            "sys.exit(worker.main())\n"
        )
        workdir = str(Path(__file__).resolve().parent)
        proc = subprocess.Popen(
            [sys.executable, "-c", noisy_stub],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=workdir,
        )
        try:
            self.assertEqual(proc.stdout.readline(), b"READY\n")
            proc.stdin.close()
            self.assertEqual(proc.wait(timeout=10), 0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
            proc.stdin.close()
            proc.stdout.close()
            proc.stderr.close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
