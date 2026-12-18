# CLAUDE.md

## Project Overview

AuphonicApp is a native macOS application (SwiftUI) that batch-processes audio through the Auphonic API. It has **two modes** (`AppMode`, persisted in `SettingsManager.appMode`, switched in the toolbar):

- **Standard mode** — the general workflow: every file is uploaded as a whole, one production per file, and downloaded again in the chosen output format (`StandardModeConfig` + `StandardModeView`, `BatchWorkflow.processFileDirect`). No channel surgery, no grouping.
- **Mix Preparation mode** — the film-set workflow it was originally built for: process individual channels of multichannel broadcast WAVs (BWF, typically 32-bit float, 2–10 channels) and write them back into untouched copies of the originals, configured per group.

**Input** (`AudioFileTypes`, mode-dependent): Standard mode takes anything Core Audio can decode (WAV/BWF, AIFF, CAF, MP3, AAC/M4A, ALAC, FLAC …) — `AVAudioFile` decides what really opens — plus **QuickTime/MPEG-4 videos** (.mov, .mp4, .m4v). Mix Preparation accepts **WAV only**, because its output is a copy of the original with channels patched into the RIFF data chunk; switching into it drops non-WAV files from the batch.

**Video in Standard mode** (`VideoContainer`, `BatchFile.isVideo`): only the first audio track is uploaded (decoded through `AVAssetReader` to WAV so the edit list is applied the way a player does — `AVAudioFile` ignores it), Auphonic is always asked for `wav-24bit` and cutting is forced off, and the result is written as PCM at movie time zero into a remux of the original: video, timecode and other tracks pass through sample for sample (`AVAssetReader`/`AVAssetWriter` passthrough, verified byte-identical with ffmpeg on Blackmagic HEVC clips), container metadata is carried over, the output keeps the original file name and container. AAC is deliberately *not* passed through or re-encoded: camera edit lists plus AAC encoder delay shifted a passed-through track by 20–40 ms in tests. Videos without an audio track are rejected at intake. MPEG-4 cannot hold a timecode track, so it is dropped there.

Core invariants of Mix Preparation mode:

- **Originals are never modified.** Output = byte-for-byte copy of the original with only the processed channels' samples patched in the data chunk (`ChannelReplacer`). Untouched channels and all metadata chunks (bext timecode, iXML track names, etc.) stay bit-perfect; the container keeps its sample format (incl. 32-bit float).
- **Files are grouped for batch configuration.** Files are sorted by BWF timecode (bext TimeReference) and consecutive runs with the same channel count form a `FileGroup`; API settings are configured once per group.
- **Two production modes, switchable per group** (`ChannelConfig.productionMode`):
  - *Singletrack*: one mono production per selected channel (24-bit output). Channels must never share an upload — Auphonic support confirmed singletrack treats a stereo file as one finished mix.
  - *Multitrack*: one production per file, every selected channel uploaded as its own track (per-track denoise/leveler + master gate/crosstalk damping). Bills one 3-min minimum per file instead of per channel, but Auphonic currently exports individual tracks as **16-bit** (verified for both wav.zip and flac.zip) — 24-bit request pending with support.
- Multitrack always exports the individual tracks (written back into their own channels). Optionally the master mixdown is downloaded too (always requested with `mono_mixdown: true`) and written into a user-chosen channel of the output file.

## Build & Run

```bash
# Build
xcodebuild -project AuphonicApp.xcodeproj -scheme AuphonicApp build

# Run tests
xcodebuild -project AuphonicApp.xcodeproj -scheme AuphonicApp test

# Or open in Xcode
open AuphonicApp.xcodeproj
```

- **Target:** macOS 26.2+
- **Swift version:** 5.0
- **No external dependencies** — pure Swift + Apple frameworks (SwiftUI, AVFoundation, AppKit)

## Architecture

MVVM pattern with a service layer:

