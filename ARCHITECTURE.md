# ChatGPT and Local Whisper: Architecture

This covers signing in and local speech. How a task runs, what is checked before a click and how speech holds a task is in [docs/architecture.md](docs/architecture.md).

```mermaid
flowchart LR
    Mic["Microphone, 24 kHz"] --> V["VoiceInput"]
    V <-->|"the messages of the realtime service"| L["LocalTranscriptionSocket"]
    L <-->|"private pipes, 16 kHz"| H["whisper-helper: whisper.cpp, Metal"]
    V -->|whole sentences| B["LiveBrain"]
    K["Keychain"] <--> S["ChatGPTSession"]
    S -->|fresh token| B
    B <-->|"WebSocket, or HTTPS and SSE"| O["api.openai.com/v1/responses"]
    B --> E["Checks and macOS input"]
```

## Sign-in

`Sources/Providers/ChatGPT`. Everything is from OpenAI's [documentation for open-source apps](https://developers.openai.com/siwc/token-sharing-open-source), read on 23 December 2026.

1. `LoopbackListener` listens on `127.0.0.1` on a port macOS picks, only while a sign-in is under way.
2. `ChatGPTAttempt` makes a new state, nonce and PKCE verifier and opens `auth.openai.com` in the browser. The first time it uses the documented entry `dynamic_agent_client`, and OpenAI issues this installation a client ID of its own. Later sign-ins use that one. There is no client secret.
3. The answer is accepted only with the right state. One without it is refused and the wait goes on, so another page cannot end a sign-in.
4. The code is exchanged with the verifier. `IDToken` checks the signature against OpenAI's published keys (RS256 only), issuer, audience, times, nonce and access-token hash.
5. The plan is used only if `chatgpt.tokens.use.direct` was really granted.

`ChatGPTSession` is an actor and the only one that touches the tokens.

- A token is renewed five minutes before it expires, or once when the server refuses it. All requests that need a new one wait for the same renewal.
- Each refresh token works once. The new one is saved before anything else happens, and a cancelled request does not cancel the renewal.
- A refusal that is final ends the session and asks to sign in again. An outage does not.
- Signing out forgets the tokens first and then revokes them at OpenAI. The client ID and the host ID (a random UUID) stay, as OpenAI asks, so the same account can come back.
- Another account registers anew. The session of the one before is revoked.

The Keychain item is readable only while the Mac is unlocked, is never synced, and belongs to the identity of the app. The account ID, the chosen model and whether it passed its check are in the settings of the app; no token is.

## Requests on a plan

`ModelProvider.chatGPT` speaks the same Responses format as the OpenAI provider, with the same prompt, commands and checks. What differs:

- `store: false` and `stream: true`; no `service_tier`, `max_output_tokens` or anything else the preview leaves out.
- No warm-up requests. Opening the connection carries no content.
- `PlanRequest` takes a fresh token for each request. It repeats once with a new token after a refusal and up to twice after a `503`, and never once some of the reply is there.
- Tasks go over HTTPS, with the whole context each time. OpenAI documents continuation on a plan but no address for it, and the one of the Responses API refused it in every session. `PlanResponsesSocket` stays for the day it does not. An empty `HEAD` without a key opens the connection ahead of the first request, and at most one earlier screen goes along.
- `ProviderConfig` drops any API key for this provider, and the app does not read one from the Keychain. There is no path from here to a paid key.

A change of the account ends the session, which stops the task, voids pending input and releases a held mouse button.

## Speech

`VoiceInput` has rules for holding, ordering, correcting and losing speech that took long to get right. So Whisper does not replace them: `LocalTranscriptionSocket` takes the place of the network connection and answers in the same messages.

- `Resampler` turns 24 kHz into 16 kHz with a filter, so sounds above 8 kHz do not come back as false ones.
- With the talk key the release ends a sentence. Hands-free, Silero VAD judges 32 ms at a time: about 130 ms of speech start a sentence and hold the task, 0.8 seconds of quiet end it, and the half second before is kept so the first syllable is whole.
- Silero also looks at every sentence before Whisper does. Without speech in it Whisper is not asked, because it would make words up.
- The languages chosen in Settings limit what Whisper picks from. This keeps Hindi from being taken for Urdu. The names of open apps go along as a hint. Neither leaves the Mac.

`WhisperEngine` runs `whisper-helper` (`Helper/whisper-helper.cpp`), a process of its own with whisper.cpp built in:

- It is reached only over the pipes it is started with: no port, no socket, no file. It gets an empty environment.
- It ends when its input closes, also when the app crashes. One that hangs is killed.
- It starts with a session, stays loaded between sentences, and ends two minutes after the last session.
- A crash loses the sentence under way, which pauses the task. The next one starts a new helper.

Sound is in memory only and is never written or logged.

### Why whisper.cpp

| | For | Against |
|---|---|---|
| **whisper.cpp** | Metal, one static helper of 7 MB, quantized models with published checksums, voice detector included | Needs cmake to build |
| WhisperKit | Native Swift, Neural Engine | An external Swift package, which this project does not take; the first start compiles the model |
| MLX Whisper | Fast on the GPU | Needs a Python installation to be shipped or managed |

whisper.cpp was measured here, see [PERFORMANCE.md](PERFORMANCE.md). The other two were ruled out on these grounds and not measured.

## Tests

All offline: `ChatGPTSignInTests` (a made-up OpenAI with real RSA signatures), `ChatGPTPlanTests`, `ChatGPTTaskTests`, `LocalSpeechTests` (a fake engine, and scripts in place of the helper) and `ChatGPTAppTests`. `testRealWhisper` runs the real helper when `CUE_WHISPER_HELPER`, `_MODEL`, `_VAD` and `_PCM` name files.
