# Flash and Superwhisper

> **Quick verdict:** Looking for a free, open-source Superwhisper alternative for macOS Apple Silicon? Choose **Flash** if you want MIT-licensed, ~100× real-time local Parakeet dictation on the Apple Neural Engine with optional local Ollama cleanup, dotfiles TOML config, and no $8.49/month or $249.99 Pro paywall (can run dictation-only). Keep **Superwhisper** if you need custom per-app AI Modes, audio/video file transcription, meeting capture, Intel Mac support, or Windows/iOS/Android apps.

[Superwhisper](https://superwhisper.com) is a commercial voice-to-text app for
macOS (macOS 14+, Apple Silicon and Intel), Windows, iOS, and Android. Its free
tier gives unlimited dictation on local Whisper models with up to two modes
(without AI post-processing) plus custom vocabulary and replacements. Pro
($8.49/month, $84.99/year, or $249.99 lifetime across devices, with a
3,000-word Pro trial) unlocks cloud speech models, advanced local models
including Parakeet, unlimited AI formatting Modes (Mail, Message, Super,
Meetings, custom prompts), context awareness, file transcription, and speaker
separation.

Flash's native [dictation](../dictation.md) (`ParakeetUltraSTT` + `SileroVAD` +
the sandboxed `polisher`/`ollama` plugins) overlaps on fast, local speech-to-text with optional
local AI cleanup — free, MIT-licensed, self-serve (with a dictation-only
config leaving hints, plugins, and the status bar dormant via `FlashModule`),
and wired straight into your dotfiles and [flashlight](../flashlight.md).

| | Superwhisper | Flash |
| --- | --- | --- |
| License, price | Closed; Free tier (local Whisper, 2 modes, no AI); Pro $8.49/mo, $84.99/yr, or $249.99 lifetime | MIT, free |
| Platforms | macOS 14+ (Apple Silicon & Intel), Windows, iOS, Android | macOS 13+ (macOS 14+ on Apple Silicon for native dictation) |
| Permissions | Microphone, Accessibility; optional Screen & System Audio Recording for Meetings and context | Accessibility, Microphone; never Screen Recording for dictation |
| Speech engines | Local Whisper (free); local Parakeet/Cohere and cloud ASR (Pro) | Local Parakeet Ultra (INT8 CoreML on ANE) + Silero VAD |
| AI cleanup | Local or cloud LLMs with per-app custom prompts and screen/clipboard context (Pro) | Local Ollama (`ministral-3:8b`, loopback by default; `allow_remote = true` opt-in); single bilingual EN/FR cleanup prompt |
| Modes & files | Unlimited custom Modes with app auto-activation; audio/video file transcription and Meetings (Pro) | One global config; live microphone dictation only |
| History | Built-in recording and transcript history | Ephemeral (nothing saved to disk) |
| Activation | Push-to-talk (hold) or toggle | Toggle (`dictate toggle` / `start` / `stop` / `cancel`; `Escape` cancels) |
| Indicator & UI | Floating recorder window, menu-bar icon, settings UI | Inline in the status-bar mode pill (`NORMAL` → `● 0:04` → `✦ …`, zero bar shift; `#{flash.dictation}` for widgets/custom templates) or click-through overlay pill |
| Beyond dictation | Dedicated dictation & meeting app | Hints, NORMAL mode, flashlight, window placement, tiling, status bar, widgets, popups, plugins |
| Configuration | Settings window and mode editor | One TOML file (`flash.toml`), live reload, `flash config check` |

## Where Superwhisper is stronger

- **Custom AI Modes with app auto-activation.** Built-in presets (Mail,
  Message, Notes, Meetings) and custom prompts switch automatically by focused
  app and can use clipboard or screen context to shape formatting. Flash uses
  one cleanup prompt and reads no screen or clipboard context.
- **Model breadth and cloud fallback.** Local Whisper models (even on the free
  tier for ~100 languages), local Parakeet/Cohere, and cloud models when you
  want heavier formatting without local RAM overhead. Flash starts with local
  Parakeet Ultra (English, French, and European languages) plus Ollama.
- **Files and Meetings.** Transcribes dropped audio/video files and records
  calls with speaker separation. Flash handles live microphone dictation only.
- **Cross-platform and Intel support.** One Pro licence covers macOS (including
  Intel Macs), Windows, iOS, and Android. Flash's native dictation requires
  Apple Silicon and macOS 14+.
- **Push-to-talk and recording history.** Supports hold-to-talk activation and
  keeps searchable past transcripts and audio. Flash is toggle-only and keeps
  transcripts ephemeral.
- **In-app setup.** Downloads models inside a settings UI without configuring
  Ollama or editing TOML.

## Where Flash is stronger

- **Free, open source, and local Parakeet + AI cleanup at $0.** Superwhisper
  gates Parakeet and AI post-processing behind Pro ($84.99/year or $249.99
  lifetime); Flash runs local Parakeet Ultra on the Apple Neural Engine and
  local Ollama cleanup under the MIT licence.
