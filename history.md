# Limitless Pendant Extractor - Project History

## Project Overview
Reverse engineering the Limitless AI pendant to extract audio recordings after the service shutdown. The goal is to access raw audio files stored on the device without needing the Limitless app or services.

## Key Context & Decisions

### Architecture
- **Hardware**: Limitless AI Pendant (FCC ID: 2BL99-LSPT01)
- **Firmware**: Zephyr RTOS with USB serial console
- **Audio Codec**: Opus (config 23 - fullband CELT, 20ms frames, mono)
- **Storage**: FTL (Flash Translation Layer) on NAND flash (~95k pages)

### Major Decisions
1. **USB Serial approach** - Device exposes a Zephyr shell over USB-CDC at 115200 baud (~3KB/s)
2. **BLE approach** - Flutter iOS app for faster extraction (~100KB/s)
3. **Direct sector reading** - Using `ftl read_sector` to dump flash data
4. **Protobuf parsing** - Audio frames are wrapped in a custom protobuf container
5. **Ogg Opus output** - Converting extracted frames to standard Ogg Opus format
6. **Chunked streaming** - BLE app saves 5MB chunks to prevent memory issues

### Technical Discoveries
- Storage sectors contain audio data from ~64,336 to ~97,509
- Each sector is 4KB containing multiple Opus frames
- Frame structure: `1a XX 08 YY 12 ZZ 22 WW b8...` (protobuf)
- Device disconnects during long USB read operations (instability issue)
- BLE protocol: Service UUID `632de001-604c-446b-a80f-7963e950f3fb`
- Timestamps embedded as "Set device time to XXXXX" patterns in data

## Current Status
**Status check 2026-12-20:** Finished and closed. The recovery effort ended on 2026-02-17 with no trace of the 2026-02-12 and 2026-02-13 recordings; nothing has been done since apart from tests (2026-04-12) and the SemVer baseline (v0.1.0). Day to day use of the pendant now goes through `~/PROJECTS/PendantScribe`.

✅ **Complete (historical extraction)** - Audio successfully extracted and archived  
⚠️ **2026-02-15 ongoing recovery check** - current device state appears to expose only recent recordings

### Completed
- ✅ Identified USB serial interface and connected to Zephyr shell
- ✅ Mapped storage structure (FTL, sectors, pages)
- ✅ Located audio data sector range
- ✅ Reverse-engineered protobuf container format
- ✅ Extracted and decoded Opus audio to WAV
- ✅ Created Python extraction tools
- ✅ Documented the process
- ✅ Created batch extraction with auto-reconnection
- ✅ Created Flutter BLE app for faster extraction
- ✅ **BLE extraction complete** - 319MB raw data, 78 chunk files
- ✅ **Audio extraction complete** - 9 recording days, 34 hours of audio
- ✅ Consolidated project from two folders into one
- ✅ Created private GitHub repository
- ✅ Archived all extracted data (gitignored)

### Extraction Results (2026-02-04)

| Metric          | Value              |
|-----------------|---------------------|
| Recording Days  | 9 (Dec 2025 - Feb 2026) |
| Total Duration  | ~34 hours           |
| OGG Files       | 9 files, ~250MB     |
| WAV Files       | 9 files, ~11GB      |
| Raw BLE Data    | 78 chunks, ~387MB   |

### Dates Recovered
- 2025-12-12: 69.3 min
- 2025-12-27: 244.2 min
- 2025-12-28: 234.8 min
- 2025-12-30: 142.3 min
- 2026-01-01: 167.7 min
- 2026-01-29: 254.9 min
- 2026-01-30: 347.9 min
- 2026-02-01: 270.4 min
- 2026-02-04: 324.9 min

## Important Notes
- **Do NOT factory reset** the pendant - erases unsynced recordings
- Audio format confirmed as Opus (b8 TOC byte = config 23, mono)
- BLE extraction is ~30x faster than USB serial
- Extracted data is stored in `archive/` directory (gitignored)

## Technical Details

### USB Connection
```bash
screen /dev/cu.usbmodem1101 115200
```

### Key Shell Commands
```
storage status   - Storage stats
ftl status       - FTL journal info
ftl read_sector N - Hex dump sector N
```

### BLE Protocol
- **Service UUID**: `632de001-604c-446b-a80f-7963e950f3fb`
- **TX Characteristic**: `632de002-...` (write commands)
- **RX Characteristic**: `632de003-...` (receive data)

