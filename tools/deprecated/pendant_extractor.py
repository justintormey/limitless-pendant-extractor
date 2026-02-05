#!/usr/bin/env python3
"""
Limitless Pendant Audio Extractor
Complete pipeline for extracting audio from the pendant's flash storage

Usage:
    # Dump sectors and extract audio
    python pendant_extractor.py dump --start 64336 --count 100

    # Just convert existing binary dump to audio
    python pendant_extractor.py convert input.bin output.ogg

    # Get storage info
    python pendant_extractor.py info
"""

import serial
import time
import struct
import sys
import os
import re
import argparse
from datetime import datetime

DEVICE = '/dev/cu.usbmodem1101'
BAUD = 115200

class PendantConnection:
    def __init__(self):
        self.ser = None

    def connect(self):
        """Connect to the pendant"""
        for attempt in range(3):
            try:
                self.ser = serial.Serial(DEVICE, BAUD, timeout=2)
                self.ser.write(b'\r\n')
                time.sleep(0.5)
                self.ser.reset_input_buffer()
                return True
            except Exception as e:
                print(f"Connection attempt {attempt+1} failed: {e}")
                time.sleep(1)
        return False

    def send_command(self, cmd, wait=2.5):
        """Send command and get response"""
        if not self.ser or not self.ser.is_open:
            if not self.connect():
                return None

        try:
            self.ser.reset_input_buffer()
            self.ser.write((cmd + '\r\n').encode())
            self.ser.flush()
            time.sleep(wait)

            response = b''
            timeout = time.time() + 5
            while time.time() < timeout:
                if self.ser.in_waiting:
                    response += self.ser.read(self.ser.in_waiting)
                    time.sleep(0.1)
                else:
                    break
            return response.decode('utf-8', errors='replace')
        except Exception as e:
            print(f"Command error: {e}")
            self.ser = None
            return None

    def close(self):
        if self.ser and self.ser.is_open:
            self.ser.close()

def parse_hex_dump(output):
    """Parse hex dump output to bytes"""
    if not output:
        return bytes()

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
    return bytes(data)

def extract_opus_frames(raw_data):
    """Extract Opus frames from raw sector data"""
    frames = []
    pos = 0

    # Find all positions with the frame marker pattern
    # Pattern: 1a XX 08 YY... 12 ZZ 22 WW b8...
    while pos < len(raw_data) - 10:
        if raw_data[pos] == 0x1a:
            # Check if this looks like a frame container
            try:
                frame_len = raw_data[pos + 1]
                if 0x20 <= frame_len <= 0x80:
                    container = raw_data[pos + 2:pos + 2 + frame_len]
                    # Look for the audio data (field 2)
                    inner_pos = 0
                    while inner_pos < len(container) - 5:
                        if container[inner_pos] == 0x08:  # Field 1 (sequence)
                            # Skip varint
                            inner_pos += 1
                            while inner_pos < len(container) and container[inner_pos] & 0x80:
                                inner_pos += 1
                            inner_pos += 1
                        elif container[inner_pos] == 0x12:  # Field 2 (audio)
                            inner_pos += 1
                            audio_len = container[inner_pos]
                            inner_pos += 1
                            audio_container = container[inner_pos:inner_pos + audio_len]
                            # Extract the actual Opus data (field 4)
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
    """Create Ogg Opus file from Opus frames"""
    serial_num = 0x1234ABCD

    # OpusHead
    opus_head = b'OpusHead'
    opus_head += bytes([1, 1])  # version, channels
    opus_head += struct.pack('<H', 0)  # pre-skip
    opus_head += struct.pack('<I', 16000)  # sample rate
    opus_head += struct.pack('<h', 0)  # gain
    opus_head += bytes([0])  # mapping

    # OpusTags
    vendor = b'pendant_extractor'
    opus_tags = b'OpusTags'
    opus_tags += struct.pack('<I', len(vendor)) + vendor
    opus_tags += struct.pack('<I', 0)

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
        header += struct.pack('<I', 0)  # CRC placeholder
        header += bytes([len(seg_table)]) + bytes(seg_table)

        page = header + payload
        crc = ogg_crc(page)
        page = page[:22] + struct.pack('<I', crc) + page[26:]
        return page

    with open(output_file, 'wb') as f:
        f.write(make_page(0, 0, opus_head, bos=True))
        f.write(make_page(0, 1, opus_tags))

        granule = 0
        samples_per_frame = 320  # 20ms at 16kHz

        for i, frame in enumerate(frames):
            granule += samples_per_frame
            f.write(make_page(granule, i + 2, frame, eos=(i == len(frames) - 1)))

    print(f"Created {output_file}: {len(frames)} frames, ~{granule / 16000:.1f} seconds")

