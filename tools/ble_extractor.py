#!/usr/bin/env python3
"""
Limitless Pendant BLE Extractor

Fast extraction of stored audio via Bluetooth Low Energy.
Based on reverse-engineered protocol from Omi project.

Requirements:
    pip install bleak

Usage:
    python ble_extractor.py              # Scan and extract
    python ble_extractor.py --scan-only  # Just scan for devices
"""

import asyncio
import struct
import sys
import os
import argparse
from datetime import datetime
from pathlib import Path

try:
    from bleak import BleakClient, BleakScanner
except ImportError:
    print("Error: bleak library required. Install with: pip install bleak")
    sys.exit(1)

# Limitless Pendant BLE UUIDs (from Omi reverse engineering)
LIMITLESS_SERVICE_UUID = "632de001-604c-446b-a80f-7963e950f3fb"
LIMITLESS_TX_UUID = "632de002-604c-446b-a80f-7963e950f3fb"  # Write commands
LIMITLESS_RX_UUID = "632de003-604c-446b-a80f-7963e950f3fb"  # Receive data

# Battery service (standard)
BATTERY_SERVICE_UUID = "0000180f-0000-1000-8000-00805f9b34fb"
BATTERY_LEVEL_UUID = "00002a19-0000-1000-8000-00805f9b34fb"

# Output directory
SCRIPT_DIR = Path(__file__).parent.resolve()
PROJECT_DIR = SCRIPT_DIR.parent
OUTPUT_DIR = PROJECT_DIR / 'extracted_ble'

# Protocol constants
VALID_OPUS_TOC_BYTES = [0xb8, 0x78, 0xf8, 0xb0, 0x70, 0xf0]


def log(msg, level="INFO"):
    """Print timestamped log message"""
    ts = datetime.now().strftime('%H:%M:%S')
    print(f"[{ts}] {level}: {msg}")


def encode_varint(value):
    """Encode integer as protobuf varint"""
    result = []
    while value > 127:
        result.append((value & 0x7f) | 0x80)
        value >>= 7
    result.append(value)
    return bytes(result)


def decode_varint(data, pos):
    """Decode protobuf varint, return (value, new_pos)"""
    value = 0
    shift = 0
    while pos < len(data):
        b = data[pos]
        value |= (b & 0x7f) << shift
        pos += 1
        if not (b & 0x80):
            break
        shift += 7
    return value, pos


def encode_set_current_time():
    """Encode SetCurrentTime command"""
    # Command ID 1 (set time)
    # Field 1: timestamp in milliseconds
    timestamp_ms = int(datetime.now().timestamp() * 1000)
    payload = bytes([0x08]) + encode_varint(timestamp_ms)
    # Wrap in command envelope: field 1 = command type, field 2 = payload
    return bytes([0x08, 0x01, 0x12]) + bytes([len(payload)]) + payload


def encode_download_flash_pages(batch_mode=True, real_time=False):
    """
    Encode DownloadFlashPages command

    batch_mode=True: Download stored offline recordings
    real_time=True: Stream live audio
    """
    # Command ID 5 (download flash pages)
    # Field 1: batch_mode (bool)
    # Field 2: real_time (bool)
    payload = bytes([
        0x08, 0x01 if batch_mode else 0x00,  # field 1: batch_mode
        0x10, 0x01 if real_time else 0x00,   # field 2: real_time
    ])
    return bytes([0x08, 0x05, 0x12]) + bytes([len(payload)]) + payload


def encode_get_device_status():
    """Encode GetDeviceStatus command"""
    # Command ID 7 (get device status)
    return bytes([0x08, 0x07])


def encode_enable_data_stream(enable=True):
    """Encode EnableDataStream command"""
    # Command ID 2 (enable data stream)
    return bytes([0x08, 0x02, 0x10, 0x01 if enable else 0x00])


def encode_acknowledge_data(index):
    """Encode AcknowledgeProcessedData command"""
    # Command ID 6 (acknowledge)
    # Field 1: index
    payload = bytes([0x08]) + encode_varint(index)
    return bytes([0x08, 0x06, 0x12]) + bytes([len(payload)]) + payload