- **Models/** — `AppMode` (Standard / Mix Preparation), `BatchFile`/`FileGroup`/`FileGrouper` (file metadata + timecode grouping), `ChannelConfig` (per-group channel selection, packing into `UploadJob`s), `StandardModeConfig` (Standard mode settings + output format), `AuphonicModels.swift`, `OutputFormat.swift`
- **Views/** — SwiftUI views + `AppViewModel` (`@Observable`); `FileListView` (flat list in Standard mode, grouped in Mix Preparation), `StandardModeView` (Standard mode settings + output format), `ChannelConfigView` (per-group config), `ManualOptionsView` (Auphonic algorithm settings, holds `ManualOptionsState`)
- **Services/** — `AuphonicAPIClient` (API-key bearer auth, singletrack + multitrack productions, streamed multipart upload), `AudioFileTypes` (accepted input formats), `ChannelReplacer` (in-place channel patching), `WavChunkCopier` (RIFF chunk read/write, bext timecode, iXML track names/timecode rate), `ZipArchive` (minimal ZIP reader for the tracks archive), `AudioPlayerService`, `SettingsManager`, `NotificationService`
- **Processing/** — `BatchWorkflow`, one run loop with two per-file paths:
  - *Standard mode* (`processFileDirect`): upload the file as it is → poll → download → save under the original base name with the chosen format's extension
  - *Mix Preparation*: extract channels (chunked, format-preserving) → *singletrack*: one production per channel (max 3 concurrent) / *multitrack*: one production with all tracks, unzip the tracks archive and map files back to channels → `ChannelReplacer` writes the output into the chosen destination folder under the original file name

### Unreliable connections

- Every API step of `BatchWorkflow` runs through `retrying(_:file:operation:)`; `NetworkRetry` decides which errors are temporary (connection errors: 20 attempts, HTTP 408/425/429/5xx: 6, everything else final). New API calls in the workflow belong in there too.
- After a connection error the workflow waits, without a limit, until `AuphonicAPI.isReachable()` succeeds. It asks the server instead of `NWPathMonitor`, because behind a hotspot the Mac stays "connected" while the phone has no reception.
- Uploads always restart from zero (Auphonic has no resumable upload); `UploadMonitor` gives up on one that moves no data for 60 s. Downloads resume: the client keeps URLSession resume data per download URL. Auphonic redirects downloads to Cloudflare R2, which supports ranges.
- **Upload format** (`SettingsManager.uploadFormat`, Settings ▸ Upload, default FLAC): `UploadCompressor` packs uncompressed uploads as FLAC with Core Audio's encoder, in all three paths (whole file, per channel, multitrack tracks named `<trackId>.flac`). 16/24-bit is bit-exact, 32-bit float becomes 24-bit (error below -144 dBFS; Auphonic returns 24-bit at most). FLAC clips above full scale, so a file with peaks over 0 dBFS, like anything else that cannot be converted, is uploaded unchanged. Measured on the `Testfiles/` channels: 38 % of the float WAV size; Auphonic's result differs from a WAV upload by -105 dB, about its own run-to-run variation. Only the upload changes, never the requested output or what is written to disk. UI tests run with `.original`.
- A repeated start first checks the production's status, so a lost answer never starts (and bills) a production twice. Observed states: created 9, uploaded 10, started 1.

## Key Patterns

- Modern Swift concurrency (async/await) throughout
- `@Observable` macro for reactive state
- Swift Testing framework (`@Test` macro) for tests
- App is sandboxed with network + user-selected file access entitlements
- RF64/BW64 (>4 GB WAVs) are detected and rejected with a clear error (not yet supported)

## Tests

Test files in `AuphonicAppTests/` covering the API client, models, channel packing (`ChannelConfigTests`), grouping/extraction/replacement round trips with generated WAVs (`BatchProcessingTests`), WAV chunk handling, settings, formats, credits, and the offline Auphonic simulation (`SimulatedAuphonicAPITests`). Uses `@testable import AuphonicApp`. Real sample recordings live in `Testfiles/` (untracked).

### Live network tests (`LiveNetworkTests`)

Run the real client and workflow against the real API while `Tools/chaos_proxy.py` cuts, stalls and blocks the connection (TLS stays end to end). Skipped unless requested; they use the token stored in the app, cost credits (11 productions per run) and delete their own `network-test-*` productions. Restart the proxy before every run, its scenarios count connections:

```bash
python3 Tools/chaos_proxy.py &
TEST_RUNNER_AUPHONIC_LIVE_TESTS=1 xcodebuild -project AuphonicApp.xcodeproj -scheme AuphonicApp test \
  -parallel-testing-enabled NO -only-testing:AuphonicAppTests/LiveNetworkTests
```

### UI tests (`AuphonicAppUITests/`)

End-to-end XCUITest suites that drive the real app against `SimulatedAuphonicAPI` (in the app target, active only with the `-AuphonicUITestMode` launch argument; see `UITestEnvironment` for the environment keys). The simulation renders every output as *input × 0.5* in the requested format, delivers multitrack tracks as 16-bit WAV in a stored ZIP plus a mono mixdown, and writes an `api-log.json` of every call into the app's container, which the tests read back.

- `StandardModeUITests`, `MixPreparationUITests`, `ErrorHandlingUITests` — add files, every output format, presets, Settings JSON, test drive, cancel, grouping, singletrack/multitrack/mixdown, per-channel settings, failure scenarios, missing token → Settings, housekeeping. Outputs are checked on disk: chunk layout and metadata byte-identical, untouched channels bit-perfect, processed channels within quantization of the expected value (`OutputAssertions.swift`). Tests using `Testfiles/` recordings skip when the folder is absent.
- Both the app and the test runner are sandboxed. Fixtures (`WavFixture`, a byte-level BWF writer) are written into the runner's container and handed to the app through the real **Add Files** open panel (Cmd+Shift+G to a path); the destination folder goes through the **Process** panel the same way (`AppDriver.swift`).
- UI tests take over mouse and keyboard and press **Hide Others** at launch; don't use the Mac during a run (~25 min for all three suites). After a reboot, if the runner fails with "Timed out while enabling automation mode", `kill` the `testmanagerd` process and rerun.
- Controls carry accessibility identifiers (`toolbar.*`, `sidebar.*`, `file.<name>` rows, `group.<n>`, `card.<title>` → `card.toggle` / `picker.<label>` / `slider.<label>`, `channel.<n>`, `checkbox.<label>`, `mixdown.target`, `preset.picker`, `status.text`, `credits.*`, `settings.*`). SwiftUI alert text fields drop identifiers; the Settings `Switch` toggles on click but its accessibility value stays 0.
