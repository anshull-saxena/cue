# Architecture and Task Flow

Cue is a single native Swift macOS menu-bar app built around `LiveBrain`, OpenAI Responses or Claude Messages tasks, and OpenAI Realtime voice transcription. It uses Apple frameworks and the Swift standard library only, with no third-party Swift packages, no CLI, and no offline demo product.

## How a task runs

```mermaid
flowchart TD
    T["Type a Task"] --> C["Task and recent context"]
    V["Talk"] -->|audio| R["OpenAI realtime transcription"]
    R -->|text| C
    M["Main display"] -->|local frames| F["ScreenCaptureKit"]
    F -->|current screenshot each turn, earlier ones on a fresh context| P["OpenAI Responses API or Claude Messages API"]
    C --> P
    P -->|streamed text| L["Parse one action line"]
    L --> G["Check target and local policy"]
    F -->|latest pixels| G
    G -->|rejected| C
    G -->|passed| B["Check task is still active"]
    S["Stop, takeover or new words"] -->|cancel| B
    B -->|active| E["macOS input"]
    E --> M
```

### Streaming and pre-click verification

- `LiveBrain` reads complete action lines as they stream from the OpenAI Responses API. Turns within one task share a WebSocket and send only what is new, falling back to HTTPS when the WebSocket path is unavailable. The WebSocket opens with the session. If it is gone, opening the task field, holding the talk key or turning on hands-free connects again without sending a request.
- With Claude, `ClaudeThread` takes the place of the WebSocket: a task is a message thread over HTTPS, and each request names the reply it goes on from and sends only what is new. A thread that cannot go on is replaced by a new one with the whole context, and a server that refuses threads gets plain requests.
- Cue can begin checking one parsed action against the latest local ScreenCaptureKit frame while the model is still streaming the next line.
- Before clicking, Cue compares the window at the target coordinates and the pixels around the proposed click with what the model saw. If the window changed or enough pixels differ, it drops the click and the rest of that response so the next turn can re-read the screen. Cue's own windows are not in the picture, so they are left out of what the model saw; one that covers the target now still refuses the click.
- A command runs even when Accessibility cannot read its target or the focused field, and nobody is asked to approve it. The task log marks it `unreadable`. Blocked apps and shortcuts, Cue's own windows, secure input, the display, the windows, the pixels at a click, the app in front and how much of the screen changed are still checked. Whether the keyboard is still in the same field is checked only if that field could be read when the model looked or when an earlier key of the reply was sent. In an app without Accessibility a password field cannot be recognized unless secure input is on. Before typing into a field it cannot read, Cue asks the app once for its accessibility tree and waits up to 0.3 seconds for it.
- Stop, takeover, typed words, speech that holds (see Speech while the work goes on), and the end of a session advance the ticket of `LiveGate`, which voids every older post, including late callbacks, and releases a held mouse button.

### Words and meaning

- There are two ways in, and they differ in who decides where a sentence ends. The talk key uses `gpt-live-transcribe` without turn detection: the release ends the sentence, and the app commits it. Hands-free uses `gpt-transcribe` with semantic turn detection (`semantic_vad`, eagerness `high`) and near-field noise reduction: every piece of microphone sound is streamed, and the service says when speech starts, when it stops and which item it committed. The app holds input at the start, delivers transcripts in spoken order, and decides nothing from loudness. The level meter alone reads the loudness.
- The transcription models only transcribe and detect the language themselves. `SpeechHints` gives it the languages and keyboards set up in macOS and the names of open apps. They go out with the first hold over a connection, before its sound, and again before a later one when other apps are open; hands-free sends them when it is turned on. They are hints, not limits: speech in a language that is not among them is still transcribed. If the service refuses them, the session goes on without, or with those it took before. Nothing in the app looks for stop words or judges a language.
- The task model decides what words mean. `cancel_current_task` ends the work, is bound to the newest words, and is ignored when anything newer has happened. Clicking a Cancel button is ordinary work.
- Local control needs no model: with OpenAI transcription the start of speech holds input at once, and **Stop** in the menu bar ends a task and Esc pauses it. Nothing else the user does with the mouse or keyboard in another app pauses it.
- With OpenAI transcription the model gets only whole sentences; partial transcripts are never planned on. A lost transcript pauses the task instead of letting old input go on. So does one whose partial transcript had words and whose end had none. Sound without any words only ends the hold, hands-free also when the service keeps a sentence open for eight seconds, and words that come after all hold again: the task goes on with a new request from a new picture, and what speech voided stays void.
- The talk key is read on the takeover tap and is no takeover itself. A session starts with the microphone closed. Pressing the key holds input and opens the microphone at once; sound is uploaded only once the key has been down for 0.2 seconds. The microphone closes 0.15 seconds after the release, so the last word is whole. If microphone access is already granted, the transcription connection opens with the session, so a press need not wait for one. Until a hold it carries only the model and the audio format: no sound and no hints.
- An unused connection is asked for a sign of life every 15 seconds, and nothing else wakes it. It is replaced when a ping fails or is not answered, after the Mac has slept, and five minutes before it expires, which is after an hour unless the service says otherwise; never in the middle of a sentence. One that had lasted five minutes is replaced at once. Otherwise the wait is 15 seconds and doubles up to five minutes. After a rejected key, a model the key may not use or a used-up quota, nothing is opened before the next press. A press that finds no connection, or one silent for 20 seconds, opens its own; its sound is kept and sent once the connection is ready. One that is lost during a tap or a shortcut changes nothing for a running task.
- Hands-free is the user's choice and has its own connection. It replaces it between two sentences five minutes before it expires and after the Mac has slept, sending the sound since the last sentence ended again, at most its last second, so a sentence that was just beginning is whole. A connection lost between sentences after the Mac has slept or close to expiry is replaced the same way. Otherwise it connects again once by itself when the connection is lost between sentences; a second loss within five minutes, counting time asleep, a loss in the middle of a sentence or a replacement that does not open turns it off with an error and stops what the sentence held. Turning it off closes the microphone at once and commits a sentence still being said; what was said is delivered, then the connection closes. Words begun in about the last half second can be missed, because the service has not yet heard them as speech; the talk key gets the microphone back at once, and hands-free opens again only after the old connection is over. The key opens no second microphone and has no connection ready until hands-free is off. Only one of the two has the microphone at a time. Another key or a click while it is held makes it a shortcut and drops what was being said.
- Words are open to takeover from the moment `LiveGate` takes them, before the main thread hears of them. **Continue** and typed words void everything said before, in the same step that voids old input. That includes speech already queued in `LiveBrain`: until a request has used a paused task, the paused task is what Continue goes on with.