def cmd_info(args):
    """Get storage info from pendant"""
    conn = PendantConnection()
    if not conn.connect():
        print("Failed to connect")
        return 1

    print("Getting storage info...")
    response = conn.send_command('storage status')
    if response:
        print(response)

    response = conn.send_command('ftl status')
    if response:
        print(response)

    conn.close()
    return 0

def cmd_dump(args):
    """Dump sectors from pendant"""
    output_dir = args.output or os.path.expanduser('~/Desktop/pendant_dump')
    os.makedirs(output_dir, exist_ok=True)

    timestamp = datetime.now().strftime('%Y%m%d_%H%M%S')

    conn = PendantConnection()
    if not conn.connect():
        print("Failed to connect")
        return 1

    all_data = bytearray()
    successful_sectors = []

    print(f"Dumping {args.count} sectors starting from {args.start}")

    for i, sector in enumerate(range(args.start, args.start + args.count)):
        print(f"\rSector {sector} ({i+1}/{args.count})...", end='', flush=True)

        response = conn.send_command(f'ftl read_sector {sector}', wait=3)
        if response is None:
            print(" reconnecting...", end='', flush=True)
            if not conn.connect():
                print(" failed")
                break
            continue

        data = parse_hex_dump(response)
        if data and len(data) > 0:
            non_empty = not (all(b == 0xff for b in data) or all(b == 0x00 for b in data))
            if non_empty:
                all_data.extend(data)
                successful_sectors.append(sector)
                print(f" {len(data)} bytes")
            else:
                print(" empty")
        else:
            print(" no data")

        time.sleep(0.2)

    conn.close()

    if all_data:
        # Save raw dump
        raw_file = os.path.join(output_dir, f'dump_{timestamp}.bin')
        with open(raw_file, 'wb') as f:
            f.write(all_data)
        print(f"\nSaved {len(all_data)} bytes to {raw_file}")

        # Extract and convert audio
        frames = extract_opus_frames(bytes(all_data))
        if frames:
            ogg_file = os.path.join(output_dir, f'audio_{timestamp}.ogg')
            create_ogg_opus(frames, ogg_file)

            # Also create WAV
            wav_file = ogg_file.replace('.ogg', '.wav')
            os.system(f'ffmpeg -y -hide_banner -loglevel error -i "{ogg_file}" -ar 16000 "{wav_file}"')
            if os.path.exists(wav_file):
                print(f"Created {wav_file}")
        else:
            print("No audio frames found in dump")

    print(f"\nDumped {len(successful_sectors)} sectors")
    return 0

def cmd_convert(args):
    """Convert binary dump to audio"""
    with open(args.input, 'rb') as f:
        data = f.read()

    print(f"Read {len(data)} bytes")

    frames = extract_opus_frames(data)
    print(f"Extracted {len(frames)} audio frames")

    if frames:
        create_ogg_opus(frames, args.output)

        # Also create WAV
        wav_file = args.output.replace('.ogg', '.wav')
        os.system(f'ffmpeg -y -hide_banner -loglevel error -i "{args.output}" -ar 16000 "{wav_file}"')
        if os.path.exists(wav_file):
            print(f"Created {wav_file}")
    else:
        print("No audio frames found")

    return 0

def main():
    parser = argparse.ArgumentParser(description='Limitless Pendant Audio Extractor')
    subparsers = parser.add_subparsers(dest='command')

    # info command
    info_parser = subparsers.add_parser('info', help='Get storage info')

    # dump command
    dump_parser = subparsers.add_parser('dump', help='Dump sectors')
    dump_parser.add_argument('--start', type=int, default=64336, help='Starting sector')
    dump_parser.add_argument('--count', type=int, default=50, help='Number of sectors')
    dump_parser.add_argument('--output', '-o', help='Output directory')

    # convert command
    convert_parser = subparsers.add_parser('convert', help='Convert binary to audio')
    convert_parser.add_argument('input', help='Input binary file')
    convert_parser.add_argument('output', help='Output ogg file')

    args = parser.parse_args()

    if args.command == 'info':
        return cmd_info(args)
    elif args.command == 'dump':
        return cmd_dump(args)
    elif args.command == 'convert':
        return cmd_convert(args)
    else:
        parser.print_help()
        return 1

if __name__ == '__main__':
    sys.exit(main())
