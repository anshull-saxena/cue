# Security Policy

SkySteer captures your main display and, when explicitly switched to Execute mode, sends real mouse and keyboard input on macOS. Treat it with the same care as any privileged automation tool.

## Reporting a Vulnerability

**Do not publish vulnerability details in a public issue.**

- If GitHub Private Vulnerability Reporting is enabled on this repository, open a private security advisory under the **Security** tab.
- Otherwise, use a private contact listed on the organization or maintainer profile.
- If no private contact is listed, open a public issue asking only for a private contact channel and do not include exploit details, logs, or reproduction steps.

Once you have a private channel, share reproduction steps, the commit SHA, your macOS version, and the expected impact. Never send API keys, private screenshots, or real user logs.

## Release Status

SkySteer is pre-release and built from source on `main`. No release binaries or notarized downloads are published yet.

## Threat Model and Known Limits

SkySteer uses defense-in-depth guardrails to reduce accidental or adversarial actions. It is not a hardened OS sandbox.

### macOS Permissions

- **Screen Recording**: captures the main display during an active session (Rehearsal and Execute), including notifications and background windows. Screenshots are sent to `api.openai.com` while a task runs, even when a blocked app is visible on screen.
- **Accessibility**: used only in Execute mode to inspect UI targets (such as password fields and control labels) and synthesize input. Keep it off if you only use Rehearsal, and revoke it anytime in **System Settings → Privacy & Security → Accessibility**.
- **Input Monitoring**: used only in Execute mode for human takeover. Before the first Execute task, the listener must observe one user mouse or keyboard event to confirm it is active. During a task, ordinary mouse movement does not pause execution; a single non-autorepeat `Esc`, manual click, drag, or scroll pauses it. While an approval panel is open, single `Esc` chooses **Deny** and a second `Esc` within 0.6 s triggers takeover. Keystroke text is never logged.
- **Microphone**: optional; used only while **Talk** is active, streaming audio to `api.openai.com` for realtime transcription.

### Prompt Injection and Untrusted Screen Content

- Vision models cannot reliably separate user instructions from text shown inside web pages, emails, documents, or chat messages.
- Hardcoded checks block listed apps (terminals, script editors, Keychain, password managers, system authentication dialogs), recognized password fields, and restricted key chords, and ask for local **Allow Once** / **Deny** approval on recognized high-risk actions (such as delete, send, buy, pay, drag, or System Settings clicks).
- **Known limits**: embedded terminals inside editors are not detected by bundle ID; missing or non-English labels can miss keyword checks; a short time-of-check-to-time-of-use (TOCTOU) gap exists between final pre-click verification and macOS delivering the synthetic `CGEvent`.

### Credentials and Data Boundaries

- A pasted OpenAI API key stays in memory for the current launch only. If no key is pasted, SkySteer falls back to `OPENAI_API_KEY` from its launch environment (`Scripts/try.sh` explicitly unsets it). Changing the key or model ends the session. Changing the model keeps the key. **Forget Key** empties the pasted key field and ends the session, but a key from the launch environment stays available until you quit. SkySteer does not save keys to disk and does not claim to erase them securely from memory.
- SkySteer has no remote telemetry. Local diagnostics stay in `~/Library/Logs/SkySteer/` and record timings, action names, counts, and fixed reason codes only — never API keys, screenshots, audio, transcripts, or task content.
- Requests sent to `api.openai.com` (synthetic model checks, connection warm-up, task turns, and Talk) are governed by OpenAI's data policies.
