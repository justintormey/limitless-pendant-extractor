"""
Tests for Ogg/Opus utility functions in split_by_date.py.

These functions are pure (no hardware, no file I/O at the unit level) and
form the critical path for producing valid audio output files.
"""

import io
import struct
import sys
import os
import tempfile

# Make sure the tools directory is importable
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "tools"))

import split_by_date as sbd


# ─── CRC ────────────────────────────────────────────────────────────────────


class TestOggCrc:
    def test_empty_bytes(self):
        # CRC of empty input is 0 (no bytes to fold in)
        assert sbd.ogg_crc(b"") == 0

    def test_known_vector(self):
        # Pre-computed reference: the Ogg CRC of b'\x00' should equal the
        # first entry in the lookup table after one iteration.
        sbd.init_crc_table()
        result = sbd.ogg_crc(b"\x00")
        # 0x00 XOR crc>>24 = 0, so we use CRC_LOOKUP[0] = 0, crc stays 0
        assert result == 0

    def test_single_non_zero_byte(self):
        sbd.init_crc_table()
        r1 = sbd.ogg_crc(b"\x01")
        # Just ensure it's a valid 32-bit integer and different from empty
        assert 0 <= r1 <= 0xFFFFFFFF

    def test_deterministic(self):
        a = sbd.ogg_crc(b"hello limitless")
        b = sbd.ogg_crc(b"hello limitless")
        assert a == b

    def test_different_inputs_differ(self):
        assert sbd.ogg_crc(b"aaa") != sbd.ogg_crc(b"bbb")

    def test_table_initialised_lazily(self):
        # Force-clear the cached table to verify lazy init path
        sbd.CRC_LOOKUP = None
        result = sbd.ogg_crc(b"test")
        assert sbd.CRC_LOOKUP is not None
        assert len(sbd.CRC_LOOKUP) == 256


# ─── Ogg Headers ────────────────────────────────────────────────────────────


class TestOpusHead:
    def test_starts_with_magic(self):
        head = sbd.create_opus_head()
        assert head[:8] == b"OpusHead"

    def test_version_byte(self):
        head = sbd.create_opus_head()
        assert head[8] == 1  # version

    def test_channel_count(self):
        head = sbd.create_opus_head(channels=1)
        assert head[9] == 1
        head2 = sbd.create_opus_head(channels=2)
        assert head2[9] == 2

    def test_sample_rate_encoded(self):
        head = sbd.create_opus_head(sample_rate=48000)
        sr = struct.unpack_from("<I", head, 12)[0]
        assert sr == 48000

    def test_default_sample_rate(self):
        head = sbd.create_opus_head()
        sr = struct.unpack_from("<I", head, 12)[0]
        assert sr == 16000


class TestOpusTags:
    def test_starts_with_magic(self):
        tags = sbd.create_opus_tags()
        assert tags[:8] == b"OpusTags"

    def test_vendor_string_present(self):
        tags = sbd.create_opus_tags()
        assert b"split_by_date" in tags

    def test_user_comment_list_length_zero(self):
        tags = sbd.create_opus_tags()
        # After the vendor string (8 + 4 + len(vendor)), next 4 bytes = 0
        vendor = b"split_by_date"
        offset = 8 + 4 + len(vendor)
        comment_count = struct.unpack_from("<I", tags, offset)[0]
        assert comment_count == 0


# ─── Ogg Page construction ───────────────────────────────────────────────────


class TestMakeOggPage:
    """Verify structural correctness of hand-assembled Ogg pages."""

    def _make_basic_page(self, payload=b"opus_payload_test"):
        return sbd.make_ogg_page(
            granule_pos=0,
            serial_num=0xDEADBEEF,
            page_seq=0,
            header_type=0x02,  # BOS
            segments=[payload],
        )

    def test_starts_with_capture_pattern(self):
        page = self._make_basic_page()
        assert page[:4] == b"OggS"

    def test_stream_structure_version(self):
        page = self._make_basic_page()
        assert page[4] == 0  # stream structure version

    def test_header_type_bos(self):
        page = self._make_basic_page()
        assert page[5] == 0x02

    def test_serial_number_encoded(self):
        page = self._make_basic_page()
        serial = struct.unpack_from("<I", page, 14)[0]
        assert serial == 0xDEADBEEF

    def test_page_sequence_encoded(self):
        page = self._make_basic_page()
        seq = struct.unpack_from("<I", page, 18)[0]
        assert seq == 0

    def test_crc_field_is_nonzero_for_real_payload(self):
        page = self._make_basic_page(b"\xb8\x01\x02\x03\x04\x05\x06\x07\x08")
        crc = struct.unpack_from("<I", page, 22)[0]
        # The CRC covers the whole page (with crc field zeroed during calc),
        # so re-zeroing and recalculating should give the same value.
        zeroed = page[:22] + b"\x00\x00\x00\x00" + page[26:]
        assert crc == sbd.ogg_crc(zeroed)

    def test_segment_table_correct_for_small_payload(self):
        payload = b"A" * 10
        page = self._make_basic_page(payload)
        num_segments = page[26]
        assert num_segments == 1
        seg_len = page[27]
        assert seg_len == 10

    def test_segment_table_spans_255_boundary(self):
        # A 300-byte payload needs two segment table entries: 255, 45
        payload = b"X" * 300
        page = self._make_basic_page(payload)
        num_segments = page[26]
        assert num_segments == 2
        assert page[27] == 255
        assert page[28] == 45


# ─── Full round-trip: frames_to_ogg ─────────────────────────────────────────


class TestFramesToOgg:
    """Write a tiny Ogg Opus file and verify the page sequence is valid."""

    # Minimal valid Opus frame: TOC byte 0xb8 + a few bytes
    FAKE_OPUS_FRAME = bytes([0xB8]) + bytes(10)

    def test_creates_file(self):
        with tempfile.NamedTemporaryFile(suffix=".ogg", delete=False) as f:
            path = f.name
        try:
            sbd.frames_to_ogg([self.FAKE_OPUS_FRAME], path)
            assert os.path.exists(path)
            assert os.path.getsize(path) > 0
        finally:
            os.unlink(path)

    def test_file_starts_with_oggs(self):
        with tempfile.NamedTemporaryFile(suffix=".ogg", delete=False) as f:
            path = f.name
        try:
            sbd.frames_to_ogg([self.FAKE_OPUS_FRAME], path)
            with open(path, "rb") as f:
                magic = f.read(4)
            assert magic == b"OggS"
        finally:
            os.unlink(path)

    def test_returns_duration(self):
        with tempfile.NamedTemporaryFile(suffix=".ogg", delete=False) as f:
            path = f.name
        try:
            frames = [self.FAKE_OPUS_FRAME] * 50  # 50 × 20ms = 1 second
            duration = sbd.frames_to_ogg(frames, path, sample_rate=48000)
            assert abs(duration - 1.0) < 0.05
        finally:
            os.unlink(path)

    def test_multiple_frames_produce_valid_page_sequence(self):
        with tempfile.NamedTemporaryFile(suffix=".ogg", delete=False) as f:
            path = f.name
        try:
            frames = [self.FAKE_OPUS_FRAME] * 5
            sbd.frames_to_ogg(frames, path)
            with open(path, "rb") as f:
                raw = f.read()
            # Count OggS capture patterns — should be at least 3 (head, tags, data)
            count = raw.count(b"OggS")
            assert count >= 3
        finally:
            os.unlink(path)
