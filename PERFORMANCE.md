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
- Loading takes 0.3 seconds once macOS has the model in memory, 0.7 when it has not, and took 4 seconds the very first time, while macOS prepared the GPU code. It happens while a session starts, not with the first sentence.
- The first sentence of a session takes as long as the next ones, 0.15 seconds for a short command. It took 0.36 seconds before the warm-up used the size of a short command.
- The talk key listens 150 ms on after the release, so the last word is whole. Whisper does not wait for that: it starts as soon as you pause, while the key is still down, and its words are used only if nothing more was said. Let go 0.2 seconds after the last word and they are there 0 to 32 ms after the recording ends, instead of 150 to 210, with the same words for eight sentences in English, Hindi and both.

**Fast** looks at a shorter window than the 30 seconds Whisper is made for. That is where the time goes for a short command, and the words were nearly the same.

## What was done for speed

On 24 December 2026, measured in [BENCHMARKS.md](BENCHMARKS.md):

- Letting go of the talk key starts the transcription at once, and the microphone closes as soon as it is quiet. Before, both waited for a fixed 0.15 seconds.
- A comma that came and went, or a word that was "5" one time and "five" the next, held back everything said after it, once for six seconds. Now the words around it decide.
- The model teaches Cue the usual words for common things as a session starts. They need no request after that, and run while you are still speaking.
- From GPT-6.2 on, the `instructions` of a request are never cached: of 268 requests in real sessions, none was. The rules now go in a developer message at the start, which [can be](https://developers.openai.com/api/docs/guides/prompt-caching). The gain with a real model is not measured yet.

Earlier:

- The model stays loaded for a whole session, and its first, slow run is done while it loads.
- Speech is found on the CPU by a very small model, so nothing uses the GPU between sentences.
- Within a task one WebSocket stays open and sends only what is new; commands run while the reply is still coming. 
- No request is sent only to warm up on a ChatGPT plan.
- When a session starts, the screen capture, the connection and the speech model are opened together, not one after the other.
- The end of a push-to-talk sentence is timed exactly. It was looked for every 50 ms before.
- The sound level redraws only the bars. The island holds still while nothing happens, and is opaque, so macOS has no blur to compute.
- A local server that refuses a field of the request gets the picture twice once, not on every turn.
- Outside a session no microphone, connection or helper is running.

## Working while you speak

A sentence of 11.7 seconds, “Open up my Google Chrome, and on Google Chrome open 5 tabs, and on those tabs open Google, YouTube, Twitter, Instagram and GitHub, then open Notes…”, played in real time through real speech recognition, bridge and brain. The model and the Mac are stand-ins: the model takes a fixed 1.2 seconds for every answer, so these are no times of a real one.

| Done | After | Before the end of speech |
|---|---|---|
| Google Chrome | 3.5 s | 8.2 s |
| Google | 8.7 s | 3.0 s |
| YouTube, Twitter | 10.0 s | 1.7 s |
| Instagram, GitHub | 11.3 s | 0.4 s |
| Notes | 12.7 s | 1.0 s after it |

It takes 10 requests where one was enough before, which uses more of a plan or costs more with a key. `WorkAlongTests.testWhatIsDoneBeforeTheUserHasFinished` measures it.

## Asking ahead

A session of 3.5 minutes on a plan (version 61342d1, GPT-6.2 Sol, 63 requests) showed where the time goes: new words waited 1.4 seconds at the median, and 3.1 at the 90th percentile, for the answer to the words before; OpenAI took 1.0 second to accept a request and 1.0 more to begin its answer. 36 of the 63 answers had nothing to do.

The sentence above again, with a stand-in for the model that takes 2.3 seconds for every answer:

| Done | One request at a time | Asking ahead |
|---|---|---|
| Google Chrome | 5.7 s | 4.2 s |
| Google | 10.5 s | 9.8 s |
| YouTube, Twitter | 10.5 s | 10.2 s |
| Instagram | 12.9 s | 11.8 s |
| GitHub | 12.9 s | 12.2 s |
| Notes | 12.9 s | 12.8 s |
| Requests | 6 | 12 |

It takes twice the requests, which uses more of the plan.

Tried and left out: Apple's model on the Mac for the first step. It takes 0.5 seconds, but was wrong in 20 of 40 phrases, such as scrolling for “what does this mean”.

## Real tasks on a ChatGPT plan

From the timing logs of two sessions, version 9eae77f, GPT-6.2 Sol at low effort, 13 answered requests:

- Finding out that the plan refuses the WebSocket took 0.3 and 1.8 seconds at the first request. It is no longer tried.
- Requests up to 350 KB waited 0.9 to 1.6 seconds until OpenAI accepted them, bigger ones 1.6 to 7.3. The size is mostly earlier screenshots, so now one goes along at most, instead of three. That size is the cause is likely, not proven, and the gain is not measured yet.

## Measure again

`Task History > Show Steps` shows the times of each task. For Whisper alone, run `testRealWhisper` as described in [ARCHITECTURE.md](ARCHITECTURE.md#tests).

## The island

Filmed and timed on a 120 Hz screen with `CUE_MOTION=folder swift test --filter IslandMotionTests`, which shows Cue's own window for some seconds:

- It opens and closes at 120 frames a second and never leaves the middle or its edge. Its window makes room before a movement and does not change during it.
- Settings is built once, in about 0.2 seconds at launch. After that it unfolds within a frame.
