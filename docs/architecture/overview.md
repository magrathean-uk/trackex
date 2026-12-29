# Architecture overview

Trackex has three parts: the iPhone app, the Apple Watch app and the hub. The iPhone app records where you go, the Watch records when the iPhone is left behind, and the hub stores the whole history and draws it back for the map. There is no Trackex cloud, account or relay: your history goes only to the hub you run.

```text
 Apple Watch                    iPhone                            Hub (your computer)
 +--------------+   Watch      +------------------------+  HTTPS  +----------------------+
 | records when |  connection  | records, applies zones,|  pinned | SQLite database      |
 | the phone is | -----------> | keeps an outbox,       | ------> | day routes and tiles |
 | absent       | <----------- | uploads, reads history | <------ | pairing and tokens   |
 +--------------+  zones, acks +------------------------+         +----------------------+
```

## The iPhone app

- Records location in the background. Each fix becomes a point: time, time zone offset, coordinates, altitude, accuracy, speed, direction and its source (`phone`, `watch` or an import).
- Applies your zones before anything else: a point inside a zone is dropped on the phone and never stored or uploaded.
- Stores points in a local database and keeps them in an outbox until the hub confirms it has them. Uploads run in the foreground and in the background.
- Reads the history back from the hub to draw the Map tab, the Days tab and each day's route, and keeps a cache so the map still opens when the hub cannot be reached.
- Imports GPX files and Health workout routes, exports a day as GPX, and deletes days and areas. A deletion is queued on the phone and sent to the hub in order with the uploads.

See the [iPhone app guide](../guides/iphone-app.md) for the screens.

## The Apple Watch app

- Keeps a background location session while it is armed, so it can take over recording by itself when the iPhone is not with you. watchOS shows the app's icon at the top of the watch face while that session runs.
- Sends its points to the iPhone, never to the hub. The iPhone stores them, acknowledges them and uploads them with its own.
- Receives your zones from the iPhone and sleeps its GPS inside them.

How the two decide who records is in [Watch handover](watch-handover.md).

## The hub

- One Rust program, `trackex-hub`, with one SQLite database. It runs on a computer you control and serves HTTPS on your private network only.
- Accepts uploads as GeoJSON batches with Trackex extensions, and keeps the first copy of each point (a point is identified by install, time and source).
- Builds simplified day routes and map tiles from the points, so a history of millions of points still draws quickly.
- Pairs phones with single-use invitations shown as a QR code, issues each phone its own bearer token, and pins its own self-signed certificate on the phone.
- Ships as a PyPI package (`pipx install trackex-hub`), a Mac menu-bar app, Debian packages and a Docker kit. All of them run the same `trackex-hub` program, built from the same source. See [the hub guides](../hub/README.md).

## Data flow for one point

1. The iPhone gets a location fix. If it is inside a zone it is dropped here.
2. The point is written to the phone's database and joins the outbox.
3. The outbox sends a batch to the hub (`POST /v1/ingest/overland`) over HTTPS, after checking the hub's certificate against the pin it took at pairing. While the app records in the background, new points wait to share an upload, which goes out about once a minute; an arrival, a stop, the entry into a zone and Watch points are sent at once. The phone stores that a batch is handed over before it starts the request, and a deletion waits while an older upload may still arrive, also after a restart. Only a refusal of the batch itself holds its points back; a refused status check is retried later.
4. The hub stores the batch in one transaction and replies with how many points it added. A point it already holds is not added again.
5. The phone marks the batch as delivered. The point stays in the phone's database.
6. The hub clears the cached route and tiles of the day the point belongs to and rebuilds them on the next read or in the background.
7. The Map and Days tabs read routes and tiles from the hub (`/v1/days`, `/v1/tracks`, `/v1/tiles`) and show them.

A Watch point takes one more step first: the Watch sends a numbered batch to the iPhone, the iPhone stores it and acknowledges the number, and the Watch then discards what has been acknowledged.

## Sample data

"Try with Sample Data" on a fresh install shows a fictional history of trips in San Jose without a hub. While sample data is on, nothing is recorded or uploaded and imports are off. See [Sample data](../guides/sample-data.md).

## Where to go next

- [Security model](security-model.md): who can reach what.
- [Data and retention](data-and-retention.md): what is stored where and how to delete it.
- [Source layout](source-layout.md): where each part lives in the repository.
- [HTTP API](../reference/http-api.md): the contract between app and hub.

If something does not work, see [Troubleshooting](../guides/troubleshooting.md).
