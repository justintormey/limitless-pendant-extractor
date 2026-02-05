# Limitless Pendant BLE Batch Downloader

A Flutter iOS app for extracting audio data from the Limitless AI Pendant via Bluetooth Low Energy (BLE).

## Overview

This app connects to the Limitless Pendant's BLE interface and downloads raw audio data directly to the iPhone's filesystem. It's significantly faster than USB serial extraction (~100KB/s vs ~3KB/s).

## Features

- **BLE batch download** - Requests full data dump from pendant
- **Chunked streaming** - Writes directly to disk in 5MB chunks (no memory issues)
- **Auto file rotation** - Creates new files every 5MB to prevent data loss
- **Progress tracking** - Shows MB received, file count, and estimated audio duration

## BLE Protocol

- **Service UUID**: `632de001-604c-446b-a80f-7963e950f3fb`
- **TX Characteristic**: `632de002-...` (write commands)
- **RX Characteristic**: `632de003-...` (receive data)

### Commands

| Command     | Description          |
|-------------|----------------------|
| `0x01 0x01` | Start batch download |
| `0x01 0x02` | Stop download        |

## Usage

1. Build and run the app on an iPhone
2. Grant Bluetooth permissions
3. Tap "Scan for Pendant" to find the device
4. Tap "Connect" on the found pendant
5. Tap "Start Batch Download" to begin extraction
6. Wait for download to complete (UI shows progress)
7. Transfer files from iPhone to Mac via Xcode or Files app

## Output Files

Files are saved to the app's temp directory:

```text
/tmp/limitless_chunk_1_2026-02-04T14-30-00.bin
/tmp/limitless_chunk_2_2026-02-04T14-30-00.bin
...
```

To process on Mac:

```bash
# Concatenate all chunks
cat limitless_chunk_*.bin > full_dump.bin

# Extract audio (requires processing script)
python3 process_ble_dump.py full_dump.bin output.ogg
```

## Technical Notes

- Uses `flutter_blue_plus` library (v1.36.8)
- Streams directly to `IOSink` to avoid memory exhaustion
- File rotation prevents loss if app crashes
- UI updates only every 1MB to keep interface responsive

## Related Projects

- **Limitless Pendant Extractor** - USB serial extraction tool (Python)
  - Location: `/Users/justintormey/Documents/PROJECTS/Limitless Pendant Extractor`

## Requirements

- iOS 14.0+
- Flutter 3.x
- Limitless AI Pendant with BLE enabled
