# DS Telegram CallRecorder

Records Telegram calls automatically on two tracks: you and the other person separately. Removes echo and transcribes who said what, and when. All on your Mac.

[![Latest release](https://img.shields.io/github/v/release/dstudiolabs/ds-callrecorder?label=download&color=C6F43F&labelColor=0E0F12)](https://github.com/dstudiolabs/ds-callrecorder/releases)
[![macOS 14.2+](https://img.shields.io/badge/macOS-14.2%2B-0E0F12)](https://dstudio.com.ua/soft/ds-callrecorder/)
[![License: MIT](https://img.shields.io/badge/license-MIT-0E0F12)](LICENSE)

<p align="center">
  <img src="docs/en-14-panel-calls.png" width="300" alt="DS Telegram CallRecorder — panel calls">
  <img src="docs/en-12-panel-recording.png" width="300" alt="DS Telegram CallRecorder — panel recording">
  <img src="docs/en-07-settings-components.png" width="300" alt="DS Telegram CallRecorder — settings components">
</p>

The app notices a Telegram call on its own and records it on two tracks: you on one, the other person on the other. Afterwards you get clean audio and a transcript showing who said what, minute by minute.

> **Unofficial app.** Not affiliated with, endorsed or sponsored by Telegram. “Telegram” is a trademark of its owner and is used only to describe what the app works with. Record calls only where it is legal and, where required, with the other person’s consent.

## Features

- **Starts on its own** — Detects a Telegram call and starts recording. Hang up, and the recording closes by itself.
- **Two tracks** — Your voice and the other person’s voice as separate files. Easy to listen to, easy to transcribe.
- **No echo** — Without headphones, sound from your speakers leaks into the mic. The app cleans it up.
- **Who said what** — A transcript with a timestamp for every line: “00:14 — Client: …”. Copy it straight into your CRM or notes.
- **Plain files** — Recordings and transcripts live in a folder on your Mac. No cloud, no accounts.
- **Goes nowhere** — Transcription runs on the Whisper model on your computer. Audio never leaves your Mac.

17 interface languages (follows the system, switchable in Settings), light and dark theme, built-in update check.
Everything runs on your Mac — no accounts, no servers of ours.

## Install

**Download:** [DS-CallRecorder.dmg](https://github.com/dstudiolabs/ds-callrecorder/releases/latest/download/DS-CallRecorder.dmg) (or [DS-CallRecorder.zip](https://github.com/dstudiolabs/ds-callrecorder/releases/latest/download/DS-CallRecorder.zip)) from the [latest release](https://github.com/dstudiolabs/ds-callrecorder/releases) or from
[dstudio.com.ua/soft/ds-callrecorder](https://dstudio.com.ua/soft/ds-callrecorder/). Open the .dmg and drag **DS Telegram CallRecorder** to Applications.
The app is signed with a Developer ID and notarized by Apple.

**Homebrew:**

```sh
brew tap dstudiolabs/tap
brew trust dstudiolabs/tap   # Homebrew 5 asks to trust third-party taps once
brew install --cask ds-callrecorder
```

Requires macOS 14.2 or later, Apple Silicon or Intel.

## Build from source

Needs Xcode Command Line Tools (`xcode-select --install`) and Python 3 — no Xcode project, no SwiftPM.

```sh
git clone https://github.com/dstudiolabs/ds-callrecorder.git
cd ds-callrecorder
bin/build.sh calls               # → build/calls/DS Telegram CallRecorder.app
bin/build.sh calls --universal   # arm64 + x86_64
```

The first build also compiles `whisper-cli` from the [whisper.cpp](https://github.com/ggml-org/whisper.cpp) sources (`calls/tools/build-whisper.sh`, SHA-256 checked; `cmake` is fetched from pip into a temporary folder, Homebrew is not needed) and puts it into `Contents/MacOS`.

Without a signing certificate the app is signed ad-hoc (`SIGN_ID=-`); set `SIGN_ID="Developer ID Application: …"` to use yours.

Layout: `calls/` — the app (`app.conf`, `Sources/`, `i18n/`), `DStudioKit/` — the shared base of DStudio apps
(theme, onboarding, settings, permissions, components, updates), `tools/strings.py` — builds the localizations and stops
the build if a string is missing in any language.

## Credits

- [whisper.cpp](https://github.com/ggml-org/whisper.cpp) — MIT
- Whisper models — [openai/whisper](https://github.com/openai/whisper), MIT; downloaded on demand from [Hugging Face](https://huggingface.co/ggerganov/whisper.cpp) with a SHA-256 check
- [Silero VAD](https://github.com/snakers4/silero-vad) — MIT

## License

[MIT](LICENSE) © 2026 DStudio. Made in [DStudio](https://dstudio.com.ua) — more free apps: <https://dstudio.com.ua/soft>.

## Українською

**DS Telegram CallRecorder** — Сам записує дзвінки Telegram двома доріжками: ви окремо, співрозмовник окремо. Прибирає луну й робить розшифровку — хто що сказав і коли. Усе на вашому Mac.

- Завантажити: [DS-CallRecorder.dmg](https://github.com/dstudiolabs/ds-callrecorder/releases/latest/download/DS-CallRecorder.dmg) (або [.zip](https://github.com/dstudiolabs/ds-callrecorder/releases/latest/download/DS-CallRecorder.zip)), macOS 14.2+, Apple Silicon і Intel.
- Через Homebrew: `brew tap dstudiolabs/tap && brew trust dstudiolabs/tap && brew install --cask ds-callrecorder`
- Сторінка програми: <https://dstudio.com.ua/soft/ds-callrecorder/>

Безкоштовно, відкритий код (MIT). Працює на вашому Mac, без наших серверів.
