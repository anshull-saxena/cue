# Changelog

All notable changes to this project will be documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- The first version under the name Cue, with a mark, an icon and a look of its own: setup as one ruled page that says what is left to do, a capsule that grows out of the notch like an island and floats on screens without one, and task history as a ledger. Funnel Display, Funnel Sans and DM Mono come with the app.
- **ChatGPT Subscription**: tasks run on your ChatGPT plan through OpenAI's Sign in with ChatGPT for open-source apps, without an API key.
- **Local Whisper**: speech is recognized on this Mac, with a choice of model, languages, microphone, voice pickup and speed.
- **OpenAI** and **Claude** with your own API key, and an experimental **Local model**.
- With Local Whisper, Cue works while you speak instead of after: words join the running task, likely next steps are made ready and run the moment you say them, and websites open directly. The island shows what is being done, never a transcript.
- Hold a key to talk or press it twice for hands-free, type a task, correct it while it runs, and stop it with **Esc**.
- **Task History** with times, tokens and estimated costs, and an off-by-default recording of sessions for review.
- `Scripts/install.sh` and `Scripts/update.sh`.
- `Scripts/keep-permissions.sh`, run once, so that macOS keeps the permissions over updates.

- Cue learns the usual words for scrolling, opening apps and websites, volume, play, pause and next song, shortcuts, and clicking something by its name from the model, with one extra request for each app you use. Then it follows them without a request, also several in a row while you speak.
- `media`: play or pause, next and previous track, whichever app plays.
- `click_each`: things that come up one at a time and look the same are clicked one after the other without a new look by the model for each.

### Changed

- Asked to play a song on the screen, Cue is told to play it in the app instead of asking for an audio file.
- When ChatGPT says in the browser that Cue is only for members of a workspace, **Use Another Account** is offered at once. It connects the account you are using now as a new one.
- Sessions start faster, and the first spoken sentence is recognized as fast as the ones after it. See [PERFORMANCE.md](PERFORMANCE.md).
- The island follows the screen: from the edge with a wide notch, a small pill around the camera on newer screens. It opens and closes at the full frame rate, and Settings unfolds from it.
- With Local Whisper the words are usually ready when the talk key is let go of.
- New words no longer wait for the answer to the ones before: up to two requests go ahead of it.
- Answers and labels come up in a cloud that swells out of what they are about. It stands over the marks and avoids covering them.
- New words replace the marks made for earlier ones, and marks go with their answer.
- “Set the volume to 40” sets the sound of the Mac at once, without its menu.
- Half a Hindi letter at the end of a part no longer reaches the model as a broken character.
- Cue draws on the screen: it highlights, underlines or circles the exact words, and points at things with an arrow and a few words.
- A shelf for screenshots, selections and text on their way into another app. Nothing is saved to a folder, and the clipboard is given back.
- An answer that is ready before the talk key is let go of is shown. It used to be lost.
- “Log this” writes what you say to your notes, a file on your Mac: **Show Notes** in the menu.
- Typing, keys and opening something are shown too, with a soft outline. It runs from the pointer to a window that comes up.
- The pointer glides to what it clicks with a light around it, a click shows a ring, and scrolling is smooth.
- On a ChatGPT plan tasks start without first trying a connection that OpenAI refuses, and send fewer old screenshots.
- The look at the result after a task no longer sends the earlier pictures again.

### Fixed

- **Stop** while a session is still opening keeps it from running.
- **Task History** no longer crashes on a damaged log line, and keeps what a task used when it is paused.
- The island jumped down and to the side while it moved.
- The capsule gives up the keyboard when you click elsewhere with nothing typed.
