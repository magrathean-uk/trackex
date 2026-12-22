# trackex-hub

The self-hosted hub for Trackex: the Trackex app on your iPhone and Apple Watch uploads where you
have been, and the hub on a computer at home stores it and serves the all-time map back to the
phone. One program, one SQLite database, HTTPS with its own certificate that the phone pins when
it pairs. Nothing leaves your network.

You need the free Trackex app for iPhone: <https://apps.apple.com/app/id6842465010>. Guides for
pairing, upgrades and backups: <https://magrathean.uk/solutions/trackex/docs/>.

## Install

On macOS, Linux or Windows through WSL2, with [pipx](https://pipx.pypa.io):

```bash
pipx install trackex-hub
trackex-hub setup
```

`setup` writes a LAN configuration, installs the hub as a service for your user (a LaunchAgent on
macOS, a systemd user service on Linux), starts it, waits until it answers and prints a QR code.
Open Trackex on the phone and scan it. Run `trackex-hub setup` again at any time to check the
service and get a new code.

- `trackex-hub invite --qr`: another pairing code.
- `trackex-hub status`: the hub's state as one JSON line.
- `trackex-hub setup --uninstall`: stops and removes the service and keeps your data;
  add `--delete-data` to remove the database too.
- `pipx upgrade trackex-hub`, then `trackex-hub setup`: upgrade and restart.

The hub accepts connections only from private (LAN) addresses. Wheels are built for macOS
(Apple silicon and Intel) and Linux (x86_64 and aarch64, any glibc or musl distribution).

## Licence

AGPL-3.0-only. The wheel carries LICENSE, NOTICE (the source offer) and
THIRD-PARTY-NOTICES.md (every crate the hub is built from, with its licence).
