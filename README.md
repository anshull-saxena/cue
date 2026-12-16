# SkySteer

**Open-source computer use for your Mac, at about 0.9 seconds a click.** Tell it what to do, by voice or text: SkySteer looks at your screen, then clicks, types and drags for you. It can also read a page longer than your screen and answer questions about it. It is a native Swift menu-bar app that runs on your own OpenAI API key, an open alternative to OpenAI's Skydive. Take over at any moment and it lets go.

Built by the VoiceCursor team as an independent open-source project, not affiliated with OpenAI.

![Side-by-side replay of two Speed Grid runs. SkySteer, set to Quick, hits ten targets in 8.633 seconds with a 912 ms median gap. Skydive hits ten in 6.333 seconds with a 704 ms median gap. A line below gives the GPT-6.1 Terra retest: Freefall hit 5 of 10 at 30 seconds in 3 runs, and OpenSky stopped at 1 of 10 in 2 valid runs.](docs/assets/arena-race.gif)

<sub>Replay of measured hit times at original speed: SkySteer on Quick, December 16, 2026, and Skydive, December 15. [Watch as MP4](docs/assets/arena-race.mp4) · [Test notes](docs/arena.md)</sub>

**On Quick, SkySteer clicks about every 0.9 seconds.** With that setting it hit all ten targets in our Speed Grid test, three runs out of three, with a median of 912 ms between hits. On Standard, the default, the median was 1,166 ms. OpenAI's Skydive was faster, at 704 ms in one run. Of the three other open-source agents we ran on the same model as SkySteer, NanoSkydive finished the test, at 1,884 ms, and Freefall and OpenSky did not finish it.

