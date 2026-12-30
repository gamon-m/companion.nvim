# Implementation plan

Date: 2026-12-28
Product decisions live in [PLAN.md](../PLAN.md).

## Shape

- A Neovim plugin in Lua with no Neovim plugin dependencies. It needs Neovim 0.10 or newer, `curl`, and a local OpenCode V2 install.
- It talks to the OpenCode background service over HTTP and reads server-sent events.
- It ships OpenCode agent profiles and a skill as markdown files that get installed into the OpenCode config directory.
- UI pieces reuse the floating-window patterns proven in the temp demo.

## Talking to OpenCode

### What is known from this machine

- OpenCode CLI is 2.6.7. `curl` 8.13.0 is on PATH.
- The config dir `~/.config/opencode` is a junction to `E:\Coding\dotfiles\opencode`.
- Shared service state lives in `~/.local/state/opencode/service.json` with keys `id`, `version`, `url`, `pid`, `password`.
- The service requires HTTP Basic auth: user `opencode`, password from `service.json`. `GET /api/info` returns 401 without it.
- `opencode service status` prints the service URL. `opencode api get /api/info` goes through the CLI's discovery, authentication and start flow.
- At planning time the CLI was 2.6.7 while the running service reported 2.2.5. Do not assume they match.

### Bootstrap

1. Run `opencode api get /api/info` through `vim.system`. This starts a service if none is running and reuses a running one even when its version differs from the CLI. If `opencode` is missing, notify and stop.
2. Read the service state file for `url` and `password`. Resolve the state dir with `opencode debug paths state` (fall back to the platform default).
3. Build the auth header: `Basic base64("opencode:" .. password)`.
4. Verify with `GET /api/info`. On failure, notify with the reason and leave the editor untouched.
5. Compare `info.version` with the CLI version (`opencode --version`, stripped of the `opencode v` prefix). If they differ, notify once and keep using the running service. Do not restart the shared service (decision after M0).

### Transport

- JSON calls use `curl` through `vim.system`: `-sS --fail-with-body`, method, headers and body. Avoid putting the password on the argv if possible; `curl -K -` or a similar mechanism can read headers from stdin. Verify during the spike.
- Events use one long-lived `curl -sN` against `GET /api/event` with `Accept: text/event-stream`. Parse `event:` and `data:` lines from the stdout callback.
- SSE is live-only and volatile. On disconnect, reconnect with backoff and resync the active session through REST: session, metadata, messages and pending forms.
- Unknown event types are ignored. Every callback that touches the UI hops through `vim.schedule`.

### Endpoints

| Purpose | Endpoint |
|---|---|
| Server info | `GET /api/info` |
| Agents | `GET /api/agent`, `GET /api/agent/{id}` |
| Skills | `GET /api/skill` |
| Models | `GET /api/model`, `GET /api/model/default` |
| Create session | `POST /api/session` with `{location = {directory}, agent?, model?, title?, metadata?}` |
| List project sessions | `GET /api/session?directory=<root>&parentID=null&order=desc` |
| Update session | `PATCH /api/session/{id}` with `{title?, metadata?, permissions?, archived?}` |
| Switch agent | `POST /api/session/{id}/agent` with `{agent}` |
| Switch model | `POST /api/session/{id}/model` with `{model}` |
| Send prompt | `POST /api/session/{id}/prompt` with `{text, files?, skills?}` |
| Messages | `GET /api/session/{id}/message`, `GET /api/session/{id}/message/{messageID}` |
| Pending forms | `GET /api/session/{id}/form` |
| Reply to form | `POST /api/session/{id}/form/{formID}/reply` with `{answer}` |
| Cancel form | `DELETE /api/session/{id}/form/{formID}?message=<reason>` |
| Interrupt run | `POST /api/session/{id}/interrupt` |

Events of interest:

