# Flash and whisper.cpp

[`whisper.cpp`](https://github.com/ggml-org/whisper.cpp) (created by Georgi
Gerganov and maintained under `ggml-org`) is a dependency-free, MIT-licensed
C/C++ port of OpenAI's Whisper speech recognition model built on GGML. It runs
offline across macOS (Metal GPU and optional CoreML Neural Engine encoder via
`-DWHISPER_COREML=1`), Linux, Windows, iOS, Android, and embedded devices,
shipping `whisper-cli` (batch file transcription to text, SRT, VTT, JSON, and
CSV), `whisper-stream` (live microphone streaming), `whisper-server` (local
HTTP API), and a C library.

`whisper.cpp` is an inference engine and CLI toolkit, not a macOS dictation
app: turning it into system-wide voice input means wiring your own hotkey
daemon, audio recorder, paste script, clipboard restoration, and optional LLM
cleanup.

Flash's native [dictation](../dictation.md) ships that desktop workflow
ready-made — on CoreML `ParakeetUltraSTT` + `SileroVAD` + optional sandboxed
`polisher`/`ollama` plugins (with lazy `FlashModule`s keeping the rest of
Flash dormant if you only want dictation) — while `whisper.cpp` remains the
stronger tool for batch files, pipelines, cross-platform builds, and the full
Whisper model family.

| | whisper.cpp | Flash |
| --- | --- | --- |
| License, price | MIT, free | MIT, free |
| Platforms | macOS (Intel & Apple Silicon), Linux, Windows, mobile, embedded | macOS 13+ (macOS 14+ on Apple Silicon for native dictation) |
| Shape | C/C++ library, `whisper-cli`, `whisper-stream`, `whisper-server` | Resident macOS app with CLI (`flash dictate`) |
| Speech models | Full Whisper family (Tiny to Large-v3 Turbo, quantized GGML INT4/INT5/INT8, ~100 languages, custom fine-tunes) | Parakeet Ultra (INT8 CoreML on ANE; English, French, European languages) + Silero VAD |
| Hardware acceleration | Metal GPU, optional CoreML encoder, CPU SIMD | Native CoreML (`Encoder` on ANE, `Preprocessor`/`Decoder`/`Joint` and `Silero VAD` on P-cores) + Accelerate |
| File & batch transcription | First-class (`whisper-cli`, timestamps, SRT/VTT/JSON/CSV, `--translate`) | None (live microphone dictation only) |
| Desktop integration | DIY (hotkey daemon + recorder + `pbcopy`/paste script) | Built-in toggle hotkey, CoreAudio mic priority, status bar / overlay pill, transient clipboard paste, direct Flashlight insertion |
| AI cleanup | Pipe output to `ollama` or another CLI yourself | Built-in local Ollama (`ministral-3:8b`, loopback by default) with speculative prewarm and raw fallback |
| Configuration | CLI flags, CMake options, shell scripts | One TOML file (`flash.toml`), live reload, `flash config check`, `flash resident doctor` |

## Where whisper.cpp is stronger

- **Batch files, scripts, and subtitles.** Transcribe audio files in shell
  pipelines or CI jobs with timestamps, word timings, JSON, SRT/VTT subtitles,
  and built-in `--translate` to English. Flash only dictates live from a
  microphone.
- **Full Whisper model zoo and ~100 languages.** Pick anything from a tiny
  quantized model to `large-v3-turbo` or custom fine-tunes across ~100
  languages, including CJK and right-to-left scripts outside Parakeet Ultra's
  European set.
- **Cross-platform and Intel support.** Runs on Intel Macs, older macOS
  releases, Linux, Windows, servers, and Raspberry Pis. Flash's native
  dictation requires Apple Silicon and macOS 14+.
- **Embeddable C API and local HTTP server.** Integrate directly into other
  programs or serve transcription locally with `whisper-server`.
- **Low-level decoding knobs.** Expose beam search, temperature fallbacks,
  thread counts, and initial prompts directly as flags.

## Where Flash is stronger

- **Finished macOS dictation UX with no glue scripts.** One hotkey toggles
  recording, `Escape` cancels, CoreAudio selects your prioritized microphone
  without mutating macOS's default input, and live state swaps inline into the
  [status bar](../statusbar.md) mode pill by default (`NORMAL` → `● 0:04` →
  `✦ …`, keeping the active mode's color and exact width with zero bar shift,
  while `#{flash.dictation}` remains available for widgets or custom templates)
  or falls back to a click-through `OverlayPanel` pill.