**To try it**, build from source with three commands on macOS 14 or later, with your own OpenAI API key. Start with the [Quickstart](#quickstart).

[Speed](#speed) · [Quickstart](#quickstart) · [Voice and controls](#voice-and-control) · [Cost and privacy](#cost-and-privacy) · [Safety](#safety-and-limits) · [Setup help](docs/setup.md) · [Architecture](docs/architecture.md)

## Speed

Speed Grid shows ten blue targets, one at a time, on an 8 × 8 grid. An agent has 30 seconds to click them all, counted from its first hit.

| Agent | Targets hit | Median time between hits | Send to first click |
| --- | --- | ---: | ---: |
| Skydive (OpenAI) | 10 of 10 in 1 run | 704 ms | Not measured |
| **SkySteer, Quick** | 10 of 10 in each of 3 runs | 912 ms | 1.1 s |
| **SkySteer, Standard** (default) | 10 of 10 in each of 3 runs | 1,166 ms | 1.4 s |
| [NanoSkydive](https://github.com/TianyuCodings/NanoSkydive) | 10 of 10 in each of 4 runs | 1,884 ms | 1.5 s |
| [Freefall](https://github.com/walidboulanouar/freefall) | 5 of 10 in each of 3 runs | 5,798 ms | 8.4 s |
| [OpenSky](https://github.com/saadkamal/opensky) | 1 of 10 in each of 2 runs | None | 1.6 s, 3.0 s |

SkySteer, NanoSkydive, Freefall and OpenSky all ran `gpt-6.1-terra`. SkySteer's log confirms the `fast` tier in every run, and NanoSkydive asked for it. For three runs, the table shows the middle result, and for four, the mean of the middle two. NanoSkydive's time to its first click comes from its own log. The two SkySteer rows come from different builds: a rerun on the current source gave 870 ms on Quick and 1,138 ms on Standard. We do not know which model or speed setting Skydive used. Every run and its conditions are in the [test notes](docs/arena.md).

[Quick](docs/setup.md#execute-speed) is a setting that skips the model's reasoning. It may make more mistakes on complex tasks.

To shorten the wait between clicks, SkySteer reads the model's reply as it streams and starts checking an action as soon as its line is complete, even while the next line is still arriving. Turns within a task share one WebSocket and send only what is new. [Architecture](docs/architecture.md#streaming-and-pre-click-verification) follows a task from screenshot to click.

## Quickstart

Build from source on **macOS 14+** with **Swift 5.10+**. It has been built and tested with Swift 6.3 and 6.4 (Xcode 26 and 27); older versions are untested. Install Xcode Command Line Tools with `xcode-select --install` if needed. There is no prebuilt download or notarized installer yet.

You need your own OpenAI API key with billing and access to an image-capable model. The default is `gpt-6.1-terra`, and you can change it under **Connect OpenAI** in the setup window. Model checks and warm-up requests send synthetic images and can incur charges before your first task.

```sh
git clone https://github.com/withalignai/skysteer.git
cd skysteer
CODESIGN_IDENTITY=- Scripts/try.sh
```

`CODESIGN_IDENTITY=-` uses ad-hoc signing so the build does not pick up an existing signing certificate from your keychain. The script builds, signs, verifies, and opens `dist/try/SkySteer.app` with `OPENAI_API_KEY` cleared from the launch environment. Look for the cursor icon in the menu bar. If SkySteer is already running, choose **Quit SkySteer** first. To keep permissions across rebuilds with a personal local certificate, see [Setup and troubleshooting](docs/setup.md#keeping-permissions-across-rebuilds).

### Known limits

- **Hands-free hears everyone.** With hands-free on, speech that is not meant for SkySteer, such as music with lyrics, a video or someone else talking, can be taken as an instruction. Hold the talk key instead when there are other voices around.
- **A keychain prompt after each rebuild.** A build signed without an Apple team identity, as in the command above, counts as a new app to the keychain. Once you have saved a key, macOS asks for your login keychain password at the first launch after a rebuild, and SkySteer shows no window until you answer. **Always Allow** stops the prompt for that build.
- **Voice needs a second model.** Speech uses `gpt-live-transcribe`, which **Check Model** does not test. Your OpenAI key needs access to it as well as to the task model. Typed tasks work without it.

### First task in TextEdit

**Execute controls your Mac for real and does not ask before each step.** A step can send, delete or buy something. Start with a blank document, and hide private windows and notifications: each planning turn sends a screenshot of your main display to OpenAI.

1. Under **Allow Mac Access**, choose **Allow** for **Screen Recording**, **Accessibility** and **Input Monitoring**, before pasting your key. macOS may ask to quit and reopen SkySteer, which clears a pasted key that has not been checked yet.
2. Paste your key, choose **Check Model**, and wait for **Connected**.
3. Read the lines above **Start Execute** and choose **Start Execute**. The floating capsule then shows a keyboard, a microphone and an ✕ button. Move the mouse or press a key once, so SkySteer knows it can notice you.
4. Bring a blank TextEdit document to the front on your main display and choose the keyboard button, **Type a Task**, on the capsule.
5. Enter `Type hello in the document.` and press **Send**.

Choose **End Session**, the ✕ button on the capsule, to turn Execute off and stop screen capture, or **Quit SkySteer** to exit. SkySteer never starts Execute by itself: after a changed key, model, speed or permission, or an ended session, you choose **Start Execute** again, on the capsule, which stays on screen, or in **Settings…**.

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

If another app already uses Right Command, choose **Change** next to **Talk Key** in **Settings…** and press the key you want: the right Command, Option, Control or Shift, or the left Option or Control. It works at once and is remembered.

The task, the microphone and the session end separately:

| To do this | Use this |
| --- | --- |
| Take over | Press **Esc**. Input stops at once and the task pauses with what it has done. Clicking, dragging, scrolling, typing in another app and moving the mouse do not pause it. **Esc** also drops a sentence you are still saying. |
| Go on after taking over | **Continue**. SkySteer looks at the screen as it is now and does not repeat what it already sent. |
| Add to or correct a task | The keyboard button, now **Add to task**, pauses it while you type. Or hold **Right Command** and say it. |
| Stop a task by button | **Stop**. The task is over, the microphone and session stay. |
| Stop a task by voice or text | Say or type it in your own words. Input pauses as soon as you start speaking. Ending the task takes a reply from the model, which tells stopping the work from pressing a Cancel button. Use **Esc** or **Stop** when it must not depend on that. |
| Turn hands-free off | Right Command twice, the microphone button or **Stop Talking**. It is never turned on again by itself. |
| Turn Execute off | **End Session**. |
| Try faster replies | In **Settings…**, set [**Execute speed**](docs/setup.md#execute-speed) to **Quick**. It skips reasoning and may make more mistakes. |

Ask about what is on the screen, such as "Summarize this page", and the answer appears in a bubble next to what it is about, or under the capsule when it is about nothing on the screen. Long answers scroll, and right-click copies. SkySteer takes notes as it scrolls through a long page and answers from them. The bubble stays until you close it with the button that appears when you point at it, the next task begins or the session ends. **Show Answer**, under the capsule, opens a closed bubble again.

**Done** means that a picture taken after the last step, or the text field itself, showed the result. Otherwise the status under the capsule says **No Action**, **Not Verified**, **Question**, or **Failed** and why. The final look only looks: it never sends input.

## Cost and privacy

- **Direct to OpenAI.** SkySteer has no backend, account, or remote telemetry. Requests go straight to `api.openai.com`, HTTP redirects are refused, and you pay OpenAI for what you use.
- **Screen and text.** While a session is open, SkySteer captures your main display locally to check targets. Each planning turn sends OpenAI one high-detail screenshot of it, your instruction, what was done so far, recent replies, the model's notes, and the identifier of the app in front, with `store` set to false. The model can also ask for part of that screen in full resolution and for the names of running apps.
- **Model checks and warm-ups.** **Check Model** sends a synthetic image, not your screen. Passing it, opening the task field, holding the talk key, or turning on hands-free may also send a warm-up request with a synthetic image, at most once every 20 seconds per model. These can incur charges before your first task.
- **Service tier.** Model checks, warm-ups and tasks ask OpenAI for `service_tier: "fast"`, which affects what you pay. There is no setting for it. If OpenAI refuses the tier for a model, SkySteer sends its requests without it.
- **Audio.** The microphone is open only while you hold the talk key or hands-free is on. Audio then streams to OpenAI Realtime transcription, which is billed separately. Typed tasks need no microphone permission.
- **API key.** A pasted key that passes **Check Model** is saved in your Keychain, on this Mac only, and filled in again at the next launch. **Forget Key** removes it. It is never written anywhere else. Changing the key, model or speed ends the session. [How launch keys work](docs/setup.md#check-model-and-gatekeeper)
- **Diagnostics.** [Task logs](docs/setup.md#task-history-and-diagnostics) stay in `~/Library/Logs/SkySteer/` and are never uploaded. They hold timings, action names, counts, fixed reason codes and the build revision, without screenshots, audio, task text, answers or keys.
- **Recordings.** **Record Sessions for Review** in the menu bar is off until you turn it on, and then stays on, also after a restart, until you turn it off. While it is on, SkySteer saves instructions, the screenshots it sent to OpenAI, model replies, commands, notes and answers on your Mac. Recordings are never uploaded and never contain audio or keys. [What is saved and how to delete it](docs/setup.md#session-recordings-for-review)

## Safety and limits

SkySteer can edit files, send messages and delete things, and does not ask first. Pausing cannot undo an action already sent to macOS. Stay nearby.

It blocks recognized password fields, certain apps such as terminals and password managers, and the log out and lock screen shortcuts. It clicks and types even when it cannot read the target or tell which field has the keyboard, as in apps without Accessibility support. In those apps it cannot recognize a password field unless macOS secure input is on, and may click it or type into it. A task has no limit on requests: it keeps sending paid requests to OpenAI until it ends or you stop it. Misleading instructions on screen, a misheard word, or a focus change after a check can still lead to mistakes. [Read the security policy](SECURITY.md).

<details>
<summary>How pre-click target checks work (illustrated)</summary>

![Illustration of SkySteer dropping a click when a warning replaces Export PDF with Replace.](docs/assets/target-check.gif)

*Target check illustrated.* If a warning puts **Replace** where **Export PDF** used to be, SkySteer checks the window and nearby pixels before clicking, skips the click, and looks again.

</details>

## Learn more

- [Setup and troubleshooting](docs/setup.md) covers everyday controls, permissions, signing, and task history.
- [Arena notes](docs/arena.md) list the speed measurements, their conditions and their limits.
- [Architecture](docs/architecture.md) follows a task through the native Swift app, from screen capture to input.
- [Contributing](CONTRIBUTING.md) covers offline tests and how to report a problem. See also [agent instructions](AGENTS.md) and the [code of conduct](CODE_OF_CONDUCT.md).

<details>
<summary>Roadmap</summary>

- Test more changing layouts, including focus shifts between a click and typing.
- Measure spoken tasks and interruptions separately from typed tasks.
- Make setup easier to recover when macOS permissions change.

</details>

[Changelog](CHANGELOG.md) · [MIT license](LICENSE)
