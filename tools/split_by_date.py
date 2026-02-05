#!/usr/bin/env python3
"""
Split extracted Limitless audio by date.

Analyzes BLE dump or raw data files, extracts timestamps,
and splits audio into separate files per day.

Usage:
    python3 split_by_date.py input.bin --output-dir ./by_date
    python3 split_by_date.py input.bin --start 2026-01-29 --end 2026-02-04
"""

import argparse
import struct
import time
import re
import os
from datetime import datetime, timedelta
from collections import defaultdict

# ============== Ogg Opus Creation (from main extractor) ==============

CRC_LOOKUP = None

def init_crc_table():
    global CRC_LOOKUP
    CRC_LOOKUP = []
    for i in range(256):
        r = i << 24
        for _ in range(8):
            if r & 0x80000000:
                r = (r << 1) ^ 0x04c11db7
            else:
                r <<= 1
        CRC_LOOKUP.append(r & 0xffffffff)

def ogg_crc(data):
    if CRC_LOOKUP is None:
        init_crc_table()
    crc = 0
    for byte in data:
        crc = ((crc << 8) ^ CRC_LOOKUP[((crc >> 24) ^ byte) & 0xff]) & 0xffffffff
    return crc

def make_ogg_page(granule_pos, serial_num, page_seq, header_type, segments):
    seg_table = []
    for seg in segments:
        length = len(seg)
        while length >= 255:
            seg_table.append(255)
            length -= 255
        seg_table.append(length)

    header = b'OggS' + struct.pack('<B', 0) + struct.pack('<B', header_type)
    header += struct.pack('<Q', granule_pos) + struct.pack('<I', serial_num)
    header += struct.pack('<I', page_seq) + struct.pack('<I', 0)
    header += struct.pack('<B', len(seg_table)) + bytes(seg_table)

    page_data = b''.join(segments)
    full_page = header + page_data
    crc = ogg_crc(full_page)
    header = header[:22] + struct.pack('<I', crc) + header[26:]

    return header + page_data

def create_opus_head(channels=1, sample_rate=16000):
    head = b'OpusHead' + struct.pack('<B', 1) + struct.pack('<B', channels)
    head += struct.pack('<H', 0) + struct.pack('<I', sample_rate)
    head += struct.pack('<h', 0) + struct.pack('<B', 0)
    return head

def create_opus_tags():
    vendor = b'split_by_date'
    tags = b'OpusTags' + struct.pack('<I', len(vendor)) + vendor
    tags += struct.pack('<I', 0)
    return tags

def frames_to_ogg(frames, output_file, sample_rate=48000, frame_duration_ms=20):
    serial_num = int(time.time()) & 0xffffffff
    page_seq = 0
    granule_pos = 0
    samples_per_frame = sample_rate * frame_duration_ms // 1000

    with open(output_file, 'wb') as f:
        head = create_opus_head(1, sample_rate)
        page = make_ogg_page(0, serial_num, page_seq, 0x02, [head])
        f.write(page)
        page_seq += 1

        tags = create_opus_tags()
        page = make_ogg_page(0, serial_num, page_seq, 0x00, [tags])
        f.write(page)
        page_seq += 1

        MAX_PAGE_SIZE = 65025
        current_segments = []
        current_size = 0

        for frame in frames:
            granule_pos += samples_per_frame
            if current_size + len(frame) > MAX_PAGE_SIZE or len(current_segments) >= 255:
                if current_segments:
                    page = make_ogg_page(granule_pos - samples_per_frame, serial_num, page_seq, 0x00, current_segments)
                    f.write(page)
                    page_seq += 1
                    current_segments = []
                    current_size = 0
            current_segments.append(frame)
            current_size += len(frame)

        if current_segments:
            page = make_ogg_page(granule_pos, serial_num, page_seq, 0x04, current_segments)
            f.write(page)

    return granule_pos / sample_rate

# ============== Frame Extraction ==============

