#!/usr/bin/env python3
"""
Read-only raw flash page dumper for Limitless Pendant.

This tool uses ONLY:
  flash page read <page>
or:
  flash page read_through <page>

No write/erase/clear commands are issued.
"""

import argparse
import csv
import glob
import hashlib
import json
import re
import sys
import time
from datetime import datetime
from pathlib import Path
from typing import Optional

import serial

HEX_LINE_RE = re.compile(r"^([0-9A-Fa-f]{8}):\s+((?:[0-9A-Fa-f]{2}\s+)+)")
PROMPT_RE = re.compile(r"uart:~\$\s*$")
DEVICE_PATTERNS = (
    "/dev/cu.usbmodem*",
    "/dev/cu.usbserial*",
    "/dev/cu.SLAB*",
)


def log(msg: str) -> None:
    ts = datetime.now().strftime("%H:%M:%S")
    print(f"[{ts}] {msg}")


def resolve_device(preferred: Optional[str]) -> Optional[str]:
    if preferred and Path(preferred).exists():
        return preferred

    candidates: list[str] = []
    for pattern in DEVICE_PATTERNS:
        candidates.extend(sorted(glob.glob(pattern)))
    return candidates[0] if candidates else None


def parse_hex_dump(text: str) -> bytes:
    """
    Parse shell hex dump into a single page payload.

    The UART stream can contain duplicate dump lines when async logs interleave.
    To avoid over-length pages, keep one row per offset and reconstruct bytes
    from unique addresses only.
    """
    rows: dict[int, list[int]] = {}
    for line in text.splitlines():
        match = HEX_LINE_RE.match(line.strip())
        if not match:
            continue
        try:
            offset = int(match.group(1), 16)
        except ValueError:
            continue
        if offset < 0 or offset >= 4096:
            continue
        if offset in rows:
            continue

        byte_vals: list[int] = []
        for hb in match.group(2).split():
            if len(hb) != 2:
                continue
            try:
                byte_vals.append(int(hb, 16))
            except ValueError:
                pass
        if byte_vals:
            rows[offset] = byte_vals

    data = bytearray()
    for offset in sorted(rows.keys()):
        data.extend(rows[offset])
    return bytes(data)


def read_command_output(ser: serial.Serial, timeout_s: float) -> str:
    buf = bytearray()
    start = time.time()
    saw_prompt = False

    while time.time() - start < timeout_s:
        if ser.in_waiting:
            buf.extend(ser.read(ser.in_waiting))
            text = buf.decode("utf-8", errors="replace")
            if PROMPT_RE.search(text):
                saw_prompt = True
                # Small extra window for trailing bytes
                time.sleep(0.05)
                if ser.in_waiting:
                    buf.extend(ser.read(ser.in_waiting))
                break
        else:
            time.sleep(0.005)

    if not saw_prompt and ser.in_waiting:
        buf.extend(ser.read(ser.in_waiting))
    return buf.decode("utf-8", errors="replace")


def is_empty(data: bytes) -> bool:
    if not data:
        return True
    return all(b == 0x00 for b in data) or all(b == 0xFF for b in data)


def page_range(start_page: int, end_page: int) -> list[int]:
    step = 1 if end_page >= start_page else -1
    return list(range(start_page, end_page + step, step))


