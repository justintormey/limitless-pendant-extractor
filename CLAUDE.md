# limitless-pendant-extractor — Claude Code Brief

## Product Vision

Extract and preserve audio recordings from the Limitless AI Pendant after service shutdown. Provides two extraction methods: USB serial (stable, slow) and BLE via iOS app (fast, wireless). This is a **Tier 4 maintenance project**—extraction is complete and archived; focus is on QA and stability only.

## Tech Stack

- **Python 3.8+**: Extraction tools, audio processing
- **Flutter 3.x**: iOS BLE extraction app
- **FFmpeg**: WAV conversion
- **Opus codec**: Audio format on device
- **Protobuf-like containers**: Audio frame wrapping

## Project Structure

- `tools/` – Python extraction scripts
  - `extractor.py` – USB serial extractor (main entry point)
  - `split_by_date.py` – Extract audio by recording date
  - `robust_extract.py`, `flash_page_dump.py` – Utilities
  - `deprecated/` – Old versions (ignore)
- `flutter_app/` – iOS BLE extraction app (`lib/main.dart`, iOS project in `ios/`)
- `tests/` – Unit tests for frame extraction and OGG utilities
- `research/` – Planning docs (historical)
- `archive/` – Extracted data (gitignored)
- `history.md` – Detailed extraction results and technical decisions
- `flash_recovery_workflow.md` – Specialized recovery procedure
- `README.md` – Full user documentation

## Current Status

✅ **Complete** – 34 hours of audio extracted across 9 recording days (Dec 2025–Feb 2026)

⚠️ **QA needed** – Owner requests a fresh QA pass to confirm feature completeness and usability for the Limitless community, then archive.

## Key Decisions & Architecture

- **USB serial** (~3KB/s): Stable, slow; uses Zephyr shell `ftl read_sector` commands
- **BLE** (~100KB/s): Faster; requires iPhone, chunked streaming (5MB) to prevent memory issues
- **Sector range**: Audio stored in sectors ~64,336–97,509 (4KB each)
- **Frame format**: Custom protobuf container wrapping Opus frames (config 23, mono, 20ms)

## Agent Notes

- **Do NOT factory reset the pendant** – erases unsynced recordings
- USB extraction is reliable but takes 40–60 hours for full range; consider resuming with `--resume`
- BLE app requires iOS device and Bluetooth permissions; file transfer via Xcode device browser
- Tests in `tests/` verify frame parsing and OGG writing – run before any changes
- Keep `archive/` in `.gitignore`; extracted audio is large (~11GB WAV)
- `history.md` has extraction timestamps and specific sector findings; reference before assuming device state
- This is maintenance-only: fix bugs, improve stability, document edge cases, but do not add new features
---

## Versioning — Semantic Versioning (mandatory)

This project follows [Semantic Versioning 2.0.0](https://semver.org/): `MAJOR.MINOR.PATCH`. Any agent/LLM making changes here MUST bump the version automatically as part of the change — never wait to be asked.

- **MAJOR** — breaking change: removed/renamed capability, incompatible API/CLI/schema/data-format/UX change
- **MINOR** — new backward-compatible functionality
- **PATCH** — backward-compatible bug fix, perf tweak, copy correction
- Docs-only or internal-refactor changes with no behavior change: no bump
- Pre-1.0 (`0.y.z`): breaking → MINOR, everything else → PATCH; new projects start at `0.1.0`

In the SAME commit as the change, update the version everywhere it appears:
1. **Source of truth** — whatever this repo uses (`package.json`, `VERSION`, `Info.plist`/`project.yml` `MARKETING_VERSION`, `pyproject.toml`, site footer constant). If none exists yet, create a root `VERSION` file at `0.1.0`.
2. **Documentation** — add a `CHANGELOG.md` entry (create the file if missing); update README/docs anywhere a version is stated.
3. **User interface** — not every UI displays a version and that's fine; never add one where none exists. Any surface that already shows a version (About screen, footer, settings, CLI `--version`) must be correct — reading from the single source of truth, never a second hardcoded copy.
4. **GitHub** — tag the release commit `vX.Y.Z` and push the tag with the branch (GitHub Releases for MAJOR/MINOR on repos that use them).
