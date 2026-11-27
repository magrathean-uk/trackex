# Contributing

Trackex is developed in a private repository by Magrathean UK Ltd. Outside contributions are not accepted at the moment; report problems through [SUPPORT.md](SUPPORT.md) or, for security issues, [SECURITY.md](SECURITY.md).

## Working on the code

- Read [AGENTS.md](AGENTS.md) first. It lists the commands and the project rules.
- Gates are local only. Run `scripts/gate.sh`; there is no hosted CI service and none is added.
- Build output goes only under `$CLEAN_DEV_BUILDS/trackex`.
- Colours and fonts come only from the design system (`scripts/lint-design.sh`); the design is in `docs/design/DESIGN.md`.
- Never commit coordinates, location logs, hub databases, exported zones, tokens or keys. `gitleaks` runs in the gate.
- UK English in docs and UI, hyphens rather than em dashes.

## Licences

- Trackex is AGPL-3.0-only. New code is under the same licence.
- Code copied from another project starts with a `Source: <donor> (...)` line and the donor is listed in [NOTICE](NOTICE). `tools/provenance/check.py` checks donors named in those headers and checks the licence header for identified MPL-2.0 files. See [docs/provenance.md](docs/provenance.md).
- A new Swift or Rust dependency needs an exact pin, must pass `scripts/audit-deps.sh` (licences allowed by `hub/deny.toml`) and, for a Swift package, a licence entry in `scripts/generate-third-party-legal.py`. Then run `scripts/generate-third-party-legal.py --write` and commit the regenerated files.