### The pointer

- Before a click, a scroll or a drag the pointer glides to the place, in at most 0.2 seconds, and a soft light goes with it. The checks run before it leaves, so nothing refused moves it, and the windows under it are checked again on arrival. `Esc` stops it on the way.
- `PointerHalo` is a click-through window at the level of the pointer. It is in no picture and in none of the window checks.
- A scroll is sent as up to 16 small ones that add up to the same lines.

### Marks and the shelf

- `mark` finds words with `TextFinder` (Vision, on this Mac) and `draw` takes a region. `MarkCanvas` shows both in a click-through window that is in no picture. They go when Cue or the user clicks or scrolls, the app changes, the task is stopped, or after two minutes. The first exact reading in a process takes up to half a minute, so it is prepared at the start of a session and a quick reader does the work until then.
- `pen`, `stamp` and `write` make a `Sketch` on the same window. A sketch outlives the task: the model gets its own lines back with the next request, since no picture shows them. It goes with `clear_marks`, Esc, a click, a scroll or another app.
- `read_text` reads the screen with the exact reader and numbers the paragraphs; `over` lays a `Patch` with other words over one of them, in the colors found there.
- `Shelf` holds up to 12 things in memory until the session ends. `put` and `keep_selection` run as cmd+v and cmd+c with every check of a shortcut. The clipboard is given back after 1.5 seconds, unless the user has copied something meanwhile. What a password manager marks as concealed is not kept. `shelf_file` writes a temporary file, only for windows that take nothing else, and it is deleted with the shelf.

### Speech while the work goes on

With Local Whisper nothing waits for the end of a sentence.

- `LocalListener` transcribes the sound so far about every 0.3 seconds. Words that two looks in a row agree on count, and after a pause all of them. After 0.45 seconds of quiet the piece is settled, so a long speech is never transcribed again as a whole.
- `LiveBridge` passes them to `LiveBrain.hear(soFar:)`. It takes no new ticket, so nothing that runs is voided. The first words open a task; later ones go with the next request, and up to two more requests may be asked ahead with newer words while one is still being answered (over HTTPS only, as a socket reply builds on the one before). The next takes over when the one before did nothing but open apps and websites, and leaves out what was opened since. Any other command voids them, and after something was opened they may click or type nothing without a new look. Every request gets all the words so far, whether the user is still speaking, and what was already sent.
- `done` while the user is still speaking only means that there is nothing to do yet. The task waits for more words.
- `if_said words | command` makes a likely next step ready. When the next words are exactly those, `LiveBrain` runs it without asking the model; a scroll or something opened also when more words follow. Only click, drag, scroll, move, `open_app` and `open_url` can be made ready, and the executor checks the target on the screen as it is then. Any other word drops all of them.
- The model is told to leave sending, buying, deleting, sharing and overwriting until the user has finished. This is an instruction, not a check on this Mac.
- `Esc` and **Stop** void everything said until then, also the rest of the sentence still being said.

### Interruptions and results

