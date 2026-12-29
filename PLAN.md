# companion.nvim plan

Date: 2026-12-28
Status: Plan agreed. Implemented per [docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md) through M6 (tests and docs); live dotfiles wiring, daily use and publishing pending.
Working name: `companion.nvim`. Final repo and plugin name still open.

## Goal

A Neovim plugin backed by OpenCode V2 that works as a coding companion. It handles small tasks and quick explanations with minimal context switching. You make every decision; the agent does what it was told.

Success looks like this:

- Short answers appear beside the code without leaving the flow.
- Actions land in the working tree and are reviewed in the diff.
- Choices you did not specify come back as a quick choice form, not a guess.
- No long chat transcript. Answers land on the top-right pinboard for the session; saved ones go to `PINS.md`.
- Plans and learning notes live in project markdown files.

## Scope

v1 ships everything in this document.

Non-goals: inline annotations, checklist side panels, a chat sidebar, backends other than OpenCode, plugin-level undo, and a public release before personal use proves it out.

## Decisions

- **Backend.** OpenCode V2 local server API only. Models come through OpenCode, including `opencode-go`. OpenCode is the single hard dependency with no fallback; if its service is down or a run fails, the plugin reports the error and leaves the editor alone.
- **Sessions.** Ordinary OpenCode sessions scoped to the project, visible and resumable in the TUI. One long-lived session per project resumes on return. Pins are restored from session metadata and message history. `/new` starts a fresh session with an empty board, `/sessions` switches sessions, `/model` changes the current session's model. All three are slash commands in the ask box, with no dedicated keys.
- **Ask box.** One key opens a one-line floating input with the current file or visual selection attached. Invoked from a float, it takes context from the main editor window.
- **Slash menu.** `/` in the ask box lists OpenCode skills plus the commands above. Running a skill attaches it to the prompt by ID.
- **Question or action.** A leading `?` sends the turn to the question agent profile. That profile mirrors the learn agent's permissions: markdown files may be edited, code edits and destructive writes are denied. Anything without `?` runs in auto mode: edits land on disk, usual checks such as tests, builds and lint run on their own, and there are no per-tool prompts. Rationale: one explicit keystroke, no intent guessing, enforced by permissions.
- **Answers and the pinboard.** Every answer, including skill output, auto-pins into the top-right pinboard float and takes focus. `[` `]` move between pins, `s` saves the current pin to `PINS.md`, `x` unpins, `q` or `Esc` closes the board and keeps pins. `Ctrl+h` or `Ctrl+j` leaves the board with it still open; `Ctrl+k` or `Ctrl+l` from the editor focuses or reopens it. Long answers scroll. Rationale: instant pin and focus feels like a companion or a little Google window, is easy to dismiss, and makes flipping between questions trivial.
- **Actions.** Actions pin no prose; the diff is the output. Saving a pin is the only manual file write from the board.
- **Choice forms.** When the agent hits an unspecified choice, it shows a multiple-choice form with a free-type option. `Esc` interrupts it: the conversation is marked interrupted, the run stops, and nothing else happens.
- **Planning.** A shipped plan skill in the style of `learning-plan` maintains `PLAN.md`. It starts as a light overview doing basic work such as stack and MVP, then holds checklists and a running log appended whenever you make a decision or plan a session. `learning-plan` stays separate and keeps writing a learning plan to `PROJECT.md`.
- **Project docs.** Only `PLAN.md` and `PINS.md`. No `NOTES.md`. Rationale: automatic notes would only hold what the agent makes, not what you make.
- **History.** A picker of every answer in the current session, pinned or not, with a preview. `Enter` opens it, `p` pins it again, `s` saves it to `PINS.md`.
- **Learning.** The plugin works without the learning setup. When used together, the agent automatically appends mistakes, concepts and findings to the right files under `learning/`, the same way the learn workflow does. Question turns may write markdown for this; code stays read-only.
- **Scratchpad.** Not included. It was only demo style 3.
- **Undo.** None in the plugin. Git is the way back.
- **Distribution.** Built as its own repo now, added to the Neovim config as a local plugin after the first commit, and publishable later once it has been used and refined.

## Keys

Defaults, configurable in `setup()`:

| Action | Key |
|---|---|
| Open ask box | `<leader>ia` |
| Toggle or focus pinboard | `<leader>ip` |
| Open `PINS.md` | `<leader>iP` |
| Answer history | `<leader>ih` |

- Ask box: `/` for commands and skills, leading `?` for question mode, `Enter` to send, `Esc` to cancel.
- Pinboard: `[` `]` prev/next, `s` save, `x` unpin, `q` or `Esc` close, `j` `k` scroll.
- Navigation: `Ctrl+h` or `Ctrl+j` returns to the editor, `Ctrl+k` or `Ctrl+l` goes to the pinboard. Falls through to normal window navigation when no pinboard applies.

The prefix is `i` because `a`, `m`, `p`, `t` and the LazyVim letters are already claimed in the author's config.

## Open questions

- Final repo and plugin name.
- V2 details confirmed during the implementation spike: message shapes, event payloads, form payloads from the built-in question tool, `session.switchAgent` behavior, skill attachments, file URI line ranges, metadata merge behavior, and permission enforcement.

## Risks and dependencies

- OpenCode V2 has experimental API areas and its event stream is live-only, dropping events across disconnects. The client must reconnect and resync through REST.
- Auto mode can damage uncommitted work. Git revert is the accepted safety net.
- The question profile allows markdown writes by design, so read-only means no code or destructive writes.
- Scope is everything, so build order matters.
- `curl` is the transport dependency on the Neovim side.
- A running service can be a different version than the CLI; the client must ensure a compatible service.

## Sequence

1. V2 client spike: discovery, auth, HTTP, event stream, reconnect and resync.
2. Agent profiles and the plan skill; verify permissions, forms and skills on the real server.
3. Ask box with `?`, context attachment, `/` menu, prompting, thinking indicator, answer and action handling.
4. Pinboard with navigation, save, restore from session metadata, plus `/new`, `/sessions`, `/model`.
5. Form UI with free-type and interrupt, plus automatic learning capture.
6. History picker, error handling, keymaps in the Neovim config, end-to-end tests, refinement.
7. Publish the repo once it has proven itself in daily use.

See [docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md) for the technical plan.
