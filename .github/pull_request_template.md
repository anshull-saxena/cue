## Summary

<!-- Explain why this change is needed and summarize what changed. -->

## Type of Change

- [ ] `feat` — new feature or capability
- [ ] `fix` — bug fix
- [ ] `perf` — performance improvement
- [ ] `refactor` — internal restructuring
- [ ] `test` — tests only
- [ ] `docs` — documentation only
- [ ] `build` / `ci` / `chore` — tooling or maintenance

## Scope

- [ ] `live` (`LiveBrain`)
- [ ] `app` (`SkySteerApp` / `Support`)
- [ ] `mac` (`MacDesktop`)
- [ ] `providers` (`Providers`)
- [ ] `core` (`SkySteerCore`)
- [ ] `scripts` (`Scripts`)
- [ ] `docs`

## Testing

<!-- List the exact offline commands you ran. -->

- [ ] `unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI && swift build` passes
- [ ] `unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI && swift test` passes offline (no network, no real desktop capture, no OS input injection)
- [ ] `CODESIGN_IDENTITY=- Scripts/package.sh --skip-cli` succeeds (if app or packaging changed)
- [ ] Manual verification performed (if UI or macOS integration changed — describe macOS version and setup, or note not run)

## Safety and Privacy Checklist

- [ ] No API keys, tokens, user paths, raw logs, screenshots, audio, transcripts, or task content committed
- [ ] No weakening or bypass of blocked apps, blocked shortcuts, password-field checks, target/pixel checks, approval prompts, or takeover stop paths
- [ ] Stop, mode switches, and new tasks invalidate pending input (including late callbacks and canceled approvals)
- [ ] No remote telemetry or external Swift dependencies added
- [ ] All code, comments, UI strings, logs, and docs are in English
- [ ] `CHANGELOG.md` updated under `## [Unreleased]` (if user-visible)