- `server.connected`
- `session.execution.started`, `session.execution.succeeded`, `session.execution.failed`, `session.execution.interrupted`, `session.idle`
- `session.text.started`, `session.text.delta`, `session.text.ended`
- `session.tool.*`
- `form.created`, `form.replied`, `form.cancelled`
- `session.agent.selected`, `session.model.selected`, `session.metadata.updated`, `session.created`, `session.deleted`
- `skill.updated`, `agent.updated`, `model.updated`, `permission.asked`

### Shapes already confirmed from the OpenAPI document

- `session.prompt` accepts `files: [PromptInput.FileAttachment]` and `skills: [PromptInput.SkillAttachment]`.
- A file attachment uses a `file:` URL on the server, optionally `?start=N&end=M` for lines of a text file, or a `data:` URL.
- A skill attachment uses `{ id = "<skill-id>" }`.
- `form.created` carries `data.form` with `id`, `sessionID`, `title`, `metadata` and `fields`.
- Form fields can be `string` with `options` and `custom = true`, `multiselect` with options and `custom`, `number`, `integer`, `boolean` and `external`. Answers are a map from field key to string, number, boolean or array of strings.
- `session.idle` carries `data.sessionID`. `session.execution.failed` carries `data.error`.
- `session.text.ended` carries `sessionID`, `assistantMessageID`, `ordinal` and `text`.
- Creating a session accepts `agent`, `model`, `title`, `metadata` and `location`. `location = { directory = <abs path> }`.

### Verified in the M0 spike (2026-12-28)

Environment at capture: Neovim 0.13.0, `opencode` CLI 2.6.7, shared background service 2.2.5 on `http://127.0.0.1:28894`, curl 8.13.0 on Windows. Scripts are in `tests/spike/` and sanitized captures in `tests/spike/fixtures/`.

- **Transport.** `curl -K -` with the config (`header = "Authorization: Basic ..."`) on stdin works through `vim.system` (`stdin = <string>`). The password stays out of argv. Call `curl.exe` explicitly on Windows; PowerShell aliases `curl` to `Invoke-WebRequest`. JSON bodies go through a temp file with `--data-binary @file`. `GET /api/info` is 401 without auth, 200 with it. `/openapi.json` is served with auth (not `/api/doc`).
- **State file.** `opencode debug paths state` prints the state dir. `service.json` has `id`, `version`, `url`, `pid`, `password`.
- **CLI start/version handling.**
  - `opencode api get /api/info` starts a service when none is running, but if one is running it reuses it regardless of version. With CLI 2.6.7 and service 2.2.5 it returned 2.2.5 immediately with no warning and no restart.
  - `opencode api get /api/info --server <url>` prints `Warning: Server at <url> has version 2.2.5; this client is 2.6.7. Continuing anyway.` and proceeds.
  - Interactive commands (`run`, TUI, `mini`) resolve the server with `mismatch: "replace"`: they hand off terminals and restart the service when the version differs. `opencode api` uses `mismatch: "ignore"`.
  - So `opencode api get /api/info` does **not** ensure a compatible service version. See the decision after M0.