class LimitlessExtractor:
    def __init__(self):
        self.client = None
        self.device_address = None
        self.rx_buffer = bytearray()
        self.fragment_buffer = {}
        self.flash_pages = []
        self.opus_frames = []
        self.device_status = {}
        self.running = True
        self.pages_received = 0

    async def scan_for_pendant(self, timeout=10):
        """Scan for Limitless pendant"""
        log(f"Scanning for Limitless pendant ({timeout}s)...")

        devices = await BleakScanner.discover(timeout=timeout, return_adv=True)

        for device, adv_data in devices.values():
            name = device.name or adv_data.local_name or "Unknown"
            # Look for "Pendant" or device with Limitless service
            if "Pendant" in name or "Limitless" in name:
                log(f"Found: {name} at {device.address}")
                return device
            # Also check advertised services
            uuids = adv_data.service_uuids or []
            if LIMITLESS_SERVICE_UUID.lower() in [u.lower() for u in uuids]:
                log(f"Found Limitless service on: {name} at {device.address}")
                return device

        log("No Limitless pendant found", "WARN")
        return None

    async def connect(self, device):
        """Connect to pendant"""
        log(f"Connecting to {device.address}...")
        self.client = BleakClient(device.address)
        await self.client.connect()

        if not self.client.is_connected:
            raise Exception("Failed to connect")

        log("Connected!")
        self.device_address = device.address

        # List services
        log("Discovering services...")
        for service in self.client.services:
            log(f"  Service: {service.uuid}")
            for char in service.characteristics:
                props = ', '.join(char.properties)
                log(f"    Char: {char.uuid} [{props}]")

        return True

    async def get_battery_level(self):
        """Read battery level"""
        try:
            data = await self.client.read_gatt_char(BATTERY_LEVEL_UUID)
            if data:
                return data[0]
        except Exception as e:
            log(f"Could not read battery: {e}", "WARN")
        return None

    def handle_notification(self, sender, data):
        """Handle incoming BLE notification"""
        # Parse the BLE wrapper
        # Field 1: message index
        # Field 2: sequence number
        # Field 3: fragment count
        # Field 4: payload

        try:
            pos = 0
            msg_index = None
            seq_num = None
            frag_count = None
            payload = None

            while pos < len(data):
                field_tag = data[pos]
                field_num = field_tag >> 3
                wire_type = field_tag & 0x07
                pos += 1

                if wire_type == 0:  # Varint
                    value, pos = decode_varint(data, pos)
                    if field_num == 1:
                        msg_index = value
                    elif field_num == 2:
                        seq_num = value
                    elif field_num == 3:
                        frag_count = value
                elif wire_type == 2:  # Length-delimited
                    length, pos = decode_varint(data, pos)
                    if field_num == 4:
                        payload = data[pos:pos + length]
                    pos += length
                else:
                    break

            if payload:
                self.process_payload(payload, msg_index, seq_num, frag_count)

        except Exception as e:
            log(f"Error parsing notification: {e}", "WARN")

    def process_payload(self, payload, msg_index=None, seq_num=None, frag_count=None):
        """Process received payload data"""
        # Check if this is a device status response
        if len(payload) > 2 and payload[0] == 0x08:
            self.parse_device_status(payload)
            return

        # Check if this is a flash page
        if self.is_flash_page(payload):
            self.pages_received += 1
            frames = self.extract_opus_frames(payload)
            if frames:
                self.opus_frames.extend(frames)
                print(f"\rPages: {self.pages_received}, Frames: {len(self.opus_frames)}", end='', flush=True)

    def parse_device_status(self, data):
        """Parse device status response"""
        pos = 0
        while pos < len(data):
            field_tag = data[pos]
            field_num = field_tag >> 3
            wire_type = field_tag & 0x07
            pos += 1

            if wire_type == 0:  # Varint
                value, pos = decode_varint(data, pos)
                if field_num == 1:
                    self.device_status['oldest_flash_page'] = value
                elif field_num == 2:
                    self.device_status['newest_flash_page'] = value
                elif field_num == 3:
                    self.device_status['current_session'] = value
                elif field_num == 4:
                    self.device_status['free_pages'] = value
                elif field_num == 5:
                    self.device_status['total_pages'] = value
            elif wire_type == 2:
                length, pos = decode_varint(data, pos)
                pos += length

        if self.device_status:
            log(f"Device status: {self.device_status}")

    def is_flash_page(self, data):
        """Check if data looks like a flash page"""
        # Flash pages typically start with timestamp field (0x08)
        # and contain audio wrapper field (0x1a)
        return len(data) > 10 and (0x1a in data[:50] or 0x12 in data[:50])

    def extract_opus_frames(self, data):
        """Extract Opus frames from flash page data"""
        frames = []
        pos = 0

        while pos < len(data) - 10:
            # Look for audio container markers
            if data[pos] == 0x1a or data[pos] == 0x12:
                try:
                    container_len = data[pos + 1]
                    if 0x10 <= container_len <= 0x80 and pos + 2 + container_len <= len(data):
                        container = data[pos + 2:pos + 2 + container_len]

                        # Look for Opus data within container
                        inner_pos = 0
                        while inner_pos < len(container) - 5:
                            if container[inner_pos] == 0x22:  # Field 4
                                inner_pos += 1
                                if inner_pos < len(container):
                                    opus_len = container[inner_pos]
                                    inner_pos += 1
                                    if inner_pos + opus_len <= len(container):
                                        opus_data = container[inner_pos:inner_pos + opus_len]
                                        if len(opus_data) > 5 and opus_data[0] in VALID_OPUS_TOC_BYTES:
                                            frames.append(bytes(opus_data))
                                break
                            inner_pos += 1

                        pos += 2 + container_len
                        continue
                except:
                    pass
            pos += 1

        return frames

    async def start_batch_download(self):
        """Start batch mode download of stored recordings"""
        log("Starting batch download mode...")

        # Subscribe to notifications first (may trigger pairing)
        try:
            await self.client.start_notify(LIMITLESS_RX_UUID, self.handle_notification)
        except Exception as e:
            if "Encryption" in str(e) or "insufficient" in str(e).lower():
                log("Device requires pairing. Check System Settings > Bluetooth to pair with 'Pendant'", "ERROR")
                log("You may also need to unpair from your iPhone first", "WARN")
                raise
            raise

        # Sync time first
        log("Syncing time...")
        try:
            await self.client.write_gatt_char(LIMITLESS_TX_UUID, encode_set_current_time())
        except Exception as e:
            if "Encryption" in str(e) or "insufficient" in str(e).lower():
                log("Device requires pairing. Check System Settings > Bluetooth to pair with 'Pendant'", "ERROR")
                log("You may also need to unpair from your iPhone first", "WARN")
                raise
            raise
        await asyncio.sleep(0.5)

        # Get device status
        log("Getting device status...")
        await self.client.write_gatt_char(LIMITLESS_TX_UUID, encode_get_device_status())
        await asyncio.sleep(1)

        if self.device_status:
            oldest = self.device_status.get('oldest_flash_page', 'unknown')
            newest = self.device_status.get('newest_flash_page', 'unknown')
            log(f"Flash pages: {oldest} to {newest}")

        # Start batch download (stored recordings, not real-time)
        log("Requesting stored recordings (batch mode)...")
        cmd = encode_download_flash_pages(batch_mode=True, real_time=False)
        await self.client.write_gatt_char(LIMITLESS_TX_UUID, cmd)

        # Wait for data
        log("Receiving data... (Ctrl+C to stop)")
        try:
            while self.running:
                await asyncio.sleep(1)
                # Could add timeout or completion detection here
        except KeyboardInterrupt:
            log("\nStopping...")

        await self.client.stop_notify(LIMITLESS_RX_UUID)
        return self.opus_frames

    async def disconnect(self):
        """Disconnect from pendant"""
        if self.client and self.client.is_connected:
            await self.client.disconnect()
            log("Disconnected")


