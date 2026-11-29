# HTTP API

Base path: `/api/v1`. All endpoints except registration/login require
`Authorization: Bearer <token>`. Bodies are JSON unless noted. Errors:
`{"error":"code","message":"..."}` with a 4xx/5xx status.

The server cannot decrypt names or manifests. `name_enc` and
`sealed_manifest` are base64-encoded client ciphertext.

## Guarded file/folder Copy

`POST /files/{source}/copy-checked` publishes one same-account current file,
returning 201 `{id, revision_id}`. It requires authenticated ciphertext preparation,
complete source/destination snapshot guards and explicit complete chunk references.
See [the Copy protocol](COPY-DESIGN.md) for exact fields, bounds, transaction/GC
locking, collision policy, error semantics and ambiguous-response handling.
That endpoint intentionally rejects folders. For atomic recursive folder Copy,
use `GET /files/{source}/copy-tree-snapshot`,
`GET /copy-tree-destination?parent_id=…` (omit the parameter for root), then
`POST /files/{source}/copy-tree-checked` with the complete `source` snapshot,
complete destination `siblings`, destination `parent_id`, and prepared `nodes`.
The server remaps parents and publishes all nodes, complete references and events
in one guarded transaction. Returns 201 `{id}` for the new root. Trees are bounded
to 256 nodes and depth 31; the publication body is at most 12 MiB, with additional
metadata/reference limits detailed in the Copy design. There is no truncated
success, legacy fallback or automatic retry for either protocol.

## Identity

| Method | Path | Body |
|---|---|---|
| POST | `/auth/register` | `{account_id, email, verifier, keyfile, recovery_kit?, device:{id,platform,public_key}}` |
| POST | `/auth/login` | `{email, verifier, device?}` → `{token, keyfile, account_id, ...}` |
| GET | `/auth/lookup?email=` | resolve account id so a new device can derive the account-bound verifier (rate-limited) |
| GET | `/setup/status` | `{setup_required, registration_allowed}`; used for first-run setup |
| POST | `/tokens` | mint an additional 90-day token for the authenticated account `{label}` → `{token, expires_at}` |
| POST | `/auth/logout` | — |
| GET | `/me` | account, quota, usage, devices |
| GET | `/devices` | device list |
| GET | `/devices/duplicate-report?after=<uuid>` | read-only account device/key/root report, 100 rows and `next` cursor |
| POST | `/devices/{id}/retire` | `{canonical_device_id, expected_revision, canonical_revision}`; mark one identical-key duplicate retired, invalidate its tokens, retain all roots/files |
| POST | `/devices/{id}/restore` | same guarded body; clear retirement only, never restore revoked credentials |
| DELETE | `/devices/{id}` | revoke device + tokens; response says key rotation is required |
| GET | `/account/keyfile` | `{keyfile, recovery_kit}`; both are client-encrypted |
| POST | `/account/keyfile` | `{keyfile, expected_epoch, recovery_kit?}` → `{epoch, already_applied?}` |

`verifier` is the 64-hex Argon2id value from
`nntdrive_crypto::derive_auth_verifier(password, account_id)`. Passwords are
never sent. The first registered account becomes administrator if no account
exists; afterwards registration is disabled unless `NNTDRIVE_ALLOW_REGISTRATION=1`.

`/account/keyfile` stores only client-encrypted material. A publish must carry
exactly the next epoch after `expected_epoch`; when the account already stores a
recovery kit the same request must carry the kit minted for the new epoch,
otherwise it is refused with 409 so the stored kit can never fall behind the
keyfile. Repeating an applied publish is idempotent.

`device.id` is optional. Authentication returns the resolved `device_id`; clients
must retain a stable install public key and prefer the returned ID. Missing or
unknown IDs reuse the unique same-account key match, including its existing root;
otherwise a new identity is inserted. Known IDs require the enrolled key (409 on
mismatch); foreign or revoked IDs/unique revoked key matches return 401. Multiple
legacy key matches return 409 unless an explicit matching live ID is supplied.
Resolution and insertion serialize per account across current backend replicas;
old backend/direct database writers do not honor this application gate. No
legacy duplicates or roots are automatically merged/deleted. Login without any
`device` continues to mint a device-less token. Flutter now persists the enrollment
ID/public key per endpoint/account. Non-revoked retired rows are excluded from
missing/unknown-ID resolution; explicit retired IDs return 401. Revoked retired
rows remain in resolution so retirement cannot bypass security revocation.

