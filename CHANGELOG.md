# Changelog

This project follows [Semantic Versioning](https://semver.org/).

## [0.1.0] - 2026-08-18

SemVer baseline established.

- Extraction tools built: USB serial extractor (`tools/extractor.py`, Zephyr shell `ftl read_sector`) and a Flutter iOS BLE app (`flutter_app/`) for faster wireless extraction after Limitless shut down its service.
- 2026-02-04: Extraction results — 34 hours of audio recovered across 9 recording days (Dec 2025-Feb 2026).
- 2026-02-15 to 02-17: USB forensics / active-chip recovery updates, refining sector-layout understanding and extraction reliability.
- Tests + `pyproject.toml` added, `parse_hex_dump` bug fixed; repo prepared for public visibility and a flash-recovery workflow documented.
- Version `0.1.0` adopted as-is from the existing `pyproject.toml` (project status per `CLAUDE.md`: extraction complete, maintenance/QA-only).
