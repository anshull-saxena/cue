# Changelog

All notable changes to this project will be documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `LiveBrain` captures the main display with ScreenCaptureKit, sends task requests and connection warm-ups to OpenAI, checks targets on screen before acting, and keeps a local task history.
- `MacDesktop` handles macOS permissions, takeover monitoring, and real mouse and keyboard input through `CGEvent`.
- `Providers` handles OpenAI model verification, warm-up throttling, and OpenAI Realtime voice transcription.
- Native macOS menu-bar app (`SkySteerApp`) with Connect OpenAI setup, Rehearsal ghost-cursor previews, explicit two-step Execute activation, approval panel, floating status capsule, and Task History viewer.
- Local packaging and trial scripts (`Scripts/package.sh`, `Scripts/try.sh`) with automatic local/Apple certificate detection, ad-hoc fallback, and `--skip-cli` compatibility.
- Open-source documentation and GitHub templates (`CONTRIBUTING.md`, `SECURITY.md`, `CODE_OF_CONDUCT.md`, `CHANGELOG.md`, and `.github/` issue and pull request templates).
- **Execute speed** under **Model** in setup. **Standard** stays the default. **Quick** sends `reasoning.effort` as `none` in Execute tasks only, and may make more mistakes on complex tasks.

### Changed

- Setup numbers its three steps and marks each one when done. The floating panel highlights the main action for its current state.
- Execute takeover now pauses on a single non-autorepeat `Esc`, manual click, drag, or scroll during a task rather than ordinary mouse movement. Initial listener readiness still requires one user input event before the first Execute task, and while an approval panel is open single `Esc` still chooses **Deny** (two `Esc` presses within 0.6 s trigger takeover).
- `Scripts/package.sh` and `Scripts/try.sh` prefer a valid `SkySteer Local Development`, `Apple Development`, or `Developer ID Application` certificate when available so macOS preserves permissions across rebuilds.
