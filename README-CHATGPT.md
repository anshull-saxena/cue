# Open Voice Cursor with ChatGPT and Local Whisper

This fork adds two things to [Open Voice Cursor](README.md):

- **ChatGPT Subscription**, a provider that runs tasks on your own ChatGPT plan through OpenAI's official [Sign in with ChatGPT](https://developers.openai.com/siwc/token-sharing-open-source) for open-source apps. No API key and no API bill.
- **Local Whisper**, speech recognition on your Mac. No key, and no sound leaves the Mac.

OpenAI with an API key, Claude and a local model work as before.

## Start

1. Run `Scripts/install-chatgpt.sh`. See [INSTALL.md](INSTALL.md).
2. In **Connect a Model** choose **ChatGPT Subscription**, then **Sign in with ChatGPT**. Your browser opens; when you are done, the app comes back by itself.
3. Pick a model and press **Check Model**. This sends one made-up picture, never your screen, and uses a little of your plan. It is not needed again for the same account and model.
4. Under **Speech** press **Download** (574 MB, once).
5. Allow Screen Recording, Accessibility and Microphone.
6. Press **Start Now**, move the mouse once, hold **Right Command** and say what to do. Press it twice for hands-free. **Esc** stops the input at once.

## What goes where

| | Goes to | Paid by |
|---|---|---|
| Screenshots and the words of your task | `api.openai.com`, while a task runs | Your ChatGPT plan |
| What you say | Stays on this Mac | Nothing |
| Sign-in tokens | Your login Keychain | |

The app never falls back to an API key on this provider, also when the plan is used up. It then stops and says so.

## Limits

- Using a plan in other apps is a preview of OpenAI. OpenAI decides which accounts, plans, regions and workspaces may use it, and which models they get.
- The usage counts toward your normal ChatGPT limits. On Plus the five-hour limit is shared with your other ChatGPT apps. [Manage usage](https://chatgpt.com/settings/usage) shows it and can limit each app.
- OpenAI offers apps no way to read what is left of a plan, so the app shows none. **Task History** counts tokens and shows no dollars for these tasks.
- The catalog does not say which models can see pictures or which efforts they take. **Check Model** finds out the first; for a model the app does not know it offers `low`, `medium` and `high`.
- OpenAI's hosted tools, such as computer use, cannot be used on a plan. The app does not need them: it has its own commands.

More: [ARCHITECTURE.md](ARCHITECTURE.md) · [PERFORMANCE.md](PERFORMANCE.md) · [TROUBLESHOOTING.md](TROUBLESHOOTING.md)
