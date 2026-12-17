# Open Voice Cursor

Tell your Mac what to do by voice or text. Open Voice Cursor clicks, types and drags for you.

![Open Voice Cursor and OpenAI’s Skydive playing 2048 side by side, each trying to reach a 256 tile. Skydive showed a slow connection warning throughout.](docs/assets/2048-vs-skydive.gif)

Same starting board, same typed prompt, one take each: Open Voice Cursor reached 256 in **28.3 s**, Skydive in 82.5 s. Shown at 3× speed with real-time clocks ([original speed MP4](docs/assets/2048-vs-skydive.mp4)). Skydive showed “Slow connection” throughout this run on our proxy, so read it as a demo, not a race: in the click test below, Skydive is faster. [How it was run](docs/arena.md#2048-next-to-skydive)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/speed-chart-dark.svg">
  <img src="docs/assets/speed-chart-light.svg" width="840" alt="Speed Grid median time between hits. Skydive was fastest at 704 ms. Open Voice Cursor Quick led the open-source agents at 912 ms, followed by Standard at 1,166 ms and NanoSkydive at 1,884 ms. All hit 10 of 10 targets. Freefall hit 5 of 10 at 5,798 ms. OpenSky hit only one, so it had no median.">
</picture>

**[Download for Mac](https://github.com/withalignai/open-voice-cursor/releases/latest)** (Apple silicon, macOS 14+) · [Build from source](#build-from-source) · [Get started](#get-started)

## Speed

Our Speed Grid test shows ten targets one at a time on an 8 × 8 grid. The agent has to look again before each click. Skydive had the shortest median gap between hits (704 ms in one run). Open Voice Cursor Quick led the open-source agents at 912 ms and hit all ten targets in all three runs.

We ran all four open-source agents on `gpt-6.1-terra`. Skydive’s model is not public. To try Quick, set [Effort](docs/setup.md#reasoning-effort) to `none` on Terra. This skips reasoning. Standard uses `low`, the default. [See all runs and conditions](docs/arena.md#numbers-used-in-the-readme).

## Why it is fast

- **Streaming.** Open Voice Cursor checks and runs each command as soon as the model finishes writing its line.
- **Up to six actions per screenshot.** In 2048, one reply can carry a sequence of arrow keys.
- **One connection per task.** Turns share a WebSocket and send only what changed.

[Follow a task from screenshot to click](docs/architecture.md#streaming-and-pre-click-verification).

## What it can do

Open Voice Cursor is an open-source macOS menu-bar app written in Swift. It uses the screen, mouse and keyboard, so your apps need no plug-ins.

- **Talk or type.** Hold **Right Command** to speak or press it twice for hands-free. Use English, Chinese, Spanish or a mix.
- **Read and answer.** Ask it to summarize a page. It scrolls, takes notes and shows the answer on screen.
- **Change course.** Speak or type a correction while it works. Press **Esc** to take over immediately.

## Get started

1. [Download Open Voice Cursor](https://github.com/withalignai/open-voice-cursor/releases/latest), open the disk image and drag the app to Applications.
2. Open the app and allow **Screen Recording**, **Accessibility** and **Input Monitoring**.
3. Paste your OpenAI API key. Pick **GPT-6.1 Terra** (default), **GPT-6.2 Sol** or **GPT-6.3 Astra**, then choose **Check Model**.
4. Choose **Start Now** and bring a blank TextEdit document to the front. Hold **Right Command**, say “Type hello in the document” and let go. If macOS asks for microphone access, allow it and try again. You can also use the keyboard button to type the instruction.

### Build from source

```sh
git clone https://github.com/withalignai/open-voice-cursor.git
cd open-voice-cursor
CODESIGN_IDENTITY=- Scripts/try.sh
```

You need macOS 14+ and Swift 5.10+ (available with Xcode Command Line Tools). The script builds, signs and opens the app.

## Safety and privacy

Open Voice Cursor controls your Mac without asking before each step. Stay nearby and press **Esc** to pause immediately. It blocks password managers and recognized password fields. It can run terminal commands as you.

Screenshots, instructions and audio go directly to OpenAI under your own key. Logs stay on your Mac. Open Voice Cursor has no backend or telemetry and requires no separate account. [Privacy, cost and safety](docs/privacy-and-safety.md) · [Security policy](SECURITY.md)

## Learn more

- [Setup and troubleshooting](docs/setup.md) covers permissions, voice controls and known limits.
- [Test notes](docs/arena.md) include the [original 2048 run](docs/arena.md#2048-run) and [Speed Grid replay](docs/assets/arena-race.gif).
- [Contributing](CONTRIBUTING.md) · [Agent instructions](AGENTS.md) · [Code of conduct](CODE_OF_CONDUCT.md)

Built by the team behind [Voice Cursor](https://www.voicecursor.ai/). Open Voice Cursor is not affiliated with OpenAI.

Formerly developed as SkySteer.

[Changelog](CHANGELOG.md) · [MIT license](LICENSE)