See [duplicate-device repair](DEVICE-REPAIR.md) for the full report, guarded
retirement/reversal protocol, conflicts and manual account-owner review. Both
identities must have identical valid stored keys and be live; self/current-device,
retired canonical, dependency chains and stale revisions are refused (409),
foreign/absent IDs return 404. Reports and repair are same-account even for admins.
`/me` and `/devices` add `retired_at`, `retired_to` and `repair_revision` without
hiding retained rows. Restoration cannot undo security revocation and never
resurrects old tokens. Old clients generated distinct keys as well as IDs; these
cannot be identified as one install from names/platforms and are not merged.

Legacy `device.name` input is accepted but discarded, not stored or echoed.
`/me` and `/devices` return `Device` in compatibility name fields. Migration 0008
retains `devices.name`, scrubs its live values and normalizes inserts/updates to
`Device`, including old-backend writes. Private display labels are only the
existing sealed device-root `name_enc`; no new ciphertext format is introduced.
Older clients can still transmit plaintext names to an older backend; historical
backups and WAL are not scrubbed by this migration.

## Fixed account roots

| Method | Path | Body | Purpose |
|---|---|---|---|
| POST | `/roots` | `{kind:"global"\|"device", node_id, name_enc}` | create the account's Global root or the current device's root, once |
| GET | `/roots` | — | every fixed root of the account, Global first |

`/roots` is inert until a client bootstraps: the backend never seals a name, so
the first unlocked client sends the sealed `name_enc` exactly like any other
folder. Both kinds are ordinary top-level (root-level) folder nodes, so existing
clients already list and browse them; the mapping row only marks them fixed.

`node_id` is required and must be chosen by the client. Sealed names are bound to
the node ID as authenticated data, so the server cannot pick the ID: it would
store an envelope no client could open. The client generates the UUID, seals the
name for it, and the server records that ID. A missing or nil `node_id` is `400`;
an ID already used by any file is `409`.

Bootstrap is idempotent. A repeat from the same client, a second client or a
reinstall returns `200` with the original `node_id` and sealed `name_enc`, so all
clients converge on one envelope; only the first caller gets `201`. A `device`
root requires a device-bound token (`400` otherwise) and is keyed to the
registered device ID, not a hostname. Concurrent callers serialize on the
account namespace lock and one Global row / one root per device are enforced by
partial unique indexes.

Listed roots include `root_id`, `kind`, `node_id`, `name_enc`, `created_at`,
`device_id`, `device_name`, `device_platform`, `device_last_seen_at`,
`device_revoked`, `device_retired`, `device_retired_at`, `device_retired_to` and
`stale`. Retirement also marks a root stale but never hides or reassigns it.
`device_name` is a deprecated placeholder (`Device`
for device roots, null for Global), never the private display label; clients
open `name_enc` locally. A device root stays listed after its device goes
offline or is revoked; `stale` is a coarse marker computed from a revoked device
or a `last_seen_at` older than 24 hours, which only advances on login/enrollment
(not per request), and is informative only.

Device roots allow `POST /files/{id}/rename` through the existing guarded
ciphertext/sibling-snapshot protocol. It changes only the sealed label and
namespace revision/event, not the node ID, parent, content versions or subtree.
Global remains unrenameable (`409`). All fixed roots still reject moves,
deletes and legacy `PATCH /files/{id}` name/deleted changes with `409`;
favourite changes remain allowed. Copying into a root is normal folder behaviour.

The current Flutter client requires user confirmation after unlock before file
browser entry, uploads or scheduled sync. This is a client admission policy, not
a new server confirmation flag: only an identity-scoped local boolean is stored
(server/account/device/root), with OS-derived editable suggestions kept local.
A new authenticated device ID requires confirmation again. New uploads/folders
from My files target the current device root; Global requires explicitly opening
it. Renaming a label never moves existing files or local subscription paths;
legacy folders move only through an explicit guarded move.

## Files

| Method | Path | Purpose |
|---|---|---|
| GET | `/files?parent_id=<uuid>` | list encrypted nodes in a folder |
| POST | `/files` | `{id,parent_id,name_enc,is_dir}` |
| PATCH | `/files/{id}` | `{name_enc?,favorite?,deleted?}` (delete is a tombstone) |
| POST | `/files/{id}/move` | `{parent_id}` (cycle-checked) |
| GET | `/trash` | deleted top-level nodes with their retention deadline |
| POST | `/files/{id}/restore` | `{parent_id?}` (see Trash below) |
| GET | `/files/{id}/versions` | revision metadata |
| POST | `/files/{id}/versions` | `{revision_id,parent_revision,base_revision,size,sealed_manifest}` |
| POST | `/files/{id}/versions/{revision}/restore` | make an earlier revision current again |
| GET | `/files/{id}/manifest?revision=<uuid>` | raw sealed manifest bytes |

