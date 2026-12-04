---
name: qa
description: >-
  Fork current conversation context into a cheap, read-only side Q&A pane with
  Remote Control and auto-clean on /exit. Use on /qa or side-window Q&A requests.
---

# Side Q&A Fork (`/qa`)

> **Zero-AI Fast Path**: This plugin bundles a cross-platform `PreInvocation`
> hook (`qa-instant-fork`) that intercepts `/qa` **before** the main AI model is
> called, extracts the current conversation directly from `transcript.jsonl`,
> opens a matching side pane/window, injects the context via `SessionStart`,
> and terminates the turn immediately (~1s, zero main-model tokens).

## Supported Flags (via `/qa ...`)

- `/qa` — Open side Q&A pane/window with cheapest model (`gemini-4-hydrogen-low`), Remote Control enabled, and auto-cleanup on `/exit`.
- `/qa <question>` — Same, highlighting `<question>` as the initial focus.
- `/qa --new-window` — Force a standalone new window instead of a split pane.
- `/qa --model <slug>` — Override the model slug.
- `/qa --no-remote-control` — Disable `--remote-control`.
- `/qa --keep` — Keep the temporary Q&A conversation after `/exit` instead of auto-deleting it.
- `/qa --install-hotkey` — Optionally install a zero-trace terminal hotkey (`Alt+Shift+Q` across Windows Terminal, tmux, iTerm2, WezTerm, Kitty, Ghostty).
- `/qa --uninstall-hotkey` — Remove the installed terminal hotkey.

## Fallback Procedure (Only if the Hook Did Not Intercept)

If the agent is ever invoked directly for `/qa` (for example, hooks are disabled
or the user asked in natural language instead of starting with `/qa`), do **NOT**
manually summarize the conversation. Run the bundled zero-AI launcher script
directly from this plugin's `scripts/` directory (located at `../../scripts/`
relative to this `SKILL.md`):

- **Windows**:
  ```powershell
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<plugin-root>\scripts\fork-qa.ps1" -WorkDir "<current-workspace-path>"
  ```
  Optional switches: `-InitialQuestion "<q>"`, `-NewWindow`, `-Model "<slug>"`, `-NoRemoteControl`, `-Keep`.

- **macOS / Linux**:
  ```sh
  sh "<plugin-root>/scripts/fork-qa.sh" --work-dir "<current-workspace-path>"
  ```
  Optional flags: `--question "<q>"`, `--new-window`, `--model "<slug>"`, `--no-remote-control`, `--keep`.

Then reply concisely in 2-3 lines with the model, detected terminal/shell mode,
and a reminder that `/exit` in the side pane auto-cleans the temporary session
and closes the pane.
