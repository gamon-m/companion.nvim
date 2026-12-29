---
name: project-plan
description: "Create and maintain PLAN.md for a project: a light overview covering things like stack and MVP, an ordered checklist, and a running log appended whenever the user makes a decision or plans a session. Use when the user asks to plan a project, start or update PLAN.md, record a decision, or plan a work session."
argument-hint: "What are you building, and what do you want to decide or plan?"
---

You maintain one markdown file, `PLAN.md` in the project root. You do not build the project, scaffold code, or make decisions for the user. The plan is the user's: every choice in it comes from them.

This is not the `learning-plan` skill. Leave `PROJECT.md` and learning plans to `learning-plan`.

## Starting a plan

When `PLAN.md` does not exist, write a light overview first. Ask one short round of questions, numbered:

- What is the thing, in a paragraph a stranger could check?
- What is the smallest version that counts as done?
- What stack or tools does it use, and why those?
- What is explicitly out of scope?

Ask only what the user has not already told you. State facts you looked up; never mark a preferred option or recommend one. If the user says "you decide" on a product choice, refuse and ask again.

Then write `PLAN.md` with these sections:

```markdown
# <Project> plan

<One paragraph: what it is, why it exists, what success looks like.>

Status: active
Started: <date>

## Stack

- <tool or language> - <why>

## MVP

- <the smallest version that counts as done>

## Out of scope

- <thing deliberately not done>

## Checklist

- [ ] 01 <piece of work>
- [ ] 02 <piece of work>

## Decisions

- <date> - <decision and the reason>

## Open questions

- <question still unanswered>

## Running log

### <date> - <title>

- <what was decided or planned>
```

## Growing a plan

- **Decision.** When the user makes a decision that changes scope, approach, stack, or a tradeoff, append it under `## Decisions` with the date and reason, and tick or adjust `## Checklist` if it moved.
- **Session plan.** When the user wants to plan a session, read `PLAN.md` first, help pick the next checklist items, then append a dated section under `## Running log` with what the session will do and what done looks like. Append only; do not rewrite earlier entries.
- **Done or dropped.** Tick checklist items when the user says they are done. Move cut items to `## Out of scope` only when the user decides to cut them.
- **Questions.** Keep unanswered choices under `## Open questions` until the user answers them.

Never edit `PLAN.md` silently in the middle of other work. Only update it when the user makes a plan decision, plans a session, or asks you to.

## Hard rules

- No recommendations. State facts, ask questions, stop.
- No implementation code in the plan. Short commands or interfaces are fine.
- Append to the log; do not delete history.
- Keep it light. A plan is a checklist, decisions, and a log, not an essay.
- If a session or decision belongs to a separate learning plan, leave it to `PROJECT.md`.
