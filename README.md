# companion.nvim

Coding companion for Neovim backed by OpenCode V2. Ask in a one-line float, read answers in a top-right pinboard, let auto mode edit files and run checks, and settle open choices through a choice form.

> **Status:** Untested and very much work in progress. Expect rough edges and breaking changes. Fully vibecoded.

## Requirements

- Neovim 0.10 or newer (developed on 0.13).
- `curl` on PATH (`curl.exe` on Windows).
- OpenCode CLI with the local V2 background service (`opencode service status`). The plugin uses the running service, even when its version differs from the CLI (it warns once).
- The OpenCode agents and skill from `opencode/` installed in `~/.config/opencode`.

No other Neovim plugins are required.

## Install

### 1. Neovim plugin (lazy.nvim / LazyVim)

Add this to `lua/plugins/companion.lua`:

```lua
return {
  {
    "gamon-m/companion.nvim",
    main = "companion",
    opts = {},
  },
}
```

`opts` is passed to `require("companion").setup(opts)`. Plain Vim packages work too: put the repo on `runtimepath` and call `require("companion").setup()` from your config.

### 2. OpenCode agents and skill

Install these three files into the OpenCode config directory:

- `opencode/agents/companion.md` -> `~/.config/opencode/agents/companion.md`
- `opencode/agents/companion-ask.md` -> `~/.config/opencode/agents/companion-ask.md`
- `opencode/skills/project-plan/SKILL.md` -> `~/.config/opencode/skills/project-plan/SKILL.md`

Copy them, or link them so edits in this repo are live in OpenCode:

```sh
# POSIX
ln -s "$PWD/opencode/agents/companion.md" ~/.config/opencode/agents/companion.md
ln -s "$PWD/opencode/agents/companion-ask.md" ~/.config/opencode/agents/companion-ask.md
ln -s "$PWD/opencode/skills/project-plan" ~/.config/opencode/skills/project-plan
```

On Windows, use a directory junction for `skills/project-plan` and hard links for the two agent files:

```powershell
New-Item -ItemType Junction -Path "$env:USERPROFILE\.config\opencode\skills\project-plan" -Target "E:\Coding\companion.nvim\opencode\skills\project-plan"
New-Item -ItemType HardLink -Path "$env:USERPROFILE\.config\opencode\agents\companion.md" -Target "E:\Coding\companion.nvim\opencode\agents\companion.md"
New-Item -ItemType HardLink -Path "$env:USERPROFILE\.config\opencode\agents\companion-ask.md" -Target "E:\Coding\companion.nvim\opencode\agents\companion-ask.md"
```

The installed assets are verified with `GET /api/agent?location[directory]=<dir>` and `GET /api/skill?location[directory]=<dir>`. Project-local `.opencode/agents` and `.opencode/skills` in a project work as well.

## Setup

All options have defaults:

```lua
require("companion").setup({
  keys = {
    ask = "<leader>ia",
    pinboard = "<leader>ip",
    pins = "<leader>iP",
    history = "<leader>ih",
  },
  -- Wrap <C-h/j/k/l> between the main editor and the pinboard.
  pinboard_nav = true,
  agents = {
    action = "companion",
    question = "companion-ask",
  },
  bin = {
    opencode = "opencode",
    curl = "curl.exe", -- "curl" on Unix
  },
  -- Optional project session map path. Default: stdpath("state")/companion/state.json
  state_file = nil,
})
```

Set a key to `false` or `""` to disable it. Vim commands: `:CompanionAsk`, `:CompanionPinboard`, `:CompanionPins`, `:CompanionHistory`, `:CompanionReload`.

### Live edits while developing

- Saving any Lua file under `lua/companion/` reloads the plugin automatically. Open companion floats close, the event stream stops, modules reload and `setup()` runs again with the last options.
- Run `:CompanionReload` to reload by hand.
- OpenCode agent and skill files linked into the config update on save. Saving a file under `opencode/` also runs `opencode reload` so agent prompt edits take effect in the running service. Skills hot-reload on their own, and the plugin refreshes its cache on `skill.updated` and `agent.updated`.

## Usage

### Ask box

- `<leader>ia` opens a one-line float near the top. In normal mode it attaches the whole file; in visual mode it attaches the selected line range. Unnamed buffers send no file attachment. Invoked from a float, it takes context from the main editor window.
- Leading `?` turns the input into question mode: the title shows `(question)` and the prompt goes to `companion-ask` (read-only explanations; markdown and `learning/` notes allowed; shell and subagents denied). Without `?` the prompt goes to `companion` auto mode: edits land on disk, usual tests/builds/lint run without per-tool prompts.
- A multi-line paste into the one-line ask box is flattened to one line with spaces on submit.
- `/` lists `/new`, `/sessions`, `/model` and the OpenCode skills for the project. Typing filters by name. Up/Down/Tab move, Enter picks, Esc closes the menu without closing the input. Picking a skill inserts a highlighted token and attaches the skill by ID; the token is removed from the sent prompt text.
- Enter sends, Esc cancels. A spinner runs bottom right. On success the final answer auto-pins to the pinboard and the board takes focus. A pure action with no final prose pins nothing.

