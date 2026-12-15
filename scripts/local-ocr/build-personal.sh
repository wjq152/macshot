#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
version="${NICSHOT_VERSION:-1.0.0}"
build="${NICSHOT_BUILD:-1}"
base="${DERIVED_DATA:-$PWD/build/NicShotDerived}"
mkdir -p "$base" build/NicShot
base="$(cd "$base" && pwd)"
venv="$base/ocr-runtime"
if [[ ! -x "$venv/bin/python" ]]; then
    "${PYTHON:-python3.12}" -m venv "$venv"
fi
"$venv/bin/python" -m pip install --only-binary=:all: -r scripts/local-ocr/requirements.txt -r scripts/local-ocr/build-requirements.txt
(
    cd scripts/local-ocr
    "$base/ocr-runtime/bin/python" -m PyInstaller --noconfirm --clean --console --onedir --name LocalOCR --collect-data rapidocr_onnxruntime --collect-binaries onnxruntime --exclude-module readline --exclude-module sympy --exclude-module matplotlib --exclude-module tkinter --exclude-module pytest --exclude-module IPython --distpath "$base/bundled" --workpath "$base/pybuild" --specpath "$base/pybuild" worker.py
)
xcodebuild -project macshot.xcodeproj -scheme macshot -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath "$base" ARCHS=arm64 COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= MACSHOT_BUNDLE_ID=com.wjq152.nicshot MACSHOT_PRODUCT_NAME=NicShot \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" \
    ASSETCATALOG_COMPILER_APPICON_NAME=NicShotIcon 'OTHER_SWIFT_FLAGS=$(inherited) -D NICSHOT' build
stage="$(mktemp -d "$PWD/build/NicShot/stage.XXXXXX")"
app="$stage/NicShot.app"
ditto "$base/Build/Products/Release/NicShot.app" "$app"
info="$app/Contents/Info.plist"
plutil -replace LSMinimumSystemVersion -string 14.5 "$info"
plutil -replace SUFeedURL -string 'https://github.com/wjq152/macshot/releases/latest/download/appcast.xml' "$info"
plutil -replace SUPublicEDKey -string '8EflMO6F56/YDsTSxpk6QS1UySTJquuRTHl5Lup953Y=' "$info"
plutil -replace CFBundleDisplayName -string NicShot "$info"
plutil -replace NSHumanReadableCopyright -string "NicShot · Based on macshot by sw33tLie · GPL-3.0" "$info"
for key in NSMicrophoneUsageDescription NSCameraUsageDescription NSSpeechRecognitionUsageDescription "Privacy - Screen Capture Usage Description"; do
    if description=$(plutil -extract "$key" raw "$info" 2>/dev/null); then
        plutil -replace "$key" -string "${description/macshot/NicShot}" "$info"
    fi
done
sed 's/com.sw33tlie.macshot.macshot-sp/com.wjq152.nicshot-sp/g' macshot/macshot.entitlements > "$base/NicShot.entitlements"
cp LICENSE "$app/Contents/Resources/NicShot-LICENSE.txt"
runtime="$app/Contents/Resources/LocalOCR"
ditto "$base/bundled/LocalOCR" "$runtime"
"$venv/bin/python" - "$runtime" <<'PY'
from importlib.metadata import distributions
from pathlib import Path
import sys, shutil, sysconfig
license_file = Path(sysconfig.get_path("stdlib")) / "LICENSE.txt"
if license_file.exists():
    shutil.copyfile(license_file, Path(sys.argv[1], "Python-LICENSE.txt"))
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
if [[ -d "$runtime/_internal/Python.framework" ]]; then
    codesign --force --sign - "$runtime/_internal/Python.framework"
    codesign --verify --strict "$runtime/_internal/Python.framework"
fi
find "$runtime" -type f \( -name '*.so' -o -name '*.dylib' \) -print0 |
    xargs -0 codesign --verify --strict
codesign --force --sign - --entitlements scripts/local-ocr/worker.entitlements "$runtime/LocalOCR"
codesign --force --sign - --entitlements "$base/NicShot.entitlements" "$app"
codesign --verify --deep --strict "$app"
"$app/Contents/MacOS/NicShot" --probe-embedded-ocr
out="$PWD/build/NicShot/NicShot.app"
if [[ -e "$out" ]]; then
    # Use a volume-local temporary backup for rebuilds. macOS manages its lifetime.
    backup="$(mktemp -d "${TMPDIR:-/tmp}/NicShot-backup.XXXXXX")"
    mv "$out" "$backup/previous.app"
    echo "Previous build saved in $backup/previous.app"
fi
mv "$app" "$out"
rmdir "$stage"
echo "$out"
