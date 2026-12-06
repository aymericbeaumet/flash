# Dictation

Flash includes free, open-source, 100%-local offline speech-to-text built for
**macOS Apple Silicon** (macOS 14+). Press one shortcut, speak, press again,
and clean text lands directly inside whatever app is focused — or straight into
a [Flashlight](flashlight.md) prompt like `!claude` or `!chatgpt` — with no
cloud upload, no account, no subscription, and no floating recorder window.

Under the hood it runs **Parakeet Ultra** on the Apple Neural Engine at roughly
100× real-time (~46 ms for 5 seconds of speech), paired with optional **Silero
VAD** silence trimming and optional local **Ollama** cleanup (`ministral-3:8b`,
restricted to `127.0.0.1` by default) to polish punctuation, filler words, and
self-corrections. All audio stays strictly in memory and is never written to
disk.

Because Flash loads every feature only when you configure it, you can run Flash
purely as a lightweight offline dictation app: enabling `[dictation]` with
`enhance = false` and a single hotkey leaves hint walks, clipboard polling, the
status bar, and plugins completely dormant (`flash resident status` confirms
what is active). When `enhance = true`, the sandboxed `polisher` and `ollama`
plugins stay dormant until you dictate and unload automatically after 60 s idle.

Following Flash's *assemble great tools* design, Flash does not install Ollama
or download 600 MB+ model weights for you. Installing Ollama and placing (or
reusing) the local CoreML model files belongs to your system and dotfiles; Flash
owns the hotkey, microphone selection, streaming pipeline, recording indicator,
and text delivery.

Native dictation requires **Apple Silicon and macOS 14 or later** (Parakeet
Ultra's INT8 per-channel CoreML weights need macOS 14+). The rest of Flash
continues to run on macOS 13+ and Intel Macs.

## Quick setup

1. **Place the CoreML models** under `~/Library/Application Support/FluidAudio/Models`
   (or set `[dictation] model_dir` to another folder):
   - Required (`parakeet-ultra/`, from `FluidInference/parakeet-ultra-coreml`):
     `Preprocessor.mlmodelc`, `Encoder.mlmodelc`, `Decoder.mlmodelc`,
     `JointDecisionv3.mlmodelc`, and `parakeet_vocab.json`. Parakeet Ultra
     handles English, French, and European languages with automatic language
     detection.
   - Optional (`silero-vad/`, from `FluidInference/silero-vad-coreml`):
     `silero-vad-unified-256ms-v6.2.1.mlmodelc`. When absent, Flash falls back
     automatically to an energy-RMS voice activity detector, though Silero VAD
     gives cleaner silence trimming and pause splits.
   - Coming from VoiceInk? If VoiceInk already downloaded Parakeet Ultra and
     Silero VAD, they live in that exact default directory and Flash reuses
     them with zero re-download ([moving from VoiceInk](alternatives/voiceink.md)).

2. **Optional: install Ollama and pull `ministral-3:8b`** for local punctuation,
   filler removal, and self-correction cleanup:

   ```sh
   ollama pull ministral-3:8b
   ```

   Set `enhance = false` if you prefer raw Parakeet output. Even with
   `enhance = true`, Flash falls back cleanly to the normalized raw Parakeet
   transcript if Ollama is stopped, unreachable, or times out.

3. **Enable `[dictation]` and bind a toggle hotkey** in
   `~/.config/flash/flash.toml`:

   ```toml
   [dictation]
   enabled = true
   microphones = ["Shure MV7", "Studio Display Microphone", "MacBook Pro Microphone"]
   vocabulary = ["Flashlight", "CoreML", "tmux"]

   [mode.all.mappings]
   "alt+<space>" = ["flash", "dictate", "toggle"]
   ```

4. **Verify your setup:**

   ```sh
   flash config check
   flash resident doctor
   ```

   `flash resident doctor` checks macOS Microphone permission, every expected
   model file under `[dictation] model_dir`, and (when `enhance = true`) whether
   the `llm.v1` service (`ollama` plugin) is reachable and its configured model
   is pulled.

## Commands and controls

Dictation is toggle-driven: press your shortcut once to start recording and
again to stop and deliver the transcript. Pressing `Escape` while recording
cancels the session immediately and drops pending audio without inserting text.

| Command | Does |
| --- | --- |
| `flash dictate toggle` | Start recording when idle; stop, finalize, and deliver text when recording |
| `flash dictate start` | Start a dictation session |
| `flash dictate stop` | Stop recording, flush the remaining tail, and deliver text |
| `flash dictate cancel` | Abort the active session and drop pending buffers |

The same verbs work from the command line (`:dictate toggle`) and from scripts.
`flash key system --key=dictation` (bound to HYPER `5` by default) remains
separate and triggers macOS's built-in Apple Dictation.

## How the pipeline works

1. **Prioritized microphone capture.** Flash opens the first connected CoreAudio
   input matching `[dictation] microphones` (falling back to macOS's default
   input when none matches) **without mutating macOS's system default input
   device**. Run `flash audio input` ([audio devices](audio.md)) to list the
   exact device names and UIDs on your Mac.
2. **Streaming VAD and background ANE transcription.** Audio streams at 16 kHz
   mono PCM through Silero VAD (`256 ms` frames on CPU). Leading silence is
   trimmed (keeping a 256 ms onset pre-roll) and pure-silence recordings finish
   silently. The chunker seals segments on natural pauses (`>= 400 ms` silence
   after `>= 4 s` of speech) and soft-splits continuous speech at `13.5 s` with
   `1.0 s` overlap inside Parakeet's `15.0 s` window. Parakeet Ultra runs each
   sealed chunk in the background while you keep speaking — `Encoder.mlmodelc`
   on the Apple Neural Engine, `Preprocessor`, `Decoder`, and `JointDecisionv3`
   on performance cores — so stopping only flushes the short remaining tail.
3. **Overlap stitching and Unicode normalization.** Overlapping chunk seams are
   deduplicated, French elision apostrophes (`l'école`, `d'accord`) and
   punctuation spacing are normalized in Unicode NFC, and
   `[dictation.replacements]` followed by `vocabulary` casing run on NFC Unicode
   word boundaries so accented letters (`é`, `è`, `ê`, `à`, `ç`, `œ`) never
   split a word.
4. **Optional local Ollama cleanup.** When `enhance = true` and `prewarm = true`,
   starting a recording sends a speculative GPU warmup (`keep_alive = "30m"`,
   `num_ctx = 2048`) so `ministral-3:8b` is already resident when you stop
   speaking. On stop, the normalized text is wrapped in `<transcript>…</transcript>`
   tags and cleaned for English, French, and mixed EN/FR code-switching:
   fillers (`um`, `uh`, `euh`, `ben`), stutters, false starts, and explicit
   self-corrections are removed, punctuation and `vocabulary` spellings are
   fixed, and the spoken language is preserved without translation. Dictated
   questions or instructions stay literal text and are never answered. Any
   network error, timeout, empty reply, or runaway-length output falls back
   silently to the normalized raw Parakeet transcript so dictation is never
   lost.

## Text delivery and Flashlight

Flash delivers finished transcripts in one of two ways depending on what has
focus when you stop speaking:

- **Into any app:** Flash takes a `PasteboardSnapshot` of your clipboard, writes
  the transcript tagged with `org.nspasteboard.TransientType` (so Flash's
  [clipboard history](clipboard.md) and other clipboard managers ignore it),
  dispatches the focused app's own paste action (so terminals receive paste
  rather than typed keys), and restores your previous clipboard contents
  afterward.
