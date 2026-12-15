# NicShot 的本地识别与翻译

## 内置模型的个人版

在运行 macOS 14.5 或更高版本的 Apple Silicon Mac 上安装完整 Xcode 和 Python 3.12 后，从仓库根目录运行以下命令。首次构建需要联网下载依赖，构建时可以用环境变量 `PYTHON` 指定解释器路径。

```sh
scripts/local-ocr/build-personal.sh
```

脚本打包 RapidOCR、ONNX Runtime、PP-OCRv4 模型和 Python 运行环境，使用本机临时签名，检查签名，再用合成中英文样张进行沙盒识别测试。通过后生成 `build/NicShot/NicShot.app`，旧版本暂存于脚本输出的系统临时目录，系统可能清理该目录。此 Release 包采用临时签名，未经过 Apple 公证。新的应用标识 com.wjq152.nicshot 需要独立授予屏幕录制权限，旧版设置和历史不会自动迁移。上游发行包不含本分支的改动。

直接打开应用即可使用，无需另装运行环境、启动服务或配对。新配置默认启用，原有手动开关和快捷键优先。默认用 ⌥E 截图、⌥A 框选识别、⌥R 录屏。在设置 → 截图中取消「优先使用本地 PaddleOCR」可以关闭模型并释放进程。

启用后，应用启动时在后台预热，退出时停止。截图通过进程管道传输，模型不监听端口，不保存图片或识别结果。普通 OCR 与截图翻译优先使用内置模型，忙碌、超时或没有结果时回退到系统 Vision。隐私脱敏与精确字符定位仍使用 Vision。小字识别可能丢失空格。翻译服务另行联网。

## NicShot 更新与发布

NicShot 仅从 [本仓库最新正式版](https://github.com/wjq152/macshot/releases/latest/download/appcast.xml) 获取更新。默认每天检查，也可从菜单手动检查，安装需用户确认。应用内置 Sparkle Ed25519 公钥，私钥保存在维护者本机钥匙串的 com.wjq152.nicshot 账户。更新签名与 Apple 开发者签名用途不同。

构建下一版时设置 `NICSHOT_VERSION` 和递增的整数 `NICSHOT_BUILD`，再运行上面的构建脚本。维护者可在同一环境中运行以下命令生成磁盘映像及更新清单。构建和打包应使用相同的 `DERIVED_DATA`。其他维护者如需独立发行，应先使用自己的标识、仓库、密钥和更新源。

```sh
scripts/local-ocr/package-nicshot.sh
```

核对当前已推送的提交、包版本和签名后，使用 `scripts/local-ocr/package-nicshot.sh --publish` 创建公开的 `nicshot-v版本号` Release。发布后检查 latest 和安装包签名。预发布版不进入正式更新源。

## 开发用外部服务

直接用 Xcode 编译而未打包模型时，默认使用 Vision。仅这种构建需要以下步骤才能额外启用 PaddleOCR。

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
