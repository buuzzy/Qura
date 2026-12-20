<div align="center">

# Qura

**You Speak, I Act** — a native macOS real-time audiovisual desktop agent

It watches your screen, listens to you, and operates the computer directly: clicking, typing, dragging, long-pressing, moving sliders — until the task is actually done.

<p>
  <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-0ea5e9?style=flat-square&logo=apple&logoColor=white" alt="macOS 14+ Apple Silicon" />
  <img src="https://img.shields.io/badge/Live-Realtime%20Vision%20%2B%20Streaming-7c3aed?style=flat-square" alt="Realtime vision + streaming execution" />
  <img src="https://img.shields.io/badge/Model-Gemini%20Live%20%2F%20Qwen%20Omni-334155?style=flat-square" alt="Gemini Live / Qwen Omni" />
  <img src="https://img.shields.io/badge/License-Apache%202.0-475569?style=flat-square" alt="Apache-2.0" />
</p>

<p>
  <a href="README.md">简体中文</a> &nbsp;|&nbsp; <strong>English</strong>
</p>

</div>

<br />

## What it is

Qura is a voice-driven desktop agent for macOS. Once you start sharing from the floating bar, it:

1. **Keeps watching the screen** (about one frame per second) and listens to you;
2. **Acts while it watches** — no "screenshot → plan → execute" round trip; a single turn can emit several actions in sequence;
3. **Reports honestly** — every action carries an observation; a failure is reported as a failure, and a false completion claim is rejected by the host.

It is not a chatbot with a "click this for me" button bolted on. It is a **generic** desktop operator: no app-specific rules. Card games, board games, browser forms and mail clients all go through the same action and verification path.

> ⚠️ Qura really operates your computer. Sending, deleting, saving, submitting, purchasing and quitting **execute directly, with no confirmation prompt**. Use it where mistakes are acceptable, and do not start sharing on windows that contain sensitive information.

<br />

## Core capabilities

| Capability | What it means |
| :--- | :--- |
| **Realtime vision + streaming execution** | The live model (Gemini Live / Qwen Omni) continuously receives screen frames and microphone audio. One turn may contain several `desktop_act` calls; the host runs them in order and returns a result for each. The first failure, no-change or window switch cancels the rest of the chain. |
| **Precise clicks, no guessed coordinates** | Targets are named ("Play", "Send"). The host resolves them through the accessibility (AX) tree first, and only falls back to a grounding model (Holo / Qwen VL) with a screenshot when AX cannot find the target. A drag **start** must come from an accessibility control — a guessed start point can grab an unrelated control. |
| **Two brains** | For situations that need reasoning (rule-based games, hard trade-offs), the live model calls `think`; the host attaches the current screenshot, the readable text and recent actions and asks an advisor model (Gemini flash family) for the next move. |
| **Honest actions** | Every action returns `changed` / `unchanged` / `failed` / `focused` / `satisfied` / `visual`. An action that failed twice is refused the third time, and `finish_task(completed)` is rejected while the last real step failed. |
| **Generic controls** | Click, double-click, type, key press, menu, open app, wait, inspect, **drag**, **long press**, **slider**. |
| **Human takeover** | Touch the physical mouse or keyboard during an operation and the host cancels the current action and the whole queue, then tells the model to stop. |
| **Full diagnostics** | One directory per run: screenshots before and after every action, complete readable text, the model's raw messages and arguments, and the frames sent to grounding or the advisor. |

<br />

## Architecture

```mermaid
flowchart LR
  subgraph Host["macOS native host (Swift · AppKit)"]
    A[Controller<br/>session / action queue / HUD]
    B[TaskRunner<br/>locate · execute · observe]
    C[NativeTarget<br/>AX resolution]
    D[Pointer / Actions<br/>mouse path · keyboard]
    E[AXDigest<br/>readable text / delta]
    F[Screen / Audio<br/>capture · playback]
    G[Trace<br/>summary + full diagnostics]
  end
  subgraph Core["Python core (core/)"]
    H[realtime<br/>protocol adapter · prompts]
    I[engine<br/>validation · streaming queue · finish check]
    J[ground<br/>grounding requests]
  end
  subgraph Services["Model services"]
    K[(Live model<br/>Gemini Live / Qwen Omni)]
    L[(Grounding<br/>Holo / Qwen VL)]
    M[(Advisor<br/>Gemini flash)]
  end

  F -->|1 fps + mic| A --> H --> I --> K
  K -->|desktop_act / think / finish_task| I --> A --> B
  B --> C
  B --> D
  B --> E
  B -->|when AX misses| J --> L
  B -->|think| M
  B --> G
  H --> G
```

- The **host** owns the hands and eyes: capture, AX resolution, pointer paths, the action queue, observation and diagnostics.
- The **core** owns the protocol layer: prompts, tool schemas, argument validation, the streaming queue and the completion check.
- The model only supplies **intent** (what to do, on which target). Coordinates and landing points are always resolved locally.