- `Ledger` lists each command with its own number and whether it is queued, sent, partly sent, refused, cancelled or verified. `sent` only means that macOS took the input.
- A pause keeps the ledger. **Continue** makes a new request from a new picture with that list; the instruction is not submitted again and old commands are gone.
- A `done` that comes with unseen input is checked once more on a newer picture, or against the very field the text was typed into. During that check no input is sent. The check takes at most three requests, whether it looks again because the model asked to wait or inspect or because a quarter or more of the screen changed while the model answered. A `done` for which nothing was sent is also looked at again when the screen changed that much meanwhile, at most twice in a task. A stalled capture or an unclear picture ends as not verified.
- `answer` ends a task with text for the user and is not checked on another picture. It appears in a bubble next to the point the model gave, or under the capsule without one, until the user closes it, something else has to be said or the session ends. The bubble never takes the keyboard, and like every window of Cue it is in no picture.
- `note` keeps what the model has read while it scrolls or switches apps, as a request carries the current picture and at most three earlier ones. Notes live in the ledger, at most 600 characters each and 6,000 together, and every full request carries them, so they outlast the summary of a long task and a pause, and go with the task. `notes_rewrite` replaces them all with a shorter version. A note is one line and commands may follow it, but it can quote the screen: once a later line of the reply reads as prose or as a list item, nothing from there on runs. Logs hold only the length of notes and answers.
- Nothing on the screen cancels a request. Each turn takes the newest picture, asks once and runs the reply as it streams. What has changed since the picture is looked at right before each command is sent, and a refused command drops the rest of the reply. A click is checked against the window and the pixels at its point. A key is checked against the app in front, the element that has the keyboard, new windows of that app, and whether a quarter or more of the screen is different. When `open_app` brings another app to the front, the first key after it in the same reply is not compared with the screen and windows from before the app opened, only with that app being in front; later keys are compared with what that first key found. These first keys therefore go to the app without another look at the screen, even if it shows something the model did not expect on launch; password fields, secure input and blocked apps still refuse them. Any later line of that reply with a point, also an `inspect` or `answer`, ends the reply, because the point is from the picture before the app opened. An `open_app` for the app already in front excuses nothing. After three keys in a row held back because that much of the screen had changed, the task stops and says so.
- The context holds the instructions, the ledger and recent steps, the app in front and the role of the focused element, and the newest picture, plus earlier screens when it starts over. Long tasks are summarized. No Accessibility tree is sent.
- A chained request goes on from the model's last reply and uploads only its new pictures: the current screen and any `inspect` part. One context holds at most six `input_image`s; a request that would go past that starts over instead. A refused command or a wait the screen cut short keeps the chain: on the WebSocket the end of the reply is awaited for at most 150 ms, and the next request says which lines did not run. Speech, new words, a stop or a takeover leave no chain, also when the rest of the reply arrives later.
- A request that starts over, after six pictures, on a new connection, after a retry or over HTTPS, shows up to three earlier screens of the task: the last two of other apps and one other page of the app in front, oldest first, as the same JPEGs that were uploaded before. With the current screen and an `inspect` part that is at most five pictures. A screen counts as another one when at least a tenth of it differs, so quick work on one screen, such as a target grid or a game board, carries none. Screens taken while a blocked app was in front are not kept. Only the JPEG and its signature are kept, and they are dropped when the task ends or pauses and with new words.
- After a reply that brought another app to the front, the next picture waits until nothing has moved for 120 ms, at most 800 ms, so a window that is still flying in is not what the model aims at.
- After four turns in a row that only switched apps, with no other input and no note, the results tell the model so, once.
- When the screen capture fails, its own thread drops the picture and closes the gate for good. The app then ends the session and Talk, and only **Start Now** begins again.
- `inspect` adds a region cut from the original capture, because the model's overview has a long edge of 1280 pixels.
- `Steering.swift` is an experiment with `response.steer`, tested offline only. It is off and nothing in the app uses it.

## Package layout

| Target | Responsibility |
| --- | --- |
| `Sources/CueApp` | Setup (`Connect OpenAI`), menu bar, explicit start of Execute, floating capsule, and Task History UI. |
| `Sources/LiveBrain` | OpenAI Responses requests (WebSocket with HTTPS fallback), Claude Messages requests (message threads), connection warm-up, action-line parser, pre-click screen/window/pixel target checks, Accessibility password-field and secure-input checks, action ledger, and input gate. |
| `Sources/Providers` | OpenAI model verification, warm-up throttling, and OpenAI Realtime voice transcription. |
| `Sources/MacDesktop` | macOS permissions, takeover monitoring through an event tap that passes every event on unchanged, and `CGEvent` mouse/keyboard synthesis. |
| `Sources/CueCore` | Shared domain contracts (commands, desktop/window metadata, frames, events, rejections) and static hard-line policy lists (blocked app bundle IDs and the log out and lock screen key chords). |

Unit tests in `Tests/` mirror these five targets and run completely offline using fake screens, fake models, and fake input sinks. See [CONTRIBUTING.md](../CONTRIBUTING.md) and [AGENTS.md](../AGENTS.md) for development commands and safety red lines.
