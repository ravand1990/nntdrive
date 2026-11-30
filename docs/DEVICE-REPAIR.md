# Duplicate-device review and reversible retirement (#234)

This is an explicit account-owner operation, not an automatic merge or a
lost-device security action. Flutter exposes a bounded review dialog; installed
cleanup/lifecycle acceptance remains unverified. Upgrade all
backend replicas before use; old binaries do not enforce retirement. Take the
normal metadata backup first. Never test against production/user data.

## Evidence and limits

Old Flutter clients regenerated **both** the UUID and public key on every login.
They discarded their private key too. There is no retained installation secret
or reliable backend signal linking those historical distinct-key rows. Matching
platforms, names, activity timestamps, sealed labels or contents do **not** prove
they are the same installation. Names are private ciphertext and must stay so.

The report includes every device for manual review, not just duplicate groups.
Only byte-for-byte identical, valid stored base64 32-byte public keys are marked
as duplicate candidates; a candidate still requires the owner's explicit choice
of canonical identity. A cloned preference record can also share a key. The
public key is enrollment metadata, not proof of private-key possession. Do not
retire a separately used installation just because it shares a copied identity.

Distinct-key orphan handling requires explicit manual account-owner review:
open/decrypt the retained spaces locally, inspect their files/history, and decide
whether any ordinary guarded client file moves are appropriate. This API refuses
to retire or merge distinct keys. There is no automatic orphan deletion, key
replacement, SQL reassignment or heuristic bypass. The separate bounded
presentation archive below cannot make the original distinct-key rows confidently
duplicate. The [historical identity archive contract](DEVICE-ARCHIVE-DESIGN.md) now has
server schema/report and guarded set-archive support, independent of retirement.
Its bounded Flutter owner-confirmation UI and archived section are implemented;
installed acceptance remains unverified (#237).
It does not relax this API's same-key guard or prove physical installation identity.

## Read-only report

With an existing account bearer credential, call:

`GET /api/v1/devices/duplicate-report[?after=<device UUID>]`

The response is `{devices: [...], next: <UUID or null>}`. Each page contains at
most 100 rows ordered by UUID. Follow `next` until null; pages are observations,
not an atomic account snapshot. Rows include `id`, `platform`, `created_at`,
`last_seen_at`, `current`, `node_id` (null if no root), `public_key`,
`valid_public_key`, `same_key_count`, `duplicate_candidate`, `revoked_at`,
`retired_at`, `retired_to`, `repair_revision`, `archived_at`, and
`archive_revision`. Archive defaults are null/zero. Counts include retired/revoked
same-account rows, never another account. The report writes nothing and returns
no names, keyfiles, tokens, private keys or file content. Treat its metadata as
account-private. Do not paste bearer credentials or full reports into logs/issues.

## Presentation-only archive (server and bounded Flutter client)

`POST /api/v1/devices/<UUID>/set-archive` is separate from retire/restore.
See the [exact request/response contract](DEVICE-ARCHIVE-DESIGN.md#implemented-server-state-and-transaction).
Every request requires desired `archived` plus fresh `expected_archive_revision`,
`expected_repair_revision`, `expected_last_seen_at` and `expected_node_id`.
The nullable observations must be explicitly present, even when null. The body
is capped at 4096 bytes and unknown fields are rejected. Foreign and absent
targets return 404 identically, invalid credentials 401, and stale observations,
repeated desired state or archiving the actor's current device return 409.
Unarchive of the current device is allowed; a device-less owner credential has
no inferred current installation exclusion.

Only archive state/revision and an opaque ID/state/revision audit record change.
Distinct keys, revoked identities and retired identities may be archived or
unarchived; no credential is restored or disabled. Login never clears archive.
All roots remain in `/roots`, browsing and destination pickers. Older clients
ignore the additive report fields and still show all identities. Flutter now
refreshes observations before **Review archive / Review unarchive**, requires
explicit confirmation, and verifies exact archive state/revision plus unchanged
security, retirement and root/envelope metadata before success. Archive takes
precedence over retirement nesting; the counted expandable section always shows
the current archived identity, and never hides unarchived retired children of an
archived canonical. Counts describe loaded identities, not physical installs.
Missing fields on old servers disable archive; malformed observations and failed
label opening fail closed. Security fallback/revoke remains independent. After
ambiguous acknowledgement, reload the report rather than blindly retrying or
undoing. No new plaintext persistence or root filtering is introduced.

## Retire one duplicate

Choose a **live, unretired, same-key** canonical device. Keep using its explicit
ID in the client's saved enrollment record; this operation does not edit local
preferences or redirect the retired ID. Do not reset a corrupt preference record
or invent a replacement key. Use a credential not bound to the device being
retired (the canonical device's token or an account-owner device-less token).

`POST /api/v1/devices/<duplicate UUID>/retire`

```json
{
  "canonical_device_id": "<canonical UUID>",
  "expected_revision": 0,
  "canonical_revision": 0
}
```

Use the exact target and canonical `repair_revision` values from a fresh report.
Success returns `{device_id, retired_to, repair_revision, tokens_restored:false}`.
The target revision advances by one. The transaction marks the target retired,
revokes its currently live tokens, and records an account-private audit entry.
Previously revoked tokens keep their original revocation timestamps. No root,
file, ciphertext name, manifest, revision, chunk reference, namespace event or
ownership mapping is rewritten, reassigned, hidden or deleted. Retained device
roots stay browseable by the account, now explicitly marked retired/stale in
`GET /roots`; `/me` and `/devices` also include retirement metadata.

Retired IDs cannot authenticate or enroll. Missing/unknown-ID login ignores
non-revoked retired matches and can select the unique remaining live canonical.
Revoked identities remain in resolution even if retired, so retirement cannot
hide a security revocation. An explicit already-known live ID retains the
existing enrollment behavior. Older clients may ignore the new marker and still
show every retained row/root; automatic one-entry-per-install filtering is not provided.

## Reverse retirement

Refresh the report, then send the same shape with the latest two revisions to:

`POST /api/v1/devices/<duplicate UUID>/restore`

The selected canonical must still match the recorded `retired_to`, have the same
key, and be live/unretired. Restoration clears only retirement fields and
increments the target revision. All old tokens **remain revoked**. An owner can
sign in again using the explicit restored ID and its unchanged key to obtain a
new token; missing-ID login becomes ambiguous again when multiple live matches
exist. Reversal never clears device security revocation or revives an expired
credential. If either device was security-revoked, this API refuses restoration;
security revocation is not reversible duplicate cleanup. A canonical can never
be retired while other devices point to it: restore those dependents first.

## Failure, conflict and verification rules

Unauthenticated/invalid/expired/revoked/retired-bound credentials get 401. Foreign
or absent target/canonical IDs get 404 (administrator status does not grant
cross-account repair). Self-canonical, current-device, mismatched/invalid keys,
stale revisions, revoked identities, retired canonicals, chains, repeated writes
and wrong retirement states get 409. Unknown body fields are rejected. Both
retirement and security revocation advance the repair revision. Enrollment,
repair and revocation serialize under the account row lock; device rows are
also locked. A failed operation rolls back without partial changes.

After a timeout or lost response, **read the report again**. Do not retry with
fresh revisions automatically or assume the request failed. Check the exact
`retired_to`, revision and root marker before deciding whether another explicit
operation is needed. Unchanged root/node IDs, encrypted names and version history
are the data-preservation contract; retirement is not disk reclamation or AMK
rotation. For a genuinely lost/compromised device, use security revocation and
client key rotation instead, not this cleanup action.

## Flutter owner-review flow

Open **Manage devices** from the browser's navigation/More menu. The report
shows the opaque ID, platform, current/live/revoked/retired state, repair revision,
creation/last-seen times and retained space. Authenticated labels are decrypted
locally; reports, labels and public keys are not newly persisted or logged.
Retired spaces remain in My files and destination pickers with an explicit
marker, not hidden or combined with the canonical space.

The review dialog presents each live canonical once, with an explicit count and
**Show retained identities (N)** / **Hide retained identities (N)** control for
its server-declared retired children. Children start collapsed; expanding shows
their unchanged IDs, retained-space metadata, restoration and separate security
actions. This is a read-only presentation of exact `retired_to` IDs, not proof
of an installation or a new retirement decision. No platform, decrypted label
or public-key similarity creates a group. Unlinked identities remain separate,
including historical distinct-key rows. Missing/self/chained links and
security-revoked identities or canonicals remain separate and visibly flagged;
no chain is followed or flattened. Reload collapses groups again. Expanding or
collapsing sends no request and changes no root, file, history or repair guard.
All retained spaces remain independently accessible from My files and pickers.

**Open retained space** returns only the displayed opaque device/root/node IDs
from a fresh report with an unambiguous matching device root and locally opened
label. It is available for distinct-key, revoked and retired identities too
(expand retained identities first). Missing/mismatched/duplicate mappings disable
it; the security-only fallback never offers navigation. FilesPage re-lists roots,
requires the exact same root/node/owner/type mapping, authenticates the fresh
sealed label locally and checks the top-level directory/envelope before opening
that exact retained root. Removed/replaced roots or unreadable labels fail closed
with a redacted retry message; 401 retains sign-out behavior. HTTP/decryption
are session-admitted/drained; superseding navigation, close and disposal suppress
stale continuation. The destination listing uses an observation-only refresh:
no root ensure/bootstrap, auto-subscription, local cache creation, sync or
preferences save is triggered, and cached controller labels cannot replace its
fresh authenticated trail label. Ordinary browser refresh behavior is unchanged.
Opening sends no identity/root/file writes, merges, retirement
or archival operation. The destination is the ordinary file browser with its
existing guarded actions, not a new immutable browsing mode. This enables manual
inspection only, not physical-install inference or distinct-key cleanup.

For a same-valid-key candidate other than the current device, choose **Review
retirement**, explicitly select a live canonical and then **Confirm retirement**.
No canonical is selected automatically. Cancel does not send a write. For a
retired row, **Review restoration** requires the recorded canonical and another
explicit confirmation. Both revisions come from the displayed report. Success
is reported only after fresh target/canonical observations and retained-root
ID/envelope/retirement-marker checks. This is not a content/history audit.
Ambiguous writes disable further repair until **Reload report**; no automatic
retry is performed. Closing after any admitted repair attempt refreshes shared
root/browser observations unless navigation/session closure has superseded it.

Reports stop at ten 100-row pages, 256 KiB per response and a 30-second request
deadline; invalid/repeated cursors or malformed rows fail without partial repair
results. If reporting or label decryption is unavailable, the existing `/devices`
endpoint supplies **security-only** controls (100 displayed rows per page; the
legacy response itself is still unpaginated/unbounded). This fallback never
enables retirement/restoration. **Security revoke** separately confirms a
lost/compromised-device action and retains the existing account-key rotation
prompt; matching public keys are not a reason to use that security action.

Narrow/enlarged-text, real loopback API payloads, ambiguity, stale callback,
canonical-state changes, shared-marker refresh and session admission/drain are
covered by client regressions. Installed lifecycle, data-preservation and
accessibility acceptance remain #237. Bounded distinct-key presentation archival
is implemented separately above; literal historical one-row-per-install acceptance
remains open on #234. Exact retirement links and explicit archive choices are not
physical-install inference. Widget regressions cover
collapsed counts, exact canonical membership, expansion/restoration/security
access, unrelated same-label/platform identities, anomalous links and 200% text.

## Disposable verification

Focused router tests in `crates/backend/tests/device_privacy.rs` use the real
migrations and isolated PostgreSQL schemas (fail closed if PostgreSQL is missing).
They cover paginated read-only tenant reporting, identical-key retirement and
reversal, whole-row encrypted namespace/history preservation and local decrypt,
credential invalidation, stale/concurrent writes, foreign/distinct-key/current/
self/chain rejection, and security revocation after retirement. A one-connection
router regression bounds token creation, retirement, restoration and revocation;
a populated 0008-to-0009 upgrade fixture checks legacy duplicate/root/history/
revocation preservation, additive defaults and old INSERT/UPDATE compatibility.

Additional archive cases included from `crates/backend/tests/cases/device_archive*.rs`
exercise the real router: bounded strict payloads (explicit null versus omission),
owner/foreign/foreign-admin/absent/current guards, stale archive/repair/activity/root
observations, repeated and simultaneous writes, explicit reversal, device-less
credentials, retired/revoked security separation and rollback on audit failure.
A held real account lock plus PostgreSQL blocking-state observation exercises
actor token revocation/expiry and device revocation/retirement while waiting;
a real root-bootstrap writer winning the gate invalidates an absent mapping.
A one-connection pool bounds report/write/read-back. Whole account/device/token
and namespace snapshots, retained sealed names and two empty-file manifest
revisions verify metadata preservation and HTTP manifest read/local decryption.
The populated upgrade fixture now also checks 0009-to-0010 defaults, unchanged
retirement/security metadata and old INSERT/UPDATE behavior. Nonempty article
content, installed lifecycle, UI and lost-response transport acceptance are not
claimed by these archive regressions.

Run through the repository's canonical isolated wrapper (not concurrently with
another check in the same worktree): `bash scripts/dev-check.sh rust`.
No installed lifecycle or production cleanup acceptance is claimed; #237 tracks
installed verification. Regression definitions are not evidence of an executed
check; consult the recorded results for the exact revision.
