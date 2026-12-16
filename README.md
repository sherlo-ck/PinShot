# PinShot (macOS)

轻量级 macOS 原生截图、标注、贴图、OCR 识别与大模型 AI 翻译工具（Swift + SwiftUI + AppKit）。

## 核心功能

- **区域截图与框选**：基于 `ScreenCaptureKit` 的高分辨率 Retina 截屏，支持拖拽框选与 8 向控制点微调。
- **图片标注编辑**：矩形框选、椭圆圈选、箭头、自由画笔、马赛克打码、文字标注（支持中文输入法）、调色板、线宽/字号切换、撤销 (`⌘Z`)、保存 PNG (`⌘S`)、复制剪贴板 (`Enter` / `⌘C`)。
- **悬浮贴图**：
  - 支持截屏原地悬浮贴图，以及**一键将剪贴板内容（图片、Finder 复制的图片文件、文本/代码、十六进制颜色值）贴图为悬浮窗口**。
  - 支持多图同时贴图、左键拖拽移动、鼠标滚轮缩放、`⇧+滚轮` 调透明度、双击/`ESC` 关闭、右键直接复制图片/原文、保存 PNG、OCR 识别与 AI 翻译。
- **双引擎 OCR**：
  - 本地 Apple `Vision` 框架：离线免费、毫秒级响应、支持中/英/日/韩混合识别。
  - 大模型视觉 OCR：支持保留排版、Markdown 表格、代码块与 LaTeX 公式。
- **大模型 API 接入与流式翻译/问答**：
  - 兼容 OpenAI Chat Completions 协议与 SSE 流式输出（内置 OpenAI、Gemini、通义千问、DeepSeek、智谱、OpenRouter、本地 Ollama 预设模板，支持自定义 Base URL）。
  - 支持一键拉取 `/models` 可用模型列表并下拉选择（同时保留手动输入），内置连接测试。
  - 支持「视觉模型看图直译」与「本地 OCR + 文本模型翻译」两种模式，并可在结果窗口直接针对截图继续向大模型追问。
- **自定义全局快捷键**：所有全局快捷键均支持在「偏好设置 → 快捷键与权限」中点击自由录制（支持任意 `⌘`/`⌥`/`⌃` 组合键或单按 `F1`~`F12`）。

## 默认全局快捷键（可自由修改）

- `⌥A`：区域截图与标注
- `⌥O`：快捷截图并 OCR
- `⌥T`：快捷截图并翻译
- `⌥P`：快捷截图并贴图
- `⌥V`：贴图剪贴板内容（图片/文字/色值）

## 编译、打包与安装

```bash
chmod +x scripts/build_app.sh
./scripts/build_app.sh release
open dist/PinShot.app
```

安装到「应用程序」目录：

```bash
rm -rf /Applications/PinShot.app
cp -R dist/PinShot.app /Applications/PinShot.app
```

首次使用截图功能时，macOS 会提示授予「屏幕录制」权限；授权后如未立即生效，退出并重启一次 `PinShot` 即可。
