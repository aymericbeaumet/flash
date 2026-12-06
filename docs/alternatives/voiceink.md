# Flash and VoiceInk

[VoiceInk](https://tryvoiceink.com) is an open-source native macOS
voice-to-text app by Prakash Joshi (`Beingpax/VoiceInk`), licensed under
GPL-3.0. You can build it from source in Xcode for free, or buy the signed,
auto-updating app for a one-time licence ($25 Solo for 1 Mac, $39 Personal for
2 Macs, $49 Extended for 3 Macs, $159 Startup for 10 Macs, with a 7-day
trial).

It requires macOS 14.4+ and pairs local speech models (`whisper.cpp`, NVIDIA
Parakeet via FluidAudio, Apple Speech, SenseVoice) and BYOK cloud APIs with
optional AI cleanup (including local Ollama), per-app Modes (formerly Power
Mode), a personal dictionary, and a transcription history database.

Flash's native [dictation](../dictation.md) runs on the exact same local core —
`ParakeetUltraSTT` (`STTProvider`) + `SileroVAD` (`VADProvider`) and local
the sandboxed `polisher` and `ollama` plugins (`ministral-3:8b`) — so a VoiceInk user who
mainly uses Parakeet and Ollama can move over without re-downloading a single
model file. And because Flash loads subsystems lazily via `FlashModule`, a
dictation-only `flash.toml` leaves hints, clipboard polling, the status bar,
and plugins completely dormant.

| | VoiceInk | Flash |
| --- | --- | --- |
| License, price | GPL-3.0 (free from source); signed app $25–$49 one-time (1–3 Macs) | MIT, free |
| Platforms | macOS 14.4+ | macOS 13+ (macOS 14+ on Apple Silicon for native dictation) |
| Permissions | Microphone, Accessibility; optional Screen Recording for screen-context Modes | Accessibility, Microphone; never Screen Recording for dictation |
| Speech engines | Local Whisper (`whisper.cpp`), Parakeet (FluidAudio), Apple Speech, SenseVoice, BYOK cloud (Groq, Deepgram, ElevenLabs, …) | Local Parakeet Ultra (INT8 CoreML on ANE) + Silero VAD |
| AI cleanup | Local Ollama or cloud LLMs; per-app custom prompts, clipboard and screen context | Local Ollama (`ministral-3:8b`, loopback by default; `allow_remote = true` opt-in); bilingual EN/FR cleanup, no screen/clipboard context |
| Modes & history | Per-app/URL Modes; searchable transcript history and saved audio archive | One global config; ephemeral transcripts (nothing saved to disk) |
| Activation | Push-to-talk (modifier hold) or toggle | Toggle (`dictate toggle` / `start` / `stop` / `cancel`; `Escape` cancels) |
| Indicator & UI | Floating mini-recorder, menu-bar icon, settings window | Inline in the status-bar mode pill (`NORMAL` → `● 0:04` → `✦ …`, zero bar shift; `#{flash.dictation}` for widgets/custom templates) or click-through overlay pill; no recorder window |
| Beyond dictation | Dedicated dictation app | Hints, NORMAL mode, flashlight, window placement, tiling, status bar, widgets, popups, plugins |
| Configuration | Settings window, JSON dictionary import/export | One TOML file (`flash.toml`), live reload, `flash config check`, `flash resident doctor` |

## Where VoiceInk is stronger

- **Model choice and ~100-language coverage.** Runs the full `whisper.cpp`
  model zoo (including custom `.bin` imports), Apple Speech, SenseVoice, and
  BYOK cloud APIs (Groq, Deepgram, ElevenLabs). Flash starts focused on
  Parakeet Ultra (English, French, and European languages).
- **Per-app Modes with screen and clipboard context.** VoiceInk's Modes
  (formerly Power Mode) switch prompts, models, or language automatically by
  focused app or URL and can pass on-screen text or clipboard context to the
  LLM. Flash uses one cleanup prompt and never captures screen content.
- **Push-to-talk modifier hold.** Hold a single modifier key to talk and
  release to paste; Flash is toggle-only for now.
- **Transcription history and audio archive.** Searchable log of past
  dictations and recordings to recover or re-paste if a target field missed
  input. Flash keeps audio and transcripts strictly ephemeral.
- **Self-contained GUI setup.** Downloads models inside the app and configures
  everything through native preferences with no TOML or CLI step.

## Where Flash is stronger

- **MIT licence and free with no build step.** No paid binary tiers and no
  Xcode compile loop to stay current.
- **One TOML file in dotfiles.** Prioritized microphones, NFC Unicode
  vocabulary, replacements, Ollama settings, and hotkeys live in `flash.toml`,
  reload live on save, and validate with `flash config check` and
  `flash resident doctor`.
- **Zero floating recorder chrome or extra resident.** By default dictation
  swaps inline into Flash's own [status bar](../statusbar.md) mode pill
  (`NORMAL` → `● 0:04` → `✦ …`), keeping the active mode's color and exact width
  with zero bar shift (`#{flash.dictation}` remains available for widgets or
  custom templates), or renders as a click-through `OverlayPanel` pill when the
  bar is hidden — inside the resident process Flash already runs.
- **Direct insertion into Flashlight.** Dictate straight into
  [flashlight](../flashlight.md) (`!claude`, `!chatgpt`, `!cgpt`, or any
  bang/query) without touching the clipboard.
- **Clean clipboard restoration and untouched macOS input.** Regular-app pastes
  borrow the clipboard via `PasteboardSnapshot` tagged with
  `org.nspasteboard.TransientType` so clipboard history stays clean and your
  copy returns intact; `[dictation] microphones` selects your preferred device
  without mutating macOS's system default input.
- **Never requests Screen Recording for dictation.** Keeps privacy boundaries
  explicit and verifiable ([privacy](../privacy.md)).
- **The rest of the keyboard desktop.** Hints, NORMAL mode, clipboard history,
  window placement, tiling, status bar, and plugins share one configuration.

## Flash features you might like

- Direct AI prompting in Flashlight: `cmd+<space>` → `!claude` (or
  `!chatgpt` / `!cgpt`) → `alt+<space>` → speak → `alt+<space>` → `Return`
  sends a dictated prompt straight into a new Claude.app or ChatGPT.app
  conversation.
- Zero-shift inline dictation inside the `[statusbar]` mode pill by default
  (`NORMAL` → `● 0:04` → `✦ …`, keeping the active mode's color and exact
  width), with `#{flash.dictation}` and `#{flash.dictation_state}` available
  for widgets or custom templates.
- Unicode-aware NFC `vocabulary` and `[dictation.replacements]` that handle
  accented French names cleanly without mid-word boundary glitches.
- Speculative Ollama GPU prewarm (`prewarm = true`) on recording start, with
  silent raw-Parakeet fallback whenever Ollama is stopped or times out.
- `flash audio input` ([audio devices](../audio.md)) to inspect exact CoreAudio
  names and UIDs, and `flash resident doctor` to check permissions, models, and
  Ollama in one pass.

## Moving from VoiceInk

If you already use VoiceInk with Parakeet Ultra, Silero VAD, and local Ollama
`ministral-3:8b`, **nothing needs to be re-downloaded**. Flash's default
`[dictation] model_dir` is `~/Library/Application Support/FluidAudio/Models` —
the exact path where VoiceInk stores `parakeet-ultra/` and `silero-vad/` — and
Flash talks to the same local Ollama server at `http://127.0.0.1:11434`.

| VoiceInk | Flash |
| --- | --- |
| FluidAudio `parakeet-ultra/` and `silero-vad/` models | Reused in place at `~/Library/Application Support/FluidAudio/Models` (zero re-download) |
| Local Ollama (`http://localhost:11434`, `ministral-3:8b`) | Reused in place via `[plugins.ollama]` (`url` and `model`) |
| `prioritizedDevices` | `[dictation] microphones = [...]` (does not mutate macOS default input) |
| `dictionary.json` (`vocabularyWords`) | `[dictation] vocabulary = [...]` |
| `dictionary.json` (`wordReplacements`) | `[dictation.replacements]` |
| Toggle hotkey (`Alt+Space`) | `"alt+<space>" = ["flash", "dictate", "toggle"]` in `[mode.all.mappings]` |
| Cancel recording (`Escape`) | `Escape`, or `flash dictate cancel` |
| Whisper models, SenseVoice, BYOK cloud APIs | Not available; Flash uses Parakeet Ultra |
| Per-app Modes, screen/clipboard context | Not available |
| Push-to-talk modifier hold | Not available yet (toggle-only) |
| Transcription history and audio archive | Not available (ephemeral by design) |

Add your `[dictation]` block and mapping to `~/.config/flash/flash.toml`
(copying your device names from `prioritizedDevices` or `flash audio input` and
your entries from VoiceInk's exported `dictionary.json`):

```toml
[dictation]
enabled = true
# Reuses VoiceInk's existing FluidAudio models and local Ollama ministral-3:8b:
# model_dir = "~/Library/Application Support/FluidAudio/Models"
microphones = ["Shure MV7", "Studio Display Microphone", "MacBook Pro Microphone"]
vocabulary = ["Flashlight", "CoreML", "tmux"]

# [plugins.ollama]
# url = "http://127.0.0.1:11434"
# model = "ministral-3:8b"

[dictation.replacements]
"voice ink" = "VoiceInk"

[mode.all.mappings]
"alt+<space>" = ["flash", "dictate", "toggle"]
```

Verify the reused models and Ollama before quitting VoiceInk:

```sh
flash config check
flash resident doctor
```

Once a test dictation (`alt+<space>` → speak → `alt+<space>`) lands cleanly,
quit and uninstall VoiceInk (keep `~/Library/Application Support/FluidAudio/Models`
on disk so Flash keeps using the downloaded `.mlmodelc` bundles).

## Using both

If you keep VoiceInk for Whisper models in non-European languages, per-app
Modes with screen context, or transcription history, both apps can share the
same `~/Library/Application Support/FluidAudio/Models` folder and local Ollama
server without duplicating weights. Give them separate hotkeys — for example,
leave VoiceInk on a push-to-talk modifier hold and bind `alt+<space>` to
`["flash", "dictate", "toggle"]` in Flash — so only one captures a given
recording.

*Checked 2026-12-01 against [tryvoiceink.com](https://tryvoiceink.com) and the
[VoiceInk repository](https://github.com/Beingpax/VoiceInk).*
