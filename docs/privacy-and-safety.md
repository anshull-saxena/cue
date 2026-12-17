# Privacy, cost and safety

What SkySteer sends to OpenAI, what it keeps on your Mac, what you pay for, and what it will and will not do by itself. The [security policy](../SECURITY.md) has the threat model and how to report a vulnerability.

## Cost and privacy

- **Direct to OpenAI.** SkySteer has no backend, account, or remote telemetry. Requests go straight to `api.openai.com`, HTTP redirects are refused, and you pay OpenAI for what you use.
- **Screen and text.** While a session is open, SkySteer captures your main display locally to check targets. Each planning turn sends OpenAI one high-detail screenshot of it, your instruction, what was done so far, recent replies, the model's notes, and the identifier of the app in front, with `store` set to false. The model can also ask for part of that screen in full resolution and for the names of running apps.
- **Model checks and warm-ups.** **Check Model** sends a synthetic image, not your screen. Passing it, starting a session, opening the task field, holding the talk key, or turning on hands-free may also send a warm-up request with a synthetic image, at most once every 20 seconds per model. These can incur charges before your first task.
- **Service tier.** Model checks, warm-ups and tasks ask OpenAI for `service_tier: "fast"`, which affects what you pay. There is no setting for it. If OpenAI refuses the tier for a model, SkySteer sends its requests without it.
- **Audio.** The microphone is open only while you hold the talk key or hands-free is on. A session starts with hands-free off; once you turn it on, it stays on until you turn it off or the session ends. Audio then streams to OpenAI Realtime transcription, which is billed separately. If you have allowed the microphone, SkySteer connects to that service when a session starts and keeps a connection open until the session ends, also if you only type, so you need not wait for one when you speak. It replaces the connection after about 55 minutes, when it is lost and after your Mac has slept. Until you hold the talk key, only the name of the transcription model and the audio format go over it: no audio and nothing about your Mac. Without microphone access it does not connect at all. With your first words, just before the audio, go up to five language codes, from the languages and keyboards set up on your Mac, and the names of up to 50 open apps, as hints for the transcription. They are sent again when you hold the talk key and other apps are open, and over each new connection. A press shorter than 0.2 seconds, such as a tap or a quick shortcut, sends nothing. Hands-free has a connection of its own, which closes when you turn it off, and sends the hints as it opens. SkySteer never writes these to a file. Typed tasks need no microphone permission.
- **API key.** A pasted key that passes **Check Model** is saved in your Keychain, on this Mac only, and filled in again at the next launch. **Forget Key** removes it. It is never written anywhere else. Changing the key, model or speed ends the session. [How launch keys work](setup.md#check-model-and-gatekeeper)
- **Diagnostics.** [Task logs](setup.md#task-history-and-diagnostics) stay in `~/Library/Logs/SkySteer/` and are never uploaded. They hold timings, action names, counts, fixed reason codes and the build revision, without screenshots, audio, task text, answers or keys.
- **Recordings.** **Record Sessions for Review** in the menu bar is off until you turn it on, and then stays on, also after a restart, until you turn it off. While it is on, SkySteer saves instructions, the screenshots it sent to OpenAI, model replies, commands, notes and answers on your Mac. Recordings are never uploaded and never contain audio or keys. [What is saved and how to delete it](setup.md#session-recordings-for-review)

## Safety and limits

SkySteer can edit files, send messages and delete things, and does not ask first. Pausing cannot undo an action already sent to macOS. Stay nearby.

It blocks recognized password fields, certain apps such as script editors and password managers, and the log out and lock screen shortcuts. It clicks and types even when it cannot read the target or tell which field has the keyboard, as in apps without Accessibility support. In those apps it cannot recognize a password field unless macOS secure input is on, and may click it or type into it. Terminals are not blocked: a command typed there runs with your account's rights. A task has no limit on requests: it keeps sending paid requests to OpenAI until it ends or you stop it. Misleading instructions on screen, a misheard word, or a focus change after a check can still lead to mistakes. [Read the security policy](../SECURITY.md).

### Pre-click target checks

![Illustration of SkySteer dropping a click when a warning replaces Export PDF with Replace.](assets/target-check.gif)

*Target check illustrated.* If a warning puts **Replace** where **Export PDF** used to be, SkySteer checks the window and nearby pixels before clicking, skips the click, and looks again.