def dump_pages(
    device: str,
    pages: list[int],
    read_through: bool,
    baud: int,
    timeout_s: float,
    retries: int,
    output_dir: Path,
    active_cs: Optional[int],
) -> dict:
    subcmd = "read_through" if read_through else "read"
    pages_dir = output_dir / "pages"
    pages_dir.mkdir(parents=True, exist_ok=True)
    manifest_path = output_dir / "manifest.csv"

    rows: list[dict] = []
    failures = 0
    started = time.time()

    ser = serial.Serial(device, baud, timeout=1)
    time.sleep(0.3)
    ser.write(b"\r\n")
    time.sleep(0.2)
    ser.reset_input_buffer()

    try:
        if active_cs is not None:
            ser.write(f"flash set_active_cs {active_cs}\r\n".encode("utf-8"))
            ser.flush()
            cs_out = read_command_output(ser, timeout_s=max(timeout_s, 2.0))
            if f"Active chip set to : {active_cs}" in cs_out:
                log(f"Pinned active flash chip to cs={active_cs}")
            else:
                sample = " ".join(cs_out.strip().splitlines()[-4:])
                log(
                    f"WARNING: could not confirm active_cs={active_cs}; "
                    f"response tail: {sample[:180]!r}"
                )

        for idx, page in enumerate(pages, start=1):
            data = b""
            parse_ok = False
            raw_sample = ""

            for attempt in range(1, retries + 1):
                ser.reset_input_buffer()
                cmd = f"flash page {subcmd} {page}\r\n"
                ser.write(cmd.encode("utf-8"))
                ser.flush()
                text = read_command_output(ser, timeout_s=timeout_s)
                parsed = parse_hex_dump(text)
                raw_sample = text[:300]
                if parsed:
                    data = parsed
                    parse_ok = True
                    break
                if attempt < retries:
                    time.sleep(0.15)

            if not parse_ok:
                failures += 1

            page_file = pages_dir / f"page_{page:06d}.bin"
            page_file.write_bytes(data)

            sha256 = hashlib.sha256(data).hexdigest() if data else ""
            row = {
                "page": page,
                "bytes": len(data),
                "empty": int(is_empty(data)),
                "count_1a": data.count(0x1A) if data else 0,
                "count_b8": data.count(0xB8) if data else 0,
                "sha256": sha256,
                "parse_ok": int(parse_ok),
            }
            rows.append(row)

            if idx == 1 or idx == len(pages) or idx % 25 == 0:
                elapsed = time.time() - started
                rate = idx / elapsed if elapsed else 0.0
                log(
                    f"Progress {idx}/{len(pages)} ({idx/len(pages)*100:.1f}%) "
                    f"rate={rate:.2f}/s parse_failures={failures}"
                )
                if not parse_ok and raw_sample:
                    log(f"Page {page} parse failed sample: {raw_sample[:120]!r}")
    finally:
        ser.close()

    with manifest_path.open("w", newline="") as f:
        writer = csv.DictWriter(
            f, fieldnames=["page", "bytes", "empty", "count_1a", "count_b8", "sha256", "parse_ok"]
        )
        writer.writeheader()
        writer.writerows(rows)

    elapsed = time.time() - started
    summary = {
        "device": device,
        "page_start": pages[0],
        "page_end": pages[-1],
        "page_count": len(pages),
        "read_mode": subcmd,
        "baud": baud,
        "timeout_s": timeout_s,
        "retries": retries,
        "active_cs": active_cs,
        "duration_s": elapsed,
        "failures": failures,
        "nonempty_pages": sum(1 for r in rows if r["empty"] == 0),
        "output_dir": str(output_dir),
        "manifest": str(manifest_path),
    }
    (output_dir / "summary.json").write_text(json.dumps(summary, indent=2))
    return summary


def main() -> int:
    parser = argparse.ArgumentParser(description="Read-only raw flash page dump")
    parser.add_argument("--device", type=str, default=None, help="Serial device path")
    parser.add_argument("--start-page", type=int, required=True, help="Start page (inclusive)")
    parser.add_argument("--end-page", type=int, required=True, help="End page (inclusive)")
    parser.add_argument("--read-through", action="store_true", help="Use flash page read_through")
    parser.add_argument("--baud", type=int, default=115200, help="Serial baud rate")
    parser.add_argument(
        "--active-cs",
        type=int,
        default=None,
        help="Optional flash chip selector (runs `flash set_active_cs <N>` before reads)",
    )
    parser.add_argument("--timeout", type=float, default=4.0, help="Per-page read timeout in seconds")
    parser.add_argument("--retries", type=int, default=2, help="Retries per page")
    parser.add_argument(
        "--output-root",
        type=str,
        default=str(Path(__file__).resolve().parents[1] / "extracted" / "flash_dumps"),
        help="Directory where dump folders are created",
    )
    parser.add_argument("--label", type=str, default="", help="Optional run label")
    args = parser.parse_args()

    device = resolve_device(args.device)
    if not device:
        print("ERROR: no USB serial device found.", file=sys.stderr)
        return 1

    pages = page_range(args.start_page, args.end_page)
    ts = datetime.now().strftime("%Y%m%d_%H%M%S")
    safe_label = re.sub(r"[^A-Za-z0-9._-]+", "_", args.label.strip()) if args.label else ""
    default_label = f"p{pages[0]}_to_{pages[-1]}"
    run_name = f"{ts}_{safe_label or default_label}"
    output_dir = Path(args.output_root) / run_name
    output_dir.mkdir(parents=True, exist_ok=True)

    log(f"Using serial device: {device}")
    log(f"Dumping pages {pages[0]}..{pages[-1]} ({len(pages)} pages)")
    log(f"Output: {output_dir}")
    if args.read_through:
        log("Mode: flash page read_through")
    else:
        log("Mode: flash page read")
    if args.active_cs is not None:
        log(f"Requested active flash chip: cs={args.active_cs}")

    summary = dump_pages(
        device=device,
        pages=pages,
        read_through=args.read_through,
        baud=args.baud,
        timeout_s=args.timeout,
        retries=args.retries,
        output_dir=output_dir,
        active_cs=args.active_cs,
    )

    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
