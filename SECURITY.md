# Security Policy

Open Voice Cursor captures your main display and, once you choose **Start Now**, sends real mouse and keyboard input on macOS. Treat it with the same care as any privileged automation tool.

## Reporting a Vulnerability

**Do not publish vulnerability details in a public issue.**

- If GitHub Private Vulnerability Reporting is enabled on this repository, open a private security advisory under the **Security** tab.
- Otherwise, use a private contact listed on the organization or maintainer profile.
- If no private contact is listed, open a public issue asking only for a private contact channel and do not include exploit details, logs, or reproduction steps.

Once you have a private channel, share reproduction steps, the commit SHA, your macOS version, and the expected impact. Never send API keys, private screenshots, or real user logs.

## Release Status

Open Voice Cursor is pre-release. Each [GitHub Release](https://github.com/voice-cursor/open-voice-cursor/releases) has a disk image signed with a Developer ID and notarized by Apple, with its SHA-256 in the release notes. You can also build from source on `main`.

## Threat Model and Known Limits

Open Voice Cursor uses defense-in-depth guardrails to reduce accidental or adversarial actions. It is not a hardened OS sandbox.

### macOS Permissions

- **Screen Recording**: captures the main display during an active session, including notifications and background windows. Screenshots are sent to your chosen model provider (`api.openai.com`, `api.anthropic.com` for **Claude**, or `http://127.0.0.1:<port>/v1/chat/completions` for **Local model**) while a task runs, even when a blocked app is visible on screen. With OpenAI and Claude, a request that starts its context over also sends up to three earlier screenshots of the same task again, never one taken while a blocked app was in front; **Local model** sends only the current screenshot.
- **Accessibility**: used to inspect UI targets (such as password fields), to compare typed text with the field it went to, and to synthesize input. Revoking it ends Execute; you can do so anytime in **System Settings → Privacy & Security → Accessibility**.
- **Takeover and the talk key** (also Accessibility, no Input Monitoring): an event tap hands every mouse and keyboard event on unchanged and only looks at its kind. Before the first task, the listener must observe one user mouse or keyboard event to confirm it is active. During a task, ordinary mouse movement does not pause execution; only `Esc` pauses it, wherever it is pressed. Clicks, drags, scrolls and other key presses do not. The same listener notices the talk key, Right Command unless you change it, which does not pause a task either. With hands-free off, input is on hold while it is held. Only the kind of input is logged, never keys or positions.
- **Microphone**: optional, and only with an OpenAI key, also when **Claude** does the task (voice is off for **Local model** and no transcription connection opens); open only while the talk key is held or hands-free is on, streaming audio to `api.openai.com` for realtime transcription, with the language codes of this Mac and the names of open apps as hints. The talk key sends sound only while it is held. While hands-free is on, all microphone audio is streamed continuously, not only detected speech, and OpenAI decides where sentences start and end. If microphone access is already granted, the connection opens when a session starts and is kept until it ends, but it carries no audio and no hints until the talk key is held. A session starts with hands-free off.

### Prompt Injection and Untrusted Screen Content

- Vision models cannot reliably separate user instructions from text shown inside web pages, emails, documents, or chat messages.
- Hardcoded checks block listed apps (script editors, Keychain, password managers, system authentication dialogs), recognized password fields, and the log out and lock screen shortcuts (`cmd+shift+q`, `cmd+opt+shift+q`, `ctrl+cmd+q`). Other key chords are sent as the model asks. Targets and fields that Accessibility cannot read are not refused: Open Voice Cursor clicks and types there without knowing what they are. In an app without Accessibility a password field cannot be recognized unless secure input is on, so Open Voice Cursor may click it or type into it.
- **Terminals are not blocked.** The model can open a terminal and run commands with your account's rights, also when text on the screen misled it into doing so.
- **There is no approval step.** Sending, deleting, buying, dragging and changing System Settings run directly once Execute is on. Nothing local recognizes risky actions.
- Stopping a task by voice or text depends on transcription and on the model's understanding. Input is held locally from the start of speech, but use `Esc` or **Stop** in the menu bar when it must not depend on either.
- **Known limits**: a short time-of-check-to-time-of-use (TOCTOU) gap exists between final pre-click verification and macOS delivering the synthetic `CGEvent`.

### Credentials and Data Boundaries

- With **ChatGPT Subscription**, Open Voice Cursor signs in through OpenAI's official flow in your browser (authorization code with PKCE, answered on `127.0.0.1`) and never sees your password. The tokens are one Keychain item, readable only while the Mac is unlocked and never synced. They go only to `auth.openai.com` and `api.openai.com` and are never logged. **Sign Out** deletes them and revokes them at OpenAI. This provider reads no API key and never falls back to one.
- With **Local Whisper**, speech is recognized on this Mac by `whisper-helper`, a process that is reached only over private pipes and ends with the app. No sound, language or app name is uploaded, and none is written to a file. The speech model is downloaded from `huggingface.co` when you press **Download**, and is used only if its SHA-256 is the one built into the app. On a ChatGPT plan speech is always recognized this way; with the other providers it is a choice.
- A pasted OpenAI or Anthropic API key that passes **Check Model** is saved in your login Keychain as a generic password of its own, readable only while the Mac is unlocked and never synced to other devices, and is filled in again at the next launch. A key that fails the check is not saved. If no key is pasted, Open Voice Cursor falls back to `OPENAI_API_KEY` or `ANTHROPIC_API_KEY` from its launch environment (`Scripts/try.sh` explicitly unsets both); that key is never saved. Changing the key, model or speed ends the session. Changing the model keeps the key. **Forget Key** empties the key field, removes the selected provider's saved key from the Keychain and ends the session, but a key from the launch environment stays available until you quit. Open Voice Cursor writes keys nowhere else and does not claim to erase them securely from memory.
- Open Voice Cursor has no remote telemetry. Local trace logs stay in `~/Library/Logs/SkySteer/` and record timings, action names, counts, fixed reason codes, which offered model ran the task, and the packaged build commit only — never API keys, screenshots, audio, transcripts, or task content.
- **Record Sessions for Review** in the menu bar is off by default. Once turned on it stays on, also after a restart, until you turn it off, and a small red dot marks the cloud icon on the capsule while a session is open. Recordings are never uploaded. While enabled, subsequent tasks write local review recordings under `~/Library/Logs/SkySteer/recordings/<session>/` (`0700` directories, `0600` files) containing typed or transcribed instructions, the exact JPEG screenshots uploaded per request (about 170 KB each, plus any full-resolution `inspect` crop; an earlier screenshot sent again is the file already saved for it), raw model replies, commands with arguments and outcomes, notes, answers, and `ask_user` questions and replies — never audio, API keys, request headers, or environment variables. Even when typing into a password field is refused, the attempted text remains in `command.args.text` and `model_reply`, and any password you speak or type yourself stays in the recorded instruction text — do not type or speak passwords while recording is on. Delete recordings at any time by removing session folders or all of `~/Library/Logs/SkySteer/recordings/` (via **Show Recordings in Finder**).
- Requests sent to `api.openai.com` (synthetic model checks, connection warm-up, task turns, and Talk) are governed by OpenAI's data policies, and those sent to `api.anthropic.com` (model checks, warm-up and task turns with **Claude**) by Anthropic's. Claude tasks use message threads, which keep a task's context on Anthropic's servers for a short time. When **Local model** is selected, Open Voice Cursor reads no OpenAI key, opens no OpenAI connection, refuses HTTP redirects, and sends screenshots and instructions directly to the server you chose on `http://127.0.0.1:<port>/v1/chat/completions`; because that server is external to Open Voice Cursor, Open Voice Cursor does not promise that data sent to it stays on your Mac.
