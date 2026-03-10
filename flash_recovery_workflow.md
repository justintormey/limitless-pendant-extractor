# Flash Recovery Workflow (Read-Only)

This workflow is for forensic discovery after suspected `delete_flash_page` pruning.

Important on this unit:

- Use `--active-cs 1` for non-empty dumps. Other values (for example `2`/`4`) can read as all-zero pages.
- `allow_recording_on_usb: 0` means you must unplug USB to create a new recording for before/after diff tests.
- `storage status` page counters are relative to Storage Area 2. Convert to absolute flash pages with:
  - `absolute_page = 768 + relative_page`
  - Example: `@NEWEST 711` means absolute flash page `1479`.

## 1) Baseline Dump

```bash
source venv/bin/activate
python3 -u tools/flash_page_dump.py \
  --device /dev/cu.usbmodem101 \
  --active-cs 1 \
  --start-page 768 \
  --end-page 1212 \
  --timeout 4.0 \
  --retries 2 \
  --label baseline_pre_recording \
  2>&1 | tee flash_baseline_dump.log
```

## 2) Controlled New Recording

Record a short known sample (30-60s) on the pendant.

## 3) Post-Recording Dump

```bash
source venv/bin/activate
python3 -u tools/flash_page_dump.py \
  --device /dev/cu.usbmodem101 \
  --active-cs 1 \
  --start-page 768 \
  --end-page 1212 \
  --timeout 4.0 \
  --retries 2 \
  --label post_recording \
  2>&1 | tee flash_post_dump.log
```

## 4) Diff Baseline vs Post

Replace dump folder names below with actual run folders under `extracted/flash_dumps/`.

```bash
source venv/bin/activate
python3 tools/flash_page_diff.py \
  --before extracted/flash_dumps/<baseline_folder> \
  --after extracted/flash_dumps/<post_folder>
```

## 5) Review Candidates

Inspect changed pages first:

- `.../diff_<timestamp>/changed_pages.csv`
- `.../diff_<timestamp>/summary.json`

Then prioritize pages with higher `count_b8` and `count_1a` deltas for parser work.
