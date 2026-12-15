# SkySteer

**Tell your Mac what to do, by voice or text.** SkySteer is a native Swift menu-bar app. Preview the next click with a ghost cursor, or let it click and type while you watch.

Built by the VoiceCursor team as an independent open-source project, not affiliated with OpenAI.

[Quickstart](#quickstart) · [Voice and controls](#execute-voice-and-takeover) · [Cost and privacy](#cost-and-privacy) · [Setup help](docs/setup.md) · [Architecture](docs/architecture.md)

![Illustration of SkySteer previewing Click File in the menu bar over TextEdit with a ghost cursor while the File menu stays closed.](docs/assets/rehearsal-preview.gif)

*Rehearsal illustrated with offscreen app components.* Type `Click File in the menu bar.` and SkySteer previews the step with a ghost cursor over **File** without opening the menu.

## Quickstart

Build from source on **macOS 14+** with **Swift 5.9+**. Install Xcode Command Line Tools with `xcode-select --install` if needed. There is no prebuilt download or notarized installer yet.

You need your own OpenAI API key with billing and access to an image-capable model. The default is `gpt-6.1-terra`, and you can change it under **Model** in **Connect OpenAI**. Model checks and warm-up requests send synthetic images and can incur charges before your first task.

```sh
git clone https://github.com/withalignai/skysteer.git
cd skysteer
CODESIGN_IDENTITY=- Scripts/try.sh
```

`CODESIGN_IDENTITY=-` uses ad-hoc signing so the build does not pick up an existing signing certificate from your keychain. The script builds, signs, verifies, and opens `dist/try/SkySteer.app` with `OPENAI_API_KEY` cleared from the launch environment. Look for the cursor icon in the menu bar. If SkySteer is already running, choose **Quit SkySteer** first. To keep permissions across rebuilds with a personal local certificate, see [Setup and troubleshooting](docs/setup.md#keeping-permissions-across-rebuilds).

### First rehearsal in TextEdit

**Rehearsal** previews one step without clicking or typing and uses Screen Recording only. In both modes, each planning turn sends a screenshot of your main display to OpenAI, so hide private windows and notifications first.

1. In **Connect OpenAI**, choose **Allow…** next to **Screen Recording** before pasting your key. macOS may ask to quit and reopen SkySteer, which clears any pasted key.
2. Paste your key, choose **Check Model**, and wait for **Can see and point**. Choose **Start Rehearsal**.
3. Bring a blank TextEdit document to the front on your main display. In the floating capsule, check for **REHEARSAL** and choose **Type a Task**.
4. Enter `Click File in the menu bar.` and press **Send**.

**Look for the ghost cursor near File.** The capsule shows **Preview** and the menu stays closed.

Choose **Settings… → End Session** to stop screen capture, or **Quit SkySteer** to exit. **Stop** interrupts a task while keeping the session open.

<details>
<summary>Build with an AI coding agent (build only, no launch or key access)</summary>

Paste this into a coding agent with access to the checked-out repository. Keep your API key out of chat.

```text
In this SkySteer checkout, check macOS and Swift first. Read
Scripts/try.sh and Scripts/package.sh. Stop if this is an old checkout,
SkySteer is running, or the output would replace an existing app.
Build only with:
  unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI
  CODESIGN_IDENTITY=- Scripts/package.sh --skip-cli --out "$PWD/dist/try"
Report the verified app path and explain how I can open it and try
Rehearsal. Do not launch anything, request or read keys, grant
permissions, change security settings, or enable Execute.
```

</details>

## Execute, voice, and takeover

**To speak a task**, choose **Talk** in the menu bar or click the microphone button in the capsule, then allow microphone access. SkySteer streams audio to OpenAI Realtime transcription, which is currently English-only. It can keep listening across tasks until you choose **Stop Talking**, click the microphone button again, press **Stop**, or end the session. Typing works without microphone access.

**To let SkySteer click and type**, start with a disposable document. Choose **Execute… → Turn On Execute**. Grant **Accessibility** and **Input Monitoring** one at a time, reopening **Execute…** after each. Once the badge switches to **EXECUTE**, move the mouse or press a key once so SkySteer can detect manual input.

| To do this | Use this control |
| --- | --- |
| Pause an Execute task | Press **Esc**, click, drag, or scroll. Moving the mouse alone won’t pause it. |
| Respond to an approval prompt | Choose **Allow Once** (`⌘Return`) or **Deny** (`Esc`). Plain `Return` never approves, and unanswered prompts expire after 30 s. Press **Esc** twice within 0.6 s to take over. |
| Retry a paused task | **Resume** resubmits the instruction and may repeat earlier steps. |
| Return to previews | Choose **Back to Rehearsal**. |
| Try faster replies | In **Settings…**, open **Model** and set [**Execute speed**](docs/setup.md#execute-speed) to **Quick**. It skips reasoning and may make more mistakes. |

## Cost and privacy

- **Direct to OpenAI.** SkySteer has no backend, account, or remote telemetry. Requests go directly to `api.openai.com` with HTTP redirects refused.
- **Screen and text.** While a session is open, SkySteer captures your main display locally so it can check targets before acting. In both Rehearsal and Execute, each planning turn sends OpenAI one high-detail screenshot of your main display, your instruction, and recent context with `store` set to false. Even in Rehearsal, a task can take more than one planning turn if a check rejects a step.
- **Model checks and warm-ups.** **Check Model** sends a synthetic test image rather than your screen. Passing the check, opening the task field, or turning on **Talk** may also send a throttled warm-up request with a synthetic image at most once every 20 seconds per model. These requests can incur OpenAI charges before your first task.
- **Audio.** Only **Talk** uses the microphone and streams audio to OpenAI Realtime transcription, which OpenAI bills separately. Typed tasks need no microphone permission.
- **API key.** A pasted key stays in memory until you choose **Forget Key** or quit, and is never written to disk or Keychain. Changing the key or model ends the session. [How launch keys work](docs/setup.md#check-model-and-gatekeeper)
- **Diagnostics.** [Task logs](docs/setup.md#task-history-and-diagnostics) stay on your Mac in `~/Library/Logs/SkySteer/` and are never uploaded. They record timings, action names, counts, and fixed reason codes without screenshots, audio, task text, or keys.

## Safety and limits

Execute can edit files and send messages. Pausing cannot undo an action already sent to macOS. Stay nearby and review each approval request.

SkySteer blocks recognized password fields, certain apps such as terminals and password managers, and restricted shortcuts. When it detects a risky action such as clicking **Delete**, **Send**, **Buy**, **Pay**, dragging, or clicking System Settings, it may ask for **Allow Once** or **Deny** approval. Missing or non-English labels, misleading instructions on screen, or a focus change after a check can still lead to mistakes. [Read the security policy](SECURITY.md).

<details>
<summary>How pre-click target checks work (illustrated)</summary>

![Illustration of SkySteer dropping a click when a warning replaces Export PDF with Replace.](docs/assets/target-check.gif)

*Target check illustrated.* If a warning puts **Replace** where **Export PDF** used to be, SkySteer checks the window and nearby pixels before clicking, skips the click, and looks again.

</details>

## Learn more

- [Setup and troubleshooting](docs/setup.md) covers everyday controls, permissions, signing, and task history.
- [Architecture](docs/architecture.md) follows a task through the native Swift app, from screen capture to input.
- [Contributing](CONTRIBUTING.md) covers offline tests and how to report a problem. See also [agent instructions](AGENTS.md) and the [code of conduct](CODE_OF_CONDUCT.md).

<details>
<summary>Roadmap</summary>

- Test more changing layouts, including focus shifts between a click and typing.
- Measure spoken tasks and interruptions separately from typed tasks.
- Make setup easier to recover when macOS permissions change.

</details>

[Changelog](CHANGELOG.md) · [MIT license](LICENSE)
