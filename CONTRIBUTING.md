# Contributing

Trackex is developed by Magrathean UK Ltd, and the maintainer decides what goes in. Bug reports and well-scoped pull requests are welcome; for anything larger than a fix, open an issue first so you do not build something that will not be merged. Questions and problems: [SUPPORT.md](SUPPORT.md). Security issues: [SECURITY.md](SECURITY.md), never a public issue. Participation is covered by the [code of conduct](CODE_OF_CONDUCT.md).

## Build and test

Read [AGENTS.md](AGENTS.md) first: it lists the commands and the project rules. In short:

```sh
scripts/build-apps.sh                                   # apps, simulator, unsigned
scripts/swift-test.sh <TestTarget> --filter <pattern>   # one test
cargo test --manifest-path hub/Cargo.toml               # hub tests
scripts/lint.sh && scripts/lint-design.sh               # lint and design lint
scripts/gate.sh                                         # the whole local gate
```

- Every script needs `$CLEAN_DEV_BUILDS` and writes build output only under `$CLEAN_DEV_BUILDS/trackex`.
- There is no hosted CI except the code scanning (`codeql.yml`), and none is added. The other GitHub Actions workflow, `publish-hub.yml`, publishes the hub to PyPI when the maintainer raises the version in `hub/Cargo.toml` on `main`; only the maintainer edits that file's version. `scripts/gate.sh` is the gate and a change is done when it exits zero. It is heavy (Swift tests, app builds, dependency audit), so run the targeted test for your change first and the gate once at the end.
- A change needs a test that fails before it and passes after, unless it is documentation or a mechanical edit.

## Branches and commits

- Work on a branch named `task/<short-name>` and open a pull request against `main`.
- Commit messages follow Conventional Commits, as in `git log`: `fix(hub): ...`, `feat(map): ...`, `docs(api): ...`, `test(outbox): ...`, `chore(...)`. The scope is the area touched; the subject says what changed in the imperative, without a full stop. Reference an issue as `(#123)` at the end.
- One logical change per commit. Do not mix a refactor with a fix.

## Style

- UK English in docs and UI text; hyphens, never em dashes (`scripts/lint.sh` fails on one in markdown).
- User-facing text is short, plain and specific. Do not state the obvious or use marketing words.
- Colours and fonts come only from the design system in `Sources/TrackexUI/DesignSystem/`; `scripts/lint-design.sh` fails on a hard-coded colour or font elsewhere. The design is in [docs/design/DESIGN.md](docs/design/DESIGN.md).
- Swift: SwiftLint strict, Swift 6 strict concurrency. Rust: `cargo fmt`, clippy clean. Comments say why, not what the next line does.
- The hub API and device payloads are a contract ([docs/api/hub-v1.md](docs/api/hub-v1.md)); a change to them updates the schemas and fixtures, and an older hub must keep accepting what a newer phone sends.

## Data

Never commit coordinates, location logs, hub databases or backups, exported zones, tokens, keys or pairing codes, in code, tests, fixtures, issues or pull request text. Use fictional data. `gitleaks` and a history check run in the gate.

## Licences

- Trackex is AGPL-3.0-only. `REUSE.toml` records the licence and copyright of every file, and the few exceptions; check it with [`reuse lint`](https://reuse.software/) if you have the tool.
- Code copied from another project starts with a `Source: <donor> (...)` line and the donor is listed in [NOTICE](NOTICE). `tools/provenance/check.py` checks donors named in those headers and checks the licence header for identified MPL-2.0 files. See [docs/provenance.md](docs/provenance.md).
- A new Swift or Rust dependency needs an exact pin, must pass `scripts/audit-deps.sh` (licences allowed by `hub/deny.toml`) and, for a Swift package, a licence entry in `scripts/generate-third-party-legal.py`. Then run `scripts/generate-third-party-legal.py --write` and commit the regenerated files.

## Contributor terms

By opening a pull request, you agree to these terms for the material in it (your contribution):

1. **Sign-off.** Sign off every commit under the [Developer Certificate of Origin 1.1](https://developercertificate.org/) (`git commit -s`), using your real name.
2. **Licence.** You license your contribution under AGPL-3.0-only. You also give MAGRATHEAN UK LTD the right to license it on other terms.
3. **Your rights.** You may go on using your own contribution for any purpose. You are credited as its author in the Git history.
4. **Issues and comments.** Only pull requests are contributions. Magrathean claims no rights in issues, comments or discussions. If the maintainer wants to use code posted there, you will be asked to submit it as a pull request.
5. **Disclosure.** In the pull request, name anything you did not write yourself, with its source and licence, and any employer or client restriction.
6. **No obligation.** Magrathean need not accept or keep any contribution.

## Releases

Only the maintainer makes releases. A release's `SHA256SUMS` is signed with the release key in [RELEASE_SIGNING_KEY.asc](RELEASE_SIGNING_KEY.asc), and signed version tags use the same key; [Verifying a release](docs/releases/verification.md) has the details. Do not add CI, release automation or binary publication unless the maintainer asks.
