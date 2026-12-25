# The planner

Kestrel can run on any model its owner already pays for. The phone listens, looks and checks by itself. The model only writes plans.

```mermaid
flowchart LR
    Mic[Microphone] --> Ears[LocalEars<br/>speech on this iPhone]
    Ears --> Call[PlanCall]
    Call -->|"open Maps", go home| Hands
    Call -->|asked before| Routes[RouteMemory]
    Routes --> Hands[PlanExecutor<br/>find, act, check]
    Call --> Line[ModelLine<br/>chosen AI, then backup]
    Line --> Plan[Plan, one JSON line per step]
    Plan --> Hands
    Hands --> Phone[Local link: taps, keys, apps]
    Phone --> Screen[Picture, text on it, controls]
    Screen --> Hands
    Hands -->|a surprise, or look| Call
```

## Why plans

A tap takes a few hundredths of a second. A model takes a second or more. With one step per answer, nearly all of a request is waiting. Here one answer covers every page the model already knows, and steps start while the rest is still being written. The model is asked again only when the screen isn't what the plan expected.

A plan is plain text, one JSON object to a line (`PlanStep`, `PlanPrompt`). No service's tool calls are needed, so anything that streams text can plan.

## What keeps it honest

- A place on the picture counts only while that part of the screen still looks the same. After that, a step has to find its words. Two matches without a clear place are refused.
- A switch is read first and left alone if it is already right. If its state can't be read, the plan stops.
- A step that was sent is never sent again. If its check fails, the model is told it was sent but not confirmed.
- A request has no fixed number of steps. It ends when at least twelve answers in a row and a minute changed nothing, when there is no picture for 20 seconds, or after 400 answers.
- “Done” needs a check that came true or a screen that changed. An answer needs a picture from after the last step.
- Only routes that start by opening an app, find everything by words and were checked at every step are remembered. Typed text never is. Two failures in a row forget a route.

## Services

| Service | Pays | Needs |
| --- | --- | --- |
| ChatGPT plan | Your subscription | [Sign in with ChatGPT](https://developers.openai.com/siwc/token-sharing-open-source/sign-in), OpenAI's way for open source apps |
| Your Mac | Whatever Claude Code, Codex or Antigravity is signed in to | The bridge below, on the same Wi-Fi or [from anywhere](#from-anywhere) |
| OpenAI, Claude, Gemini, OpenRouter | Your API account | A key |
| Other server | Nobody, or its owner | An address that speaks OpenAI's chat completions |

There is no direct Claude subscription sign-in. Anthropic doesn't offer one to other apps, so a Claude plan works through Claude Code on your Mac.

A backup takes over when the first service is out of allowance or can't be reached, and only before any step of the plan arrived.

## The bridge

```
node Bridge/mac.mjs --copy
```

Then open Your AI → Your Mac on the iPhone and paste. The link holds a key: treat it like a password. To pair again with a new one, delete `~/Library/Application Support/Mobile Dive/bridge.json` and restart the bridge.

Each question and answer is sealed with that key (ChaCha20-Poly1305) and good once. Claude Code runs without tools, settings or saved sessions. The bridge uses the newest Codex on the Mac, including the one inside the ChatGPT app, because an old one isn't told about new models. Codex runs with its shell, web search, code runner, other agents and MCP servers off, read-only, and every permission request refused. Codex still reads your global `AGENTS.md`, because it has no switch for that, and is told to ignore it.

**Several accounts.** Your AI lists every Codex, Claude Code and Antigravity sign-in the bridge finds and marks the one in use. Pick another there. `node Bridge/accounts.mjs` lists them on the Mac, and `node Bridge/accounts.mjs add codex work` signs in to one more (also `claude` and `antigravity`, with any name). The iPhone gets their names, email addresses and plans, never a token or a folder. An account that has signed out gives an error and is never swapped for another.

### From anywhere

```
brew install tailscale
bash Tools/anywhere.sh
```

This opens an internet address for the bridge with [Tailscale Funnel](https://tailscale.com/kb/1223/funnel) and keeps the bridge running. The first time, it prints a link to sign in, and perhaps one to allow Funnel. The iPhone doesn't need Tailscale. It can use one VPN at a time and Kestrel needs it.

A paired iPhone learns the address the next time it reaches the bridge on Wi-Fi. A new link holds it already. The app tries the Wi-Fi first and the internet up to a second later. `bash Tools/anywhere.sh off` closes the address, `status` shows it.

- Anyone can knock at that address, and its name appears in public certificate logs. Without the key they get nothing: at most eight unproven connections stay open, for up to 30 seconds each, and the oldest makes room.
- Tailscale's relay passes on TLS it can't read. Inside it every line is sealed with your key as well.
- The Mac has to be awake and online. The bridge keeps it awake while plugged in with the lid open.
- On cellular alone, iOS still needs Airplane Mode for a moment when a session starts.

## What is shared

Your voice stays on the iPhone. The chosen service gets a picture of the whole screen for each plan, including notifications, your words as text and what was done. So does the backup if it takes over. Keys and sign-ins are in this iPhone's Keychain. Remembered routes stay on the iPhone.

## Checks

`bash Tests/Flight/Ears.sh` plays recorded sentences through the real listening code on a Mac, silently: near, soft and over a fan. Run it after touching `LiveVoice` or `LocalEars`. It takes half a minute.

Words heard during a request don't replace it. The model gets both and says whether they were meant for it. If not, the request carries on.

`make test` covers the planner, every service's format, the sign-in and both ends of the bridge offline. `bash Tests/Live/run.sh` runs whole requests against Apple's apps in a simulator, with a real model. It uses your plan.

Not checked on a real iPhone yet: speech and reading the screen while another app is in front, the list of controls, ChatGPT sign-in, and the bridge from another network.
