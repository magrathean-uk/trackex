# Security policy

## Reporting a vulnerability

Email <contact+trackex@magrathean.uk> with the subject `SECURITY: Trackex`. Do not open a public issue.

Describe the problem, the version (Settings > About > Build in the app; for the hub, the release you installed) and the steps to reproduce it. Use synthetic data. Never send real coordinates, location history, hub databases, bearer tokens, pairing QR codes or invitation codes, certificate private keys or unredacted logs.

## Scope

- The Trackex iPhone and Watch apps.
- The Trackex hub and its packaging.
- The hub API and pairing (`docs/api/hub-v1.md`).

## Design

- The hub serves HTTPS only, with a self-signed certificate that the phone pins by SHA-256 when it pairs. Background uploads use the same pin.
- Pairing uses a single-use invitation that expires. The hub stores only hashes of bearer tokens.
- On the phone the bearer token is kept in the Keychain for this device only and is never synchronised.
- The hub is meant for a private network: your LAN, or a VPN such as WireGuard or Tailscale when away from home. Do not expose it to the internet.
- The app has no third-party SDKs; Swift and Rust dependencies are pinned exactly and audited by `scripts/audit-deps.sh`.
