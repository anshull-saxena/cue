# SkySteer

Speak or type a task and watch SkySteer work through it on your Mac, one action at a time.

SkySteer lives in the menu bar. Try **“Click File in the menu bar.”** In Rehearsal, a ghost cursor shows you where the click would land. The menu stays closed.

## Your first 60 seconds after building

Use a Mac running macOS 14 or later with Swift 5.9 or newer. If you need the Command Line Tools, run `xcode-select --install` first. For a task, you'll need your own OpenAI API key with billing and access to an image-capable model. The default is `gpt-6.1-terra`.

From the root of the current SkySteer trial checkout, run this in Terminal.

```sh
Scripts/try.sh
```

This builds, signs locally, verifies and opens `dist/try/SkySteer.app`. If SkySteer is running, choose **Quit SkySteer** yourself and retry. Look for the cursor icon in the menu bar. There is no Dock icon.

1. **Connect OpenAI** from the welcome screen or open **Settings…** from the cursor icon. Paste your key into **API key** yourself. Choose **Check Model** and look for **Can see and point**. The check uses a synthetic image and may incur API charges.
2. **Start Rehearsal** with only **Screen Recording** enabled. Hide private windows and notifications first. Rehearsal sends screenshots of your main display to OpenAI during tasks. It sends no mouse or keyboard input to macOS.
3. Close Settings. Bring a blank TextEdit document to the front on your main display. Check for **REHEARSAL**, choose **Type a Task** from the cursor icon, enter `Click File in the menu bar.` and press **Send**. Look for the preview near File.
4. Choose **Settings… → End Session** to stop capture. **Stop** interrupts a task but leaves the session open.

### Install with your AI agent

Paste this into a coding agent with access to the checked-out project. Keep your key out of chat.

```text
In this SkySteer trial checkout, check macOS and Swift first. Read
Scripts/try.sh and Scripts/package.sh. Stop if this is an old checkout,
SkySteer is running, or the output would replace an existing app.
Build only with Scripts/package.sh --skip-cli --out "$PWD/dist/try"
using ad-hoc signing and no OpenAI key in the build environment.
Report the verified app path and explain how I can open it and try
Rehearsal. Do not launch anything, request or read keys, grant
permissions, change security settings, or enable Execute.
```

### When you want real input

In the floating panel choose **Execute… → Turn On Execute**. Grant **Accessibility** and **Input Monitoring** to SkySteer. Move the mouse once before sending a task so the monitor can see you. Start in a disposable document. To try voice, choose **Talk** and grant **Microphone**. Use **Stop Talking** when finished.

To interrupt, use **Stop**. In Execute, moving the mouse or pressing **Esc twice within 600 ms** can also pause the task. If an approval panel is open, choose **Deny** to refuse. **Resume** resubmits the last task and can repeat steps. Choose **Back to Rehearsal** to return to previews.

### If a permission looks stuck

Open **System Settings → Privacy & Security**. Check the entry for the SkySteer copy you built. After a rebuild, you may need to remove a stale entry and add that copy again. If macOS requests a restart, quit and reopen SkySteer, then check the permission again.

| Permission | Symptom | What to do |
| --- | --- | --- |
| Screen Recording (Screen & System Audio Recording on some Macs) | Rehearsal cannot start | Allow SkySteer to capture the display, then retry Start Rehearsal. |
| Accessibility | Execute stays off | Enable SkySteer in Accessibility, then retry Execute. |
| Input Monitoring | Execute cannot detect takeover | Enable SkySteer here too. After reopening, move the mouse before the first task. |
| Microphone | Talk cannot start | Allow SkySteer, check the selected sound input, or use Type a Task. |

If **Check Model** fails, check billing, model access and the key in the app. The trial script deliberately ignores any shell key. If macOS blocks a copied app, build from a checkout you trust on your own Mac. Keep Gatekeeper enabled.