`base_revision` provides optimistic concurrency: a mismatch returns `409`.
A version is only visible after commit; clients must upload all chunks first.
A `revision_id` is single-use per file: retrying a commit that already landed
(the response was lost, for example) returns `409` without storing a second
version, bumping the file revision again or publishing another event, so a
client can refresh and see its own version instead of retrying blindly.

### Version restore

`POST /files/{id}/versions/{revision}/restore` moves the file's current pointer
back to a revision that already exists. It uploads, downloads and deletes
nothing: every version row and its chunk references stay, so the content that
was current before the restore can be restored in turn. The response is
`{"restored": true, "unchanged": false, "revision": "<uuid>"}`, or
`{"restored": false, "unchanged": true, ...}` when that revision was already
current. Each restore publishes one `version` event with `{"restore": true}` so
other devices refresh through their normal sync path.

The call is tenant-scoped and takes the account namespace lock before it reads
the file, so another account's file or revision answers `404` rather than
revealing ownership. A folder (`400`), a file in the trash (`409`, restore it
from the trash first) and a revision whose content references are still pending
(`409`) are refused. Nothing here exposes a sealed manifest: the stored bytes
are served later by `GET /files/{id}/manifest?revision=<uuid>` exactly as they
were committed.

## Trash

Deleting is logical and keeps every version. `PATCH /files/{id}` with
`deleted: true` marks the node and all of its still-live descendants with one
`deleted_at` timestamp, so a deleted folder never leaves orphaned children in
the namespace. The retention window bounds what the trash view offers to
restore; ordinary deletion never purges anything.

`GET /trash` returns the account's deleted nodes whose parent is not deleted,
newest first:

```json
{
  "retention_days": 30,
  "files": [
    {
      "id": "uuid",
      "parent_id": "uuid-or-null",
      "name_enc": "<sealed envelope>",
      "is_dir": false,
      "size": 1048576,
      "deleted_at": "2026-11-15T00:00:00Z",
      "expires_at": "2026-12-15T00:00:00Z",
      "days_left": 30,
      "expired": false,
      "parent_present": true
    }
  ]
}
```

`POST /files/{id}/restore` clears the flag for the node and its deleted
descendants and publishes a `restore` event. The body is optional:

| Body | Effect |
|---|---|
| omitted | keep the original parent; `409` if that parent is gone |
| `{"parent_id": "<uuid>"}` | restore into that live folder of the same account |
| `{"parent_id": null}` | restore to the account root |

A destination that is a file, a deleted node, another account's node or inside
the restored subtree is refused (`400`/`404`/`409`). An item deleted longer ago
than `retention_days` cannot be restored and returns `410`. Restoring something
that is not deleted returns `409`. `retention_days` comes from
`NNTDRIVE_TRASH_RETENTION_DAYS` (default 30).

The window is also enforced without a client: a daily `trash_purge` background
job permanently deletes the metadata of trashed top-level nodes whose deadline
has passed, with the same rules and events as manual permanent deletion below.
Each root is removed in its own account-scoped transaction under the account
namespace lock, so a restore that wins the race keeps its item. Changing the
window therefore does delete data once an item falls out of it.

Permanent deletion removes the account's metadata for good and is separate from
the retention window:

| Method | Path | Effect |
|---|---|---|
| DELETE | `/trash/{id}` | remove one trashed node, its deleted subtree and its versions |
| DELETE | `/trash` | remove every trashed node of the account |

Both publish a `purge` event per removed top-level node and answer with the
number of metadata rows removed. They are tenant-scoped, refuse an item that is
not in the trash (`409`), refuse a nested descendant while its listed ancestor
is still in the trash (`409`), refuse a fixed account root (`409`), and refuse
to remove anything while a trashed node still has live children (`409`). This
is metadata-only: Usenet articles were already posted and cannot be retracted,
so no response claims that content disappeared.

## Bulk rewind

| Method | Path | Purpose |
|---|---|---|
| GET | `/rewind/preview?before=<rfc3339>[&scope=<uuid>][&after=<uuid>]` | plan a rewind |
| POST | `/rewind` | apply a plan the user confirmed |

