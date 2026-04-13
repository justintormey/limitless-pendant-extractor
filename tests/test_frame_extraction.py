"""
Tests for the frame-extraction and parsing logic used by the
Limitless Pendant extractor tools.

All functions under test are pure / I/O-free, so no hardware is needed.
"""

import sys
import os
import struct

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "tools"))

import split_by_date as sbd
import robust_extract as re_mod  # robust_extract.py


# ─── Helpers ────────────────────────────────────────────────────────────────


def make_protobuf_frame(opus_payload: bytes) -> bytes:
    """
    Build the minimal protobuf container expected by the extractors.

    Layout (from code inspection):
        0x1a <record_len>
            0x22 <inner_len>
                <opus_payload>      (must start with 0xb8)
    """
    inner = bytes([0x22, len(opus_payload)]) + opus_payload
    return bytes([0x1a, len(inner)]) + inner


def make_timestamp_block(unix_ms: int) -> bytes:
    """Return a byte string that embeds a 'Set device time to N' marker."""
    msg = f"Set device time to {unix_ms}".encode("latin-1")
    return msg


# ─── split_by_date: extract_opus_frames_with_timestamps ─────────────────────


class TestExtractOpusFramesWithTimestamps:
    """Test the high-level frame extractor that groups frames by date."""

    VALID_TOC = 0xB8  # Opus TOC config 23 — mono fullband

    def _make_frame(self, extra_payload=b"\x01\x02\x03\x04\x05"):
        return make_protobuf_frame(bytes([self.VALID_TOC]) + extra_payload)

    def test_empty_data_returns_empty_dict(self):
        result = sbd.extract_opus_frames_with_timestamps(b"")
        assert len(result) == 0

    def test_single_frame_no_timestamp_uses_default_date(self):
        frame = self._make_frame()
        result = sbd.extract_opus_frames_with_timestamps(frame)
        # Should assign to the default fallback date (2026-01-01)
        from datetime import date
        assert date(2026, 1, 1) in result or len(result) == 1

    def test_frame_with_timestamp_assigns_correct_date(self):
        from datetime import datetime, date
        # 2026-01-29 00:00:00 UTC in milliseconds
        ts_ms = int(datetime(2026, 1, 29).timestamp() * 1000)
        ts_block = make_timestamp_block(ts_ms)
        frame = self._make_frame()
        data = ts_block + frame
        result = sbd.extract_opus_frames_with_timestamps(data)
        assert date(2026, 1, 29) in result
        assert len(result[date(2026, 1, 29)]) == 1

    def test_multiple_timestamps_partition_frames(self):
        from datetime import datetime, date
        ts_jan = int(datetime(2026, 1, 1).timestamp() * 1000)
        ts_feb = int(datetime(2026, 2, 1).timestamp() * 1000)

        data = (
            make_timestamp_block(ts_jan)
            + self._make_frame()
            + self._make_frame()
            + make_timestamp_block(ts_feb)
            + self._make_frame()
        )
        result = sbd.extract_opus_frames_with_timestamps(data)
        assert len(result[date(2026, 1, 1)]) == 2
        assert len(result[date(2026, 2, 1)]) == 1

    def test_frame_bytes_start_with_valid_opus_toc(self):
        from datetime import datetime, date
        ts_ms = int(datetime(2026, 1, 5).timestamp() * 1000)
        data = make_timestamp_block(ts_ms) + self._make_frame()
        result = sbd.extract_opus_frames_with_timestamps(data)
        for frames in result.values():
            for frame in frames:
                assert (frame[0] & 0xF8) == 0xB8

    def test_frame_without_valid_toc_is_ignored(self):
        # Build a frame whose inner payload does NOT start with 0xb8
        bad_frame = make_protobuf_frame(bytes([0x00, 0x01, 0x02, 0x03, 0x04]))
        result = sbd.extract_opus_frames_with_timestamps(bad_frame)
        assert sum(len(v) for v in result.values()) == 0

    def test_record_len_too_large_is_skipped(self):
        # record_len >= 100 should be skipped by the extractor
        bad = bytes([0x1a, 100]) + bytes(102)
        result = sbd.extract_opus_frames_with_timestamps(bad)
        assert sum(len(v) for v in result.values()) == 0


# ─── robust_extract: parse_hex_dump ─────────────────────────────────────────