- **Directly into Flashlight:** When [flashlight](flashlight.md) is open, Flash
  inserts the transcript straight into its command line with no clipboard
  round-trip. That lets you speak a prompt straight into a new AI conversation:
  press `cmd+<space>` → type `!claude` (or `!chatgpt` / `!cgpt`) → press
  `alt+<space>` → speak → press `alt+<space>` → press `Return` to send the
  dictated prompt directly into a new Claude.app or ChatGPT.app conversation
  (`Shift-Return` to draft, `Option-Return` for web). The same works with any
  Flashlight scope, query, or `!bang` (such as `!w` or `@notes`).

## Recording indicator

Dictation adds no floating recorder window, Dock tile, or extra menu-bar icon:

- **Inline in the mode pill (default):** When Flash's [status bar](statusbar.md)
  is enabled and renders `#{flash.mode}` without a separate `#{flash.dictation}`
  token, speaking swaps the mode label in place while keeping the active mode,
  its exact pill color, and the exact base-mode pill width — zero horizontal
  shift of the rest of the bar:
  - **Recording:** a live 7-bar perceptual voice equalizer (`▁▂▄█▆▃▁`) driven at
    20 Hz by 7 Mel-spaced `vDSP.DCT` speech bands (`110 Hz`–`6.4 kHz`),
    adaptive room-noise floor tracking, soft AGC, soft-knee gating, Stevens
    loudness compression, fast-attack / smooth-release VU ballistics, per-bar
    luminance intensity, and a calm center listening breath during silence.
  - **Processing:** a centered animated Braille orbital spinner (`⠋`…`⠏` while
    transcribing → `⣾`…`⣷` while enhancing) with a subtle luminance pulse at
    12.5 Hz.
- **Explicit status-format tokens:** `#{flash.dictation}` (`● 0:04 ▁▂▄█▆▃▁`
  while recording, `⠋ Transcribing` / `⣾ Enhancing` while processing) and
  `#{flash.dictation_state}` (`recording`, `transcribing`, `enhancing`, or
  empty) remain available for [desktop widgets](widgets.md) or custom
  `[statusbar] template` layouts; referencing `#{flash.dictation}` in the bar
  template leaves the mode pill untouched so nothing is duplicated:

  ```toml
  [statusbar]
  enabled = true
  template = "#[align=left]#[pill]#{flash.mode}#[nopill] #{?flash.dictation_state,#[pill]#{flash.dictation}#[nopill] ,}#{flash.focused_app_name}#[align=right]%H:%M"
  ```

