#!/bin/bash
# NicShot 本地一键发布: 给已构建并签名的 DMG 生成 Sparkle appcast.xml。
# 默认只生成本地文件; 显式 --publish 才用 gh 创建 GitHub Release 到 wjq152/macshot。
set -euo pipefail

ACCOUNT="com.wjq152.nicshot"
REPO="wjq152/macshot"
ASSET_NAME="NicShot.dmg"
MIN_SYSTEM="14.5"  # 内置 Python 运行时需要 macOS 14.5+

usage() {
    cat <<'EOF'
用法: release-nicshot.sh <DMG路径> <版本号> <build号> [--publish] [--dry-run]

  <DMG路径>   已构建签名好的 DMG (Release 里统一以 NicShot.dmg 上传)
  <版本号>    如 1.2.0 (含 -beta.1 时按预发布处理)
  <build号>   Sparkle 比较用的递增整数, 如 128
  --publish   生成后用 gh release create 发布到 wjq152/macshot, tag 为 nicshot-v<版本号>
  --dry-run   只打印将执行的命令, 不真正发布

环境变量:
  SPARKLE_BIN            Sparkle bin 目录 (含 sign_update), 或 sign_update 本身的路径
签名账户固定为本机钥匙串 com.wjq152.nicshot, 发布仓库固定为 wjq152/macshot, 不支持改向其他目标。

说明:
  - appcast.xml 生成在 DMG 同目录, 下载地址固定为
    https://github.com/wjq152/macshot/releases/download/nicshot-v<版本号>/NicShot.dmg
  - tag 以 nicshot-v 开头, 不匹配上游 build-release.yml 的 v*.*.* 触发规则, 不会误触上游工作流, 也不动 main。
  - 正式版 (非预发布) 发布后即成为 GitHub latest, 可通过
    https://github.com/wjq152/macshot/releases/latest/download/appcast.xml 获取更新源。
  - 不构建、不生成密钥、不推送分支。
EOF
}

DMG=""
VERSION=""
BUILD=""
PUBLISH=0
DRY_RUN=0
for arg in "$@"; do
    case "$arg" in
        --publish) PUBLISH=1 ;;
        --dry-run) DRY_RUN=1 ;;
        -h|--help) usage; exit 0 ;;
        --*) echo "未知参数: $arg" >&2; usage >&2; exit 2 ;;
        *)
            if [[ -z "$DMG" ]]; then DMG="$arg"
            elif [[ -z "$VERSION" ]]; then VERSION="$arg"
            elif [[ -z "$BUILD" ]]; then BUILD="$arg"
            else echo "参数过多: $arg" >&2; exit 2; fi
            ;;
    esac
done

[[ -n "$DMG" && -n "$VERSION" && -n "$BUILD" ]] || { usage >&2; exit 2; }
[[ -f "$DMG" ]] || { echo "DMG 不存在: $DMG" >&2; exit 1; }
VERSION="${VERSION#v}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([0-9A-Za-z.+-]*)$ ]] || { echo "版本号不合法: $VERSION (示例 1.2.0)" >&2; exit 1; }
[[ "$BUILD" =~ ^[1-9][0-9]*$ ]] || { echo "build 号必须为正整数: $BUILD" >&2; exit 1; }

IS_BETA=0
case "$VERSION" in *-*) IS_BETA=1 ;; esac

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="${NICSHOT_REPO_ROOT:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
DMG_DIR="$(cd "$(dirname "$DMG")" && pwd)"
DMG_ABS="$DMG_DIR/$(basename "$DMG")"
APPCAST="$DMG_DIR/appcast.xml"
TAG="nicshot-v${VERSION}"
DOWNLOAD_URL="https://github.com/${REPO}/releases/download/${TAG}/${ASSET_NAME}"
LATEST_URL="https://github.com/${REPO}/releases/latest/download/appcast.xml"
PUB_DATE="$(LC_ALL=C date -R)"

# --- 定位 sign_update: SPARKLE_BIN 指向 bin 目录, 也兼容直接指向文件 ---
SIGN_BIN=""
if [[ -n "${SPARKLE_BIN:-}" ]]; then
    if [[ -d "$SPARKLE_BIN" && -x "$SPARKLE_BIN/sign_update" ]]; then SIGN_BIN="$SPARKLE_BIN/sign_update"
    elif [[ -x "$SPARKLE_BIN" && ! -d "$SPARKLE_BIN" ]]; then SIGN_BIN="$SPARKLE_BIN"; fi
fi
if [[ -z "$SIGN_BIN" ]]; then
    for cand in "$REPO_ROOT/build/Sparkle/bin/sign_update" "$REPO_ROOT/vendor/sparkle/bin/sign_update"; do
        [[ -x "$cand" ]] && SIGN_BIN="$cand" && break
    done
fi
[[ -n "$SIGN_BIN" ]] || { echo "找不到 sign_update, 请设置 SPARKLE_BIN 指向 Sparkle bin 目录" >&2; exit 1; }

