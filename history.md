# Limitless Pendant Hack - Project History

## Project Overview
Reverse engineering the Limitless AI pendant to extract audio recordings after the service shutdown. The goal is to access raw audio files stored on the device without needing the Limitless app or services.

## Key Context & Decisions

### Architecture
- **Hardware**: Limitless AI Pendant (FCC ID: 2BL99-LSPT01)
- **Firmware**: Zephyr RTOS with USB serial console
- **Audio Codec**: Opus (config 23 - fullband CELT, 20ms frames, mono)
- **Storage**: FTL (Flash Translation Layer) on NAND flash (~95k pages)

### Major Decisions
1. **USB Serial approach** - Device exposes a Zephyr shell over USB-CDC at 115200 baud
2. **Direct sector reading** - Using `ftl read_sector` to dump flash data
3. **Protobuf parsing** - Audio frames are wrapped in a custom protobuf container
4. **Ogg Opus output** - Converting extracted frames to standard Ogg Opus format

### Technical Discoveries
- Storage sectors contain audio data from ~64,336 to ~97,509
- Each sector is 4KB containing multiple Opus frames
- Frame structure: `1a XX 08 YY 12 ZZ 22 WW b8...` (protobuf)
- Device disconnects during long read operations (instability issue)

## Current Status
🟢 **Active Extraction** - Two parallel extraction methods running

### Completed
- ✅ Identified USB serial interface and connected to Zephyr shell
- ✅ Mapped storage structure (FTL, sectors, pages)
- ✅ Located audio data sector range
- ✅ Reverse-engineered protobuf container format
- ✅ Extracted and decoded Opus audio to WAV
- ✅ Created Python extraction tools
- ✅ Documented the process
- ✅ Created batch extraction with auto-reconnection
- ✅ **64 audio files extracted** via USB (sectors 70016-76315, ~590MB)
- ✅ Created Flutter BLE app for faster extraction (see sister project)

### In Progress

- 🔄 USB extraction paused at sector 76315 (~24% complete)
- 🔄 BLE extraction running via Flutter iOS app (chunked streaming)

### Extraction Progress (as of 2026-02-04)

| Method     | Sectors     | Files     | Data   | Status  |
|------------|-------------|-----------|--------|---------|
| USB Serial | 70016-76315 | 64 OGG    | 590 MB | Paused  |
| BLE (iOS)  | Full range  | Streaming | ~8+ MB | Running |

## Unfinished Work

### Immediate Next Steps

1. Complete BLE extraction (currently running on iOS)
2. Resume USB extraction from sector 76316 to 95999
3. Combine and deduplicate audio from both methods
4. Process raw BLE data to extract Opus frames

### Future Enhancements

- [x] Batch extraction with automatic reconnection (DONE)
- [x] Bluetooth extraction support (DONE - Flutter iOS app)
- [ ] Session boundary detection (split audio by recording session)
- [ ] Timestamp recovery from metadata
- [ ] GUI tool for easier extraction

## Important Notes
- **Do NOT factory reset** the pendant - erases unsynced recordings
- Audio format confirmed as Opus (b8 TOC byte = config 23, mono)
- ~6 seconds of audio successfully extracted from 4 sectors (16KB)
- Tools saved in `tools/` directory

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

### Extraction Pipeline
1. Dump sectors: `python3 pendant_extractor.py dump --start N --count M`
2. Convert: `python3 pendant_extractor.py convert input.bin output.ogg`
3. ffmpeg converts Ogg to WAV automatically

### Sector Layout
- Oldest data: sector 1,832,544
- Newest data: sector 1,917,360+
- FTL head: 64,336 (start of readable data)
- FTL tail: ~97,509

## Project Structure

```text
Limitless Pendant Extractor/
├── extracted/           # 64 OGG/WAV files from USB extraction
├── flutter-ble-app/     # Flutter iOS app for BLE extraction
├── tools/               # Python extraction scripts
├── venv/                # Python virtual environment
├── README.md            # Project documentation
└── history.md           # This file
```

## Related Resources

- Omi (https://omi.me) - Open source wearable that reportedly supports Limitless pendant
- Based on previous ChatGPT research session