def extract_opus_frames_with_timestamps(data):
    """Extract Opus frames with their associated timestamps."""
    frames_by_date = defaultdict(list)
    current_timestamp = None
    current_date = None

    # First pass: find all timestamps
    text = data.decode('latin-1', errors='replace')
    timestamp_pattern = re.compile(r'Set device time to (\d+)')

    timestamps = []
    for match in timestamp_pattern.finditer(text):
        ts_ms = int(match.group(1))
        pos = match.start()
        try:
            dt = datetime.fromtimestamp(ts_ms / 1000)
            timestamps.append((pos, dt))
        except:
            pass

    timestamps.sort(key=lambda x: x[0])
    print(f"Found {len(timestamps)} timestamp markers")

    # Map positions to dates
    def get_date_for_position(pos):
        for i, (ts_pos, dt) in enumerate(timestamps):
            if i + 1 < len(timestamps):
                if ts_pos <= pos < timestamps[i + 1][0]:
                    return dt.date()
            else:
                if ts_pos <= pos:
                    return dt.date()
        return None

    # Second pass: extract frames and assign to dates
    i = 0
    frame_count = 0
    unknown_date = datetime(2026, 1, 1).date()  # Default for frames without timestamp

    while i < len(data) - 4:
        if data[i] == 0x1a and i + 1 < len(data):
            record_len = data[i + 1]
            if record_len > 0 and record_len < 100 and i + 2 + record_len <= len(data):
                record = data[i + 2:i + 2 + record_len]

                for j in range(len(record) - 3):
                    if record[j] == 0x22 and j + 2 < len(record):
                        inner_len = record[j + 1]
                        if j + 2 + inner_len <= len(record):
                            inner = record[j + 2:j + 2 + inner_len]
                            if len(inner) > 1 and (inner[0] & 0xF8) == 0xB8:
                                frame_date = get_date_for_position(i) or unknown_date
                                frames_by_date[frame_date].append(bytes(inner))
                                frame_count += 1
                                break

                i += 2 + record_len
                continue
        i += 1

    print(f"Extracted {frame_count} frames across {len(frames_by_date)} dates")
    return frames_by_date

def main():
    parser = argparse.ArgumentParser(description='Split Limitless audio by date')
    parser.add_argument('input', help='Input BLE dump file (.bin)')
    parser.add_argument('--output-dir', '-o', default='./by_date', help='Output directory')
    parser.add_argument('--start', help='Start date (YYYY-MM-DD)')
    parser.add_argument('--end', help='End date (YYYY-MM-DD)')
    parser.add_argument('--list', action='store_true', help='Just list available dates')

    args = parser.parse_args()

    print(f"Loading {args.input}...")
    with open(args.input, 'rb') as f:
        data = f.read()
    print(f"Loaded {len(data):,} bytes")

    print("Extracting frames with timestamps...")
    frames_by_date = extract_opus_frames_with_timestamps(data)

    # Parse date filters
    start_date = None
    end_date = None
    if args.start:
        start_date = datetime.strptime(args.start, '%Y-%m-%d').date()
    if args.end:
        end_date = datetime.strptime(args.end, '%Y-%m-%d').date()

    # Show available dates
    print("\nAvailable dates:")
    for date in sorted(frames_by_date.keys()):
        frame_count = len(frames_by_date[date])
        duration_sec = frame_count * 0.02  # 20ms per frame
        duration_min = duration_sec / 60

        in_range = True
        if start_date and date < start_date:
            in_range = False
        if end_date and date > end_date:
            in_range = False

        marker = "  [*]" if in_range else "     "
        print(f"{marker} {date}: {frame_count:,} frames ({duration_min:.1f} min)")

    if args.list:
        return

    # Create output directory
    os.makedirs(args.output_dir, exist_ok=True)

    # Export each date
    print(f"\nExporting to {args.output_dir}/")
    total_duration = 0

    for date in sorted(frames_by_date.keys()):
        # Check date filter
        if start_date and date < start_date:
            continue
        if end_date and date > end_date:
            continue

        frames = frames_by_date[date]
        if not frames:
            continue

        output_file = os.path.join(args.output_dir, f'{date}.ogg')
        duration = frames_to_ogg(frames, output_file)
        total_duration += duration
        print(f"  {date}.ogg: {duration:.1f} sec ({duration/60:.1f} min)")

    print(f"\nTotal: {total_duration:.1f} sec ({total_duration/60:.1f} min)")
    print(f"Files saved to: {args.output_dir}/")

if __name__ == '__main__':
    main()
