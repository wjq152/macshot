# MacShot Personal 的本地识别与翻译

## 构建个人版

在仓库根目录使用 Xcode 命令行工具构建独立的调试版。它使用独立的偏好设置和屏幕录制权限，保留上游原有的发行配置。

```sh
xcodebuild -project macshot.xcodeproj -scheme macshot -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath build/Personal \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
  MACSHOT_BUNDLE_ID=com.wjq152.macshot MACSHOT_PRODUCT_NAME=MacShotPersonal build
```

应用位于 `build/Personal/Build/Products/Debug/MacShotPersonal.app`。这是本机开发构建，更新时请重新编译。上游发布包不包含个人版功能。

## 启用中文 OCR

1. 在仓库根目录运行 `scripts/local-ocr/start.sh`。已在 Apple Silicon 和 Python 3.12 验证。也可以设置环境变量 `PYTHON` 指向 Python 3.12。脚本首次启动时会联网创建独立虚拟环境并安装依赖，之后复用本地模型。
2. 等待终端显示 “MacShot OCR ready”。在个人版的设置 → 截图里，勾选「优先使用本地 PaddleOCR」，选择 `~/Library/Application Support/MacShotPersonal/local-ocr/pairing.key`。不要分享此文件。
3. 用 ⌥A 框选文字。普通 OCR 与截图翻译会优先使用本地服务。服务忙碌、未启动、配对失败或未识别到文字时会回退到系统 Vision。隐私脱敏、字符定位工具仍使用原有 Vision 路径。
4. 在运行服务的终端按 Control+C 即可停止。不会创建登录项。重启电脑后需要重新启动脚本。配对口令由应用保存在钥匙串中，取消勾选可移除。

服务在启动时预热 RapidOCR 自带的 PP-OCRv4 检测与识别模型，仅监听本机 127.0.0.1 的 18761 端口。每次只处理一张图，不保存截图和识别文本。默认关闭，使用时截图只发送给本机进程。低分辨率文字仍可能丢失空格，复制代码后请检查。

## 自定义翻译

在设置 → 截图 → 翻译中选择「配置 API」，输入兼容 OpenAI Chat Completions 的完整接口地址、模型、翻译提示词和可选 API 密钥，选择「保存并启用」。支持 HTTPS 和本机回环 HTTP 地址。密钥保存在系统钥匙串中，按接口地址绑定，仅保留最近保存的一把密钥。更换接口时请重新输入对应密钥。

翻译会把待译文字发送给指定服务。多行文本按序号分组，每次最多发送 20 行，单批上限 1000 行，服务商可能按量收费。失败时不会自动转发给其他服务。新配置默认沿用上游 Google 翻译，只有选中自定义服务后才使用该接口。

## 集成测试

先在仓库根目录运行 `scripts/run-tests.sh LocalPaddleOCRTests CustomTranslationTests`。用已安装依赖的 Python 和编译得到的 macshotTests.xctest 路径运行下方命令。测试需要 18761 端口空闲，会创建一次性配对文件和本地测试服务，退出时清理。

```sh
PYTHON="$HOME/Library/Application Support/MacShotPersonal/local-ocr/bin/python" \
  scripts/local-ocr/probe.sh "$TEST_BUNDLE"
```