- **When the bar is hidden:** Flash draws a compact, click-through
  `OverlayPanel` pill while recording or finishing and removes it as soon as
  the text is delivered. The native macOS menu-bar icon also switches to a
  `waveform` template symbol while dictation is active.
- **Audio cues:** Short start and stop sounds play by default; set
  `sounds = false` to mute them.

## Configuration reference

```toml
[dictation]
enabled = true
microphones = ["Shure MV7", "Studio Display Microphone", "MacBook Pro Microphone"]
vocabulary = ["Flashlight", "CoreML", "tmux"]
# Optional defaults:
# model_dir = "~/Library/Application Support/FluidAudio/Models"
# enhance = true
# prewarm = true
# sounds = true

# [dictation.replacements]
# "flash light" = "Flashlight"

# Optional Ollama settings (when the `ollama` and `polisher` plugins are enabled):
# [plugins.ollama]
# url = "http://127.0.0.1:11434"
# model = "ministral-3:8b"
# allow_remote = false
# keep_alive = "30m"
# context_window = 2048
# timeout_ms = 5000
```

| Key | Default | Meaning |
| --- | --- | --- |
| `enabled` | `false` | Turns native dictation on; stays off and loads no models until enabled |
| `microphones` | `[]` | Ordered list of preferred CoreAudio input names; falls back to macOS's default input without changing it |
| `vocabulary` | `[]` | Exact spellings enforced on NFC word boundaries and passed to the `polisher` cleanup prompt |
| `model_dir` | `~/Library/Application Support/FluidAudio/Models` | Root directory containing `parakeet-ultra/` and optional `silero-vad/` CoreML bundles |
| `enhance` | `true` | Run optional post-processing via `dictation.postprocess.v1` (`polisher` -> `llm.v1` / `ollama`) after Parakeet transcription and normalization |
| `prewarm` | `true` | Send a speculative `llm.v1` GPU warmup when recording starts |
| `sounds` | `true` | Play start/stop feedback sounds |
| `[dictation.replacements]` | `{}` | Case-insensitive whole-word replacements applied longest-key-first in Unicode NFC before vocabulary and cleanup |

Ollama connection and model settings live under `[plugins.ollama]` (`url`,
`model`, `allow_remote`, `keep_alive`, `context_window`, `timeout_ms`), and
sampling/timeout defaults for cleanup live under `[plugins.polisher]`
(`temperature`, `top_p`, `context_window`, `timeout_ms`).

## Privacy

- **Microphone only.** Native dictation requests macOS Microphone permission
  (in addition to Accessibility for pasting). It never requests Screen
  Recording and never reads screen content or surrounding app text for LLM
  context ([privacy](privacy.md)).
- **Ephemeral in memory.** Captured audio stays in RAM for the duration of the
  session and is discarded on stop or cancel. Flash writes no audio recordings
  and keeps no dictation history database on disk.
- **Local by default.** Parakeet Ultra and Silero VAD run offline on Apple
  Silicon CoreML. Both `polisher` (zero capabilities) and `ollama`
  (`network_fetch` + `fetch_loopback`) run inside Seatbelt sandboxes; Ollama
  requests are restricted to loopback unless you explicitly set
  `[plugins.ollama] allow_remote = true`.

## Scope and limits

Flash's dictation is intentionally focused on fast, local, keyboard-first speech
input:

- **One local stack:** Parakeet Ultra (English, French, and European languages)
  plus local Ollama (`ministral-3:8b`). There is no Whisper model zoo for ~100
  languages and no cloud transcription API keys (Groq, OpenAI, Deepgram,
  AssemblyAI).
- **Live microphone only:** No audio/video file transcription, YouTube import,
  watch folders, subtitle exports, or speaker diarization.
- **No history or per-app AI modes:** No saved transcript archive, no per-app
  custom prompt modes, no voice editing commands, and no screen or clipboard
  context injection.
- **Toggle-only:** Triggered by `dictate toggle` / `start` / `stop` / `cancel`
  (`Escape` cancels); there is no push-to-talk single-modifier hold yet.
- **Hardware floor:** Apple Silicon and macOS 14+ for INT8 Parakeet CoreML.

If you need those features, compare Flash with dedicated tools:
[VoiceInk](alternatives/voiceink.md),
[Superwhisper](alternatives/superwhisper.md),
[MacWhisper](alternatives/macwhisper.md),
[Wispr Flow](alternatives/wispr-flow.md), and
[whisper.cpp](alternatives/whisper-cpp.md).