- **Configured in dotfiles.** Prioritized microphones, NFC Unicode vocabulary,
  replacements, Ollama endpoint, and hotkeys live in `flash.toml`, reload live
  on save, and validate with `flash config check` and `flash resident doctor`.
- **Strict local privacy boundary.** Audio never leaves memory, no account is
  needed, Screen Recording is never requested for dictation, and Ollama stays
  restricted to loopback unless you explicitly set `allow_remote = true`
  ([privacy](../privacy.md)).
- **No floating window chrome or extra resident.** By default dictation swaps
  inline into Flash's [status bar](../statusbar.md) mode pill (`NORMAL` →
  `● 0:04` → `✦ …`), keeping the active mode's color and exact width with zero
  bar shift (`#{flash.dictation}` remains available for widgets or custom
  templates), or falls back to a click-through `OverlayPanel` pill when the bar
  is hidden — inside the resident Flash already runs.
- **Direct Flashlight prompting and clean clipboard.** Dictate straight into
  `!claude`, `!chatgpt`, `!cgpt`, or any Flashlight bang/query without
  touching the clipboard; regular app pastes borrow the clipboard via
  `PasteboardSnapshot` with `org.nspasteboard.TransientType` so clipboard
  history stays clean and your previous copy returns intact.
- **Prioritized microphones without mutating macOS defaults.** Picks the first
  connected device in `[dictation] microphones` without altering macOS's system
  input setting.

## Flash features you might like

- Direct AI chat prompting in Flashlight: `cmd+<space>` → `!claude` (or
  `!chatgpt` / `!cgpt`) → `alt+<space>` → speak → `alt+<space>` → `Return`
  sends a dictated prompt straight into a new Claude.app or ChatGPT.app
  conversation.
- Zero-shift inline dictation inside the `[statusbar]` mode pill by default
  (`NORMAL` → `● 0:04` → `✦ …`, keeping the active mode's color and exact
  width), with `#{flash.dictation}` and `#{flash.dictation_state}` available
  for widgets or custom templates.
- Speculative Ollama GPU prewarm (`prewarm = true`) on recording start, with
  automatic fallback to normalized raw Parakeet text whenever Ollama is stopped
  or times out.
- Unicode-aware NFC `vocabulary` and `[dictation.replacements]` for accented
  names and recurring recognition fixes.
- Hints, NORMAL mode, `!clip` clipboard history, window placement, tiling, and
  popups in the same configuration file.

## Moving from Superwhisper

| Superwhisper | Flash |
| --- | --- |
| Toggle dictation shortcut | `"alt+<space>" = ["flash", "dictate", "toggle"]` in `[mode.all.mappings]` |
| Push-to-talk hold | Not available yet (use toggle; `Escape` cancels) |
| Local Parakeet model (Pro) | `FluidInference/parakeet-ultra-coreml` under `[dictation] model_dir` |
| AI formatting mode (Pro) | `[dictation] enhance = true` with local Ollama (`ministral-3:8b`) |
| Custom vocabulary | `[dictation] vocabulary = [...]` |
| Text replacements | `[dictation.replacements]` |
| Preferred microphone | `[dictation] microphones = [...]` (ordered priority list) |
| Per-app Modes, screen/clipboard context, file transcription, Meetings, history | Not available |

Place `parakeet-ultra/` (and optional `silero-vad/`) under
`~/Library/Application Support/FluidAudio/Models`, pull `ministral-3:8b` in
Ollama (`ollama pull ministral-3:8b`), and add `[dictation]` to
`~/.config/flash/flash.toml`:

```toml
[dictation]
enabled = true
microphones = ["Shure MV7", "Studio Display Microphone", "MacBook Pro Microphone"]
vocabulary = ["Flashlight", "CoreML", "tmux"]

[dictation.replacements]
"super whisper" = "Superwhisper"

[mode.all.mappings]
"alt+<space>" = ["flash", "dictate", "toggle"]
```

Check everything with `flash config check` and `flash resident doctor`, then
quit Superwhisper if you no longer need its Modes or meeting transcription.

## Using both

Keep Superwhisper for Meetings, dropped audio/video files, or custom per-app AI
Modes, and use Flash for quick local dictation and Flashlight prompting. Give
each its own hotkey — for example, `alt+<space>` for Flash's `dictate toggle`
and a separate shortcut (or modifier hold) for Superwhisper — so they never
compete for the same activation.

*Checked 2026-12-01 against [superwhisper.com](https://superwhisper.com) and its
[documentation](https://superwhisper.com/docs).*

**Related alternatives:** [Wispr Flow](wispr-flow.md) · [VoiceInk](voiceink.md) · [MacWhisper](macwhisper.md) · [whisper.cpp](whisper-cpp.md)