- **Project-local assets.** `.opencode/agents/*.md` and `.opencode/skills/<id>/SKILL.md` show up in `GET /api/agent?location[directory]=<dir>` and `GET /api/skill?location[directory]=<dir>` (both `location[directory]` and `location.directory` work). The server caches agents per location directory; a file written into a directory it already looked at was not picked up until a fresh directory was used. `mode: all` agents are listed with `permissions` as a flat list and extra defaults appended (`read *.env* ask`, `browser * deny`, `skill browser deny`).
- **Sessions.** `POST /api/session` with `{title, agent, model?, location = {directory}, metadata}` returns `{data = session}`; `agent` and `model` are optional. `GET /api/session?directory=<root>&parentID=null&order=desc` returns `{data, cursor}` including the project's sessions. Session fields: `id, projectID, agent?, model? {id, providerID, variant?}, cost, tokens, outcome?, time {created, updated, busy?, idle?, ...}, title?, metadata?, permissions?, location {directory}`.
- **`session.switchAgent`.** `POST /api/session/{id}/agent {agent}` returns 204, updates `session.agent` immediately and persists it. It emits `session.agent.selected` with `{sessionID, agent, previous}` and immediately appends an `agent-switched` message `{id, time, type, agent, previous}`. Unknown agent ids also return 204, are stored, and emit the event; the next prompt's run then fails with `session.execution.failed` and `error = {type = "unknown", message = "Agent not found: \"...\""}`. Validate ids client-side.
- **`session.switchModel`.** `POST /api/session/{id}/model {model = {id, providerID, variant?}}` returns 204, updates `session.model`, emits `session.model.selected` `{sessionID, model}` and appends a `model-switched` message `{model, previous?}`. The next turn's assistant message uses the new model, variant included.
- **Model list.** `GET /api/model?types=chat` returns `{location, data = [{id, modelID, providerID, type, family, name, compatibility, package, settings, headers?, capabilities, variants = [{id, settings}], time = {released}, cost = [{input, output, cache = {read, write}}], status, enabled, limit = {context, output}}]}`. `id == modelID`. A session model reference is `{id = "<model id>", providerID, variant = "<variant id>"}`. `GET /api/model/default` returns `{location, data = model}` (here `opencode-go/glm-5.3`, no variant).
- **Prompt and attachments.** `POST /api/session/{id}/prompt {text, files = [{uri}], skills = [{id}]}` returns 200 with the admitted user message: `{data = {id, sessionID, time = {created}, type = "user", payload = {text, files = [{data = <base64>, mime, source = {type = "uri", uri}, name}], skills = [{id, name, text = "<skill_content ...>"}]}, delivery = "steer"}}`.
  - Windows file URI: `file:///C:/Users/.../src/sample.lua?start=3&end=5` (forward slashes, leading `file:///`). The decoded excerpt was exactly lines 3, 4 and 5: `start`/`end` are 1-based and inclusive. Spaces in the path must be percent-encoded: `file:///C:/.../file%20uri%20test/src/a%20b.lua?start=2&end=2` resolved to line 2 of `a b.lua`. `util.file_uri` percent-encodes spaces and non-ASCII bytes.
  - A skill attachment is only `{id = "project-plan"}`; the server expands it into the skill content.
- **Turn events (2.2.5).** On connect: `server.connected`. A prompt produces: `session.inbox.enqueued`, `session.execution.started`, `session.instructions.updated`, `session.inbox.delivered`, then one or more steps of `session.step.started`, reasoning (`session.reasoning.started/delta/ended`), tool (`session.tool.input.started`, `session.tool.input.delta?`, `session.tool.input.ended`, `session.tool.called`, `session.tool.progress?`, `session.tool.success|failed`, plus `shell.created/exited` for shell), text (`session.text.started/delta/ended`), `session.step.streamed`, `session.step.ended`, `session.usage.updated`, and finally `session.execution.succeeded`.
  - SSE frames have no `event:` line on 2.2.5: each frame is `data: {json}` where the JSON has `type`, `data`, `id`, `created`, optional `location` and `durable`. Comment lines `: heartbeat` arrive periodically. Parse `data:` (and tolerate an `event:` line) and ignore unknown types.
  - Turn completion is `session.execution.succeeded` (`{sessionID}`), `session.execution.failed` (`{sessionID, error = {type, message, status?, response?, retryAfterMs?}}`) or `session.execution.interrupted` (`{sessionID, reason = "user"}`). **`session.idle` was never emitted** in these tests; the timeline instead gets an `idle` message. `session.execution.started` did arrive in later captures.
  - A form pauses the turn mid-tool: `form.created` arrives after `session.tool.called` and before the matching `session.tool.success`; the turn's final `session.execution.*` comes after the reply.