Rewind moves files back to the newest version they had at or before `before`.
It does not upload, download or delete anything: version rows and their chunk
references stay exactly as they were, and only `current_version`, `size`,
`content_hash` and the file's namespace revision move. Every applied file
publishes one `version` event with `{"rewind": true}` so other devices refresh.
Trashed items are not part of a rewind; restoring them stays the trash feature.

`scope` is a live folder of this account and omitting it covers the whole
account. A deleted folder (`409`), another account's node (`404`) or a file id
as the scope (`400`) is refused.

The preview answers counts for the whole scope plus one page (200) of changed
files. Each item carries `id`, `parent_id`, the sealed `name_enc`, the current
and target revision ids, both sizes and the target version's `created_at`.
`next` is the paging cursor and is `null` when the page is the complete plan.

```json
{
  "scope": null,
  "before": "2026-11-08T23:59:59Z",
  "counts": {
    "rewind": 1,
    "unchanged": 3,
    "created_after": 2,
    "pending_references": 1
  },
  "items": [],
  "next": null
}
```

`rewind` counts files that would change, `unchanged` files that already have
that content, `created_after` files that did not exist at that date (a rewind
never deletes them), and `pending_references` files whose stored content
references are still pending — those are skipped rather than served unsafely.

Applying takes `{"before": ..., "scope": ..., "items": [{"id": ...,
"target_revision": ...}]}` with at most 200 items. Every item is re-checked
under the account namespace lock: it must still be a live file inside the
scope, and `target_revision` must still be the newest version at or before
`before`. A stale item is refused with a reason instead of changing something
the user never saw, and the remaining items still apply. Repeating the same
plan reports `unchanged` instead of failing. Responses carry counts and
`{id, reason}` pairs only — never names.

## Ciphertext chunks

| Method | Path | Purpose |
|---|---|---|
| GET | `/chunks/lookup?hash=<hex>&len=<n>` | find an existing chunk for this account |
| POST | `/chunks` | publish one client-encrypted chunk |
| GET | `/chunks/{id}` | article locations (stripe layout + Message-IDs) for reconstruction |
| GET | `/articles/{message_id}` | fetch one shard (authenticated, tenant-scoped) |

Chunk body:

```json
{
  "chunk_id": "uuid",
  "index": 0,
  "offset": 0,
  "plaintext_hash": "<64 hex>",
  "plaintext_len": 1048576,
  "compression": 1,
  "ciphertext": "<base64 envelope>"
}
```

The backend Reed–Solomon codes and posts the ciphertext, verifies it, and returns
the manifest fragment (`chunk` with stripe IDs and shard hashes). It never
receives plaintext or keys. The client seals the manifest and commits it.

## Events

| Method | Path | Purpose |
|---|---|---|
| GET | `/events?since=<seq>` | JSON change list |
| GET | `/events/stream?since=<seq>` | SSE stream (`event: change`, JSON data) |

Use the `seq` of the last processed event as the next cursor. Events cover create,
move, delete, restore and version commits.

## Admin

Requires `accounts.is_admin`.

| Method | Path | Purpose |
|---|---|---|
| GET | `/admin/stats` | users, storage, redundancy, cache, article health, jobs, providers |
| GET | `/admin/users` | users, usage, quota, devices |
| PATCH | `/admin/users/{id}` | `{disabled?,quota_bytes?,is_admin?}` |
| GET/POST | `/admin/providers` | list (no passwords) / add (applied on serving backend) |
| DELETE | `/admin/providers/{id}` | remove (applied on serving backend) |
| GET/POST | `/admin/jobs` | list / enqueue `{kind,payload}` |
| GET/PUT | `/admin/retention` | read / save `{refresh_days}` (integer 1–36500); administrator only |
| POST | `/admin/restart` | gracefully stop the backend so Compose/systemd restarts it (not needed for provider CRUD) |
| GET | `/admin/articles/verify` | STAT the 20 newest articles through the retrieval providers; returns per-article availability |
| POST | `/admin/providers/{id}/test` | DNS/TLS/auth check for a stored provider (no posting) |

The embedded dashboard is `GET /admin`.

## Health

`GET /healthz` (unauthenticated) returns 200 `{"status":"ok"}` when PostgreSQL is
reachable, otherwise 503. It is safe for load balancers and Docker healthchecks.

## Client sync flow

1. Login → token + keyfile; unlock locally.
2. Scan local tree, load SQLite journal.
3. Pull `/events?since=cursor` or `/events/stream`.
4. For changed files, fetch `/files/{id}/manifest`, decrypt, validate.
5. Fetch shards either directly from Usenet or via `/articles/{message_id}`,
   verify hashes, reconstruct, decrypt.
