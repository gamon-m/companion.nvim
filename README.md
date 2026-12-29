# companion.nvim

Coding companion for Neovim backed by OpenCode V2. Ask in a one-line float, read answers in a top-right pinboard, let auto mode edit and run checks, and settle open choices through a choice form.

Status: M0-M6 implemented and tested against the local OpenCode service. The lazy.nvim spec is ready below but not yet added to the live Neovim dotfiles; daily use, refinement and publishing remain.

- [PLAN.md](PLAN.md) holds the product plan and decisions.
- [docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md) holds the technical plan and milestone status.

## Requirements

- Neovim 0.10 or newer (developed on 0.13).
- `curl` on PATH (`curl.exe` on Windows).
- OpenCode CLI with the local V2 background service (`opencode service status`). The service is the single backend; there is no fallback.
- The OpenCode agents and skill from `opencode/` installed in `~/.config/opencode`.

No Neovim plugin dependencies.

## Install

1. Copy or link the OpenCode assets into your OpenCode config:

   - `opencode/agents/companion.md` to `~/.config/opencode/agents/companion.md`
   - `opencode/agents/companion-ask.md` to `~/.config/opencode/agents/companion-ask.md`
   - `opencode/skills/project-plan/SKILL.md` to `~/.config/opencode/skills/project-plan/SKILL.md`

2. Add the plugin as a local lazy.nvim spec:

```lua
{
  dir = "E:/Coding/companion.nvim",
  name = "companion",
  opts = {},
}
```

lazy.nvim calls `require("companion").setup(opts)` with the `opts` table.

## Setup

Every option has a default:

```lua
require("companion").setup({
  keys = {
    ask = "<leader>ia",
    pinboard = "<leader>ip",
    pins = "<leader>iP",
    history = "<leader>ih",
  },
  -- Wrap <C-h/j/k/l> between the main editor window and the pinboard.
  pinboard_nav = true,
  agents = {
    action = "companion",
    question = "companion-ask",
  },
  bin = {
    opencode = "opencode",
    curl = "curl.exe", -- "curl" on Unix
  },
})
```

Set a key to `false` or `""` to disable it. Vim commands: `:CompanionAsk`, `:CompanionPinboard`, `:CompanionPins`, `:CompanionHistory`.

## Usage

### Ask box

- `<leader>ia` in normal mode asks about the whole file; in visual mode it asks about the selected line range. From a float, it takes context from the main editor window. Unnamed buffers send no file attachment.
- Leading `?` sends the turn to `companion-ask` (question mode). Without `?`, the turn goes to `companion` (auto mode: edits land on disk, usual checks run, no per-tool prompts).
- `/` opens the slash menu: `/new`, `/sessions`, `/model` plus the OpenCode skills for the project. Typing filters by name. Up/Down/Tab move, Enter picks, Esc closes the menu without closing the input. Picking a skill inserts a highlighted token in the input and attaches the skill by ID; the token is stripped from the sent prompt text.
- Enter sends, Esc cancels. The spinner runs at the bottom right. On success the final prose is pinned and the pinboard takes focus. A pure action with no final prose does not pin.

### Pinboard

- Top-right float, width about 40 percent capped at 56 columns, height up to 24 rows.
- Keys: `[` `]` previous/next pin, `s` save the current pin to `PINS.md`, `x` unpin, `q` or `Esc` close and keep pins, `j`/`k` scroll. Long answers wrap and scroll.
- Navigation when `pinboard_nav` is on: `<C-k>` or `<C-l>` from the main editor focuses or reopens the board when pins exist, otherwise runs the original mapping. On the board, `<C-h>` or `<C-j>` returns to the editor and keeps the board open; `<C-k>` or `<C-l>` does nothing.
- Pins live in `metadata.companion` on the OpenCode session; bodies reload from messages by message ID. Pins whose message is gone are skipped. Unknown metadata keys are preserved because metadata is read, merged and patched whole.
- `s` appends to `PINS.md` (header `# Pinned answers`, then `## question`, answer, `---`). If `PINS.md` is open with unsaved edits it is not reloaded; a warning is shown. `<leader>iP` opens `PINS.md` (creating it with the header if missing).

### History

- `<leader>ih` opens the history picker: every assistant text answer in the active session, newest first, with markers `*` pinned and `+` saved only, plus an answer preview.
- Normal mode: `j`/`k` or arrows move, `Enter` opens the answer in the main window as a read-only view with `q` to return, `p` pins it to the board, `s` saves it to `PINS.md`, `/` or `i` opens the filter input, `q` or `Esc` closes.
- In the filter input: typing filters, arrows or `<C-j>`/`<C-k>` move, `Enter` opens the selection, `Esc` returns to the list.