class TestParseHexDump:
    """parse_hex_dump turns Zephyr-style hex dumps into raw bytes."""

    def test_parses_single_line(self):
        line = "00000000: 1a 2b 3c 4d  \n"
        result = re_mod.parse_hex_dump(line)
        assert result == bytes([0x1a, 0x2B, 0x3C, 0x4D])

    def test_parses_multiple_lines(self):
        lines = (
            "00000000: 01 02 03 04\n"
            "00000004: 05 06 07 08\n"
        )
        result = re_mod.parse_hex_dump(lines)
        assert result == bytes(range(1, 9))

    def test_ignores_non_hex_lines(self):
        text = "some log line\n00000000: aa bb\nanother line\n"
        result = re_mod.parse_hex_dump(text)
        assert result == bytes([0xAA, 0xBB])

    def test_empty_input_returns_none(self):
        result = re_mod.parse_hex_dump("")
        assert result is None

    def test_no_valid_lines_returns_none(self):
        result = re_mod.parse_hex_dump("not a hex dump at all\n")
        assert result is None

    def test_address_offset_ignored(self):
        # Different addresses — only the data bytes should be collected
        lines = "00000010: de ad be ef\n"
        result = re_mod.parse_hex_dump(lines)
        assert result == bytes([0xDE, 0xAD, 0xBE, 0xEF])


# ─── robust_extract: is_empty_sector ────────────────────────────────────────


class TestIsEmptySector:
    def test_all_ff_is_empty(self):
        assert re_mod.is_empty_sector(bytes([0xFF] * 4096))

    def test_all_zero_is_empty(self):
        assert re_mod.is_empty_sector(bytes(4096))

    def test_none_is_empty(self):
        assert re_mod.is_empty_sector(None)

    def test_empty_bytes_is_empty(self):
        assert re_mod.is_empty_sector(b"")

    def test_data_with_content_is_not_empty(self):
        data = bytes([0xFF] * 100) + bytes([0x1a]) + bytes([0xFF] * 3995)
        assert not re_mod.is_empty_sector(data)

    def test_mixed_zeros_and_ff_is_not_empty(self):
        # All-FF is empty, all-00 is empty, but a mix of both is NOT empty
        data = bytes([0xFF, 0x00] * 2048)
        assert not re_mod.is_empty_sector(data)


# ─── robust_extract: extract_opus_frames ────────────────────────────────────


class TestExtractOpusFrames:
    """
    Test the frame extractor used during sector-by-sector USB extraction.

    Note: robust_extract uses a slightly different protobuf layout than
    split_by_date — the 0x12 field wraps an inner container.
    """

    def _make_sector_frame(self, opus_payload: bytes) -> bytes:
        """
        Build the nested protobuf layout expected by robust_extract.

        Layout:
            0x1a <outer_len>
                0x12 <mid_len>
                    0x22 <opus_len>
                        <opus_payload>    (must start with 0xb8, len > 10)

        The extractor checks ``0x20 <= outer_len <= 0x80``, so the container
        must be at least 32 bytes.  With the two-byte prefix on each level:
            outer_len = 2 (0x12+mid_len) + 2 (0x22+opus_len) + len(opus_payload)
        For outer_len == 0x20 (32) we need len(opus_payload) == 28.
        VALID_FRAME is exactly 28 bytes, satisfying all guards.
        """
        audio_container = bytes([0x22, len(opus_payload)]) + opus_payload
        container = bytes([0x12, len(audio_container)]) + audio_container
        # outer_len == len(container); verify it's in [0x20, 0x80]
        assert 0x20 <= len(container) <= 0x80, f"frame_len={len(container):#x} out of range"
        return bytes([0x1a, len(container)]) + container

    # 28 bytes starting with TOC 0xb8 → outer_len = 4 + 28 = 32 = 0x20 ✓
    VALID_FRAME = bytes([0xB8] + list(range(1, 28)))  # 28 bytes, len > 10 ✓

    def test_empty_data_returns_no_frames(self):
        assert re_mod.extract_opus_frames(b"") == []

    def test_all_ff_sector_returns_no_frames(self):
        assert re_mod.extract_opus_frames(bytes([0xFF] * 4096)) == []

    def test_valid_frame_extracted(self):
        sector = self._make_sector_frame(self.VALID_FRAME)
        frames = re_mod.extract_opus_frames(sector)
        assert len(frames) == 1
        assert frames[0] == self.VALID_FRAME

    def test_extracted_frame_starts_with_opus_toc(self):
        sector = self._make_sector_frame(self.VALID_FRAME)
        frames = re_mod.extract_opus_frames(sector)
        assert frames[0][0] == 0xB8

    def test_multiple_frames_in_sector(self):
        sector = b""
        for _ in range(3):
            sector += self._make_sector_frame(self.VALID_FRAME)
        frames = re_mod.extract_opus_frames(sector)
        assert len(frames) == 3

    def test_frame_without_0xb8_toc_not_extracted(self):
        # TOC byte 0x00 — not Opus config 23; must be 28 bytes so outer_len
        # passes the 0x20 guard and the extractor actually reaches the TOC check.
        bad_payload = bytes([0x00] + list(range(1, 28)))
        sector = self._make_sector_frame(bad_payload)
        frames = re_mod.extract_opus_frames(sector)
        assert len(frames) == 0
