<p align="center"><a href="README.md">简体中文</a> · <b>English</b></p>

<p align="center">
  <img src="cover.png" alt="DSH4Pixel11 cover: the home-screen widget pixel art" width="360">
</p>

# DSH4Pixel11

**A DeepSeek Harness phone client tailor-made for the Pixel 11.**

Rewritten from the open-source [dsh-go](https://github.com/ccch1mneyyy/dsh-Go) project and heavily trimmed, keeping only the features that actually earn their place on this phone.

> A personal build, not an official release; tuned for the Pixel 11 (Android) only — other devices are not guaranteed. The repository is sanitized: no signing material, keys or personal data; the built-in default remote server address is a placeholder (`192.0.2.10`).

## Highlights

### 1. Rewritten from open-source dsh-go, heavily trimmed

- Same architecture and DSH engine as dsh-go: the bundled **DSH 0.3.0-rc.5** runtime (arm64 / PRoot) with 177 runtime patches;
- Dropped what this build does not need: **companion / companion room, voice calls, Office→PDF conversion, the legacy schedule protocol, cloud speech recognition** (DeepSeek cloud / other cloud services), and more;
- The UI is down to three bottom tabs: **Tasks / Chat / Settings**;
- Voice input is local-only: the phone's system recognizer or the downloaded streaming voice model (Chinese + English) — no cloud option;
- One fixed dependency set (sherpa-onnx 2.0.4 + onnxruntime 1.28), built for this one phone.

### 2. Seamless Pixel 11 on-device Gemini Nano

- Pick **Gemini Nano 4 Fast (on-device)** or **Gemini Nano 4 Full (on-device · Preview TPU)** (the latter needs the full model downloaded in AI Core first) in the new-chat model picker: both go through the Pixel's AICore / Gemini Nano and **work offline**;
- On-device capabilities: image description, summarization, proofreading, rewriting, free-form prompts — check status and download on demand in Settings;
- Creating scheduled tasks with the local model works too (literal `\n` in the rrule is normalized so validation passes).

### 3. Custom tasks

- The **Tasks** tab: see and manage scheduled tasks — next run, linked session and instruction, edit, **run now**, run history, delete;
- Create tasks in plain language (rrule), e.g. "remind me to drink water at 9 every morning": the assistant calls `schedule_create` and the task shows up in the Tasks tab right away;
- Wired to DSH 0.3.0's `schedule/edit` (update/delete), `schedule/run` (run now), `schedule/history` and `schedule/catalog`.

### 4. Private data collection and a selectively used memory store

- **Local collection (Today)**: health, notifications, travel (flights / trains / hotels parsed from SMS), usage → a "Today" panel; the data stays on the phone;
- **Memory candidates → confirmation → memory store**: candidates with evidence are distilled from stored signals (`signal → candidates → pending queue → your confirmation → long-term memory`):
  - only written to long-term memory **after you confirm**;
  - at most one question a day, no question without evidence, unconfirmed candidates expire after 30 days;
- **Selective use**: only confirmed memory entries are used by the model (memory MCP), and you can manage or delete them one by one.

## Voice input

Tap the microphone on the right of the composer:

- **Voice model**: the downloaded streaming zipformer model (about 198 MB, Chinese + English, same model as live captions) recognizes speech, types words into the composer as you speak, **stops by itself** after one second of silence, and its flushed text is the final result; the model lives inside the app, so it also works on a remote host;
- **Live captions**: the same streaming model types words into the composer as you speak, and **stops by itself** after one second of silence;
- Only three modes: **Auto / System / Voice model** — no cloud recognizer, audio never goes to a cloud service.

## Building

This repository keeps only the implementation: `app/` (Flutter app + Android project), `packages/` (`dsh_client` / `dsh_remote` / `dartssh2`) and `runtime/` (DSH runtime patches, bridge, lock files, etc.). Build the APK with Flutter (`cd app && flutter build apk --debug --flavor arm64 --target-platform android-arm64 --no-pub`); rebuild the DSH runtime with `runtime/build-runtime.sh` (its output is large and not committed). Tests, docs site, scripts, signing material and build outputs are not included.

## License

[AGPL-3.0](LICENSE), same as upstream dsh-go. The full modified source is this repository; upstream: [ccch1mneyyy/dsh-Go](https://github.com/ccch1mneyyy/dsh-Go).
