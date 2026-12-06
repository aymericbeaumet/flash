# Flash and MacWhisper

[MacWhisper](https://macwhisper.com) by Jordi Bruin (Good Snooze) is a native
macOS transcription studio built around local Whisper models. Its main job is
turning audio and video files, interviews, podcasts, YouTube URLs, and
meetings into timestamped transcripts with speaker diarization, batch queues,
watch folders, and exports to SRT, VTT, PDF, DOCX, CSV, HTML, and Markdown.

It is closed source: free for smaller Whisper models (Tiny and Base) on single
files, and €64 one-time for MacWhisper Pro (also listed on the Mac App Store
as *Whisper Transcription*); current releases require macOS 15+.

MacWhisper also includes a global dictation mode, which is where it overlaps
with Flash's native [dictation](../dictation.md) (`ParakeetUltraSTT` +
`SileroVAD` + sandboxed `polisher`/`ollama` plugins, runnable completely standalone via lazy
`FlashModule` activation). Flash does not try to replace MacWhisper's file and
meeting workflow; this page covers the live dictation overlap and how the two
fit together.

| | MacWhisper | Flash |
| --- | --- | --- |
| License, price | Closed; Free (Tiny/Base files), Pro €64 one-time | MIT, free |
| Platforms | macOS 15+ (current releases) | macOS 13+ (macOS 14+ on Apple Silicon for native dictation) |
| Primary focus | Audio/video file, YouTube, and meeting transcription; global dictation included | Keyboard desktop with native live dictation |
| Speech engines | Whisper family (Tiny to Large-v3 Turbo, ~100 languages), plus additional/cloud engines in Pro | Local Parakeet Ultra (INT8 CoreML on ANE; English, French, European languages) + Silero VAD |
| File & video transcription | Drag-and-drop files, batch folders, watch folders, YouTube URLs, SRT/VTT/DOCX/PDF export | None (live microphone dictation only) |
| Speaker diarization | Built in (Pro) | None |
| AI post-processing | BYOK cloud LLMs (OpenAI, Anthropic, Google, Groq) for cleanup, translation, summaries (Pro) | Local Ollama (`ministral-3:8b`, loopback by default; `allow_remote = true` opt-in) for bilingual cleanup |
| History & editing | Transcript editor with synced audio playback, timestamps, saved sessions | Ephemeral (pastes and clears; nothing saved to disk) |
| Indicator & UI | App window, menu-bar icon, dictation overlay | Inline in the status-bar mode pill (`NORMAL` → `● 0:04` → `✦ …`, zero bar shift; `#{flash.dictation}` for widgets/custom templates) or click-through overlay pill |
| Configuration | Native GUI settings | One TOML file (`flash.toml`), live reload, `flash config check`, `flash resident doctor` |

## Where MacWhisper is stronger

- **Audio, video, YouTube, and meeting transcription.** Drop a recording, point
  at a watch folder, or paste a YouTube URL and export timestamped SRT/VTT
  subtitles, DOCX, PDF, or Markdown. Flash transcribes live microphone input
  only.
- **Speaker diarization and synced editing.** Labels who spoke when and lets
  you play back audio tied to each segment while correcting transcripts. Flash
  produces plain text and keeps no recordings.
- **Whisper's ~100-language catalog.** Covers non-European languages (such as
  Japanese, Mandarin, Korean, or Arabic) and lets you trade speed for accuracy
  across Whisper sizes. Flash starts focused on Parakeet Ultra (English,
  French, and European languages).
- **AI summaries and translation.** BYOK cloud prompts can summarize, translate,
  or extract action items from long recordings. Flash's enhancer cleans spoken
  wording strictly in the spoken language without translating or summarizing.
- **In-app model downloads and GUI.** Pick and download models inside the app
  without setting up Ollama or editing TOML.

## Where Flash is stronger

- **Latency and footprint for everyday dictation.** Silero VAD chunks speech
  every 256 ms and runs Parakeet Ultra INT8 on the Apple Neural Engine in the
  background (~45–50 ms per 5 s utterance on Apple Silicon) inside the resident
  Flash already runs, without keeping a transcription studio open.
