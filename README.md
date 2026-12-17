# SkySteer

**Open-source computer use for your Mac, at about 0.9 seconds a click.**

Tell your Mac what to do, by voice or by typing. SkySteer looks at the screen, then clicks, types and drags for you. It is a native Swift menu-bar app that runs on your own OpenAI API key: an open alternative to OpenAI's Skydive.

<sub>By [Voice Cursor](https://www.voicecursor.ai/) · MIT license · macOS 14+ · not affiliated with OpenAI</sub>

![SkySteer playing 2048 in a browser at original speed. A clock under the recording stops at 28.3 seconds, when a 256 tile appears.](docs/assets/2048-256.gif)

<sub>Not sped up. One typed instruction: "Play 2048 in this browser window with the arrow keys. Keep making moves until a 256 tile appears." 162 key presses and 28.3 seconds later, it is there. [Watch as MP4](docs/assets/2048-256.mp4) · [How it was run](docs/arena.md#2048-run)</sub>

| 0.9 s | 10 of 10 | 28 s |
| :---: | :---: | :---: |
| between clicks, with a fresh look at the screen before each one | targets hit in every Speed Grid run | to a 256 tile in 2048, at about six keys a second |

**[Download for Mac](https://github.com/withalignai/skysteer/releases/latest)** (Apple silicon) · [Build from source](#build-from-source) · [Speed](#speed) · [How it works](docs/architecture.md)

## Speed

Speed Grid shows ten targets, one at a time, on an 8 × 8 grid. An agent cannot plan ahead: it has to look again before every click.

| Agent | Targets hit | Median time between hits | Send to first click |
| --- | --- | ---: | ---: |
| Skydive (OpenAI) | 10 of 10 in 1 run | 704 ms | Not measured |
| **SkySteer, Quick** | 10 of 10 in each of 3 runs | 912 ms | 1.1 s |
| **SkySteer, Standard** (default) | 10 of 10 in each of 3 runs | 1,166 ms | 1.4 s |
| [NanoSkydive](https://github.com/TianyuCodings/NanoSkydive) | 10 of 10 in each of 4 runs | 1,884 ms | 1.5 s |
| [Freefall](https://github.com/walidboulanouar/freefall) | 5 of 10 in each of 3 runs | 5,798 ms | 8.4 s |
| [OpenSky](https://github.com/saadkamal/opensky) | 1 of 10 in each of 2 runs | None | 1.6 s, 3.0 s |

![Side-by-side replay of two Speed Grid runs. SkySteer, set to Quick, hits ten targets in 8.633 seconds with a 912 ms median gap. Skydive hits ten in 6.333 seconds with a 704 ms median gap. A line below gives the GPT-6.1 Terra retest: Freefall hit 5 of 10 at 30 seconds in 3 runs, and OpenSky stopped at 1 of 10 in 2 valid runs.](docs/assets/arena-race.gif)

The four open-source agents all ran `gpt-6.1-terra`. Only Skydive was faster, and what it runs on is not public. Quick is a setting that skips the model's reasoning, and Standard is the default. The animation replays the measured hit times at original speed. Every run and its conditions are in the [test notes](docs/arena.md).

## Why it is fast

- **It acts while the model is still writing.** SkySteer reads the reply as it streams, and checks and runs each command as soon as its line is complete.
- **One look, up to six actions.** When the screen allows it, as in 2048, a single reply carries several key presses or clicks.
- **One connection per task.** Turns share a WebSocket and send only what is new since the last one.

[Architecture](docs/architecture.md#streaming-and-pre-click-verification) follows a task from screenshot to click.

## What it can do

- **Talk or type.** Hold **Right Command**, speak, and let go. Or press it twice for hands-free. English, Chinese, Spanish or a mix.
- **Work in the apps you already use.** It goes through the screen, the mouse and the keyboard, so an app needs no plug-in or integration.
- **Read and answer.** Ask it to summarize a page: it scrolls through, takes notes, and shows the answer next to what it is about.
- **Change course.** Say or type a correction while it works. Press **Esc** and it lets go at once.

## Get started

1. [Download SkySteer](https://github.com/withalignai/skysteer/releases/latest), open the disk image and drag SkySteer to Applications.
2. Open it. In the setup window, allow **Screen Recording**, **Accessibility** and **Input Monitoring**, then paste an OpenAI API key that has access to `gpt-6.1-terra` and choose **Check Model**.
3. Choose **Start Now**, then hold **Right Command**, say what you want and let go. The first time, macOS asks for the microphone: allow it and hold the key again. Or choose the keyboard button and type it.

For a first try, put a blank TextEdit document in front and send `Type hello in the document.` [Setup and troubleshooting](docs/setup.md) covers the first task, voice and controls, permissions and known limits.

### Build from source

```sh
git clone https://github.com/withalignai/skysteer.git
cd skysteer
CODESIGN_IDENTITY=- Scripts/try.sh
```

This needs macOS 14 or later and Swift 5.10 or later, which come with Xcode Command Line Tools. The script builds, signs and opens the app.

## Safety and privacy

SkySteer controls your Mac for real and does not ask before each step, so stay nearby while it works. **Esc** takes over at once. It refuses the password fields it recognizes and password managers. It can use a terminal, where a command runs as you.

There is no backend, account or telemetry. Screenshots, instructions and audio go straight from your Mac to OpenAI under your own key, and logs stay on your Mac. [Privacy, cost and safety in detail](docs/privacy-and-safety.md) · [Security policy](SECURITY.md)

## Learn more

- [Setup and troubleshooting](docs/setup.md): first task, voice and controls, permissions, known limits.
- [Test notes](docs/arena.md): every speed run and its conditions.
- [Architecture](docs/architecture.md): a task from screen capture to input.
- [Contributing](CONTRIBUTING.md), with [agent instructions](AGENTS.md) and the [code of conduct](CODE_OF_CONDUCT.md).

Built by the team behind [Voice Cursor](https://www.voicecursor.ai/) as an independent open-source project.

[Changelog](CHANGELOG.md) · [MIT license](LICENSE)
