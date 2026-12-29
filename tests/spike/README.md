# OpenCode V2 spike (M0)

Scripts that verified the V2 API against the real local OpenCode service on Windows. Results are recorded in `docs/IMPLEMENTATION.md`.

## Run

```sh
nvim --headless -u NONE -l tests/spike/run.lua [scenario ...]
```

Scenarios: `bootstrap`, `agents`, `turn`, `form_reply`, `form_multi`, `form_cancel`, `permissions`, `metadata`. With no arguments all run in order.

The runner:

- creates a fresh scratch project per run under `%TEMP%/opencode/companion-spike-<timestamp>` with `opencode.json`, sample files and project-local `.opencode/agents` + `.opencode/skills` copied from `opencode/`, plus a `companion-ask-probe` test agent that shares `companion-ask` permissions so tool calls reach the permission check;
- talks to the shared service through `curl.exe -K -` (Basic auth config on stdin, never in argv), and reads events from `GET /api/event` with `curl -sN`;
- keeps raw results in `%TEMP%/opencode/companion-spike-log`;
- writes sanitized captures to `tests/spike/fixtures/` (password, home path and scratch path are replaced with placeholders).

The LLM scenarios (`turn`, `form_*`, `permissions`) take a few minutes and make real model calls. `bootstrap`, `agents` and `metadata` are API-only.

## Files

- `lib.lua` - service discovery, curl HTTP/SSE helpers, scratch setup, sanitizing and fixtures.
- `run.lua` - the scenarios above.
- `fixtures/` - sanitized payloads captured from the real service: bootstrap info, agents, skills, session create/list, switch agent/model, turn events and messages, form created/pending/replied/cancelled, multi-field form, permissions, metadata PATCH behavior.
