"""Single-worker, loopback-only OCR for the personal macOS build."""
import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import struct
from http.server import BaseHTTPRequestHandler, HTTPServer

import cv2
import numpy as np
from rapidocr_onnxruntime import RapidOCR

TOKEN_FILE = Path.home() / "Library/Application Support/MacShotPersonal/local-ocr/pairing.key"


def pairing_key(path):
    path.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    if not path.exists():
        with path.open("x", encoding="ascii") as out:
            out.write(secrets.token_hex(32))
    path.chmod(0o600)
    key = path.read_text(encoding="ascii").strip()
    if len(key) != 64 or not all(ch in "0123456789abcdef" for ch in key):
        raise ValueError("Invalid pairing key")
    return key


def decode_png(data):
    if len(data) < 24 or data[:16] != b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR":
        raise ValueError()
    width, height = struct.unpack(">II", data[16:24])
    if not (0 < max(width, height) <= 8192 and 0 < width * height <= 16_000_000):
        raise ValueError()
    image = cv2.imdecode(np.frombuffer(data, np.uint8), cv2.IMREAD_COLOR)
    if image is None or image.shape[:2] != (height, width):
        raise ValueError()
    return image


def recognize(engine, image):
    height, width = image.shape[:2]
    # Upscale short strips before detection. Limit the extra allocation.
    if height <= 96 and width <= 1600:
        # Estimate ink height against the background for single-line captures.
        gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
        ink_rows = np.any(cv2.absdiff(gray, np.full_like(gray, np.median(gray))) > 40, axis=1)
        tiny = width <= 800 and 0 < np.count_nonzero(ink_rows) <= 14
        scale = 3 if tiny else 2
        image = cv2.resize(image, None, fx=scale, fy=scale,
                           interpolation=cv2.INTER_LINEAR if tiny else cv2.INTER_CUBIC)
        height, width = image.shape[:2]
    result, _ = engine(image, use_cls=False)
    lines = []
    for points, text, _ in result or []:
        xy = np.clip(np.asarray(points) / [width, height], 0, 1)
        x, y = xy.min(axis=0)
        right, bottom = xy.max(axis=0)
        if text.strip() and right > x and bottom > y:
            lines.append(dict(text=text, box=[x, y, right - x, bottom - y]))
    return lines


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # No request content, headers or recognized text in logs.

    def setup(self):
        self.request.settimeout(3)
        super().setup()

    def reply(self, payload, status=200):
        body = json.dumps(payload, allow_nan=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path != "/health":
            return self.reply({}, 404)
        nonce = self.headers.get("X-Local-OCR-Nonce", "")
        # 32 random bytes hex-encoded by the client. Anything else gets no
        # proof, so a bare probe learns nothing reusable.
        if len(nonce) != 64 or not all(ch in "0123456789abcdef" for ch in nonce):
            return self.reply(dict(ready=False, proof=""), 400)
        proof = hmac.new(self.server.key.encode(), nonce.encode("ascii"),
                         hashlib.sha256).hexdigest()
        self.reply(dict(ready=True, proof=proof))

    def do_POST(self):
        if self.path != "/ocr":
            return self.reply({}, 404)
        if not hmac.compare_digest(self.headers.get("Authorization", "").encode(),
                                   ("Bearer " + self.server.key).encode()):
            return self.reply({}, 401)
        if self.headers.get_content_type() != "image/png":
            return self.reply({}, 415)
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 32 * 1024 * 1024:
                return self.reply({}, 413)
            data = self.rfile.read(size)
            if len(data) != size:
                return self.reply({}, 400)
            image = decode_png(data)
        except (ValueError, cv2.error):
            return self.reply({}, 400)
        try:
            lines = recognize(self.server.engine, image)
        except Exception:
            return self.reply({}, 503)
        self.reply(dict(lines=lines))


def create_engine():
    cv2.setNumThreads(1)
    engine = RapidOCR(intra_op_num_threads=2, inter_op_num_threads=1,
                      det_limit_type="max", det_limit_side_len=1600)
    warm = np.full((80, 480, 3), 255, dtype=np.uint8)
    cv2.putText(warm, "Order confirmed", (10, 55), cv2.FONT_HERSHEY_SIMPLEX,
                1.2, (0, 0, 0), 2)
    recognize(engine, warm)
    return engine


def main():
    os.umask(0o077)
    with HTTPServer(("127.0.0.1", 18761), Handler) as server:
        server.key = pairing_key(TOKEN_FILE)
        server.engine = create_engine()
        print(f"MacShot OCR ready. Pair with {TOKEN_FILE}", flush=True)
        server.serve_forever()


if __name__ == "__main__":
    main()
