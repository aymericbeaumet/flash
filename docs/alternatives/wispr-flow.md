# Flash and Wispr Flow

> **Quick verdict:** Looking for a free, offline, private Wispr Flow alternative for Apple Silicon Macs? Choose **Flash** for unlimited 100%-local speech-to-text on the Apple Neural Engine (~100× real-time, optional local Ollama cleanup, audio strictly in RAM, MIT-licensed, no $15/month subscription or account). Keep **Wispr Flow** if you want cloud rewriting with per-app tone, Command Mode spoken edits, meeting notes, or Intel/Windows/mobile sync.

[Wispr Flow](https://wisprflow.ai) is a cloud-first AI dictation app for macOS
(macOS 12+, Apple Silicon and Intel), Windows, iOS, and Android. It streams
speech and surrounding app context to Wispr's servers for real-time
transcription and rewriting — stripping fillers, resolving mid-sentence
self-corrections, adjusting tone to match the app you are in, running spoken
editing commands on highlighted text ("Command Mode"), expanding voice
snippets, and taking meeting notes.

It is closed source, free up to roughly 2,000 words per week on desktop, and
$15/month ($12/month billed annually) for Pro unlimited dictation, with team
and enterprise tiers (SOC 2 Type II, HIPAA options).

The trade-off with Flash's native [dictation](../dictation.md)
(`ParakeetUltraSTT` + `SileroVAD` + sandboxed `polisher`/`ollama` plugins) is clear: Wispr
Flow trades local privacy and a monthly subscription for cloud polish, Command
Mode, Intel/mobile reach, and push-to-talk; Flash runs 100% locally on Apple
Silicon under the MIT licence with no account, no word limit, and a self-serve
dictation-only mode (lazy `FlashModule`s leave every other Flash surface
dormant).

| | Wispr Flow | Flash |
| --- | --- | --- |
| License, price | Closed; Free (~2,000 words/week), Pro $15/mo ($12/mo annual), Enterprise tiers | MIT, free (unlimited) |
| Platforms | macOS 12+ (Apple Silicon & Intel), Windows, iOS, Android | macOS 13+ (macOS 14+ on Apple Silicon for native dictation) |
| Processing & network | Cloud-only (requires internet; uploads audio and app context) | 100% local on Apple Silicon (Parakeet Ultra ANE + local Ollama loopback; works offline) |
| Privacy & retention | Cloud processing; temporary retention unless opted out; enterprise zero-training tiers | Audio stays in RAM and is discarded on stop/cancel; loopback-only LLM unless `allow_remote = true`; no account or analytics |
| AI cleanup & editing | Filler/backtrack cleanup, per-app tone, Command Mode on selected text, voice snippets | Local Ollama (`ministral-3:8b`) filler/self-correction/punctuation cleanup; no voice editing commands or per-app tone modes |
| Languages | Broad multilingual cloud support | Parakeet Ultra (English, French, and European languages with auto-detection) |
| History & meetings | In-app dictation log and integrated meeting notetaker | Ephemeral (nothing saved to disk); no meeting recorder |
| Activation | Push-to-talk (hold `Fn`) or hands-free toggle (`Fn+Space`) | Toggle (`dictate toggle` / `start` / `stop` / `cancel`; `Escape` cancels) |
| Indicator & UI | Floating pill, menu-bar app, settings window | Inline in the status-bar mode pill (`NORMAL` → `● 0:04` → `✦ …`, zero bar shift; `#{flash.dictation}` for widgets/custom templates) or click-through overlay pill |
| Configuration | GUI settings, cloud-synced dictionary and snippets | One TOML file (`flash.toml`), live reload, `flash config check`, `flash resident doctor` |

## Where Wispr Flow is stronger

- **Cloud AI editing and per-app tone.** Adapts phrasing automatically between
  Slack, email, and an editor, and Command Mode lets you highlight existing
  text and speak edits ("make this concise", "turn into bullet points"). Flash
  only transcribes and cleans new speech.
- **Works on Intel Macs, older macOS, and mobile.** Runs back to macOS 12 on
  Intel and Apple Silicon, plus Windows, iOS, and Android, syncing dictionary
  and snippets across devices. Flash's native dictation requires macOS 14+ on
  Apple Silicon.
- **Push-to-talk and hands-free together.** Hold `Fn` for a quick line or
  toggle hands-free with `Fn+Space`; Flash is toggle-only for now.
- **Auto-learning dictionary, voice snippets, and meeting notes.** Learns
  spelling corrections automatically, expands spoken cues into saved snippets,
  keeps a log of recent dictations, and records meetings. Flash relies on
  explicit TOML `vocabulary` and `[dictation.replacements]`, saves no history,
  and records no meetings.
- **Broad language coverage and zero local setup.** Sign in and dictate in
  dozens of languages without placing model files or running Ollama.

## Where Flash is stronger

- **Completely local and offline.** Audio never leaves your Mac, nothing is
  uploaded to third-party servers, and dictation works offline on flights or
  inside locked-down networks. Ollama enhancement stays on loopback
  (`127.0.0.1:11434`) unless you explicitly opt in with `allow_remote = true`
  ([privacy](../privacy.md)).
- **Unlimited, free, and open source.** No 2,000-word weekly cap, no $144/year
  subscription, and no account.
- **No app-context or screen reads.** Flash never reads surrounding document
  text or screenshots to send to an LLM.
- **Dotfiles and CLI control.** Prioritized microphones, NFC Unicode
  vocabulary, replacements, and mappings live in `flash.toml` and respond to
  `flash dictate` commands.
- **Direct Flashlight prompting and clean clipboard.** Dictate directly into
  [flashlight](../flashlight.md) (`!claude`, `!chatgpt`, `!cgpt`, or any
  bang/query) with no clipboard round-trip; regular app pastes borrow the
  clipboard via `PasteboardSnapshot` (`org.nspasteboard.TransientType`) so
  clipboard history stays clean and your previous copy returns untouched.
- **Zero extra floating chrome.** By default dictation swaps inline into
  Flash's [status bar](../statusbar.md) mode pill (`NORMAL` → `● 0:04` →
  `✦ …`), keeping the active mode's color and exact width with zero bar shift
  (`#{flash.dictation}` remains available for widgets or custom templates), or
  falls back to a click-through `OverlayPanel` pill when the bar is hidden —
  inside the single resident Flash already runs.

