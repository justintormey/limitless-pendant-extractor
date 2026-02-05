#!/usr/bin/env python3
"""
Limitless Pendant Extractor - Newest First
Extracts audio from most recent to oldest recordings

Usage:
    python extract_newest_first.py [--start SECTOR] [--end SECTOR] [--batch SIZE]

Default: starts at 100310 (newest), ends at 67264 (oldest)
"""

import serial
import time
import sys
import os
import re
import struct
import argparse
from datetime import datetime

DEVICE = '/dev/cu.usbmodem1101'
BAUD = 115200
PROJECT_DIR = '/Users/justintormey/Documents/PROJECTS/Limitless Pendant Hack'

def wait_for_device(timeout=10):
    """Wait for device to appear"""
    start = time.time()
    while time.time() - start < timeout:
        if os.path.exists(DEVICE):
            return True
        time.sleep(0.5)
    return False

def read_sector(sector):
    """Read a single sector with fresh connection"""
    if not wait_for_device(5):
        return None, "Device not found"

    try:
        ser = serial.Serial(DEVICE, BAUD, timeout=2)
        time.sleep(0.3)

        ser.write(b'\r\n')
        time.sleep(0.3)
        ser.reset_input_buffer()

        cmd = f'ftl read_sector {sector}\r\n'
        ser.write(cmd.encode())
        ser.flush()

        time.sleep(3.5)
        response = b''
        while ser.in_waiting:
            response += ser.read(ser.in_waiting)
            time.sleep(0.05)

        ser.close()

        # Parse hex dump
        data = parse_hex_dump(response.decode('utf-8', errors='replace'))
        return data, None

    except Exception as e:
        return None, str(e)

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

def extract_opus_frames(raw_data):
    """Extract Opus frames from raw sector data"""
    frames = []
    pos = 0

    while pos < len(raw_data) - 10:
        if raw_data[pos] == 0x1a:
            try:
                frame_len = raw_data[pos + 1]
                if 0x20 <= frame_len <= 0x80:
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
                            audio_len = container[inner_pos]
                            inner_pos += 1
                            audio_container = container[inner_pos:inner_pos + audio_len]
                            if len(audio_container) > 4 and audio_container[0] == 0x22:
                                opus_len = audio_container[1]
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
            if r & 0x80000000:
                r = (r << 1) ^ 0x104c11db7
            else:
                r = r << 1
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

    opus_head = b'OpusHead' + bytes([1, 1]) + struct.pack('<H', 0) + struct.pack('<I', 16000) + struct.pack('<h', 0) + bytes([0])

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

    with open(output_file, 'wb') as f:
        f.write(make_page(0, 0, opus_head, bos=True))
        f.write(make_page(0, 1, opus_tags))

        granule = 0
        for i, frame in enumerate(frames):
            granule += 320
            f.write(make_page(granule, i + 2, frame, eos=(i == len(frames) - 1)))

    return True