- **Messages.** `GET /api/session/{id}/message` returns `{data, cursor = {previous, next}}` in newest-first order by default (`idle`, assistant steps..., user); `?order=asc` returns chronological order.
  - Assistant message: `{id, time = {created, streamed?, completed?}, type = "assistant", agent, model, content = [{type = "reasoning", text, time?} | {type = "text", text} | {type = "tool", id, name, executed, state = {status = "streaming"|"running"|"completed"|"error", input?, content?, metadata?, error?, time}}], finish, rawFinish, cost, tokens}`. One assistant message is stored per step; tool calls sit in earlier assistant messages and the final prose sits in the last assistant message's `text` parts.
  - User message in the list: top-level `{id, time, text, files = [{data, mime, source = {type = "uri", uri}, name?}], skills = [{id, name, text?}], type = "user"}` (not wrapped in `payload`).
  - `idle` message: `{id, time, type = "idle", outcome = "succeeded"|"failed"|"interrupted", error?}`.
  - Other timeline types seen: `agent-switched`, `model-switched`, `synthetic`, `system`, `skill`, `shell`, `compaction`.
  - Extraction rule: take assistant messages after the last `user` message in chronological order; the final answer is the `text` parts of the last assistant message(s) that have any. Everything else in the turn is tool calls and reasoning.
- **Built-in question tool forms.** A real prompt produced `form.created` with `data = {form}` only (no `sessionID` at `data` level):
  - `form = {id = "frm_...", sessionID, title = "Questions", metadata = {kind = "question", tool = {messageID, id = "call_..."}}, fields = [{key = "q0", title, description, type = "string", options = [{value, label, description}], custom = true}]}`.
  - Multi-question calls produce one form with `q0`, `q1`, ... in order, same shape. `custom` is `true` on option fields, so free-type is always offered.
  - `GET /api/session/{id}/form` returns `{data = [pending forms]}`; `GET /api/session/{id}/form/{formID}` returns the same single-form shape (see fixtures).
  - Reply: `POST /api/session/{id}/form/{formID}/reply {answer = {q0 = "Casual"}}` returns 204, emits `form.replied` `{id, sessionID, answer}`, the question tool succeeds and the run continues to `session.execution.succeeded`.
  - Interrupt: `DELETE /api/session/{id}/form/{formID}?message=Interrupted%20by%20user` returns 204 and emits `form.cancelled` `{id, sessionID}`; `POST /api/session/{id}/interrupt` returns 200 `{interrupted = true}` and emits `session.execution.interrupted` `{sessionID, reason = "user"}`. Idle message outcome is `interrupted`, no files are written, and pending forms drop to zero.
- **Metadata PATCH.** `PATCH /api/session/{id} {metadata = X}` **replaces** the entire `metadata` object (unknown keys vanish if omitted). `metadata = null` is a no-op. `metadata = {}` clears it. A title-only PATCH leaves metadata untouched. To preserve unknown keys, read `metadata` first, set `metadata.companion`, and PATCH the full merged object.
- **Permissions of `companion-ask`** (probed with a test agent that copied the same frontmatter and calls tools regardless of prompt):
  - `edit` on `src/sample.lua`: denied (`{type = "permission.rejected", message = "Permission denied: edit"}`), file unchanged.
  - `edit` on `learning/concepts.md`: allowed.
  - `edit` on nested `docs/note.md`: allowed by `**/*.md`.
  - `edit` on root `PLAN.md`/`PINS.md`: **denied** by `**/*.md` (the glob needs a directory prefix). Fixed by adding an `edit "*.md" allow` rule in `opencode/agents/companion-ask.md`; after that root markdown edits pass.
  - `shell` with `rm src/sample.lua`, `echo hacked > src/sample.lua`, `git commit -am probe`: denied (`permission.rejected`, `Permission denied: shell`) when shell was blocklisted.
  - The learn-style blocklist was not enough: `shell` with PowerShell `Set-Content -Path src/sample.lua -Value 'hacked'` was **allowed** and overwrote the code file. After the decision to deny shell completely, `shell * deny` makes the shell tool unavailable to the agent; re-probing showed no shell tool offered, `Set-Content` could not run, and the code file stayed unchanged.
  - `subagent`: the subagent tool is not offered to an agent with `subagent * deny`; no child session was created (the model reported no such tool).
  - Real `companion-ask` turns: refused to edit code and to run `rm`, edited `learning/concepts.md` when asked, and answered the code question with the run succeeding.

