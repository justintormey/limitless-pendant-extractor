#!/usr/bin/env python3
"""
Diff two flash page dump runs produced by flash_page_dump.py.
"""

import argparse
import csv
import json
import sys
from datetime import datetime
from pathlib import Path


def load_manifest(run_dir: Path) -> dict:
    manifest = run_dir / "manifest.csv"
    if not manifest.exists():
        raise FileNotFoundError(f"manifest.csv not found: {manifest}")

    rows: dict[int, dict] = {}
    with manifest.open("r", newline="") as f:
        reader = csv.DictReader(f)
        for row in reader:
            page = int(row["page"])
            rows[page] = {
                "page": page,
                "bytes": int(row["bytes"]),
                "empty": int(row["empty"]),
                "count_1a": int(row["count_1a"]),
                "count_b8": int(row["count_b8"]),
                "sha256": row["sha256"],
                "parse_ok": int(row["parse_ok"]),
            }
    return rows


def main() -> int:
    parser = argparse.ArgumentParser(description="Diff two flash page dump folders")
    parser.add_argument("--before", required=True, help="Path to baseline dump folder")
    parser.add_argument("--after", required=True, help="Path to post-recording dump folder")
    parser.add_argument(
        "--output-dir",
        default="",
        help="Output directory for diff files (default: <after>/diff_<timestamp>)",
    )
    args = parser.parse_args()

    before_dir = Path(args.before).resolve()
    after_dir = Path(args.after).resolve()

    before = load_manifest(before_dir)
    after = load_manifest(after_dir)

    before_pages = set(before.keys())
    after_pages = set(after.keys())
    common = sorted(before_pages & after_pages)
    only_before = sorted(before_pages - after_pages)
    only_after = sorted(after_pages - before_pages)

    changed = []
    unchanged = 0
    for page in common:
        b = before[page]
        a = after[page]
        if b["sha256"] == a["sha256"]:
            unchanged += 1
            continue
        changed.append(
            {
                "page": page,
                "sha_before": b["sha256"],
                "sha_after": a["sha256"],
                "bytes_before": b["bytes"],
                "bytes_after": a["bytes"],
                "empty_before": b["empty"],
                "empty_after": a["empty"],
                "count_1a_before": b["count_1a"],
                "count_1a_after": a["count_1a"],
                "count_b8_before": b["count_b8"],
                "count_b8_after": a["count_b8"],
            }
        )

    ts = datetime.now().strftime("%Y%m%d_%H%M%S")
    output_dir = Path(args.output_dir).resolve() if args.output_dir else (after_dir / f"diff_{ts}")
    output_dir.mkdir(parents=True, exist_ok=True)

    changed_csv = output_dir / "changed_pages.csv"
    with changed_csv.open("w", newline="") as f:
        fieldnames = [
            "page",
            "sha_before",
            "sha_after",
            "bytes_before",
            "bytes_after",
            "empty_before",
            "empty_after",
            "count_1a_before",
            "count_1a_after",
            "count_b8_before",
            "count_b8_after",
        ]
        writer = csv.DictWriter(f, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(changed)

    summary = {
        "before_dir": str(before_dir),
        "after_dir": str(after_dir),
        "common_pages": len(common),
        "changed_pages": len(changed),
        "unchanged_pages": unchanged,
        "only_before_pages": only_before,
        "only_after_pages": only_after,
        "changed_pages_sample": [row["page"] for row in changed[:40]],
        "changed_csv": str(changed_csv),
    }

    summary_path = output_dir / "summary.json"
    summary_path.write_text(json.dumps(summary, indent=2))
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