async def main():
    parser = argparse.ArgumentParser(description='Limitless Pendant BLE Extractor')
    parser.add_argument('--scan-only', action='store_true', help='Just scan for devices')
    parser.add_argument('--address', type=str, help='Direct device address (skip scan)')
    parser.add_argument('--timeout', type=int, default=30, help='Scan timeout in seconds')
    args = parser.parse_args()

    extractor = LimitlessExtractor()

    try:
        if args.scan_only:
            log("Scanning for BLE devices...")
            devices = await BleakScanner.discover(timeout=args.timeout, return_adv=True)
            print(f"\nFound {len(devices)} devices:\n")
            # Sort by RSSI (signal strength) - value is (BLEDevice, AdvertisementData) tuple
            sorted_devices = sorted(devices.values(), key=lambda x: x[1].rssi or -999, reverse=True)
            for device, adv_data in sorted_devices:
                name = device.name or adv_data.local_name or "Unknown"
                rssi = adv_data.rssi or "?"
                uuids = adv_data.service_uuids or []
                print(f"  {device.address}  RSSI:{rssi:>4}  {name}")
                if uuids:
                    for u in uuids[:3]:
                        print(f"    - {u}")
            return 0

        # Find device
        if args.address:
            # Scan and find the device by address
            log(f"Scanning for device {args.address}...")
            devices = await BleakScanner.discover(timeout=args.timeout, return_adv=True)
            device = None
            for dev, adv_data in devices.values():
                if dev.address.lower() == args.address.lower():
                    device = dev
                    log(f"Found: {dev.name or 'Unknown'} at {dev.address}")
                    break
            if not device:
                log(f"Device {args.address} not found", "ERROR")
                return 1
        else:
            device = await extractor.scan_for_pendant(timeout=args.timeout)
            if not device:
                log("Could not find pendant. Try --scan-only to list all devices.", "ERROR")
                return 1

        # Connect
        await extractor.connect(device)

        # Get battery
        battery = await extractor.get_battery_level()
        if battery:
            log(f"Battery: {battery}%")

        # Start download
        frames = await extractor.start_batch_download()

        if frames:
            log(f"\nExtracted {len(frames)} Opus frames")

            # Save frames
            OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
            timestamp = datetime.now().strftime('%Y%m%d_%H%M%S')
            output_file = OUTPUT_DIR / f'ble_extract_{timestamp}.opus'

            with open(output_file, 'wb') as f:
                for frame in frames:
                    f.write(frame)

            log(f"Saved to: {output_file}")

            # Estimate duration
            duration_sec = len(frames) * 0.02  # 20ms per frame
            log(f"Estimated duration: {duration_sec:.1f} seconds ({duration_sec/60:.1f} minutes)")
        else:
            log("No frames extracted", "WARN")

    except Exception as e:
        log(f"Error: {e}", "ERROR")
        import traceback
        traceback.print_exc()
        return 1
    finally:
        await extractor.disconnect()

    return 0


if __name__ == '__main__':
    asyncio.run(main())