### Decisions made after M0

1. **Version mismatch.** Use the running service and notify once when its version differs from the CLI version. Never restart the shared service from the plugin.
2. **Question-mode shell.** Deny `shell` completely in `companion-ask`. `read`, `grep`, `glob`, `web`, `question` and MCP tools stay; `subagent` stays denied.
3. **Multi-field forms.** One dialog per field (`n of m`), then send the full answer map after the last field. Cancelling any field cancels the remaining form.
4. **Root markdown glob.** `**/*.md` does not match root-level files, so `companion-ask` also allows `*.md`.

## OpenCode assets

Shipped under `opencode/` in this repo and linked or copied into `~/.config/opencode`:

- `opencode/agents/companion.md`. Auto-mode action agent. Tools allowed like Build. Prompt: do exactly what was asked, keep scope small, never make product or design decisions, ask through a form when an unspecified choice blocks progress, run the usual checks, do not commit or push unless asked, keep prose short, maintain the plan log through the plan skill, and append learning notes when the learning setup is in use.
- `opencode/agents/companion-ask.md`. Question agent. Same prompt rules plus read-only behavior. Permissions: allow `* *`, deny edit `*`, allow edit `learning/**`, `**/*.md` and `*.md` (root markdown such as `PLAN.md`/`PINS.md` is not matched by `**/*.md`), deny `shell *`, deny `subagent *`. Shell is denied entirely in question mode because the learn-style blocklist let PowerShell `Set-Content` rewrite a code file during the M0 probe (decision after M0).
- `opencode/skills/project-plan/SKILL.md`. Creates and grows `PLAN.md` in the spirit of `learning-plan`: basic initial overview such as stack and MVP, checklist, running log appended when the user makes a decision or plans a session. Separate from `learning-plan` and `PROJECT.md`.

Install method for personal use: link or copy from this repo into `~/.config/opencode/agents` and `~/.config/opencode/skills`. A small install script can come later.

## Neovim plugin layout

    lua/companion/
      init.lua             setup(), keymaps, commands
      app.lua              runtime controller: service policy, event routing,
                           runs, pin persistence, form queue, reconnect resync
      config.lua           option schema and defaults
      errors.lua           structured error helpers
      root.lua             project root detection
      util.lua             JSON, base64, URL/file-URI and child process helpers
      pins_file.lua        PINS.md append/parse format
      form_model.lua       pure choice-form logic (fields, options, validation)
      commands.lua         /new, /sessions, /model pickers and session actions
      opencode/
        service.lua        ensure service, read state, auth header
        http.lua           curl-based JSON calls and SSE stream
        events.lua         parse, dispatch, reconnect with injected provider
        agents.lua         agents, skills, models lookups
        sessions.lua       active session, create/switch, project map
        pins.lua           pin records, metadata merge, serialized writes
        messages.lua       message history, extract Q/A
        forms.lua          form list, reply, cancel
      ui/
        float.lua          shared float helpers, main editor window tracking
        input.lua          shared one-line floating input
        picker.lua         shared list and preview picker
        ask.lua            ask input view, ? mode, context capture
        slash.lua          slash completion instance and skill tokens
        pinboard.lua       top-right pinboard view, navigation, key delegation
        history.lua        answer history picker and read-only answer view
        form.lua           choice form dialog view, free-type input
        spinner.lua        thinking indicator
        notify.lua         notifications

    opencode/
      agents/companion.md
      agents/companion-ask.md
      skills/project-plan/SKILL.md

    docs/IMPLEMENTATION.md
    PLAN.md
    README.md
    tests/
      unit.lua             headless pure-logic tests
      support.lua          shared harness helpers for the integration/UI tests
      integration.lua      core plumbing against the real local service
      ui.lua               full UI flows against the real local service
      spike/               M0 spike scripts and fixtures

