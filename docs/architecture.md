# Architecture

Zirmeto for iOS is a SwiftUI app over seven modules, the library targets of the one root Swift package
(`Package.swift`; the folders under `Packages/` have no manifest of their own), plus a Debug-only module of fakes. The
modules hold every rule that Android unit-tests, so `swift test`, run from the repository root, covers them on the
Mac. The app target only composes the packages,
adapts them to the device, and renders. [Differences from Android](differences.md) explains where the design departs from Android's and why.

## Modules

```
Zirmeto (app: composition, adapters, views) ───────────────┐      ZirmetoActivity (Live Activity widget)
  │            │              │                            │        │
  │            │              │                            │        └─ ZirmetoShared (activity attributes and
  │            │              │                            │           intents, compiled into both targets)
  ▼            ▼              ▼                            ▼
ZirmetoInference   ZirmetoAudio    ZirmetoEngineTesting (fakes of the ports; empty in Release)
  │ Parakeet, Whistle, │ CAF repair,    │
  │ Apple Speech, spk  │ libopus        │
  ├──▶ ZirmetoWhistle  │                │
  │      (CWhistleDSP) │                │
  ├──▶ ZirmetoSherpa   │                │
  ▼                    │                ▼
ZirmetoEngine ◀────────┼──────── stores, coordinators, screen models, ports
  │                    │
  ▼                    │
ZirmetoNotebook        │         model, pure rules, file formats
  │                    │
  ▼                    ▼
ZirmetoCore ─────────────────── the portable Ogg Opus document (read, verify, seal), over CZlib
```

Every arrow points at a dependency. The app imports the library modules it composes. `ZirmetoEngineTesting` is linked in every
build for the UI-test launches, and is empty in Release, where every source is compiled out.

