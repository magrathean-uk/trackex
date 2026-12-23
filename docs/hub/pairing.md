# Pair your phone

Pairing gives your phone the hub's address, the hub's certificate fingerprint (which the phone pins, so it only ever talks to your hub) and a single-use code that it trades for its own key. You do it once per phone, on the same network as the hub (or over your VPN).

## 1. Make an invitation

| Hub | How |
| --- | --- |
| pipx | `trackex-hub invite --qr` (`trackex-hub setup` also ends with a code) |
| Mac app | menu bar > **Pair a Phone** (the window shows the QR code; **New Code** makes another). **New Code** and closing the window cancel the code before it, so keep the window open until the phone is paired |
| Debian | `sudo trackex-hub invite --qr` |
| Docker | `docker compose exec hub trackex-hub invite --qr` |

A QR code is valid for 15 minutes, and an invitation without `--qr` (a single line of text) for an hour. `--minutes <n>` sets another lifetime, up to 1440 (a day). The code works once. Treat it like a password until it is used: anyone on your network who has it before your phone can pair a device of their own. If somebody else may have seen a code, `trackex-hub invite --cancel` ends every code that has not been used; then make another.

If the terminal is too narrow for the QR code, `invite --qr` says so and writes nothing. Widen the window, or use `invite` without `--qr` and paste the line instead.

Example, for a pipx hub:

```sh
trackex-hub invite --qr
```

The terminal draws a QR code, then prints one line. Keep both until the phone has paired. Below them it shows the certificate's fingerprint, grouped as on the phone, and says so if the hub does not answer at the moment:

```text
{"hub_url":"https://192.168.1.20:8443","tls_pin":"<64 hex digits>","code":"<single-use code>","expires_at":"2026-01-01T12:15:00Z"}
trackex-hub: certificate fingerprint 9F 2C 41 D0 <28 more pairs>
```

## 2. Scan it in Trackex

1. Trackex shows **Pair with your hub** until it is paired.
2. Choose **Scan QR Code** and point the camera at the QR code, or choose **Paste Invitation** to paste the line. **Choose Photo** reads the QR code from a screenshot or photo instead. Trackex then shows the hub's host, the first half of its certificate fingerprint and how long the invitation stays valid, the same review as first setup; compare them with your hub. **Edit** shows the raw text. **Pair** stays greyed out until the invitation reads as a valid, unexpired one, and an expired invitation says so. If a photo holds several Trackex invitations, Trackex asks which one.
3. Choose **Pair**. Trackex pairs and starts uploading.
4. When iPhone asks whether Trackex may find devices on your local network, choose **Allow**. Without it the phone cannot reach a hub on your LAN.

Once the phone has paired, the Mac's **Pair a Phone** window shows a neutral note and stays open. Choose **Done** to close it.

## Paired devices

```sh
trackex-hub devices              # list paired phones and watches
trackex-hub revoke <device-id>   # stop one from uploading or reading
```

`devices` prints one row per device:

```text
device_id	name	paired	expires	status
3f2b8c1e-5d4a-4e7b-9a60-1c2d3e4f5a6b	Example iPhone	2026-01-01T09:00:00Z	2026-01-31T09:00:00Z	active
```

A phone that keeps using the hub renews its own key: it lasts 30 days from last use, and never more than 180 days from pairing.

Use the same `sudo` or `docker compose exec hub` prefix as above. On a Mac, run the command inside the app ([install-mac.md](install-mac.md)).

Both work while the hub runs. On a hub with recovery set up, `revoke` waits for the request in flight (up to 10 seconds), and requests that arrive during the revocation itself get a brief "history unavailable" answer that the phone retries; if the hub stays busy, run it again.

Recovery (managed history) is experimental in 1.0. On such a hub `revoke` first checks that the config names the authority the running hub uses and that its credential record can be written; if either fails it revokes nothing and exits with an error. A pairing whose record cannot be written fails, and the phone needs a new invitation. A rollback of the hub's volume can still bring back a phone's previous key after **Pair again** or a key rotation, so revoke a lost phone rather than relying on rotation. See [Managed recovery](maintenance.md#managed-recovery).

Pairing again from the same phone revokes its previous pairing by itself. **Unpair** asks the hub to revoke the phone, and says so when the hub did not confirm it. A lost or erased phone, or one that was unpaired while the hub was out of reach, stays on the list: find its old entry with `trackex-hub devices` and remove it with `trackex-hub revoke <device-id>`.

## If pairing fails

The app's messages and their fixes are in [troubleshooting.md](../guides/troubleshooting.md#pairing-fails). In short:

- **Expired or already used**: make a new invitation.
- **Cannot reach the hub**: the phone must be on the same network as the hub or connected through your VPN, and Local Network access must be on (iPhone Settings > Privacy & Security > Local Network > Trackex).
- **Too many attempts**: after repeated wrong codes from one address the hub makes that address wait before it tries again. A correct, unused invitation always works.
- **The hub's address changed**: phones connect to the address they paired with. Give the hub a fixed address (a DHCP reservation) or a name. If the hub computer has a new address, put it in both `bind` (keep the port) and `advertise_host` in `config.toml`, restart the hub, then pair again ([configuration.md](configuration.md#where-the-file-is)).
