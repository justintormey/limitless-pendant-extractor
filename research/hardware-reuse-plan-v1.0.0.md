# Limitless Pendant Hardware Reuse Plan

**Version:** 1.0.0
**Date:** 2026-03-15
**Question:** How can the Limitless Pendant hardware be reused for personal capture — both realtime (when phone-connected) and offline (recording recovery after reconnection) — without depending on Limitless/Meta services?

---

## Methodology

1. Reviewed existing project history (`history.md`) — BLE protocol, extraction tools, hardware details
2. Reviewed Omi open-source codebase (`BasedHardware/omi`) — specifically `limitless_connection.dart`, `models.dart`, `devices.dart`
3. Reviewed Omi changelog, help center FAQ, and integration documentation
4. Reviewed FCC filing for hardware identification (FCC ID: `2BL99-LSPT01`)
5. Searched GitHub for community firmware and integration projects

---

## Key Findings

### 1. What You Already Have

The prior reverse-engineering work is the strongest foundation here. You have:

- **BLE protocol fully mapped** — Service UUID `632de001-...`, TX/RX characteristics documented
- **Protobuf container format decoded** — Frame structure, timestamp markers, session boundaries
- **Batch extraction working** — The Flutter BLE app successfully dumped 319MB / 34 hours of audio
- **Codec identified** — Opus, config 23 (fullband CELT, 20ms frames, mono)
- **Zephyr shell access** — USB serial console for forensic work

### 2. Omi's Current Limitless Integration

Omi (`BasedHardware/omi`) has already reverse-engineered and implemented a substantial Limitless integration in Flutter/Dart. As of March 2026:

**What's implemented in `limitless_connection.dart`:**
- Realtime audio streaming (`_encodeEnableDataStream`, `performGetBleAudioBytesListener`)
- **Batch mode / offline storage sync** (`enableBatchMode()`, `disableBatchMode()`)
- Flash page download command (`_encodeDownloadFlashPages(batchMode: true)`)
- Storage status query (`getStorageStatus()` → oldest/newest page, free pages)
- Fragment reassembly (multi-packet BLE reassembly)
- Acknowledgment protocol (`acknowledgeProcessedData()`)
- Time sync on connect

**The critical gap — why offline sync isn't working:**

`performGetBleStorageBytesListener` (the base class method the Omi app uses for offline storage retrieval) **returns `null`** in the Limitless implementation. The `_flashPageController` stream that receives decoded flash pages from batch mode is implemented — but it's not connected to the app-level storage pipeline. Batch mode is half-baked at the integration layer.

In contrast, `performGetBleAudioBytesListener` (realtime) IS connected — which is why realtime works and offline doesn't.

**Changelog context:**
- Omi December 14, 2025: "Limitless now integrates seamlessly with the Omi app. Major bugs fixed, offline support now available." — This appears to be aspirational or partially deployed; the code gap above suggests it may not be reliable.

### 3. Hardware Identification

- **FCC ID:** `2BL99-LSPT01`, filed by Rewind AI, Inc. Internal photos filed December 2024, available June 2025
- **RTOS:** Zephyr (confirmed via USB shell)
- **BLE SoC:** Likely Nordic nRF52840 or nRF52833 (Zephyr + BLE 5.0 + audio codec suggest this; internal photos PDF available but not parsed here)
- **Audio:** Opus codec with onboard NAND flash storage (FTL layer, ~95k pages capacity)

Custom firmware is theoretically possible (Zephyr is open source, nRF52 has good tooling) but requires JTAG/SWD hardware access and carries bricking risk.

### 4. Community Landscape

No public projects exist for:
- Custom Limitless pendant firmware
- Omi offline sync patch specifically for Limitless

There are MCP servers and API tools, but these all depend on Limitless cloud services — not applicable since the account is deleted.

---

## Options Analysis

| Option | Description | Complexity | Risk | Outcome |
|--------|-------------|------------|------|---------|
| **A. Fix Omi integration** | Connect `_flashPageController` to storage pipeline; implement auto-batch-on-reconnect | Medium | Low | Full Omi app (transcription, memory, summaries) with offline sync |
| **B. Extend existing Flutter app** | Add realtime mode + auto offline sync to your existing BLE extraction app; plug into transcription | Medium | Low | Custom standalone app, full control |
| **C. Custom firmware** | Flash Zephyr-based firmware with USB mass storage or WiFi sync | Very High | High (bricking) | Maximum capability but complex |
| **D. Hybrid: own BLE layer + Omi backend** | Custom Flutter BLE integration, submit audio to Omi's WebSocket API for transcription | High | Medium | Best of both — control + AI features |

---

## Recommendation

### Phase 1 (Immediate): Fix the Omi Offline Sync Gap

**This is the 80% solution that already exists, just needs to be connected.**

The work is well-scoped:

1. **Fork `BasedHardware/omi`**
2. **In `limitless_connection.dart`**, implement `performGetBleStorageBytesListener` to:
   - Call `enableBatchMode()` on connect when `getFlashPageCount() > 0`
   - Stream flash pages from `_flashPageController` as raw bytes to the storage pipeline
   - Call `acknowledgeProcessedData()` as pages are consumed
   - Call `disableBatchMode()` when done, switch to realtime
