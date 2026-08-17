# Changelog

All notable changes to this project are documented here.
Format: [Keep a Changelog](https://keepachangelog.com/en/1.0.0/)

## [Unreleased]

### Added
- Added a confirmed **Move Last Capture to Trash…** action over the UUID-authoritative deletion core — keeps synchronous Trash/SQLite work off the main actor, accepts only the last completed capture ID, blocks capture and normal quit through retryable recovery, and never exposes raw deletion paths or errors in UI status.
- Added a UUID-authoritative coordinated capture-deletion core — strictly validates the locked SQLite graph and direct storage paths before any side effect, moves verified file identities through an internal recoverable Trash boundary, retains exact rolled-back snapshots for idempotent retry, rejects unindexed UUIDs, reconciles ambiguous commits without overclaiming unknown states, and verifies legacy NULL-ID and unrelated rows are unchanged before commit.
- Added persistent UUID capture bundles and recovery-aware storage — gives same-minute sessions unique typed-role staging/final filenames, applies versioned nullable-ID migration without rewriting legacy rows, rejects ID reuse and unsafe values/paths/symlinks, pins storage identities and binds each WAV to its recorder-created inode, uses verified same-directory quarantine cleanup without pathname-delete fallback, preserves raced replacements as residuals, reconciles exact SQLite commit outcomes before compensating owned file moves, safely quotes operator labels in YAML, and reports conservative recovery locators across unavoidable filesystem/database race and crash windows.
- Added one per-session consent confirmation, attempt-bound capture lifecycle, and a non-hideable active-capture HUD for FaceTime/audio recording — reports Recording only after both sources start, rejects stale callbacks, serializes save/discard/termination, retains the stream recorder across genuine or unknown stop failures, releases it once when ScreenCaptureKit positively confirms a stopped/not-started stream, and preserves a visible quit-blocking recovery bundle when cleanup or persistence cannot finish.
- Documented FaceTime/audio capture storage, indefinite retention, third-party consent duties, current deletion limits, and the private-by-default Hub handoff boundary — gives operators an evidence-based privacy contract while coordinated consent and disposal controls are implemented.
- Added a live Hub runtime config operator panel — lets ZenithOS inspect manifest-backed env/secret status, check model-profile connectivity, validate STT configuration, save safe non-secret model overrides, and expose ElevenLabs token rotation only when Hub advertises a safe one-shot provider-secret write target.
- Added configurable Hub artifact mounts and Hub-served artifact fallback previews for typed case slot files — lets operators preview Hub runtime artifacts from mounted data directories first, then authenticated Hub content endpoints when no mount resolves.
- Established ZenithOS as a standalone repository under `~/repos` — separates the SwiftUI operator app from the vault workspace so it can have its own remote, CI, and review boundary.

### Changed
- Changed Matrix to default to the Zenith production homeserver, with an explicit restart-safe Local Development selection shared by human and Sophia clients.
- Upgraded CI checkout to `actions/checkout@v6` — keeps the Matrix/ZenithOS release-train CI path on the current Node 24-compatible GitHub Actions runtime.
- Reframed the README as a searchable architecture orientation map — gives public readers and future contributors subsystem ownership, data-flow, credential, and verification boundaries before installation details.
- Hardened public-repo ignore rules for local secrets, virtualenvs, pycache, logs, sessions, and database artifacts — keeps generated/runtime state out of future commits.

### Fixed
- Fixed Hub runtime config decoding for manifest `environment` maps and top-level secret status rows — makes the operator panel show live env/secret coverage instead of `env 0 · secrets 0` after Hub deploy.
- Marked Markdown WebKit callbacks as main-actor isolated — keeps the initial GitHub macOS CI build compatible with stricter Swift actor checking.