<br />

## Quick start

### Requirements

- **macOS 14+** on Apple Silicon, running in a **native arm64 terminal** (do not build under Rosetta)
- Xcode Command Line Tools (`xcode-select --install`) and the macOS 14+ SDK
- Python 3.9+ (**no** third-party packages required)
- Your own model API keys (see below)

### Build and run

```bash
git clone https://github.com/buuzzy/qura-macos.git
cd qura-macos

bash dev.sh doctor   # environment check (reads no keys, requests no permissions)
bash dev.sh test     # 220 offline tests + native offline self-checks
bash dev.sh run      # build or reuse build/Qura.app and open it
```

| Command | Purpose |
| :--- | :--- |
| `bash dev.sh run` | Build on first use (or reuse the app at the same path) and open it; after changing only `core/`, use "Developer tools → Reload core" in the menu |
| `bash dev.sh build` | Build only when native sources or signing options changed (quit Qura first) |
| `bash dev.sh test` | Offline Python tests; on Apple Silicon also compiles the native code and runs its offline self-checks |
| `bash dev.sh doctor` | Check the environment without reading keys or requesting permissions |
| `bash dev.sh lab demo` | Offline synthetic-UI drill; uses neither the real desktop nor any key |
| `bash dev.sh lab holo\|qwen\|compare --online` | Send **synthetic images only** to the grounding services for comparison (billable) |

Optional environment variables: `QURA_PYTHON` (absolute path to Python), `QURA_SIGN_ID` (local signing identity; `-` means ad-hoc).

### First launch permissions

Grant Qura in **System Settings → Privacy & Security**:

- **Microphone** (realtime voice)
- **Accessibility** (reading controls, injecting mouse and keyboard)
- **Screen Recording** (capturing the main display)

Ad-hoc signed builds may need to be re-authorized after a rebuild.

<br />

## Model configuration

Qura is not tied to a single provider. Keys are stored by the native host in the **macOS keychain**, never in source or config files.

| Purpose | Available models | What to fill in |
| :--- | :--- | :--- |
| **Live audiovisual** (watch + listen + act) | `gemini-live-1`, `gemini-4-live`, `qwen3.8-omni-flash-realtime`, `qwen3.5-omni-plus-realtime`, `qwen3.5-omni-flash-realtime` | Gemini key, or a Bailian key + region + workspace ID |
| **Grounding fallback** (coordinates when AX misses) | Holo: `holo4-35b-a3b`, `holo4-27b`, `holo3-1-35b-a3b`; Qwen VL: `qwen3-vl-plus`, `qwen3-vl-flash` | Holo key or Bailian key |
| **Advisor** (`think`) | Gemini flash family (picks an available model automatically) | Gemini key |

Configure from the floating bar: "More → Open settings". Full details (signup, billing, regions, troubleshooting) are in **[docs/MODEL_SETUP.md](docs/MODEL_SETUP.md)** (Chinese).

<br />

## Live actions and observations

Actions the model can call through `desktop_act`:

| Action | Arguments | Notes |
| :--- | :--- | :--- |
| `click` / `double_click` | `target`, optional `nth` | Name the target; use `nth` (1-based) when several controls share a name |
| `type` | `target`, `text` | 1–300 printable characters (emails, URLs, digits, newlines); the host polls the control's own value to verify the write |
| `press` | `keys` | `enter` `tab` `escape` `backspace`, arrow keys, and `cmd+letter` (`cmd+q` is excluded) |
| `menu` | `menu` | e.g. `File>New` |
| `open_app` | `app` | Launches the app if needed, otherwise brings it to the front |
| `drag` | `target`, `destination` | The start must be an accessibility control; the end may use grounding |
| `long_press` | `target`, optional `ms` | 700 ms by default, 5000 ms at most |
| `slide` | `target`, `value` | Converts the value to a drag position from the slider range; clicks the track if the drag falls short |
| `wait` | — | Event-driven: returns as soon as the readable text really changes, up to about 8 seconds |
| `inspect` | — | Read-only; returns more complete readable text (up to about 6000 characters) |

Two more tools: `think` (ask the advisor, with the current screenshot attached) and `finish_task`.

Observation returned with every action:

| observation | Meaning | How the model should read it |
| :--- | :--- | :--- |
| `changed` | The readable text changed | The action worked |
| `focused` | Text unchanged, but focus moved into the control | It worked (e.g. clicking into a field) — **do not click again** |
| `satisfied` | The requested state already held | Success — **do not redo it** |
| `visual` | The gesture was sent, but no reading can prove the result | **Confirm from the screen** |
| `unchanged` | Nothing changed | Possibly ineffective; try another approach |
| `failed` | The action was not sent or was refused | Read the reason and try another approach |

<br />

## Diagnostics and troubleshooting

By default only a summary trace is written (`~/Library/Logs/Qura/trace.jsonl`). To explain a missed click, a misread screen or a false completion claim, enable **full diagnostics**:

