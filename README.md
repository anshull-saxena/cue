# SkySteer

**Tell your Mac what to do, by voice or text.** SkySteer lives in the menu bar. Preview the next click with a ghost cursor, or let SkySteer click and type while you watch.

[Quickstart](#quickstart) · [Voice and controls](#execute-voice-and-takeover) · [Privacy](#what-leaves-your-mac) · [Setup help](docs/setup.md) · [Architecture](docs/architecture.md)

![Illustration of SkySteer dropping a click when a warning replaces Export PDF with Replace.](docs/assets/target-check.gif)

*Target check illustrated.* You ask SkySteer to export a PDF. A warning appears, putting **Replace** where **Export PDF** used to be. SkySteer checks the window and nearby pixels before clicking. If it detects a changed target, it skips the click and looks again.

## Quickstart

Build from source on **macOS 14+** with **Swift 5.9+**. Install the Command Line Tools with `xcode-select --install` if needed. There’s no notarized download yet.

You’ll need your own OpenAI API key with billing and access to a vision model. The default is `gpt-6.1-terra`. Model checks and warm-up requests use synthetic images and can incur charges before your first task.

```sh
git clone https://github.com/withalignai/skysteer.git
cd skysteer
Scripts/try.sh
```

The script builds, signs, verifies, and opens `dist/try/SkySteer.app`. Look for the cursor icon in the menu bar. If SkySteer is already running, quit it before running the script.

### First rehearsal in TextEdit

**Rehearsal** previews one step without clicking or typing. Tasks still send screenshots of your main display to OpenAI. Hide private windows and notifications first.

1. In **Connect OpenAI**, allow **Screen Recording** before pasting your key. macOS may restart the app.
2. Paste your key, choose **Check Model**, and wait for **Can see and point**. Choose **Start Rehearsal**.
3. Bring a blank TextEdit document to the front on your main display. In the floating panel, check for **REHEARSAL** and choose **Type a Task**.
4. Enter `Click File in the menu bar.` and press **Send**.

**Look for the ghost cursor near File.** The panel shows **Preview** and the menu stays closed.

Choose **Settings… → End Session** to stop screen capture. **Stop** interrupts a task but leaves the session open.

<details>
<summary>Build with an AI coding agent (build only, no launch or key access)</summary>

Paste this into a coding agent with access to the checked-out repository. Keep your API key out of chat.

```text
In this SkySteer checkout, check macOS and Swift first. Read
Scripts/try.sh and Scripts/package.sh. Stop if this is an old checkout,
SkySteer is running, or the output would replace an existing app.
Build only with Scripts/package.sh --skip-cli --out "$PWD/dist/try"
using ad-hoc signing and no OpenAI key in the build environment.
Report the verified app path and explain how I can open it and try
Rehearsal. Do not launch anything, request or read keys, grant
permissions, change security settings, or enable Execute.
```

</details>

## Execute, voice, and takeover

**To speak a task**, choose **Talk** and allow microphone access. SkySteer sends audio to OpenAI for transcription. It can keep listening across tasks until you choose **Stop Talking** or end the session.

**To let SkySteer click and type**, start with a disposable document. Choose **Execute… → Turn On Execute**. Grant Accessibility and Input Monitoring one at a time, reopening **Execute…** after each. Move the mouse or press a key once so SkySteer can detect manual input.

| To do this | Use this control |
| --- | --- |
| Pause an Execute task | Press **Esc**, click, drag, or scroll. Moving the mouse alone won’t pause it. |
| Respond to an approval prompt | Press **Esc** once to deny, or twice within 0.6 seconds to take over. |
| Retry a paused task | **Resume** resubmits the instruction and may repeat earlier steps. |
| Return to previews | Choose **Back to Rehearsal**. |

## What leaves your Mac

- **Screen and text.** During a session, SkySteer continuously captures the main display locally. In both modes, each planning turn sends OpenAI one screenshot, your instruction, and recent context, including earlier commands and results.
- **Audio.** Only **Talk** uses the microphone. Typed tasks need no microphone permission.
- **API key.** SkySteer uses your key to authenticate with `api.openai.com`. A pasted key stays in memory until you forget it or quit. Changing the key or model ends the session. [How launch keys work](docs/setup.md#check-model-and-gatekeeper)
- **Diagnostics.** [Task logs](docs/setup.md#task-history-and-diagnostics) stay on your Mac. They contain timings and action metadata, excluding screenshots, audio, task text, and keys.

## Safety and limits

Execute can edit files and send messages. Pausing cannot undo an action already sent to macOS. Stay nearby and review each approval request.

SkySteer blocks recognized password fields, certain apps, and restricted shortcuts. It may ask for approval before risky actions such as clicking **Delete**. Missing labels, misleading instructions on screen, or a focus change after a check can still lead to mistakes. [Read the security policy](SECURITY.md).

## Learn more

- [Setup and troubleshooting](docs/setup.md) covers permissions, signing, keyboard shortcuts, and task history.
- [Architecture](docs/architecture.md) follows a task through the native Swift app, from screen capture to input.
- [Contributing](CONTRIBUTING.md) covers offline tests and how to report a problem. See also [agent instructions](AGENTS.md) and the [code of conduct](CODE_OF_CONDUCT.md).

<details>
<summary>Roadmap</summary>

- Test more changing layouts, including focus shifts between a click and typing.
- Measure spoken tasks and interruptions separately from typed tasks.
- Make setup easier to recover when macOS permissions change.

</details>

[Changelog](CHANGELOG.md) · [MIT license](LICENSE)
