# Benchmarks

How Cue compares with other open source apps that control a Mac by voice, as of 24 December 2026.

**We have not raced these apps against each other.** Nobody has yet run all of them, Cue included, through the same test on the same Mac. So this page keeps three things apart: what we could check for every app, what we measured on Cue, and what other projects say about themselves.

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

One sentence of 11.7 seconds asks for seven things: “Open up my Google Chrome, and on Google Chrome open 5 tabs…, then open Notes”. Four are done before the sentence ends, the last one 1.1 seconds after it.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/while-you-talk-dark.svg">
  <img src="docs/while-you-talk-light.svg" width="760" alt="Four of seven things are done before an 11.7 second sentence ends, and the last one 1.1 seconds after it.">
</picture>

| Done | Run 1 | Run 2 | Run 3 |
|---|---:|---:|---:|
| Chrome | 4.17 s | 4.17 s | 4.17 s |
| Google | 9.76 s | 9.77 s | 9.75 s |
| YouTube, Twitter | 10.32 s | 10.35 s | 10.16 s |
| Instagram | 11.84 s | 11.84 s | 11.84 s |
| GitHub | 12.24 s | 12.25 s | 12.25 s |
| Notes | 12.76 s | 12.76 s | 12.74 s |

**This is a simulation in part.** The sound, the speech recognition and Cue's own code are real, and the voice is synthetic. The model is a stand-in that takes 2.3 seconds for every answer, and the Mac is one too, so apps open in no time. It shows how Cue works, not how long your task takes.

## Cue: real sessions

From the timing logs of 11 sessions on one Mac, 23 and 24 December 2026, on a ChatGPT plan, nearly all with GPT-6.2 Sol. The logs hold times only, no words or pictures. Cue changed between the sessions.

| Step | Median | 90% within | Samples |
|---|---:|---:|---:|
| The model starts to answer | 1.9 s | 3.5 s | 826 |
| Cue checks a command and carries it out | 0.07 s | 0.22 s | 167 |

So almost all of the wait is the model. The speech part is measured in [PERFORMANCE.md](PERFORMANCE.md): 0.17 seconds at the median from the end of the sound to the text, with Large v3 Turbo.

## What other projects report

Each measured something different on a different machine. **Do not compare these with each other or with Cue.**

| Project | Its own figure | What it is |
|---|---|---|
| [Freefall](https://github.com/walidboulanouar/freefall#latency) | 23 ms | From letting go of the key to a scroll, without a model, against a simulated app. Speech to text not included |
| | 1.2 s | The same for typing into a field, with a measured model time |
| [Opensky](https://github.com/saadkamal/opensky#how-fast-is-it) | 266 ms | From the end of “scroll down” to a moving test window, without a model |
| [Tandem](https://github.com/Piyusinha/open-skydive-alternative) | 0.3 to 0.5 s | From the end of a one-step command to the first action, with a synthetic voice |
| [Open Voice Cursor](https://github.com/voice-cursor/open-voice-cursor/blob/main/docs/arena.md) | 912 ms | Between two clicks in its own Speed Grid test |

Freefall and Opensky do simple commands without asking a model. Cue asks the model every time, so for a plain “scroll down” expect them to be quicker.

The nearest thing to a race is that Speed Grid test. The Open Voice Cursor team wrote it and ran five apps through it: their own hit 10 of 10 targets, NanoSkydive 10 of 10 at 1,884 ms, Freefall 5 of 10 at 5,798 ms, Opensky 1 of 10, and OpenAI's closed Skydive 10 of 10 at 704 ms. Those are older versions, and Cue has not been through it.

## Measure again

```sh
CUE_SPEECH=folder CUE_SPEECH_LONG=file.pcm CUE_THINKS=2300 swift test --filter testWhatIsDoneBeforeTheUserHasFinished
python3 Scripts/benchmark-charts.py
```

The folder holds `helper`, `model.bin` and `vad.bin`; the sound is 16 kHz, 16-bit, mono. Measured on an M5 Pro with 24 GB of memory and macOS 27.3, commit `b36eb2c`.