### Choice forms

- When the agent uses the question tool, a centered dialog opens. Multi-question forms show one dialog per field, titled with the form title and `field n of m`.
- `j`/`k` move, `Enter` or number keys pick. An option with "Type your own answer" opens a one-line input; `Enter` sends, `Esc` returns to the form, empty text is rejected.
- `Esc` on the form cancels it (`?message=Interrupted by user`), interrupts the run, stops the spinner and pins nothing.
- Pending forms reopen after an event-stream reconnect.

### Slash commands

- `/new` creates a fresh session for the project, clears the board and closes it. A run still active in the old session stays with that session.
- `/sessions` lists project sessions with title, model and updated time; `Enter` switches and reloads pins.
- `/model` lists chat models and variants; `Enter` switches the active session's model.

### Project files

- `PLAN.md` is created and grown through the shipped `project-plan` skill (overview, checklist, decisions, running log).
- `PINS.md` holds saved answers.
- When a project has a `learning/` directory, the agents append notes to `learning/concepts.md`, `learning/mistakes.md` and `learning/questions.md`. Question mode may write markdown and `learning/` notes; code stays untouched.
- There is no scratchpad, no `NOTES.md`, and no plugin-level undo. Git is the way back.

## How it works

- Bootstrap runs `opencode api get /api/info` (starts a service if none is running), resolves the state dir with `opencode debug paths state`, reads `service.json`, and verifies `GET /api/info` with Basic auth. Auth headers go to curl on stdin via `curl -K -`, so the password is not in argv.
- A running service is reused even when its version differs from the CLI version; the plugin notifies once and keeps using it.
- HTTP uses `curl` through `vim.system`. Events use one long-lived `curl -sN` against `GET /api/event`. The stream reconnects with backoff and resyncs the session, metadata, pins, messages and pending forms through REST. Turn completion comes from `session.execution.succeeded`, `session.execution.failed` or `session.execution.interrupted`; final text is read from the REST messages.
- The active session per project root is stored in `stdpath("state")/companion/state.json`. A deleted session is recreated on the next use.
- `companion-ask` allows markdown (`learning/**`, `**/*.md`, `*.md`) and denies code edits, `shell`, `subagent` and the browser. `companion` uses auto mode.

## Notes and limits

- Verified against a running service 2.2.5 with CLI 2.6.7. OpenCode scans skills lazily per location, so the plugin polls until the skill list settles.
- `metadata` PATCH replaces the whole object. Pin writes are serialized, and a stale GET cannot overwrite pins while a write is in flight.
- `session.switchAgent` accepts unknown agent ids; the plugin only uses the configured ids.
- `curl` is required; on Windows invoke `curl.exe` (configured by default).
- Only the save action writes `PINS.md` from the pinboard.

## Tests

```sh
# Pure logic, no service calls
nvim --headless -u NONE -l tests/unit.lua

# Core client and session plumbing against the real local service (real model calls)
nvim --headless -u NONE -l tests/integration.lua

# Full UI flows against the real local service (real model calls, a few minutes)
nvim --headless -u NONE -l tests/ui.lua

# M0 spike scripts and sanitized fixtures
nvim --headless -u NONE -l tests/spike/run.lua
```

The integration and UI tests create scratch projects under `%TEMP%/opencode` and use their own session state file. See [tests/spike/README.md](tests/spike/README.md) for the M0 harness and `tests/spike/fixtures/` for captured payloads.

## Layout

```text
lua/companion/
  init.lua, app.lua, config.lua, errors.lua, root.lua, util.lua,
  commands.lua, pins_file.lua, form_model.lua
  opencode/  service, http, events, agents, sessions, pins, messages, forms
  ui/        float, input, picker, ask, slash, pinboard, history, form,
             spinner, notify
opencode/
  agents/companion.md, agents/companion-ask.md
  skills/project-plan/SKILL.md
tests/
  unit.lua, integration.lua, ui.lua, support.lua, spike/
docs/IMPLEMENTATION.md
PLAN.md
```

`app.lua` is the runtime controller: it owns service notifications, event routing, active runs, pin persistence and the choice-form queue. The UI modules are views; `pinboard.lua` and `form.lua` delegate state changes back to `app.lua` instead of calling each other.