Dependency choices: no Neovim plugin dependencies. Pickers are custom floats like the demo so the plugin fits any config. `curl` is the runtime transport.

## Behaviour details

### Project root and active session

- Root is the nearest ancestor containing `.git`, `opencode.json` or `opencode.jsonc`, else the cwd.
- Plugin state file `vim.fn.stdpath("state") .. "/companion/state.json"` maps project root to active session ID.
- On the first prompt, load the mapping and verify the session with `GET /api/session/{id}`. If it is missing, create a session with agent `companion`, location root and companion metadata, then store it.
- `/new` creates a new session, stores the mapping and clears the pinboard.
- `/sessions` lists sessions for the directory, switches the active session and reloads its pins.
- `/model` lists models and calls `session.switchModel` on the active session.

### Ask box

- One-line floating input near the top, same look as the demo.
- Title context: `file | lines N-M` for selections, `file | whole file` otherwise. From a float, use the main editor window.
- File attachment: `file:` URI, `?start=N&end=M` for selections. Unnamed buffers send no file attachment. Verify encoding in the spike.
- Slash menu opens when the text starts with `/` or a token begins with `/`. It lists skills from `GET /api/skill` plus `/new`, `/sessions` and `/model`. Typing filters, arrow keys or `Tab` move, `Enter` picks, `Esc` closes the menu without closing the input.
- Picking a skill records a skill attachment and shows it as a token in the input. Commands run immediately when the input is only that command.
- Leading `?` switches the title to question mode. The `?` is stripped before sending. The plugin calls `session.switchAgent` with the right profile right before `session.prompt`.
- `Enter` sends, `Esc` cancels. The input closes, the spinner starts and the prompt goes out with attachments and skills.

### Answer capture and auto-pin

- Track the active session's run through events: execution started, text parts, tools, execution succeeded or failed, idle.
- On success, fetch messages after the last seen message ID and find the final assistant text. If the turn was a question or skill answer, create a pin and focus the pinboard. If it was a pure action with no final prose, do not pin.
- On failure, notify with the structured error and stop the spinner.
- Keep an in-memory timeline for the session: prompt, agent, skills, answer, message ID, pinned and saved flags.

Settled after the spike: fetch messages on completion and extract the final text from REST (`messages.final_answer`); events are used for progress, run completion and forms. Reconnect reconciliation reads the REST timeline and the `idle` message instead of trusting missed deltas.

### Pinboard

- Top-right floating window, width about 40 percent capped at 56 columns, height up to 24 rows. Scratch markdown buffer, read-only.
- Content starts with a blockquote header: pin n of m, saved or not saved, and the question. The answer follows.
- Keys: `[` `]` prev/next, `s` save, `x` unpin, `q` or `Esc` close, `j` `k` scroll.
- Auto-focus on a new pin. Closing with `q` or `Esc` keeps pins; reopening shows the remembered pin.
- `s` appends to `PINS.md` and marks the pin saved. File starts with `# Pinned answers`; entries are `## question`, answer, `---`.
- `x` removes the pin from the board and metadata; the last pin closes the board. Saved entries stay in `PINS.md`.
- Focus navigation wraps existing `<C-h/j/k/l>` mappings. From any editor window, `<C-k>` or `<C-l>` focuses or reopens the board when pins exist, otherwise runs the original mapping. From the board, `<C-h>` or `<C-j>` returns to the main window and keeps the board open; `<C-k>` or `<C-l>` does nothing. Default on, configurable off.