| Module | What it holds |
|---|---|
| `ZirmetoCore` (`Sources/ZirmetoCore`) | The zirmeto-format document: Ogg Opus pages, the comment packet, verification, seal, relabel and retitle, `WordBodyBudget`, `SpeakerMerges`. It is tested against the format's conformance vectors. |
| `ZirmetoNotebook` | The note model (`Note`, versions, speakers, bookmarks, jobs) and every pure rule: search and previews, day groups, row statuses, the Note screen's modes and state, banners (`BannerKind`) and notice facts, progress tracking, checkpoints, recording policy, speaker naming and matching, trash arithmetic, and the text, subtitle and JSON exports. It also has the file formats: `NoteRepository`, `JobRepository`, `VoiceLibrary`, `SettingsKeys` and `DurableFile`. |
| `ZirmetoEngine` | The stateful parts, which work through ports: `NoteStore` and `JobStore` (actors), `LibraryStore`, `VoicesStore`, `SettingsStore`, the `TranscriptionCoordinator` and the `TranscriptionJob`, `RecordingController`, `PlaybackController`, `TrashService`, `NoticeCenter`, `ModelInstalls`, `ImportService` and `ExportService`, the screen models (`LibraryScreenModel`, `NoteScreenModel`, `NameSpeakerModel`, `RecordingScreenModel`, `SettingsModel`,
`ModelDownloadModel`, `LicensesModel`), navigation (`Route`, `ScreenStack`, `DeepLinks`) and `Startup`. |
| `ZirmetoEngineTesting` | Fakes of every port (`FakeTranscriber`, `FakeAnalyzer`, `FakeCapture`, `FakeClock`, …). Each source is under `#if DEBUG`, so a Release build links an empty module. |
| `ZirmetoInference` | The adapters to the recognition engines: `ParakeetTranscriber` (Parakeet Ultra over the `SpeechDecoding`/`SpeechDetecting` ports, on its own inference thread), `AppleSpeechTranscriber` (`SpeechAnalyzer`, iOS 26 and later only: the fallback where neither Whistle nor a verified Ultra can run), `UnavailableSpeechTranscriber` (its stand-in below iOS 26, which refuses every job) and `SpeakerAnalyzer` (Android's streaming Sortformer and CAM++ over the native runtime, from the pinned catalog through `PinnedModelInstaller`), with `ZstdDecompressor` for the diarizer's seekable Zstandard download. |
| `ZirmetoSherpa` | The only importer of the sherpa-onnx C API (`SherpaOnnxC`, iOS only: the release `v1.13.7-cassini-mobile.1`, or the local build with `ZIRMETO_SHERPA_LOCAL=1`): `ParakeetDecoder` and `SileroDetector`, which conform to ZirmetoEngine's ports, and `SherpaRuntime.speech`, the factory the app passes to `ParakeetTranscriber`. Without the runtime its objects throw `notLinked`. |
| `ZirmetoWhistle` | The lazy, private bundled Whistle/Needle C API wrapper over `CWhistleDSP` (linked lazily without loading a native framework at app launch) and its bundled resources. |
| `ZirmetoAudio` | Audio work that needs AVFoundation or libopus: inspection, CAF repair and Opus encode and decode (through `COpusBridge`). |
| `Zirmeto` (app) | `AppEnvironment`, `AppGraph` (which binds each screen model's `Ports` to the stores, e.g. `NoteScreens`), the `Router`, the adapters (`AVCaptureAdapter`, `AVPlaybackAdapter`, `ActivityKitAdapter`, `UNNotifier`, `UIKitBackgroundRunner`, …), the thin app stores (`ProcessingStore`, `RecordingStore`, `PlaybackStore`, `ImportStore`, `ExportStore`, `NoticesStore`), the views and the string catalogs. |

When checking a portable recording, `ZirmetoCore` feeds the Opus header and audio records to CryptoKit
in blocks of up to 8 KiB. It passes a larger record’s payload directly after its marker and length. The
verification still covers every packet in order, followed by the packet and sample counts.

After both headers, full scans and rewrites read file audio in 4 KiB blocks. A large request goes
straight to the stream if the block is empty. The file source owns any unread bytes, even if a
page is malformed. Each request still checks for cancellation. Header reads stay unbuffered.

## Layering

- **Ports.** `ZirmetoEngine/Ports` declares everything that touches the device: `Transcribing`, `SpeakerAnalyzing`,
  `AudioCapture`, `AudioPlayback`, `AudioProcessing`, `BackgroundRunner`, `LiveActivityPort`, `Notifier`,
  `StorageProbe`, `FileImporting`, `AppClock` and `TranscriptionJobRunning`. The engine depends only on these
  protocols. `ZirmetoInference` and the app's adapters implement them for the device (the app's
  `LocalAudioProcessing`, for one, does its work with `ZirmetoAudio`, which knows nothing of the engine), and
  `ZirmetoEngineTesting` implements them for tests.
- **Rules before effects.** A screen's logic is a pure reducer in ZirmetoNotebook (`NoteScreenState`,
  `SpeakerNaming`, `LibraryMapping`, `RecordingBanner`, …). Each reducer returns effects, and an engine screen model
  carries them out through its `Ports`, closures `AppGraph` binds to the stores (as `LibraryScreenModel.Ports` and
  `NoteScreenModel.Ports`), so `swift test` covers the effects too. A `TranscribeOutcome` becomes the model download
  screen or a refusal in one place (`TranscribeOutcome.followUp`). Views read observable state and send intents to
  their screen model; the Note screen's sheets (Speakers, Versions, Edit passage, Name a speaker) act through
  `NoteScreenModel`, so its read-only rule holds in each. Some views send their intent straight to the engine object
  whose rules it needs, with no screen model between: the player bar's transport to `PlaybackStore`, Recently Deleted's
  Restore to `TrashService`, Record and Import to the recorder and the importer, and Saved voices' rename and forget to
  `VoicesStore` after its `SavedVoicesScreen` reducer. No view changes a note or a file itself.
- **Composition.** `AppEnvironment` lists everything the app is built from: the root folder, the preferences, the
  clock, the locale and every adapter. `AppEnvironment.live()` is the device: it builds one `PinnedModels` (the model
  repository and `PinnedModelInstaller`) that `ParakeetTranscriber` and `SpeakerAnalyzer` share, so one install runs
  at a time. `uiTesting(arguments:)` (Debug only) gives a separate library, a clock fixed at Thursday 8 October 2026
  09:41 UTC, en_US formatting and fakes (`--parakeet` makes the fake transcriber stand for Ultra).
  `AppGraph` builds the stores from an environment and puts them into the SwiftUI environment. The hosted tests build
  the same graph over a temporary folder (`ZirmetoTests/TestGraph.swift`).

## State ownership and concurrency

The app is in Swift 6 language mode with strict concurrency.