6. Local changes: chunk/encrypt locally, lookup/publish chunks, seal manifest,
   commit version with `base_revision`.
7. Apply conflicts via the Rust sync engine; persist the new cursor.

Provider `POST`, `PATCH /admin/providers/{id}` (omitted fields retained; blank
password retains stored password), and `DELETE` require administrator auth.
Success includes `restart_required: false` and `applied: true`. Replacement is
local to the serving backend, not coordinated across replicas. Invalid configs
or stored credentials roll back the mutation and retain the prior pool. Config
validation does not probe connectivity. Disabling/deleting the last provider
leaves no providers, with no environment fallback. See Operations for the sticky
DB-managed marker and single-process limitation.

Retention policy defaults to `NNTDRIVE_REFRESH_DAYS` until explicitly saved in
PostgreSQL. The dashboard saves and reads back the article-age threshold; workers
read it at each subsequent refresh batch without restart. It is independent of
provider retention hints and is not a guarantee against article expiry. The
scheduler interval remains environment-configured.

Jobs expose a nullable durable `result` object, stored atomically with `done`:
health batches report `checked`, `degraded`, `below_threshold`, `continued`;
refresh batches report `checked`, `refreshed`, `failed`, `refresh_days`,
`continued`; repairs report `reposted`, `unrecoverable`. These are per-batch,
not whole-sweep totals. Health `below_threshold` includes provider errors and is
not proof of permanent loss. `done` means the batch returned, not that data is healthy:
inspect failure/unrecoverable counts. Failed jobs use a fixed diagnostic message
(`failed` on refresh includes an expired stripe that returned without reposting,
including unrecoverable data, as well as transport/verification errors)
rather than persisting new raw errors. Old jobs retain their existing diagnostics
and have null results. Completed results survive restarts; this does not add
crash recovery of jobs left `running`, a lease, or a whole-sweep retry protocol.

Reference-safe orphan metadata cleanup is explicit per account, never scheduled
by default. Admins enqueue `orphan_gc` with
`{"account_id":"<uuid>","grace_days":7,"require_reference_commits":true}`.
Grace must be 1..3650 days. Each run removes at most 1000 chunks older than the
grace period which have **no** references from **any** version, including
historical, conflict and tombstoned versions. Cascades remove local stripe/shard
indexes only; posted NNTP articles cannot be retracted. Results expose
`deleted_chunks`, `account_id`, `grace_days`, `batch_limit`, and
`reference_commits_required`; blocked accounts return zero deletions and
`blocked: "incomplete_version_references"`. Repeat for additional batches.

New version commits may include `chunk_ids: [uuid,...]`, the complete unique
chunk identity set from the client-authenticated manifest (empty only for an
empty file). The Rust SDK includes it for all uploads and deduplicated reuse;
older servers ignore this additive field. The backend cannot decrypt or verify
completeness cryptographically: the account's authenticated client must supply
the honest complete set. No names, keys, content hashes or manifest plaintext
are added to this protocol; chunk/version association is additional metadata.

Migration 0005 deliberately leaves **all** existing versions incomplete. Omitted
or null references from legacy clients also stay incomplete, never implicitly
empty. GET `/reference-backfill?after=<version-row-uuid>` returns up to 200
account-scoped incomplete revision identities plus `next` (or null), including
hidden tombstones. An unlocked client decrypts and validates each exact manifest,
then PUTs `/files/{id}/versions/{revision}/references` with `{chunk_ids:[...]}`.
The set is write-once; identical retries are accepted, changing a complete set
is refused. Exact-revision manifest reads support logically deleted files;
latest reads continue to hide them. Rust SDK helpers
`backfill_version_references` and `backfill_account_references` implement this
flow. Flutter offers an explicit unlocked account action (see CLIENTS.md); it is
not automatic. Wrong keys or invalid
manifests stop backfill without marking that revision complete. Concurrent old
uploads may require another pass; GC rechecks completeness under the lock.

GC refuses an account if **any** version is incomplete, leaving its compatibility
policy unchanged. First successful GC, even zero deletions, permanently requires
reference-aware commits for that account. Upgrade all clients before opting in.
Commits, backfill and GC share a PostgreSQL account advisory transaction lock;
a database insert trigger enforces the compatibility fence even on an older
backend binary, and composite foreign keys prevent cross-tenant references and
dangling committed versions. A stale reuse/upload racing GC either commits first
and is protected, or fails atomically and must be retried; grace is not an upload
lease. This does not purge versions or recover space from deleted files with
retained history. No production data should be used to test cleanup.
