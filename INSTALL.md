# Install

## What you need

- A Mac with Apple Silicon and macOS 14 or later. The recommended speech model takes about 810 MB of memory while a session runs. It has been tried on 24 GB only; with less than 8 GB the app suggests a smaller one.
- About 1 GB of free space: 574 MB for the speech model and the rest for building.
- To build: Xcode, or Command Line Tools that can build SwiftUI (those of macOS 27 cannot). Also `cmake`, which the script installs with Homebrew if it is missing.
- A ChatGPT account whose plan may be used in other apps.

## Install

```sh
git clone --branch feat/chatgpt-oauth-local-whisper https://github.com/anshull-saxena/open-voice-cursor.git
cd open-voice-cursor
Scripts/install-chatgpt.sh
```

This builds the app and the speech helper and installs `~/Applications/Open Voice Cursor ChatGPT.app`. It has an identity of its own, so a released Open Voice Cursor in `/Applications` stays as it is, with its own permissions, keys and settings. Do not run both at once: both listen for the talk key.

Then follow the steps in [README-CHATGPT.md](README-CHATGPT.md#start).

## Update

```sh
Scripts/update-chatgpt.sh
```

It stops if the checkout has local changes. The version before stays beside the app as `Open Voice Cursor ChatGPT (previous).app`; to go back, delete the new one and rename it.

## Keep the permissions over an update

Without a certificate the app is signed ad hoc. macOS then sees each build as another app: after an update it asks for the permissions again, and once for the Keychain. A certificate of your own avoids that:

1. Open Keychain Access, choose **Certificate Assistant > Create a Certificate**.
2. Name it `SkySteer Local Development`, with type **Code Signing**.
3. Run `Scripts/install-chatgpt.sh` again. The script finds it by name.

If the switches in System Settings are on and the app still asks, remove it from the list there with the minus button and allow it again.

## Remove

Choose **Sign Out** in Settings and quit the app. Then delete:

- `~/Applications/Open Voice Cursor ChatGPT.app`, and the `(previous)` one
- `~/Library/Application Support/Open Voice Cursor`, the speech models
- `~/Library/Logs/SkySteer`, which a released Open Voice Cursor uses as well
- the Keychain items named `Open Voice Cursor …` of `io.github.anshull-saxena.open-voice-cursor-chatgpt`
