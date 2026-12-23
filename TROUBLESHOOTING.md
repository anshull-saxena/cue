# Troubleshooting

## Signing in

**The browser says the page cannot be reached at 127.0.0.1.** The sign-in was cancelled or took longer than ten minutes. Press **Sign in with ChatGPT** again. A proxy or security app that blocks `127.0.0.1` has the same effect.

**"That was a different ChatGPT account."** The browser is signed in to another account than last time. Choose the right one there, or **Use Another Account** in the app.

**"Plan use not allowed."** You signed in without allowing the use of your plan. Press **Allow Plan Use**.

**"This ChatGPT account or plan cannot be used in other apps."** or **"ChatGPT did not allow this request"** This is decided by OpenAI for the account, region or workspace. The app cannot change it.

**"Your ChatGPT session has ended."** The access was revoked, or not used for 30 days. Sign in again; the model stays chosen.

**macOS asks for your login password for the Keychain.** The app was rebuilt without a certificate. Choose **Always Allow**, or see [INSTALL.md](INSTALL.md#keep-the-permissions-over-an-update).

## Tasks

**"Your ChatGPT plan has reached its usage limit for now."** See [your usage](https://chatgpt.com/settings/usage). Nothing was billed elsewhere. The app does not know when the limit ends.

**Check Model fails with a vision error.** The model cannot see pictures or did not hit the test mark. Choose another one.

**No model in the list.** Press the round arrow. If it stays empty, the account has none that apps may use.

**Slow.** Choose a faster model and the effort `low`. Task History shows the times under **Show Steps**.

## Speech

**Nothing happens when I hold Right Command.** Press **Start Now** first and move the mouse once. Check that **Speech** says that Whisper is ready and that Accessibility and Microphone are allowed. Quit any other Open Voice Cursor.

**"No words heard."** Look which microphone is chosen under **Speech**. Set **Voice pickup** to high for a quiet voice.

**Hands-free starts by itself.** Set **Voice pickup** to low, or use the talk key.

**Hindi comes out as Urdu or in the wrong script.** Set **Languages** to **English and Hindi**.

**Words are wrong.** Set **Speed** to **Accurate**, which takes about half a second longer.

**"The speech model could not be read."** Press **Delete Model**, then **Download**.

**"This build has no speech helper."** `cmake` was missing when it was built. Run `Scripts/install-chatgpt.sh`.

## Building

**`SwiftUIMacros` not found.** The Command Line Tools cannot build SwiftUI. Install Xcode; the scripts use it by themselves, without `xcode-select`.

## Logs

`~/Library/Logs/SkySteer` holds times, command names and fixed reasons, never tokens, screenshots, sound or words. Do not share a session recording if you turned that on: it holds pictures of your screen.
