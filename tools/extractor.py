#!/usr/bin/env python3
"""
Limitless Pendant Audio Extractor

Extracts audio recordings from the Limitless AI Pendant via USB serial.
- Extracts from oldest to newest recordings (chronological order)
- Handles disconnects with automatic retries
- Saves progress for resume capability
- Outputs Ogg Opus and WAV audio files

Usage:
    python extractor.py                    # Start fresh extraction
    python extractor.py --resume           # Resume from last progress
    python extractor.py --retry-failed     # Retry only failed sectors
"""

import serial
import time
import sys
import os
import glob
import re
import struct
import json
import argparse
from datetime import datetime
from pathlib import Path

# Configuration
DEVICE = '/dev/cu.usbmodem1101'
BAUD = 115200
SCRIPT_DIR = Path(__file__).parent.resolve()
PROJECT_DIR = SCRIPT_DIR.parent
OUTPUT_DIR = PROJECT_DIR / 'extracted'
PROGRESS_FILE = OUTPUT_DIR / 'extraction_progress.json'

# Extraction parameters
DEFAULT_START = 70016   # Oldest (start here)
DEFAULT_END = 95999     # Newest (end here)
BATCH_SIZE = 100        # Sectors per audio file
READ_DELAY = 2.5        # Seconds between reads
MAX_RETRIES = 3         # Retries per sector
DEVICE_TIMEOUT = 10     # Seconds to wait for device

def log(msg, level="INFO"):
    """Print timestamped log message"""
    ts = datetime.now().strftime('%H:%M:%S')
    print(f"[{ts}] {level}: {msg}")

def resolve_device_path(preferred=None):
    """Resolve an available serial device path."""
    if preferred and os.path.exists(preferred):
        return preferred

    patterns = (
        '/dev/cu.usbmodem*',
        '/dev/cu.usbserial*',
        '/dev/cu.SLAB*',
    )
    candidates = []
    for pattern in patterns:
        candidates.extend(sorted(glob.glob(pattern)))
    return candidates[0] if candidates else None

def wait_for_device(timeout=DEVICE_TIMEOUT, preferred=None):
    """Wait for a serial device to appear and return its path."""
    start = time.time()
    while time.time() - start < timeout:
        device_path = resolve_device_path(preferred=preferred)
        if device_path:
            time.sleep(0.5)  # Extra settle time
            return device_path
        time.sleep(0.5)
    return None

def read_sector_with_retry(sector, device_path, max_retries=MAX_RETRIES):
    """Read a sector with automatic retry on failure"""
    for attempt in range(max_retries):
        active_device = wait_for_device(preferred=device_path)
        if not active_device:
            log(f"Device not found, waiting... (attempt {attempt+1}/{max_retries})", "WARN")
            time.sleep(3)
            continue

        try:
            ser = serial.Serial(active_device, BAUD, timeout=2)
            time.sleep(0.3)

            # Wake up console
            ser.write(b'\r\n')
            time.sleep(0.3)
            ser.reset_input_buffer()

            # Send read command
            cmd = f'ftl read_sector {sector}\r\n'
            ser.write(cmd.encode())
            ser.flush()

            # Wait for response
            time.sleep(3.5)
            response = b''
            read_start = time.time()
            while time.time() - read_start < 5:
                if ser.in_waiting:
                    response += ser.read(ser.in_waiting)
                    time.sleep(0.05)
                else:
                    time.sleep(0.1)
                    if len(response) > 1000:  # Got substantial data
                        break

            ser.close()

            # Parse hex dump
            data = parse_hex_dump(response.decode('utf-8', errors='replace'))
            if data and len(data) > 0:
                return data, None

        except Exception as e:
            if attempt < max_retries - 1:
                log(f"Sector {sector} attempt {attempt+1} failed: {e}", "WARN")
                time.sleep(2)
            else:
                return None, str(e)

    return None, "Max retries exceeded"

def parse_hex_dump(output):
    """Parse hex dump to bytes"""
    data = bytearray()
    pattern = re.compile(r'^([0-9A-Fa-f]{8}):\s+((?:[0-9A-Fa-f]{2}\s+)+)')

    for line in output.split('\n'):
        match = pattern.match(line.strip())
        if match:
            hex_bytes = match.group(2).split()
            for hb in hex_bytes:
                if len(hb) == 2:
                    try:
                        data.append(int(hb, 16))
                    except:
                        pass
    return bytes(data) if data else None

def is_empty_sector(data):
    """Check if sector is empty (all 0xFF or 0x00)"""
    if not data:
        return True
    return all(b == 0xff for b in data) or all(b == 0x00 for b in data)