- **Notes.** `NoteStore` (an actor) is where every note write meets. Engine writers (the job, the recorder, import,
  trash) call `NoteStore.mutate`. `LibraryStore` (main actor, `@Observable`) is the screens' mirror. Its `update` and
  `commit` apply a `@Sendable` change to the mirror at once, then send it to the actor as a `NoteEdit`. If nobody saved
  the note since the edit was made, the edit's result is written as the screens show it. Otherwise the change runs
  again on the stored note, so both writes survive. Every change sets only the fields its operation owns.
- **The queue.** `JobStore` (an actor) owns `jobs.json`. `TranscriptionCoordinator` (main actor) claims and drains
  jobs one at a time, inside a serial main-actor section that stands in for Android's queue `Mutex`. The
  `TranscriptionJob` runs off the main actor. Its events reach `JobProgress`, the one owner of the running job's
  progress, through one ordered consumer. The card, the rows and the system's progress all read `JobProgress`.
- **Voices.** `VoiceStore` (an actor) owns `PrivateVoices`. `VoicesStore` (main actor) plans each naming change as
  value `SpeakerChange`s. It writes the note first and then the voices, planned again on the actor, so overlapping
  writes keep each other.
- **Recording and playback.** `RecordingController` and `PlaybackController` (main actor) own the capture and the
  player through their ports. The adapters report device events (interruptions, route changes, levels) as async
  streams.
- **Off the main actor.** Search scans, import classification, document verification, checkpoint reads and Document
  info's file reads all run off the main actor, and their results are published back.

## Startup

`Startup` runs its hooks once, in fixed slots. A failing hook is reported, and the next slot still runs. Screens and
imports wait for `startup.ready()`.

1. `load`: the UI-test seed (Debug), then reading the notes, each `note.json` once, then the saved voices and the
   notice facts. Before the notes show, the directories whose `note.json` was missing or damaged are rebuilt from
   their audio.
2. `recover`: repairing captures that were live when Zirmeto closed (`CAFRepair`), sealing them plain or unplayable.
3. `reconcile`: bringing `jobs.json` in line with the notes. A job that was running is queued again, or paused by the
   system under a stored `system` hold. Notes that claimed a job they do not have are set back.
4. `voiceLinks`: deleting the voiceprints of notes that no longer exist.
5. `purge`: deleting notes whose 30 days in Recently Deleted are over (also on each activation).
6. `sweep`: removing `tmp/Exports`, stale `*.tmp` files and empty leftovers of crashed imports.

After these steps, the model status is refreshed in the background, and a notification tap that arrived during launch
is opened. The optional downloaded models (semantic search, titles, summaries) are then checked one after another on a
utility queue: their files are hashed once per process, and until that ends each reads as checking. Search stays
word-only and drafted titles stay, then `onModelReady` starts the indexing and the title refinement. The speech models
are checked before the notes load, since the queue, Record and imports choose a recognizer from them.

## Persistence

Everything lives under Application Support/Zirmeto, which has protection until the first unlock, so a recording
continues after the screen locks.

```
<root>/
  jobs.json                     the queue ({version, jobs} in seq order)
  PrivateVoices/                saved voices and each note's prints (excluded from backup)
  <note id>/
    note.json                   the note (schema 2): title, transcript passages and versions, speakers, bookmarks, ...
    capture.caf | audio.m4a     the recording (PCM while capturing, M4A after Stop)
    source.<ext>                an imported file; document.opus for an imported Zirmeto document
    playback.caf                the decoded copy of imported Opus
    provenance.json             each on-device run's record, oldest first
    work/checkpoint.json(.bak)  saved progress of a stopped or interrupted transcription
    work/clips.pcm              the voice clips of a streaming run (up to 45 s per speaker), counted by the checkpoint
    work/recorded-speakers.plist  the speakers heard so far of a Cohere recording, for the speaker step after Stop
    work/names.json             the draft's speaker names (Android's format), while the job runs or is paused
```

Every metadata file is written through `DurableFile`. It writes a temporary file, flushes it with `F_FULLFSYNC`,
renames it into place and flushes the directory. A `note.json` that cannot be decoded is kept as
`note.json.corrupt-<ms>`, and its audio becomes a recovered note. A file from a newer Zirmeto is left alone, and that
note is counted as unreadable. A permanent delete renames the note's folder to `<id>.purging` before removing it.
Preferences are in `UserDefaults`, under Android's key names (`SettingsKeys`).

When importing or exporting a portable transcript, `ZirmetoCore` checks each JSON number and keeps the original
spelling. It recognizes unsigned decimal integers without leading zeros directly, including zero itself. It reuses
the same two regular expressions for other numbers and four-digit Unicode escapes across the document. Reading
a word still checks that both times are integers in range and that the end is at least the start.