```bash
touch ~/Library/Logs/Qura/diagnostics.on     # recorded on every launch; delete the file to turn it off
# or for a single run: QURA_DIAG=1 open build/Qura.app
```

Each launch writes `~/Library/Logs/Qura/sessions/<timestamp>/`:

| File | Contents |
| :--- | :--- |
| `session.json` | Model, protocol, grounding model, region, system version, pid |
| `trace.jsonl` | Full request and result for every action, the complete readable text before and after each step, target resolution (AX role and label, or the grounding screenshot and point), advisor questions and answers, and the final screen at `task.done` |
| `core.jsonl` | The system prompt, every model message with full arguments, text and transcription, every tool result sent back, and each host event with the events the core answered |
| `shots/` | The frame before and after each action, the frames sent to grounding or the advisor, and a once-per-second sample of what the model was shown |

Diagnostics are a side channel and never change behaviour.

<br />

## Tests and real runs

**Offline**: `bash dev.sh test` runs 220 Python tests plus native offline self-checks. CI (`.github/workflows/qura-mac.yml`) runs `doctor` / `test` / `lab demo` on `macos-15`. Offline tests call no model and do not prove that real desktop operation works.

**Real runs** (`gemini-4-live` with advisor `gemini-3.8-flash`; records in `docs/acceptance/`):

| Round | Task | Result |
| :--- | :--- | :--- |
| round-08 | Card game: finish the current round and win it | **Won in 137.5 s**, never clicked "play again", used no hint or auto-play |
| round-09 | Two-player mahjong: finish one game | **Won in 129.8 s**; all 15 clicks took effect out of 17 operations, 0 ineffective clicks |
| round-10 | Generic controls: type / slider / long press / drag | **All four done in 28.8 s**, verified on screen |

The failures and fixes of every round are written up in the matching `RESULTS.md`, including false completion claims, stale AX readings and grounding rate limits.

<br />

## Repository layout

```
qura-macos/
├── core/            Python core: protocol adapters, prompts, validation, streaming queue, grounding
│   ├── realtime.py    Live protocols (Gemini Bidi / Qwen Omni), prompts and tool schemas
│   ├── engine.py      Action validation, streaming queue, finish check, diagnostics records
│   ├── ground.py      Grounding model requests (Holo / Qwen VL)
│   ├── compatible.py  Compatible protocol adapter
│   └── studio.py      Local artifact operations (text / media)
├── mac/             Swift native host
│   ├── Controller.swift  Session, action queue, HUD, takeover arbitration
│   ├── TaskRunner.swift  Locate, execute, observe, advisor
│   ├── FieldEntry.swift  AX control resolution and write verification
│   ├── AXDigest.swift    Readable text and deltas
│   ├── Pointer.swift     Mouse paths, drag, long press
│   └── Trace.swift       Summary and full diagnostics
├── tests/           Offline tests (Python + MacChecks.swift)
├── tools/           Acceptance scripts (qura_live.py and friends)
├── docs/            Model setup, acceptance records and evidence
└── dev.sh           Build / test / environment check / offline drill
```

<br />

## Privacy and safety boundaries

**What leaves this Mac**:

- During live sharing, **microphone audio** and **about one main-screen frame per second** are sent continuously to the selected live service;
- A grounding request additionally sends one high-resolution main-screen JPEG to the grounding service;
- `think` sends the current screenshot to the advisor model.

Stopping the share only stops future capture; it **cannot recall what was already sent**. Hide sensitive windows and notifications before you start.

**Host-side boundaries**:

- Password and protected fields (`AXSecureTextField` / `AXProtectedContent`) are always skipped and never typed into;
- `cmd+q` (quit) and `cmd+shift+q` (log out) cannot be sent by the model;
- Keys live only in the macOS keychain and are never written to source, config or logs.

**What does not exist**: there is **no confirmation prompt** for sending, deleting, saving, submitting, purchasing or quitting. The model must verify recipient, content and time itself before acting, and must not press send when you only asked it to fill something in.

<br />

## Known limitations

- Some apps (WeChat, for example) expose no accessibility text at all, so the model can only judge targets from the screen and may miss.
- A web slider's `AXValue` may not refresh after a pointer drag, so the host cannot prove the result from readings and can only tell the model to look at the screen.
- Grounding services return 429 rate limits; the action then fails honestly.
- Once an element is dragged onto an overlay, AX may no longer resolve it; the model has to use another name or `inspect` first.
- The live model is not trained specifically for desktop operation, so complex rule-based interfaces still need the `think` advisor.

<br />

## Acknowledgments

This project is inspired by OpenAI's Skydive and by the open-source [MiniSkydive](https://github.com/MiG-NJU/MiniSkydive) in the direction of realtime audiovisual, streaming desktop operation.

<br />

## License

Released under the [Apache-2.0 License](LICENSE).
