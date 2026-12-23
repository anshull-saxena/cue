# Performance

Measured on 23 December 2026 on a Mac with M5 Pro (15 CPU cores), 24 GB of memory and macOS 27.3, with whisper.cpp v1.9.6 on Metal.

## Local Whisper

Eleven recordings of 2.5 to 6.3 seconds, three runs each: English, Hindi and mixed sentences read by the Indian voices of macOS, one with noise, and noise and silence alone. Synthetic voices are clearer than people, so read the words as a comparison of models, not as a promise.

The time is from the end of the sound to the text. "Languages" is **English and Hindi**.

| Model | Speed | Median | Slowest | Memory of the helper | Words |
|---|---|---|---|---|---|
| **Large v3 Turbo, q5_0** (recommended) | **Fast** (default) | **171 ms** | 200 ms | 800 MB | Good, also mixed |
| Large v3 Turbo, q5_0 | Balanced | 573 ms | 602 ms | 801 MB | Good, also mixed |
| Large v3 Turbo, q5_0, with app names as a hint | Accurate | 608 ms | 675 ms | 876 MB | Best |
| Large v3 Turbo, full precision | Balanced | 570 ms | 609 ms | 1,875 MB | The same as q5_0 |
| Medium, q5_0 | Balanced | 444 ms | 647 ms | 896 MB | Turned a Hinglish sentence into another English one |
| Small, q5_1 | Balanced | 226 ms | 1,781 ms | 437 MB | English good, Hindi mostly wrong |

- "VS Code खोलो और login function में bug fix करो" came out with Turbo in every speed, apart from capitals.
- One mistake was the same in all: "pull request" in a Hinglish sentence became "full request".
- Silence and noise are recognized as such in 6 to 9 ms, without asking Whisper.
- Loading takes 0.5 to 0.7 seconds, and took 4 seconds the very first time, while macOS prepared the GPU code. It happens when a session starts, not with the first sentence.
- The talk key adds 150 ms after the release, so the last word is whole.

**Fast** looks at a shorter window than the 30 seconds Whisper is made for. That is where the time goes for a short command, and the words were nearly the same.

## What was done for speed

- The model stays loaded for a whole session, and its first, slow run is done while it loads.
- Speech is found on the CPU by a very small model, so nothing uses the GPU between sentences.
- Within a task one WebSocket stays open and sends only what is new; commands run while the reply is still coming. This was there before and is used for ChatGPT too.
- No request is sent only to warm up on a ChatGPT plan.
- Outside a session no microphone, connection or helper is running.

## Measure again

`Task History > Show Steps` shows the times of each task. For Whisper alone, run `testRealWhisper` as described in [ARCHITECTURE.md](ARCHITECTURE.md#tests).