def extract_opus_frames(raw_data):
    """Extract Opus frames from raw sector data"""
    frames = []
    pos = 0

    while pos < len(raw_data) - 10:
        if raw_data[pos] == 0x1a:
            try:
                frame_len = raw_data[pos + 1]
                if 0x20 <= frame_len <= 0x80 and pos + 2 + frame_len <= len(raw_data):
                    container = raw_data[pos + 2:pos + 2 + frame_len]
                    inner_pos = 0
                    while inner_pos < len(container) - 5:
                        if container[inner_pos] == 0x08:
                            inner_pos += 1
                            while inner_pos < len(container) and container[inner_pos] & 0x80:
                                inner_pos += 1
                            inner_pos += 1
                        elif container[inner_pos] == 0x12:
                            inner_pos += 1
                            if inner_pos < len(container):
                                audio_len = container[inner_pos]
                                inner_pos += 1
                                if inner_pos + audio_len <= len(container):
                                    audio_container = container[inner_pos:inner_pos + audio_len]
                                    if len(audio_container) > 4 and audio_container[0] == 0x22:
                                        opus_len = audio_container[1]
                                        if 2 + opus_len <= len(audio_container):
                                            opus_data = audio_container[2:2 + opus_len]
                                            if len(opus_data) > 10 and opus_data[0] == 0xb8:
                                                frames.append(opus_data)
                            break
                        else:
                            inner_pos += 1
                    pos += 2 + frame_len
                    continue
            except:
                pass
        pos += 1

    return frames

def ogg_crc(data):
    """Calculate Ogg CRC32"""
    CRC_LOOKUP = []
    for i in range(256):
        r = i << 24
        for _ in range(8):
            r = ((r << 1) ^ 0x104c11db7) if r & 0x80000000 else r << 1
        CRC_LOOKUP.append(r & 0xffffffff)

    crc = 0
    for byte in data:
        crc = ((crc << 8) & 0xffffffff) ^ CRC_LOOKUP[((crc >> 24) ^ byte) & 0xff]
    return crc

def create_ogg_opus(frames, output_file):
    """Create Ogg Opus file from frames"""
    if not frames:
        return False

    serial_num = 0x1234ABCD
    # OpusHead: version=1, channels=1, pre-skip=0, sample_rate=48000, gain=0, mapping=0
    opus_head = b'OpusHead' + bytes([1, 1]) + struct.pack('<H', 312) + struct.pack('<I', 48000) + struct.pack('<h', 0) + bytes([0])
    vendor = b'pendant_extractor'
    opus_tags = b'OpusTags' + struct.pack('<I', len(vendor)) + vendor + struct.pack('<I', 0)

    def make_page(granule, seq, payload, bos=False, eos=False):
        flags = (0x02 if bos else 0) | (0x04 if eos else 0)
        seg_table = []
        rem = len(payload)
        while rem >= 255:
            seg_table.append(255)
            rem -= 255
        seg_table.append(rem)

        header = b'OggS' + bytes([0, flags])
        header += struct.pack('<Q', granule)
        header += struct.pack('<I', serial_num)
        header += struct.pack('<I', seq)
        header += struct.pack('<I', 0)
        header += bytes([len(seg_table)]) + bytes(seg_table)

        page = header + payload
        crc = ogg_crc(page)
        page = page[:22] + struct.pack('<I', crc) + page[26:]
        return page

    try:
        with open(output_file, 'wb') as f:
            f.write(make_page(0, 0, opus_head, bos=True))
            f.write(make_page(0, 1, opus_tags))

            granule = 0
            for i, frame in enumerate(frames):
                granule += 960  # 20ms at 48kHz
                f.write(make_page(granule, i + 2, frame, eos=(i == len(frames) - 1)))
        return True
    except Exception as e:
        log(f"Failed to create {output_file}: {e}", "ERROR")
        return False

def save_progress(progress):
    """Save extraction progress"""
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    with open(PROGRESS_FILE, 'w') as f:
        json.dump(progress, f, indent=2)

def load_progress():
    """Load extraction progress"""
    if PROGRESS_FILE.exists():
        with open(PROGRESS_FILE, 'r') as f:
            return json.load(f)
    return None

def build_sector_range(start, end):
    """Build an inclusive range that works for ascending or descending sectors."""
    step = 1 if end >= start else -1
    return list(range(start, end + step, step))

