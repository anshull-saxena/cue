# Install

## What you need

- A Mac with Apple Silicon and macOS 14 or later. The recommended speech model takes about 810 MB of memory while a session runs. It has been tried on 24 GB only; with less than 8 GB the app suggests a smaller one.
- About 1 GB of free space: 574 MB for the speech model and the rest for building.
- To build: Xcode, or Command Line Tools that can build SwiftUI (those of macOS 27 cannot). Also `cmake`, which the script installs with Homebrew if it is missing.
- A ChatGPT account whose plan may be used in other apps.

## Install

```sh
git clone https://github.com/anshull-saxena/cue.git
cd cue
Scripts/install.sh
```

This builds the app and the speech helper and installs `~/Applications/Cue.app`. Your keys, settings and permissions belong to this app alone.

Then follow the steps in [README-CHATGPT.md](README-CHATGPT.md#start).

## Update

```sh
Scripts/update.sh
```

It stops if the checkout has local changes. The version before stays beside the app as `Cue (previous).app`; to go back, delete the new one and rename it.

## Keep the permissions over an update

Without a certificate the app is signed ad hoc. macOS then sees each build as another app: after an update it asks for the permissions again, and once for the Keychain. A certificate of your own avoids that:

```sh
Scripts/keep-permissions.sh
```

Run it once. It makes a certificate in your login keychain, trusted for signing code only, installs Cue with it, and removes the permissions of earlier builds. macOS asks for your password or Touch ID to trust it, and for the permissions one last time. Or do it by hand:

1. Open Keychain Access, choose **Certificate Assistant > Create a Certificate**.
2. Name it `Cue Local Development`, with type **Code Signing**.
3. Run `Scripts/install.sh` again. The script finds it by name.

If the switches in System Settings are on and the app still asks, remove it from the list there with the minus button and allow it again.

## Remove

Choose **Sign Out** in Settings and quit the app. Then delete:

- `~/Applications/Cue.app`, and the `(previous)` one
- `~/Library/Application Support/Cue`, the speech models
- `~/Library/Logs/Cue`, the task history
- the Keychain items named `Cue …` of `io.github.anshull-saxena.cue`
