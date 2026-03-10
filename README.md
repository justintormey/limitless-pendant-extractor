# Limitless Pendant Audio Extractor

Extract and preserve your audio recordings from the Limitless AI Pendant.

## Overview

The Limitless AI Pendant is a wearable audio recording device. When the official Limitless service is unavailable or discontinued, this tool allows pendant owners to extract their personal recordings directly from the device.

This project provides **two extraction methods**:
1. **USB Serial** - Direct connection via USB cable (~3KB/s, very stable)
2. **BLE (Bluetooth)** - Wireless via iOS app (~100KB/s, faster but requires iOS device)

## Project Structure

```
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
└── README.md                 # This file
```

## Requirements

### For USB Extraction (Python)
- macOS (tested on macOS 14+)
- Python 3.8+
- ffmpeg (for WAV conversion)
- Limitless AI Pendant connected via USB

### For BLE Extraction (Flutter)
- macOS with Xcode 15+
- Flutter 3.x
- iOS device (iPhone/iPad) with Bluetooth
- Limitless AI Pendant (charged)

## Installation

### Python Tools

```bash
# Clone the repository
git clone https://github.com/justintormey/limitless-pendant-extractor.git
cd limitless-pendant-extractor

# Create virtual environment
python3 -m venv venv
source venv/bin/activate

# Install dependencies
pip install -r requirements.txt

# Ensure ffmpeg is installed
brew install ffmpeg
```

### Flutter App

```bash
cd flutter_app

# Get Flutter dependencies
flutter pub get

# Install iOS pods
cd ios && pod install && cd ..

# Build for iOS
flutter build ios

# Or open in Xcode
open ios/Runner.xcworkspace
```

## Usage

### Method 1: USB Serial Extraction

1. **Connect your pendant** via USB cable
2. **Verify connection**:
   ```bash
   ls /dev/cu.usbmodem*
   ```
3. **Run the extractor**:
   ```bash
   source venv/bin/activate
   python3 tools/extractor.py
   ```
4. **Find your audio** in the `archive/` directory

#### USB Extractor Options

| Option | Description | Default |
|--------|-------------|---------|
| `--start` | First sector in range (inclusive) | 70016 |
| `--end` | Last sector in range (inclusive) | 95999 |
| `--batch` | Sectors per audio file | 100 |
| `--delay` | Seconds between reads | 2.5 |
| `--device` | Serial device path (auto-detected if unavailable) | /dev/cu.usbmodem1101 |
| `--resume` | Resume from saved progress | - |
| `--retry-failed` | Retry only failed sectors | - |

`--start` and `--end` can run in either direction:
- `--start 70016 --end 95999` reads oldest to newest
- `--start 95999 --end 70016` reads newest to oldest

#### Live Monitoring (USB)

Run extraction with a logfile:

```bash
cd limitless-pendant-extractor
source venv/bin/activate
python3 tools/extractor.py --device /dev/cu.usbmodem1101 --start 95999 --end 70016 --batch 100 --delay 2.5 2>&1 | tee extraction.log
```

Watch progress in another terminal:

```bash
tail -f extraction.log
```

### Method 2: BLE Extraction (iOS App)

1. **Build and run** the Flutter app on your iPhone via Xcode
2. **Grant Bluetooth permissions** when prompted
3. **Connect** - Tap "Connect to Pendant" and wait for discovery
4. **Download** - Tap "Start Batch Download"
5. **Monitor** - Watch the UI for progress and dates captured
6. **Transfer** - Use Xcode's device file browser to copy `.bin` files to Mac
7. **Process** - Run `split_by_date.py` to extract audio

#### BLE App Features

- **Chunked streaming** - Saves 5MB chunks to prevent memory issues
- **Resume support** - Can continue interrupted downloads
- **Date tracking** - Shows recording dates as they're captured
- **Target date indicator** - Highlights when your desired dates are reached

### Processing BLE Data

After transferring `.bin` files from iOS:

```bash
# Combine chunk files
cat limitless_chunk_*.bin > combined.bin

# List available dates
python3 tools/split_by_date.py combined.bin --list

# Extract specific date range
python3 tools/split_by_date.py combined.bin --start 2026-01-29 --end 2026-02-04 -o ./output

# Convert to WAV
for f in output/*.ogg; do
  ffmpeg -i "$f" "${f%.ogg}.wav"
done
```

## Technical Details

### Audio Format
- **Codec**: Opus
- **Sample Rate**: 16kHz (stored) / 48kHz (playback)
- **Channels**: Mono
- **Frame Duration**: 20ms
- **Container**: Ogg Opus

### Storage Structure
- **Sectors**: 4KB each
- **Data Range**: ~64,336 to ~97,509 sectors
- **Capacity**: ~8-10 hours of recordings
- **Frame Format**: Protobuf-like container with Opus payloads

### BLE Protocol
- **Service UUID**: `632de001-604c-446b-a80f-7963e950f3fb`
- **TX Characteristic**: `632de002-...` (write commands)
- **RX Characteristic**: `632de003-...` (receive data)

### Frame Structure
```
1a XX 08 YY 12 ZZ 22 WW b8 [opus data...]
│  │  │  │  │  │  │  │  └── Opus TOC byte (config 23, mono)
│  │  │  │  │  │  │  └── Inner data length
│  │  │  │  │  │  └── Field tag
│  │  │  │  │  └── Sequence/length
│  │  │  │  └── Field tag
│  │  │  └── Record type
│  │  └── Field tag
│  └── Record length
└── Record start marker
```

## Extraction Performance

| Method | Speed | Stability | Requirements |
|--------|-------|-----------|--------------|
| USB Serial | ~3KB/s | Very stable | USB cable, Python |
| BLE (iOS) | ~100KB/s | Good (with chunking) | iPhone, Flutter |

**Full extraction times** (for ~26,000 sectors):
- USB: ~40-60 hours
- BLE: ~1-2 hours

## Troubleshooting

### Device not found (USB)
- Ensure pendant is connected via USB
- Check no other app (like `screen`) is using the serial port
- Try unplugging and reconnecting

### Slow USB extraction
- The 1.5-second delay prevents device disconnection
- Faster rates cause instability

### Flash dump returns all zeros
- Pin the active chip explicitly:
  - `python3 tools/flash_page_dump.py --device /dev/cu.usbmodem101 --active-cs 1 --start-page 680 --end-page 720`
- Avoid running multiple tools against the same serial port at once.

### BLE app crashes
- The chunked streaming (5MB files) prevents memory issues
- If it crashes, data is saved and you can resume

### Corrupted audio
- Some packet errors are normal during conversion
- ffmpeg will skip corrupted frames and preserve valid audio

## What's Extracted

From a typical extraction session:
- 9 recording days captured
- ~34 hours of audio
- ~250MB of Ogg Opus files
- ~11GB when converted to WAV

## Disclaimer

This tool is intended for Limitless Pendant owners to access their own recordings. The authors are not affiliated with Limitless AI. Use responsibly and in accordance with applicable laws.

## License

MIT License - See LICENSE file for details.

---

*Giving hardware a second life, one extraction at a time.*