def main():
    parser = argparse.ArgumentParser(description='Robust pendant audio extraction')
    parser.add_argument('--start', type=int, default=DEFAULT_START, help='Starting sector (oldest)')
    parser.add_argument('--end', type=int, default=DEFAULT_END, help='Ending sector (newest)')
    parser.add_argument('--resume', action='store_true', help='Resume from last progress')
    parser.add_argument('--retry-failed', action='store_true', help='Retry only failed sectors')
    parser.add_argument('--batch', type=int, default=BATCH_SIZE, help='Sectors per batch')
    parser.add_argument('--delay', type=float, default=READ_DELAY, help='Delay between reads')
    parser.add_argument('--device', type=str, default=DEVICE, help='Serial device path (auto-detected if unavailable)')
    args = parser.parse_args()

    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    active_device = resolve_device_path(preferred=args.device)
    if active_device:
        log(f"Using serial device: {active_device}")
    else:
        log(f"No serial device currently detected. Waiting for: {args.device}", "WARN")

    # Initialize or load progress
    if args.resume:
        progress = load_progress()
        if progress:
            log(f"Resuming from sector {progress['current_sector']}")
        else:
            log("No progress file found, starting fresh")
            progress = None

    if args.retry_failed:
        progress = load_progress()
        if progress and progress.get('failed_sectors'):
            log(f"Retrying {len(progress['failed_sectors'])} failed sectors")
            descending = progress.get('start_sector', args.start) > progress.get('end_sector', args.end)
            sectors_to_extract = sorted(progress['failed_sectors'], reverse=descending)
            progress['failed_sectors'] = []
        else:
            log("No failed sectors to retry")
            return 0
    elif args.resume and progress:
        sectors_to_extract = build_sector_range(progress['current_sector'], progress.get('end_sector', args.end))
    else:
        sectors_to_extract = build_sector_range(args.start, args.end)
        progress = {
            'start_sector': args.start,
            'end_sector': args.end,
            'current_sector': args.start,
            'completed_sectors': [],
            'failed_sectors': [],
            'empty_sectors': [],
            'total_frames': 0,
            'total_bytes': 0,
            'batches_created': 0,
            'started_at': datetime.now().isoformat()
        }

    total_sectors = len(sectors_to_extract)
    log(f"Extracting {total_sectors} sectors from {sectors_to_extract[0]} to {sectors_to_extract[-1]}")
    log(f"Batch size: {args.batch}, Delay: {args.delay}s, Max retries: {MAX_RETRIES}")
    log(f"Output: {OUTPUT_DIR}")
    print("=" * 60)

    batch_data = bytearray()
    batch_sectors = []
    batch_start = None

    try:
        for i, sector in enumerate(sectors_to_extract):
            if batch_start is None:
                batch_start = sector

            # Progress display
            pct = (i + 1) / total_sectors * 100
            print(f"\r[{i+1}/{total_sectors}] Sector {sector} ({pct:.1f}%)... ", end='', flush=True)

            # Read sector
            time.sleep(args.delay)
            data, error = read_sector_with_retry(sector, active_device or args.device)

            if error:
                print(f"FAILED ({error})")
                progress['failed_sectors'].append(sector)
            elif is_empty_sector(data):
                print("empty")
                progress['empty_sectors'].append(sector)
            else:
                print(f"OK ({len(data)} bytes)")
                batch_data.extend(data)
                batch_sectors.append(sector)
                progress['completed_sectors'].append(sector)
                progress['total_bytes'] += len(data)

            progress['current_sector'] = sector

            # Save batch when full
            if len(batch_sectors) >= args.batch or sector == sectors_to_extract[-1]:
                if batch_data:
                    batch_num = progress['batches_created'] + 1

                    # Save raw data
                    raw_file = OUTPUT_DIR / f'batch_{batch_num:04d}_{batch_start}_{sector}.bin'
                    with open(raw_file, 'wb') as f:
                        f.write(batch_data)

                    # Extract and save audio
                    frames = extract_opus_frames(bytes(batch_data))
                    if frames:
                        progress['total_frames'] += len(frames)

                        ogg_file = OUTPUT_DIR / f'batch_{batch_num:04d}_{batch_start}_{sector}.ogg'
                        if create_ogg_opus(frames, ogg_file):
                            # Convert to WAV at 48kHz
                            wav_file = str(ogg_file).replace('.ogg', '.wav')
                            os.system(f'ffmpeg -y -hide_banner -loglevel error -i "{ogg_file}" -ar 48000 "{wav_file}" 2>/dev/null')

                            audio_secs = len(frames) * 0.02
                            log(f"Batch {batch_num}: {len(batch_sectors)} sectors, {len(frames)} frames (~{audio_secs:.1f}s audio)")

                    progress['batches_created'] = batch_num

                # Reset batch
                batch_data = bytearray()
                batch_sectors = []
                batch_start = None

                # Save progress
                save_progress(progress)

    except KeyboardInterrupt:
        log("\nInterrupted by user", "WARN")
        save_progress(progress)

    # Final summary
    print("\n" + "=" * 60)
    log("EXTRACTION COMPLETE")
    print("=" * 60)
    print(f"Total sectors:     {total_sectors}")
    print(f"Completed:         {len(progress['completed_sectors'])}")
    print(f"Empty:             {len(progress['empty_sectors'])}")
    print(f"Failed:            {len(progress['failed_sectors'])}")
    print(f"Total frames:      {progress['total_frames']}")
    print(f"Estimated audio:   {progress['total_frames'] * 0.02 / 60:.1f} minutes")
    print(f"Batches created:   {progress['batches_created']}")
    print(f"Output directory:  {OUTPUT_DIR}")

    if progress['failed_sectors']:
        log(f"To retry failed sectors: python extractor.py --retry-failed", "INFO")

    save_progress(progress)
    return 0

if __name__ == '__main__':
    sys.exit(main())
