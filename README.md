<p align="center">
  <img src="docs/icon.png" width="96" height="96" alt="">
</p>

<h1 align="center">Cue</h1>

<p align="center">
  <b>Say it. It’s done.</b><br>
  Cue is a native macOS menu-bar app that hears what you want, looks at the screen, and clicks, types, drags and scrolls for you, while you are still talking.<br>
  A fun side project by <a href="https://cleanseal.in">Cleanseal</a>.
</p>

<p align="center">
  <a href="INSTALL.md">Install</a> · <a href="README-CHATGPT.md">Use your ChatGPT plan</a> · <a href="docs/setup.md">Setup guide</a> · <a href="docs/privacy-and-safety.md">Privacy and safety</a> · <a href="#help-build-it">Help build it</a>
</p>

<p align="center">
  <a href="https://x.com/cleansealhq/status/2136168282034196659"><img src="docs/demo.jpg" width="760" alt="Watch the Cue launch video on X"></a><br>
  <sub><a href="https://x.com/cleansealhq/status/2136168282034196659">Watch it work</a> (40 seconds). Real recording, waits cut, AI voice.</sub>
</p>

<p align="center">
  <img src="docs/marks.png" width="760" alt="A page of text on which Cue has boxed the title, highlighted and underlined words, circled the key point and drawn an arrow to a button labelled Continue"><br>
  <sub>Ask what matters on a page or where a button is, and Cue draws it. Made by Cue's drawing code on a test page.</sub>
</p>

> Cue is young and open source (MIT). There is no download yet: you build it with Xcode, using one script.

## What it does

- **Talk or type.** Hold **Right Command** to speak, or press it twice for hands-free. Mix languages as you like, for example English and Hindi in one sentence.
- **Works while you talk.** With Local Whisper each thing is done as you say it, and likely next steps are ready before you ask.
- **Needs no plug-ins.** It uses the screen, the mouse and the keyboard like you do. It works on the main display, and [some apps are off limits](docs/privacy-and-safety.md).
- **Reads and answers.** Ask it to summarize a page. It scrolls, takes notes and shows the answer on screen.
- **Draws on your screen.** Ask what matters on a page or where a button is: it highlights the very words, circles them or draws an arrow. Nothing in the app changes, and the marks go when you scroll or click.
- **Has a pen.** "Draw hearts all over my screen", "let's play tic-tac-toe", "sketch how this works": it draws right on the screen, and the drawing stays while you keep talking.
- **Translates in place.** "Translate this page to Hindi" puts the new words over the old ones, in the page's own look. The page itself does not change.
- **Carries things.** “Take a screenshot and send it to Sam”: pictures, selected text and files wait on a shelf in memory and are pasted where you want them, without a file in between. Your own clipboard comes back afterwards.
- **Takes notes.** “Log this” writes what you say to a file on your Mac.
- **Changes course.** Speak or type a correction while it works. **Esc** stops it at once.

## Choose who does the thinking

| Provider | You need | Speech |
|---|---|---|
| **ChatGPT Subscription** | A ChatGPT plan that may be used in other apps. No API key | On this Mac |
| **OpenAI** | An OpenAI API key | OpenAI, or on this Mac |
| **Claude** | An Anthropic API key | On this Mac, or OpenAI with a key |
| **Local model** (experimental) | A server on this Mac | On this Mac |

Speech on this Mac is recognized by Whisper on the GPU: no sound is uploaded or written to a file.

## Install

You need a Mac with Apple Silicon, macOS 14 or later, and Xcode. The steps are in [INSTALL.md](INSTALL.md).

```sh
git clone https://github.com/anshull-saxena/cue.git
cd cue
Scripts/install.sh
```

Then follow the page that opens: allow access, connect a model, and press **Start Now**. Try it in a blank TextEdit document first: hold **Right Command**, say “Type hello in the document” and let go.

## Why it is fast

- **It starts before the reply is complete.** Each command runs as soon as the model has finished writing its line.
- **Up to six actions per picture.** One look at the screen can carry a whole sequence.
- **One connection per task.** With an OpenAI key, turns share a WebSocket and send only what changed.
- **Speech stays loaded.** Whisper is ready from the start of a session, and a short command becomes text in about 0.2 seconds on an M5 Pro.

Each step still waits for the model, and that is most of the time left. [What was measured, and what did not work](PERFORMANCE.md) · [How a task runs](docs/architecture.md)

## How it compares

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/speed-grid-dark.svg">
  <img src="docs/speed-grid-light.svg" width="760" alt="Speed Grid, median time between two targets. Cue 107 milliseconds, OpenAI Skydive 704, Open Voice Cursor 912, NanoSkydive 1,884, Freefall 5,798 with 5 of 10 hit, Opensky 1 of 10 hit.">
</picture>

Speed Grid lights up ten targets, one at a time. Cue hit all ten without a miss, in one run on 24 December 2026. The original page is not public, so we rebuilt it from its rules: this is not a race on the same page, day or Mac. The model finds the first target, and Cue follows the ones that look the same by itself.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/learned-dark.svg">
  <img src="docs/learned-light.svg" width="760" alt="Time to the first action with words Cue has learned. Click by name: Cue 0.13 seconds, Freefall 1.68. Scroll: Cue under 0.01, Freefall 0.02. Type: Cue 1.25, Freefall 1.23.">
</picture>

As a session starts, the model teaches Cue the usual words for common things, and those then run at once. Typing still waits for the model and is a draw. These times use a stand-in model that takes 1.2 seconds. **In real use most requests still go to the model**, and the first action then takes about 2.2 seconds.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/size-dark.svg">
  <img src="docs/size-light.svg" width="760" alt="Download size of ten open source apps. Cue is second smallest at 4.8 MB.">
</picture>

Nobody has raced all these apps on the same Mac yet, so we do not claim to be the fastest. [All benchmarks, features side by side, and how they were measured](BENCHMARKS.md)

## Safety

**Cue controls your Mac without asking before each step.** It can send, delete or buy something, and it can run terminal commands as you. Stay nearby, and press **Esc** to take over.

It refuses password managers, script editors and password fields it can recognize, and checks the target again right before each click. Screenshots and instructions go straight to the provider you chose, and only while a task runs. Cue has no server and no telemetry. [What is sent, and the limits](docs/privacy-and-safety.md) · [Security policy](SECURITY.md)

## Help build it

Try it, break it, and tell us what you said and what it did. New here? Take a [good first issue](https://github.com/anshull-saxena/cue/issues?q=is%3Aissue+is%3Aopen+label%3A%22good+first+issue%22): each one names the file and says when it is done. For a bug, add your macOS version, Mac model and provider, but no keys and no private screenshots. [Contributing](CONTRIBUTING.md)

## Develop

```sh
swift build
swift test
CODESIGN_IDENTITY=- Scripts/package.sh --skip-cli
```

Swift and Apple frameworks only; Whisper runs in a helper process of its own. [Architecture](docs/architecture.md) · [ChatGPT and Whisper](ARCHITECTURE.md) · [Contributing](CONTRIBUTING.md) · [Changelog](CHANGELOG.md) · [MIT license](LICENSE) · [Notices](THIRD_PARTY_NOTICES.md)

## About

Cue is a fun side project by [Cleanseal](https://cleanseal.in), and is not affiliated with OpenAI. Follow it on [X](https://x.com/cleansealhq) or [Instagram](https://www.instagram.com/cleansealhq/). AI coding tools were used to build it. Speech runs on [whisper.cpp](https://github.com/ggml-org/whisper.cpp).
