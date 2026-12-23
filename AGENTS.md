# Working on Cue

## When someone asks you to install

Work from the checkout they provided. Do not switch branches or overwrite an existing app. Confirm that the checkout contains the current menu-bar app before packaging. Read `Scripts/try.sh` for the compatibility check. If the sources are missing or another Cue is running, stop and tell the user.

Run these from the repository root on macOS 14 or later with Swift 5.10 or newer (built and tested with 6.3 and 6.4).

```sh
sw_vers -productVersion
swift --version
unset OPENAI_API_KEY CUE_LIVE_OPENAI
CODESIGN_IDENTITY=- Scripts/package.sh --skip-cli --out "$PWD/dist/try"
```

Packaging replaces the bundle in that directory, checks its plist, and verifies its signature. Without `CODESIGN_IDENTITY=-`, `Scripts/package.sh` auto-detects a valid `Cue Local Development`, `Apple Development`, or `Developer ID Application` certificate when available and falls back to ad-hoc signing (`-`). Report the full path to `dist/try/Cue.app`. Leave launch, key entry, and macOS permissions to the person at the Mac. The [first task](docs/setup.md#first-task) controls the Mac for real. `Scripts/try.sh` launches the app and is for a person at the keyboard.

## When changing code

Cue keeps a single native macOS app built around `LiveBrain`, OpenAI Responses, Claude Messages and local Chat Completions tasks, and OpenAI Realtime voice transcription. There is no CLI or offline demo product; `Scripts/package.sh` keeps `--skip-cli` compatibility.

- `Sources/CueApp` owns setup, the menu bar, the start and end of Execute, the capsule, and task history UI.
- `Sources/LiveBrain` owns OpenAI Responses requests (WebSocket with HTTPS fallback), Claude Messages requests (message threads), local OpenAI-compatible Chat Completions requests and vision check, connection warm-up, action-line parser, action ledger, screen and target checks, and input gate. Inspect the assembled request and streamed output when changing model behavior.
- `Sources/Providers` handles provider configuration and coordinate conversion, local Chat Completions SSE parsing, OpenAI model verification, the limit on how often a warm-up may be sent, and OpenAI Realtime speech transcription.
- `Sources/Providers/ChatGPT` signs in with ChatGPT and keeps the tokens, and `Sources/Providers/Whisper` runs the speech helper of `Helper/`; see [ARCHITECTURE.md](ARCHITECTURE.md).
- `Sources/MacDesktop` handles macOS permissions, monitoring of takeover and the talk key (an event tap that passes every event on unchanged, so it needs Accessibility, not Input Monitoring), and real input.
- `Sources/CueCore` contains shared contracts and safety policy.
- `Tests` mirrors the packages. Use a focused test first, then run the offline gates below. Package with `--skip-cli` for an app smoke check. Packaging does not test the UI.

```sh
unset OPENAI_API_KEY CUE_LIVE_OPENAI
swift build
swift test
CODESIGN_IDENTITY=- Scripts/package.sh --skip-cli
```

Keep unit tests offline. Use fake screens, models, and input sinks. Do not capture a real desktop, submit provider requests, or inject events as part of the build or test suite.

Preserve explicit Execute consent, blocked apps, password checks, target and focus checks, and takeover. There is no rehearsal and no approval step: a command runs even when Accessibility cannot read its target or the focused field. What is known still refuses it, such as a recognized password field, secure input or a blocked app. In an app without Accessibility a password field is therefore not recognized unless secure input is on. Before the first task, the takeover listener must observe one user mouse or keyboard event. During a task, only `Esc` pauses it (clicks, drags, scrolls, other key presses and mouse movement do not). Stop, takeover, typed words, and the end of a session must invalidate pending input, including late callbacks, and release a held mouse button. With Local Whisper the work goes on while the user speaks: words join the running task and cancel nothing, `Esc` still stops everything and voids the rest of the sentence, and the model is told that the user is still speaking, so that what cannot be undone waits for the end. With OpenAI transcription speech holds input, and nothing is sent before a sentence is complete. A step made ready with `if_said` runs only on exactly its words, with every check of an ordinary command. Never show the user a transcript of their words. Holding the talk key is not a takeover, and speech without words must not pause a task. Continue must never repeat input. The model decides what words mean, so add no stop-word, risk-word or language lists. Keep keys and audio out of every file, and keep user paths out of traces, test fixtures, and recording `meta.json`. Task content — screenshots, transcripts, replies, commands, answers, and notes — may only be written to the opt-in, off-by-default local session recording, except what the user asks Cue to log, which `save_note` writes to their notes file and nothing else does; traces and test fixtures must still never contain any of it.

Use English throughout, except test inputs that need another language. Follow [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md), and write focused Conventional Commits such as `docs(docs): explain Execute permissions` or `chore(scripts): verify the app bundle`. Keep dependencies limited to Apple frameworks and the Swift standard library. Everything in the repository is licensed under [MIT](LICENSE).