# --- 用本机钥匙串账户签名 DMG, 取 edSignature ---
SIGN_OUTPUT="$("$SIGN_BIN" "$DMG_ABS" --account "$ACCOUNT")"
ED_SIG="$(printf '%s' "$SIGN_OUTPUT" | sed -n 's/.*edSignature="\([^"]*\)".*/\1/p')"
[[ -n "$ED_SIG" ]] || { echo "sign_update 未返回 edSignature: $SIGN_OUTPUT" >&2; exit 1; }

FILESIZE="$(stat -f%z "$DMG_ABS")"
CHANNEL_LINE=""
[[ "$IS_BETA" = 1 ]] && CHANNEL_LINE="    <sparkle:channel>beta</sparkle:channel>"

# --- 生成 appcast.xml (合法性用 XML 解析校验, 与上游 workflow 一致) ---
TMP_APPCAST="$(mktemp)"
trap 'rm -f "$TMP_APPCAST"' EXIT
cat > "$TMP_APPCAST" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>NicShot</title>
    <link>https://github.com/${REPO}</link>
    <description>NicShot updates</description>
    <item>
      <title>v${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${BUILD}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>${MIN_SYSTEM}</sparkle:minimumSystemVersion>
${CHANNEL_LINE:+${CHANNEL_LINE}}
      <enclosure url="${DOWNLOAD_URL}" length="${FILESIZE}" type="application/octet-stream" sparkle:edSignature="${ED_SIG}" />
    </item>
  </channel>
</rss>
EOF
python3 -c "import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])" "$TMP_APPCAST" || {
    echo "生成的 appcast.xml 不是合法 XML, 中止" >&2; exit 1;
}
cp "$TMP_APPCAST" "$APPCAST"
echo "已生成: $APPCAST"
echo "下载地址: $DOWNLOAD_URL"

if [[ "$PUBLISH" != 1 ]]; then
    echo "默认仅本地生成。需要正式发布时加 --publish 重新运行。"
    exit 0
fi

# --- 正式发布到 GitHub 分叉仓, 不触发上游 workflow, 不动 main ---
command -v gh >/dev/null || { echo "未找到 gh CLI" >&2; exit 1; }
git -C "$REPO_ROOT" diff --quiet HEAD -- || {
    echo "请先提交已修改的源码并重新确认构建版本" >&2
    exit 1
}
HEAD_SHA="$(git -C "$REPO_ROOT" rev-parse HEAD)"
gh api "repos/$REPO/commits/$HEAD_SHA" --silent || {
    echo "请先将当前提交推送到 $REPO" >&2
    exit 1
}
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    echo "Release $TAG 已存在, 拒绝重复发布" >&2; exit 1;
fi

STAGE="$(mktemp -d)"
trap 'rm -f "$TMP_APPCAST"; rm -rf "$STAGE"' EXIT
cp "$DMG_ABS" "$STAGE/$ASSET_NAME"
cp "$APPCAST" "$STAGE/appcast.xml"

PRERELEASE_FLAG=""
[[ "$IS_BETA" = 1 ]] && PRERELEASE_FLAG="--prerelease"

cat > "$STAGE/notes.txt" <<EOF
NicShot v${VERSION} (Build ${BUILD})

- 支持 Apple Silicon Mac，要求 macOS ${MIN_SYSTEM} 或以上。请下载 NicShot.dmg，把 NicShot 拖到「应用程序」。
- 默认快捷键为 ⌥E 截图、⌥A 框选识别、⌥R 录屏。首次使用请授予屏幕录制权限。
- 内置离线 PP-OCRv4，识别失败时回退到系统 Vision。翻译会将选定文字发送给 Google 或所配置的服务商。
- 此版本采用 ad-hoc 签名，未经 Apple 公证，系统可能提示无法验证开发者。Sparkle 更新包使用独立的 Ed25519 密钥签名。
- 基于 [macshot](https://github.com/sw33tLie/macshot) 开发，保留 GPL-3.0 许可。[对应源码](https://github.com/${REPO}/tree/${TAG}) · [更新清单](${LATEST_URL})
EOF

NOTES_LINE="正式版: 发布后将成为 GitHub latest, ${LATEST_URL} 指向本版本 appcast.xml"
[[ "$IS_BETA" = 1 ]] && NOTES_LINE="预发布版本: 不会成为 GitHub latest, 不影响正式版更新源"
echo "$NOTES_LINE"

CMD=(gh release create "$TAG"
     --repo "$REPO"
     --title "NicShot v${VERSION}"
     --notes-file "$STAGE/notes.txt"
     --target "$HEAD_SHA"
     ${PRERELEASE_FLAG:+$PRERELEASE_FLAG}
     "$STAGE/$ASSET_NAME" "$STAGE/appcast.xml")

if [[ "$DRY_RUN" = 1 ]]; then
    printf 'DRY-RUN 将执行:'
    printf ' %q' "${CMD[@]}"
    echo
    exit 0
fi

"${CMD[@]}"
echo "已发布: https://github.com/${REPO}/releases/tag/${TAG}"

# 正式版同步 latest: 非预发布 Release 会自动成为 latest, 这里核对实际指向
if [[ "$IS_BETA" != 1 ]]; then
    LATEST_TAG="$(gh api "repos/${REPO}/releases/latest" --jq .tag_name 2>/dev/null || true)"
    if [[ "$LATEST_TAG" == "$TAG" ]]; then
        echo "latest 已指向 $TAG: $LATEST_URL"
    else
        echo "警告: GitHub latest 当前为 ${LATEST_TAG:-未知}, 期望 $TAG, 请核对后再宣称更新源已同步" >&2
    fi
fi