## Flash features you might like

- Local bilingual EN/FR cleanup via Ollama `ministral-3:8b` — removing fillers,
  stutters, and explicit self-corrections while preserving code-switching —
  with speculative GPU prewarm on recording start and silent raw-Parakeet
  fallback if Ollama is stopped.
- Direct AI prompting in Flashlight: `cmd+<space>` → `!claude` (or
  `!chatgpt` / `!cgpt`) → `alt+<space>` → speak → `alt+<space>` → `Return`
  sends a dictated prompt straight into a new Claude.app or ChatGPT.app
  conversation.
- Bundled `snippets` plugin (`@snippets` in Flashlight) for saved text
  expansions alongside `[dictation.replacements]` for recurring spoken
  corrections.
- Prioritized `[dictation] microphones` that pick your desk mic or headset
  without changing macOS's system default input device.
- Hints, NORMAL mode, `!clip` clipboard history, window placement, tiling, and
  popups in the same config.

## Moving from Wispr Flow

| Wispr Flow | Flash |
| --- | --- |
| Hands-free toggle (`Fn+Space`) | `"alt+<space>" = ["flash", "dictate", "toggle"]` in `[mode.all.mappings]` |
| Push-to-talk (`Fn` hold) | Not available yet (use toggle; `Escape` cancels) |
| Filler and self-correction cleanup | `[dictation] enhance = true` with local Ollama (`ministral-3:8b`) |
| Personal dictionary | `[dictation] vocabulary = [...]` |
| Recurring misrecognitions | `[dictation.replacements]` |
| Voice snippets | `[dictation.replacements]` for short phrases, or `@snippets` in Flashlight |
| Command Mode, per-app tone, meeting notes, cross-device sync, cloud languages | Not available |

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
"whisper flow" = "Wispr Flow"

[mode.all.mappings]
"alt+<space>" = ["flash", "dictate", "toggle"]
```

Run `flash config check` and `flash resident doctor` to verify Microphone
permission, model files, and Ollama, then quit Wispr Flow once you have moved.

## Using both

Keep Wispr Flow if you rely on Command Mode or non-European languages, and use
Flash for offline or privacy-sensitive dictation (client notes, internal code,
travel). Leave Wispr Flow on its `Fn` trigger and bind `alt+<space>` to
`["flash", "dictate", "toggle"]` in Flash so the two never collide.

*Checked 2026-12-01 against [wisprflow.ai](https://wisprflow.ai) and its
[pricing](https://wisprflow.ai/pricing) and
[privacy](https://wisprflow.ai/privacy) pages.*

**Related alternatives:** [Superwhisper](superwhisper.md) · [VoiceInk](voiceink.md) · [MacWhisper](macwhisper.md) · [whisper.cpp](whisper-cpp.md)
