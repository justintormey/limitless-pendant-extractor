#!/usr/bin/env python3
"""
Create Ogg Opus file from extracted Limitless pendant frames
"""

import struct
import sys
import os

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

def make_ogg_page(granule, serial, page_seq, payload, bos=False, eos=False, cont=False):
    """Create an Ogg page"""
    flags = 0
    if cont:
        flags |= 0x01
    if bos:
        flags |= 0x02
    if eos:
        flags |= 0x04

    # Create segment table
    segment_table = []
    remaining = len(payload)
    while remaining >= 255:
        segment_table.append(255)
        remaining -= 255
    segment_table.append(remaining)

    # Build header (22 bytes before CRC, then 4 bytes CRC, then segment count and table)
    header = b'OggS'  # 4 bytes
    header += bytes([0])  # version, 1 byte
    header += bytes([flags])  # flags, 1 byte
    header += struct.pack('<Q', granule)  # 8 bytes
    header += struct.pack('<I', serial)  # 4 bytes
    header += struct.pack('<I', page_seq)  # 4 bytes
    header += struct.pack('<I', 0)  # CRC placeholder, 4 bytes
    header += bytes([len(segment_table)])  # segment count, 1 byte
    header += bytes(segment_table)  # segment table

    page = header + payload

    # Calculate and insert CRC
    crc = ogg_crc(page)
    page = page[:22] + struct.pack('<I', crc) + page[26:]

    return page

def create_ogg_opus(frames, output_file, sample_rate=16000, channels=1):
    """Create an Ogg Opus file from raw Opus frames"""
    serial = 0x1234ABCD

    # OpusHead header
    opus_head = b'OpusHead'
    opus_head += bytes([1])  # version
    opus_head += bytes([channels])  # channel count
    opus_head += struct.pack('<H', 0)  # pre-skip (samples)
    opus_head += struct.pack('<I', sample_rate)  # input sample rate
    opus_head += struct.pack('<h', 0)  # output gain
    opus_head += bytes([0])  # channel mapping family

    # OpusTags header
    vendor = b'pendant_extractor'
    opus_tags = b'OpusTags'
    opus_tags += struct.pack('<I', len(vendor))
    opus_tags += vendor
    opus_tags += struct.pack('<I', 0)  # no comments

    with open(output_file, 'wb') as f:
        # Page 0: OpusHead (BOS)
        f.write(make_ogg_page(0, serial, 0, opus_head, bos=True))

        # Page 1: OpusTags
        f.write(make_ogg_page(0, serial, 1, opus_tags))

        # Audio pages
        page_seq = 2
        granule = 0
        samples_per_frame = 960  # 60ms at 16kHz (typical for Opus config 23)

        for i, frame in enumerate(frames):
            granule += samples_per_frame
            eos = (i == len(frames) - 1)
            f.write(make_ogg_page(granule, serial, page_seq, frame, eos=eos))
            page_seq += 1

    print(f"Created {output_file} with {len(frames)} frames")

def main():
    input_file = sys.argv[1] if len(sys.argv) > 1 else 'extracted_raw.bin'
    output_dir = os.path.dirname(input_file) or '.'

    with open(input_file, 'rb') as f:
        raw_data = f.read()

    print(f"Read {len(raw_data)} bytes from {input_file}")

    # Parse the raw data back into frames
    # The frames are concatenated, we need to figure out boundaries
    # Looking at the pattern, frames seem to be ~37-42 bytes each

    # Try different approaches:

    # Approach 1: Split at b8 markers
    frames_b8 = []
    pos = 0
    while pos < len(raw_data):
        if raw_data[pos] == 0xb8:
            # Find next b8
            next_b8 = raw_data.find(b'\xb8', pos + 1)
            if next_b8 == -1:
                next_b8 = len(raw_data)
            frame = raw_data[pos:next_b8]
            if 10 < len(frame) < 200:
                frames_b8.append(frame)
            pos = next_b8
        else:
            pos += 1

    print(f"Approach 1 (b8 split): {len(frames_b8)} frames")
    if frames_b8:
        output_file = os.path.join(output_dir, 'audio_b8.ogg')
        create_ogg_opus(frames_b8, output_file)

    # Approach 2: Use the first 2 bytes as length indicator
    # b8 XX might mean: b8 is a field tag, XX is the frame length
    frames_len = []
    pos = 0
    while pos < len(raw_data) - 2:
        if raw_data[pos] == 0xb8:
            length_byte = raw_data[pos + 1]
            # If length_byte is reasonable (30-80 bytes for speech)
            if 0x20 <= length_byte <= 0x60:
                frame = raw_data[pos:pos + length_byte + 2]
                if len(frame) > 10:
                    frames_len.append(frame)
                pos += length_byte + 2
            else:
                pos += 1
        else:
            pos += 1

    print(f"Approach 2 (length prefix): {len(frames_len)} frames")
    if frames_len:
        output_file = os.path.join(output_dir, 'audio_len.ogg')
        create_ogg_opus(frames_len, output_file)

    # Approach 3: Strip the b8 XX prefix and use just the audio data
    frames_stripped = []
    pos = 0
    while pos < len(raw_data) - 2:
        if raw_data[pos] == 0xb8:
            length_byte = raw_data[pos + 1]
            if 0x20 <= length_byte <= 0x60:
                # Skip the b8 and length byte, take the rest as audio
                frame = raw_data[pos + 2:pos + length_byte + 2]
                if len(frame) > 5:
                    frames_stripped.append(frame)
                pos += length_byte + 2
            else:
                pos += 1
        else:
            pos += 1

    print(f"Approach 3 (stripped): {len(frames_stripped)} frames")
    if frames_stripped:
        output_file = os.path.join(output_dir, 'audio_stripped.ogg')
        create_ogg_opus(frames_stripped, output_file, sample_rate=16000)

        # Also try with 48kHz (Opus native rate)
        output_file = os.path.join(output_dir, 'audio_stripped_48k.ogg')
        create_ogg_opus(frames_stripped, output_file, sample_rate=48000)

if __name__ == '__main__':
    main()
