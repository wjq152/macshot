#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
base="${DERIVED_DATA:-$PWD/build/PersonalDerived}"
mkdir -p "$base" build/Personal
base="$(cd "$base" && pwd)"
venv="$base/ocr-runtime"
if [[ ! -x "$venv/bin/python" ]]; then
    "${PYTHON:-python3.12}" -m venv "$venv"
fi
"$venv/bin/python" -m pip install --only-binary=:all: -r scripts/local-ocr/requirements.txt -r scripts/local-ocr/build-requirements.txt
(
    cd scripts/local-ocr
    "$base/ocr-runtime/bin/python" -m PyInstaller --noconfirm --clean --console --onedir --name LocalOCR --collect-data rapidocr_onnxruntime --collect-binaries onnxruntime --exclude-module sympy --exclude-module matplotlib --exclude-module tkinter --exclude-module pytest --exclude-module IPython --distpath "$base/bundled" --workpath "$base/pybuild" --specpath "$base/pybuild" worker.py
)
xcodebuild -project macshot.xcodeproj -scheme macshot -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath "$base" COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= MACSHOT_BUNDLE_ID=com.wjq152.macshot MACSHOT_PRODUCT_NAME=MacShotPersonal build
stage="$(mktemp -d "$PWD/build/Personal/stage.XXXXXX")"
app="$stage/MacShotPersonal.app"
ditto "$base/Build/Products/Debug/MacShotPersonal.app" "$app"
runtime="$app/Contents/Resources/LocalOCR"
ditto "$base/bundled/LocalOCR" "$runtime"
"$venv/bin/python" - "$runtime" <<'PY'
from importlib.metadata import distributions
from pathlib import Path
import sys, shutil
for dist in distributions():
    for file in dist.files or ():
        if '.dist-info/' in str(file) and file.name.lower().startswith(('license','copying','notice')):
            target = Path(sys.argv[1], 'licenses', dist.name, file.name)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(dist.locate_file(file), target)
PY
# PyInstaller ad-hoc signs the collected Mach-O files. Verify them individually
# because code under Resources is sealed as data by the outer signature.
# The collected Python framework needs its own resource seal.
codesign --force --sign - "$runtime/_internal/Python.framework"
codesign --verify --strict "$runtime/_internal/Python.framework"
find "$runtime" -type f \( -name '*.so' -o -name '*.dylib' \) -print0 |
    xargs -0 codesign --verify --strict
codesign --force --sign - --entitlements scripts/local-ocr/worker.entitlements "$runtime/LocalOCR"
codesign --force --sign - --entitlements macshot/macshot.entitlements "$app"
codesign --verify --deep --strict "$app"
"$app/Contents/MacOS/MacShotPersonal" --probe-embedded-ocr
out="$PWD/build/Personal/MacShotPersonal.app"
if [[ -e "$out" ]]; then
    # Use a volume-local temporary backup for rebuilds. macOS manages its lifetime.
    backup="$(mktemp -d "${TMPDIR:-/tmp}/MacShotPersonal-backup.XXXXXX")"
    mv "$out" "$backup/previous.app"
    echo "Previous build saved in $backup/previous.app"
fi
mv "$app" "$out"
rmdir "$stage"
echo "$out"
