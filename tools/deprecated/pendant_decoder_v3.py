#!/usr/bin/env python3
"""
Limitless Pendant Audio Decoder v3
Direct scan for audio frames
"""

import struct
import sys
import os

def read_varint(data, pos):
    """Read a protobuf varint"""
    result = 0
    shift = 0
    while pos < len(data):
        byte = data[pos]
        result |= (byte & 0x7f) << shift
        pos += 1
        if not (byte & 0x80):
            break
        shift += 7
    return result, pos

def scan_for_frames(data):
    """Scan for frame markers (0x1a followed by reasonable length)"""
    frames = []
    pos = 0

    while pos < len(data) - 10:
        # Look for 0x1a (field 3, wire type 2)
        if data[pos] == 0x1a:
            # Read length
            try:
                length, next_pos = read_varint(data, pos + 1)
                if 20 < length < 200 and next_pos + length <= len(data):
                    frame_data = data[next_pos:next_pos + length]

                    # Check if this looks like a valid frame container
                    # Should start with field 1 (sequence) or field 2 (audio)
                    if frame_data[0] == 0x08 or frame_data[0] == 0x12:
                        frames.append({
                            'offset': pos,
                            'length': length,
                            'data': frame_data
                        })
                        pos = next_pos + length
                        continue
            except:
                pass

        pos += 1

    return frames

def extract_audio_from_frame(frame_data):
    """Extract the actual audio bytes from a frame container"""
    pos = 0
    seq_num = None
    audio = None

    while pos < len(frame_data) - 2:
        tag = frame_data[pos]
        field_num = tag >> 3
        wire_type = tag & 0x7
        pos += 1

        if wire_type == 0:  # Varint
            value = 0
            shift = 0
            while pos < len(frame_data):
                byte = frame_data[pos]
                value |= (byte & 0x7f) << shift
                pos += 1
                if not (byte & 0x80):
                    break
                shift += 7
            if field_num == 1:
                seq_num = value

        elif wire_type == 2:  # Length-delimited
            length = 0
            shift = 0
            while pos < len(frame_data):
                byte = frame_data[pos]
                length |= (byte & 0x7f) << shift
                pos += 1
                if not (byte & 0x80):
                    break
                shift += 7

            if pos + length <= len(frame_data):
                value = frame_data[pos:pos + length]
                pos += length

                if field_num == 2:
                    # This is the audio container, extract inner data
                    inner_audio = extract_inner_audio(value)
                    if inner_audio:
                        audio = inner_audio
        else:
            break

    return seq_num, audio

def extract_inner_audio(data):
    """Extract audio from the inner container (field 4)"""
    pos = 0
    while pos < len(data) - 2:
        tag = data[pos]
        field_num = tag >> 3
        wire_type = tag & 0x7
        pos += 1

        if wire_type == 2:  # Length-delimited
            length = 0
            shift = 0
            while pos < len(data):
                byte = data[pos]
                length |= (byte & 0x7f) << shift
                pos += 1
                if not (byte & 0x80):
                    break
                shift += 7

            if pos + length <= len(data):
                value = data[pos:pos + length]
                pos += length

                # Field 4 typically contains the raw audio
                if field_num == 4 and len(value) > 10:
                    return value
        elif wire_type == 0:  # Varint - skip
            while pos < len(data) and data[pos] & 0x80:
                pos += 1
            pos += 1
        else:
            break

    # If no field 4, return the whole thing minus the wrapper
    if len(data) > 10:
        return data

    return None

def main():
    if len(sys.argv) < 2:
        print("Usage: pendant_decoder_v3.py <input.bin>")
        sys.exit(1)

    input_file = sys.argv[1]
    output_dir = os.path.dirname(input_file) or '.'

    with open(input_file, 'rb') as f:
        data = f.read()

    print(f"Read {len(data)} bytes")
    print(f"First 64 bytes: {data[:64].hex()}")

    # Scan for frames
    frames = scan_for_frames(data)
    print(f"\nFound {len(frames)} potential frame markers")

    # Extract audio from frames
    audio_frames = []
    for frame in frames:
        seq, audio = extract_audio_from_frame(frame['data'])
        if audio:
            audio_frames.append({
                'seq': seq,
                'data': audio,
                'offset': frame['offset']
            })

    print(f"Extracted {len(audio_frames)} audio frames")

    if audio_frames:
        # Analyze frames
        print("\nFrame analysis:")
        for i, frame in enumerate(audio_frames[:10]):
            d = frame['data']
            print(f"  Frame {i}: seq={frame['seq']}, size={len(d)}, hex={d[:20].hex()}...")

        # Look for the actual Opus data pattern
        # Opus frames typically start with a TOC byte
        print("\nLooking for Opus patterns...")

        all_audio = b''.join(f['data'] for f in audio_frames)
        print(f"Total raw audio: {len(all_audio)} bytes")

        # Save raw extracted data
        raw_file = os.path.join(output_dir, 'extracted_raw.bin')
        with open(raw_file, 'wb') as f:
            f.write(all_audio)
        print(f"Saved to {raw_file}")

        # Try to find Opus-like data
        # Check for common Opus TOC bytes (20ms frames at 16kHz narrow/wideband)
        for offset in range(min(100, len(all_audio))):
            toc = all_audio[offset]
            config = (toc >> 3) & 0x1f
            stereo = (toc >> 2) & 0x1
            code = toc & 0x3
            # Valid narrowband/wideband configs are 0-11, fullband 12-31
            if config <= 31 and code <= 3:
                print(f"  Possible TOC at offset {offset}: 0x{toc:02x} (config={config}, stereo={stereo}, code={code})")
                if offset < 10:
                    print(f"    Context: {all_audio[max(0,offset-4):offset+20].hex()}")

if __name__ == '__main__':
    main()