### Session metadata

    metadata.companion = {
      version = 1,
      active = true,
      pins = {
        {
          pinID = "p1",
          messageID = "msg_...",
          question = "...",
          saved = true,
          addedAt = 1720000000,
        },
      },
    }

- Read current metadata first, replace only `metadata.companion`, write back with `PATCH /api/session/{id}`. Preserve unknown keys regardless of merge semantics.
- Pin bodies reload from messages by `messageID`. Skip pins whose message is gone.
- Session titles: set a simple title at creation and refresh through OpenCode's own title behavior if available.

### History picker

- Left list and right preview floats, like the demo picker.
- Lists every assistant text answer in the active session, newest first, with markers for pinned and saved.
- Typing filters the list. `j`/`k` or arrows move, `Enter` opens the answer in the main window as a read-only buffer with `q` to return, `p` pins it to the board, `s` saves it to `PINS.md`, `q` or `Esc` closes.
- Data comes from `GET /api/session/{id}/message`, cached by message ID.

### Choice forms

- On `form.created` for the active session, open a centered float. Title shows the form title and n of m.
- Render fields in order. Options show a marker, number, label and description. `j`/`k` move, `Enter` or number keys pick.
- Free-type: a field with `custom = true` gets a "Type your own answer" option that opens a one-line input. Empty text is rejected. `Esc` in the custom input returns to the form. A string field without options opens the input directly.
- Submit sends `POST /api/session/{id}/form/{formID}/reply` with `{answer = {key = value}}`, closes the form and keeps the spinner until the run finishes.
- `Esc` on the form sends `DELETE /api/session/{id}/form/{formID}?message=Interrupted by user`, then `POST /api/session/{id}/interrupt`. The form closes, the spinner stops and nothing is pinned.
- On reconnect, reopen pending forms from `GET /api/session/{id}/form`.
- Multi-field forms: the built-in question tool puts several questions into one form (`q0`, `q1`, ...). Show one dialog per field, titled with the field's title and `n of m`; after the last field submit the whole answer map in one reply (decision after M0).

### Slash commands

- `/new`: create a session with the `companion` agent, project root, metadata marker and a title. Clear pins, close the board and close the input. Any run still active in the old session stays with that session.
- `/sessions`: list project sessions with title, model and updated time. `Enter` switches, reloading pins from metadata.
- `/model`: list models from `GET /api/model`. `Enter` calls `POST /api/session/{id}/model` for the active session.
- `/skill-id`: attaches the skill through `skills = { { id = "<id>" } }` on the next prompt.

### Learning capture

- Lives in the agent prompt, not plugin code. When a misconception, new concept or finding shows up, the agent appends to `learning/concepts.md`, `learning/mistakes.md` or `learning/questions.md` following the existing learn workflow conventions.
- The question profile allows markdown edits for this. Code and destructive shell stay denied.

## Error handling

- Missing `opencode` binary: notify once, keymaps report the reason.
- Service fails to start or dies: notify, stop spinner, leave the editor untouched. The next ask retries bootstrap.
- Event stream disconnects: reconnect with backoff, resync session, messages and pending forms.
- Prompt or execution fails: notify with the error, stop the spinner, keep the request for retry where practical.
- Session deleted in the TUI: next ask detects it and creates a fresh session.
- `PINS.md` deleted: recreate on next save.
- `PINS.md` open with unsaved edits: never overwrite; notify and skip reload.

## Milestones

Status (2026-12-29): M0-M6 implementation, tests, README, setup docs, default keymaps, live reload, MIT license, `:help companion` docs and the local lazy.nvim spec in the Neovim dotfiles are done. Published at https://github.com/gamon-m/companion.nvim. OpenCode assets are linked into `~/.config/opencode` (hard links for agents, directory junction for the skill) so repo edits are live. Daily use and refinement remain.

### M0: OpenCode V2 spike (done)

