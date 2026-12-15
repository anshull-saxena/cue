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

Packaging replaces the bundle in that directory, checks its plist and verifies its signature. Report the full path to `dist/try/SkySteer.app`. Leave launch, key entry and macOS permissions to the person at the Mac. The [first rehearsal](README.md#your-first-60-seconds-after-building) uses a typed task and Screen Recording only. `Scripts/try.sh` launches the app and is for a person at the keyboard.

## When changing code

- `Sources/SkySteerApp` owns setup, the menu bar, mode changes, ghost previews and approvals.
- `Sources/LiveBrain` in the trial app owns the Responses request, its WebSocket and HTTPS fallback, action-line parser, screen checks and input gate. Inspect the assembled request and streamed output when changing model behavior.
- `Sources/Providers` handles model verification and realtime speech. `Sources/MacDesktop` handles macOS permissions, takeover and real input. `Sources/SkySteerCore` contains shared contracts, policy and session logic.
- `Tests` mirrors the packages. Use a focused test first, then the offline gates below. Package with `--skip-cli` for an app smoke check. Packaging does not test the UI.

```sh
unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI
swift build
swift test
Scripts/package.sh --skip-cli
```

Keep unit tests offline. Use fake screens, models and input sinks. Do not capture a real desktop, submit provider requests or inject events as part of the build or test suite.

Preserve explicit Execute consent, blocked apps, password checks, target checks, approvals and takeover. Stop, mode changes and new tasks must invalidate pending input, including late callbacks. Check that queued input cannot follow a canceled approval. Keep keys, screenshots, audio, transcripts and task content out of logs and fixtures.

Use English throughout. Write focused Conventional Commits such as `docs(docs): explain rehearsal permissions` or `chore(scripts): verify the app bundle`. Keep dependencies limited to Apple frameworks and the Swift standard library.