### Pinboard

- Top-right float, about 40 percent wide (capped at 56 columns), up to 24 rows tall.
- `[` `]` previous/next pin, `s` save the current pin to `PINS.md`, `x` unpin, `q` or `Esc` close (pins stay on the board for next time), `j`/`k` scroll.
- `<C-l>` or `<C-k>` from any editor window focuses or reopens the board when pins exist. On the board, `<C-h>` or `<C-j>` returns to the editor and keeps the board open. Set `pinboard_nav = false` to restore your normal window mappings.
- Pins are stored in OpenCode session metadata (`metadata.companion`) and bodies reload from messages. Unknown metadata keys are preserved. Pins whose message is gone are skipped.
- `s` appends to `PINS.md` (`# Pinned answers`, then `## question`, answer, `---`). If `PINS.md` is open with unsaved edits it is not reloaded; a warning appears. `<leader>iP` opens `PINS.md` (creating it with the header if missing).

### History

- `<leader>ih` lists every assistant text answer in the active session, newest first, with a preview.
- Markers: `*` pinned, `+` saved only (still in `PINS.md` after unpinning).
- Normal mode: `j`/`k` or arrows move, `Enter` opens the answer read-only in the main window (`q` returns), `p` pins it to the board, `s` saves it to `PINS.md`, `/` or `i` opens the filter, `q` or `Esc` closes.
- Filter input: typing filters, arrows or `<C-j>`/`<C-k>` move, `Enter` opens, `Esc` returns to the list.

### Choice forms

- When the agent needs a decision through the question tool, a centered form opens. Multi-question forms use one dialog per field, titled `1 of 2`, `2 of 2`, and so on.
- `j`/`k` move, `Enter` or number keys pick. "Type your own answer" opens a one-line input; `Enter` sends, `Esc` goes back, empty text is rejected.
- `Esc` on the form interrupts: the form is cancelled, the run stops, the spinner stops and nothing is pinned.
- Pending forms reopen after an event-stream reconnect.

### Slash commands

- `/new` starts a fresh session for the project, clears pins and closes the board. A run still active in the old session stays with that session.
- `/sessions` lists project sessions with title, model and updated time; `Enter` switches and reloads pins.
- `/model` lists chat models and variants; `Enter` switches the active session's model.

### Files and learning

- `PLAN.md` is created and maintained through the shipped `project-plan` skill (overview, checklist, decisions, running log). `learning-plan` stays separate and keeps writing `PROJECT.md`.
- `PINS.md` holds answers saved from the pinboard and history. In the buffer, `[` and `]` jump to the previous or next pin entry and `DD` removes the entry under the cursor (with wrap-around at both ends).
- When a project has a `learning/` directory, the agents append notes to `learning/concepts.md`, `learning/mistakes.md` and `learning/questions.md`. Question mode may write markdown and learning notes; code stays unchanged.
- No scratchpad, no `NOTES.md`, no plugin undo. Use git to roll back edits.

## Troubleshooting

- **Missing `opencode` binary**: the plugin notifies once and leaves the editor untouched. Key actions report the reason.
- **Service down or fails**: the next action retries bootstrap. The event stream reconnects with backoff and resyncs session, metadata, messages, pins and pending forms.
- **Version mismatch**: `opencode api get /api/info` reuses a running service even when it differs from the CLI. The plugin warns once and keeps using it; it never restarts your shared service.
- **Sessions**: companion sessions are ordinary OpenCode sessions in the project directory, visible and resumable in the TUI. The active session per project root is stored in `stdpath("state")/companion/state.json`. A session deleted in the TUI is recreated on the next ask.
- **Windows `curl`**: configure `bin.curl = "curl.exe"` (the default on Windows) because PowerShell aliases `curl` to `Invoke-WebRequest`.

## Tests and docs

In Neovim, `:help companion` opens the plugin help (`doc/companion.txt`).

```sh
nvim --headless -u NONE -l tests/unit.lua         # pure logic
nvim --headless -u NONE -l tests/integration.lua  # core plumbing, real service
nvim --headless -u NONE -l tests/ui.lua           # full UI flows, real service
nvim --headless -u NONE -l tests/spike/run.lua    # M0 spike harness
```

Tests create scratch projects under `%TEMP%/opencode` and make real model calls for the integration and UI runs.

- [PLAN.md](PLAN.md) holds the product decisions.
- [docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md) holds the technical design, verified API facts and milestone notes.
- [LICENSE](LICENSE): MIT.