### Processing Pipeline
```bash
# Combine BLE chunks
cat limitless_chunk_*.bin > combined.bin

# List available dates
python3 tools/split_by_date.py combined.bin --list

# Extract specific dates
python3 tools/split_by_date.py combined.bin --start 2026-01-29 --end 2026-02-04 -o ./output

# Convert to WAV
for f in output/*.ogg; do ffmpeg -i "$f" "${f%.ogg}.wav"; done
```

### Sector Layout
- Oldest data: sector 1,832,544
- Newest data: sector 1,917,360+
- FTL head: 64,336 (start of readable data)
- FTL tail: ~97,509

## Project Structure

```text
Limitless Pendant Extractor/
├── tools/                    # Python extraction scripts
│   ├── extractor.py          # Main USB serial extractor
│   ├── split_by_date.py      # Split audio by recording date
│   └── ...
├── flutter_app/              # Flutter iOS app for BLE extraction
│   ├── lib/main.dart         # BLE download app
│   ├── ios/                  # iOS project files
│   └── pubspec.yaml          # Flutter dependencies
├── archive/                  # Extracted data (gitignored)
│   ├── audio_ogg/            # Extracted OGG files
│   ├── audio_wav/            # Converted WAV files
│   ├── ble_raw/              # Raw BLE dumps
│   └── usb_extracted/        # USB extracted files
├── requirements.txt          # Python dependencies
├── README.md                 # Project documentation
└── history.md                # This file
```

## Repository

- **GitHub**: https://github.com/justintormey/limitless-pendant-extractor
- **Created**: 2026-02-05

## Related Resources

- Omi (https://omi.me) - Open source wearable that reportedly supports Limitless pendant

## 2026-02-15 Recovery Update (USB Focus)

### Goal
Prioritize reliable data recovery over BLE app iteration. Run long USB extraction and verify whether older recordings still exist on current device state.

### What Changed
- Updated `tools/extractor.py` to support:
  - Auto-detect serial devices (`/dev/cu.usbmodem*`, `/dev/cu.usbserial*`, `/dev/cu.SLAB*`)
  - Explicit `--device` override
  - Ascending or descending sector ranges based on `--start`/`--end`
- Switched to logfile-backed runs so progress can be tailed live.

### Live Run Command
```bash
source venv/bin/activate
python3 tools/extractor.py --device /dev/cu.usbmodem1101 --start 95853 --end 70016 --batch 100 --delay 2.5 2>&1 | tee pendant_usb_extract.log
```

Monitor:
```bash
tail -f pendant_usb_extract.log
```

### Findings So Far
- USB descriptor confirms the pendant is exposing **CDC ACM serial** (`/dev/cu.usbmodem1101`), not USB mass storage.
- Device-side status observed earlier in this session:
  - `oldest_flash_page = 25`
  - `newest_flash_page = 192`
  - Approx available pages: `167` (matches only a few minutes of audio)
- Newest-first scan is reading many top sectors as `empty` (e.g., through sector ~`95262` at ~2.3%), consistent with limited currently retained data.

### Working Conclusion
- Current behavior is consistent with a small remaining recording window on-device, not a transfer-path bug.
- Continue full descending scan to confirm whether any non-empty older sectors exist before concluding data loss.

## 2026-02-16 USB Forensics Update

### What Was Verified
- Full `ftl get_page` map scan over sectors `0..5000` found exactly `426` mapped sectors:
  - `0..2`
  - `4`
  - `793..1214`
- No sectors above `1214` were mapped in that scan window.
- A complete mapped-sector dump was captured:
  - `extracted/mapped_dump_20260216_150412.bin` (~1.7 MB)
  - `extracted/mapped_dump_20260216_150412.csv`
  - `extracted/mapped_dump_20260216_150412_summary.json`
- Opus parser result over all mapped sectors: `frame_hit_count = 0`.

### Strong Indicators Found In Dump
- Device logs embedded in storage include:
  - `remote_cmd: Received delete_flash_page, older than index:24`
  - `remote_cmd: Received delete_flash_page, older than index:1918387`
  - repeated `bt_data_comm: [Real-time] -ERANGE: Resetting page index to latest written`

### Current Interpretation
- USB transport is functioning correctly.
- The old extraction range (`~70016..95999`) is no longer valid for this device state.
- Present mapped content appears to be metadata/log records rather than decodable Opus audio payloads in the prior format.
- Older recordings are likely no longer resident in flash (or are no longer represented in the prior parsable layout).

## 2026-02-17 Active-Chip Recovery Update

### What Was Confirmed
- The serial shell currently reports:
  - `@OLDEST 25`
  - `@NEWEST 709`
- `flash page read` behavior depends on `flash set_active_cs` value.
- Using mismatched chip selection can produce all-zero pages and false negatives.
- `storage status` pages are relative to Storage Area 2 (`start_page=768`):
  - absolute flash page = `768 + relative_page`
  - example: `@NEWEST 711` => absolute page `1479`

### Tooling Changes
- Updated `tools/flash_page_dump.py` to support:
  - `--active-cs <N>` (runs `flash set_active_cs <N>` before page reads)
  - summary output now includes `active_cs`
- Updated `flash_recovery_workflow.md` to require `--active-cs 1` for this unit.

### Validation Runs
- Zero-heavy probe (before active chip pinning):
  - `extracted/flash_dumps/20260217_140239_probe_current_hot_window` (`680..720`, `nonempty_pages=0`)
  - `extracted/flash_dumps/20260217_140520_probe_prev_nonempty_window` (`1180..1200`, `nonempty_pages=0`)
- Pinned active chip sanity checks:
  - `extracted/flash_dumps/20260217_140948_sanity_cs2_short`
  - `extracted/flash_dumps/20260217_141049_sanity_cs1_short_retry`
- Diff between those two short runs shows all pages changed:
  - `changed_pages=6` (`680..685`)

### Practical Guidance
- Always pin active chip during forensic dumps to avoid reading the wrong target.
- Because `allow_recording_on_usb: 0`, controlled “before vs after recording” tests require:
  1) dump baseline over USB
  2) unplug USB and record
  3) reconnect USB and dump post-recording

