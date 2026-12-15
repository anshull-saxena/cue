# Architecture and Task Flow

SkySteer is a single native Swift macOS menu-bar app built around `LiveBrain`, OpenAI Responses tasks, and OpenAI Realtime voice transcription. It uses Apple frameworks and the Swift standard library only, with no third-party Swift packages, no CLI, and no offline demo product.

## How a task runs

```mermaid
flowchart TD
    T["Type a Task"] --> C["Task and recent context"]
    V["Talk"] -->|audio| R["OpenAI realtime transcription"]
    R -->|text| C
    M["Main display"] -->|local frames| F["ScreenCaptureKit"]
    F -->|one screenshot per turn| P["OpenAI Responses API"]
    C --> P
    P -->|streamed text| L["Parse one action line"]
    L --> G["Check target and local policy"]
    F -->|latest pixels| G
    G -->|rejected| C
    G -->|Rehearsal| H["Ghost preview"]
    G -->|Execute| A["Request approval when required"]
    A -->|permitted| B["Check task is still active"]
    S["Stop or takeover"] -->|cancel| B
    B -->|active| E["macOS input"]
    E --> M
```

### Streaming and pre-click verification

- `LiveBrain` reads complete action lines as they stream from the OpenAI Responses API. Turns within one task share a WebSocket and send only what is new, falling back to HTTPS when the WebSocket path is unavailable.
- SkySteer can begin checking one parsed action against the latest local ScreenCaptureKit frame while the model is still streaming the next line.
- Before clicking, SkySteer compares the window at the target coordinates and the pixels around the proposed click with what the model saw. If the window changed or enough pixels differ, it drops the click and the rest of that response so the next turn can re-read the screen.
- Stop, mode switches, takeover, and new tasks invalidate pending input, including late callbacks and canceled approvals.

## Package layout

| Target | Responsibility |
| --- | --- |
| `Sources/SkySteerApp` | Setup (`Connect OpenAI`), menu bar, Rehearsal/Execute mode switching, ghost previews, approval panel, and Task History UI. |
| `Sources/LiveBrain` | OpenAI Responses requests, WebSocket and HTTPS fallback, connection warm-up, action-line parser, pre-click screen/window/pixel target checks, Accessibility password-field and secure-input checks, high-risk approval triggers, and input gate. |
| `Sources/Providers` | OpenAI model verification, warm-up throttling, and OpenAI Realtime voice transcription. |
| `Sources/MacDesktop` | macOS permissions, listen-only takeover monitoring, and `CGEvent` mouse/keyboard synthesis. |
| `Sources/SkySteerCore` | Shared domain contracts (commands, desktop/window metadata, frames, events, rejections) and static hard-line policy lists (blocked app bundle IDs and allowed modifier key chords). |

Unit tests in `Tests/` mirror these five targets and run completely offline using fake screens, fake models, and fake input sinks. See [CONTRIBUTING.md](../CONTRIBUTING.md) and [AGENTS.md](../AGENTS.md) for development commands and safety red lines.