## Transcription: queue and checkpoint lifecycle

1. **Enqueue.** A Transcribe (from a screen, or the hand-off after a recording or an import) passes `EnqueueRules`
   (refusals: no note, trashed, recording, unknown format, unplayable, queue unavailable) and the consent check.
   Without consent, the model download screen opens. With consent, the job is written to `jobs.json` as `queued`, in
   `seq` order.
2. **Drain.** The coordinator claims the next queued job unless the queue is held. Before the first claim it asks for
   background time: `BGContinuedProcessingTask` when Zirmeto is on screen on iOS 26 or later, else (and always on
   iOS 18, `PlatformFacts.continuedProcessing`) `beginBackgroundTask`. The job runs
   only once that time is held.
3. **Run.** `TranscriptionJob` reads any checkpoint (`NoteWorkFolders`), checks it against the audio's `length:mtime`
   signature and the language, and resumes from it. It feeds the recognizer, writes a checkpoint every
   30 s of finalized audio (at most every 10 s of running time), then saves the words to `note.json`. The speaker
   step depends on the recognizer: a Parakeet run tells each window's speakers apart as it decodes
   (`WindowSpeakers`: streaming Sortformer, then CAM++ prints of the voice clips after the words), with the draft's
   names in `work/names.json` (`DraftNamesStore`, live voice matching after each window); a Cohere run, an Apple Speech
   run and a speakers-only job stream the whole file through the same `WindowSpeakers` after the words. On the GPU
   Cohere decodes each passage while the rest of the recording is still scanned (`ScanThread`). Each passage's words
   go to the draft as they are placed (`TranscriptionEvent.passages`), and into a checkpoint only once all are done.
   When Cohere decodes on the GPU and the phone has room for both (`SpeakersBesideWords`), the diarizer already
   hears the file while the words are decoded. The words are saved without waiting for it, and only the voice clips, the prints and
   the labels are left for afterwards. Whole-file analysis uses the words only to select voice clips. For those clips,
   `SpeakerWindowWords` keeps the earliest start and latest end of each passage so a window can skip unrelated words.
   It visits the rest in document order, including words that overlap two windows and words whose times go backwards.
   Without a voiceprint model it skips the word selection. The job closes naming,
   puts the speakers and the draft's names into the note, and writes the provenance record.
4. **Stop and keep progress, or iOS taking the time back.** The job pauses with its checkpoint saved, and the row
   becomes `paused` (`user` or `system`). A `system` pause holds the queue until the user continues. Resume claims the
   job again from its checkpoint.
5. **End.** A finished job removes its row and its `work/`. A failed job stays as `failed` with its failure code until
   it is retried or dismissed. `LONG` and Start over discard the checkpoint, and `CHECKPOINT_MISMATCH` keeps it until
   Start over.
6. **Launch.** `reconcile` treats a job left `running` as interrupted (queued again with its checkpoint), or as paused
   by the system when a `system` hold is stored. Recently Deleted notes never count as waiting. A trash that was cut
   short is finished.

## Recording lifecycle

The note is created before capture begins, as a live note pointing at `capture.caf`. The controller watches storage
(the 200 MiB floor plus the room the finish needs) and the session's interruptions and route changes. It pauses on a
call or a lost input and never resumes by itself. Stop seals the note (plain, duration, title) and opens it. The
waveform, the M4A compression and the hand-off to the queue follow. The CAF is removed only once `note.json` points at
the M4A. If compression fails, the CAF stays the recording. The Live Activity mirrors the state, and its intents
carry the note id. At launch, `recover` repairs whatever was live.

## Playback

`PlaybackController` owns one `AVAudioPlayer` (through `AVPlaybackAdapter`) for the Note screen that shows the note.
It ticks every 150 ms, saves the position every 5 s while playing, and makes a final save on pause, on leave, at the
end of the file and when the app goes to the background. `MPRemoteCommandCenter` gives the lock screen and headphone
controls. Starting a recording closes the player.

## Build

`project.yml` (XcodeGen) defines the app, the `ZirmetoActivity` extension, the hosted tests and the UI tests. The
packages come from the root `Package.swift`. `Package.resolved` pins Zstandard and swift-opus. `scripts/test.sh`
builds once into `DerivedData.noindex` and runs the tiers. [Validation](validation.md) describes them.
