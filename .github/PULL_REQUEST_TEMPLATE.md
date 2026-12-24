## What and why

<!-- One or two sentences on the problem and the result. Link the issue: Fixes #123 -->

## Checks

- [ ] A test that fails without this change and passes with it (not needed for documentation)
- [ ] `scripts/lint.sh` and the targeted tests pass; `scripts/gate.sh` for anything that touches app, hub or contract
- [ ] No hosted CI added beyond the code scanning, no new dependency without an exact pin and `scripts/audit-deps.sh`
- [ ] UK English, no em dashes, colours and fonts only from the design system

Commands run, and anything skipped:

## Risk and recovery

<!-- Effect on stored history, pairing, privacy or compatibility with older apps and hubs. For a database or install change, how to roll back. -->

## Rights

- [ ] Every commit is signed off (`git commit -s`) under the [Developer Certificate of Origin 1.1](https://developercertificate.org/).
- [ ] Anything I did not write myself is listed below with its source, revision and licence.
- [ ] Any employer, client or confidentiality restriction is described below.
- [ ] No coordinates, location history, hub databases, tokens or pairing codes, in text or in files.

Sources, revisions and licences:

Security fixes: report them through SECURITY.md first, not here.
