# trackex agent context

<!-- clean-development-policy:v6 -->
Purpose: Personal location and speed history: iPhone app, Apple Watch app and a self-hosted Rust hub; the main view is an all-time map of where the owner has been.

## Commands
- Build: `TODO`
- One test: `TODO`; full suite: `TODO`
- Lint and format: `TODO`

## Conventions
- Only what differs from the language and framework defaults.

## Project rules
- Approved targets follow `~/AGENTS.md`: reviewed integration/pushes and existing preview/test deployment; production remains reserved.
- Additional project constraints: TODO (concrete exceptions only; do not repeat the machine rules).
- Never: TODO

## Done when
- `TODO` (the acceptance command)

Multi-session work: `.plan/STATE.md` is the state of play; `.plan/DECISIONS.md` holds G's rulings.

<!-- plan-creator:begin -->
## Plan Creator workers
This repository is delivered through the Plan Creator skill. State lives in `.plan/` and belongs to the orchestrator.
- You are a worker when your prompt is a brief with a task id. Own only the files the brief names. Do not touch other modules, `.plan/` (except paths the brief names) or any branch other than your own.
- Run the verification command in your brief before reporting. Commit on your branch with a pathspec and a conventional commit message. Never push, never merge, never change branches.
- Finish with the RESULT block from the brief and nothing after it. Longer material goes to the work directory named in the brief.
- No time estimates or dates. UK English, hyphens not em-dashes, no emojis.
<!-- plan-creator:end -->
