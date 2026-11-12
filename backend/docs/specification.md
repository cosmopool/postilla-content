# Story feed backend

Tells the app which stories were published since it last asked. The app sends the newest cursor it has; the backend answers with the id and sha256 of every story published after it. The app then downloads each one (`.tilla.gz` and `.opus`, format in [TILLA.md](../../docs/TILLA.md)) from the R2 bucket.

The backend never serves story files. They live in Cloudflare R2; the backend only holds their metadata and links in a local SQLite.

## Cursor

The cursor is a publish counter, a `u32`. Every publish takes the next value (`max(cursor) + 1`, the first publish gets 1) and stores it in the story's row.

- A new story gets a new cursor.
- A republished story (same id, new sha256) gets a new cursor too, replacing its old one. Its old value is never reused, so the cursors in the table can have gaps.
- A republish with the same sha256 changes nothing and keeps the cursor.

So `cursor > X` is exactly "published or corrected after the app's last sync". The app stores the largest cursor it received and sends it next time.

## Endpoints

### `GET /stories?since=<cursor>`

`since` is a decimal `u32`. When it is missing it counts as 0, which returns every story. Any other value gets a 400.

The response is `200`, `Content-Type: application/octet-stream`. The body is big-endian (network byte order), with no padding (the same conventions as TILLA.md):

| Field | Type | Value |
|---|---|---|
| `magic` | 4 bytes | ASCII `FEED` (`46 45 45 44`) |
| `version` | `u8` | `1` |
| `count` | `u32` | Number of records that follow |

Then `count` records, ascending by `cursor`, one per story:

| Field | Type | Value |
|---|---|---|
| `id` | 16 bytes | Story UUID, its 32 hex digits as bytes in written order |
| `sha256` | 32 bytes | sha256 of the story's `.tilla.gz` |
| `cursor` | `u32` | The story's cursor |

Each record is 52 bytes, so the body is `9 + 52 × count` bytes. When nothing is new the body is the 9-byte header with `count` 0. The last record's `cursor` is the new value the app stores.

The app builds the download URLs from the id. The links stored in the database stay server-side.

### `POST /stories`

Publishes or republishes one story. The pipeline calls it after uploading the files to R2.

Auth: `Authorization: Bearer <token>`, where the token is env `POSTILLA_PUBLISH_TOKEN` and is compared in constant time. A missing or wrong token gets a 401 before the body is read.

Body, big-endian:

| Field | Type | Value |
|---|---|---|
| `id` | 16 bytes | Story UUID |
| `sha256` | 32 bytes | sha256 of the `.tilla.gz` |
| `tilla_url` | `str` | R2 URL of the `.tilla.gz` |
| `opus_url` | `str` | R2 URL of the `.opus`; `''` for a story without narration |

`str` is a `u32` byte length followed by that many bytes of UTF-8.

The boundary parse is the only code that reads the body. It rejects with 400 when any of these fail:

1. Every length fits in the body, and no bytes are left after `opus_url`.
2. Both `str` fields are valid UTF-8.
3. `tilla_url` is not empty.

The response is `200`, and its body is the story's cursor as a `u32` (4 bytes): the new one, or the existing one for a same-sha no-op.

### Status codes

| Code | When |
|---|---|
| 200 | Success |
| 400 | Bad `since` or a POST body that fails the parse |
| 401 | Missing or wrong bearer token on POST |
| 404 | Any other path |
| 405 | Any other method on `/stories` |
| 500 | SQLite error |

## Database

```sql
CREATE TABLE story (
  id        BLOB PRIMARY KEY,           -- 16 bytes
  sha256    BLOB NOT NULL,              -- 32 bytes
  cursor    INTEGER NOT NULL UNIQUE,
  tilla_url TEXT NOT NULL,
  opus_url  TEXT NOT NULL
) WITHOUT ROWID;
```

The `UNIQUE` on `cursor` gives the index the GET query uses (`WHERE cursor > ? ORDER BY cursor`).

A publish runs in one `BEGIN IMMEDIATE` transaction: read the current row, then, if the sha256 differs or the row is new, read `coalesce(max(cursor), 0) + 1` and upsert. The write lock keeps two concurrent publishes from taking the same cursor.

## Process

- A self-contained Zig project in `backend/`, with its own `build.zig` and `build.zig.zon`. It vendors the same SQLite amalgamation as the pipeline.
- Thread per connection on `std.http.Server`. Each thread opens its own SQLite connection; the database runs in WAL mode with a busy timeout so reads never block on a publish.

## Tests

Integration tests through HTTP only (see `.agents/rules/testing.md`). Each suite gets a free port and a temp SQLite file. Fuzz tests with fixed seeds cover the POST body parse and the HTTP head, since both are hostile input.

## Open

Not decided yet:

- Config: port, database path and bind address (env vars or arguments, and their defaults).
- The R2 key layout the app uses to build URLs from the id (for example `stories/<id>.tilla.gz`), and whether the sha256 should be part of the key so caches never serve a stale file.
- Whether the POST body needs its own magic and version like the GET response.
- Deployment: where the backend runs and how the database is backed up.
