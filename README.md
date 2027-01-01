# EdgeAI Flow Translate

![Platform](https://img.shields.io/badge/platform-macOS%2015%2B-blue?logo=apple)
![Swift](https://img.shields.io/badge/Swift-6-orange?logo=swift)
![On-device](https://img.shields.io/badge/ASR-Nemotron%203.5%20streaming-5E5CE6)
[![Download](https://img.shields.io/badge/⬇%20Download-FlowTranslate.dmg-0A84FF?logo=apple&logoColor=white)](../../releases/latest/download/FlowTranslate.dmg)
[![Buy Me A Coffee](https://img.shields.io/badge/Buy%20Me%20A%20Coffee-Donate-orange.svg?logo=buymeacoffee&logoColor=white)](https://www.buymeacoffee.com/huang422)


**Local, real-time bilingual captions, transcripts & meeting summaries for macOS (Apple Silicon).**

> **⬇️ [Download the latest FlowTranslate.dmg](../../releases/latest/download/FlowTranslate.dmg)** — macOS on Apple Silicon. Open the DMG and drag **Flow Translate** to **Applications**. If macOS refuses to open it, see [Opening it the first time](#opening-it-the-first-time).

Flow Translate turns the audio of online meetings (Zoom / Teams / Google Meet) and
English videos into a floating live caption overlay for recognized speech, with
an optional live translation below it, while building a full
bilingual transcript and an end-of-meeting summary. **Everything runs on-device**;
the network is used only to download models and Apple's language packs.

- **Speech recognition** — NVIDIA **Nemotron‑3.5 Streaming ASR Multilingual (0.6B)** through [FluidAudio](https://github.com/FluidInference/FluidAudio). The default 560 ms tier runs on the Apple Neural Engine; captions start on the CPU while that version is still being prepared. 32 locales, or **Auto** for mixed-language audio.
- **Live translation** — default English → Traditional Chinese, while the sentence is still being spoken. With the **Apple** engine on macOS 26.4+, a fast model follows the speech and an accurate one replaces each finished sentence once, about a second later. Pairs Apple does not offer go to **Qwen** (MLX Qwen3-4B-Instruct-2507), which translates finished sentences only, with the previous ones as context. You can also pick Qwen yourself.
- **Speaker names** (on by default) — Core ML `pyannote/speaker-diarization-3.1` + WeSpeaker, separately for microphone and system audio. Each sentence gets the name of its main voice, in the captions, transcript, summary and exports.
- **Floating, click-through overlay** — original speech appears as it is recognized, and a new caption starts at the end of a sentence, not after a fixed time. Three captions stay on screen by default. Lines you have already read keep their words and their line breaks, and the lower edge stays put. **⌃⌥P** freezes the captions for reading and lets you scroll long ones.
- **System audio *and* microphone**, captured separately and tagged per source, with simultaneous recognition by default. Optional playback suppression is available for speakers; leave it off with headphones.
- **Adjustable input gain / auto-gain** — lift a quiet speaker *before* recognition so they clear the voice-activity gate, with a soft limiter so boosted peaks never clip.
- **Meeting history** — every meeting is saved on this Mac as it happens and stays there until you delete it. Open, export, summarize or delete it later. Exports: Markdown / TXT / SRT / VTT / JSON.
- **Optional AI transcript correction** (off by default) — a second, non-real-time quality track. Repairs land in the transcript, summary and exports; the overlay is never rewritten and captions never wait.
- **Post-meeting summary** — on-demand MLX **Qwen3-4B-Instruct-2507 (4-bit)**: overview, key points, decisions, action items, Q&A and glossary, in separate English and Traditional Chinese versions (pure-Swift extractive fallback offline).
- **Two dictation recognizers** — on macOS 26 the built-in `DictationTranscriber` is the default (punctuation arrives already applied, assets managed by the system); anywhere else, and whenever you pick it, the bundled Nemotron model. Captions always use Nemotron, because speaker diarization runs inside that pipeline and the built-in recognizer has no equivalent. Both feed the identical Qwen tidy pass. Both work offline once their files are installed.
- **Dictate anywhere with ⌃⌥Space** — speak into any app and the text lands at the cursor. **Tidy** (default) is your own sentences with mis-hearings, typos and punctuation fixed and self-corrections merged — *"訂在週二兩點，啊不對，改成週三十點"* arrives as Wednesday only; **Raw** is verbatim; **Prompt** is the full compiled agent brief. One model pass over the whole passage, guarded by a gate that refuses anything you did not say and limits what may be deleted.
- **Prompt Composer** (separate tab) — describe a coding task by voice or typing, in Chinese or English, and get a prompt written for a coding agent in **Claude's XML form or Codex's Markdown form**. A question stays a question and can sit beside a task; several requests in one breath become a numbered list; nine deterministic compression techniques and a sourced 52-rule symbol library shorten the rest. Install it as a `SKILL.md`, a slash command, or rules synced to `.claude/rules/` or `AGENTS.md`. See [Prompt Composer](#prompt-composer).
- **Private by design** — audio and text never leave your Mac.

> Target hardware: **Apple M1 Pro / 16 GB**, macOS 15+. The default setup loads no
> large language model during a meeting: Apple's Translation framework writes the
> second caption, and the ~2.3 GB Qwen model stays on disk until you ask for a
> summary, tidy a dictation or compile a prompt. Four things bring it into memory for the meeting: the **Qwen**
> translation engine, **Auto** first-caption detection, a language that Apple cannot
> translate, and **AI transcript correction**.

---

## Table of contents

- [EdgeAI Flow Translate](#edgeai-flow-translate)
  - [Table of contents](#table-of-contents)
  - [Quick start (end users)](#quick-start-end-users)
    - [Opening it the first time](#opening-it-the-first-time)
  - [Build from source (developers)](#build-from-source-developers)
    - [Run the app on your Mac](#run-the-app-on-your-mac)
    - [Shared model cache](#shared-model-cache)
    - [Isolated layout checks](#isolated-layout-checks)
    - [The core package](#the-core-package)
  - [System design](#system-design)
    - [High-level architecture](#high-level-architecture)
    - [Real-time data flow](#real-time-data-flow)
    - [Start-up](#start-up)
    - [Where captions break](#where-captions-break)
    - [Translation at two speeds](#translation-at-two-speeds)
    - [Speaker names](#speaker-names)
    - [Meeting history](#meeting-history)
    - [AI transcript correction](#ai-transcript-correction)
    - [Module map](#module-map)
    - [Model runtimes — why ASR uses Core ML and Qwen uses MLX](#model-runtimes--why-asr-uses-core-ml-and-qwen-uses-mlx)
  - [Prompt Composer](#prompt-composer)
    - [The pipeline](#the-pipeline)
    - [⌃⌥Space — dictate anywhere](#space--dictate-anywhere)
    - [Output format — pick your agent](#output-format--pick-your-agent)
    - [What the numbers mean](#what-the-numbers-mean)
    - [Compression — nine techniques](#compression--nine-techniques)
    - [The rulebook — a Prompt RFC](#the-rulebook--a-prompt-rfc)
    - [Where the rules go — Claude *and* Codex](#where-the-rules-go--claude-and-codex)
    - [Prompt linting](#prompt-linting)
    - [Sharing models with captions](#sharing-models-with-captions)
  - [Settings](#settings)
  - [Performance](#performance)
  - [Limits](#limits)
  - [Project layout](#project-layout)
  - [Deployment / release](#deployment--release)
    - [Ship a change — step-by-step commands](#ship-a-change--step-by-step-commands)
  - [Troubleshooting](#troubleshooting)
  - [Privacy](#privacy)
  - [Contributing](#contributing)
  - [License](#license)
  - [Contact](#contact)

---

## Quick start (end users)

1. Download `FlowTranslate.dmg` from the [Releases](../../releases) page.
2. Open the DMG and drag **Flow Translate** into **Applications**.
3. Launch it, and allow it in System Settings if macOS blocks it ([how](#opening-it-the-first-time)).
4. On first launch the app offers to **download the models it is missing**. With the default settings that is about 3 GB: speech recognition (~650 MB), voice detection (~1 MB), speaker names (~14 MB) and Qwen for summaries and prompts (~2.3 GB). After that it works offline. After an interrupted Qwen download only the missing files are fetched; an incomplete speech model is fetched again. If you choose **Later**, Start downloads what is missing, including Qwen in the background.
5. Turn on an audio source: **System** for meetings and videos, **Mic** for your own voice, or both. macOS asks for the permission the first time:
   - **Microphone** — to caption your own voice.
   - **Screen Recording** — required by macOS to capture *system* audio. Relaunch the app after allowing it.
   - **Accessibility** — only for ⌃⌥Space dictation, so that the result can be typed at your cursor. Without it a dictation lands on the clipboard instead.
6. Press **Start**. The sources open now, not before, and you can talk at once: what is said while the model loads is kept and captioned a moment later. Press **⌃⌥C** for the floating captions.
7. Press **Stop**. The microphone and the system capture close, the last sentence is translated, and the meeting is in **History**. If the speech model is still loading, Stop waits for it and then transcribes what was said; **Discard** beside it ends at once without those words. **Summary** and **Export** work on the meeting that is open.

The app remembers your sources and opens them again at the next Start.

**The app never opens System Settings by itself.** When a permission is missing, it
says so and puts an **開啟設定 Open Settings** button beside the message. All
permissions are listed at the end of both Settings pages. To remove everything
later, use **Settings → Maintenance → Uninstall**: it moves the app to the Trash and
deletes its Qwen model, its settings, its privacy entries **and all stored meetings**.

### Opening it the first time

Releases without an Apple developer certificate are marked *unsigned build* in
their notes. macOS then refuses the first launch:

1. Open **Flow Translate** once and close the warning.
2. Go to **System Settings → Privacy & Security** (系統設定 → 隱私權與安全性) and scroll down.
3. Press **Open Anyway** (強制打開), then confirm.

This is needed once for each version you download. Because each unsigned version is
a new app for macOS, it can also ask for the permissions again after an update. If
a permission looks on but does not work, use **Settings → Maintenance → Reset
permissions**, relaunch and allow it again.

No terminal required.

---

## Build from source (developers)

**Requirements:** macOS 15+ on Apple Silicon, **Xcode 26+** (26.4+ for translation at two speeds), its Metal Toolchain, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
git clone <this-repo> Flow-Translate
cd Flow-Translate
make install            # verified Release into /Applications/FlowTranslate.app
```

For an explicit Xcode debugging session, use `make bootstrap` to open the generated project.

The Xcode project is **generated** from [`project.yml`](project.yml) — it is not
checked in. Re-run `make project` after adding files; it also restores the reviewed dependency lock.

### Run the app on your Mac

> **You need the full Xcode**, not just the Command Line Tools — the app target
> (FluidAudio, MLX, ScreenCaptureKit, the Translation framework) can only be built
> by `xcodebuild`. Check with `xcode-select -p`: if it prints
> `/Library/Developer/CommandLineTools`, install Xcode from the App Store, then:
>
> ```bash
> sudo xcode-select -s /Applications/Xcode.app
> ```

**One command after editing in VS Code:**

```bash
make install    # test → build Release → verify → update /Applications/FlowTranslate.app → launch
make run        # compatibility alias for the same installation; no separate Debug app
```

Both commands regenerate the project, so new or renamed Swift files are included.
The dependency graph is fixed in `Dependencies/Package.resolved`.
They reuse `build/release`, validate the staged app before replacing an installation,
and preserve models, transcripts and preferences. A failed build leaves the installed
app intact. An active app is asked to finish and quit; it is never force-killed.
The generated build-product app is removed after a verified launch so Spotlight
keeps only the installed app; object files and dependency caches remain reusable.
Privacy grants may need to be renewed after an ad-hoc rebuild: use the in-app
**Settings → Maintenance → Reset permissions** only if needed.

Install Apple's Metal compiler once if Xcode reports it missing:

```bash
xcodebuild -downloadComponent MetalToolchain
```

The app requires a macOS 26+ SDK to compile its availability-guarded Speech APIs.
Choosing Apple's fast and accurate translation models by name needs the 26.4 SDK;
an older one builds an app that uses the one model macOS picks, and
`Scripts/build-release.sh` warns about it. Either app still supports
**macOS 15+**. Conda/Python is not required to
build or run the app. `make bootstrap` / Xcode remain available for debugging.

`make dmg` packages the same Release build when a distributable installer is needed.
Local `make install` does not create a Git tag or a GitHub Release.

The main window starts at 1120 × 820 pt, constrained to the available display.
Its minimum is 640 × 520 pt. Short windows scroll rather than clipping content;
below 940 pt the Prompt Composer inspector moves below the editor. Floating
caption presentation is independent of these main-window layout rules.

### Shared model cache

Rebuilding or replacing the app does not download another model set:

- ASR / VAD / diarization: `~/Library/Application Support/FluidAudio/Models/`.
- Qwen: `~/Library/Application Support/FlowTranslate/models/`.
- Latin and Multilingual ASR each have distinct 560 / 1120 / 2240 ms builds.
  Keeping all six preserves every language/tier switch (~3.6 GiB total ASR).
  These are functional variants, not duplicate app installations.
- Core ML keeps compiled copies in `~/Library/Caches/dev.flowtranslate.app`: about
  1.2 GB for each speech model that ran on the CPU. macOS may clear them, and the
  next start then takes a few seconds longer.
- Qwen is one shared copy (~2.1 GiB on disk) for translation, summaries and prompts.
  Apple's translation/dictation assets remain managed by macOS.

`make clean` removes this checkout's build artifacts, never model caches or conda.

### Isolated layout checks

After building Release, `bash Scripts/prepare-ui-fixture.sh first-launch 640 520`
prints a temporary app path. Open that app for a clean first-launch layout with
separate preferences/transcripts and no model downloads or permission requests.
Other scenarios are `summary`, `prompt-result`, `model-prompt` and `caption-replay`. Quit and remove
the temporary fixture after checking it. It is never the installed application.

### The core package

Business logic lives in a dependency-free Swift package, **`FlowTranslateCore`**
(system frameworks only — no FluidAudio, MLX or AppKit). You can build and test it
without opening Xcode:

```bash
make build              # swift build (FlowTranslateCore)
make test               # runs the unit tests (works under CLT or full Xcode)
```

> `make test` wraps `swift test` and, when only the Command Line Tools are
> installed, wires up the `swift-testing` framework search paths automatically.

---

## System design

### High-level architecture

Four layers, loosely coupled through Swift protocols (see `Contracts/Protocols.swift`).
The diagram below reflects the **current implementation**:

```text
┌──────────────────────────────────────────────────────────────────────────┐
│  LAYER 1 . AUDIO CAPTURE & ROUTING                                       │
├──────────────────────────────────────────────────────────────────────────┤
│    MicCapture (AVAudioEngine) ------+                                    │
│                                     +--> AudioConverter --> AudioRouter  │
│    SystemAudioTap (ScreenCaptureKit)-+   16kHz mono F32    source-tagged │
└──────────────────────────────────────────────────────────────────────────┘
                                      |
                                      v  AudioChunk { samples, source, timestamp }
┌──────────────────────────────────────────────────────────────────────────┐
│  LAYER 2 . REAL-TIME ASR      (Core ML: CPU at first, then Neural Engine)│
├──────────────────────────────────────────────────────────────────────────┤
│    NemotronStreamingService  --  FluidAudio, one pipeline per source     │
│    AudioBacklog (30 s) --> decoder --> SentenceStream (caption breaks)   │
│    Silero VAD --> a real pause: the decoder forgets what it heard        │
│    pyannote + WeSpeaker --> the name of a finished sentence              │
│    live text -----------------------------------> overlay line 1 (now)   │
└──────────────────────────────────────────────────────────────────────────┘
                                      |
                                      v  live text and finished sentences
┌──────────────────────────────────────────────────────────────────────────┐
│  LAYER 3 . LANGUAGE   (never holds up the original text)                 │
├──────────────────────────────────────────────────────────────────────────┤
│    BasicTextCleaner --> Apple Translation: fast live, accurate at the end│
│                     --> or MLX Qwen: finished sentences, with context    │
└──────────────────────────────────────────────────────────────────────────┘
                                      |
                                      v  EN (line 1) + ZH (line 2)
┌──────────────────────────────────────────────────────────────────────────┐
│  LAYER 4 . PRESENTATION & RECORDS                                        │
├──────────────────────────────────────────────────────────────────────────┤
│    OverlayController (NSPanel, click-through, always-on-top)             │
│    FileTranscriptStore (one JSON per meeting)  -->  TranscriptExporter   │
│    Summary: MLX Qwen3-4B-Instruct-2507 (on-demand GPU, then freed)       │
│        fallback --> ExtractiveSummarizer (pure Swift, offline)           │
└──────────────────────────────────────────────────────────────────────────┘

   The Prompt Composer is a SECOND CONSUMER of the same speech service and Qwen
   host. It never runs at the same time as a meeting — mutual exclusion, not a
   priority queue.

┌──────────────────────────────────────────────────────────────────────────┐
│  PROMPT COMPOSER   (same speech service + Qwen host, never concurrently) │
├──────────────────────────────────────────────────────────────────────────┤
│  ⌃⌥Space / tab -> DictationSession (built-in or Nemotron) -> transcript  │
│         |                                                                │
│         v  SpokenNoiseCleaner (deterministic: um / 嗯 / stutters)        │
│  TranscriptTidier                                                        │
│    PassageChunker  -> one pass per chunk, NOT one call per sentence      │
│    PromptTextRepairer.repairPassage (Qwen, whole passage)                │
│    PassageRepairGate  -- nothing invented; deletion is limited           │
│         |                     `-- rejected? fall back to per-sentence    │
│         +-----------------------------> TIDIED --> CursorTextInserter    │
│         v  (compiled prompt only)                                        │
│  QwenPromptCompiler --> PromptIR {question, goal, steps, constraints…}   │
│    PromptOptimizer (lint + auto-fix + ground <files> in the request)     │
│    SymbolCompressor (52-rule library) + LexicalCompressor (9 techniques) │
│    PromptRenderer --> clipboard prompt | SKILL.md | slash command | rules│
└──────────────────────────────────────────────────────────────────────────┘
```

The same graph rendered by Mermaid (GitHub view):

```mermaid
flowchart TB
    subgraph Capture["1 · Audio Capture & Routing"]
        MIC["MicCapture<br/>(AVAudioEngine)"]
        SYS["SystemAudioTap<br/>(ScreenCaptureKit)"]
        CONV["AudioConverter<br/>→ 16kHz mono Float32"]
        ROUTER["AudioRouter<br/>(source-tagged + input gain)"]
        MIC --> CONV
        SYS --> CONV
        CONV --> ROUTER
    end

    subgraph ASR["2 · Real-time ASR"]
        NEMO["NemotronStreamingService<br/>(FluidAudio · Core ML)"]
        VAD["Silero VAD<br/>real pauses"]
        SENT["SentenceStream<br/>where captions break"]
        SPK["pyannote + WeSpeaker<br/>main voice of a sentence"]
        ROUTER --> NEMO
        VAD -. "reset at a pause" .-> NEMO
        ROUTER --> VAD
        NEMO -- "words with times" --> SENT
        SENT -- "finished sentence" --> SPK
    end

    subgraph Lang["3 · Language layer"]
        CLEAN["BasicTextCleaner"]
        TRANS["Apple Translation<br/>fast live · accurate at the end"]
        QWEN["MLX Qwen<br/>finished sentences, with context"]
    end

    subgraph UX["4 · Presentation & Records"]
        OVERLAY["OverlayController<br/>(NSPanel, click-through)"]
        STORE["FileTranscriptStore<br/>(one JSON file per meeting)"]
        SUM["MLX Qwen3-4B-Instruct summarizer<br/>(extractive fallback)"]
        EXPORT["TranscriptExporter<br/>MD/TXT/SRT/VTT/JSON"]
    end

    subgraph Prompt["Prompt Composer · never concurrent with a meeting"]
        DICT["DictationSession<br/>(built-in recognizer or Nemotron)"]
        CLEANP["SpokenNoiseCleaner<br/>(um · 嗯 · stutters)"]
        TIDY["TranscriptTidier<br/>one pass per chunk"]
        GATE["PassageRepairGate<br/>nothing invented · limited deletion"]
        COMPILE["QwenPromptCompiler<br/>→ PromptIR"]
        REND["PromptRenderer<br/>prompt · SKILL.md · command · rules"]
        CURSOR["CursorTextInserter<br/>(⌘V at the cursor)"]
        DICT --> CLEANP --> TIDY --> GATE
        GATE -- "rejected" --> TIDY
        GATE -- "Tidy" --> CURSOR
        GATE -- "Prompt" --> COMPILE --> REND --> CURSOR
    end

    SENT -- "live text and finished sentences" --> CLEAN
    CLEAN --> OVERLAY
    CLEAN --> TRANS
    CLEAN -- "pairs Apple lacks, or your choice" --> QWEN
    CLEAN --> STORE
    TRANS --> OVERLAY
    TRANS --> STORE
    QWEN --> OVERLAY
    QWEN --> STORE
    SPK -- "name" --> OVERLAY
    SPK --> STORE
    STORE --> SUM
    STORE --> EXPORT
    SUM --> EXPORT

    NEMO -. "same service, 1120 ms" .-> DICT
    SUM -. "shared Qwen host" .-> TIDY
```

### Real-time data flow

Lifecycle of one audio buffer, from the moment someone speaks:

```mermaid
sequenceDiagram
    participant A as Audio source
    participant R as AudioRouter
    participant S as NemotronStreamingService
    participant O as Caption overlay
    participant T as TranslationService
    participant D as FileTranscriptStore
    participant G as QwenCorrector

    A->>A: convert to 16 kHz mono, tag source
    A->>R: AudioChunk
    R->>R: apply input gain
    R->>S: AudioChunk
    S->>S: decode one step (560 ms), read the new words
    S-->>O: live text (line 1, at once)
    S->>T: live text, fast model
    T-->>O: live translation (line 2), then only what two in a row agree on
    Note over S: the sentence is finished
    S->>O: the same line, now final
    S->>D: append sentence
    S-->>O: speaker name (its column was reserved)
    S->>T: finished sentence
    T->>D: fast draft
    T-->>O: accurate translation, about 1 s after the end
    T->>D: accurate translation
    opt AI transcript correction is on
        S->>G: enqueue (low priority, yields to translation)
        G->>D: repaired source text
        Note over O,G: the overlay is never revisited
    end
```

**Why it stays real-time:** the original text goes from the recognizer straight to
the screen. Translation, speaker names and correction arrive later, on their own
queues, and never hold it up. Audio waits in a buffer of 30 seconds. If the
recognizer ever falls further behind, the oldest audio is dropped in one piece, so
that captions return to the present instead of staying late, and the status line says
so once.

### Start-up

Core ML loads one model at a time, and the first Neural Engine version after a
macOS update takes about 20 seconds to prepare. So the CPU version loads first and
runs the captions, and each source moves to the Neural Engine once, at a pause. If
Core ML quietly keeps the model on the CPU, the app stays with the faster CPU
version and does not try again until the next macOS update.

| 560 ms tier on an M1 Pro | Ready | Notes |
|---|---|---|
| First start after a macOS update | about 2.6 s | Neural Engine version ready after about 23 s |
| Later starts | about 0.5 s | Neural Engine from the beginning |

The app also warms the selected model up when it opens and when you change the
language or tier. Audio from the first seconds is kept, so nothing has to wait for
"Listening". Two cases can take up to about 20 seconds, and the app shows that it is
waiting: switching to a language that needs another model file, or starting a Nemotron
dictation, while that first preparation is still running.

### Where captions break

A caption ends where a sentence ends. `CaptionSegmenter` scores every gap between two
words from the pause, the punctuation and the grammar around it, and breaks when the
score is high enough. The needed score falls as a sentence grows, so long sentences
break at the best place they offer. No clock cuts a sentence in half.

- When nobody says anything for at least 0.8 s after a word that can end a sentence,
  the caption closes.
- A break may move at most five words that are already on screen to the next caption.
- The recognizer keeps its context while someone is speaking and is reset only at a
  real pause: at least 1.0 s for **Video** and 1.3 s for **Meeting**, and longer after
  words such as "because" or "然後".
- If the recognizer goes silent in the middle of clear speech, it is restarted once and
  hears up to the last ten seconds again.
- English and Chinese have word lists. Every other language uses punctuation, pauses
  and length only.

It prefers to miss a break over making a wrong one: committed text never changes, so
a wrong break could not be repaired.

### Translation at two speeds

The Mac translates one request at a time, for all apps together. On macOS 26.4+ the
fast model (about 0.05 s) therefore serves the sentence being spoken, and the
accurate one (about 1 s) only finished sentences.

- The first live translation appears at once, without its last few characters, which
  change most. After that it grows only to what two translations in a row agree on.
- When the sentence ends, its wording changes once, to the accurate version. If that
  takes longer than 2.5 s, the fast version is shown first.
- The accurate model is skipped when it would come too late, and rests for a minute or
  more after it failed or got slow. The fast version then stays.
- The accurate model is used only if it is already on this Mac. Otherwise the fast one
  translates finished sentences too.
- Some languages have only the accurate model. Their translation appears after each
  sentence.

macOS 15 to 26.3 uses the one model that macOS picks. The first use of a language
pair can show Apple's download sheet for its language pack.

### Speaker names

A finished sentence appears at once and gets its name a moment later, in a column that
was reserved for it, so nothing moves. The app compares the voices in the ten seconds up
to the end of the sentence and picks the one that speaks longest in it. The first voice
is learned from about five seconds of speech, so the first few sentences get their names
together. When two people share a sentence, only the main one is named, and the text is
not split. Microphone and system audio have separate voices.

### Meeting history

Each meeting is one JSON file in
`~/Library/Application Support/FlowTranslate/meetings/`, written at most 2.5 seconds
after a change. A crash or a forced quit therefore costs a few seconds at most, and the
meeting is still in **History**, marked as interrupted. A meeting without a sentence
leaves no file. Transcripts from older versions are moved into the same folder.

Summaries are saved with the meeting. **Delete** moves the file to the Trash. Nothing
is ever deleted automatically; the list suggests cleaning up above 200 MB. The main
window shows up to the newest 3,000 lines of a running meeting, while the file and the
exports always hold everything. Scroll up to read, and new captions do not pull you
down until you press **↓ Latest**.

Markdown and TXT join neighbouring sentences of one speaker into paragraphs. SRT and
VTT keep one cue per sentence.

### AI transcript correction

Off by default. Qwen repairs finished sentences in the main window, the stored
transcript, the summary and the exports. The floating captions are never rewritten,
and translation always goes first, so on a busy meeting some sentences keep the
recognized text.

### Module map

| Layer | Type | Responsibility |
|-------|------|----------------|
| `AudioCapture/` | App | Capture mic + system audio, resample, per-source input gain (AGC + limiter), route with source tags |
| `ASR/` | App | FluidAudio Nemotron pipelines, model loading (CPU first, then Neural Engine), Silero VAD, speaker names |
| `Translation/` | App | Apple translation at two speeds; the shared MLX Qwen (`QwenModelHost`) for auto / unsupported pairs; `QwenCorrector` repairs the recorded transcript on a separate low-priority queue |
| `Prompt/` | App | Prompt Composer: dictation engines and panel, the single Qwen extraction call, artifact writer, cursor insertion |
| `Summarization/` | App | The Qwen meeting summary |
| `UI/` | App | Control panel, meeting history, settings, click-through `NSPanel` overlay, Prompt tab |
| `Support/` | App | Permissions, settings persistence, global hotkeys, MLX memory governance |
| `FlowTranslateCore` | Package | Models, protocols, sentence breaks, audio buffers, transcript store and history, exporter, summary parsing, dictation session, prompt rules, text utils — pure & unit-tested |

### Model runtimes — why ASR uses Core ML and Qwen uses MLX

Flow Translate deliberately uses a **hybrid runtime**, picking the best accelerator
per task rather than putting everything on MLX:

| Task | Model | Runtime / accelerator | Rationale |
|------|-------|-----------------------|-----------|
| Real-time ASR | Nemotron‑3.5 Streaming 0.6B | **Core ML** (FluidAudio): Neural Engine at 560 ms, CPU at 1120 / 2240 ms and during start-up | Always-on streaming must **leave the GPU free** for the meeting app and the summarizer. Both the Neural Engine and the CPU version keep up with two sources at once. |
| Translation (Apple engine, supported pair) | Apple Translation: fast for live text, accurate for finished sentences (macOS 26.4+) | System framework (on-device) | No model to manage, no extra memory in the app. |
| Translation (auto / unsupported / Qwen engine) | **Qwen3-4B-Instruct-2507 (4-bit)** | **MLX on the GPU**, non-thinking | Apple needs a known source language. Finished sentences wait in a queue of eight; when it is full, the oldest is skipped so that captions stay current. Common phrases come from a lookup table, and Chinese output gets a script and terminology guard (ICU `Hans-Hant` + Taiwan terms). |
| Meeting summary | **Qwen3-4B-Instruct-2507 (4-bit)** | **MLX on the GPU**, non-thinking, loaded on demand, freed after | A one-shot, non-real-time batch job — exactly where MLX/GPU throughput pays off. |

> **Is the `mlx-community` Nemotron faster?** It is the *same* NVIDIA weights in
> MLX format. The published numbers (≈112× realtime) are **batch** benchmarks on
> an M4 Max / 64 GB, and caption latency is bounded by the streaming chunk
> **tier** (560/1120/2240 ms), not by raw throughput. For an always-on workload
> beside a meeting app that needs the GPU, Core ML is the better choice.

**Latency tiers.** A tier is how much audio the recognizer takes per step. Each one is
a separately converted Core ML package, not a runtime switch, and all see the same
3.36 s of context. The two larger tiers run on the CPU only. On an M1 Pro, asking for the
Neural Engine at 1120 ms took 36 seconds to load, ended on the CPU anyway, and then
needed four times as long for each step. Measured there with the Latin model:

| Tier | Runs on | CPU version, one source | Word errors, 90 s of clear English |
|---|---|---|---|
| **560 ms** (default) | Neural Engine, CPU until it is ready | 22% of one core | 3 of 329 |
| 1120 ms | CPU | 8% of one core | 4 of 329 |
| 2240 ms | CPU | 6% of one core | 4 of 329 |

So a larger tier is not more accurate in general. FluidAudio does recommend 2240 ms for
Chinese and Japanese.

The summarizer (`MLXMeetingSummarizer.swift`) runs only when you press **Summary**,
after a meeting or on one from the history: a **map-reduce** over the transcript,
structured JSON parsed into a `Summary`, then the model is released. If Qwen cannot be
used, the simpler pure-Swift summarizer takes over, and the window says so.

**One shared Qwen, bounded GPU cache.** Live translation, transcript correction,
the summary and every prompt path run through a single `QwenModelHost`, so the
4-bit model is loaded **at most once**. MLX's Metal buffer cache is bounded at
launch and cleared at lifecycle boundaries (`Support/MLXMemory.swift`), so freed
weights and KV-caches go back to the OS instead of leaving the app sitting at many
GB after a meeting.

---

## Prompt Composer

A second tab and a global hotkey that turn what you say into text a coding agent
can act on. It shares the speech service and the Qwen host with the captions, so no
model is ever in memory twice. Tidying and compiling load Qwen (about 2.3 GB) and
release it 90 seconds after the last use.

Two things come out of it, and most dictation wants the first:

**Tidy — your own sentences, spelled correctly.** For a message, a commit
body, a note. Mis-hearings, typos, punctuation and sentence boundaries fixed, filler
words removed, self-corrections merged, so *"把會議訂在週二下午兩點，啊不對，改成週三早上十點"*
arrives as Wednesday only. Nothing added, nothing restructured.

**A compiled prompt — a brief for Claude Code or Codex.** Structured into the tags
each vendor documents, constraints collapsed into a sourced symbol library, and
installable into your project as a skill, a slash command or a rules file.

### The pipeline

```
speech (⌃⌥Space or the tab) — or typing
   ├─ RAW ───────────────→ CursorTextInserter, none of the stages below
   → SpokenNoiseCleaner     strip hesitation sounds (speech only, deterministic)
   → PassageChunker         split only if it will not fit one pass (~700 tokens)
   → PromptTextRepairer     ONE model pass over the whole passage, per chunk
        .repairPassage        fixes mis-hearings, punctuation, self-corrections
   → PassageRepairGate      nothing invented; deletion is limited
        rejected? ──────────→ per-sentence repair for that chunk alone
   ├─ TIDY ──────────────→ CursorTextInserter (⌘V at the cursor)
   └─ COMPILED PROMPT
      → QwenPromptCompiler  ← the ONLY intent-extraction call: request → strict JSON
      → PromptIR            the prompt AST {question, goal, steps, constraints, …}
      → PromptOptimizer     de-hedge, de-duplicate, ground <files>, lint + auto-fix
      → SymbolCompressor    constraints → rulebook symbols (52, each sourced)
      → LexicalCompressor   nine deterministic compression techniques
      → PromptRenderer      prompt · SKILL.md · slash command · rules
```

Only the two model stages need a model, and each does one job, because a 4B model
repairs and restructures more reliably in two calls than in one. Everything else is pure Swift in `FlowTranslateCore`:
unit-tested, instant, no GPU time. Only filler removal is voice-specific (a typed
"嗯" is deliberate); typo repair and re-segmentation run for typed input too.

### ⌃⌥Space — dictate anywhere

Press once to start and once to finish. The result is typed into whatever field has
focus and stays on the clipboard, and a panel by the pointer shows what the app is waiting for. **⎋ or the
panel's ✕** cancels: while you are still speaking, the dictation is thrown away; after
that, only the waiting ends and the raw transcript goes to the **clipboard**, replacing
what was there. Starting a meeting also ends a dictation and keeps its words there. A
second press never discards what you said: while the text is being finished it does
nothing. Before the panel says "Listening", a press cancels the start.

**Three things it can insert**, switchable from the panel itself:

| Mode | Contract | Model |
|---|---|---|
| `Raw` | Exactly what was heard. No edits at all. | none |
| **`Tidy`** (default) | What you meant to say: mis-hearings, typos, punctuation and sentence boundaries fixed, filler words removed, self-corrections merged. Adds nothing. | one pass |
| `Prompt` | A brief for a coding agent: Tidy, then compiled into tags. | one pass + compile |

`Tidy` is the default because a global hotkey fires in every application, and
most are not a coding agent: pressing it in Slack and getting `<task>` tags is a
surprise. `Raw` is verbatim on purpose — it is the mode that answers "what did the
recognizer actually hear?", which is the question you ask when Tidy gets a term
wrong.

**Tidy is one generation over the whole transcript**, not one per sentence. A
self-correction such as "訂在週二兩點，啊不對，改成週三十點" spans a sentence
boundary, so only a pass over the whole passage can merge it. Feeding repaired
sentences back as context also raises the word error rate
([arXiv 2409.09785](https://www.arxiv.org/pdf/2409.09785v3)).

Self-correction merging is what [Wispr Flow](https://wisprflow.ai/) and
[Typeless](https://www.typeless.com/) both lead with, and it is the one case where
a tidy pass may delete something you meant to say — so **deletion has to be earned**.
The gate allows about 8% of the passage, one and a half times the filler it measures
("um", "就是說"), and about one clause for each correction cue that
`SelfCorrectionCues` finds ("actually", "no wait", "不對", "我是說").

`PassageRepairGate` inverts the per-sentence rules. There, everything in the input
had to survive; here the binding rule is that **nothing may appear that was not
dictated** — no invented numbers, identifiers or lines — while disappearance is
allowed up to that allowance. It also catches what a per-sentence gate never has
to: a repetition loop, whose period can be longer than the repetition penalty's
window, and truncation at the token cap, detected from the token counter rather than the text. On any rejection
the failing **chunk alone** falls back to the per-sentence loop.

One thing it does not buy: **speed**. Decode is the floor and the output is as
long as the input, so only the repeated prefill goes away.

### Output format — pick your agent

**Claude** — XML tags, per Anthropic's guidance that they "help Claude parse
complex prompts unambiguously":

```
<task>Add exponential-backoff retry to the uploader</task>

<context>Sources/Uploader.swift fails on transient 5xx</context>

<constraints>NO_DEPS</constraints>
```

**Codex / AGENTS.md** — Markdown headings following OpenAI's four building blocks
(goal, context, format, constraints):

```
## Goal
Add exponential-backoff retry to the uploader

## Context
Sources/Uploader.swift fails on transient 5xx

## Constraints
No new third-party dependencies
```

The choice also selects each rule's wording: Claude gets the fuller phrasing and
the positive form where one exists, Codex the short declarative its guidance asks
for. A positive form must say everything the prohibition said and is refused if it
does not — it *replaces* the prohibition rather than leading it, so one that reads
better and says less would delete the rule. Both polarity and named identifiers are
checked: a positive form of `NO_DEPS` must still forbid new packages, and one of
`KEEP_API` must still name the API.

### What the numbers mean

The saving shown is **this prompt with symbols against the same prompt written
out** — not against what you dictated. A compiled prompt is *supposed* to be
longer than the sentence it came from: it states the scope boundary and the
acceptance criterion the sentence left implicit.

Counts come from the Qwen model's own BPE tokenizer when it is loaded, and from a
character heuristic otherwise; the readout says which. Neither is a Claude token
count — Anthropic publishes no tokenizer, `tiktoken` undercounts Claude by 15–20%,
and the tokenizer introduced with Opus 4.7 produces ~30% more tokens than earlier
models for the same text.

### Compression — nine techniques

Deterministic and training-free, modelled on
[`less-tokens`](https://github.com/shaminchokshi/less-tokens) (MIT). Named-entity
recognition comes from Apple's `NaturalLanguage`, so there is no dependency and
nothing leaves the machine.

Filler phrases · abbreviations · contractions · filler words · stopwords ·
function words · synonyms · protected named entities · normalization.

Two choices follow measurement rather than intuition. *An Empirical Study on Prompt
Compression* ([arXiv 2505.00019](https://arxiv.org/abs/2505.00019)) found that
removing `the` costs almost nothing while removing **`a` hurts accuracy** — so
`a`/`an` are never pruned — and that LLMLingua-2's pruning does *not* track
grammatical category, so nothing is removed for its part of speech.

**Compression level is per section, not per prompt.** Background prose can lose
half its words and still say the same thing; a constraint cannot lose one, and a
path is returned byte-for-byte.

On the app's own test requests this saves about 20% of the tokens in English prose
and 8% in Chinese. Chinese saves less because `NLTagger` returns `OtherWord` for every
Chinese token, so the pruning stages are skipped rather than guessed at. It costs
nothing in practice — the compiled prompt is English by default, and the same
constraint typically costs 30–50% more tokens in Chinese (Latin prose averages 4.3
characters per token, CJK 1.25, a digit run exactly one token per digit;
**Settings → Prompts → Quality test** re-runs the probe that measured this).

**Never removed:** negations, question words, conditions such as
`if`, `only` and `until`, named entities, code identifiers, paths, flags, versions,
numbers and rule symbols. "Do not run this"
becoming "Do run this" is the worst thing a compressor can do, so the tests check
it rather than assume it.

### The rulebook — a Prompt RFC

Recurring constraints collapse to symbols (`NO_DEPS`, `KEEP_API`, `TEST_PASS`),
defined once in the project; from the second prompt on, a 14-token constraint
costs three. Nothing published maps a stable identifier to a constraint, so each
rule is specified the way an RFC specifies a standard:

```yaml
id: KEEP_API
category: architecture
aliases: [API_STABLE, NO_BREAKING_CHANGE]   # alternate identifiers
match:                                       # phrasings the matcher recognises
  - keep the public interface
  - 不要動 API
description: Do not change any public API signature or behaviour.
backends:
  claude: Keep backward compatibility. Never change public interfaces.
  codex:  Maintain existing public APIs.
source: Semantic Versioning 2.0.0 §8
```

`aliases` and `match` are separate on purpose: one is for humans referencing the
rule by another name, the other lets "不要加套件" and "no new libraries" resolve to
the same symbol. The matcher also carries a **negation guard** — token overlap
alone would rate "add new dependencies" as a near-perfect match for `NO_DEPS`.

**Every rule cites a source, and a test enforces it.** The stdlib ships 52 rules
across eight categories — coding, testing, architecture, security, git,
performance, **workflow** and **code review** — from Anthropic's prompting
guidance, Sentry's `prompt-optimizer`, OWASP, Semantic Versioning, Conventional
Commits and Ousterhout.

*Workflow* covers how the agent should work rather than what it should build; the
category exists because the study of 253 real `CLAUDE.md` files
([arXiv 2509.14744](https://arxiv.org/abs/2509.14744)) found Development Process
in 37.2% of them. *Code review* is separate because its failure mode is the
opposite of testing's — a weak suite misses defects, a weak review **invents**
them (GPT-4: 88.2% recall against 22.6% precision; curl closed its bug bounty
after AI reports drove the confirmed rate below 5%). Its central rule,
`REPORT_ALL_THEN_FILTER`, has three independent sources agreeing on it and reads
backwards, which is exactly why it is marked counter-intuitive.

**Counter-intuitive rules compress too.** Compact Constraint
Encoding ([arXiv 2604.07192](https://arxiv.org/abs/2604.07192); 6 rounds, 11
models, 830+ invocations) measured symbol against sentence at Cliff's δ < 0.01:
encoding makes no difference to compliance, but counter-intuitive constraints are
satisfied as rarely as 10% of the time where conventional ones reach 99%+. So all
eleven compress to a bare symbol such as `WEB_SEARCH`, like every other rule. What
does move compliance, according to Anthropic's guidance, is stating *why*. The reason
is the same in every prompt, so it is written once in `.claude/rules/`. When a
constraint is written out or listed in the legend, its reason comes with it.

### Where the rules go — Claude *and* Codex

The two ecosystems do not read each other's files, so the rulebook goes to the one
your chosen agent reads. To serve both, sync once with each agent selected:

| Agent | File | Also read by | Loaded |
|---|---|---|---|
| Claude | `.claude/rules/flow-translate-symbols.md` | — | Every session start |
| Codex | `AGENTS.md` (managed block) | Cursor, Copilot, Aider, Zed… | Per that tool |

`AGENTS.md` usually already holds your own instructions, so the rules go inside a
managed block and **everything outside it is returned byte-for-byte** — read,
merge, write, verified idempotent by test. The `.claude/rules/` file is owned by
this app; your `CLAUDE.md` is never rewritten.

**Three ways to write a constraint**, measured on one two-constraint prompt:

| Mode | Tokens | Needs a synced project |
|---|---|---|
| Keep my wording | 41 | no |
| Symbols + legend | 87 | no |
| **Symbols only** (default) | **29** | **yes** |

**Keep my wording** also suppresses the symbol catalogue at compile time, so your
sentence stays yours. **Symbols only** writes the constraints out when the project has
no rulebook, rather than emitting an identifier the agent cannot resolve. Syncing
switches **Symbols + legend** to **Symbols only** for you; **Keep my wording** stays as
you chose.

**How much to print.** `輸出詳細度 Detail` has two levels, and the line between
them is one question: **did the request say it, or did this tool produce it?**
`精簡 Compact` is the default.

| Section | Tokens | Where the content comes from | Compact |
|---|---|---|---|
| `question` / `task` (+ numbered steps) | 42 | the request | ✓ |
| `out_of_scope` | 25 | the request — or one line from the linter | as a constraint |
| `context` | 24 | the request | ✓ |
| `files` | 18 | the request, **verified** | ✓ |
| `constraints` | 15 | the request | ✓ |
| `done_when` | 12 | the request | ✓ |
| `output` | 11 | the request | ✓ |
| `risks` | 10 | the model, inferred | — |
| `tools` | 7 | the model, inferred | — |

Measured on one compiled prompt. The gate on
`out_of_scope` is on its **content**, not on the section: a boundary you stated
out loud ("不要動到 public API") prints at both levels, in Compact under
`constraints`, and only the linter's own boilerplate line — written when the request
named no boundary at all — is dropped. `files` stays in Compact not for importance but **verifiability**:
every path in it has been checked against the request text. The picker prints the
tag names it will emit, so the choice is checkable rather than a word to be
trusted.

### Prompt linting

Wording that measurably degrades recent models is **fixed during compile** — each
has one correct resolution, so you get a finished prompt rather than a to-do list.
Three things are left for you to decide: contradictory constraints, acceptance criteria
that cannot be checked, and a document named without its path, because only the author
knows what was meant.

| Rule | Why |
|---|---|
| `CRITICAL:` / `YOU MUST` / 一定要 | Claude 4.6+ follows instructions closely; emphasis overtriggers |
| "double-check your answer" | Self-verification is built in; asking causes over-checking |
| "think step by step" | Wasted tokens on a model with adaptive thinking |
| Missing scope exclusions | Recent models widen scope unless boundaries are explicit |
| Persona without behaviour | "You are a senior engineer" costs tokens and changes nothing |
| Contradictory constraints | The model picks one arbitrarily — the user must decide |
| Unverifiable acceptance | "high quality" cannot be checked |
| A document without a path | The agent cannot find "the docs" |
| Decorative markup | Bold and emoji cost tokens and change nothing |

Two more checks run on the compiled IR rather than on wording.

**Files must have been named.** `<files>` is the largest saving a coding prompt
has, but only if the paths are real, and a 4B model can copy one from the compiler's
own examples. Any reference whose name is absent
from the request is dropped. Matching allows the last component alone, because
dictation loses separators ("sources uploader dot swift").

**A question stays a question — and can sit beside a task.** Compiling a question
as work produces a prompt telling Claude to go and build something: not a weaker
answer but the opposite of the one asked for, and it reads as a perfectly good
prompt, so nothing catches it. `question` and `goal` are **separate fields**,
because a request is routinely both:

```xml
<question>
1. Why does the second caption jump?
2. Is there a bug in finalize?
</question>

<task>
Fix the second caption jumping in finalize

1. Find the problem in finalize
2. Fix it
</task>

<answer_first>Answer the question before starting the work. If the answer changes
what should be done, say so rather than proceeding with the task as written.</answer_first>
```

Several questions in one breath stay several, numbered, so a missed one is
visible; a premise sentence stays attached to the question it sets up. Detection
is deterministic (punctuation, then interrogatives, then advice-seeking phrasing)
because a 4B model shown four task-shaped examples reaches for `goal` — and it
runs **per sentence**, so "為何字幕會跳動？順便把 finalize 修好" keeps its
instruction instead of relabelling the whole request as a question. With no work
attached, `<answer_first>` becomes Anthropic's own [sample prompt for conservative
action](https://platform.claude.com/docs/en/build-with-claude/prompt-engineering/claude-prompting-best-practices),
which would contradict a `<task>` tag if emitted beside one.

**Several tasks stay several tasks**, as a numbered list under the goal — the
guide asks for sequential steps "when the order or completeness of steps matters",
and a numbered list is the one shape where a missing item is visible.

**One pass, never two.** When a request exceeds the decode budget, the truncated JSON
is cut back to its last complete field and closed, so only the bullet in flight is
lost. Splitting a long request
into two compiles is worse than a generous cap — the second half compiles without
the first half's context.

### Sharing models with captions

The composer uses the same `NemotronStreamingService` and `QwenModelHost` as the
meeting — no second copy of either model. Safety is **hard mutual exclusion**:
recording and compiling are blocked while a meeting, summary or bulk download owns
the models, and the tab and the hotkey exclude each other. Starting a meeting, closing
the window and quitting cancel *and await* prompt work first, because unloading Qwen in
the middle of a generation crashes. **Summary** stays disabled until prompt work has
ended.

Typing is never blocked — the constraint is the GPU, not the keyboard — so a
request can be drafted during a meeting and compiled after. The model is released
90 seconds after prompt work goes idle.

Mutual exclusion rather than a priority queue is deliberate: on Apple silicon the
ANE and GPU share one memory bus, so a 4B decode beside live captions shows up as
caption latency jitter.

## Settings

Open the **gear icon** in the top-right. Preferences are persisted automatically.

- **Scenario** — what the *system audio* is. **影片 Video** treats a pause of about 1 second as the end of what was said, **會議 Meeting** waits about 1.3 seconds, because people think while they speak. Both wait once more after an unfinished phrase; Video also after a sentence without punctuation. This decides when an open sentence is closed at the latest; [most captions break earlier](#where-captions-break). The microphone always uses Meeting. Applies at the next **Start**.
- **First caption (recognition) language** — any of Nemotron's 32 locales, or **Auto**. Default `en-US`. Name the language when you know it: the recognizer is then locked to it and cannot drift to another one midway, and Apple can translate it. English, Spanish, French, Italian, Portuguese and German use the smaller Latin model, everything else and Auto the multilingual one. Mandarin has one entry (`zh-CN`) because the model has one; the text is converted to Traditional characters, live and finished.
- **口述引擎 Dictation engine** — `自動 Automatic` (default) / `Mac 內建 Built-in` / `Nemotron`. Automatic uses the built-in recognizer on macOS 26 and Nemotron below it, or where the Mac has no dictation language set up. The dictation language is **中文 / 英文** on both, plus **混說 Mixed** on Nemotron only, because the built-in recognizer takes one language per session. Its language files belong to macOS and are shared with system dictation, so a language already set up in *System Settings → Keyboard → Dictation* costs nothing. Nemotron dictation always uses the 1120 ms model, a separate download of about 650 MB unless the captions use it too.
- **Latency tier** — `560 ms` (default and recommended) / `1120 ms` / `2240 ms`. The smallest shows words soonest. The larger ones run on the CPU and are later; try 2240 ms if Chinese or Japanese is often misheard. Each language group and tier is its own download of about 650 MB. See [the measurements](#model-runtimes--why-asr-uses-core-ml-and-qwen-uses-mlx). Language and tier can be changed only between meetings.
- **Microphone playback suppression** — off by default. Turn it on only with loudspeakers: it ignores the microphone while system audio plays, so nothing appears twice, but your own words in that time are lost too. It is not echo cancellation.
- **AI transcript correction** — off by default. Every repair passes a safety gate (script preservation, length ratio, digit preservation, edit distance). Keeps the ~2.3 GB model in memory for the meeting. See [above](#ai-transcript-correction).
- **Speaker names** — on by default, a 14 MB model and one pass of about 50 ms for each finished sentence. Speakers are named `Claude Mango`, not `Speaker 1`: a model name and a fruit, drawn without replacement so that no two share either half. Past ten speakers the numbering resumes (`Speaker 11`).

  **Sensitivity** exists because the two ways to go wrong need opposite corrections. Two people on one microphone are easily split into more; five on a conference call sound alike and are merged. `偏合併 Fewer speakers` is for the first, `偏分離 More speakers` for the second.
- **Second caption** — on or off; into **Traditional Chinese** or **English**; engine **Apple** (default) or **Qwen** (always used when the first caption is **Auto**).
- **Overlay presentation** — font size (12–22), background opacity, which language is on top, 1–3 visible captions (default 3, including the sentence being spoken), whether that unfinished sentence is shown, click-through and auto-close on stop. The lower edge stays where you put it. Pin captions that are too tall to scroll them. Reduce Motion removes the roll and fade animations. **⌃⌥C** toggle · **⌃⌥P** pin · **⌃⌥=** / **⌃⌥-** font size.
- **Audio input** — fixed **input gain** per source (0–30 dB) plus **Auto-gain** (rate-limited, noise-gated, boost-only) with a soft limiter. Off by default.

Defaults match the primary use case: first caption **`en-US`** at the **560 ms** (most real-time) tier, second caption **on**, targeting **Traditional Chinese**, with **speaker names on**.

---

## Performance

Measured on an M1 Pro with 16 GB, macOS 27.3, with recorded audio played in real time
through the app's own recognizer and Apple's translation models. Expect other numbers on
another Mac.

| | Measured |
|---|---|
| Ready to caption after Start | 0.5 s, or 2.6 s after a macOS update |
| Text on screen after it is decoded | under 0.2 s |
| First Chinese after a sentence starts | half within 1.3–1.7 s, nine in ten within about 3 s |
| Accurate translation after a sentence ends | half within 1.0–1.4 s; later than 2.5 s, so not in the floating captions, for 5 of 142 sentences |

Microphone and system audio run separate recognizers over **one shared copy** of the
speech model, and everything that needs Qwen shares one copy of it, loaded on demand.
The speech model stays in memory between meetings; a summary or a change of model
releases it.

## Limits

- **Fast speech without pauses** gives the app little to break at: on such a clip it
  found 6 of 28 sentence ends, and captions then hold two or three sentences. On nine
  English recordings together it found 58%.
- **Slow, deliberate speech** is sometimes broken in the middle of a sentence, at pauses
  of a second or more. Committed text is never joined again.
- **Two people talking at once:** one source is shown live. The other one appears as
  finished sentences.
- **Speaker names** are right for about 97% of the words in recorded meetings, but only
  for about 58% in quick exchanges between four voices with turns under five seconds.
- **The accurate translation can get numbers wrong** when they are spoken as words. The
  original line above it is what was recognized.
- **Languages other than English** are less tested. Chinese was measured with synthetic
  voices only, and languages without word lists break less precisely.
- **Heavy music under speech** reduces recognition quality.

---

## Project layout

```text
Flow-Translate/
├── Package.swift                 # FlowTranslateCore Swift package
├── project.yml                   # XcodeGen spec for the app target
├── Makefile                      # install / build / test / dmg
├── Dependencies/                 # the reviewed dependency lock
├── Sources/FlowTranslateCore/    # pure logic (no platform deps)
│   ├── Models/                   # Session, TranscriptSegment, Summary, CaptionSettings, …
│   ├── Contracts/Protocols.swift # layer interfaces
│   ├── Audio/                    # AudioBacklog, AudioHistory, Endpointer (real pauses),
│   │                             #   SemanticEndpoint, GainProcessor, DictationSession
│   ├── Captions/                 # SentenceStream, CaptionSegmenter, CaptionLexicon,
│   │                             #   CaptionBandState, PrefixStableText, InterimSourceArbiter
│   ├── Translation/              # TranslationRoute, AccurateModelGate, BilingualContextBuffer,
│   │                             #   BasicTextCleaner, BasicS2TWPConverter,
│   │                             #   TraditionalChineseGuard, InstantPhraseTranslations,
│   │                             #   TranscriptCorrectionGate, SpokenTextMetrics
│   ├── Transcript/               # MeetingHistory, FileTranscriptStore, TranscriptExporter,
│   │                             #   SpeakerNamer, SpeakerContinuity, FirstVoice
│   ├── Prompt/                   # Prompt Composer rules, compression, gates, renderers
│   ├── Text/                     # Chinese script and question detection, text counting
│   └── Summarization/            # SummaryParser, ExtractiveSummarizer (fallback)
├── FlowTranslate/                # macOS app (SwiftUI + AppKit)
│   ├── AudioCapture/  ASR/  Translation/  Prompt/  UI/  Support/
│   ├── Summarization/            # MLXMeetingSummarizer (MLX Qwen3-4B-Instruct)
│   ├── Info.plist  FlowTranslate.entitlements
├── Tests/                        # unit tests of the core package
├── Diagnostics/                  # command-line checks, see CONTRIBUTING.md
├── Scripts/                      # bootstrap.sh, run-tests.sh, build-release.sh, install-app.sh
├── Packaging/                    # build_dmg.sh, sign_app.sh, notarize.sh
└── .github/workflows/            # ci.yml, cla.yml, release-please.yml
```

---

## Deployment / release

```text
┌──────────────────────────────────────────────────────────────────────────┐
│  Developer  ->  Conventional-Commit pushes to main (feat: / fix: …)      │
└──────────────────────────────────────────────────────────────────────────┘
                                      |
                                      v
┌──────────────────────────────────────────────────────────────────────────┐
│  release-please  ->  opens/updates a "release PR" (bumps version + log)  │
└──────────────────────────────────────────────────────────────────────────┘
                                      |   merge the release PR  =  publish
                                      v
┌──────────────────────────────────────────────────────────────────────────┐
│  release-please  ->  tag vX.Y.Z  +  GitHub Release                       │
└──────────────────────────────────────────────────────────────────────────┘
                                      |
                                      v
┌──────────────────────────────────────────────────────────────────────────┐
│  build-dmg job (macos-26): xcodegen -> xcodebuild Release -> build_dmg.sh│
│  (optional notarize.sh)  ->  gh release upload FlowTranslate.dmg         │
└──────────────────────────────────────────────────────────────────────────┘
                                      |
                                      v
┌──────────────────────────────────────────────────────────────────────────┐
│  User: download .dmg  ->  drag to /Applications  ->  launch              │
└──────────────────────────────────────────────────────────────────────────┘
```

Releases are automated by
[`.github/workflows/release-please.yml`](.github/workflows/release-please.yml).
Push [Conventional-Commit](https://www.conventionalcommits.org/) messages to
`main`; [release-please](https://github.com/googleapis/release-please) keeps an
open release PR that bumps the version and updates `CHANGELOG.md`. **Merging that
PR** tags the version, creates the GitHub Release, and builds + uploads the DMG.

### Ship a change — step-by-step commands

```bash
# 0. Start from an up-to-date main
git checkout main && git pull

# 1. Run core tests, verify the Release build, and install it locally
make install

# 2. Commit with a Conventional-Commit message — the type drives the next
#    version: feat: → minor, fix: → patch, feat!: / BREAKING CHANGE → major
git add -A
git commit -m "feat: <summary of the change>"

# 3. Push to main — release-please opens/updates the release PR
git push origin main

# 4. Review the release PR (version bump + changelog), then merge it to publish
gh pr list --search "label:\"autorelease: pending\""
gh pr merge <PR-number> --merge

# 5. CI tags vX.Y.Z, creates the GitHub Release, builds and uploads the DMG
gh run list --workflow=release-please.yml        # watch progress
gh release view --web                            # confirm the published release
```

You can still build locally:

```bash
make dmg                          # builds Release .app → FlowTranslate.dmg
```

For a notarized download, install the Developer ID Application certificate and
private key in the build Mac's keychain and set up a `notarytool` credential
profile. Export both values **before** building the DMG:

```bash
export DEVELOPER_ID_APP="Developer ID Application: Your Name (TEAMID)"
export NOTARY_PROFILE="your-notary-profile"
make dmg
bash Packaging/notarize.sh
```

The workflows run on `macos-26` with the newest Xcode from 26.4 on, print the SDK
version, and fetch the Metal Toolchain when it is missing. The release workflow uploads
the DMG to the release created by release-please. Its unsigned build is labelled as
such. The signing path requires the certificate with its private key and the notary
profile to be provisioned on the build runner.
The two secret names select those credentials on that runner.

---

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| macOS refuses to open the app | The download has no Apple developer certificate. See [Opening it the first time](#opening-it-the-first-time). |
| Start does nothing but show a message | Turn on **System** or **Mic** first, or allow the permission the message names. Start itself never raises a permission dialog; the switches do. |
| No system audio captions | Grant **Screen Recording** in System Settings → Privacy & Security, then relaunch. |
| No microphone captions | Grant **Microphone** permission. |
| It stays on “Loading model” | You can talk already: up to 30 seconds are kept and captioned afterwards. Hover over the status for the reason. The first start after a macOS update takes a few seconds longer, and changing the language can wait up to about 20 seconds for an earlier preparation. If the load fails, the message is orange and the next Start tries again. Stop waits for the model too and then transcribes what was kept, unless you press **Discard**. Quit and closing the window do not wait. |
| Memory after closing the control window | Stop keeps the speech model in memory for the next meeting. Closing the control window ends the meeting and releases the speech model and Qwen; opening it again warms the speech model up. Closing it in mid-sentence can leave the last sentence without a translation, so press Stop first. ⌘Q completes the same cleanup and exits. |
| Overlay shortcut does nothing | Use `/Applications/FlowTranslate.app`; isolated QA bundles disable global shortcuts and are marked as tests. If another app owns a shortcut, the status line says so in orange. |
| Permission toggle looks ON but capture still fails (after reinstalling/updating the app) | macOS keyed the old grant to the previous build's code signature. Open **Settings → Maintenance → Reset permissions** (or run `tccutil reset <service> dev.flowtranslate.app` for `Microphone`, `ScreenCapture` and `Accessibility`), relaunch, and grant again. The in-app **Uninstall** clears these entries automatically. |
| Dictated text never reaches the cursor | **Accessibility** is missing — it is what lets the app type into another application. The text is put on the clipboard instead, so nothing is lost: paste it. The panel offers an **開啟設定 Open Settings** button, and both Settings pages show the same row under **權限 Permissions**. A grant made while the app is running is invisible to it, so relaunch afterwards. |
| ⎋ does not cancel a dictation | Use the **✕** on the panel, which always works. ⎋ is claimed only while a dictation is running, so if it is dead, another app owns that key. |
| Dictated text replaced my clipboard | Every dictation is also left on the clipboard after it is inserted, in case the cursor was in the wrong place. When you cancel after speaking, or start a meeting during a dictation, the raw transcript is put there instead. |
| The first start shows a download | The speech model for that language and tier is missing, about 650 MB. The app checks the files and fetches incomplete ones again. |
| Translation line empty | Apple needs a language pack for each pair and asks to download it once. Some languages, and everything translated by **Qwen**, show their translation after each sentence, not during it. Qwen takes a few seconds to load for the first one, and in very fast speech it may skip older lines. |
| Captions look garbled in noise | Heavy background music reduces recognition quality. For a quiet voice, raise the input gain in Settings. |
| Overlay blocks clicks | Click-through is on by default; check the **Click-through** toggle in Settings. |

---

## Privacy

Recording, recognition, translation, summaries and storage all happen **on this Mac**.
The network is used only to download models and Apple's language packs. Audio is never
written to disk.

**Transcripts add up.** Every meeting stays in
`~/Library/Application Support/FlowTranslate/meetings/` until you delete it, as plain
text that is not encrypted: anyone with access to your account can read it, and backups
include it. Delete single meetings in **History**. **Uninstall** deletes all of them, so
export what you want to keep first. Speech models in
`~/Library/Application Support/FluidAudio/` stay, because other apps may share them.

---

## Contributing

Contributions are welcome! Please read **[CONTRIBUTING.md](.github/CONTRIBUTING.md)** to
get set up, and note that your first pull request must agree to the
**[Contributor License Agreement](.github/CLA.md)** (a quick one-time step). The CLA lets
the project stay open while allowing the maintainer to offer future commercial
versions.

## License

Flow Translate's source code is released under the **[Apache License 2.0](LICENSE)**.

Third-party components keep their own licenses — notably **FluidAudio**
(Apache-2.0) and **MLX** (MIT). The AI models are downloaded at runtime (not
bundled in this repo) and stay under their own terms — **Nemotron** (NVIDIA's
model card) and **Qwen3-4B-Instruct** (Apache-2.0).

**"Flow Translate" — the name and logo — is a trademark of Tom Huang** and is
not covered by the code license: you're free to fork the code, but ship it under
a different name.

## Contact

- Developer: Tom Huang, Leo Tsai
- Email: huang1473690@gmail.com
