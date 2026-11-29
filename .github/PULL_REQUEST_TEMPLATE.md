## What and why

<!-- One or two sentences. Link the issue: Fixes #123 -->

## Checks

- [ ] A test that fails without this change and passes with it (not needed for documentation)
- [ ] `scripts/lint.sh` and the targeted tests pass; `scripts/gate.sh` for anything that touches app, hub or contract
- [ ] No hosted CI added, no new dependency without an exact pin and `scripts/audit-deps.sh`
- [ ] UK English, no em dashes, colours and fonts only from the design system

Do not paste coordinates, location history, hub databases, tokens or pairing codes into this pull request, in text or in files.
Security fixes: report them through SECURITY.md first, not here.
