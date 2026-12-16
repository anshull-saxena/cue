# SkySteer

**Tell your Mac what to do, by voice or text.** SkySteer is a native Swift menu-bar app that clicks, types and drags on your Mac while you watch, and lets go the moment you take over.

Built by the VoiceCursor team as an independent open-source project, not affiliated with OpenAI.

[Quickstart](#quickstart) · [Voice and controls](#voice-and-control) · [Cost and privacy](#cost-and-privacy) · [Setup help](docs/setup.md) · [Architecture](docs/architecture.md)

## Quickstart

Build from source on **macOS 14+** with **Swift 5.9+**. Install Xcode Command Line Tools with `xcode-select --install` if needed. There is no prebuilt download or notarized installer yet.

You need your own OpenAI API key with billing and access to an image-capable model. The default is `gpt-6.1-terra`, and you can change it under **Model** in **Connect OpenAI**. Model checks and warm-up requests send synthetic images and can incur charges before your first task.

```sh
git clone https://github.com/withalignai/skysteer.git
cd skysteer
CODESIGN_IDENTITY=- Scripts/try.sh
```

`CODESIGN_IDENTITY=-` uses ad-hoc signing so the build does not pick up an existing signing certificate from your keychain. The script builds, signs, verifies, and opens `dist/try/SkySteer.app` with `OPENAI_API_KEY` cleared from the launch environment. Look for the cursor icon in the menu bar. If SkySteer is already running, choose **Quit SkySteer** first. To keep permissions across rebuilds with a personal local certificate, see [Setup and troubleshooting](docs/setup.md#keeping-permissions-across-rebuilds).

### First task in TextEdit

**Execute controls your Mac for real and does not ask before each step.** A step can send, delete or buy something. Start with a blank document, and hide private windows and notifications: each planning turn sends a screenshot of your main display to OpenAI.

1. In **Connect OpenAI**, choose **Allow…** for **Screen Recording**, **Accessibility** and **Input Monitoring**, before pasting your key. macOS may ask to quit and reopen SkySteer, which clears a pasted key.
2. Paste your key, choose **Check Model**, and wait for **Can see and point**.
3. Read what Execute does and choose **Start Execute**. The floating capsule shows **EXECUTE**. Move the mouse or press a key once, so SkySteer knows it can notice you.
4. Bring a blank TextEdit document to the front on your main display and choose **Type a Task**.
5. Enter `Type hello in the document.` and press **Send**.

Choose **End Session** to turn Execute off and stop screen capture, or **Quit SkySteer** to exit. SkySteer never starts Execute by itself: after a changed key, model, speed or permission, or an ended session, you choose **Start Execute** again.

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
Report the verified app path and explain how I can open it. Do not
launch anything, request or read keys, grant permissions, change
security settings, or start Execute.
```

</details>

## Voice and control

**To speak a task**, hold **Right Command**, speak, and let go. The first time, allow microphone access. Letting go ends the sentence. A tap does nothing, and Right Command still works in shortcuts, which drop what you were saying. For **hands-free**, press Right Command twice, or choose **Talk** in the menu bar or the microphone button in the capsule: the microphone then stays open and a short pause ends a sentence. Speech is streamed to OpenAI Realtime transcription, which detects the language, so you can speak or type in English, Chinese, Spanish or a mix. The interface is in English. A running task stops its input as soon as you start speaking. SkySteer plans and acts only once your sentence is complete. When no words were heard, the task goes on by itself from a new picture.

The task, the microphone and the session end separately:

| To do this | Use this |
| --- | --- |
| Take over | Press **Esc**, or type, click, drag or scroll in any app. Input stops at once and the task pauses with what it has done. Moving the mouse alone does not pause it. **Esc** also drops a sentence you are still saying; clicking around while you dictate does not. Scrolling while you hold the talk key does not pause it either. |
| Go on after taking over | **Continue**. SkySteer looks at the screen as it is now and does not repeat what it already sent. |
| Add to or correct a task | **Add to Task** pauses it while you type. Or hold **Right Command** and say it. |
| Stop a task by button | **Stop**. The task is over, the microphone and session stay. |
| Stop a task by voice or text | Say or type it in your own words. Input pauses as soon as you start speaking. Ending the task takes a reply from the model, which tells stopping the work from pressing a Cancel button. Use **Esc** or **Stop** when it must not depend on that. |
| Turn hands-free off | Right Command twice, the microphone button or **Stop Talking**. It is never turned on again by itself. |
| Turn Execute off | **End Session**. |
| Try faster replies | In **Settings…**, open **Model** and set [**Execute speed**](docs/setup.md#execute-speed) to **Quick**. It skips reasoning and may make more mistakes. |

Ask about what is on the screen, such as "Summarize this page", and the answer appears in the capsule, where you can scroll, select and copy it. SkySteer scrolls through a long page to read it. The answer stays until the next task begins, you close it, or the session ends.

**Done** means that a picture taken after the last step, or the text field itself, showed the result. Otherwise the capsule says **No Action Taken**, **Sent · Not Verified**, **Question for You** or why the task failed. The final look only looks: it never sends input.

## Cost and privacy

- **Direct to OpenAI.** SkySteer has no backend, account, or remote telemetry. Requests go directly to `api.openai.com` with HTTP redirects refused.
- **Screen and text.** While a session is open, SkySteer captures your main display locally so it can check targets before acting. Each planning turn sends OpenAI one high-detail screenshot of your main display, your instruction, what was done so far, recent replies and the notes the model took while reading, and the identifier of the app in front, with `store` set to false. The model can also ask for one part of that screen in full resolution and for the names of running apps.
- **Model checks and warm-ups.** **Check Model** sends a synthetic test image rather than your screen. Passing the check, opening the task field, holding the talk key, or turning on hands-free may also send a throttled warm-up request with a synthetic image at most once every 20 seconds per model. These requests can incur OpenAI charges before your first task.
- **Audio.** The microphone is open only while you hold the talk key or hands-free is on. SkySteer then streams audio to OpenAI Realtime transcription, which OpenAI bills separately. Typed tasks need no microphone permission.
- **API key.** A pasted key stays in memory until you choose **Forget Key** or quit, and is never written to disk or Keychain. Changing the key, model or speed ends the session. [How launch keys work](docs/setup.md#check-model-and-gatekeeper)
- **Diagnostics.** [Task logs](docs/setup.md#task-history-and-diagnostics) stay on your Mac in `~/Library/Logs/SkySteer/` and are never uploaded. Always-on trace logs record timings, action names, counts, fixed reason codes, and the build revision without screenshots, audio, task text, answers, or keys. For testing and review, **Record Sessions for Review** in the menu bar (off at every launch, never uploaded) writes local session folders under `~/Library/Logs/SkySteer/recordings/` containing instructions, uploaded screenshots (about 170 KB per request, one per request), raw model replies, commands with arguments and results, notes, answers, and `ask_user` exchanges — never audio or keys. Delete them anytime by removing the folder via **Show Recordings in Finder**.

## Safety and limits

SkySteer can edit files, send messages and delete things, and does not ask first. Pausing cannot undo an action already sent to macOS. Stay nearby.

SkySteer blocks recognized password fields, certain apps such as terminals and password managers, and the log out and lock screen shortcuts. It refuses a click or text when it cannot read what is at the target or which field has the keyboard, so apps without Accessibility support may not work. Misleading instructions on screen, a misheard word, or a focus change after a check can still lead to mistakes. [Read the security policy](SECURITY.md).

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
