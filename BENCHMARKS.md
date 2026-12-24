# Benchmarks

How Cue compares with other open source apps that control a Mac by voice, as of 24 December 2026.

**We have not raced these apps against each other.** Nobody has yet run all of them, Cue included, through the same test on the same Mac. So this page keeps apart what we could check for every app, what we measured on Cue, and what other projects say about themselves.

## Latency

From letting go of the talk key to the first action. [Freefall](https://github.com/walidboulanouar/freefall/blob/main/BENCHMARKS.md) publishes this test with its settings, so we put Cue through the same kinds of request, 20 times each. In both, the words are there at once and a stand-in model begins to answer after 1.2 seconds.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/latency-dark.svg">
  <img src="docs/latency-light.svg" width="760" alt="Time to the first action, without speech recognition. First scroll: Cue 1.20 seconds, Freefall 0.02. Scroll again: Cue under 0.01, Freefall 0.02. Type: Cue 1.24, Freefall 1.23. Click: Cue 1.20, Freefall 1.68.">
</picture>

| Request | Cue, median | Cue, 95% within | Freefall, median | Freefall, 95% within |
|---|---:|---:|---:|---:|
| Scroll, first time in a window | 1,203 ms | 1,206 ms | **24 ms** | 33 ms |
| Scroll, said again there | **1 ms** | 3 ms | 24 ms | 33 ms |
| Type | 1,242 ms | 1,249 ms | 1,232 ms | 1,408 ms |
| Click | **1,203 ms** | 1,205 ms | 1,678 ms | 1,816 ms |

Without any wait for the model, what is left is the app's own time:

| Request | Cue, median | Freefall, median |
|---|---:|---:|
| Scroll | **1 ms** | 23 ms |
| Type | **40 ms** | 46 ms |
| Click | **1 ms** | 45 ms |

Read these with care:

- **Freefall's figures are its own**, from an M1 Pro on 17 December 2026. Cue ran on an M5 Pro. We did not run Freefall, and a faster Mac helps with the second table.
- **Typing is a draw.** Freefall varies its wait by up to 15 percent, which is far more than the difference.
- **Scrolling.** Freefall recognizes simple commands without a model. Cue has no list of such words: the model teaches them, in whatever language, and from then on Cue does them at once. The next section has the times for that.
- **Clicking.** Freefall waits about 0.4 seconds for a second model to approve a click. Cue checks the target itself and asks no one.

### With words Cue has learned

As a session starts, Cue asks the model once for the usual ways to say common things, such as scrolling, opening apps and websites, or clicking something by its name. After that these words need no answer from the model. The same test, 8 times each, in a window Cue has not seen before:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/learned-dark.svg">
  <img src="docs/learned-light.svg" width="760" alt="Time to the first action with words Cue has learned. Click by name: Cue 0.13 seconds, Freefall 1.68. Scroll: Cue under 0.01, Freefall 0.02. Type: Cue 1.25, Freefall 1.23.">
</picture>

| Request | Cue, median | Cue, 95% within | Freefall, median |
|---|---:|---:|---:|
| Scroll | **1 ms** | 1 ms | 24 ms |
| Click something by its name | **126 ms** | 128 ms | 1,678 ms |
| Type | 1,245 ms | 1,249 ms | 1,232 ms |

- **The stand-in model teaches the words here.** With a real model this works far less often so far: in one real session of 24 December 2026, 2 commands ran this way while 177 requests went to the model.
- The click assumes that macOS needs 60 ms to list what is in the window. We have not measured that on real apps.
- Typing gains nothing.

While somebody is still speaking, with real speech recognition (Whisper small), a synthetic voice, the talk key still down and a stand-in model that takes 1.8 seconds, from the end of the last word:

| Said | Not learned | Learned |
|---|---:|---:|
| “Can you open up YouTube” | 2,264 ms | **272 ms** |
| “Okay, so you can see my screen, can you open up YouTube” | not measured | **297 ms** |

### With speech recognition

The same test for Cue with Whisper listening to a synthetic voice, which is closer to what you notice. Before is commit `b36eb2c`.

| Request | Before | Now | Now, without the model's 1.2 s |
|---|---:|---:|---:|
| Scroll, first time in a window | 1,433 ms | 1,372 ms | 167 ms |
| Scroll, said again there | 1,433 ms | **172 ms** | 165 ms |
| Type | 1,443 ms | 1,387 ms | 185 ms |
| Click | 1,445 ms | 1,412 ms | 90 ms |

### With real models

Each project's own figure, with its own clock, model and machine. **This is not a ranking.**

| App and model | Median | The clock |
|---|---:|---|
| Opensky, Gemini 4 Live | [1.26 s](https://github.com/saadkamal/opensky/blob/main/demo/README.md) | End of speech to the first action request or visible text |
| **Cue, ChatGPT plan, mostly GPT-6.2 Sol** | **2.2 s** | Request sent to the first action, 163 requests in real use. Speech recognition comes on top |
| Opensky, ChatGPT plan, GPT-6.3 Astra Fast | [2.9 s](https://github.com/saadkamal/opensky/blob/main/demo/README.md) and [3.5 s](https://github.com/saadkamal/opensky/blob/main/demo/desktop/README.md) | End of speech to the first action request, two tests |
| Tandem, Claude Sonnet 5.5 or Haiku 5.5 | [0.9 to 2.6 s](https://github.com/Piyusinha/open-skydive-alternative/blob/master/docs/notes/live.md) (range) | End of speech to the first action, when it asks the model |

We found no comparable time from speech to action for DeskDive, Open Skydive, OpenDive, Dive Makeup or MiniSkydive.

## Download size

The smallest Apple Silicon download of each project's latest release.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/size-dark.svg">
  <img src="docs/size-light.svg" width="760" alt="Download size of ten open source apps. Cue is second smallest at 4.8 MB.">
</picture>

| App | Version | File | MB |
|---|---|---|---:|
| [Open Voice Cursor](https://github.com/voice-cursor/open-voice-cursor) | 0.1.0 | dmg | 2.2 |
| **Cue** | `b36eb2c` | zip we made from a build | **4.8** |
| [DeskDive](https://github.com/lymvista/DeskDive) | 0.4.2 | tar.gz | 5.7 |
| [OpenDive](https://github.com/yang-yizhe/OpenDive) | 0.2.0 | pkg | 9.2 |
| [Dive Makeup](https://github.com/web-casa/divemakeup) | 0.9.1 | tar.gz | 35.9 |
| [Tandem](https://github.com/Piyusinha/open-skydive-alternative) | 0.1.0, early release | dmg | 52.6 |
| [Freefall](https://github.com/walidboulanouar/freefall) | 0.3.1 | dmg | 146.7 |
| [Open Skydive](https://github.com/Anil-matcha/open-skydive) | 0.1.4 | dmg | 151.7 |
| [Opensky](https://github.com/saadkamal/opensky) | 0.9.13 | zip | 187.3 |
| [MiniSkydive](https://github.com/MiG-NJU/MiniSkydive) | 0.2.0 | dmg | 281.0 |

Cue has no download yet; you build it. The size leaves out speech models: Cue fetches one of 190 to 574 MB if you choose speech on this Mac, and some bigger downloads already contain theirs. A small app is not a faster one.

## What each app says it does

From each project's README on 24 December 2026. “Not stated” means we did not find it there, not that it is missing. Corrections are welcome as an issue.

| App | Acts before you finish speaking | Runs on a ChatGPT plan | Speech on your Mac | Ready to download | License |
|---|---|---|---|---|---|
| **Cue** | Yes, with Local Whisper | Yes | Yes | **No, you build it** | MIT |
| Freefall | Yes | Yes | Yes | Yes | MIT |
| Tandem | Yes | Yes | Yes, macOS 26 or later | Early release | MIT |
| MiniSkydive | Yes | Not stated | Yes | Yes | Apache 2.0 |
| Opensky | Not stated | Yes | Yes | Yes | MIT |
| Open Skydive | Not stated | Yes | Yes | Yes | MIT |
| DeskDive | Not stated | Not stated | Yes | Yes | MIT or Apache 2.0 |
| OpenDive | No, it waits for the final words | Not stated | Yes | Yes | MIT |
| Dive Makeup | Not stated | Not stated | Not stated | Yes | Apache 2.0 |
| Open Voice Cursor | Not stated | Not stated | Not stated | Yes | MIT |

Freefall, Opensky, DeskDive, Open Skydive, Dive Makeup and MiniSkydive also run on Windows and Linux. Cue is for the Mac only.

## Cue: done while you talk

One sentence of 11.7 seconds asks for seven things: “Open up my Google Chrome, and on Google Chrome open 5 tabs…, then open Notes”. In the middle of five runs, two are done before the sentence ends, and the last one 3.5 seconds after it.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/while-you-talk-dark.svg">
  <img src="docs/while-you-talk-light.svg" width="760" alt="Two of seven things are done before an 11.7 second sentence ends, and the last one 3.5 seconds after it.">
</picture>

| Done | Median | Fastest | Slowest | Before, median |
|---|---:|---:|---:|---:|
| Chrome | 4.21 s | 4.19 s | 4.26 s | 4.21 s |
| Google | 9.81 s | 8.91 s | 12.16 s | 11.06 s |
| YouTube | 11.85 s | 10.43 s | 12.16 s | 12.27 s |
| Twitter | 12.69 s | 11.31 s | 13.26 s | 12.27 s |
| Instagram | 12.69 s | 12.12 s | 13.26 s | 13.09 s |
| GitHub | 12.82 s | 12.69 s | 13.26 s | 13.93 s |
| Notes | 15.22 s | 13.56 s | 15.36 s | 14.93 s |

The times move with how busy the Mac is: an hour earlier the version before had done four of the seven in time, three runs in a row. The two versions took turns here, so both had the same conditions.

**This is a simulation in part.** The sound, the speech recognition and Cue's own code are real, and the voice is synthetic. The model is a stand-in that takes 2.3 seconds for every answer, and the Mac is one too, so apps open in no time. It shows how Cue works, not how long your task takes.

## Cue: real sessions

From the timing logs of 11 sessions on one Mac, 23 and 24 December 2026, on a ChatGPT plan, nearly all with GPT-6.2 Sol. The logs hold times only, no words or pictures. Cue changed between the sessions, and all of them are from before the latest work on speed.

| Step | Median | 90% within | Samples |
|---|---:|---:|---:|
| The model starts to answer | 1.9 s | 3.5 s | 826 |
| Cue checks a command and carries it out | 0.07 s | 0.22 s | 167 |

So almost all of the wait is the model. The speech part is measured in [PERFORMANCE.md](PERFORMANCE.md): 0.17 seconds at the median from the end of the sound to the text, with Large v3 Turbo.

## More from other projects

Each measured something different on a different machine. **Do not compare these with each other or with Cue.**

| Project | Its own figure | What it is |
|---|---|---|
| [Opensky](https://github.com/saadkamal/opensky#how-fast-is-it) | 266 ms | From the end of “scroll down” to a moving test window, without a model |
| [Tandem](https://github.com/Piyusinha/open-skydive-alternative) | 0.3 to 0.5 s | From the end of a one-step command to the first action, with a synthetic voice |
| [Open Voice Cursor](https://github.com/voice-cursor/open-voice-cursor/blob/main/docs/arena.md) | 912 ms | Between two clicks in its own Speed Grid test |

Freefall and Opensky do simple commands without asking a model. For a plain “scroll down” that Cue has not learned yet, expect them to be quicker.

The nearest thing to a race is that Speed Grid test. The Open Voice Cursor team wrote it and ran five apps through it: their own hit 10 of 10 targets, NanoSkydive 10 of 10 at 1,884 ms, Freefall 5 of 10 at 5,798 ms, Opensky 1 of 10, and OpenAI's closed Skydive 10 of 10 at 704 ms. Those are older versions.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/speed-grid-dark.svg">
  <img src="docs/speed-grid-light.svg" width="760" alt="Speed Grid, median time between two targets. Cue 107 milliseconds, OpenAI Skydive 704, Open Voice Cursor 912, NanoSkydive 1,884, Freefall 5,798 with 5 of 10 hit, Opensky 1 of 10 hit.">
</picture>

Their page is not public, so we rebuilt it from its published rules: an 8 by 8 grid, ten targets, one at a time. **Cue hit 10 of 10 with no misses, at a median of 107 ms between two hits**, in one real run on 24 December 2026 with GPT-6.2 Sol. It is not the same page, day or setup as theirs, and one run is not many. The model points at the first target; from there Cue follows the ones that look the same by itself (`click_each`), without asking for each. That fits this test well and says little about work where every step is different.

## Measure again

```sh
CUE_SPEECH=folder CUE_ROUNDS=20 CUE_THINKS=1200 CUE_INSTANT=1 swift test --filter testHowLongFromTheKeyToTheFirstAction
CUE_SPEECH=folder CUE_SPOKEN=file.pcm CUE_WORD=youtube CUE_LINE="open_url youtube.com" CUE_TAUGHT=1 CUE_ROUNDS=4 CUE_THINKS=1800 swift test --filter testHowLongFromTheWordToTheActionWhileSpeaking
CUE_SPEECH=folder CUE_SPEECH_LONG=file.pcm CUE_THINKS=2300 swift test --filter testWhatIsDoneBeforeTheUserHasFinished
python3 Scripts/benchmark-charts.py
```

The folder holds `helper`, `model.bin` and `vad.bin`, and for the first test `short-scroll.pcm`, `short-type.pcm` and `short-click.pcm` (“Scroll down”, “Type hello world”, “Click the search button”). Leave out `CUE_INSTANT` to include speech recognition. The sound is 16 kHz, 16-bit, mono. Measured on an M5 Pro with 24 GB of memory and macOS 27.3.
