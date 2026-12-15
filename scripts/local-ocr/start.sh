#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")"
runtime="$HOME/Library/Application Support/MacShotPersonal/local-ocr"
mkdir -p "$runtime"
if [[ ! -x "$runtime/bin/python" ]]; then
    "${PYTHON:-python3.12}" -m venv "$runtime"
fi
if ! cmp -s requirements.txt "$runtime/installed.txt"; then
    "$runtime/bin/python" -m pip install --only-binary=:all: -r requirements.txt
    cp requirements.txt "$runtime/installed.txt"
fi
exec "$runtime/bin/python" server.py
