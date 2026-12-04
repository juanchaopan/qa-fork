# qa-fork — Side Q&A Companion for Antigravity CLI

Ask unlimited clarifying questions about your active AI coding session — **without interrupting the main agent**, **without burning expensive main-model tokens**, and **without cluttering the main context**.

[![Release](https://img.shields.io/badge/version-1.0.0-blue)](https://github.com/juanchaopan/qa-fork/releases/tag/v1.0.0)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](./LICENSE)

## Why `qa-fork`?

When an AI coding agent is deep into a complex task — refactoring architecture, spawning multiple subagents, or pausing on a multiple-choice question — you often want to ask *"Wait, why did it pick this approach?"* or *"What are those subagents doing?"*

Asking right inside the main session has real downsides:
- You burn expensive high-tier model tokens on basic explanations.
- You clutter the main conversation context with side tangents.
- When the agent is paused on a multiple-choice prompt (`ask_question`) or mid-run, you can't even type into the main input box.

**`qa-fork` solves this in ~1 second:**
1. **Zero main-model tokens**: A native `PreInvocation` hook (or zero-trace `Alt+Shift+Q` hotkey) extracts your active conversation directly from `transcript.jsonl` — including pending `ask_question` multiple-choice prompts — without calling the main model.
2. **Instant side pane / window**: Opens a matching read-only Q&A companion beside your session, pinned to the cheapest model (`gemini-4-hydrogen-low`).
3. **Live subagent & progress lookup**: Even if the main agent keeps running or spawns new subagents after you fork, ask the side pane and it reads the live tail of `transcript.jsonl` (and any subagent's transcript) on demand.
4. **Mobile follow-up**: Automatically enables `--remote-control` so you can continue asking questions from your phone browser.
5. **Zero leftover clutter**: Type `/exit` (or `Ctrl+D` twice) in the side pane to auto-delete the temporary Q&A conversation and auto-close the split pane.

---

## Installation

### Quick Install (Global — Recommended, works across all projects)

**Windows (PowerShell):**

```powershell
git clone https://github.com/juanchaopan/qa-fork "$env:USERPROFILE\.gemini\config\plugins\qa-fork"
```

**Windows (CMD):**

```cmd
git clone https://github.com/juanchaopan/qa-fork "%USERPROFILE%\.gemini\config\plugins\qa-fork"
```

**macOS / Linux:**

```sh
git clone https://github.com/juanchaopan/qa-fork ~/.gemini/config/plugins/qa-fork
```

> **Alternative (`agy plugin install`)**: Clone the repo anywhere, then install from the local directory:
> ```sh
> git clone https://github.com/juanchaopan/qa-fork
> agy plugin install ./qa-fork
> ```

### Project-Local Install (Team / Single Repo)

```sh
git clone https://github.com/juanchaopan/qa-fork .agents/plugins/qa-fork
```

### Activate & Verify

1. **Restart `agy`** (Antigravity CLI loads plugin hooks at startup).
2. Verify installation:
   ```sh
   agy plugin list
   ```
   You should see: `qa-fork (enabled, 1.0.0) · Components: 1 skill, 1 hook`.
3. Inside any `agy` conversation, type `/qa` — or run `/qa --install-hotkey` to enable the optional zero-trace **`Alt+Shift+Q`** hotkey.

### Update & Uninstall

- **Update** (global install):
  - Windows PowerShell: `git -C "$env:USERPROFILE\.gemini\config\plugins\qa-fork" pull`
  - macOS / Linux: `git -C ~/.gemini/config/plugins/qa-fork pull`
- **Uninstall**:
  ```sh
  agy plugin uninstall qa-fork
  ```
  (If you installed the optional hotkey, run `/qa --uninstall-hotkey` first.)

---

## Usage

Inside any Antigravity CLI conversation:

| Command | Behavior |
| :--- | :--- |
| `/qa` | Instantly open a side Q&A pane/window with current conversation context, cheapest model, Remote Control, and auto-clean on `/exit` |
| `/qa <question>` | Same, highlighting `<question>` as your initial focus |
| `/qa --new-window` | Open a standalone window instead of a split pane |
| `/qa --model <slug>` | Override the model slug (default: `gemini-4-hydrogen-low`) |
| `/qa --no-remote-control` | Start without `--remote-control` |
| `/qa --keep` | Keep the temporary Q&A conversation after `/exit` instead of deleting it |
| `/qa --install-hotkey` | Install the optional zero-trace `Alt+Shift+Q` terminal hotkey |
| `/qa --uninstall-hotkey` | Remove the installed hotkey |

To close the Q&A side pane cleanly and delete the temporary conversation, type `/exit` (or press `Ctrl+D` twice) inside the side pane.

---

## Optional Zero-Trace Hotkey (`Alt+Shift+Q`)

Typing `/qa` is intercepted before the model runs (0 main-model tokens), though CLI still records the `/qa` line in `/rewind` and requires an idle input box.

With the optional **`Alt+Shift+Q`** hotkey (macOS: `Option+Shift+Q`):
- Leaves **zero trace** in the main session or `/rewind`.
- Works **even when the main pane is paused on a multiple-choice prompt (`ask_question`) or busy running subagents**.
- Automatically ignores subagent/worker transcripts; if multiple main tabs are active simultaneously, shows a 1-key picker with title and latest progress.

Install via `/qa --install-hotkey`, or run the script directly:
- **Windows Terminal**: `powershell -NoProfile -ExecutionPolicy Bypass -File scripts/install-hotkey.ps1` (backs up `settings.json` first; supports `-Key "ctrl+alt+q"` and `-Uninstall`).
- **macOS / Linux**: `sh scripts/install-hotkey.sh` (auto-configures `tmux` with `Alt+Shift+Q` / `prefix+Q` and prints copy-paste snippets for iTerm2, WezTerm, Kitty, and Ghostty).

---

## Cross-Platform Support Matrix

| Platform | Shells / Multiplexers / Terminals |
| :--- | :--- |
| **Windows** | Windows Terminal (right vertical split pane or new window), classic standalone **CMD** (`cmd.exe`), **Windows PowerShell 5.1** (`powershell.exe`), **PowerShell 7** (`pwsh.exe`) |
| **macOS** | `tmux` (right split), `zellij`, `wezterm`, `kitty`, **iTerm2** (native vertical split), **Terminal.app** (`.command` fallback) |
| **Linux / WSL** | `tmux` (right split), `zellij`, **WSL + Windows Terminal** (`wt.exe` vertical split), `wezterm`, `kitty`, `gnome-terminal`, `konsole`, `xfce4-terminal`, `alacritty`, `ghostty`, `foot`, `tilix`, `x-terminal-emulator`, `xterm` |

## License

[MIT](./LICENSE)
