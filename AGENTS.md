# Working on SkySteer

## When someone asks you to install

Work from the trial checkout they provided. Do not switch branches or overwrite an existing app. Confirm that the checkout contains the single Live CU app before packaging. Read `Scripts/try.sh` for the compatibility check. If the sources are missing or another SkySteer is running, stop and tell the user.

Run these from the repository root on macOS 14 or later with Swift 5.9 or newer.

```sh
sw_vers -productVersion
swift --version
unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI
CODESIGN_IDENTITY=- Scripts/package.sh --skip-cli --out "$PWD/dist/try"
```

Packaging replaces the bundle in that directory, checks its plist, and verifies its signature. Without `CODESIGN_IDENTITY=-`, `Scripts/package.sh` auto-detects a valid `SkySteer Local Development`, `Apple Development`, or `Developer ID Application` certificate when available and falls back to ad-hoc signing (`-`). Report the full path to `dist/try/SkySteer.app`. Leave launch, key entry, and macOS permissions to the person at the Mac. The [first rehearsal](README.md#first-rehearsal-in-textedit) uses a typed task and Screen Recording only. `Scripts/try.sh` launches the app and is for a person at the keyboard.

## When changing code

SkySteer keeps a single native macOS app built around `LiveBrain`, OpenAI Responses tasks, and OpenAI Realtime voice transcription. There is no CLI or offline demo product; `Scripts/package.sh` keeps `--skip-cli` compatibility.

- `Sources/SkySteerApp` owns setup, the menu bar, mode changes, ghost previews, approvals, and task history UI.
- `Sources/LiveBrain` owns the OpenAI Responses request, its WebSocket and HTTPS fallback, connection warm-up, action-line parser, screen and target checks, and input gate. Inspect the assembled request and streamed output when changing model behavior.
- `Sources/Providers` handles OpenAI model verification, the limit on how often a warm-up may be sent, and OpenAI Realtime speech transcription.
- `Sources/MacDesktop` handles macOS permissions, listen-only takeover monitoring, and real input.
- `Sources/SkySteerCore` contains shared contracts and safety policy.
- `Tests` mirrors the packages. Use a focused test first, then run the offline gates below. Package with `--skip-cli` for an app smoke check. Packaging does not test the UI.

```sh
unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI
swift build
swift test
CODESIGN_IDENTITY=- Scripts/package.sh --skip-cli
```

Keep unit tests offline. Use fake screens, models, and input sinks. Do not capture a real desktop, submit provider requests, or inject events as part of the build or test suite.

Preserve explicit Execute consent, blocked apps, password checks, target checks, approvals, and takeover. Before the first Execute task, Input Monitoring must observe one user mouse or keyboard event. During a running task, a single non-autorepeat `Esc`, manual click, drag, or scroll pauses execution (ordinary mouse movement does not). While an approval panel is open, single `Esc` chooses **Deny** and two `Esc` presses within 0.6 s trigger takeover. Stop, mode changes, and new tasks must invalidate pending input, including late callbacks. Check that queued input cannot follow a canceled approval. Keep keys, screenshots, audio, transcripts, user paths, and task content out of logs and fixtures.

Use English throughout. Follow [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md), and write focused Conventional Commits such as `docs(docs): explain rehearsal permissions` or `chore(scripts): verify the app bundle`. Keep dependencies limited to Apple frameworks and the Swift standard library. Everything in the repository is licensed under [MIT](LICENSE).
