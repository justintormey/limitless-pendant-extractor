# Standalone Flutter Companion App — Deep Research & Implementation Plan

**Version:** 1.0.0
**Date:** 2026-03-15
**Question:** How do we build a standalone Flutter iOS app that keeps the Limitless Pendant running almost all the time — realtime streaming when connected, offline catch-up sync on reconnect — without any dependence on Limitless/Meta or Omi infrastructure?

---

## Context

The user already has:
- A working Flutter BLE extraction app (`flutter_app/lib/main.dart`, 1776 lines)
- The full Limitless BLE protocol reverse-engineered (UUIDs, protobuf structure, ACK mechanism)
- Batch download working: 319MB / 34 hours extracted
- Python pipeline for Opus decode → WAV

This plan is for transforming that into a persistent companion app — always-on, automatic, transcribing.

---

## Target Architecture

```
Pendant Hardware
    │ BLE (batch mode or realtime mode)
    ▼
LimitlessConnection Service     ← manages connect/disconnect/reconnect
    │
    ├──► [On reconnect: pages > 0]
    │        BatchSyncManager   ← downloads offline flash pages
    │             │
    │             ▼
    │        OpusDecoder        ← Opus frames → PCM16
    │             │
    │             ▼
    │        Transcription      ← PCM16 → text (on-device Whisper)
    │             │
    │             ▼
    │        TranscriptStore    ← SQLite: timestamp + transcript + raw
    │
    └──► [After sync complete or no offline pages]
             RealtimeStream     ← stream live Opus frames
                  │
                  ▼
             OpusDecoder
                  │
                  ▼
             Transcription (sliding window)
                  │
                  ▼
             TranscriptStore
```

---

## Addendum: Transfer Speed & Concurrent Recording (2026-03-15)

### Why Was Transfer Slow?

**Root cause: the pendant firmware controls pacing, not iOS.**