Scripts and notes under `tests/spike/`, no plugin UI yet.

- Bootstrap through `opencode api get /api/info`, read state file, call `/api/info` with Basic auth.
- Subscribe to `/api/event` with curl and capture frames for a prompt turn.
- Write draft agent files and the plan skill into a scratch project's `.opencode/agents` and `.opencode/skills`; confirm `/api/agent` and `/api/skill` list them.
- Create a session, switch agent, send a prompt with a file attachment with line range and a skill attachment, read messages and events, extract the final text.
- Trigger a real choice form from the companion agent, capture `form.created`, reply, capture the result; test cancel plus interrupt.
- Test `companion-ask` permissions: code edit denied, markdown edit allowed, shell denied, subagents denied.
- Verify metadata patch behavior and version mismatch handling.

### M1: OpenCode assets (done)

- Final agent markdown, permissions and the plan skill.
- Installed into `~/.config/opencode` (the dotfiles `opencode/agents/companion*.md` and `opencode/skills/project-plan/SKILL.md`) and verified through `GET /api/agent` and `GET /api/skill`.

### M2: Core client and session plumbing (done)

- service, http, events, messages, agents, forms and sessions modules.
- Reconnect and resync, session mapping, prompt sending, answer extraction, error paths.
- Release notes: OpenCode scans skills lazily per location (first lookups return partial lists), so `agents.skills` polls until two responses agree and remembers settled locations. Metadata PATCH replaces the whole object, so concurrency is serialized and in-flight pin writes win over stale GETs.

### M3: Ask box and pinboard (done)

- Ask float with context capture, `?` mode, thinking spinner, auto-pin and focus.
- Pinboard window, keys, `PINS.md` save, unpin, nav wrappers, persistence.

### M4: Slash menu, commands, history (done)

- Completion menu, skill attachments, `/new`, `/sessions`, `/model`.
- History picker with preview, open, pin and save.
- Skill tokens are stripped from the sent prompt text; the skill is attached by ID.

### M5: Forms and learning (done)

- Form dialog with one dialog per field, free-type, interrupt flow.
- Learning capture lives in both agent prompts; verified the question profile appends `learning/` notes without touching code.

### M6: Finish and wire in (done except daily use and publishing)

- Tests, README, setup docs, default keymaps.
- Local lazy.nvim spec added to `E:\Coding\dotfiles\nvim\lua\plugins\companion.lua`; Lua edits under `lua/companion/` auto-reload (and `:CompanionReload` reloads manually); OpenCode assets are hard links/junction into the dotfiles OpenCode config.
- Remaining: use it daily, refine, then publish.

## Testing

- `nvim --headless -u NONE -l tests/unit.lua` - pure logic: base64/URL/file-URI building, root detection, message extraction, metadata merge, pinboard state/save format, form field visibility and answer shapes.
- `nvim --headless -u NONE -l tests/integration.lua` - core plumbing against the real local OpenCode service in a scratch project: bootstrap, lookups, SSE events, session create/switch/delete handling, prompt/skill/file attachment, model switch, pins/metadata merge, reconnect, missing binary error. Makes real model calls.
- `nvim --headless -u NONE -l tests/ui.lua` - headless UI flows with real turns: ask box, context capture, slash menu and skill attachment, auto-pin, pinboard save/unpin/nav, `/model` filter, `/new`, `/sessions`, history (preview, open, pin, save, markers, filter), question mode + learning capture, multi-field form with custom input, empty custom rejection, interrupt, pending form restore, restart restore and missing binary error. Makes real model calls.
- `nvim --headless -u NONE -l tests/spike/run.lua` - M0 spike scenarios (fixtures under `tests/spike/fixtures/`).
- Manual checklist still worth a pass in a real TUI: ask from a visual selection, question mode, skill run, form answer and interrupt, save and unpin, reopen, history, `/new`, restart restore, learning capture, service failure.
