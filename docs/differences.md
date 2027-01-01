# Differences from Android

Zirmeto for iOS is a port of [Zirmeto for Android](https://github.com/codemyriad/zirmeto-android/tree/rebuild)
(branch `rebuild`). It keeps Android's behaviour and copy and ports its tests (each marked `// ports:
<AndroidTest>#<name>`). Where the two disagree, Android's behaviour wins, unless the difference is an iOS-only extra or
a platform constraint. This page lists every difference that remains and the reason for it. The
[README](../README.md#differences-from-android) has a summary.

The sections follow the areas of the app: engines and thresholds, the storage model, recording, transcription, the
iOS extras and the platform. [Android tests without an iOS port](#android-tests-without-an-ios-port) lists the tests
that were not ported, with the reason for each.

## Cross-app transcription parity (D-1356)

iOS vendors the shared Wave 0 transcription parity vectors from `codemyriad/cassini-ux` (`vectors/transcription-parity/`) under `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/transcription-parity/`, verified by `TranscriptionParityVectorTests`. Aligned in D-1356:
- **Whistle segment-end clamp:** both `WhistleTranscriber` (post-Stop) and `CAFPrefixPrecomputer` (head-start) clamp decoded word timestamps to `[offset, segmentEnd]` (matching `HEAD-START-TRANSCRIPTION.md` §4.4), verified directly by `HeadStartPrecomputeTests.whistleSegmentEndClampAppliesInBothPostStopAndHeadStartPaths`.
- **Parakeet D16 speech-bearing scalars (`Transcript.isLetterOrDigit`):** counts all Unicode letters (`L*`) and all Unicode numbers (`N*`: `Nd`, `Nl`, `No` such as `²`, `½`, `Ⅷ`), matching `TRANSCRIPTION-PARITY.md` §3.2 and Android `#294` (`TokenWords.speechBearing`).
- **Parakeet window merge (`SeamMerge.merge`):** `SeamMerge.merge` requires temporal overlap (`requireTemporalOverlap: true` in `confidentMatches`) for lone matches and orders tied start times by `(startMs, endMs, offset)` (matching Android `#294` and `TRANSCRIPTION-PARITY.md` §3.2), verified against `parakeet-policy-vectors.json` `windowOverlapCases`.
- **D47 write-time quote pairing across all recognizers:** `CohereFinal.normalizeQuotes` runs in the shared `TranscriptionJob` / `Note.applySpeakerAnalysis` write path after speaker attribution and merges for Whistle, Parakeet, and Cohere (matching Android `#294`), pairing straight double quotes within consecutive speaker runs and dropping items left empty after stripping an orphan quote.
- **Cohere placement and cache crash tail:** `CohereFinal.placeWords` floors starts at `0` and clamps to `audioEndMs` (including when `audioEndMs` precedes segment start, matching `reference.py` and Android `TrackPlacement.placeWords`), and `CohereDiskRawCache.append` repairs truncated last lines without recreating deleted note directories.

Remaining cross-app deltas (matching merged Android `#294`):
- **Forced-cut splice (`SeamMerge.splice`, Stage 3b):** Both iOS and Android keep `SeamMerge.splice`'s forced-cut anchor policy on 28 s phone Parakeet windows (`IncrementalTranscript`) and `DecodeSession.speech` forced cuts, accepting a lone aligned pair when `confidentMatches` is empty to protect against real-device 220–300 ms single-word decode shifts (with the documented trade-off that a quick non-overlapping repetition or one-sided interior word at a forced cut can collapse or be skipped). **Known iOS-vs-Android difference (`D-1366`):** iOS passes `requireTemporalOverlap: false` into `confidentMatches` for `splice` (and `requireTemporalOverlap: true` only for `merge`) so a closer non-overlapping anchor (`"stop"` in `"do not stop"`) is not rejected in favor of an earlier anchor (`"do"`), whereas Android `#294` applies the temporal-overlap guard in `splice` too (`D-1366` tracks aligning Android's `splice` to preserve `"do not stop"`).
- **Whistle placement & `rawCache` vectors (`whistle-policy-vectors.json`):** `TranscriptionParityVectorTests` runs the cold placement vectors against the shared `CohereFinal.placeWords` / `presentWords` / `FrameMask` helpers, while the real `WhistleTranscriber` + `CAFPrefixPrecomputer` segment-end clamp is verified directly by `HeadStartPrecomputeTests.whistleSegmentEndClampAppliesInBothPostStopAndHeadStartPaths`. The `rawCache` warm/stale/malformed JSONL cache vector sub-cases remain an open iOS delta because iOS stores head-start checkpoints in `CheckpointState` (`work/checkpoint.json`) rather than `recognition-cache-v2.jsonl` (same as Android `#294`).
- **D56 silent-track exclusion (`silentTracks`):** not wired on iOS (same as Android `#294`); a phone recording has a single microphone track.
- **Parakeet `SpeechFeed` / `WordGate` and Whistle/Parakeet language labeling:** Parakeet still runs `SpeechFeed` (threshold 0.30) + `WordGate` over 28 s windows, and only Cohere runs `lid.176.ftz` (same as Android `#294`).

## Search date filters (D14 parity)

iOS follows the Mac and GNOME D14 date menu while searching: Any date, Today, Past 7 days and Past 30 days.
The constrained ranges start at local midnight (today, six days ago or 29 days ago) and end just before tomorrow;
calendar arithmetic preserves daylight-saving boundaries. They combine with the text query and Starred using AND.
Where DST skips midnight (America/Santiago, America/Havana) a day starts at 01:00 and the ranges still start and end
at each day's real start. A search left open redraws when the local day changes (midnight while the app is open, or
the next activation), so Today never keeps yesterday's results; a time zone change keeps the launch zone until Zirmeto
is launched again. Clearing Search resets the transient date choice; it is not saved with scene state. Dates follow
the stored Library date (`Note.createdAt`); an imported document without a recorded date already uses its import date on mobile,
whereas desktop can retain an unknown date. Android currently has no date
filter, so this is an iOS extra adopting the recorded shared decision. Named-speaker and Recorded by me filters
remain absent on iOS. Copy is pinned in [shared-strings-pin.md](shared-strings-pin.md).

## Markdown export (D50.2 / D50.3 parity)

Markdown joins the existing mobile transcript formats. It matches Android's S-5 layout over the shared D84
paragraphs and inline replies, with speaking speakers in first-speaking order. Headings and date words follow the
app language (English uses en-GB); time cycle and numeric formatting follow the formatting locale. Stored names,
words and notes stay as stored, with S-5 escaping and whitespace normalization.

Only the portable manifest's `x["gocassini.com"].notes` supplies personal notes; iOS bookmarks are separate. For an
imported document, Markdown reads only headers off the UI actor, without rescanning audio or changing its trust.
The selected transcript version supplies its own words, names and bounded-end flag. Markdown filenames follow
S-5's 120-code-point/230-UTF-8-byte limit and hyphen replacement; other mobile formats retain their filename rules.
Each export gets a unique temporary folder; the destination share provider handles filename collisions.

The byte-exact S-5 cases, D84 row tests and catalog selection are pinned to cassini-ux in
`Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/markdown/UPSTREAM.json` with byte-identical fixture content to Android. Markdown dates use D95 meeting time: a known instant is formatted,
a local-only label stays as written, and unknown dates contribute only the duration, never the seal/import date.

## First-run hero and backup-gated privacy copy (Wave 5, D-974, D98)

An empty Library shows the shared Wave 5 first-run hero (`FirstRunHeroView`, `HeroWave`) instead of the `LIB_EMPTY`
banner: `"Every word written down."` over dimmed `"None of it uploaded."`, a decorative wave of square `4 pt` `accent`
bars fading toward the trailing edge (mirrored in RTL), the how-to line, and a backup-gated privacy line, while Record
and Import audio stay in the bottom bar.

Because `NoteRepository` lives in `Application Support/Zirmeto` without `NSURLIsExcludedFromBackupKey`, OS backups and
Quick Start device migration are enabled by default on iOS today, so the hero pairs `"None of it uploaded."` with
`"(except for encrypted cloud backup)"` (spoken as `firstRun.hero.subtitlePhoneNote`) and shows
`privacy.onDevice.{iphone,ipad}.withBackup`. When the library root is marked `isExcludedFromBackup = true` (Wave 6),
the qualifier hides and the privacy line switches to `privacy.onDevice.{iphone,ipad}.backupExcluded`. Unlike Android's
phone-only state (`privacy.onDevice.phone`), iOS never claims `"The audio never leaves it."`, because
`NSURLIsExcludedFromBackupKey` is backup guidance and Quick Start device-to-device migration may still copy local app
storage (`PARITY.md`, `D98`). Settings' On-device models footer likewise states `"Transcription runs on this device."`
without claiming backed-up audio never leaves the device. Browser Companion is desktop-only (`n/a` on iOS and Android).

## Engines and thresholds

### Speech recognition

- **Engine.** Both apps run Parakeet Ultra INT8 over 28 s windows. iOS's `ParakeetTranscriber` (ZirmetoInference)
  is Android's `IncrementalRecognizer`: the file read as 16 kHz mono floats through `AVAudioConverter` (channels
  averaged), `IncrementalTranscript` windows, each window decoded by `ParakeetDecode` (Android's
  `Parakeet.transcribeWithDecoder`) with `DecodePolicy.wholeSpans` and SPEECH cutting when Silero VAD is installed,
  QUIET otherwise. The native recognizer and detector are ZirmetoSherpa's `ParakeetDecoder` and `SileroDetector` over
  sherpa-onnx's C API, behind the `SpeechDecoding`/`SpeechDetecting` ports, so the transcriber and the job are tested
  on the host with fakes. Decodes run on one dedicated thread at `.userInitiated` (`InferenceThread`); the recognizer
  is made with the first window and released when the words step ends, before the speaker step loads its models.
  Differences:
  - **Apple Speech fallback (decision D2, iOS 26 and later only).** `SpeechAnalyzer` exists only from iOS 26. On
    iOS 18 the Apple slot holds `UnavailableSpeechTranscriber`, which refuses every job, Settings shows no speech
    language, and a device where Whistle cannot run is offered the Parakeet download if it can hold Ultra, as on
    Android, else it cannot transcribe (`SpeechModelPolicy.recognizer(preference:platform:)`,
    [iOS 18](ios18.md)). Wherever this page says "Apple Speech devices" or "devices that keep Apple Speech", it means
    devices on iOS 26 or later. Since D78, Whistle comes first and Apple Speech is the fallback only where neither
    Whistle nor a verified Parakeet can run. On iOS 26 such a device keeps Apple's `SpeechAnalyzer` /
    `SpeechTranscriber` (`AppleSpeechTranscriber`), with the speech language setting and its failure codes; so would a
    build without the native runtime, which every iOS build now links. `AppEnvironment` asks the pure
    `SpeechCapability.choose(linked:capable:)` once at launch, whether or not Ultra is installed: a job downloads it
    with consent, as on Android. The capability rule is at least 3.25 GiB of reported physical memory: every 4 GB device
    (they report 3665 to 3854 MiB) and no 3 GB one. It was measured on an iPhone 11, 12 and 13 and a 2022 iPad on
    2026-11-11; no 3 GB device and no A12 device has run Parakeet. Android asks for 4,000,000,000 bytes, which the
    4 GB iPhone 12 and 13 do not report. On the Apple path the file goes to the
    analyzer one second at a time from the resume point; a "window" is one finalized result, and a final result
    without words counts as an empty finalized segment so silences still advance `doneMs`. Its block size and resume
    point live in `AppleSpeechWindows` (iOS-only `AppleSpeechWindowsTests`).
  - **Memory.** Before the model loads and before each window the transcriber checks `os_proc_available_memory()`
    against `ParakeetMemory` (1450 MiB before the load, 400 MiB before a later window; on the 4 GB devices a run took 1250 to
    1335 MiB from before the load until its memory stopped growing, up to 340 MiB of it after the first window) and
    fails with `MEMORY` instead of being ended by iOS. A Parakeet run that fails so, or with `MODEL` because the
    recognizer could not be loaded, is not left failed when Whistle can run and the run left nothing behind: the coordinator puts the job back at the
    front of the queue for Whistle (`RecognizerFallback`, `SpeechFallback`). A run whose `work/` holds a checkpoint or
    draft speaker names, merges or matches (`JobCheckpoints.holdsDraft`) fails as on Android and keeps them, because
    Whistle cannot continue Parakeet's progress and the names live beside it; Try again continues with Parakeet.
    Nothing is deleted. A job that was asked to stop is not handed over, and a stop that arrives during the
    hand-over undoes it: the job fails with its own failure and no Whistle run starts. The recording, the note's
    earlier transcript and the model chosen in Settings are not touched, and a Whistle run that fails stays failed.
    The note stores why (`Note.fallbackFailure`), and once Whistle's transcript is there the Note screen says
    "Parakeet Ultra couldn’t run on this device for this recording, so Whistle transcribed it." (cassini-ux
    `models.parakeetUltra.noteFallback`), also after a relaunch, through a pause and Resume of the Whistle run and
    through a later Identify speakers; a failed Whistle run or a new transcription of the note ends it.
    A job stored before jobs named their recognizer keeps the device's choice under the old 5 GiB limit
    (`SpeechCapability.legacyJobsAreParakeets`), so on a 4 GB device it resumes with the recognizer that made its
    checkpoint. iOS only. Android pauses with
    `MEMORY` on a Java `OutOfMemoryError`, which iOS cannot catch.
  - **Cancellation** stops before the next native call: a flag the decoder checks before each recognizer call, set by
    the task's cancellation handler (Android interrupts the thread). It ends `CANCELLED`, or paused when a pause asked
    for it. A recognizer failure is the `JobFailure` itself (`TIMINGS`, `MODEL`, `MEMORY`).
  - **Models.** The transcriber asks the installer for SPEECH when Ultra is missing (with consent) and, online, when
    only the detector is missing (`ParakeetModels.request`, Android's `installModels`). Before any native object is
    made, Ultra's revision directory must be complete, else `MODEL`.
  - **Check before the first load (D16 §4, iOS first).** Before the first load in each session every file of Ultra and
    of the detector is hashed against its pins (`ModelVerifier`) on the inference thread, stopped by the run's cancel
    flag, while the job shows the Preparing stage. A detector that fails is removed and the run cuts at quiet points;
    an Ultra that fails is removed and the run fails with `VERIFY`; the next run downloads it again through the shared
    installer, as a missing model, with consent
    (`ParakeetTranscriberTests.aModelThatFailedItsCheckIsDownloadedAgainByTheNextRun`). D16 §6's copy and
    older fallback copy is superseded by D78's live Whistle/verified-Parakeet choice. Android has no such check
    yet. A resumed run whose detector is removed between its windows cuts the rest at quiet points, as it already did
    when the detector was installed between runs, and its `x-segmentation` names quiet points for the whole
    transcript: the checkpoint does not record how its earlier windows were cut (nor does Android's).
  - **Language.** Parakeet takes none: its jobs and checkpoints carry `""`. Its words are written, and their body
    counted at every window, with `und` (see "Transcript language" below). Android counts its decoded windows with
    `""` and stamps `und` only on the finished transcript, so iOS's per-window check is 17 bytes stricter.
  - **DC-robust speech detection (D26.1, ahead of Android).** Silero has no DC handling of its own, and a microphone
    with an ADC offset changes what it finds. The detector hears the track through `SpeechInputFilter`: WebRTC APM's
    2nd-order Butterworth 100 Hz high-pass (`silero-input-hpf-butter2-100hz-v1`), with the spec's exact binary64
    coefficients, scalar Double arithmetic and the denormal guard. `ParakeetTranscriber` filters the samples once as it
    reads them (`SpeechInput`), so the filter's state runs on across the 28 s windows and their 2 s overlap is
    filtered once. A resumed run starts the filter from zero at its restored window. The spec allows that: no priming,
    and zero-state steps never made a segment. The recognizer, the word gate, the speakers' input and the recording
    stay raw. On the shared vector `dc-quiet-jfk-v1`, at iOS's 0.18 threshold, the offset makes Silero find spans the
    control does not have; the desktop's 0.5 finds none. Filtered, the vector's spans equal the control's
    (`ZirmetoTests/DCVectorTests`). Parakeet hears no words at that vector's level (34 LSB) even without an offset. At
    the failing microphone's own level (JFK at 1/8 over the same offset), the filtered spans and Parakeet's words equal
    those without the offset. Android has not landed D26.1 yet; its section of the spec asks for the same filter.
    The provenance's segmentation text stays Android's word for word, and changes with Android's when it lands D26.1.
    iOS has no structured field for the stage: every provenance field is one of the format's. The stage's name lives
    in `SpeechInputFilter.stage`.
- **Decode rules.** Android's pure decode rules are ported one to one into
  ZirmetoNotebook/Transcription with the same constants and algorithms: `SpeechWindows` (`DecodePolicy`, quiet
  pieces, split, fixed, padding, windows), `DecodeSession`, `WordGate`, `SeamMerge`, `IncrementalTranscript`,
  `SpeechFeed`, `TokenWords`, `ProcessingSpeed`, `ParakeetDecode`, and the cutting provenance strings
  (`DecodeCutting`, Android's `Parakeet.Cutting`). The differences are of naming and platform only:
  - Android's `TimedWord` (a word with its extension cap) is ZirmetoCore's `DecodedWord`, because the note model
    already has a `TimedWord`. `Span`, `Window` and `Chunk` are `SampleSpan`, `DecodeWindow` and `DecodeChunk`, so
    they do not clash with the standard library's `Span` or SwiftUI. Constants are lower camel case
    (`MAX_SAFE_MS` is `maxSafeMs`); `DecodeConstantsTests` pins each to Android's value.
  - Cancellation is the task's (`Task.checkCancellation()`, `CancellationError`) where Android checks the thread's
    interrupt flag and throws `CANCELLED`.
  - `SpeechFeed.scan` does not resample. iOS reads every recording at 16 kHz through `AVAudioConverter`, so a 16 kHz
    recording is its own copy and any other rate passes its 16 kHz copy (`copy16k`). Android's windowed-sinc
    `resampleTo16k` and `StreamingResampler` (`ResamplerTest`) are not ported.
  - `IncrementalTranscript(restored:)` throws `IncrementalState.Invalid` for a state no run could have saved, where
    Android's `require` throws: the state comes from a checkpoint on disk.
  - `TokenWords` throws `JobFailure.timings` (`JobFailure` is an `Error` on iOS) where Android throws `TIMINGS`.
  - `LongRunMeasurementTests#checkpointPathOfATenHourRun` measures iOS's own checkpoint path (the typed recognizer
    state and `CheckpointState.encoded()` of segments) instead of Android's three word-log variants, because iOS has
    no word log. `ZIRMETO_MEASURE_HOURS` shortens it.
- **Speech language.** On Apple Speech devices iOS asks for a speech language in Settings, because Apple's models are
  per language ("· Installed" marks the ones on the device). Parakeet devices have no such picker: Parakeet recognises
  any language on its own, as Android does. A language that Apple does not offer counts as nothing to download, and the
  job fails with `UNSUPPORTED_LANGUAGE` rather than waiting for a consent that cannot help. `UNSUPPORTED_LANGUAGE` and
  `RESERVATION_LIMIT` (Apple's speech assets) are failure codes that exist only on iOS. So that nobody transcribes in
  the wrong language unawares, the consent screen on those devices names the language and where it is set (D59 (2)):
  "Zirmeto recognises speech in Italian (Italy). To transcribe another language, change it in Settings › Speech
  language." It is not shown for Identify speakers, which recognises no speech. iOS has no first-run screen, so the
  consent screen at the first transcription is the only place it appears.
- **Sizes.** Every size on the model download screen and the On-device models rows follows the shared rule of
  `ux-draft/format-vectors.json` (`sizeRule`, v4: MB rounded half up, GB with one decimal from 1000 MB, KB below 1 MB;
  `SizeText`, tested with the vectors), so Ultra's download reads "443 MB" as D4 and D16 write it. Android still
  rounds to tens from 100 MiB (`ModelCatalog.mebibytes`: 440, 1230) and should adopt the rule. The speech part shows
  Ultra's download alone, **443 MB**, as D16's model rows do: its speech detector (458 KB) has no row of its own, is
  installed with it and counts in the free space. Android sums every model of the part
  (`part.models.sumOf { downloadBytes }`), which its rounding to tens hides (440 either way). The speakers row is the
  diarizer and CAM++, 62 + 26 MB, shown as 88 MB (iOS shows them as one row). On a Parakeet device the consent screen
  lists each missing part with its size and the body quotes their total ("Zirmeto needs a one-time download of about
  **531 MB**", the figure in bold and kept on one line, as Android's), and Settings shows the speech row as "INT8 · 443
  MB" (Android's copy). The free space is the whole install's `ModelPlan` figure, about 1231 MiB, shown as "1.2 GB" by
  the rule. The banners'
  "N MB" figures (download progress, DL_NO_SPACE) keep their earlier rounding.
- **Speech model size on Apple Speech devices.** iOS does not report the size of Apple's speech assets before they are
  downloaded. On a device that keeps Apple Speech, Settings shows "Managed by iOS" instead of a size, and "Not
  available" when Apple has no model for the language or the device. The model download screen lists the speech part
  without a size and its body without a total. Its free-space check and the "Needs about N free" figure use an
  estimate per part: 512 MiB for the speech model (`ModelDownloadPlan.speechInstallBytes`) and the pinned files plus
  32 MiB for the speaker models. DL_NO_SPACE quotes the plan's figure (on a Parakeet device, the speech install's
  `ModelPlan` figure). When there is no figure, its body reads "Free some space and try again." and never "0 MB".
- **Download progress.** Apple's assets report only a fraction, not bytes. `DownloadProgress`
  therefore carries per-mille counts, and the download banner has no byte counts. Apple install errors map to
  `NO_CONNECTION` (URL connectivity errors), `NOT_ENOUGH_STORAGE` (out of space) or `INSTALL`. Apple gives no
  "free about N MB" figure for its own downloads.
- **Native runtime.** Every iOS build links the same sherpa-onnx fork commit as Android, codemyriad `0c2ee3f` (D16
  §1), against the same ONNX Runtime (1.27.1), as static xcframeworks with only the C API and no TTS, from the fork's
  release `v1.13.7-cassini-mobile.1` (`Package.swift` binary targets; `scripts/build-sherpa-xcframework.sh` rebuilds
  the same bytes, and `ZIRMETO_SHERPA_LOCAL=1` links that local build; Android's AAR from the same release keeps its
  JNI layer). Speaker diarization is on in
  both, and both apply Android's `scripts/streaming-diarization.patch` (Sortformer's incremental mode). That patch adds
  its entry points only to JNI and Kotlin, so iOS adds a second, iOS-only patch,
  `scripts/streaming-diarization-c-api.patch`, with the same three calls in the C API
  (`SherpaOnnxOfflineSpeakerDiarizationProcessStreamingChunk`, `…SaveStreamingState` with
  `…DestroyStreamingState`, and `…RestoreStreamingState`, which rejects more than 200000 floats as the JNI does).
  Android builds arm64-v8a and x86_64; iOS builds the device (`ios-arm64`) and the Apple-silicon simulator
  (`ios-arm64-simulator`) only, so there is no x86_64 simulator slice. Android's goldens come from the x86_64 emulator; the arm64 simulator, decoding FLEURS-it short whole without
  the 500 ms tail, gives "4.892" where the golden has "4892" and otherwise matches it word for word (with the tail it
  also gives "raggiun" for "raggiunge"; the goldens decode VAD spans, which the spike does not), so iOS will keep
  goldens of its own.
- **Pinned model downloads (D4, D16, D53.1).** `ZirmetoEngine/Models` ports Android's
  `ModelCatalog`, `ModelPart` rules, `ModelPlan`, `RedirectPolicy`, `ArtifactFetcher`, `DistManifest`,
  `ModelInstaller`, `ModelRepository` and `ModelInstallOwner` (as `PinnedModelInstaller`) with the same dist pins
  (`parakeet-ultra-0.6b-int8`, `silero-vad`, `nemotron-3-diarization-int8`, `campplus-voxceleb-16k`, each by
  `(id, source_sha256)` with both SHA-256 values of every file), URLs, figures (440 + 62 + 26 = 528 MiB, about
  1230 MiB free: every installed file plus the largest single download, the 431 MiB encoder, because the files install
  one at a time and each `.zst` goes once its file is in place) and tests. Every model comes from `dist.gocassini.com`
  only, through its manifest; Hugging Face and GitHub are gone from the catalog and the allow-list. The app builds
  one repository and one `PinnedModelInstaller` (`PinnedModels`) and installs Ultra with its speech detector, and
  Android's speaker models (Nemotron Sortformer and CAM++), through it, so a job that joins the standalone download
  fetches each file once. The standalone speech download (Settings, the model download screen) shows Downloading,
  then Checking files; its Cancel is described under "Cancel during a job's download". On devices that keep Apple Speech
  because they cannot hold Ultra (a platform constraint), the Model download screen shows `ModelDownloadPlan`'s
  estimate for the speech part. The differences that remain:
  - **Layout without a marker.** Android keeps a `verified` marker holding the source hash in
    `models/<id>/<source_sha256>/`. iOS collects a model's files and the host's `NOTICE.txt` in
    `models/<id>/.<source_sha256>.staging/` (which keeps `.part` files and checked files across failures and app
    kills), writes it through (`F_FULLFSYNC`) and renames it into place (`RENAME_EXCL`), then writes the parent through,
    as the desktop does; the directory's name is the pin. A model is ready when its revision directory has every file
    at its pinned size and a `NOTICE.txt`. A revision that is there but incomplete, or fails its check, is retired by
    renaming it to `.remove-<UUID>` before it is deleted. The root stays `Application Support/ZirmetoModels` (not the
    desktop's `…/Zirmeto/models`): `Application Support/Zirmeto` holds the backed-up note folders. Directories of earlier
    development builds (`parakeet-ultra/`, `vad/`, `speaker-models/`), other revisions and retired revisions are deleted
    at launch (`ModelRepository.prune`, D51: nothing is migrated).
  - **Manifest checks.** Both apps read the live manifest before a download and take only the pinned row, checking
    every artifact entry against the pins. iOS also requires the manifest's `base_url`, each entry's URL to be
    `base_url/key`, `encoding` `zstd-seekable` and `format_version` `0.1.0`. A missing or contradicted pin is iOS's own
    failure, `DOWNLOAD_PIN_UNAVAILABLE`: the banner "Model not available" says to update Zirmeto and has no Retry
    (Android reports `VERIFY`, File check failed, with Download again). A manifest longer than 1 MiB, sent or
    announced, is refused the same way. The On-device models row of that part keeps Android's single failed status
    ("Download failed — tries again next time", which opens the model download): the next install, by a job or the
    row, reads the manifest again (one small request) and fetches nothing unless the host offers the pin again, so a
    pin restored on the host needs no update. An unreachable manifest is a download error (`NO_CONNECTION` or
    `INTERRUPTED`), and kept parts stay.
  - **NOTICE.txt** is downloaded from the host into each installed revision, as the desktop does, and About › Model
    notices shows it from an installed revision (the newest). Android bundles a pinned copy instead.
  - **Resume.** Both resume a part with `Range: bytes=<length>-`, restart from zero on any `200` to a resumed request,
    whatever its entity tag (the size and SHA-256 checks decide), and delete the part on a `416`, so a proxy that strips
    entity tags cannot make every retry fail the same way. iOS also sends `Accept-Encoding: identity` and
    `If-Range: "<compressed sha256>"` (Android sends only `Range`), and adds two checks: a `206` must carry that tag,
    else it fails as a download error and deletes the part (Android takes any `206` whose `Content-Range` fits); an
    answer with a `Content-Encoding` fails as a download error and keeps the part. Parts are named after the compressed
    SHA-256 (`<sha256>.part`), so a part only ever resumes the file it is a prefix of. A cancel while a checked `.zst`
    is decompressed keeps the `.zst`; it is deleted only once its file is in place, a retry neither downloads it again
    nor counts it in the free-space check, and a retry that finds the file in place deletes a `.zst` an app kill left
    beside it. A full disk while decompressing fails with `NOT_ENOUGH_STORAGE` and another local write failure with
    `INSTALL`, not File check failed (`VERIFY` is kept for a stream the decoder refuses). Each decompressed file is
    written through before its rename. Files already checked in the staging directory are hashed again on a retry rather
    than downloaded.
  - **Progress.** Within a model only the last file's check reports as Checking files; the checks of the files before
    it keep the progress at their end as downloading, so the status does not alternate for each file.
  - **Provenance** names Ultra `parakeet-ultra-0.6b-int8@<source_sha256>` (D16 §5); Android still writes
    `moondream/parakeet-ultra INT8`. The revision and the checkpoint model are the source SHA-256 on both.
  - **Transport.** `ArtifactFetcher` talks to an `HTTPTransport` port. The app's adapter, `URLSessionTransport`, is
    a data-task `URLSession` whose delegate refuses every redirect, so `RedirectPolicy` decides each hop as
    `HttpURLConnection` with `instanceFollowRedirects = false` does on Android. It asks for `Accept-Encoding:
    identity`, so the byte counts are the file's. A background `URLSession` is not used: it follows redirects itself
    and hides the Range answers.
  - **Cancellation** is Swift task cancellation, checked between blocks where Android checks the thread's interrupt.
  - **Network check.** iOS has no `NET_CAPABILITY_VALIDATED`; `NetworkPath` reads `NWPathMonitor` (satisfied, and
    whether the path is expensive or constrained). Like Android, the consent screen has no mobile-data note.
  - **A full disk** during a download is `NOT_ENOUGH_STORAGE`, as iOS reports it as its own error. Android reads it
    as an I/O error (`INTERRUPTED`). Both check the free space before the first byte.
  - **Stopped by the system.** The installer has no `startDownload`/`stopDownloads()`: the standalone download is
    `ModelInstalls`, one more caller of the installer, and the end of its `BGContinuedProcessingTask` (iOS 26; on
    iOS 18 the end of its finite background time; Android's foreground-service time-out) stops its own wait and shows
    "Download stopped" there. The ported
    `ModelInstallOwnerTest` cases start that caller with `install`.
  - **Compressed downloads.** Every model file is seekable Zstandard, which Apple's Compression framework does not read.
    `ArtifactFetcher.fetchCompressed` takes a `Decompressing` port, which the app fills with `ZstdDecompressor`
    (ZirmetoInference, `ZstdModelTest` ported as `ZstdDecompressorTests`).
    `aCompressedDownloadChecksOnceFromZeroToItsSize` runs with a stand-in format.
  - **Consent** follows Android (`models.consentAt`, or Parakeet installed). Only on devices that keep Apple Speech
    does the Apple rule add to it (assets installed, or not offered for the language); on a Parakeet device assets
    iOS installed for dictation are no consent to the Ultra download
    (`ModelConsentTests.appleAssetsAreNoConsentOnAParakeetDevice`).
  - `ModelInstallOwnerTest` is ported as `PinnedModelInstallerTests`.

### Speaker analysis

- **Pipeline.** Both apps use streaming Sortformer (NVIDIA Nemotron-3-Diarization INT8) and CAM++ on sherpa-onnx. A
  Parakeet run tells each 28 s window's speakers apart as it decodes (`WindowSpeakers`, Android's
  `TranscriptionJob.onWindow`): `Diarization.assign` gives each word its slot's id, and the voice-clip cache keeps up
  to 45 s of each speaker in `work/clips.pcm`. After the words, a CAM++ print is made for each speaker from its
  clips, with the draft's merges applied, and the prints are matched with the saved voices. When the diarizer fails,
  the later windows get one voice, as on Android. `NativeBudget` (Android's) lets one job's native models load at a
  time, so a job whose predecessor still holds them shows "Finishing the previous note…". The differences:
  - **After the words.** Cohere, Apple Speech and a speakers-only job run `SpeakerAnalyzer.analyze` on the
    whole file. This lets a later utterance confirm who gave a short reply earlier in the recording. Sortformer
    returns turns longer than 0.15 s. For each speaker we require at least one turn longer than 0.3 s before
    overlap trimming, with some of it left afterwards. Only the longer turns supply audio for saved voice
    matching. Parakeet still uses 0.3 s for live windows and checkpoints. The file is read in windows of 27.19 s with
    2 s of overlap (`SpeakerBudget.fileWindowSamples`), the longest that fit in one model call. Parakeet's 28 s
    windows need two calls each.
  - **Beside Cohere's words.** Cohere decodes on the GPU from iPhone 12 on and leaves the processor mostly idle, so
    the diarizer hears the same windows meanwhile, on a thread of its own (`SpeakerAnalyzer.listen`). The turns are
    those of the pass after the words. The words are saved without waiting for it, and then the audio is read once
    more to pick the voice clips with them. The steps still take turns (`SpeakersBesideWords`) in Low Power Mode, at
    serious or critical heat, with fewer than 4 cores or less than 1,406 MiB left to the app before either model loads,
    when the processor decodes the words, and when less than a quarter of a recording is left to decode at Stop. Heat or
    Low Power Mode that comes later, or a Cohere model that loads on the processor because the GPU refused it, holds the
    diarizer at its next window until the words are done. Words that fail beside the diarizer are tried once more alone.
  - **During a Cohere recording.** Android separates speakers after Stop. While the app is on screen, iOS
    can do some of this work during recording. When live recognition catches up, `RecordingSpeakerFollower`
    reads one window and hands a copy to the speaker thread. By default, recognition waits for that
    window. While recording continuously, the app can return to words immediately if Cohere is using
    Metal, at least four processors are active, Low Power Mode is off, the thermal state is nominal or
    fair, and there is room for both models. It keeps at most one speaker window in flight. A pause
    or Stop waits for that work before the model is released. Live words have no speakers.
    Near the earliest possible phrase boundary, iOS can check for new audio after 110, 210, 310 or 410 ms.
    It tries only once per read, then returns to the usual 500 ms interval if no more audio has arrived.
    This changes when the recorder reads audio. The detector still decides which frames end a phrase.
    The windows, samples and turn rules match the whole-file pass. The app saves the turns and diarizer
    state in `work/recorded-speakers.plist` every four windows for the first 400. Each later save covers at
    least another 1% of the windows heard so far. This bounds the history rewritten during long recordings.
    If iOS ends the process abruptly, the app may have to repeat those last windows. Pausing or stopping
    also saves the remaining work. The app checks a SHA-256 checksum of the saved data and one for the
    samples of each window. After Stop, it reads the recording again to verify each window and pick the
    voice clips. It can then finish the remaining windows and voiceprints. If any window differs, the state
    cannot be restored or the file, format or model fails validation, it processes the whole recording.
    The diarizer loads only after Cohere, with at least 3.25 GiB of physical memory and 906 MiB available to
    the app. With the diarizer loaded, a speaker window can run alongside words if the app still has
    at least 656 MiB available. Below 400 MiB, the app releases the model and leaves
    the remaining speaker work for Stop. A memory warning also pauses live words. They can resume when iOS
    reports normal memory pressure and the resource checks pass. Live work pauses when the app leaves the screen.
  - **Cohere's scan beside its decoder.** When the GPU decodes a recording from its start, the scan that reads the audio
    and finds the speech runs on a thread of its own (`ScanThread`), and each passage is decoded as soon as the scan
    closes it. The final pass over all passages reuses those results, so the words are those of one step after the
    other. A passage that fails meanwhile (iOS refuses the GPU to an app in the background) is decoded again after the
    scan, and only a failure then is the job's. Cohere's `inferenceMs` is the decode alone, without the scan or the
    model's loading. The processor then carries the scan's one thread, the diarizer's threads and the little that
    Cohere leaves it, until the scan is over. The diarizer starts when it did before. When the processor decodes the
    words, they still wait for the whole scan, and the diarizer goes on until then.
  - **Cohere's draft.** As on Android, the note shows Cohere's words passage by passage, already during the scan
    (`TranscriptionEvent.passages`). They have no speakers yet, while Android's draft has those of its streaming
    diarizer. They are only for the screen: no checkpoint holds them, and a stopped or failed run leaves none for the
    next time the note is opened. The next run finds its passages in the raw cache. The words of cached passages wait
    for the first passage that is decoded again, or for the end of the scan when that one is partial, so the draft
    goes on from all of them at once, also after live words during the recording. When a passage is missing between
    cached ones, the draft starts with the words up to it and grows with the scan. A passage that must be recovered
    after the scan is missing from the draft until then and does not hold back the later ones. Words tried again
    without the diarizer keep the draft they had. The finished words replace the draft.
  - **From live words to the draft.** With any recognizer, a reader who follows the end of the live words, or of the
    draft of a paused job, keeps them on screen until the running job's draft reaches that end (`TranscriptHandoff`).
    One who scrolled away keeps the passage in view, as before.
  - **Memory.** Before the diarizer loads, `os_proc_available_memory()` must leave 400 MiB, and 200 MiB before the
    prints (`SpeakerMemory`, provisional until the device gate). Below that the speakers fail (one voice) rather than
    the job. Android catches an `OutOfMemoryError` instead.
- **Draft naming** follows Android's `names.json`. The format and the reducers are Android's `CheckpointNames`
  (`DraftNames`), and one owner per note serves both the job and the Note screen (`DraftNamesStore`, Android's
  `NamesStore` and `NamingGate`). After each window, a speaker with at least 4 s of clips, and 10 s more than at its
  last try, is matched live with the saved voices (`LiveMatching`). The job closes naming once the words are done, and
  then puts the merges, the labels, the "Not X" answers and the Remember choices into the note with the speakers. The
  differences:
  - **Automatic naming.** While "Name strong matches automatically" is off (see below), a strong live match is offered
    as "Is this Luca?" and does not name the speaker.
  - **Saved voices only.** Live matching compares against the saved voices. Android also lets the note's own voices
    of an earlier run compete, then drops their matches from the live state (`noteLocalVoicesAreNoLiveMatch`). On iOS
    those voices take part only in the matching after the words.
  - **A failed write.** When `names.json` cannot be written, iOS keeps the names in memory and writes them again at
    the next change. Android fails the job with `SAVE` if the names cannot be written when it starts.
  - **No coordinator in between.** The Note screen changes the draft's names through the store (`mutateIfOpen`),
    which applies a change and writes the file under one lock.
- **Words in a gap** between turns go to the nearest turn, as on Android. A speaker's overlapping turns count once.
  Without a valid turn the transcript stays as it is, and the note records `speakerAnalysisFailure = .empty`.
- **Voiceprints** are Android's: CAM++ prints of 512 values, tagged with the model's SHA-256, matched with Android's
  thresholds (0.72 automatic, 0.50 suggest, 0.08 margin) and its 4 s minimum, which Remember needs too. Voices saved
  by iOS builds before this one hold WeSpeaker embeddings from FluidAudio. They are stale, and the person is named
  again in a note, as Android does for prints of another model.
- **Automatic naming is opt-in.** Settings has "Name strong voice matches automatically", off by default. While it is
  off, a suggestion reads "Is this Luca?", and the Remember this voice subtitle says "Future notes will suggest Luca.
  The voiceprint never leaves this device." instead of promising automatic naming. When it is on, iPhone uses the shared
  two-line copy ("Luca is named automatically next time.\nThe voiceprint stays on this iPhone.") and iPad uses the
  device wording ("Future notes will name Luca automatically. The voiceprint never leaves this device.").
- **Speaker model install.** The speaker models come from the pinned catalog through the shared
  `PinnedModelInstaller`, as on Android: the diarizer and CAM++ as seekable Zstandard from `dist.gocassini.com`,
  unpacked by `ZstdDecompressor` (facebook/zstd 1.5.7, the release that zstd-jni bundles). Each file is checked
  against both of its pinned SHA-256 values, every redirect follows `RedirectPolicy`, and a request made during an
  install joins it. Before their first use in each session both are hashed again on the inference thread (iOS only,
  D16 §4): a diarizer that fails is removed, so a streaming run shows every word as one voice and the next run
  downloads it again, and a whole-file analysis fails with File check failed (Download again installs it); a CAM++ that
  fails is removed and nobody is named. A file that cannot be read (an I/O or permission error) is not proof of damage:
  it retires nothing and is never loaded unchecked. A diarizer that cannot be read gives the streaming run no engines
  and fails a whole-file analysis with `MODEL` (Download again could not help); a CAM++ that cannot be read is left out
  until a later check reads it. A build without the native runtime reports the speaker models as unsupported
  and has no speaker step.
- **Offline errors.** iOS has no reachability check. URL Loading already reports an offline device as
  `notConnectedToInternet` (or `timedOut`, `cannotFindHost`, `dataNotAllowed`), and these map to `NO_CONNECTION`.
  `networkConnectionLost` and HTTP errors map to `INTERRUPTED`.
- **Best effort.** As on Android, the speaker models are a best-effort part of a transcription. If they fail to
  download, the words are still saved, in one voice. A speakers-only job has nothing else to do, so it ends with
  `JobFailure.download(x)` (part `.speakers`) or asks for consent.

### Memory

- iOS ends an app that runs out of memory without an error that Zirmeto can catch, so there is no TX_MEMORY banner.
  At the start of a job, `MemoryPreflight` compares the recording's 16 kHz samples, plus 30 % headroom, with
  `os_proc_available_memory()`, as Android's `Limits.memoryAllows` does, and sets the card's low-memory hint. The hint
  says "iPad" on an iPad. A pause for memory shows as an ordinary pause. A `MEMORY` failure reads "Couldn't transcribe"
  with its message.
- `UIDevice` reports the battery level only in 5 % steps and has no charge counter. The "Battery at finish" projection
  therefore appears after the level drops one step (and 120 s). The simulator has no reading, and the cell is hidden
  there.

## Storage model

### Notes are `note.json`, not documents

- Android transcribes into a sealed Zirmeto document (`document.opus`) and keeps a Room catalogue. iOS keeps each note
  as `<root>/<id>/note.json` (title, transcript passages with word times, speakers, versions, bookmarks, status,
  playback position, waveform), next to its audio. The portable Zirmeto document is written only at export. A note
  with a transcript, or one transcribed to no words, counts as a readable document for the status table, unless it was
  imported from a document that Zirmeto could not read or that is newer.
- **Passages, not one word list.** iOS notes keep passages (`TranscriptSegment`) with optional word times. Android
  keeps one word list with a speaker per word. The screen flattens the shown version's passages into words. A passage
  without word times (an edited one) counts as one word of its whole text, so it plays and highlights as one piece.
  Character ranges count Swift characters, not UTF-16 units.
- **One voice (D59, amended after Android R9).** As on Android, the words of a run that no speaker step told apart
  (the setting is off, the speaker models were declined or failed, or the step failed) are one speaker whose id is new
  to the run, labelled "Speaker 1" in the app's language when the words are saved (`NoteSpeaker.oneVoice`), so the
  screen, the Speakers list and every export show and write "Speaker 1". The id is the run's speaker prefix and `1`,
  the id its diarizer would give its first speaker: Android writes `diar_<run uuid>_1`, iOS `<UUID>_1`
  (`WindowSpeakers.freshPrefix()`, the same form as its diarized ids). A streaming run uses its own prefix, restored
  from the checkpoint on a resume; any other run takes a fresh one when it saves the words. So Transcribe again never
  reuses an earlier run's speaker, nor the name or saved voice the user gave it (D56), in the note or in an exported
  document. The job writes it when it saves the words (`TranscriptionJob.saveTranscript`); a run resumed for its
  speaker step finds those words saved and keeps them. Cohere, the Apple Speech recognizer and checkpoints without
  streamed speakers keep words without a speaker until the job saves them. The draft shows those as Speaker 1 too, but
  its header there is only a label (`NoteTurn.nameableSpeakerID`): that speaker has no id until the words are saved,
  so it is named in the note once they are. Android's draft words already carry `diar_<run>_1`, so its one voice
  can be named in the draft. The speaker step that follows, or Identify speakers later, replaces the one voice in
  the transcription's own version, as long as it is still a single unnamed speaker linked to no saved voice (a
  speaker step that found one unnamed voice counts the same); a named one is kept as a version. Notes saved before
  keep their passages as stored (D51).
- **Speaker ids per run (D56).** Every speaker step writes ids of its own: the streaming diarizer of a Parakeet run
  and the whole-file analysis (an Apple Speech transcription, Identify speakers) each take a fresh
  `WindowSpeakers.freshPrefix()`, so their speakers are `<UUID>_1`, `<UUID>_2`, …, as Android's are
  `diar_<run uuid>_n`. A new analysis never gives its speakers an earlier run's ids, so no name, saved voice or
  `voiceSource` of the earlier run lands on them by id. Names and exclusions reach the new speakers only through a
  voice match and the time overlap with the transcript shown, as before. Labels stay "Speaker N" by order of first
  appearance (D47).
- **Passages without a speaker** are only those the user set to no speaker (Edit passage, "Unassigned"). They show as
  "Unknown speaker" in amber, and their header is not a button. In exports they get the id `unassigned`, the id the
  sealed document uses. Android's words always have a speaker. The TXT, SRT and WebVTT exports label them "Unknown
  speaker" in the app's language, and the Zirmeto document writes the same label into its `speakers[]` entry for
  `unassigned` (D47, parity report risk 4), so every reader shows what the app showed rather than the raw id, which
  Android and this app read as an unlabelled "Speaker N". The entry is added only when a word uses it. A verified source
  that already has an `unassigned` entry keeps it verbatim, label included: it was written when its words were produced,
  and an export in another language must not rewrite it. Only renaming that speaker in the note changes its label, as
  for any speaker.
- **No FTS4.** Search uses `LibraryIndex`, an in-memory index with each note's tokens folded for case and accents. It
  is built at the first search and kept until the note changes. `SearchText.snippet` follows SQLite's `snippet()`
  window choice. The tests that probe SQLite have nothing to test.
- **Computed previews.** Android stores `preview` and rewrites it with the body. iOS computes the row preview from the
  transcript shown, at the saved playback position (`PreviewText`). It reads the stored `previewText` only for a note
  without a transcript.
- **Version kinds.** Transcript versions store a kind (`transcription`, `mergedSpeakers`, `editedPassages`, …), and
  the screen names it in the reader's language. For builds before the change, each version also stores its English
  `name`. An unknown kind written by a newer build is kept, written back, and shown as "From a newer Zirmeto". Android's
  variants carry no display name.
- **Speaker placeholders (D47).** A placeholder is written in the app's language when the speakers are told apart:
  "Speaker N", "Voce N", "Intervenant N", "Hablante N", "Locutor N" or "Orador N" (`DefaultLabels.words`, the
  glossary's "Speaker {n}"). Every screen shows it as stored, in whichever language wrote it. A speaker with no label
  reads "Speaker N" in the app's language. Every language's word counts as a placeholder, not a name. Android still
  shows its placeholders in the reader's language.
- **Durable writes.** `note.json`, `jobs.json`, the voice files, the provenance record and the checkpoints are all
  written through `DurableFile`. It writes `<name>.tmp`, flushes it with `F_FULLFSYNC`, renames it over the target and
  then flushes the directory, as Android's `NoteFiles` does.
- **Settings** are kept in `UserDefaults` under Android's DataStore key names (`models.consentAt`, `queue.hold`,
  `notices.recoveredAck`, …, see `SettingsKeys`), with timestamps in epoch milliseconds. The queue hold is stored as
  `user` or `system`. The forget-everyone generation is the setting `voices.generation`.

### The queue

- Android keeps the queue in Room's `jobs` table. iOS keeps it in `<root>/jobs.json` (`{version, jobs}` in `seq`
  order). Every transition is one atomic write, made before the call returns. A failed write leaves the queue in memory
  as it was, so a claim that cannot be saved leaves the job queued for the next drain.
- A `jobs.json` from a newer Zirmeto is kept as it is, and the queue takes no writes in that run: Transcribe is refused
  with `queueUnavailable`. An unreadable one is moved to `jobs.json.unreadable-<date>`, and the queue starts empty.
  Either way no `work/` is deleted at launch, and notes that said they were queued are set back with `INTERRUPTED`.
- The job is the truth. The coordinator keeps each note's coarse `status` in step with it, for older readers. There is
  no sealed output, marker or adopt step (`ADOPT_PENDING`), because the transcript is written to `note.json`
  atomically.

### Checkpoints

- `work/checkpoint.json` uses iOS's own format (`CheckpointState`, version 2). It holds the source file name, a
  `length:mtime` signature, `model` (Android's member: Parakeet's revision, or `apple-speechtranscriber <language>` on
  the Apple fallback), the words as segments, `doneMs`, `totalMs`, `elapsedMs`, `inferenceMs`, `resumedFromMs`,
  `wordsComplete` and, for Parakeet, `recognition` (`start`, `end` and `position` of `IncrementalTranscript`'s window
  in 16 kHz samples). Android's encoder, diarizer, voice-clip and word-log members do not exist on iOS, and Android's
  `recognition.chunks.window` samples are not stored: a resumed iOS run reads the file again from its start and keeps
  the window's samples as it passes them, which the signature says are the same, so it decodes exactly what an
  uninterrupted run would and the file stays small. A checkpoint that cannot be read, of another version (version 1 is
  the Apple Speech build before Ultra, as Android does not resume a Parakeet v3 checkpoint with Ultra), or that does
  not match the audio, its signature or the model, fails with `CHECKPOINT_MISMATCH`, and its `work/` is kept until
  Start over, as on Android.
- Each write keeps the previous checkpoint as `checkpoint.json.bak`, and a load falls back to it. A failed write is
  `SPACE` when the volume is full or has under 64 MB free, else `SAVE`.
- **When.** Parakeet writes one after each 28 s window, as Android does, but at most every 10 s of running time
  (`SpeechWindows.windowCheckpointDue`), because iOS's checkpoint carries every word so far. Apple Speech writes one
  once 30 s more audio is final than the last one covered, at most every 10 s. Both write at a stop and when the words
  are complete. A process death loses at most one interval.
- **Times.** `elapsedMs` counts from the recognizer's first report, so a model download is left out. For Parakeet
  `inferenceMs` is each window's decode once the model is loaded (speech detector, decoder calls and word gate), split
  from the elapsed time as Android's `IncrementalRecognizer` does; for Apple Speech the two are
  the same number, because the analyzer gives no finer split.
- **Resume.** Parakeet goes on from the checkpoint's window (Android's rule). Apple Speech starts the analyzer 1 s
  before `doneMs` and drops the words that end at or before it. A stop during the speaker step keeps the complete
  checkpoint, and the resumed run goes straight to the speakers.
- **Word body limit.** Parakeet checks the limit at every window, as Android does; Apple Speech at each checkpoint.
  Both count a 40-character speaker id per word, fail with `LONG` and keep the checkpoint before.

### Transcript language (D53 item 3, D53.2 Q2)

- A variant's language is the language of the recognizer run that made its words, written the same in the word body,
  the transcript descriptor and the processing step. It never comes from the speech language in Settings, which only
  picks the locale Apple Speech is asked for. The shared cases are coordination
  `ux-draft/library-vectors/language-tag`, copied into `ZirmetoEngineTests/Resources/language-tag` with its SHA-256
  pinned (`LanguageTagVectorTests`); the rule is `TranscriptLanguage`.
- **Parakeet** reports no language, so its words are `und` in all three places, as Android writes since b61ef49
  (`TranscriptionJobTest#theRecognizersLanguageIsWrittenAlikeInBodyDescriptorAndProvenance`, ported).
- **Apple Speech** (iOS only) writes the BCP-47 tag of the locale that actually ran, the one
  `supportedLocale(equivalentTo:)` picks for the request (`Transcribing.runLanguage`): a request for `it` writes
  `it-IT`, never the requested tag.
- **Versions.** `note.language` is the language of the words shown. Each kept version stores its own, a passage edit,
  merge or re-attribution keeps the language of the words it came from, and selecting a version brings its language
  back; the export seals each version in its own, and the JSON export of a version names that version's language.
  Each run's provenance record is kept (see "Provenance"), so a variant from an earlier run keeps its run's language in
  its step after a later run. Queueing a job, starting a recording and importing plain audio no
  longer set it, and the queue no longer reads it: saved progress resumes in the language its job, else its
  checkpoint (`CheckpointState.appleLanguage`), began in, so a rebuilt queue and a Restore from Recently Deleted keep
  it.
- **Imported variants** keep their stored value verbatim, with no `Locale` rewriting: `""`, `und`, `auto` and a
  non-BCP-47 `en_US` stay as stored, in the note and in an export. A note no longer rewrites its stored language when
  it loads (D51: no migration of schema 1's `en_US`). An export seals imported words as a new variant whose step is
  `user-edited`, with no `language`; Android copies the source's step. Neither app writes a language into a step of a
  run it did not make, which the shared cases pin (`provenance: null`).
- **Reading.** Absent, `""`, `und` and an earlier Mac build's `auto` all mean unknown; `und` and `auto` match in any
  case, as Android's `Transcript.knownLanguage` matches `und`. Android does not know `auto`. Document info shows a
  language only when it is known, as Android does. iOS leaves an unknown language out of the body and the descriptor; Android
  writes `""` in the descriptor. The format reads both the same.

### Provenance

- Android writes the run record into the sealed document at the end of a job. iOS has no sealed document. It keeps
  each on-device run's record beside the note, in `<note>/provenance.json` (oldest first), together with a SHA-256 of
  the words it describes. A run that makes exactly the words of an earlier one replaces that run's record. The words' members are recorded when the words are saved, the speaker members when the speaker step has
  put its speakers into the note.
- An export writes into each variant the record of the newest run that made its words (`ExportProvenance`). Otherwise the
  variant gets `{engine: zirmeto-ios, kind: user-edited}`. A version made by a merge also gets `x-speakerMerges`,
  `x-speakerAssignmentEditedBy` and `x-derivedFromTranscript`, as Android's merged variant does.
- **Parakeet runs** write Android's processing step (`TranscriptProvenance.parakeetRun`): `backend` "sherpa-onnx",
  `engine` "Parakeet TDT", `model` `parakeet-ultra-0.6b-int8@<source_sha256>` (D16 §5; Android writes
  "moondream/parakeet-ultra INT8"), `version` "sherpa-onnx 1.13.7; model revision <revision>", `source` "recording",
  `language` "und" (D53.2), Android's `x-segmentation` string, `x-inferenceMs` (decode time) and `x-resumedFromMs`.
  Only `model` and `device` (iOS's hardware model and OS) differ. The goldens against Android's 0.1.0
  record and the model names shown in the app follow in WP5; the Apple fallback writes the record below.
- **Keys.** The record has Android's keys (`JobProvenance`, `SpeakerAttribution.record`) with iOS's values;
  `ProvenanceGoldenTests` pins the key sets and JSON types against Android's:
  - The processing step: `backend` "Apple Speech framework (SpeechAnalyzer, on-device)", `engine`
    `apple-speechtranscriber`, `model` "Apple SpeechTranscriber <locale>" (the locale whose assets ran), `language`
    that locale's tag (see "Transcript language"), `device` the
    hardware model and OS ("iPhone17,1, iOS 26.0.1 (23A355)"; Android writes "Android CPU"), `source` "recording" as on
    Android, and `version` "Speech framework of <OS and build>". Apple names no speech model version or revision, so
    the OS build stands in for it; there is no `model revision` as in Android's `version`.
  - `x-inferenceMs`, `x-resumedFromMs`, and `x-segmentation`, which describes what iOS runs: the whole file streamed
    to the analyzer in 1 s blocks, the analyzer finding its own segments, and a resume 1 s before the checkpoint.
  - `x-speakerDiarization` is Android's Sortformer record: `backend` "sherpa-onnx 1.13.7 with Sortformer
    diarization, CPU, 2 threads" (4 threads for eligible full-file jobs), `model` "nvidia/Nemotron-3-Diarization INT8", `modelRevision`, `modelSha256` (the
    model file's), Sortformer's `threshold`, `minDurationOn` and `minDurationOff`, `elapsedMs` (the analysis without
    the model install), `turnCount`, `speakerCount`, `assignment` (Android's string) and `sourceSeparation: false`,
    with Android's `x-incrementalDiarization` beside it when the speakers were streamed. For full-file jobs this describes
    the 0.3 s speaker confirmation rule alongside `minDurationOn` of 0.15 s. A record written by a build
    that used FluidAudio keeps its words' members, but its speaker record no longer reads, so an export of that note
    leaves `x-speakerDiarization` and `x-speakerIdentification` out.
  - `x-speakerIdentification`, counts only, as Android's `JobProvenance.identification`: `model`, `sha256` and `dim`
    of CAM++, `metric: cosine`, Android's thresholds as `autoThreshold`, `suggestThreshold` and `margin`,
    `speakersWithPrints`, `autoApplied` (speakers the analysis named from a saved voice) and `suggested` (speakers
    only offered one). With automatic naming off, a strong match is offered, so it counts as suggested. Document
    info's "N names from saved voices" reads `autoApplied`, as on Android.
  - A re-attribution (Identify speakers again over a version that already had speakers) also writes
    `x-derivedFromTranscript`, the variant it started from, and, when that variant is one of a verified imported
    document's, that document's `provenance.attribution` as `x-sourceAttribution`, as Android's
    `SpeakerAttribution.record` does. A first analysis is sealed into its transcription, so it has neither.
- **Older records.** `provenance.json` holds a list of run records since D53.2. The single record an earlier build
  wrote is not read (D51: no migration), so such a note's variants are sealed `user-edited` until it is transcribed
  again. A record without the later members still reads and exports; the export leaves out what was not recorded (the
  processing step, `x-segmentation`, `elapsedMs`, `modelRevision`, `assignment`, `sourceSeparation` and
  `x-speakerIdentification`) rather than guessing it, so Document info shows no names from saved voices for it.
- **One speaker record per run.** Each run's record keeps only its latest speaker analysis. A version of an earlier
  analysis of the same words keeps the words' members and loses `x-speakerDiarization` and `x-speakerIdentification`
  once a later analysis replaces them.

### Saved voices

- **Samples, not a running mean.** Android stores each person as the running mean of their confirmed prints. iOS
  stores one sample per note and speaker, and matches against the normalised mean of the usable samples. Unenrol
  removes exactly the sample it enrolled. A voice left without samples is forgotten everywhere, as on Android.
- **Files.** `PrivateVoices/voices.json` is `{"version": 1, "voices": [...]}`. Each note's prints are
  `PrivateVoices/<note id>.json`. Matches are kept in the note's speakers, not in the print files (Android:
  `voiceprints/<id>.json` with matches keyed by variant). A newer file is read-only. An unparseable one is renamed
  `<name>.corrupt-<epoch ms>`, and the list stays read-only until Forget everyone. `PrivateVoices` is excluded from
  backups.
- **Merging a confirmed speaker** links the merged speaker to its voice as an automatic match in the new version, as
  Android copies CONFIRMED prints as AUTO.
- **Names carry over** on Transcribe again and Identify speakers again through note-local voices, as on Android. The
  note's named, unrejected speakers with a print become candidates for the next analysis. An automatic match to one
  restores the name whatever the automatic-naming switch says, and links no saved voice.

### Deleting

- Android removes the catalogue row and the files. On iOS the note's directory is the row, because `note.json` is
  inside it. A permanent delete stops and awaits the note's job, then removes its voiceprints, then renames the
  directory to `<id>.purging` (one atomic step) and removes it. A delete that is cut short therefore never leaves audio
  without its `note.json` for the launch to rebuild into a note.
- Claims are kept by the main-actor `TrashService`, not a note lock. Restore refuses a note that is being deleted, and
  a failed delete gives the note back.

### The format layer (ZirmetoCore)

The format layer follows [zirmeto-format](https://github.com/codemyriad/zirmeto-format)'s SPEC.md wherever Android is
stricter or looser than the spec.

- **Verification gate.** Verification is blocked only when `CASSINI_AUDIO_OPUS_SHA256` disagrees ("the manifest
  wins"). Any other stale copy is a warning, so conformance vectors 007 and 017 read as `ok` on iOS and `unverified` on
  Android, and they import as `ok`. A `stale-audio` document says why (`audio-digest-mismatch`,
  `audio-shape-mismatch`).
- **TITLE follows the manifest on every seal.** The first TITLE is set to `meeting.title`, and repeats are dropped.
  Android writes TITLE only on a fresh seal that has none.
- **Portable identity (D124).** Verify the current family first and fall back to a complete legacy
  recording. Rewrites discard both namespaces, including unknown tags, and reissue only the selected
  transcript chunks and derived metadata under the legacy prefix until the coordinated writer switch.
- **Comments are decoded one at a time.** A foreign comment that is not UTF-8 is skipped with a warning and written
  back byte for byte. Android rejects the whole file.
- **Every copy of the manifest is rebuilt on write.** A file that reads back with a `tag-manifest-disagreement` is
  never shipped.
- **Compact word bodies.** About 150,000 words (some 16 hours) fit, against Android's 110,000.
  `WordBodyBudget.fitsHeader` checks the room left before a seal.
- **Byte-exact strings.** JSON and tag values compare by UTF-8 bytes, as Java's do. Swift's `==` would treat
  canonically equivalent strings as equal.
- **Smaller rules.** A transcript with another media type is readable, with a warning. An OpusHead or OpusTags packet
  over 8 MiB is invalid metadata. An I/O error while reading the headers is `unreadable`.

### Import

- **Admission (L-25 / D-1029).** The pinned shared `import-types.json` decides picker/Open-with UTIs and accepted
  extensions: `.opus`, `.ogg`, `.mp3`, `.m4a`, `.wav`, `.flac`. Non-contract extensions stay excluded. Bounded probes
  inside the coordinated security-scoped read reject non-Opus Ogg, multiplexed video, disguised FLAC, recognized non-contract
  containers and truncated WAV before a destination file is created. `.opus` no longer accepts MP3 bytes as a fallback.
  ZIP restoration separately admits legacy `ArchiveAudio` containers, including CAF and AAC, after audio validation,
  so the app can restore audio-only exports without widening Picker/Open-with admission.
- **Native FLAC.** iOS checks native STREAMINFO and metadata boundaries, frame-header CRC-8, audio CRC-16
  and the actual decoded sample count before publishing an import. The same check protects inspection, conversion
  and both transcription readers. This compensates for AVFoundation reporting STREAMINFO duration for truncated files.
- **WAV.** iOS hands the admitted MP3/M4A/WAV/FLAC containers to AVFoundation, which also decodes 24-bit and float WAV.
  There is therefore no separate "Unsupported WAV" failure and no IMPORT_WAV banner.
- **Sniffing.** AVFoundation reports no MIME type, so the stored name comes from the container signature in the first
  64 bytes (`ImportClassifier`). A display name's extension still wins, as on Android.
- **Opus playback.** iOS cannot play Ogg Opus directly. An imported plain Opus file or Zirmeto document is decoded once
  to `playback.caf`, which the note plays. The imported file is kept as it was and is what an export seals. A document
  whose audio does not decode stays a document note with unplayable audio, so its transcript still shows.
- **Document cache.** A document is verified once at import, and what was read is stored in `note.json`
  (`DocumentInfo`). The file is never read again to open the note. When the default transcript does not decode, the
  first variant that does becomes the note's transcript.
- **Opening the note.** As on Android, a file picked in the Library is only added to the list. A file opened from
  another app opens its note, or the note that already has those bytes. The picker takes several files at once.
- **Size and placeholders.** The size the provider reports (an iCloud placeholder reports its logical size) is
  checked against the 4 GiB cap and the free space before the coordinated read that downloads it.
  The coordinated descriptor supplies the authoritative byte count when provider metadata is cached or absent;
  streaming length checks reject partial reads and retain atomic staging cleanup.
- **Import cards.** Imports show a session-only `Importing…` card naming the file, including while waiting for launch
  readiness. A failure keeps its `Needs attention` card until dismissed; original source URLs can be retried. Duplicate,
  successful and cancelled imports remove their own card. ZIP-member scratch files are removed with the batch, so
  their failure cards offer dismissal. All labels use the pinned shared catalog.
- **Concurrency.** Direct opens can run side by side; picker/ZIP batches retain their ordered summaries. The duplicate
  check and note write are one step on the `NoteStore` actor, so concurrent imports of the same bytes add one note.

### Export

- **Same writers, same bytes.** TXT, SRT and WebVTT are ports of Android's `:core` export package. `ExportGoldenTests`
  checks them byte for byte against Android's goldens.
- **Where the words come from.** iOS exports the note's transcript, not a sealed document. A passage edited by hand
  has no word times. Its words share the passage's span in proportion to their length, so the usual cue rules apply.
- **The TXT subtitle line** joins the locale's date and time with Android's pattern: in en_US it reads "Oct 8, 2026,
  3:10 PM · 23:50 · 3 speakers".
- **Share sheet instead of a picker.** Each export is written to `tmp/Exports/<uuid>/<name>` and removed once the
  share sheet closes. "Share original audio" shares a copy named after the note's title, as Android's Save a copy
  names it. The launch sweep removes `tmp/Exports` and stale `*.tmp` files, as Android's `DocumentRepository.sweep`
  does.
- **Portable export.** Audio without an Ogg Opus original is encoded with libopus and mixed down to mono. An export
  that would not fit the 16 MiB word body or the 8 MiB OpusTags packet is refused before it is written. Data carried
  from the source counts toward that limit, and toward the 16 MiB manifest limit too, so private data that gzip shrinks
  well is refused as too long rather than failing in the codec. The imported file itself is never changed. What the
  export keeps of an imported document depends on how that document reads at export time, not on the state stored at
  import:
  - **Verified:** every variant stays, and the note's versions are added beside them, with the note's title and
    speaker names.
  - **Any non-OK Zirmeto document:** the export is the original document itself, byte for byte, even after
    Transcribe again, local editing or a merge added on-device versions. Its original meeting time, integrity,
    variants, provenance, private data and honest trust state all survive. No timestamp repair or re-signing occurs;
    local words cannot authenticate the source's audio binding or recording start. Local versions remain available
    in the note, but are not inserted into a non-OK portable original during export. The low-level
    `ZirmetoDocument.create(…, carrying:)` API remains available to explicit callers; app exports do not use it to
    repair a non-OK original.
  - **Plain audio:** a fresh seal with the note's words. A trustworthy own-recording start is written as
    `recordedAtUtc` with its UTC mirror and DATE; unknown starts remain absent.
- **Cross-app vectors** (parity report risk 6). The files of coordination `ux-draft/cross-app-vectors`, which every
  Zirmeto app must open the same way, are copied byte for byte into `ZirmetoEngineTests/Resources/cross-app-vectors`
  with `expected.json`, each pinned by its SHA-256 (a file's pin is `SHA256.json`'s). `CrossAppVectorTests` checks
  every expectation through the reader (`ZirmetoDocument.read`, audio verified) and through the import, down to the
  words the Note screen opens on. `two-versions-default-switched.opus` (D53.3, the shape Android writes when you choose
  a version) opens on `second-pass`, "ONE TWO. THREE.", with no change to the reader. `android-written-v1.opus`, a note
  written by zirmeto-android's own writers, opens on its speaker merge `words-78fd7ee6` with all five words by "Anna".
  Its first version shows "Anna" and "Voce 2", the Italian placeholder as stored, under any UI language (D47). Its
  `diar_<run>_n` ids, languages (`und`), title, tags (no DATE), indented bodies and provenance (`x-speakerMerges`, the
  float-widened diarization numbers) read as the vector says, with no change to the reader. A key in `expected.json`
  that no check reads fails the suite.

## Recording

- **Format.** iOS captures 48 kHz 16-bit mono linear PCM into `capture.caf` (96,000 B/s) and compresses it to
  `audio.m4a` at Finish. Android captures Opus or AAC. The format chip reads "PCM 48 kHz". If compression fails, the
  CAF stays the recording, the notice REC_COMPRESSION_FAILED ("Saved in its original quality") shows, and the CAF is
  transcribed.
- **Live waveform motion (iOS presentation extra).** `AVAudioRecorder` is metered every 25 ms (40 Hz), independent
  of the one-second recording policy. `WaveformBars` still takes each 125 ms bucket's peak over seven seconds;
  `WaveformAnimation` interpolates presentation with a monotonic clock. The visible, active Recording screen
  draws on SwiftUI's display animation schedule without rounding bar heights. Paused, Reduce Motion and inactive
  scenes have no animation timeline; pausing also invalidates the meter timer. ProMotion is enabled in the app's
  Info.plist, with actual cadence controlled by iOS. No audio, bookmark, storage policy or enrollment timing changes.
- **Levels (D26.1).** The note's stored waveform measures AC level (`AudioInspection.acLevel`, the mean taken off each
  sampled window), so a microphone's DC offset draws silence as silence. **The live meter does not yet:** it is
  `AVAudioRecorder`'s `averagePower`, which measures the raw level and does not expose the samples, so an offset raises
  it. The spec asks the same of Android, whose meter (`OpusCapture`) is to take each frame's mean off once it lands
  D26.1. Measuring AC live needs the capture moved to an `AVAudioEngine` tap; that is left for later. iOS has no
  silent-microphone check for it to affect.
- **No file-size limit.** CAF has 64-bit chunk sizes and no MP4 index, so Android's 1 GiB AAC limit,
  `FileLimitNear`, `StoppedAtFileLimit` and REC_STOPPED_FILE_LIMIT do not exist.
- **The storage floor counts the finish.** Recording stops just below 200 MiB **plus** the room the M4A copy needs
  (`RecordingPolicy.finishReserve`, 16,000 B per second captured). The hint "Space for about N h more." and the
  15-minute warning count both. Android's floor is 200 MiB alone, because its capture file is the final file.
- **Background.** iOS keeps a recording alive with the `audio` background mode. There is no wake lock.
- **The audio session does not mix.** A call interrupts the recording, which pauses with "Paused — another app is
  using audio" and stays paused until the user resumes. When Resume fails because the other app still holds the audio,
  the recording stays paused.
- **Input lost** (REC_INPUT_LOST, iOS only): unplugging headphones or an external microphone pauses with "Paused —
  audio input disconnected". A media services reset ends the recording as a microphone failure, saving what was
  written.
- **Termination.** On `willTerminate` the recorder stops synchronously, so the CAF header is written. The note is not
  sealed there, because a synchronous handler cannot wait for the note writes already queued. The next launch's
  recovery seals it, so a recording ended by swiping Zirmeto away is reported as recovered.
- **Finish** seals the note and opens it at once. The waveform, the compression and the hand-off to transcription
  follow while the note is on screen. To keep the user's consent through a kill during compression, a note to
  transcribe is sealed as `queued`. While the audio compresses, the note shows "Waiting to transcribe" with Cancel.
  Android hands off inside `end()` and reports `AUDIO_ONLY` when the hand-off is refused. On iOS the note's status
  shows the result.
- **A seal that cannot be written** leaves the note live on disk. It is shown sealed (`LibraryStore.showUnsaved`),
  written beneath the note's next successful write, and made plain by the next launch's recovery if no write
  succeeds.
- **The screen** is a full-screen cover, shown from the Record button, the Library's card, the Live Activity and an
  automatic stop. It is not restored with the scene. An automatic stop while the screen is minimised brings it back
  with its banner. Android shows such a stop in its ongoing notification.
- **Permissions.** iOS asks for the microphone with the system question. A denial shows "Microphone access is off"
  with Open settings. Notification permission is asked once, at the first recording, after the microphone. Android
  asks for both together on API 33 and later.
- **Live Activity instead of an ongoing notification.** The Lock Screen and the Dynamic Island show the title, the
  running time, the paused state and the storage warning, with Pause, Resume and Finish buttons (`LiveActivityIntent`s
  in `ZirmetoShared`). A tap opens `zirmeto://recording`. Every recording activity except the current one is ended at
  launch and at each start. Each button carries its note id, so a leftover activity cannot control another recording.
- **Recovery.** At launch, interrupted notes get their CAF `data` chunk repaired (`CAFRepair`) instead of Android's
  Ogg repair. A note directory with audio but a missing or undecodable `note.json` becomes "Recovered recording 8 Oct",
  and the damaged file is kept as `note.json.corrupt-<ms>`. This replaces Android's catalogue rebuild.
- **Titles** read "Voice note 8 Oct, 08:14", as on Android.
- A recording longer than 36 h is saved with `failure = LONG` and never queued, as on Android.

## Transcription

- **Background time** (iOS 26 and later). Android runs the drain in a foreground service with an ongoing notification.
  iOS holds one `BGContinuedProcessingTask` for the whole drain (`io.codemyriad.zirmeto.transcription.queue`). It is
  asked for at the drain's first claim, from the screen. The system shows "Transcribing “title”" with the job's progress
  and a Stop button, and each next job only changes the title. iOS grants this request only while Zirmeto is on the
  screen. A drain that starts in the background, or a refused request, falls back to the finite time of
  `beginBackgroundTask`. The standalone model download (Settings, the model download screen; Android runs it in the same
  foreground service) holds its own continued task under a second identifier
  (`io.codemyriad.zirmeto.transcription.work`), titled "Downloading models" with the subtitle "They run on this device"
  (the queue's says "Your audio stays on this device"; it names no source, as Apple's speech assets come from Apple and
  the rest from the model host), from its start to its end (`ModelInstalls`), so a 443 MB Ultra download goes on after
  Zirmeto leaves the screen. Its progress weighs each part by its download, so it never goes back when the next part
  starts. When iOS takes that time back, or the person presses Stop, the standalone download stops as its Cancel does
  and the part shows "Download stopped" (STOPPED_BY_SYSTEM), as Android's `stopDownloads()` shows it, until its next
  install.
- **Background time on iOS 18.** iOS 18 has no continued processing (`PlatformFacts.continuedProcessing`), so the
  drain and the standalone download always take the finite time of `beginBackgroundTask`, and `BGTaskScheduler` is
  never called. A transcription still running when that time ends (about 30 s after Zirmeto leaves the screen) pauses
  as below and needs Resume; the standalone download stops with "iOS stopped the download. Try again to continue
  where it stopped." and keeps its bytes. Android keeps both running in its foreground service. This is a platform
  constraint (decision 5 in [iOS 18](ios18.md), awaiting Silvio's review). Not yet verified on iOS 18.2.
- **When iOS takes the time back.** Expiry and the system's Stop do what Android's `onTimeout` does. The job's stop is
  signalled before iOS's expiration handler returns, the queue is held (`system`), and the job shows as paused by the
  system. While Zirmeto is hidden, the notification "Transcription paused by iOS · iOS needed the time back. Open
  Zirmeto to resume." is posted. Only the hold is stored before the handler returns. If iOS kills Zirmeto first, the
  next launch finishes the pause (`Reconcile`, `ReconcileReport.pausedBySystem`). The notification carries no "Paused
  at" numbers, because the stop reaches the queue before its last progress is saved. The banner copy reads "iOS ended
  the time Zirmeto had in the background. Resume to continue where it stopped."
- **On the screen.** Zirmeto counts as hidden only in `.background`. `.inactive` (Control Center, the app switcher, a
  system alert) still counts as visible.
- **The queue runs on the main actor.** `TranscriptionCoordinator` is a `@MainActor @Observable` class. Android's queue
  `Mutex` becomes a serial main-actor section. The job runs off the main actor, and its events reach one ordered
  consumer.
- **Enqueue refusals.** Android's `NO_NOTE`, `TRASHED`, `RECORDING` and `UNKNOWN_FORMAT`, plus two that exist only on
  iOS: `unplayable` (iOS cannot decode the audio) and `queueUnavailable` (see [The queue](#the-queue)). Android only
  logs a refused Transcribe. The iOS note screen says why.
- **Consent** is the recorded `models.consentAt`, or nothing to download, as on Android. Speakers-only jobs use the
  separate speaker-model consent. Consent is given only on the model download screen.
- **The model download screen** says "Transcribe on this device", because Zirmeto also runs on iPad. Back closes it.
  Notifications are asked for once, during the download step. The standalone Download installs every part that is not
  ready, one after another (`ModelInstalls`). Settings shows a running standalone install as DL_DOWNLOADING with
  Cancel, because the screen closes once the download starts.
- **Cancel during a job's download** stops the job and puts the note back to its state from before, as Android's
  `cancelDownload()` with `Cancel.RESTORE` does. The Cancel of a standalone Parakeet or speaker models download (the
  Settings banner, iOS's own: Android has one banner for both) ends only the standalone's wait; the shared installer
  stops the install when nobody else waits on it, as Android's `ModelInstallOwner` does for a caller that leaves. A job
  that waits on the same install, or on one that the standalone request waited to end, goes on, and its card's Cancel
  stops it as above; so the job is never paused as interrupted by a Cancel it did not get
  (`PinnedModelInstallerTests.theStandaloneCancelLeavesAJobsInstallRunning`). A job that is waiting on Apple's speech
  assets is not ended by it either: AssetInventory shares the download itself.
- **The stepper** reads Reading, Preparing, Words, Speakers & matching, Saving (Android: Words & voices, then
  Matching). When the speaker step will run, the words fill the bar to 85 % and the speakers fill it from 85 % to 99 %.
  The headlines are Android's, plus "Finding speakers". During the words, the time left counts the words plus the
  measured finalization. The speaker step extrapolates from its own progress.
- **Read-only gate.** Any job row, except one waiting for consent, makes the transcript read-only, as on Android. The
  draft of a Parakeet run has its own gate, as on Android: its speaker headers open Name a speaker and its "Is this
  Luca?" cards answer while the job lets the draft be named, and once the job closes naming a tap says "Saving — you
  can rename when it's done" (Android's SAVING). While the transcript's gate is closed, its suggestion cards are hidden, and every sheet of the Note screen follows it through `NoteScreenModel`: the
  Speakers list's speakers and Add a speaker are disabled, Identify speakers waits, Edit passage is locked, and an open
  Name a speaker sheet saves nothing.
- **The progress card's footnote** reads "Transcription runs on this device. If iOS stops it in the background, your
  progress is kept." in place of Android's "Keeps going if you leave the app…" and its "Notifications are off, so
  progress shows only here." variant. On iOS 26 and later, iOS shows a running drain's progress in its own
  continued-processing UI whatever the notification permission is, and may end that time (see "When iOS takes the time
  back" above), so neither of Android's lines holds. iOS 18 has no continued processing, so there the "Paused by iOS"
  notification is the only sign outside the app; whether to restore Android's "Notifications are off" variant there is
  an open product question.
- **The draft** shows Apple's volatile results (on the fallback devices) as words that may still change. It follows its end as on Android: the
  header and the progress card stay fixed above it while 160 pt are left for the draft.
- **Recently Deleted.** A queued job of a note moved to Recently Deleted is removed from the queue right after the
  trash, in the queue's serial section, not in the same transaction. The launch repair finishes a trash that Zirmeto
  closed in the middle of.

### Automatic titles (D-1488, D123)

- **Who a title belongs to.** `note.json` keeps `titleSource` and `titleGeneration` with the cross-app values. `user` is
  a typed title, the name of an imported file and the title of an imported or restored document: nothing generated
  replaces it. `meeting-window` without a stage is a default Zirmeto wrote ("Voice note 8 Oct, 09:41", "Recovered
  recording 8 Oct", "Imported audio" for a nameless file). iOS always stores the shown title, where the shared contract
  has a null title. A note without the field, from an earlier build, reads as `user`, even when it shows a default
  title. Rename's Save makes a title the person's: it is on for an unchanged title only while that title is Zirmeto's.
- **The draft** (`RecurringTopicTitle`, stage `instant`) is made when the transcription saves its words, in the same write
  and before the speaker step, with no model, download or summary: up to two pairs of adjacent words said at least twice
  that share no word, "Solar panels · Battery pack", by the rules of `cassini-summary-llm` d1528. Only a default title
  takes one, so transcribing again keeps it. When nothing recurs, the dated default stays: it is the fallback
  without history, and iOS has no room name to add.
- **Languages.** The filler lists are English and Italian. Words in another language keep the default title. For
  a recognizer that does not say the language (`und`), at least 40% of the words must be on those lists, as cassini-ux
  `contract/TITLES.md` says; otherwise the default title stays.
- **Refinement** (`TitleRefinementService`, stage `refined`) asks an optional local model for a better title with the
  `title-v2-hybrid` prompt. The model must be one the person chose to download, installed, pinned in cassini-ux
  `contract/MODELS.md` and within the device's memory. A title-only model adds at most 600 MB (target: under 300 MB), and
  the summary model counts only when it is already there. Recording and audio work stop it and wait until its memory is free.
  **No such model can be downloaded yet:** none is pinned and the app links no runtime for one, so
  `AppEnvironment.titleModels` is empty and every title stays the draft. There is no cloud path.

## iOS extras

These features exist only on iOS. They were kept by decision.

- **Library filters (D99).** iOS uses a native All / Starred segmented control; Android uses filter chips. Both
  follow the shared per-device starring and transient Search filter contract as each Phase 2 slice lands.
- **Bookmarks** ("Mark a moment" while recording, a bookmark button in the player). Their labels are searched too, and
  an unlabelled one reads "Moment at 01:05".
- **Playback speed** (0.75–2×), kept for the next file.
- **Lock-screen and headphone controls** (`MPRemoteCommandCenter`: play, pause, ±10 s, scrubbing), with Now Playing
  metadata and playback that continues in the background. Going to the background saves the position without
  pausing.
- **Edit passage.** Saving changes the text and drops that passage's word times, but keeps its audio range. A run of
  edits keeps one "Edited passages" version. The first edit keeps the transcript from before it. The editor is locked
  while a job runs.
- **JSON export** of the note, with voice links and exclusions removed.
- **The Speakers list** (the note's speakers, Add a speaker, Identify speakers, Saved voices). Android opens Name a
  speaker from the transcript only. The speaker count in the chips row opens this list. A transcription and its
  speakers are one version, as on Android; Identify speakers on a transcript that has speakers already adds a version
  with the new ones, so the earlier attribution stays available. While a job is pending for the note, the list's
  speakers and Add a speaker are disabled, as the transcript's read-only rule asks.
- **"Recently Deleted"** instead of "Trash", as in Photos and Notes. The rest of the copy is Android's.
  - The iOS catalog names the place "Eliminati di recente", "Supprimés récemment" and "Eliminado recientemente".
    Spanish keeps that iOS name in its actions and notices; "Eliminados" is the shared catalog’s Mac name.
  - Both Portuguese variants keep the short app-local label "Apagados". European Portuguese uses the full
    "Apagados recentemente" in explanatory copy and the pinned Settings row, but it clips beside Empty in the
    navigation bar at the largest text size. Both variants have default-size clipping audits; European Portuguese
    also audits Recently Deleted at the largest text size to retain this platform constraint.
  - The approved `dd06a62` catalog still uses the older French "Suppressions récentes" in the generated deletion
    failure messages and Settings footer, while its iOS title is "Supprimés récemment". Those generated values stay
    pinned; correcting the upstream catalog and adopting its next approved pin is a remaining D-1075 shared-copy task.
- **Forget all voice data** in Saved voices. It is offered when nobody is saved but notes still hold voiceprints, and
  also for a damaged list, so there is always a way back.
- **Settings sections** for Transcription (the speech language on Apple Speech devices, and "Transcribe after
  recording or import", on by default), Speakers (identify speakers, name strong matches automatically) and Your
  library (counts and duration). Turning automatic transcription off makes every finish and import audio only.
- **Notices that exist only on iOS:** REC_INPUT_LOST, REC_COMPRESSION_FAILED, NOTES_UNREADABLE ("2 notes can't be
  read"), DL_PIN_UNAVAILABLE ("Model not available": the model host no longer offers the pinned model; update Zirmeto;
  no Retry, closable), "No speakers were detected" and "This audio can't be played" (a playback error at run time).
- **Titles by Apple Intelligence (D-1539, D123).** On iOS 26 and later, Apple's on-device model
  (`SystemLanguageModel.default`) may replace a title Zirmeto gave with a more specific one (`titleGeneration`
  `refined`). It adds no download and has no cloud fallback.
  - `AppleTitles` runs it once no recording or transcription is under way and Zirmeto is open. A transcription that
    ended in the background gets its title when the app comes back.
  - It needs Apple Intelligence to be available, and a transcript language that both the model (`supportsLocale`) and
    Zirmeto's check for vague titles know: English, Italian, French, German, Spanish or Portuguese. Japanese, Korean
    and Chinese notes keep their title until the check can tell their words apart. When the recognizer does not say the
    language, the words decide.
  - The model reads at most 1,200 code points, from four places in the transcript, without background voices or speaker
    names. Sampling is greedy, with at most 32 tokens of answer.
  - `AppleTitleCheck` takes a title only when it names at least two topics of that excerpt and nothing else. It refuses
    generic titles, refusals and invented names or numbers. On any doubt or error the title stays as it was.
  - `titleSource` `user` (typed, imported or from an earlier build) is never replaced, and a title made from words that
    have changed since is dropped.
- **Document info** adds "Made by" (an imported document's vendor). Its model row names Parakeet Ultra ("Parakeet
  Ultra, INT8") by the provenance model string, iOS's pin or Android's `<id> <precision>`
  (`ModelCatalog.speechModelNames`, as Android's `NoteMapping.modelName`), and Apple's speech model by its engine;
  any other model string shows its engine.

## Platform

### Navigation and screens

- **Split view.** Settings, Recently Deleted, Saved voices, Licenses and the model download are pushed routes, as on
  Android. On a regular width (iPad, or a large iPhone in landscape), the Library is a sidebar and the note opens
  beside it (`NavigationSplitView`), its row marked as selected. The detail column's first screen has no back button,
  since the Library it came from is beside it (`ScreenStack.selectedNoteID`, `hidesBackButton`). On a compact width it
  is one stack.
- **Back.** iOS has no system Back. The navigation bar's back button is titled after the screen below
  (`ScreenStack.below`), for example "Back to library", and VoiceOver reads that title. Back-to-clear and the other
  system-back tests do not apply.
- **State restoration.** The stack, the Library's search and Starred filter, the Note screen's search, its open sheet
  (with the text typed in Rename and Name a speaker) and its open question, and the dialogs of the Library, Recently
  Deleted and Saved voices are all kept with the scene. Android keeps them with `SavedStateHandle` and
  `rememberSaveable`. iOS restores a sheet only while what it was about still exists and still allows it. A system
  menu's open state is not restored.
- **Sheets and alerts.** Rename is a sheet with "Enter a title." under the field, because an iOS alert's text field
  takes no inline error. The Library and the Note screen share one Rename sheet and one rule. The confirmation "Stop
  transcription and move to Recently Deleted?" is presented from the root, so both screens share it.
- **The actions sheet** is a context menu (long press) with the same rows. Export is a submenu: the transcript
  formats (disabled, with the reason, without a transcript), Export Zirmeto document and Share original audio (Android's
  Save a copy rows), the audio always offered. The Note screen's menu has the same rows, and both show Transcribe
  again's "Adds version N. Speaker names carry over.". Its button is labelled "Share and more", as on Android.
- **Rename of a saved voice** is the same sheet as a note's Rename: 80 characters, "Enter a name." under the field, and
  Save only for a changed name, where Android uses its rename dialog.
- **Versions** rows read Android's "Transcribed 8 Oct, 15:40 · 4,812 words" and "Speakers merged · from version 1 ·
  8 Oct, 16:02". A version kind Android does not have (Edited passages, Previous transcript, …) shows its name, its date
  and its word count. Each iOS version records its language (D53.2), but the row does not show it yet; Android adds
  " · Italian" when it is known.
- **The Undo snackbar** stays 10 s, and 30 s while VoiceOver runs. iOS has no recommended-timeout setting. The message
  is also announced, and Undo is both a button and an action of the message.
- **Header.** The iOS wordmark and the serif headline stay. The headline reads "Notes" at accessibility text sizes.

### Language and copy

- **App language.** iOS sets an app's language in the Settings app, so the row shows the current language in its own
  words ("Português (Brasil)") and opens Zirmeto's page there. Android has a Phone / English / Italiano control.
  Without a choice there, Zirmeto follows the system's language (D50.1), using Foundation's matching:
  `LocalizationTests` checks that `pt` reads as pt-BR, pt-AO as pt-PT, es-MX as es and de as English.
- **Copy.** Shared Phase 1 strings (`MeetingPhase1`) use the pinned `cassini-ux` catalog; on iPad, `.iphone` strings
  ("The voiceprint stays on this iPhone.") fall back to `Speakers` device wording ("The voiceprint never leaves this
  device.") because Zirmeto also runs on iPad, as do remaining strings derived from Android's English ("Transcribe on
  this device", "Voiceprints stay on this device"). Dates have Android's forms
  (`DateLabels`): "Monday 5 Oct" in the Library and on the Note screen, "Deleted 2 Oct", "8 Oct, 9:41 AM", the year
  only for another year; the time of day follows the locale's 12- or 24-hour clock.
- **Failure copy.** Each stored failure code reads as Android's `error_*`, with iOS's own limits and names (LONG: about
  16 hours of speech, Share original audio). Some codes say something else because the platform differs: OPEN
  (Android asks to choose the file again, because its access to a picked file can lapse; iOS copies an import, so the
  message names the formats it reads), SAVE (Android saves through a file picker, so it asks for another location; iOS
  shares a file it made), SPACE (Android's is about room for a model; iOS's is about the device's storage), AUDIO and WAV
  (the formats AVFoundation reads), MODEL (Apple's speech model can be missing for the device, not only not downloaded)
  and SPEAKERS (Android's says no turns were found; iOS's says the step did not finish and the transcript is saved).
  INTERRUPTED, UNSUPPORTED_LANGUAGE, RESERVATION_LIMIT and CHECKPOINT_MISMATCH exist only on iOS.
- **No NO_ENCODER banner.** libopus is built into Zirmeto (`ZirmetoAudio`), so the encoder is always there.
- **String check.** Android lint fails on missing translations. iOS has `scripts/check-strings.sh`, which runs in
  `scripts/test.sh fast`. It fails on a value in any of the five translations that is missing, new, `needs_review` or
  empty, on a plural without its language's CLDR categories, on arguments that differ from the English, on a dropped
  "Zirmeto", on stale or missing keys, and on literals outside any table.

### Notifications and deep links

- Results are posted only while Zirmeto is in the background, silently. Each replaces the note's earlier one, as on
  Android's results channel. With previews hidden, the Lock Screen shows "A note was transcribed" and never the title.
  "Paused by iOS" and "Transcription stopped" carry Resume.
- There are no ongoing notifications. The recording uses a Live Activity, and on iOS 26 and later a drain uses the
  system's continued-processing progress. iOS 18 shows no drain progress outside the app.
- Notification permission is asked once (`NoticeCenter.askNotificationsOnce`, for every path): at the first
  recording, the first Transcribe from a screen, or the model download, and only while it is not decided.
  NOTIFICATIONS_OFF means denied. Before the first question, nothing counts as off.
- `zirmeto://note/<id>` and `zirmeto://recording` go through `DeepLinks.parse`. Android's `ACTION_VIEW` import is
  iOS's `onOpenURL` of a file.

### Look and accessibility

- **Palette (W1 draft preview).** The pinned Zirmeto sheet supplies cool grey light/dark grounds, navy light
  actions, a separate dark highlight and Record/error/status roles. `scripts/generate-brand-colors.py` turns
  byte-identical `ZirmetoShared/Brand/tokens.json` into the app/widget role table and native accent asset; CI checks
  generated output and immutable upstream bytes. All 53 roles are decided. The four desktop-only roles are listed
  as unused by name. Resting meeting cards use the generated derived card-rest, and neutral pills and secondary
  controls composite ink at 10% over their actual backdrop.
  Speaker slots are stored at first speech, including unnamed speakers; naming reveals the reserved blue, magenta,
  cyan, orange, violet or slate slot, while unnamed speakers remain stone. Saved voices keep their immutable save
  sequence through sorting, renaming and deletion. Portable speaker hints retain those meeting slots on export/import.
  Recording retains forced-dark brand ground, ink, secondary ink and control washes. Error washes match the Record
  wash; section-5 catalogue banners retain their specified amber. No provisional token or legacy palette remains.
  Fonts are system sans with Dynamic Type and tabular times. Card title/meta use headline/footnote (17/13 at default).
  `BrandTokenTests` checks the pin, both appearances and the native accent asset. `ContrastTests` follows Android's
  `ContrastTest`. It checks every
  pair a screen draws in light and dark (4.5:1 for text, 3:1 for large text and non-text), with tone tints composited
  over the surface under them.
- **Wide windows.** One `ReadableWidth.content` of 560 pt, Android's `MaxContentWidth`, applies to every screen. On
  iPad the Library is the split view's sidebar, which is narrower than the cap. There the search field's placeholder,
  Android's "Search titles and what was said", would wrap, so the field shows the longest of it, "Search titles and
  transcripts" and "Search" that fits on one line (also at large text sizes, where Android keeps the long one).
- **Accessibility audits.** Android runs the Accessibility Test Framework. iOS runs `performAccessibilityAudit()` on
  the same screens plus Recently Deleted and Saved voices, and checks for clipping at the AX5 text size in place of
  `LargeFontScaleTest`. The audit's pixel contrast check is not used, because its verdict changes from run to run on
  Liquid Glass. The tokens are checked instead. The six screens are audited on the iPad as well, beside the Library's
  sidebar. Each issue the audits let pass has its reason in `AuditFilter`: the system's status bar and keyboard, the
  two-line row title and preview, iPadOS's window resize handle, and element detection's unattributed reading of the
  transcript's inverted active word. Element detection runs in an audit of its own, before the other checks: in the
  same audit it could read the screen while the clipping check's text sizes were still being redrawn, and report
  text without an element.
- **Capped bars.** The player and the capture bar stop growing at AX1 and offer the Large Content Viewer. When Import
  and Record do not fit side by side, Import becomes a round icon, as on Android.
- **Transcript paragraphs** are one plain-text element each for VoiceOver and Voice Control. The word links are for
  taps only.
- **The active word** is drawn inverted with the text's background, not with a rounded rectangle.

### Playback

- **Skip interval** is 10 s, as on Android, for the bar, the lock screen and VoiceOver's slider steps.
- `AVAudioPlayer` opens a file synchronously, so an open cannot be overtaken while its file prepares. The Android
  tests about those races keep their order of events, with the open finished first.
- iOS has no audio focus. The adapter takes the audio session on play and gives it back on pause, unload and end. Only
  the start of an interruption pauses. Losing the output in use (Android's "becoming noisy") pauses too. Playback never
  resumes by itself.
- A reload is keyed on the file's size and modification date, because iOS has no document written in place.

### App Store

These have no Android counterpart; they are what App Store Connect reads from the build.

- **Privacy manifests.** `Zirmeto/Resources/PrivacyInfo.xcprivacy` declares no tracking, no collected data, and the
  required-reason APIs the code calls: UserDefaults (CA92.1, the app's settings), disk space (E174.1,
  the checks before recording, a checkpoint and a model install; 85F4.1, "Space for about N more" on the recording
  screen), file timestamps (C617.1, sizes and dates of files in the app container) and system boot time (35F9.1,
  `ProcessInfo.systemUptime` timing the playback position saves). The Live Activity extension links ZirmetoNotebook
  and has its own manifest, `ZirmetoActivity/PrivacyInfo.xcprivacy`, with C617.1 only: its binary references no
  UserDefaults. `AppStoreManifestTests` checks both in the built app.
- **Export compliance.** `ITSAppUsesNonExemptEncryption` is false: the app uses only HTTPS through `URLSession` and
  CryptoKit hashing, so no build waits for the encryption question.
- **Memory limit.** `Zirmeto/Zirmeto.entitlements` asks for `com.apple.developer.kernel.increased-memory-limit`, which
  raises the limit on devices that allow it. Android has no equivalent.
- **App Privacy answers.** "Data Not Collected", no tracking. Model downloads send no user data.

## Test map: decode rules

Each Android test below has an iOS test of the same name in `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests`,
marked `// ports: <AndroidTest>#<name>`. Android's tests run at 16 and 48 kHz where they do; so do the ports.

| Android (core/src/test/.../asr, .../checkpoint) | iOS suite | Tests |
|---|---|---|
| `SpeechWindowsTest` | `SpeechWindowsTests` | 17 |
| `DecodeSessionTest` | `DecodeSessionTests` | 7 |
| `WordGateTest` (including the three `TokenWords` cases) | `WordGateTests` | 20, and 4 iOS-only |
| `SeamMergeTest` | `SeamMergeTests` | 26 |
| `IncrementalTranscriptTest` | `IncrementalTranscriptTests` | 5 |
| `SpeechFeedTest` | `SpeechFeedTests` | 8 |
| `ProcessingSpeedTest` | `ProcessingSpeedTests` | 1 |
| `LongRunMeasurementTest` (gated by `ZIRMETO_MEASURE`) | `LongRunMeasurementTests` | 2 |

The word gate measures AC level (D26.1): it takes off the DC, the mean of at least 1 s around the word
(`WordGate.dcContextMs`), so an offset is not sound while a click of a few samples cannot move it. A DC under
half of `minActive` (`minDC`, 8 LSB) is left on: alone it cannot make a silent sample active, and speech's own mean
over a second stays under it, so a recording without an offset is gated exactly as Android gates it
(`aDCOffsetIsSilence`, `speechOverADCOffsetIsGatedAsWithoutIt`, `aClickAfterAWordDoesNotExtendIt`,
`aFewClickSamplesAreNotAWord`). Android's fixtures are kept, except the two that make the whole recording one steady
level (0.01 and 0.1), which is all DC: there the level alternates in sign, with the same magnitude.

iOS-only: `SpeechInputFilterTests` (D26.1's high-pass bit for bit against the spec's reference loop, its state across
calls, reset, the denormal guard and the windowed track), `DecodeConstantsTests` (every constant, the provenance strings, the restore and `TIMINGS` checks),
`AppleSpeechWindowsTests` (the Apple fallback's block reading and the checkpoint cadence) and `ParakeetDecodeTests`
(`Parakeet.transcribeWithDecoder`, which Android tests only through its job).

## Test map: Parakeet adapter and job

| Android | iOS suite | Notes |
|---|---|---|
| `ParakeetDecoderConfigTest` (2), `SileroDetectorConfigTest` (1) | `ParakeetDecoderConfigTests` (ZirmetoEngine) | Over the pure `ParakeetConfig`/`SileroConfig` that ZirmetoSherpa copies into the C structs; plus the `TIMINGS` rule, padding and cancel of `SpeechWordDecoder` |
| `CheckpointGoldenTest` | `CheckpointGoldenTests` | A version 2 golden; `aChangedLanguageNoLongerMatches` became `aChangedModelNoLongerMatches`; `anAppleEraCheckpointIsNotResumedWithUltra` adapts `aCheckpointOfParakeetV3IsNotResumedWithUltra` |
| `CheckpointStateTest` | `CheckpointStateTests` | The `recognition` member and its rules |
| `TranscriptionJobTest` (windows, fsync, stop and resume, stop before the first window, body limit, mismatch, `OutOfMemoryError`) | `TranscriptionJobParakeetTests` | Over a scripted recognizer and the real `IncrementalTranscript`; the failure mapping (`MEMORY`, `TIMINGS`, `MODEL`, `CANCELLED`) |
| `TranscriptionJobTest#aMissingSpeechDetectorIsFetchedAgainOnlyOnline` | `ParakeetTranscriberTests` (ZirmetoInference) | With the rest of the adapter: windows on the inference thread, consent and install, revision directory and sizes, the per-session check, memory, resume, cancel |
| — (D26.1) | `DCVectorTests` (hosted, `scripts/sherpa-bench.sh`) | The shared `dc-quiet-jfk-v1` vector and JFK at the failing microphone's level through the real Silero and Ultra, with and without the offset |
| `DeviceSmokeTest` FLEURS golden | `ParakeetJobTests` (hosted, `scripts/sherpa-bench.sh`) | A real job on the arm64 simulator against iOS's own golden (`ZirmetoTests/Goldens/fleurs-it-short.ios.json`), because the int8 kernels differ from the x86_64 emulator's; on 2026-10-15 its text equalled Android's golden word for word |

`Golden010`, the 0.1.0 provenance record, belongs to WP5 (provenance), with `provenanceEqualsThe010Record`. The job
tests about the sealed document have no iOS counterpart (see below); those about the voice clips and live voice
matching are in the [speakers test map](#test-map-speakers).

## Test map: speakers

Android's streaming speaker rules and draft naming, marked `// ports: <AndroidTest>#<name>`. The pure rules are in
`Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests`, the stores and the job in
`Packages/ZirmetoEngine/Tests/ZirmetoEngineTests`.

| Android | iOS suite | Tests |
|---|---|---|
| `TurnHistoryTest` | `TurnHistoryTests` | 3 |
| `SpeakerBudgetTest` (the bound of both patches: the JNI's and the iOS C API's) | `SpeakerBudgetTests` | 1 |
| `VoiceClipCacheTest#speakerSlotsKeepTheirIdsWhenTheOrderWithinAChunkChanges` (slot n is `<prefix><n + 1>`) | `SpeakerBudgetTests` | 1 |
| `SpeakerStatsTest`: `aDraftAppliesItsMergesFirst`, `withoutMergesTheDraftOverloadMatchesThePlainOne` | `SpeakerStatsTests` | 2 |
| `SpeakerNamingTest`: `aDraftMergeChangesTheDraftWithTheTargetsName`, `aDraftSaveRenamesAndRemembersANewOrBoundVoice` | `SpeakerNamingTests` | 2 |
| `CheckpointNamesTest` (all but `noteLocalVoicesAreNoLiveMatch`, see below) | `DraftNamesTests`, plus the Forget reducers | 29 |
| `ProgressTrackerTest`: `draftAppliesMergesAndLabelPrecedence`, `suggestionsOnlyForPlaceholderSpeakersWithALiveSuggestedMatch`, `noSuggestionsOnceNamingIsClosed`; `CheckpointRepositoryTest#draftTreatsAStoredPlaceholderAsNoName` | `ProgressTrackerTests` (over `DraftView`) | 4 |
| `NamesStoreTest` (eight cases), `CheckpointRepositoryTest#discardDeletesTheWorkDirectoryAndTheNamesInMemory`, `ProcessingCoordinatorTest#aDraftConfirmRacingTheJobsLiveUpdatesLosesNeither`, and the naming gate | `DraftNamesStoreTests` | 11 |
| `TranscriptionJobTest`: `aRejectedVoiceIsNeverSuggestedAgain`, `labelsFollowDraftNameThenAutoMatchThenPlaceholder`, `forgetEveryoneDuringTheRunDropsTheSavedVoices` | `TranscriptionJobLiveNamesTests` | 6 |
| `NoteViewModelTest#aDraftSpeakerIsNamedThroughTheDraftNames` | `NameSpeakerModelTests` | 1 |

How the draft's names go into the note (Android's adopt) is covered by `VoicesStoreTests`: a "Not X" is never
matched, the user's name wins over a match to someone else, a stored placeholder is no name, and a Remember choice
enrols the print, unless Forget everyone came after it.

iOS-only: `SpeakerBudgetTests` also pins Android's figures and `Diarization`'s settings, the filtering of a chunk's
segments (finite, slots 0..7, milliseconds cut toward zero and held to the chunk), and `Voiceprints.normalised`;
`ZirmetoSherpaTests` pins `SortformerConfig` and `VoiceprintConfig` against Android's settings. The native wrappers
run in `ZirmetoTests/SpeakerSmokeTests` (`scripts/speaker-smoke.sh`, env-gated, arm64 simulator): streaming
Sortformer over a 45.4 s mix of two FLEURS speakers (A, B, A) in the job's 28 s windows finds two speakers with A's
slot in both of A's spans; a diarizer restored from the state saved after the first window saves the same floats and
then returns the same turns as the original; an oversized or foreign state is refused; the whole-recording call
agrees; and CAM++ gives 512-dimension unit prints, the two speakers' cosine below Android's 0.72.

Differences in the wrappers: Android's draft `DraftName` effect carries the Remember choice as `""` (a new voice) or
a voice id; iOS uses `DraftVoice.new` or `.saved(id)`. The draft merge sheet has no version line (Android's `sealed`
is null; iOS sets `MergeUI.draft`). A draft "Not X" is `reject(…, draft: true)`, which `NamingCommit` leaves to
the draft path, as Android's `Reject.draft`. A chunk that is not 16 kHz or is longer than 28 s throws
`SherpaError.invalidAudio` where Android's `require` throws; a whole recording that is not 16 kHz also throws it,
where Android resamples (iOS's decoder already yields 16 kHz); cancellation is Swift task cancellation, checked around
each native call where Android checks the thread's interrupt.

## Android tests without an iOS port

- **`NoteViewModelTest#theExportAfterProcessDeathStillRuns`.** Android exports through a file picker, so the export
  waits for the picked target across a process death. iOS makes the file first and then offers the share sheet;
  nothing waits for a target, and a closed share sheet removes its file.

- **Room, SQLite and the sealed document:** `sqliteHasFts4WithUnicode61AndRemoveDiacritics`,
  `replacingTheCacheKeepsTheFtsDocid`, the adopt and marker cases of the queue and job tests, and `CheckpointData` and
  the word log.
- **Resampling:** `ResamplerTest`. iOS converts to 16 kHz with `AVAudioConverter` (see
  [Speech recognition](#speech-recognition)).
- **Draft naming, where iOS differs** (see [Speaker analysis](#speaker-analysis)):
  `CheckpointNamesTest#noteLocalVoicesAreNoLiveMatch` (live matching compares against the saved voices only),
  `TranscriptionJobTest#aNamesWriteFailureAtTheStartIsASaveFailureNotAnOpenOne` (a failed `names.json` write keeps the
  names in memory), and `NamesStoreTest#aChangeToAReleasedDraftIsNotWritten` and
  `aLateWriteNeverStoresAnOlderValue`: `DraftNamesStore` applies a change and writes the file under one lock, so a
  release or another write cannot come between them. `NamesStoreTest#aChangeAfterAdoptDoesNotCreateWork` is ported as
  `aChangeAfterTheJobIsDoneDoesNotCreateWork`, because iOS has no adopt step. The adopt cases
  (`TranscriptionJobTest#aCrashAfterTheMarkerLeavesAnAdoptableState`, `ReconcileOnStartTest#anAdoptedNoteForgetsItsDraftNames`
  and `theAdopterAloneForgetsTheDraftNames`) belong to the sealed document below.
- **`ProgressTrackerTest#aRestoredDiarizerKeepsMatchingPossibleAfterAnEarlierFailure`.** iOS has one Speakers &
  matching step (`speakersSkipped`) and no separate matching-skipped flag.
- **Android platform:** foreground-service types, a refused service start, the ongoing-notification tests,
  `belowApi33OnlyTheMicrophoneIsAsked`, `TrashViewModelTest#backCloses`, `LicensesBackTo`, the AAC file-limit tests,
  and the platform Opus encoder half of `PortableDocumentTest`.
- **Zstandard:** `ZstdModelTest`, which decodes the real seekable Zstandard diarizer. Its decoder comes with the speaker
  package; until then `ArtifactFetcherTest#aCompressedDownloadChecksOnceFromZeroToItsSize` runs with a stand-in format.
- **Races that cannot happen** with a synchronous `AVAudioPlayer` open are kept in their event order, with the open
  finished first. Purge races that need two threads are ported as the interleavings at the first step.
- **Restoration after process death** is covered by unit tests of the restore rules (`SavedNoteOverlay`,
  `NoteOverlay`, `SavedLibraryDialog`), not by a UI test. XCUITest's `terminate()` after sending the app to the
  background discards the scene's saved state.
## Whistle production bundle (D75.2)

iOS bundles the pinned published device/simulator arm64 Needle archives and Whistle weights in a private lazy-loaded
framework/resource set. The source archives retain minos27.0; the framework is linked for iOS 18.0 with exactly the
audited SDK26 import closure, backed by native parity on the iOS 26.0 and 18.2 simulators, the runtime export check
on 18.2 (every import resolves; 5 of 125 only through the host Mac's libraries) and hosted Whistle tests on 18.2, and the A12 measurement on iPadOS 26 (made with the 26.0-linked framework; owed again
for this one). Two AWS Device Farm runs on 2026-11-10 (iPhone 11 on iOS 18.6.2, iPhone 15 on iOS 18.0) loaded it
and transcribed the bundled English recording in a Debug build. No A12 on iOS 18 and no Release build has run it.
Whistle needs Armv8.1 atomics and Armv8.3 RCpc, so the A10 iPad (7th generation) on
iPadOS 18 gets no Whistle (below iOS 26 the app reads the CPU features from `sysctl`; both iOS 18 devices answered
1 for both keys, and no A10 has run the read). Android uses its own pinned arm64 input; neither mobile
platform claims x86_64 support from an arm64 archive. See [the bundle contract](../Whistle/README.md).

The iOS C API is in-process because ordinary iOS apps cannot spawn a recognition worker. A native abort can terminate
the app. The production FIR/HPF/Silero pipeline and default-limit A12/3GB memory gate passed. D78 starts new jobs
with bundled Whistle, then verified Parakeet on eligible devices. Jobs retain their backend across consent, restore
and queue rebuild. Low live memory is checked at admission/load/window and can recover without restarting. Apple's
hardware/locale/assets probe remains separate. The physical measurement did not include downloaded speaker models.
Settings and the first Whistle result use the coordinator's dismissible Parakeet suggestion only when the device
passes capability, memory and disk checks; its size comes from the speech-only pinned download plan.

### Meeting time (D95)

iOS follows the shared recordedAtUtc/offset DATE/local-label reader order. Invalid optional UTC values fall through without hiding words. Known meeting times sort by displayed calendar fields and resolved instant, then stable identity; unknown dates form the last group, ordered by creation only within that group. Local labels stay as written. The Library uses the shared “Date unknown” heading for sighted and VoiceOver users; individual rows, Note subtitles, Document info and text exports omit a repeated unknown-date label (the Note subtitle keeps duration). Date filters use recorded instants or the written calendar day of a local label, without inventing a zone. Legacy imported metadata is backfilled once using only checked manifest headers; warm catalogue loads never decode original transcript payloads. See [format pin](format-pin.md).