## 2026-02-17 Post-Export Continuation (Raw Recovery)

### Completed Export + Decode
- Full corrected-window dump completed:
  - `extracted/flash_dumps/20260217_142337_full_current_window_abs_793_1479`
  - `page_count=687`, `failures=0`, `nonempty_pages=687`
- Combined payload built:
  - `.../combined.bin` (`2,813,952` bytes)
- Date-aware extraction result:
  - `Found 2 timestamp markers`
  - `Extracted 2101 frames across 1 dates`
  - `2026-02-15: 42.0 sec` (`2026-02-15.ogg`, converted to `2026-02-15.wav`)

### Where Audio Frames Were Found
- Frame-bearing pages in this run were sparse and localized:
  - first/last: `1307..1447`
  - pages with frames: `30`
  - total decodable frames (strict extractor): `2100`

### Full-Area Sparse Probe
- New sparse survey over full Storage Area 2 absolute range (`768..95999`) with step `1024`:
  - artifact: `extracted/flash_dumps/20260217_152725_sparse_probe_area2_step1024.json`
  - sampled pages: `94`
  - non-empty samples: `94` (data structures exist across whole area)
  - `b8`-positive samples: `7`

### Candidate Region Validation
- Focused high-range dump around strongest sparse candidate:
  - `extracted/flash_dumps/20260217_153335_probe_high_candidate_93952`
  - `page_count=101`, `nonempty_pages=101`, but `0` decodable Opus frames
- Additional quick region scans (`±16` pages) around sparse candidates:
  - centers: `15104, 17152, 20224, 30464, 40704, 93952, 95999`
  - each region had some `b8` bytes but `0` decodable frames
  - control region near known audio (`~1370`) correctly returned dense frame hits

### Current Interpretation
- Decodable audio currently recoverable from raw flash is limited to a short segment on `2026-02-15` (about `42s`).
- Other non-empty regions appear to contain structured metadata/log payloads (not parsable as prior Opus frame layout).

## 2026-02-17 Last-Chance Pass (All Transferred Artifacts)

### Scope
- Ran a fresh exhaustive scan over all known `.bin` transfer artifacts:
  - project `archive/`
  - project `extracted/`
  - desktop `limitless*` folders
- Total scanned: `2587` `.bin` files.

### Artifact
- `extracted/last_chance_pass_20260217_181555.json`

### Results
- `has_2026_02_12 = false`
- `has_2026_02_13 = false`
- No ASCII date string hits for `2026-02-12` or `2026-02-13`.
- Aggregate frame dates detected:
  - `2025-12-08`
  - `2026-01-01` (fallback bucket for frames without nearby timestamp marker)
  - `2026-01-23`, `2026-01-24`, `2026-01-26`, `2026-01-27`
  - `2026-02-01`, `2026-02-02`, `2026-02-03`, `2026-02-04`
  - `2026-02-14`, `2026-02-15`
- Aggregate marker dates detected:
  - `2025-12-08`
  - `2026-01-23..2026-02-04`
  - `2026-02-14`, `2026-02-15`

### Conclusion
- As of this pass, there is no evidence of recoverable `2026-02-12` or `2026-02-13` recordings in any currently transferred artifact.