def main():
    parser = argparse.ArgumentParser(description='Extract audio from newest to oldest')
    parser.add_argument('--start', type=int, default=100310, help='Starting sector (newest)')
    parser.add_argument('--end', type=int, default=67264, help='Ending sector (oldest)')
    parser.add_argument('--batch', type=int, default=50, help='Sectors per batch')
    parser.add_argument('--delay', type=float, default=3.0, help='Delay between reads')
    args = parser.parse_args()

    output_dir = os.path.join(PROJECT_DIR, 'extracted')
    os.makedirs(output_dir, exist_ok=True)

    timestamp = datetime.now().strftime('%Y%m%d_%H%M%S')
    log_file = os.path.join(output_dir, f'extraction_{timestamp}.log')

    total_sectors = args.start - args.end + 1
    print(f"Extracting {total_sectors} sectors from {args.start} down to {args.end}")
    print(f"Batch size: {args.batch}, Delay: {args.delay}s")
    print(f"Output: {output_dir}")
    print(f"Log: {log_file}")
    print("-" * 60)

    current = args.start
    batch_num = 0
    total_frames = 0
    total_bytes = 0
    failed_sectors = []

    with open(log_file, 'w') as log:
        log.write(f"Extraction started: {timestamp}\n")
        log.write(f"Range: {args.start} -> {args.end}\n\n")

        while current >= args.end:
            batch_num += 1
            batch_start = current
            batch_end = max(current - args.batch + 1, args.end)
            batch_size = batch_start - batch_end + 1

            print(f"\n[Batch {batch_num}] Sectors {batch_start} -> {batch_end}")

            batch_data = bytearray()
            batch_success = 0

            for sector in range(batch_start, batch_end - 1, -1):
                progress = (args.start - sector) / total_sectors * 100
                print(f"\r  Sector {sector} ({progress:.1f}%)... ", end='', flush=True)

                time.sleep(args.delay)
                data, error = read_sector(sector)

                if data and len(data) > 0:
                    is_empty = all(b == 0xff for b in data) or all(b == 0x00 for b in data)
                    if not is_empty:
                        batch_data.extend(data)
                        batch_success += 1
                        total_bytes += len(data)
                        print(f"OK ({len(data)})")
                        log.write(f"OK: {sector} ({len(data)} bytes)\n")
                    else:
                        print("empty")
                        log.write(f"EMPTY: {sector}\n")
                else:
                    print(f"FAILED")
                    failed_sectors.append(sector)
                    log.write(f"FAILED: {sector} - {error}\n")

            # Save batch
            if batch_data:
                # Save raw
                raw_file = os.path.join(output_dir, f'batch_{batch_num:04d}_{batch_start}_{batch_end}.bin')
                with open(raw_file, 'wb') as f:
                    f.write(batch_data)

                # Extract and save audio
                frames = extract_opus_frames(bytes(batch_data))
                if frames:
                    # Reverse frames since we're reading newest first
                    frames = frames[::-1]
                    total_frames += len(frames)

                    ogg_file = os.path.join(output_dir, f'batch_{batch_num:04d}_{batch_start}_{batch_end}.ogg')
                    create_ogg_opus(frames, ogg_file)

                    # Convert to WAV
                    wav_file = ogg_file.replace('.ogg', '.wav')
                    os.system(f'ffmpeg -y -hide_banner -loglevel error -i "{ogg_file}" -ar 16000 "{wav_file}" 2>/dev/null')

                    audio_seconds = len(frames) * 0.02
                    print(f"  -> {len(frames)} frames (~{audio_seconds:.1f}s audio)")
                    log.write(f"Batch {batch_num}: {len(frames)} frames, {len(batch_data)} bytes\n")

            current = batch_end - 1

            # Progress summary
            done = args.start - current
            remaining = current - args.end
            print(f"  Progress: {done}/{total_sectors} sectors ({done/total_sectors*100:.1f}%)")

        # Final summary
        print("\n" + "=" * 60)
        print("EXTRACTION COMPLETE")
        print("=" * 60)
        print(f"Total sectors processed: {args.start - args.end + 1}")
        print(f"Successful reads: {total_bytes // 4096}")
        print(f"Failed sectors: {len(failed_sectors)}")
        print(f"Total frames: {total_frames}")
        print(f"Estimated audio: {total_frames * 0.02 / 60:.1f} minutes")
        print(f"Output directory: {output_dir}")

        log.write(f"\nFailed sectors: {failed_sectors}\n")
        log.write(f"Total frames: {total_frames}\n")

        # Save failed sectors for retry
        if failed_sectors:
            failed_file = os.path.join(output_dir, f'failed_{timestamp}.txt')
            with open(failed_file, 'w') as f:
                for s in failed_sectors:
                    f.write(f"{s}\n")
            print(f"Failed sectors saved to: {failed_file}")

if __name__ == '__main__':
    main()