- **Clean delivery without clobbering your clipboard.** DIY `pbcopy` + Cmd-V
  scripts overwrite your clipboard and pollute clipboard history; Flash uses
  `PasteboardSnapshot` tagged with `org.nspasteboard.TransientType` so
  clipboard history ignores it, terminals receive their own paste action, and
  your previous copy returns intact.
- **Direct insertion into Flashlight.** Dictate straight into
  [flashlight](../flashlight.md) (`!claude`, `!chatgpt`, `!cgpt`, or any
  bang/query) with no clipboard round-trip.
- **Streaming ANE latency and speculative Ollama warmup.** Silero VAD chunks
  speech every 256 ms and transcribes completed chunks on the Apple Neural
  Engine while you keep speaking (~45–50 ms per 5 s utterance), while firing a
  speculative Ollama warmup (`prewarm = true`) at recording start so cleanup
  does not stall on a cold model load.
- **NFC Unicode vocabulary and bilingual normalization built in.** Handles
  French elision spacing (`l'école`, `d'accord`), accented word boundaries,
  `[dictation.replacements]`, and zero-loss fallback to normalized raw Parakeet
  text if Ollama is stopped or times out.
- **One keyboard desktop.** Dictation shares `flash.toml` with hints, NORMAL
  mode, `!clip` clipboard history, window placement, tiling, and popups.

## Flash features you might like

- `flash dictate toggle`, `start`, `stop`, and `cancel` as CLI verbs, so shell
  scripts, Hammerspoon, or hardware macro pads can still drive dictation.
- Direct AI prompting in Flashlight: `cmd+<space>` → `!claude` (or
  `!chatgpt` / `!cgpt`) → `alt+<space>` → speak → `alt+<space>` → `Return`
  sends a dictated prompt straight into a new Claude.app or ChatGPT.app
  conversation.
- `flash audio input` ([audio devices](../audio.md)) and prioritized
  `[dictation] microphones` instead of juggling SDL device indices.
- `flash resident doctor` to check Microphone permission, CoreML bundles, and
  Ollama reachability from the terminal.
- Running `whisper-cli` directly from Flash's command line (`:!whisper-cli …`)
  or inside a terminal popup whenever you need batch file transcription.

## Moving from a whisper.cpp dictation script

| DIY whisper.cpp setup | Flash |
| --- | --- |
| `skhd` / Hammerspoon hotkey calling recorder + `whisper-cli` | `"alt+<space>" = ["flash", "dictate", "toggle"]` in `[mode.all.mappings]` |
| `sox` / `ffmpeg` / `whisper-stream -c <id>` input selection | `[dictation] microphones = [...]` (priority list by CoreAudio name) |
| `whisper-cli --prompt "..."` proper nouns | `[dictation] vocabulary = [...]` and `[dictation.replacements]` |
| Piping transcript to `curl localhost:11434/api/chat` | `[dictation] enhance = true` + `prewarm = true` (Ollama `ministral-3:8b`, loopback by default) |
| `pbcopy` + AppleScript `keystroke "v"` | Built-in `PasteboardSnapshot` transient paste, or direct Flashlight insertion |
| `whisper-cli -f file.wav -osrt` (files, subtitles, `--translate`) | Keep `whisper.cpp` |
| Non-European languages, Intel Mac, Linux | Keep `whisper.cpp` |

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
"whisper cpp" = "whisper.cpp"

[mode.all.mappings]
"alt+<space>" = ["flash", "dictate", "toggle"]
```

Verify with `flash config check` and `flash resident doctor`, then retire the
wrapper script and hotkey daemon entry.

## Using both

The two fit together cleanly under Flash's *assemble great tools* approach: let
Flash own interactive dictation across apps and Flashlight, and keep
`whisper.cpp` on your `PATH` for batch audio/video transcription, subtitle
generation, translation, and languages outside Parakeet Ultra's coverage.

*Checked 2026-12-01 against the
[whisper.cpp repository](https://github.com/ggml-org/whisper.cpp) and its
[examples](https://github.com/ggml-org/whisper.cpp/tree/master/examples).*