3. **Wire reconnect logic** in the device manager to auto-trigger batch download on reconnection
4. **Test**: Disconnect pendant, make a recording, reconnect, verify Omi picks up the offline audio

This is entirely a Flutter/Dart change — no firmware modification, no new BLE protocol work.

**Submit as a PR to `BasedHardware/omi`** (open issue #5561 "Set-and-forget: auto-capture offline + auto-sync recordings reliably" is directly relevant). This benefits other Limitless pendant owners still using hardware post-Meta acquisition.

### Phase 2 (If Phase 1 Hits Walls): Standalone Flutter App

You already have the foundation:
- Existing BLE extraction app (`flutter_app/lib/main.dart`)
- Protocol decoded, Opus extraction working
- Reference implementation from Omi's `limitless_connection.dart`

Add:
1. **Realtime mode**: stream live audio frames → whisper.cpp or cloud STT
2. **Auto-sync on reconnect**: check flash page count, batch download, decode, transcribe
3. **Local storage**: SQLite for transcripts, file system for audio
4. **Transcription**: Options:
   - [whisper.cpp on-device](https://github.com/ggerganov/whisper.cpp) — privacy-first, no cloud
   - OpenAI Whisper API — easiest, costs money
   - Omi's backend WebSocket — free if you have an Omi account

### Phase 3 (Long-term): Evaluate Custom Firmware

Only pursue if:
- You need features unavailable via BLE (USB mass storage, WiFi sync, always-on without phone)
- You can confirm SoC identity from FCC internal photos (to select correct Zephyr board config)
- You have or can acquire a JTAG debugger

Not recommended until Phase 1/2 are complete.

---

## Implementation Blueprint for Phase 1 (Omi Fork)

### File to modify: `app/lib/services/devices/limitless_connection.dart`

**Replace this:**
```dart
@override
Future<StreamSubscription?> performGetBleStorageBytesListener({
  required void Function(List<int>) onStorageBytesReceived,
}) async =>
    null;
```

**With something like:**
```dart
@override
Future<StreamSubscription?> performGetBleStorageBytesListener({
  required void Function(List<int>) onStorageBytesReceived,
}) async {
  // Check if there are stored pages to download
  final pageCount = await getFlashPageCount();
  if (pageCount <= 0) return null;

  // Enable batch mode to start downloading stored flash pages
  await enableBatchMode();

  // Subscribe to flash page stream
  final subscription = _flashPageController.stream.listen((flashPage) {
    final opusFrames = flashPage['opus_frames'] as List<List<int>>? ?? [];
    for (final frame in opusFrames) {
      onStorageBytesReceived(frame);
    }
    // Acknowledge processed data
    final index = flashPage['index'] as int? ?? 0;
    acknowledgeProcessedData(index);
  });

  return subscription;
}
```

Also add to the device connection manager: after successful reconnect to a Limitless device, call `performGetBleStorageBytesListener` before switching to realtime streaming.

### Key device manager location to check:
- `app/lib/services/devices.dart` — `offlineStorage` capability bit (line 56) — ensure Limitless device reports this capability
- The device factory / `DeviceConnection` base class for the reconnect hook

---

## Open Questions

1. **Is `performGetBleStorageBytesListener` actually the right hook?** — The Omi offline storage pipeline might use a different entry point for devices that natively store flash pages vs. raw bytes. Worth checking how `omi_connection.dart` implements its SD card sync.
2. **Does batch mode + realtime conflict on the pendant?** — The `_encodeDownloadFlashPages` command sets both flags independently; unclear if the pendant supports simultaneous batch + realtime or requires sequential.
3. **Acknowledgment behavior** — Does ACKing pages cause the pendant to delete them from flash? If so, test carefully before full deployment.
4. **FCC internal photo** — The PDF at `fccid.io/2BL99-LSPT01` would confirm exact SoC, which is needed for any firmware work.

---

## Sources

- [Omi limitless_connection.dart](https://github.com/BasedHardware/omi/blob/main/app/lib/services/devices/limitless_connection.dart)
- [Omi models.dart (BLE UUIDs)](https://github.com/BasedHardware/omi/blob/main/app/lib/services/devices/models.dart)
- [Omi Third-Party Wearable Integration Docs](https://docs.omi.me/doc/integrations)
- [Omi FAQ: Limitless Pendant](https://help.omi.me/en/articles/13068083-faq-using-your-limitless-pendant-with-omi)
- [Omi Changelog](https://feedback.omi.me/changelog)
- [Omi GitHub Issues: Offline Sync #5561](https://github.com/BasedHardware/omi/issues/5561)
- [FCC Filing: Limitless Pendant LSPT01](https://fccid.io/2BL99-LSPT01/Internal-Photos/Internal-Photo-7877682)
- [Limitless Pendant Extractor — Project History](../history.md)
