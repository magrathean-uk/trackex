# trackex agent context

<!-- clean-development-policy:v6 -->
Purpose: Personal location and speed history: iPhone app, Apple Watch app and a self-hosted Rust hub; the main view is an all-time map of where the owner has been.

## Commands
All scripts need `$CLEAN_DEV_BUILDS` and write build output only under `$CLEAN_DEV_BUILDS/trackex`.
- Build: `scripts/build-apps.sh` (XcodeGen, then the iPhone app with its Watch app, unsigned, simulator destination); hub: `cargo build --manifest-path hub/Cargo.toml`.
- Hub builds and suites run on the Hostman Linux box (G, 2 Dec 2026), from the repo root because hub tests read `../../../fixtures`: `~/dev/records/hostman/bin/hostman-run trackex -- bash -c 'cd hub && RUSTUP_TOOLCHAIN=1.98.1 cargo test --locked -j "$HOSTMAN_JOBS"'`. Synthetic data only, never real history; remove large outputs afterwards. Swift and Watch work stays on the Mac.
- One test: `scripts/swift-test.sh <TestTarget> --filter <pattern>`; full suite: `scripts/swift-test.sh`; hub tests: `cargo test --manifest-path hub/Cargo.toml`.
- Lint and format: `scripts/lint.sh` (swiftlint strict, `cargo fmt --check`, no em dashes in markdown), `scripts/lint-design.sh` (no hard-coded colour or font outside `Sources/TrackexUI/DesignSystem/`), `scripts/audit-deps.sh` (`cargo audit`, `cargo deny check licenses` with `hub/deny.toml`, exact Swift pins, OSV advisory scan of the pins; `TRACKEX_AUDIT_OFFLINE=1` skips the OSV lookup with a warning); format Rust with `cargo fmt --manifest-path hub/Cargo.toml`.

## Project rules
- Local gates only: no hosted CI service is referenced anywhere. GitHub holds the public source repository (magrathean-uk/trackex) with Actions disabled; releases are attached there.
- The hub is deployed only in the infra-service shape approved in Q17: native service under its own service user, a port registered in the infra `ports.tsv` and bound to the WireGuard address only, its SQLite database in the nightly backup, and no DNS, resolver, WireGuard or network configuration touched.
- No third-party marks (Tesla, TeslaMate, Arc, Google and the like) in product names, subtitles, keywords or marketing copy (G, 2 Dec 2026); rules in `~/dev/records/research/legal/trademarks.md`.
- Never: reference a hosted CI service, write build output outside `$CLEAN_DEV_BUILDS/trackex`, or commit pilot logs, exported zones or coordinates.

## Done when
- `scripts/gate.sh` exits zero (swift tests, app builds, lint, design lint, gitleaks, dependency audit, provenance and contract checks), run through `~/.agents/skills/plan/scripts/hostload.sh`.

Multi-session work: `.plan/` is local and untracked; `.plan/STATE.md` is the state of play; `.plan/DECISIONS.md` holds G's rulings.

<!-- plan-creator:begin -->
## Plan Creator workers
This repository is delivered through the Plan Creator skill. State lives in `.plan/` and belongs to the orchestrator.
- You are a worker when your prompt is a brief with a task id. Own only the files the brief names. Do not touch other modules, `.plan/` (except paths the brief names) or any branch other than your own.
- Run the verification command in your brief before reporting. Commit on your branch with a pathspec and a conventional commit message. Never push, never merge, never change branches.
- Finish with the RESULT block from the brief and nothing after it. Longer material goes to the work directory named in the brief.
- No time estimates or dates. UK English, hyphens not em-dashes, no emojis.
<!-- plan-creator:end -->