- **Free and MIT-licensed.** Local Parakeet Ultra and local Ollama cleanup cost
  nothing and need no Pro licence.
- **Direct Flashlight prompting and clean clipboard.** Dictate straight into
  [flashlight](../flashlight.md) (`!claude`, `!chatgpt`, `!cgpt`, or any
  bang/query) with no clipboard round-trip. In every other app, Flash uses
  `PasteboardSnapshot` with `org.nspasteboard.TransientType` so clipboard
  history stays clean and your previous copy returns untouched.
- **Prioritized microphones without mutating macOS defaults.** Selects the
  first connected device in `[dictation] microphones` without changing macOS's
  system default input.
- **Dotfiles, CLI, and status bar.** Configured in `flash.toml`, callable via
  `flash dictate toggle` / `start` / `stop` / `cancel`, rendered inline in the
  mode pill by default (`NORMAL` → `● 0:04` → `✦ …`, keeping the active mode's
  color and exact width with zero bar shift, while `#{flash.dictation}` remains
  available for widgets or custom templates), and verified by
  `flash resident doctor`.
- **Lower OS floor for dictation** (macOS 14+ vs current MacWhisper's
  macOS 15+).

## Flash features you might like

- Direct AI chat prompting: `cmd+<space>` → `!claude` (or `!chatgpt` /
  `!cgpt`) → `alt+<space>` → speak → `alt+<space>` → `Return` sends a dictated
  prompt straight into a new Claude.app or ChatGPT.app conversation.
- Inline dictation status inside Flash's [status bar](../statusbar.md) mode
  pill by default (`NORMAL` → `● 0:04` → `✦ …`, keeping the active mode's color
  and exact width with zero bar shift), explicit `#{flash.dictation}` and
  `#{flash.dictation_state}` tokens for widgets or custom templates, or the
  click-through `OverlayPanel` pill when the bar is hidden.
- Unicode-aware NFC `vocabulary` and `[dictation.replacements]` for accented
  names and recurring ASR slips.
- `flash audio input` ([audio devices](../audio.md)) to inspect CoreAudio
  names and UIDs for `[dictation] microphones`.
- Hints, NORMAL mode, `!clip` clipboard history, window placement, tiling, and
  popups in the same config file.

## Moving from MacWhisper

Keep MacWhisper for audio/video files, interviews, subtitles, and diarization;
move only everyday global dictation if you want Flash to own that shortcut.

| MacWhisper | Flash |
| --- | --- |
| Global dictation hotkey | `"alt+<space>" = ["flash", "dictate", "toggle"]` in `[mode.all.mappings]` |
| Cancel dictation | `Escape`, or `flash dictate cancel` |
| Input device | `[dictation] microphones = [...]` (priority list, leaves macOS default untouched) |
| Custom words / replacements | `[dictation] vocabulary` and `[dictation.replacements]` |
| AI cleanup (BYOK) | `[dictation] enhance = true` with local Ollama (`ministral-3:8b`) |
| Audio/video files, YouTube, batch/watch folders, speaker diarization, SRT/VTT export | Keep MacWhisper |

Place `parakeet-ultra/` (and optional `silero-vad/`) under
`~/Library/Application Support/FluidAudio/Models`, pull `ministral-3:8b` in
Ollama (`ollama pull ministral-3:8b`), and enable `[dictation]` in
`~/.config/flash/flash.toml`:

```toml
[dictation]
enabled = true
microphones = ["Shure MV7", "Studio Display Microphone", "MacBook Pro Microphone"]
vocabulary = ["Flashlight", "CoreML", "tmux"]

[mode.all.mappings]
"alt+<space>" = ["flash", "dictate", "toggle"]
```

Verify with `flash config check` and `flash resident doctor`.

## Using both

Running both is the natural setup: disable MacWhisper's global dictation
shortcut (or assign it a different key), launch MacWhisper only when you have
an audio file, video, or meeting to transcribe, and let Flash handle fast daily
dictation across apps and Flashlight.

*Checked 2026-12-01 against [macwhisper.com](https://macwhisper.com) and the
[MacWhisper Gumroad listing](https://goodsnooze.gumroad.com/l/macwhisper).*
