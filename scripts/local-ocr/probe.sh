#!/bin/bash
# Invoke with the test bundle from an existing macshotTests build.
set -euo pipefail
bundle="$(cd "$1" && pwd)"
cd "$(dirname "$0")"
work=$(mktemp -d)
export MACSHOT_OCR_PROBE_DIR="$work"
"${PYTHON:-python3.12}" -u -c 'from pathlib import Path
import os, server
server.TOKEN_FILE = Path(os.environ["MACSHOT_OCR_PROBE_DIR"]) / "pairing.key"
server.main()' >"$work/probe.log" &
pid=$!
cleanup() {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -f "$work/probe.log" "$work/pairing.key"
    rmdir "$work"
}
trap cleanup EXIT
for ((i=0;i<100;i++)); do
    kill -0 "$pid" || exit 1
    if grep -q 'OCR ready' "$work/probe.log"; then
        LLVM_PROFILE_FILE=/dev/null xcrun xctest -XCTest macshotTests.LocalOCRIntegrationTests/testChineseCapture "$bundle"
        exit
    fi
    sleep 0.2
done
echo "Local OCR did not start in time" >&2
exit 1
