🌐 **Language:** **English** | [Русский](README.ru.md)

# Prosvet

Local on-screen OCR translator for Windows x64 written in D (`ldc2`) and native Win32 API.
Paints over original text by matching the surrounding background color and draws the translated text directly in place via a click-through transparent overlay.

## Features
- **Screen Capture:** `BitBlt` + `WDA_EXCLUDEFROMCAPTURE` (overlay never pollutes screenshots in Live mode), Per-Monitor V2 DPI awareness.
- **OCR Backends:**
  - **Windows.Media.Ocr (WinRT)** — zero extra weight, instant CPU recognition, automatic language prefix matching (`en` → `en-US`) and paragraph/message grouping.
  - **RapidOCR (PaddleOCR ONNX)** — optional standalone backend (`runtime/RapidOCR-json/RapidOCR-json.exe`) for games, stylized fonts, and manga, with automatic fallback to WinRT OCR.
- **Combined Local Translator (`CombinedTranslator`):**
  - **`llama.cpp` (`llama-server.exe`, Vulkan GPU / CPU):** automatic download from GitHub + GGUF presets (`Qwen2.5 1.5B`, `Qwen2.5 3B`, or any custom `.gguf`), lazy startup and idle auto-unload.
  - **External local OpenAI-compatible API:** Ollama, LM Studio, or any local server — usable directly or as a fallback in `hybrid` mode.
  - Built-in in-memory translation cache for instant repeats in Discord & Live mode.
- **Inpainting & Overlay:** perimeter median background fill, automatic contrast text color, box blur for complex/game backgrounds, binary-search auto-fit typography, non-blocking background worker with HUD status pill.
- **Tray, Settings & Hotkeys:** native Win32 Settings window (double-click tray icon), `EN / RU` UI, GitHub update check, single-instance guard, Inno Setup installer (`installer/prosvet.iss`).
  - `Alt+Q` — Snip & translate region.
  - `Alt+W` — Translate active window.
  - `Alt+L` — Live region (auto-updates when pixels change).
  - `Esc` — Hide overlay / stop Live mode (only captured while overlay is visible).

## Build (Windows x64)
Requires **LDC2** (`dub`) and **MSVC** linker:

```powershell
dub test --compiler=ldc2
dub build --compiler=ldc2 --build=release
.\bin\prosvet.exe --setup
.\bin\prosvet.exe
```

## CLI Flags
- `--check` — verify OCR engines, installed languages, config path, and translator status.
- `--setup` — download `llama.cpp` runtime and selected GGUF model and exit.
- `--image=<path>` (`--out=<path>`, `--ocr-only`) — run full OCR + translation + inpainting on an image file and save PNG output.
