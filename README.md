# SkySteer

Speak or type a task and watch SkySteer work through it on your Mac, one action at a time.

SkySteer lives in the menu bar. Try **“Click File in the menu bar.”** In Rehearsal, a ghost cursor shows you where the click would land. The menu stays closed.

![Illustration of an Export PDF button replaced by a warning. SkySteer rejects the changed click target.](docs/assets/target-check.gif)

*Illustration of the target check. [Try it](#your-first-60-seconds-after-building) · [Build with an agent](#install-with-your-ai-agent) · [What leaves your Mac](#what-leaves-your-mac) · [Test results](#desktop-cua-arena)*

## Your first 60 seconds after building

Use a Mac running macOS 14 or later with Swift 5.9 or newer. If you need the Command Line Tools, run `xcode-select --install` first. SkySteer is currently built from source; no notarized downloads or release binaries are published yet. For a task, you'll need your own OpenAI API key with billing and access to an image-capable model. The default is `gpt-6.1-terra`.

From the root of the current SkySteer trial checkout, run this in Terminal.

```sh
Scripts/try.sh
```

This builds, signs locally, verifies and opens `dist/try/SkySteer.app`. If SkySteer is running, choose **Quit SkySteer** yourself and retry. Look for the cursor icon in the menu bar. There is no Dock icon.

1. The **Connect OpenAI** window opens by itself. Allow **Screen Recording** first, because macOS may reopen SkySteer and clear a pasted key. No other permission is needed yet.
2. Paste your key into **API key** yourself. Choose **Check Model** and look for **Can see and point**. The check uses synthetic images, never your screen, and may incur API charges. If it fails, the reason appears there and you can correct the key and check again.
3. Hide private windows and notifications, then choose **Start Rehearsal**. Rehearsal sends screenshots of your main display to OpenAI during tasks. It sends no mouse or keyboard input to macOS. The window closes once the rehearsal runs.
4. Bring a blank TextEdit document to the front on your main display. Check for **REHEARSAL**, choose **Type a Task** in the panel or from the cursor icon, enter `Click File in the menu bar.` and press **Send**. Look for the preview near File. The panel shows **Preview** and the task ends there. Each rehearsal task previews one step, because the screen never changes to show a second one.
5. Choose **Settings… → End Session** to stop capture. **Stop** interrupts a task but leaves the session open.

For the next task, choose **Type a Task** again, or open SkySteer from Finder or Spotlight. When you are connected, no task is running and Talk is off, that goes straight to the task field. **Settings…** stays in the cursor menu. **Esc** closes the field and keeps your draft.

### Install with your AI agent

Paste this into a coding agent with access to the checked-out project. Keep your key out of chat.

```text
In this SkySteer trial checkout, check macOS and Swift first. Read
Scripts/try.sh and Scripts/package.sh. Stop if this is an old checkout,
SkySteer is running, or the output would replace an existing app.
Build only with Scripts/package.sh --skip-cli --out "$PWD/dist/try"
using ad-hoc signing and no OpenAI key in the build environment.
Report the verified app path and explain how I can open it and try
Rehearsal. Do not launch anything, request or read keys, grant
permissions, change security settings, or enable Execute.
```

### When you want real input

In the floating panel choose **Execute… → Turn On Execute**. Grant **Accessibility** and **Input Monitoring** to SkySteer. It asks for one at a time, so choose **Execute…** again after each. Move the mouse once (or press a key) before the first Execute task so the monitor confirms it can see you. Start in a disposable document. To try voice, choose **Talk** and grant **Microphone**. Talk sends microphone audio to OpenAI for realtime transcription. Use **Stop Talking** when finished.

To interrupt, use **Stop**. During an Execute task, a single **Esc**, manual click, drag, or scroll pauses the task; ordinary mouse movement does not. While an approval panel is open, a single **Esc** chooses **Deny**, and pressing **Esc** twice within 0.6 s takes over. **Resume** resubmits the last task and can repeat steps. Choose **Back to Rehearsal** to return to previews.

### See what a task did

Choose **Task History…** from the cursor icon. Each recent task shows its date, mode, length, the time to the first real input and how it ended. Open a row for its timeline. To report a slow or failed task, choose **Export This Task…** and attach the file yourself. It holds that one task only.

### If a permission looks stuck

Open **System Settings → Privacy & Security**. Check the entry for the SkySteer copy you built. If macOS requests a restart, quit and reopen SkySteer, then check the permission again.

`Scripts/try.sh` and `Scripts/package.sh` automatically sign with a valid **SkySteer Local Development**, **Apple Development**, or **Developer ID Application** certificate in your keychain when available so macOS keeps permissions across rebuilds (override with `CODESIGN_IDENTITY=...`, or pass `CODESIGN_IDENTITY=-` for ad-hoc signing). If you have no Apple Development certificate, create a self-signed Code Signing certificate named `SkySteer Local Development` in **Keychain Access → Certificate Assistant → Create a Certificate…** (Identity Type: Self Signed Root, Certificate Type: Code Signing). When switching from ad-hoc signing to a certificate for the first time, remove the old SkySteer entry in Privacy & Security and grant permissions once more; rebuilds after that keep them.

| Permission | Symptom | What to do |
| --- | --- | --- |
| Screen Recording (Screen & System Audio Recording on some Macs) | Rehearsal cannot start | Allow SkySteer to capture the display, then retry Start Rehearsal. If it is already on, quit and reopen SkySteer. |
| Accessibility | Execute stays off | Enable SkySteer in Accessibility, then retry Execute. |
| Input Monitoring | Execute cannot detect takeover | Enable SkySteer here too. After reopening, move the mouse before the first task. |
| Microphone | Talk cannot start | Allow SkySteer, check the selected sound input, or use Type a Task. |

If **Check Model** fails, check billing, model access and the key in the app. The trial script deliberately ignores any shell key. If macOS blocks a copied app, build from a checkout you trust on your own Mac. Keep Gatekeeper enabled.

## Why SkySteer

Suppose you say “Export this report as a PDF.” The model sees **Export PDF**, but a warning puts **Replace** under the same coordinates before the reply arrives. SkySteer compares the window at those coordinates and the pixels around the proposed click with what the model saw. If the window changes or enough pixels differ, it drops the click and the rest of that response. The next turn can look again.

SkySteer reads complete action lines as they arrive from the OpenAI Responses API inside `LiveBrain`. Turns of one task share a WebSocket and send only what is new. If it is unavailable, SkySteer uses HTTPS. It can start checking one action while the model is still writing the next. Voice input uses OpenAI Realtime transcription. The app is a single native Swift macOS menu-bar app with no CLI or offline demo product, built with Apple frameworks and no third-party Swift packages.

## What leaves your Mac

- **Setup** uses your key to authenticate with `api.openai.com`. The model check and connection warm-up use synthetic images. Requests can cost money before the first task. The app keeps a pasted key in memory. Choosing **Forget Key**, or changing the key or model, ends the session at once. Quitting clears the in-memory copy.
- **Rehearsal and Execute** capture the main display continuously on your Mac during a session. A session keeps one connection to OpenAI open, and nothing is sent on it between tasks. Each planning turn sends OpenAI one screenshot, task text and recent context, including earlier commands and results. Visible notifications and windows behind the active app can appear in that image. Hide sensitive content before starting.
- **Talk** sends microphone audio to OpenAI for realtime transcription. Listening can continue across instructions. Use **Stop Talking** or end the session. Typed tasks need no microphone.
- **Diagnostics** stay in `~/Library/Logs/SkySteer/` and are never uploaded. They hold timings, action names, counts and fixed reason codes, not your words, typed text, screenshots or keys. OpenAI's data policies apply to requests.

## Safety and limits

Rehearsal previews one step per task and sends no input. Execute can change files and send messages. Watch the target, use a test account and stop if the wrong window comes forward. An interruption cannot undo an action already sent to macOS.

SkySteer blocks recognized password fields, listed apps such as Terminal and password managers, and restricted shortcuts. It can ask you to **Allow Once** or **Deny** when it recognizes a risky action, such as clicking a button labeled Delete. A missing label, an embedded terminal or text that tricks the model can defeat these precautions. The screen or keyboard focus can change between a check and the input. Review every approval request before allowing it.

## Desktop CUA Arena

If you have access to [CUA Arena](https://github.com/withalignai/cua-arena), download or clone it and run this command from the Arena repository root.

```sh
open index.html
```

Start with **Speed Grid**. Copy the **Standard Prompt** into **Type a Task**. Rehearsal can preview a target. A scored run needs Execute because the page counts actual clicks. In first-hit mode, the first blue hit starts the clock. Choose **Save to Leaderboard** when finished.

The page runs locally and saves results in your browser. SkySteer still sends screenshots to OpenAI during the task. Keep other windows out of view.

### Speed Grid measurements

Each row below is a single run (`n = 1`) on an 8 × 8 grid (seed `3141`), and every run finished 10/10 targets with 0 misses. The three SkySteer runs used typed Execute on Chrome `1504 × 729` (Arena `160c9cd`); `eea4470` used `low` from source defaults, while `688794c` and `cee6f2e` are local experiment builds (`effort=none` is not the default, and none are release builds). The earlier Skydive reference ran on `1504 × 728` with an older Arena build and an unknown speed tier and reasoning effort, so the conditions do not match.

| Build | Settings | p50 | p90 |
| --- | --- | ---: | ---: |
| `eea4470` | `gpt-6.1-terra`, `fast`, `low` (source default) | 1229 ms | 1367 ms |
| `688794c` (experiment) | `gpt-6.1-terra`, `fast`, `low` | 1222 ms | 1299 ms |
| `cee6f2e` (experiment) | `gpt-6.1-terra`, `fast`, `none` | 1003 ms | 1208 ms |
| Skydive (earlier reference) | `ChatGPT · Skydive`, tier and effort unknown | 704 ms | 786 ms |

See [docs/arena.md](docs/arena.md) for TTFT, Send-to-first-input, Popup Trap and Moving form runs, the earlier 9-trial prototype recalculation, and limits, or inspect [docs/arena.json](docs/arena.json).

## How a task runs

```mermaid
flowchart TD
    T["Type a Task"] --> C["Task and recent context"]
    V["Talk"] -->|audio| R["OpenAI realtime transcription"]
    R -->|text| C
    M["Main display"] -->|local frames| F["ScreenCaptureKit"]
    F -->|one screenshot per turn| P["OpenAI Responses API"]
    C --> P
    P -->|streamed text| L["Parse one action line"]
    L --> G["Check target and local policy"]
    F -->|latest pixels| G
    G -->|rejected| C
    G -->|Rehearsal| H["Ghost preview"]
    G -->|Execute| A["Request approval when required"]
    A -->|permitted| B["Check task is still active"]
    S["Stop or takeover"] -->|cancel| B
    B -->|active| E["macOS input"]
    E --> M
```

## Roadmap

- Test more changing layouts, including focus shifts between a click and typing.
- Measure spoken tasks and interruptions separately from typed tasks.
- Make setup easier to recover when macOS permissions change.

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md) for the code layout, offline tests, commit conventions, and safety checks. Report security issues following [SECURITY.md](SECURITY.md), review community standards in [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md), and see [CHANGELOG.md](CHANGELOG.md) for recent changes. Run `swift build` and `swift test` offline before sharing changes. When reporting a missed click, include a minimal example with fake data and the result you expected.

## License

[MIT](LICENSE)
