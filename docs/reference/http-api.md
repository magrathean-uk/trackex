# HTTP API

The hub's HTTP API is version 1. The full contract, with every rule, limit and error code, is [docs/api/hub-v1.md](../api/hub-v1.md); the JSON bodies have JSON Schemas in [docs/api/schemas/](../api/schemas/); the binary tile format is described in the contract itself. This page is a map of that contract, not a copy of it. Where they differ, the contract wins.

You do not need the API to use Trackex: the app is the only client. It is documented so that you can audit what the app and hub exchange, test a hub, or write a tool of your own against your own hub.

## Basics

- **Transport.** HTTPS only, TLS 1.3, on the port in the hub's configuration (8443 unless you chose another). The certificate is self-signed; clients pin the SHA-256 of the certificate, which `trackex-hub invite` prints as `tls_pin`.
- **Authentication.** Every `/v1/` route except `POST /v1/pair` needs `Authorization: Bearer <token>`. The token comes from pairing.
- **Bodies.** UTF-8 JSON, at most 4 MiB, and the whole body must arrive within 15 seconds or the request fails with 408 `request_timeout` (the app retries it). Errors use one envelope: `{"error":{"code":"...","message":"..."}}`.
- **Time.** Replies use UTC timestamps with `Z`. Days are local calendar dates (`YYYY-MM-DD`) computed from each point's own time zone offset.
- **Uploads.** Points are sent as GeoJSON batches with Trackex extensions, at most 1000 points per batch.

## Routes

| Method and path | Token | What it does | Contract section |
| --- | --- | --- | --- |
| `GET /healthz` | no | Liveness: `{"status":"ok"}` | Interface 6 |
| `GET /readyz` | no | Readiness: `{"status":"ready"}`, or 503 `not_ready` while the database is unavailable | Interface 6 |
| `POST /v1/pair` | no | Exchange an invitation code for a device id and bearer token | Interface 6 |
| `POST /v1/device/rotate` | yes | Replace this device's token | Interface 6 |
| `POST /v1/device/revoke` | yes | Revoke this device's token | Interface 6 |
| `POST /v1/ingest/overland` | yes | Upload a batch of points | Interface 2 |
| `POST /v1/ingest/watch-gaps` | yes | Upload a batch that also marks where the Watch dropped a fix inside a zone | [Restore recovery](../api/restore-recovery.md) |
| `GET /v1/days` | yes | List days with their figures, for a date range | Interface 4 |
| `GET /v1/days/{date}` | yes | One day's points at full resolution, all sources, with their route flags | Interface 4 |
| `DELETE /v1/days/{date}` | yes | Delete a day | Interface 5 |
| `POST /v1/points/delete-area` | yes | Delete every point inside a circle | Interface 5 |
| `POST /v1/points/delete-keys` | yes | Undo one import run | Interface 5 |
| `GET /v1/tracks` | yes | Simplified routes for a period, at one of four detail levels | Interface 4 |
| `GET /v1/tiles/summary` | yes | Which map tiles hold routes | Interface 4 |
| `GET /v1/tiles/{z}/{x}/{y}` | yes | One binary route tile of the all-time map | Interface 4 |

A hub with managed recovery configured (the `[recovery]` section, experimental in 1.0, [issue 272](https://github.com/magrathean-uk/trackex/issues/272)) also serves `GET /v1/history/status`, `GET /v1/history/deletions/{operation_id}` and `GET /v1/history/inputs/{operation_id}`, and adds recovery headers to history replies. They are specified in [restore-recovery.md](../api/restore-recovery.md).

The phone and Watch exchange their own payloads over the Watch connection; they are in the contract as interface 7. The Swift interfaces between the app's modules are in [swift-seams.md](../api/swift-seams.md).

## Schemas and fixtures

- [docs/api/schemas/](../api/schemas/) has one JSON Schema per body, for example `overland-batch.schema.json`, `pair-response.schema.json` and `days.schema.json`. `defs.schema.json` holds shared definitions.
- `fixtures/<area>/valid/` and `fixtures/<area>/invalid/` hold example bodies that must pass or fail their schema.
- `python3 tools/contract/check.py` validates every fixture against its schema. The local gate runs it.

## Worked example: check that a hub is up and which certificate it serves

Run these on the hub computer.

1. Ask the hub for its address and pin:

   ```sh
   trackex-hub status
   ```

   It prints one JSON line. The fields that matter here are `hub_url` and `tls_pin`:

   ```text
   {"version":"1.0.2", ... ,"hub_url":"https://192.0.2.10:8443","lan":true,"running":true, ... ,"tls_pin":"9f2c00000000000000000000000000000000000000000000000000000000f0d1", ...}
   ```

2. Ask the hub whether it is alive, using your `hub_url`. `-k` is needed because the certificate is self-signed:

   ```sh
   curl -k https://192.0.2.10:8443/healthz
   ```

   ```text
   {"status":"ok"}
   ```

3. Print the SHA-256 of the certificate the hub presents, with the host and port from your `hub_url`:

   ```sh
   openssl s_client -connect 192.0.2.10:8443 </dev/null 2>/dev/null | openssl x509 -outform DER | shasum -a 256
   ```

   ```text
   9f2c00000000000000000000000000000000000000000000000000000000f0d1  -
   ```

If the value matches `tls_pin`, the hub on that address is the one your phone pins. On a hub with managed recovery, `trackex-hub status` prints the same `tls_pin` (it does not open the database); `trackex-hub invite` prints it too. On Linux use `sha256sum` in place of `shasum -a 256`. The address `192.0.2.10` above stands for your hub's own address.

If the commands fail, see [Troubleshooting](../guides/troubleshooting.md).

## Compatibility

The API is versioned in the path (`/v1/`). Additions within version 1 (new routes, new optional fields, tile payload version 2) leave earlier replies unchanged, and an older hub answers an unknown route with 404 `not_found`, which the app handles. See [Versioning](../releases/versioning.md) for which app and hub versions work together.
