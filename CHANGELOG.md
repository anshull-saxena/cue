# Changelog

All notable changes to this project will be documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `LiveBrain` execution loop using the OpenAI Responses API over a session-reused WebSocket with HTTPS fallback, streaming action-line parsing, pre-click window and 72x32 pixel-diff checks (`QuickGuard`), focus checks, and local task history export (`~/Library/Logs/SkySteer/`).
- Native macOS desktop integration (`MacDesktop`) using `ScreenCaptureKit`, `CGEvent` input synthesis, Accessibility target checks, on-demand permission checks, and a listen-only Input Monitoring takeover listener.
- OpenAI model verification (synthetic vision check), connection warm-up, and OpenAI Realtime voice transcription (`Providers`).
- Native macOS menu-bar app (`SkySteerApp`) with Connect OpenAI setup, Rehearsal ghost-cursor previews, explicit two-step Execute activation, approval panel, floating status capsule, and Task History viewer.
- Local packaging and trial scripts (`Scripts/package.sh`, `Scripts/try.sh`) with automatic local/Apple certificate detection, ad-hoc fallback, and `--skip-cli` compatibility.
- Open-source documentation and GitHub templates (`CONTRIBUTING.md`, `SECURITY.md`, `CODE_OF_CONDUCT.md`, `CHANGELOG.md`, and `.github/` issue and pull request templates).

### Changed

- Execute takeover now pauses on a single non-autorepeat `Esc`, manual click, drag, or scroll during a task rather than ordinary mouse movement. Initial listener readiness still requires one user input event before the first Execute task, and while an approval panel is open single `Esc` still chooses **Deny** (two `Esc` presses within 0.6 s trigger takeover).
- `Scripts/package.sh` and `Scripts/try.sh` prefer a valid `SkySteer Local Development`, `Apple Development`, or `Developer ID Application` certificate when available so macOS preserves permissions across rebuilds.
