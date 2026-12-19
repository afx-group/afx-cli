# Changelog

## 0.1.5 (unreleased)

Regenerated from the AFX hub with `release/sync-from-hub.mjs` (hub origin/main 9fba7a297961, committed 2026-12-04). 0.1.4 carried a bundle pinned to hub 89c044321 (2026-10-25). No code was written by hand in this release; everything below is the diff between the two hub snapshots.

- Bundled `scripts/`: 96 files added, 64 files changed (54 of the 81 files shipped in 0.1.4 differed from hub main), 1 file removed (`scripts/smoke.sh`), 31 unchanged. The bundle now lists 191 files in `CHECKSUMS` (was 82).
- `GUARD_VERSION.json`: `hubSha` 89c0443215ed -> 9fba7a297961, `version` 0.1.5.
- `VERSION`, `package.json`, `homebrew/afx-cli.rb`, `winget/*`: version 0.1.5; the formula and winget hash is the sha256 of the deterministic 0.1.5 tarball (508dc33438704a407003b27634b771eb67155099d0b87091af7ec0757dc3b8b3).
- `README.md` and `NOTICE` refreshed from the hub's public templates.
- New `release/sync-from-hub.mjs`: rebuilds this tree from a landed hub ref by running the hub's own `export-public.mjs`; it refuses a ref that is not on the hub's origin/main.
