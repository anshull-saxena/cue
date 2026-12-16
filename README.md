# SkySteer

**Tell your Mac what to do, by voice or text.** SkySteer is a native Swift menu-bar app that looks at your screen, then clicks, types and drags for you. It can also read a page longer than your screen and answer questions about it. Take over at any moment and it lets go.

Built by the VoiceCursor team as an independent open-source project, not affiliated with OpenAI.

![Side-by-side replay of four agents on the Speed Grid test, one lane each for Skydive, SkySteer, Freefall and OpenSky. Targets disappear at the times each agent hit them.](docs/assets/arena-race.gif)

<sub>Replay of measured hit times, December 15–16, 2026, seed 3141. Conditions were not identical. [Watch as MP4](docs/assets/arena-race.mp4) · [Test notes](docs/arena.md)</sub>

**It clicks about every 1.2 seconds.** In our Speed Grid test, SkySteer hit all ten targets in three runs out of three, with a median of 1,166 ms between hits. Freefall and OpenSky, two other open-source agents running the same model, did not finish any of their five valid runs. OpenAI's Skydive is faster, at 704 ms in the one run we have.

**To try it**, build from source with three commands on macOS 14 or later, with your own OpenAI API key. Start with the [Quickstart](#quickstart).

[Speed](#speed) · [Quickstart](#quickstart) · [Voice and controls](#voice-and-control) · [Cost and privacy](#cost-and-privacy) · [Safety](#safety-and-limits) · [Setup help](docs/setup.md) · [Architecture](docs/architecture.md)

## Speed

Speed Grid shows ten blue targets, one at a time, on an 8 × 8 grid. An agent has 30 seconds to click them all, counted from its first hit.

| Agent | Targets hit | Median time between hits | Send to first click |
| --- | --- | ---: | ---: |
| Skydive (OpenAI) | 10 of 10 in 1 run | 704 ms | Not measured |
| **SkySteer** | 10 of 10 in each of 3 runs | 1,166 ms | 1.4 s |
| [Freefall](https://github.com/walidboulanouar/freefall) | 5 of 10 in each of 3 runs | 5,798 ms | 8.4 s |
| [OpenSky](https://github.com/saadkamal/opensky) | 1 of 10 in each of 2 runs | None | 1.6 s, 3.0 s |

**Test conditions.** SkySteer `558c0f8`, Freefall `c1bfb38` and OpenSky 0.6.2 ran on December 16, 2026, all with `gpt-6.1-terra` and three attempts each. For three runs, the table shows the middle of the three results. We spoiled one OpenSky attempt with a setup mistake and left it out. The three agents reached the model through different connections and service settings. Skydive ran once, on December 15, on an older version of the test page in a window one pixel shorter, and we did not record its model or speed setting.

We wrote this test ourselves, the samples are small, and the SkySteer build is older than the current source. [Every run, every gap and the mistakes we made](docs/arena.md) are in the test notes.

In that three-agent test, SkySteer also passed the popup and moving-form tasks in the four attempts that our monitor did not cut short. It cut short two more.

The [Quick](docs/setup.md#execute-speed) setting skips the model's reasoning. On build `45728d1`, the middle of three Speed Grid runs was 912 ms with Quick and 1,245 ms with the default, Standard. Quick may make more mistakes on complex tasks.

To shorten the wait between clicks, SkySteer reads the model's reply as it streams and starts checking an action as soon as its line is complete, even while the next line is still arriving. Turns within a task share one WebSocket and send only what is new. [Architecture](docs/architecture.md#streaming-and-pre-click-verification) follows a task from screenshot to click.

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

Ask about what is on the screen, such as "Summarize this page", and the answer appears in the capsule, where you can scroll, select and copy it. SkySteer scrolls through a long page, takes notes as it reads, and answers from them. The answer stays until the next task begins, you close it, or the session ends.

**Done** means that a picture taken after the last step, or the text field itself, showed the result. Otherwise the capsule says **No Action Taken**, **Sent · Not Verified**, **Question for You** or why the task failed. The final look only looks: it never sends input.

## Cost and privacy

- **Direct to OpenAI.** SkySteer has no backend, account, or remote telemetry. Requests go straight to `api.openai.com`, HTTP redirects are refused, and you pay OpenAI for what you use.
- **Screen and text.** While a session is open, SkySteer captures your main display locally to check targets. Each planning turn sends OpenAI one high-detail screenshot of it, your instruction, what was done so far, recent replies, the model's notes, and the identifier of the app in front, with `store` set to false. The model can also ask for part of that screen in full resolution and for the names of running apps.
- **Model checks and warm-ups.** **Check Model** sends a synthetic image, not your screen. Passing it, opening the task field, holding the talk key, or turning on hands-free may also send a warm-up request with a synthetic image, at most once every 20 seconds per model. These can incur charges before your first task.
- **Audio.** The microphone is open only while you hold the talk key or hands-free is on. Audio then streams to OpenAI Realtime transcription, which is billed separately. Typed tasks need no microphone permission.
- **API key.** A pasted key stays in memory until you choose **Forget Key** or quit, and is never written to disk or Keychain. Changing the key, model or speed ends the session. [How launch keys work](docs/setup.md#check-model-and-gatekeeper)
- **Diagnostics.** [Task logs](docs/setup.md#task-history-and-diagnostics) stay in `~/Library/Logs/SkySteer/` and are never uploaded. They hold timings, action names, counts, fixed reason codes and the build revision, without screenshots, audio, task text, answers or keys.
- **Recordings.** **Record Sessions for Review** in the menu bar is off at every launch. When you turn it on, SkySteer saves instructions, the screenshots it sent to OpenAI, model replies, commands, notes and answers on your Mac. Recordings are never uploaded and never contain audio or keys. [What is saved and how to delete it](docs/setup.md#session-recordings-for-review)

## Safety and limits

SkySteer can edit files, send messages and delete things, and does not ask first. Pausing cannot undo an action already sent to macOS. Stay nearby.

It blocks recognized password fields, certain apps such as terminals and password managers, and the log out and lock screen shortcuts. It refuses a click or text when it cannot read the target or tell which field has the keyboard, so apps without Accessibility support may not work. Misleading instructions on screen, a misheard word, or a focus change after a check can still lead to mistakes. [Read the security policy](SECURITY.md).

<details>
<summary>How pre-click target checks work (illustrated)</summary>

![Illustration of SkySteer dropping a click when a warning replaces Export PDF with Replace.](docs/assets/target-check.gif)

*Target check illustrated.* If a warning puts **Replace** where **Export PDF** used to be, SkySteer checks the window and nearby pixels before clicking, skips the click, and looks again.

</details>

## Learn more

- [Setup and troubleshooting](docs/setup.md) covers everyday controls, permissions, signing, and task history.
- [Arena notes](docs/arena.md) list every speed measurement, its conditions and its limits.
- [Architecture](docs/architecture.md) follows a task through the native Swift app, from screen capture to input.
- [Contributing](CONTRIBUTING.md) covers offline tests and how to report a problem. See also [agent instructions](AGENTS.md) and the [code of conduct](CODE_OF_CONDUCT.md).

<details>
<summary>Roadmap</summary>

- Test more changing layouts, including focus shifts between a click and typing.
- Measure spoken tasks and interruptions separately from typed tasks.
- Make setup easier to recover when macOS permissions change.

</details>

[Changelog](CHANGELOG.md) · [MIT license](LICENSE)
