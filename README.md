# Open Voice Cursor

**Control your Mac with your voice. Open source, and fast.** An open-source alternative to OpenAI’s Skydive: say what you want, and it clicks, types, drags and scrolls in any app.

![Open Voice Cursor and OpenAI’s Skydive playing 2048 side by side, each trying to reach a 256 tile. Skydive showed a slow connection warning throughout.](docs/assets/2048-vs-skydive.gif)

Same starting board, same typed prompt, one take each. Shown at 3× speed with real-time clocks ([original speed MP4](docs/assets/2048-vs-skydive.mp4)). Skydive showed “Slow connection” throughout this run on our proxy, so read it as a demo, not a race. [How it was run](docs/arena.md#2048-next-to-skydive)

- **Fastest open-source agent we tested.** 912 ms median between clicks in our Speed Grid test, all ten targets hit. Skydive’s closed model took 704 ms.
- **Beat Skydive to 256 in our 2048 demo:** 28.3 s against 82.5 s.
- **Free and open source.** A native Swift menu-bar app, MIT licensed. Bring your own OpenAI key. No account, backend or telemetry.

Made by **[Voice Cursor](https://www.voicecursor.ai/)**, [#1 Product of the Day on Product Hunt](https://www.producthunt.com/products/voice-cursor). Follow us on [X](https://x.com/VoiceCursor).

**[Download for Mac](https://github.com/voice-cursor/open-voice-cursor/releases/latest)** (Apple silicon, macOS 14+) · [Build from source](#build-from-source) · [Get started](#get-started)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/speed-chart-dark.svg">
  <img src="docs/assets/speed-chart-light.svg" width="840" alt="Speed Grid median time between hits. Skydive was fastest at 704 ms. Open Voice Cursor Quick led the open-source agents at 912 ms, followed by Standard at 1,166 ms and NanoSkydive at 1,884 ms. All hit 10 of 10 targets. Freefall hit 5 of 10 at 5,798 ms. OpenSky hit only one, so it had no median.">
</picture>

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

## About Voice Cursor

**[Voice Cursor](https://www.voicecursor.ai/)** is a voice interface for your computer: speak to it, and it handles the rest. Its dictation turns speech into clean, formatted text, lets you edit by voice and learns how you spell names. Its **Action Mode** goes further: say what you want done, and Voice Cursor works out the steps, carries them out across your connected apps and shows you the result. Open Voice Cursor is our voice-to-action work in the open, and we’ll keep making it faster and more capable.

- **Open Voice Cursor** (this repository): open source, for macOS. It uses your own OpenAI key and controls the screen, mouse and keyboard directly.
- **[Voice Cursor](https://www.voicecursor.ai/)**: dictation, editing by voice and Action Mode across your connected apps, with no API key to set up.

## Get started

1. [Download Open Voice Cursor](https://github.com/voice-cursor/open-voice-cursor/releases/latest), open the disk image and drag the app to Applications.
2. Open the app and allow **Screen Recording** and **Accessibility**.
3. Paste your OpenAI API key. Pick **GPT-6.1 Terra** (default), **GPT-6.2 Sol** or **GPT-6.3 Astra**, then choose **Check Model**.
4. Choose **Start Now** and bring a blank TextEdit document to the front. Hold **Right Command**, say “Type hello in the document” and let go. If macOS asks for microphone access, allow it and try again. You can also use the keyboard button to type the instruction.

### Build from source

```sh
git clone https://github.com/voice-cursor/open-voice-cursor.git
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

Formerly developed as SkySteer.

[Changelog](CHANGELOG.md) · [MIT license](LICENSE)
