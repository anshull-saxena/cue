# Setup, Permissions, and Troubleshooting

This guide covers everyday controls, keeping macOS permissions across rebuilds, troubleshooting permission or model-check errors, and exporting single-task diagnostics. For installation and your first task, see [Quickstart](../README.md#quickstart). If no window appears after a rebuild, or voice fails although **Check Model** passed, see [Known limits](../README.md#known-limits).

## Everyday controls

- **Start another task:** Choose **Type a Task** from the floating panel or the menu-bar cursor icon, or reopen SkySteer from Finder or Spotlight. When connected, idle, and with hands-free off, reopening SkySteer jumps straight to the task field.
- **Close the input field without losing text:** Press **Esc** to close the task field while keeping your draft.
- **Settings and session lifecycle:** **Settings…** stays in the menu-bar cursor menu. Choose **End Session** on the capsule or in **Settings…** to stop screen capture. The capsule stays, with **Start Execute** to begin again. **Stop** interrupts an active task while keeping the session open.
- **Pause, continue, stop:** See [Voice and control](../README.md#voice-and-control) for what each control ends and what it keeps.

## Execute speed

Set **Execute Speed** in **Settings…** to choose how much the model reasons during tasks. The setting changes one request field, `reasoning.effort`.

- **Standard** is the default and sends `low`.
- **Quick** sends `none`, so the model skips reasoning. It may make more mistakes on complex tasks, and some models don’t support it. If that happens, go back to **Standard**.

Only tasks use this setting. **Check Model** and warm-up requests always send `low`, so passing **Check Model** does not show that a model supports **Quick**. The service tier, screenshot quality, context, and every safety check stay the same.

Switching ends a running session, so choose **Start Execute** again. If **Check Model** already passed for the same key and model, the result still counts. Changing the model name or quitting SkySteer returns to **Standard**.

## Keeping permissions across rebuilds

Quickstart passes `CODESIGN_IDENTITY=-` (ad-hoc signing) so local builds do not automatically sign with an existing `Apple Development` or `Developer ID Application` certificate in your keychain (such as a work or company certificate). Because ad-hoc signing changes the bundle’s code hash on every rebuild, macOS may ask for Privacy & Security permissions again after you rebuild.

If you want macOS to keep permissions across rebuilds without touching a company certificate, create a personal local self-signed Code Signing certificate and pass it explicitly:

1. Open **Keychain Access → Certificate Assistant → Create a Certificate…**.
2. Set **Name** to `SkySteer Local Development`.
3. Set **Identity Type** to **Self Signed Root** and **Certificate Type** to **Code Signing**.
4. Build and launch with:

```sh
CODESIGN_IDENTITY="SkySteer Local Development" Scripts/try.sh
```

- When switching from ad-hoc signing to a certificate for the first time, remove the old SkySteer entry in **System Settings → Privacy & Security** and grant permissions once more. Subsequent rebuilds with that certificate keep them.
- Note: if you run `Scripts/try.sh` or `Scripts/package.sh` with `CODESIGN_IDENTITY` unset, packaging auto-detects the first valid **SkySteer Local Development**, **Apple Development**, or **Developer ID Application** certificate in your keychain before falling back to ad-hoc signing (`-`). Keep `CODESIGN_IDENTITY=-` (or your personal `SkySteer Local Development` name) when you do not want auto-detection.

## Troubleshooting permissions

Open **System Settings → Privacy & Security** and check the entry for the SkySteer bundle you built (for `Scripts/try.sh`, that is `dist/try/SkySteer.app`). If macOS asks for a restart, quit and reopen SkySteer, then check the permission again.

| Permission | Symptom | What to do |
| --- | --- | --- |
| **Screen Recording** *(Screen & System Audio Recording on some Macs)* | Execute cannot start | Allow SkySteer to capture the display, then retry **Start Execute**. If it is already enabled, quit and reopen SkySteer. |
| **Accessibility** | Execute cannot start | Enable SkySteer in **Accessibility**, then retry **Start Execute**. |
| **Input Monitoring** | Execute cannot start, or a task stops because input monitoring was lost | Enable SkySteer in **Input Monitoring**. After **Start Execute**, move the mouse or press a key once before the first task. |
| **Microphone** | Holding the talk key or hands-free does nothing | Allow SkySteer in **Microphone**, check the selected sound input, or use **Type a Task**. |

Turning one of the first three off ends Execute. Turning it on again does not start it: choose **Start Execute**.

## Check Model and Gatekeeper

`Scripts/try.sh` ignores your shell’s `OPENAI_API_KEY`. If you launch SkySteer another way and it inherits that variable, SkySteer can use it when the key field is empty. **Forget Key** ends the session, clears the pasted key and removes it from the Keychain, where SkySteer saves a key once it passes **Check Model**. To remove an inherited key, quit and reopen the app without that variable.

- **Check Model fails:** Verify OpenAI billing, access to the selected image-capable model (default `gpt-6.1-terra`), and the key pasted in the app. If your account does not have access to the default model, open **Connect OpenAI** in **Settings…** and enter another image-capable OpenAI model.
- **macOS blocks a copied app:** Build from a checkout you trust on your own Mac instead of copying an unsigned or ad-hoc bundle from elsewhere. Keep Gatekeeper enabled.

## Task History and diagnostics

Choose **Task History…** from the menu-bar cursor icon to inspect recent tasks. Each row shows the date, duration, time to first real input, and how the task ended. Open a row to inspect its step timeline. Tasks from older versions may still show previews and approvals.

To report a slow or failed task, choose **Export This Task…** and attach the exported file yourself. The export contains that single task only.

Local trace logs live in `~/Library/Logs/SkySteer/` and are never uploaded. They record timings, action names, counts, fixed reason codes, and the packaged build revision only — never API keys, screenshots, audio, transcripts, or task text.

### Session recordings for review

To review what a task saw and did, turn on **Record Sessions for Review** in the menu bar. It is off by default, stays on across restarts once you turn it on, until you turn it off, and never uploads anything. While it is on, a small red dot marks the cloud icon on the capsule during a session. Turning it on affects only subsequent sessions or tasks; turning it off lets events already queued finish writing and records nothing new after that.

- **Location and permissions:** Each recorded session creates a `0700` folder at `~/Library/Logs/SkySteer/recordings/<session>/` with `0600` files.
- **What is saved:** `meta.json` (build revision, model, and matching trace filename), `events.jsonl` (typed or final spoken instructions, mid-task additions, requests, raw `model_reply` entries with every received line in `lines`/`text`, `processed_lines`, `stream_complete`, and optional `cancelled`/`failure`, `line_rejected` entries, commands with full arguments and outcomes, notes, answers, `ask_user` questions and replies, and task outcomes), and the exact JPEG bytes uploaded on each request (plus any full-resolution `inspect` crop). Audio, API keys, request headers, and environment variables are never recorded.
- **Passwords:** Even when typing into a password field is refused, the attempted text stays in `command.args.text` and `model_reply`, and any password you speak or type yourself stays in the recorded instruction text. Do not enter or speak passwords while recording is on.
- **Disk space:** Roughly 170 KB per model request (one JPEG per request), plus a small JSONL log.
- **How to delete:** Choose **Show Recordings in Finder** from the menu bar and delete individual session folders or the entire `recordings` folder.

## Building with an AI coding agent

If you want a coding agent to build `dist/try/SkySteer.app` without launching it or touching keys or permissions, use the pasteable prompt in [Quickstart](../README.md#quickstart) or have the agent follow [AGENTS.md](../AGENTS.md#when-someone-asks-you-to-install).