On iOS, CoreBluetooth automatically negotiates MTU up to the peripheral's maximum — the app doesn't need to request it (unlike Android, where Omi's code explicitly calls `requestMtu(512)`). The pendant's BLE throughput is therefore governed by:
1. How many BLE notifications the pendant firmware sends per connection event
2. The negotiated connection interval (iOS default: ~30ms)
3. Whether the pendant waits for an ACK before sending the next page

The original BLE extraction session achieved ~90KB/s ("30x faster than USB serial"), which confirms the pendant CAN transfer at high rates. Slow sessions were likely due to BLE interference, distance, or a large backlog creating perceived slowness.

**Realistic throughput expectations:**

| Offline period | Size | @30KB/s | @60KB/s |
|----------------|------|---------|---------|
| 1 hour | ~18MB | ~5 min | ~2 min |
| 2 hours | ~37MB | ~10 min | ~5 min |
| 4 hours | ~74MB | ~20 min | ~10 min |
| 8 hours (sleep) | ~148MB | ~41 min | ~20 min |
| 36 hours (max capacity) | ~533MB | ~3 hr | ~1.5 hr |

**Flash storage cap**: The pendant holds ~36 hours of audio (95k pages × 1.4s/page). Going beyond 36 hours without syncing means old recordings are overwritten and lost.

**How to maximize throughput:**
1. `requestConnectionPriority(ConnectionPriority.high)` immediately after connect — requests shorter connection interval from iOS scheduler
2. Ensure pendant ACK strategy doesn't create round-trip stalls: use batch ACK every 50 pages (already implemented), not per-page ACK
3. Keep phone within 5 meters of pendant during sync (BLE throughput degrades with range)

### Can the Device Record New Audio While Downloading Stored Audio?

**Short answer: The protocol supports it; firmware needs testing.**

The `_encodeDownloadFlashPages` command has two independent boolean flags:
```
field 1 = batchMode (download stored pages)
field 2 = realTime (stream live audio)
```

The fact these are independent flags — not an enum — strongly implies the firmware can run both concurrently. The pendant writes NEW recordings to new flash pages while the BLE stack reads OLD pages. The FTL (Flash Translation Layer) on Zephyr handles concurrent read/write safely.

**However**: concurrent mode halves the available BLE bandwidth for each stream. At 60KB/s total:
- Batch download: ~30KB/s → 8h catch-up takes ~40 minutes instead of 20
- Live audio: ~30KB/s → more than sufficient for 18kbps Opus audio

**Recommended approach: test concurrent mode as the default.**

### Sync Strategy Recommendation

**Design for frequent small syncs, not rare large syncs.**

The background BLE reconnect (via `bluetooth-central` + `restoreIdentifier`) already delivers this for free:
- Pendant comes into phone's BLE range → iOS wakes app → app connects → starts sync
- If you carry your phone most of the day: catch-up periods are typically 0–2 hours → sync completes in 2–10 minutes in background
- **Overnight "sleep scheduling" is automatic**: if phone is on nightstand within BLE range of pendant (~10m), iOS reconnects throughout the night. No explicit scheduling needed.

**If you want to be explicit about scheduling:**

```dart
// Register a BGProcessingTaskRequest for overnight sync
BGTaskScheduler.shared.register(
  forTaskWithIdentifier: "com.yourapp.pendant-sync",
  launchHandler: { task in syncOfflineAudio(task) }
);
// Request to run the task when charging + overnight
let request = BGProcessingTaskRequest(identifier: "com.yourapp.pendant-sync")
request.requiresNetworkConnectivity = false
request.requiresExternalPower = true  // only when charging
request.earliestBeginDate = Calendar.current.date(byAdding: .hour, value: 2, to: Date())!
```

This is an enhancement for edge cases, not a necessity for the core design.

**State machine with concurrent mode:**

```
Reconnect → check page count
    ├── pages > 0: send batchMode=true, realTime=true
    │      ├── Flash page stream → decode → transcribe (background)
    │      └── Live audio stream → decode → transcribe (foreground)
    │      After flash pages stop (~10s silence on batch channel):
    │      → send batchMode=false, realTime=true
    │      → pure realtime from now on
    └── pages == 0: send batchMode=false, realTime=true
           → pure realtime immediately
```

**Show progress during sync:**
Display a progress bar during batch catch-up based on `getStorageStatus()` (oldest/newest page counts). The pendant reports these at connection time, so you can estimate time remaining.

---

## What Already Exists (Reuse)

### From `flutter_app/lib/main.dart`

| Component | Lines | Status | Notes |
|-----------|-------|--------|-------|
| BLE UUIDs | 37–42 | ✅ Keep | Confirmed match with Omi |
| `_FragmentAccumulator` | 9–15 | ✅ Keep | Multi-packet fragment reassembly |
| `_scanAndConnect` | 279–367 | ✅ Adapt | Solid scan logic; needs background support |
| `_connectToDevice` | 369–483 | ✅ Adapt | Time sync + device status on connect |
| `_handleNotification` | 520–589 | ✅ Keep | BLE rx handler; route to streams instead of files |
| `_trackPageIndexFromNotification` | 591–691 | ✅ Keep | Fragment reassembly + page index tracking |
| `_processReassembledPayload` | 693–718 | ✅ Keep | Protobuf outer envelope parse |
| `_processStorageBuffer` | 720–761 | ✅ Keep | Flash page extraction, timestamp parse |
| `_parseFlashPageTimestampMs` | 776–802 | ✅ Keep | Page timestamp extraction |
| `_updateRecordingDateFromEpochMs` | 804–821 | ✅ Keep | Date tracking |
| All `_encode*` methods | 860–1015 | ✅ Keep | BLE protocol encoding |
| `_startBatchDownload` | 1041–1138 | ✅ Adapt | Drives batch mode; replace file I/O with stream |
| `_stopAndSave` | 1140–1177 | ✅ Adapt | Mode switch back to realtime |
| Date filter logic | 1195–1210 | 🔄 Optional | Skip for now — always save everything |
| File I/O / state persistence | 133–275 | ⚠️ Replace | Replace with SQLite + proper storage |
| UI widgets | 1212–1776 | 🔄 Rebuild | Full redesign for companion app |

**Net reuse**: ~60% of the BLE/protocol code is directly reusable. The file I/O and UI need replacement.

---

## New Dependencies to Add

| Package | Purpose | Notes |
|---------|---------|-------|
| `opus_dart` + `opus_flutter` | Opus → PCM16 decoding | EPNW; wraps libopus via FFI; iOS supported |
| `whisper_ggml_plus` | On-device transcription | v1.4.1, updated March 2026; CoreML + Metal acceleration; requires 16kHz mono PCM |
| `sqflite` or `drift` | Transcript/session storage | SQLite; `drift` preferred for type safety |
| `path_provider` | App document directory | For model storage and transcript DB |
| `flutter_background_service` | Keep app alive in background | Dart isolate that keeps BLE + transcription running |

**Keep existing**: `flutter_blue_plus ^1.36.8` — already in pubspec, supports iOS background with `restoreState`.

---

## Critical Technical Details

### 1. Opus Codec Specifics

From existing research + Omi source:
- **Codec**: Opus CELT-only, config 23
- **Sample rate**: **16kHz** (Omi's `BleAudioCodec.opusFS320` → 320 samples at 16kHz = 20ms per frame)
- **Channels**: Mono
- **Frame size**: 20ms (320 samples at 16kHz)
- **Significance**: Whisper requires 16kHz mono PCM — **no resampling needed**

Opus decoder usage with `opus_dart`:
```dart
import 'package:opus_dart/opus_dart.dart';
import 'package:opus_flutter/opus_flutter.dart' as opus_flutter;

// Initialize
await opus_flutter.load();

// Create decoder once, reuse per session
final decoder = SimpleOpusDecoder(sampleRate: 16000, channels: 1);

// Per frame: List<int> opusFrame → Int16List pcm
final pcm = decoder.decodeFrame(Uint8List.fromList(opusFrame));
```

### 2. Transcription Strategy

**On-device**: `whisper_ggml_plus` — CoreML (NPU) + Metal (GPU) acceleration

```yaml
dependencies:
  whisper_ggml_plus: ^1.4.1
```

```dart
// Model setup (runs once, downloads ~150MB for base.en)
final whisper = WhisperGGML();
await whisper.loadModel('base.en', modelPath);  // or 'tiny.en' for faster

// Transcribe a segment (16kHz mono WAV bytes or file path)
final result = await whisper.transcribeAudio(audioPath: pathToWavFile);
```

**Key consideration**: `whisper_ggml_plus` currently requires a file path (not raw buffer). Strategy:
- Per flash page (~1.4 seconds): decode Opus frames → 16kHz PCM → write temp WAV → transcribe → delete temp
- Or accumulate several pages (e.g., 5–10 seconds = 3–7 pages) before transcribing for better context

**Segment size recommendation**: 10–30 seconds per transcription call. Flash pages are ~1.4s each, so buffer 7–21 pages before transcribing. This balances latency with transcription quality (Whisper works better with more context).

**Model selection**:
| Model | Size | Speed (iPhone 14+) | Accuracy |
|-------|------|--------------------|----------|
| `tiny.en` | ~75MB | ~0.1x realtime | Good |
| `base.en` | ~142MB | ~0.3x realtime | Better |
| `small.en` | ~465MB | ~0.8x realtime | Best for English |

Recommend starting with `base.en`. With CoreML acceleration on A-series chips, `base.en` transcribes 10s of audio in ~3s.

### 3. Mode Controller State Machine

```
[DISCONNECTED]
    │ BLE reconnect detected
    ▼
[INITIALIZING]
    │ Time sync + enable data stream
    │ Get storage status (oldest/newest page)
    ▼
    ├─ IF pages > 0 ──► [BATCH_SYNC]
    │                       │ Download all offline pages
    │                       │ Decode + transcribe as they arrive
    │                       │ ACK pages in batches of 50
    │                       │ When data stream goes silent for 10s:
    │                       ▼
    │                   [SWITCHING_TO_REALTIME]
    │                       │ Send: batchMode=false, realTime=true
    │                       ▼
    └─ IF pages == 0 ──► [REALTIME]
                            │ Stream live Opus frames
                            │ Buffer 10-30s → decode → transcribe
                            │ On disconnect:
                            ▼
                        [DISCONNECTED]
```

**Detecting batch sync completion**: The pendant stops sending data when all pages are downloaded. Detect via silence: if no BLE notifications arrive for 5–10 seconds after batch mode is enabled, assume sync is complete and switch to realtime.

### 4. iOS Background Mode

#### Required `Info.plist` additions:
```xml
<key>UIBackgroundModes</key>
<array>
    <string>bluetooth-central</string>
    <string>audio</string>
    <string>processing</string>
</array>
<key>BGTaskSchedulerPermittedIdentifiers</key>
<array>
    <string>com.yourapp.transcription</string>
</array>
```

#### `flutter_blue_plus` background setup:
```dart
// In main() before runApp:
await FlutterBluePlus.setOptions(
  restoreIdentifier: 'com.yourapp.limitless-pendant',
);
```

With `bluetooth-central` background mode + `restoreIdentifier`, iOS will:
1. Wake your app when the pendant comes in range (even from killed state)
2. Give ~10s to initiate connection
3. Keep your app alive while actively receiving BLE notifications

#### Background transcription:
Use `BGProcessingTaskRequest` (registered as `com.yourapp.transcription`) to schedule transcription jobs when the app is backgrounded. iOS schedules these during charging/idle periods.

For realtime use: the `audio` background mode keeps the app running while audio is being processed.

### 5. Pendant Page Acknowledgment (Critical)

The ACK mechanism tells the pendant what data has been processed:
- **DO NOT ACK unless you're certain data is saved** — ACK = pendant may delete those pages
- The existing checkpoint system (`_lastAcknowledgedPageIndex`) is the right pattern
- For the companion app: ACK only after transcript is written to SQLite
- ACK in batches of 50 pages (existing `_progressAckIntervalPages` constant)

---

## Database Schema

```sql
-- Sessions: one per recording period
CREATE TABLE sessions (
  id INTEGER PRIMARY KEY,
  started_at INTEGER NOT NULL,        -- Unix ms
  ended_at INTEGER,                   -- Unix ms (null if ongoing)
  source TEXT NOT NULL,               -- 'realtime' or 'batch'
  raw_bin_path TEXT,                  -- Path to raw binary if kept
  page_count INTEGER,
  acked_page_index INTEGER
);

-- Transcripts: one per ~10-30s audio segment
CREATE TABLE transcripts (
  id INTEGER PRIMARY KEY,
  session_id INTEGER REFERENCES sessions(id),
  recorded_at INTEGER NOT NULL,       -- Unix ms (from flash page timestamp)
  duration_ms INTEGER NOT NULL,
  text TEXT NOT NULL,
  confidence REAL,
  raw_opus_path TEXT                  -- Optional: keep raw Opus frames for replay
);
```

---

## Project Structure (Proposed)

```
flutter_app/
├── lib/
│   ├── main.dart                          # App entry, BLE background init
│   ├── services/
│   │   ├── limitless_protocol.dart        # All BLE encode/decode (from existing main.dart)
│   │   ├── limitless_connection.dart      # Scan, connect, reconnect, disconnect
│   │   ├── mode_controller.dart           # State machine: batch → realtime
│   │   ├── opus_decoder.dart              # Opus frames → PCM16
│   │   ├── transcription_service.dart     # Whisper integration
│   │   └── transcript_store.dart          # SQLite via drift
│   ├── models/
│   │   ├── session.dart
│   │   └── transcript.dart
│   └── ui/
│       ├── home_page.dart                 # Connection status + live transcript
│       ├── history_page.dart              # Browse past transcripts by date
│       └── settings_page.dart            # Model selection, language, storage
├── pubspec.yaml
└── ios/
    └── Runner/
        └── Info.plist                     # Background modes
```

---

## Implementation Sequence

### Step 1: Extract Protocol Layer (Half day)
Extract all `_encode*`, `_decode*`, `_processReassembledPayload`, `_processStorageBuffer`, `_parseFlashPageTimestampMs` from `main.dart` into `lib/services/limitless_protocol.dart`. These are pure functions — no state, no BLE dependencies. Tests can be written against them.

### Step 2: Extract Connection Layer (Half day)
Extract BLE scan, connect, notify subscription, `_FragmentAccumulator` into `lib/services/limitless_connection.dart`. Expose:
- `connect()` → connects and initializes pendant
- `Stream<List<int>> opusFrameStream` → realtime frames
- `Stream<FlashPage> flashPageStream` → batch pages
- `enableBatchMode()`, `enableRealtimeMode()`
- `getStorageStatus()` → page count
- `acknowledgePages(int upToIndex)`

### Step 3: Add Mode Controller (Half day)
`lib/services/mode_controller.dart` — implements the state machine above. Listens to connection events, checks page count, drives mode transitions, handles silence detection for batch completion.

### Step 4: Add Opus Decoder (Half day)
Add `opus_dart` + `opus_flutter` to pubspec. Write `lib/services/opus_decoder.dart`:
```dart
class OpusDecoder {
  late final SimpleOpusDecoder _decoder;

  Future<void> init() async {
    await opus_flutter.load();
    _decoder = SimpleOpusDecoder(sampleRate: 16000, channels: 1);
  }

  /// Returns PCM16 samples (Int16List) from a single Opus frame
  Int16List decodeFrame(List<int> opusFrame) =>
      _decoder.decodeFrame(Uint8List.fromList(opusFrame));

  /// Accumulate frames into a PCM buffer; returns WAV bytes when ready
  Future<Uint8List?> accumulate(List<int> opusFrame, {int targetMs = 15000}) {
    // Buffer decoded PCM; when >= targetMs of audio, return WAV header + PCM
    ...
  }
}
```

### Step 5: Add Transcription (1 day)
Add `whisper_ggml_plus` to pubspec. Write `lib/services/transcription_service.dart`:
- On first run: download `base.en` model (~142MB) to `getApplicationDocumentsDirectory()`
- `transcribeSegment(Uint8List wav16kHz) → Future<String>`
- Queue-based: accept PCM buffers, transcribe serially on a background isolate

### Step 6: Storage Layer (Half day)
Add `drift` to pubspec. Generate type-safe DB from schema above. `TranscriptStore`:
- `saveTranscript(Session, Transcript)` — called after each successful transcription
- `getTranscripts({DateTime? from, DateTime? to})` — for timeline UI
- `searchTranscripts(String query)` — full-text search

### Step 7: Background Mode Setup (Half day)
- Add UIBackgroundModes to `Info.plist`
- Add `restoreIdentifier` to FlutterBluePlus initialization
- Test: kill app, move pendant out of range, bring it back → verify auto-reconnect

### Step 8: UI Rebuild (1-2 days)
- Home: connection status dot, battery %, mode indicator (BATCH SYNCING / LIVE), current transcript rolling display
- History: date-grouped list of transcript segments, tap to expand
- Settings: Whisper model selector, language, export/share

---

## Risk Factors

| Risk | Likelihood | Mitigation |
|------|------------|------------|
| `opus_flutter` iOS build issues | Medium | `flutter_opus` as fallback; both wrap libopus |
| Whisper model too slow for realtime | Low | `tiny.en` for realtime, `base.en` for batch sync |
| Pendant ACK causing data deletion before save | Medium | ACK only after SQLite write confirmed |
| iOS kills background process during long batch sync | Medium | Checkpoint after every 50-page ACK; resume on next wake |
| BLE background wake not triggering in iOS 17+ | Low | Tested pattern; `bluetooth-central` mode is well-supported |
| Pendant simultaneously connected to another device | Medium | App detects and notifies user to disconnect elsewhere |

---

## Open Questions for Engineering

1. **Batch completion detection**: Currently only the "silence timeout" heuristic is proposed. Does the pendant send any end-of-batch signal? Check Omi's `limitless_connection.dart` for any `_handlePendantMessage` handling of batch-done events.
2. **Realtime + batch simultaneously**: Can both `batchMode=true` and `realTime=true` be set? This would allow downloading offline pages while also receiving live audio. Needs hardware testing.
3. **16kHz confirmation**: Verify pendant Opus sample rate against libopus decoder. Feed a decoded frame to `opus_dart` at 16kHz and check the PCM waveform looks correct.
4. **Flash page deletion on ACK**: Confirmed by the project history (`remote_cmd: Received delete_flash_page`). ACK carefully — write to DB first.

---

## Effort Estimate

| Phase | Work |
|-------|------|
| Protocol/Connection service extraction | ~1 day |
| Mode controller + background setup | ~1 day |
| Opus decoder integration | ~0.5 day |
| Whisper transcription integration | ~1 day |
| SQLite storage layer | ~0.5 day |
| UI rebuild | ~1-2 days |
| **Total** | **~5-6 engineering days** |

---

## Sources

- [Existing flutter_app/lib/main.dart](../flutter_app/lib/main.dart) — 1776 lines, batch downloader
- [Omi limitless_connection.dart](https://github.com/BasedHardware/omi/blob/main/app/lib/services/devices/limitless_connection.dart) — reference implementation, batch + realtime mode
- [opus_dart](https://github.com/EPNW/opus_dart) — Dart libopus wrapper
- [opus_flutter](https://pub.dev/packages/opus_flutter) — loads libopus on iOS
- [whisper_ggml_plus](https://pub.dev/packages/whisper_ggml_plus) — v1.4.1, CoreML+Metal, updated March 2026
- [flutter_whisper_kit](https://pub.dev/packages/flutter_whisper_kit) — iOS/macOS, WhisperKit, v0.3.0
- [FlutterBluePlus iOS background](https://github.com/boskokg/flutter_blue_plus/issues/846) — restoreState support
- [Apple CoreBluetooth Background Docs](https://developer.apple.com/library/archive/documentation/NetworkingInternetWeb/Conceptual/CoreBluetooth_concepts/CoreBluetoothBackgroundProcessingForIOSApps/PerformingTasksWhileYourAppIsInTheBackground.html)
- [Project history](../history.md)
