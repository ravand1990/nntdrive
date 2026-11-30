# Historical distinct-key device review (#234)

Status: **server schema/report, guarded set-archive operation and bounded Flutter
owner-confirmation/archive presentation implemented; installed acceptance unverified**.
This document records the bounded server/client slices and their contract for
[#234](https://github.com/ravand1990/nntdrive/issues/234). It does not approve a
production repair, identify physical installations, change issue acceptance, or
replace the [implemented same-key repair protocol](DEVICE-REPAIR.md).

## Problem and decision boundary

Old clients discarded a fresh ID and key on each sign-in. No retained evidence
connects those different keys to a physical installation. Equal labels, platform,
activity times or file contents cannot repair that missing identity evidence.
The current stable enrollment record prevents new churn while it survives;
retirement safely handles an explicitly chosen identical-key pair. Neither
proves that distinct historical rows are one install.

The implemented bounded increment is **owner-selected presentation archival**, not
identity deduplication: an account owner can put a historical identity into an
expandable **Archived identities (N)** section, inspect its retained space and
undo the choice. The section is not a canonical device and has no replacement
identity. Every row retains its opaque ID and independent security state.
Unreviewed identities stay separate. The UI must not call the resulting count
"physical devices" or suggest that archiving repairs authentication or storage.

| Action | Existing boundary | Implemented archive meaning |
|---|---|---|
| Inspect a retained space | Fresh opaque mapping and authenticated local label | Reuse that path; no new bootstrap, subscription or sync |
| Same-key retirement/restoration | Explicit canonical, guarded revisions, token invalidation | Unchanged; never relax its key-equality check |
| Hide historical clutter in device review | Only exact retirement-link grouping | Explicit archived section, always expandable; no similarity grouping |
| Disable a lost device | Separate security revoke and key-rotation flow | Never implied or triggered by archive/unarchive |
| Move/merge roots or files | Existing explicit guarded file actions where supported | Out of scope; never a side effect |

## Why not the alternatives

- **Infer one install from names/platform/times:** unsound, and server-side name
  comparison would break the plaintext boundary. Do not send decrypted labels,
  label hashes or content fingerprints as identity evidence.
- **Allow distinct keys in `/retire`:** changes authentication, invalidates tokens
  and invents a canonical identity without evidence. Keep its existing guard.
- **Reuse security revocation to clean the list:** risks disabling a genuine
  machine and confuses reversible presentation with a security action.
- **Reassign or delete roots after inspection:** review cannot prove a root is
  empty, unused or redundant; hidden history and concurrent writes still matter.
- **Save a local hidden-ID preference first:** would give different results on
  each client and lose the owner's review on reinstall. Prefer a small
  account-scoped server observation flag with opaque IDs only.

## Implemented server state and transaction

Migration 0010 adds tenant-scoped presentation state with `archived_at` (nullable)
and `archive_revision` (nonnegative, initially zero) per device. It does not reuse
`retired_to`, rewrite a public key or attach a canonical. Existing rows, security
flags, tokens, roots and encrypted history are preserved; old writers inserting
devices receive unarchived defaults.

`POST /api/v1/devices/<device UUID>/set-archive` accepts at most 4096 bytes,
rejects unknown fields, and requires every field below (including explicit null
for an observed absent last-seen/root mapping):

```json
{
  "archived": true,
  "expected_archive_revision": 0,
  "expected_repair_revision": 0,
  "expected_last_seen_at": null,
  "expected_node_id": null
}
```

Use fresh report observations, not these example defaults. Revisions must be
nonnegative signed 64-bit integers; timestamps are RFC3339 and node IDs UUIDs
(non-nil when present). The response is exactly `{device_id, archived_at,
archive_revision}`. It contains no labels, keys, tokens, filenames or SQL.
The additive report fields do not change its 100-row cursor bound.

The operation authenticates with existing account credentials and resolves every
lookup by `account_id`; administrator status does not grant cross-account access.
It uses `lock_namespace` in the established advisory-lock → account-row → device-row
order. Root bootstrap is the sole production `account_roots` insertion path and
already takes this same gate before checking/creating roots; absence and existing
mapping validation therefore serialize atomically with root creation. It calls
`Auth::revalidate_on` on the existing transaction connection after the gate and
before target lookup. Actors revoked, retired or expired while waiting are
rejected with no archive or audit writes. No second pool connection is acquired.


Reject absent/foreign targets without exposing their existence; reject stale
state, repeated same-state writes and archiving the credential's current device.
Unarchiving is presentation-only and may reveal a security-revoked identity;
it must not restore credentials. A device-less account credential has no
current-device exclusion to infer: explain this explicitly in confirmation and
do not claim that it protects an active installation. A prior last-seen value is
only an observation, not proof of inactivity. A new login after commit remains
allowed only for an otherwise eligible identity: existing security and retirement
restrictions stay enforced. Login must not implicitly clear the flag, and the
current identity must visibly say it was previously archived when that client
next loads device review.

The transaction increments only `archive_revision` and records an account-private
opaque-ID/state audit event. It must not change `repair_revision`, `revoked_at`,
`retired_at`, `retired_to`, tokens, AMK epochs, device keys, roots, files, versions,
chunk references, namespace events, subscriptions or client preferences. Failed
writes roll back completely. An archive does not block token minting, root
reuse, file access or sync; security controls remain independently available.

## Implemented bounded client owner flow

The existing report bounds remain ten 100-row pages, 256 KiB per response and a
30-second request deadline. Both archive fields may be absent on an old server;
archive actions then remain unavailable (including mixed-capability pages).
Partially present or malformed archive fields, invalid revisions/timestamps/root
IDs fail the report closed; they are never defaulted to unarchived revision zero.
Same-key repair and the independent security-only fallback are not archive fallbacks.
Review first refreshes the report and authenticated root labels, then confirms
those observations; no admission is held while awaiting confirmation. One review
is allowed at a time. Supported timestamps are strictly checked calendar RFC3339
observations (leap-second representations fail closed).

1. Load the bounded report and fresh root/label observations using existing
   session admission/drain. Keep labels in RAM. Incomplete/malformed reports or
   failed decryption must not enable archive; the existing security-only fallback
   stays available independently.
2. Offer **Review archive** on an individually identified, noncurrent row, with
   **Open retained space** where the mapping is safe. Inspection is optional and
   cannot be treated as proof of installation identity or empty content.
3. Show the exact ID, private locally opened label when available, platform,
   last-seen observation, retained-space availability and security/retirement
   state. Require explicit confirmation: "This only moves this identity to an
   archived section. It does not change whether this identity may sign in or sync;
   existing retirement and security restrictions remain in force. No files are
   moved or deleted. Use Security revoke for a lost or compromised device."
   Cancel/barrier/Back
   sends no write. Never choose candidates or a canonical automatically.
4. Admit one operation at a time. Before showing success, read back the exact
   target state/revision and unchanged retained-root mapping and security fields.
   This is metadata verification, not a file-content or history audit. If a
   concurrent update makes read-back inconsistent, report an unverified outcome
   and reload; do not compensate with another write.
5. On timeout/disconnect/lost acknowledgement, require **Reload report** before
   another explicit decision. Never blind-retry or automatically undo. If the
   target state is observed after reload, describe that observation without
   claiming which request caused it. Close/sign-out/disposal rejects late UI
   publication and drains admitted HTTP before key revocation.
6. List archived identities in their own expandable, counted section, not as
   children of another device. An identity appears exactly once; archive
   presentation takes precedence over retirement-link nesting, while keeping the
   recorded same-key canonical ID and repair/security controls visible. If an
   archived canonical has unarchived retired children, those children stay
   independently visible with their exact canonical reference, not nested under
   a hidden row. Counts describe identities loaded from the bounded report and
   explicitly disclose incomplete coverage. The current identity is always
   visible even when already archived by another credential. Its status and
   **Review unarchive** remain visible; no implicit write clears it.
7. **Review unarchive** uses the same fresh guards and confirmation. It clears
   only archive metadata and advances the archive revision. Files never need to
   be restored because they never moved. Revoked credentials remain revoked;
   retirement and security state remain unchanged.

Archival affects **Manage devices presentation only** in this increment.
`GET /roots`, My files, search, destination pickers and retained-space navigation
must continue to expose the same roots. Do not hide data to make a count smaller.
Older clients may ignore the additive flag and display all identities; mixed
versions must not silently change authentication or namespace semantics. No
cross-version UI consistency or one-row-per-physical-install guarantee follows.

## Verification contract before enabling

The table is the full server/client verification contract, **not a claim that all
rows have been executed**. The server-only regressions are listed in
[device repair verification](DEVICE-REPAIR.md#disposable-verification); UI,
installed and nonempty-content acceptance remain separate.
Use synthetic data and disposable PostgreSQL/mock transport only; no production
cleanup is authorized by this design.

| Boundary | Regression / evidence |
|---|---|
| Upgrade compatibility | Populated previous-schema upgrade preserves full rows, encrypted trees/history, keys and tokens; additive defaults and old INSERT/UPDATE paths work |
| Tenant scope | Owner success; foreign/absent and foreign-admin requests fail identically; no cross-account audit/report leakage |
| Freshness/concurrency | Stale archive/repair/last-seen/root observations, simultaneous archive/unarchive, enrollment, root creation, repair and revoke have bounded deterministic results |
| No pool self-exhaustion | Actual router uses a one-connection pool and bounded timeout for report, write and read-back |
| Preservation | Whole-row snapshots and synthetic download/decrypt/history checks before/after archive/unarchive; unchanged token usability, namespace events and references |
| Security separation | Actor revoked/retired/expired while waiting for the account gate is rejected with no archive/audit write; revoked stays rejected after unarchive; archive leaves valid credentials valid; same-key retirement still rejects distinct keys; current-device archive rejected |
| Reversal/ambiguity | Explicit reversal, repeated/stale writes, lost response after commit and failure before commit; no automatic retry or token restoration |
| Presentation | Live, archived, retired, revoked, missing-root and anomalous combinations; no duplicate rows, no hidden unarchived children; current archived row visible; loaded-only counts |
| Interaction/lifetime | Real native/HTTP fixture outside widget HTTP overrides; production Manage devices, no default selection, Cancel/Back, narrow 200% text, security fallback, stale callbacks, session close/drain |
| Privacy | Exact opaque-only HTTP bodies and secret-free errors/audit; no newly persisted decrypted label or comparison key |

Client regressions are `device_archive_api_test.dart` (plain-test real loopback
HTTP, exact opaque/null guards, native retained-label opening, redacted failures
and lost responses before/after synthetic commit), `device_archive_dialog_test.dart`
(production dialog confirmation, ambiguity, metadata read-back, archived grouping,
current visibility, narrow 200% text and session drain/disposal), and the archive
case in `device_review_integration_test.dart` (real FilesPage Manage devices wiring
with native labels and distinct keys). These synthetic fixtures do not establish
nonempty file-content preservation, installed lifecycle or real backend transport
fault acceptance. Existing backend preservation evidence is unchanged.

Run new regressions against original behavior, then implement and sabotage
archive-only state changes and production action wiring independently. Run
canonical pinned Rust/Flutter checks as applicable and record actual output.
Installed restart/update/reinstall, repair/reversal and accessibility remain
[#237](https://github.com/ravand1990/nntdrive/issues/237), not evidence from
router/widget tests. If a focused security/migration/preservation regression
cannot run, do not ship that new boundary.

## Rollout, rollback and acceptance accounting

Ship additive schema/report support and the guarded operation with its focused
tests before adding the explicit client action. Upgrade participating replicas
before exposing the action. Older writers need not understand presentation state,
but must be tested not to erase it. A client rollback can ignore archive state;
it must still list all roots and keep existing security/retirement enforcement.
Keep the additive schema/audit on rollback; do not drop data or restore a database
merely to undo a presentation choice. Restore visibility through explicit
unarchive, never a destructive SQL cleanup. Release/deployment authorization is
separate from merging this design or its implementation.

The archive increment will provide a reversible way to review and reduce
historical list clutter. It will **not** reduce the underlying row/root count,
prove two keys are one install, reassign roots, consolidate histories or fulfill
#234's literal historical one-row-per-physical-install criterion. Keep the parent
open until that remaining requirement is implemented safely or the coordinator
explicitly resolves the evidence limitation. A documentation merge is not that
decision. The bounded client implements only the explicit action and archived
section, not installed acceptance, content/history auditing or production repair.
