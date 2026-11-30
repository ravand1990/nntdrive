# Security and threat model

## Guarantees

- File contents, filenames, directory structure and manifests are encrypted on
  the client before leaving it. The backend stores and moves ciphertext only.
- Every chunk, name and manifest is authenticated with XChaCha20-Poly1305. A
  modified, truncated or substituted ciphertext fails closed.
- Manifests pin each shard's SHA-256, so a backend that swaps articles is
  detected before reconstruction.
- The server authenticates users with an Argon2id verifier derived from the
  password under a separate domain/salt. It never receives the password or the
  account master key.
- Device enrollment wraps the AMK with X25519 ECDH + HKDF. Device secrets belong
  in the platform keystore; the CLI uses a 0600 keyfile.
- No key material is logged. `SecretKey`, `MasterKey` and `FileKey` implement
  redacted `Debug`; secrets are zeroized where the types allow it.

## Threat model

| Threat | Mitigation | Residual risk |
|---|---|---|
| Malicious client / unauthorized API user | Bearer tokens hashed at rest; every query is scoped by `account_id`; tenant isolation tests; input validation; quotas; rate limit on auth | A stolen token grants access until expiry/revocation. Bind tokens to devices and revoke on loss. |
| Compromised backend server | It only holds ciphertext, sealed names/manifests, metadata, and wrapped provider passwords. It cannot derive the AMK. | It can delete or withhold data (availability), correlate sizes/timings, and see who accesses what. It can also use provider credentials to post/retrieve ciphertext. |
| Compromised provider credentials | Encrypted at rest with `NNTDRIVE_SECRET_KEY`; admin endpoints never return passwords. | A host compromise also exposes the env secret. Rotate provider credentials and rotate `NNTDRIVE_SECRET_KEY` by re-entering providers. |
| Metadata tampering | Sealed manifests are authenticated and bound to file/revision ids; shard hashes pinned; account scoping; DB constraint checks. | A compromised DB can hide revisions or point at existing articles. Clients detect content substitution, not omission/rollback. |
| Replay / old version substitution | Manifests bind revision ids; clients compare revision ancestry. | A malicious backend can serve an older valid revision. Clients can keep local version history; server-side rollback protection is not cryptographic without a trusted external log. |
| Lost encryption keys / password | Recovery kit wraps the AMK with a 256-bit code via Argon2id; documented offline storage. | Without the kit or password, data is unrecoverable. The server cannot reset E2EE keys. |
| Removed device | Device token revoked; users must rotate the AMK epoch and re-wrap it for remaining devices. New content uses new keys. | Content previously readable by the device remains readable to it. This is inherent to content-addressed immutable storage. |
| Malicious filesystem input (sync) | Relative path validation, `..`/absolute/reserved-name rejection, symlinks not followed by default, case-collision detection, atomic writes. | Path traversal bugs remain a review focus; FUSE/WinFsp integrations are not implemented yet. |
| Traffic interception | TLS to provider, reverse-proxy TLS for clients; HSTS via Caddy. | Self-hosted deployments can accidentally expose HTTP. Bind to loopback or use the TLS profile. |
| Password brute force | Argon2id 64 MiB/t=3 for key derivation and verifier; per-IP auth rate limit; 90-day tokens. | No account lockout/2FA yet. Put a hardened proxy limiter in front for internet exposure. |
| Provider retention loss | Health checks, repair, proactive refresh with read-back verification, honest unrecoverable status. | Erasure coding cannot recover data when more than `m` shards in a stripe are gone. Correlated batch loss can exceed this. |
| Article content analysis | Random nonces; no deterministic encryption; opaque subjects; per-account dedupe only. | Sizes, timing, article counts and provider logs leak metadata. |

## Private device labels (#140)

The current client sends only `Device` in authentication, never its OS-derived
suggestion or user-confirmed label. After local unlock, an editable Android device
name/model, Windows computer name or meaningful desktop hostname (with a platform
fallback) must be confirmed before file-browser entry, uploads or scheduled sync.
The label uses the existing authenticated device-root `files.name_enc`, bound to
its node ID; device/space views decrypt it locally in RAM. There is no second
plaintext label setting or label hash. Only a local confirmation boolean is
persisted for the server/account/device/root identity; a new device ID on sign-in
requires confirmation again. This is client policy, not server-enforced consent.

Migration 0008 replaces live `devices.name` values with `Device` and installs a
normalizing insert/update trigger so legacy backend writers cannot repopulate
that column with private names. The compatibility column and response fields
remain; current auth ignores legacy name input and listings return placeholders.
Existing sealed root labels are neither decrypted nor rewritten by migration.
Older clients may still transmit names to older servers or request-capture logs;
normalizing database writes does not prevent that disclosure. Historical dumps,
physical backups, WAL and old database pages may retain former plaintext names:
this is not secure erasure. Protect and expire those copies under the operator's
backup/retention policy.

Root-label rename changes no file location, node identity or content history;
Global remains immutable and legacy folders require an explicit move. Decrypted
labels are session-memory data, not guaranteed zeroized Dart strings. Local
subscription directory paths may include a label and remain unchanged on rename;
this does not encrypt local filesystem names or protect a compromised client.
Device IDs, platforms, activity times and namespace relationships remain visible
to the backend.

## Flutter install identity (#234 partial)

`nntdrive_device_identity` generates an X25519 keypair including a secret on
every call; it does not load an OS-stored identity. The old Flutter LoginPage
sent only its public half and discarded the secret. Flutter's unlock path calls
`nntdrive_unlock` with the password-wrapped account keyfile; neither login nor
session admission calls `open_enrollment` or opens an X25519-wrapped AMK.
Persisting that old secret in ordinary preferences would therefore add exposure
without implementing device-wrap support. The new
`nntdrive_device_enrollment_public_key` generates through `DeviceKeypair` but
exports **only** the public half. It is enrollment/deduplication metadata, not
proof of device-key possession or a usable wrapping keypair. Future device-wrap
support must introduce a platform-keystore migration, not infer a private key
from this record or quietly replace an existing public key.

Flutter stores `{version: 1, id, public_key}` in a single preference value keyed
by the exact server URL (trimmed, trailing slashes removed) and account UUID,
not email, device name or hostname. Login obtains the account UUID through
lookup; registration uses its locally generated account UUID. Different
endpoints/accounts get independent IDs/keys to avoid sending a foreign ID.
URL aliases/moves are not automatically reconciled. Account switching UI is not
implemented by this change. The record survives app restart/update/sign-out
while application preferences survive; normal preferences are neither a secure
keystore nor a crash-durable backup. Copying all app data clones the identifier;
uninstall/cleared preferences is a fresh install. Existing versions never saved
either value, so the first upgraded login may create one new device; this cannot
recover old duplicate roots automatically.

Before enrollment, the whole record must receive a successful `setString`
acknowledgement. Cached values are re-acknowledged on retry because the plugin
updates its RAM cache even when a write fails. Invalid JSON/types, unknown
versions, missing/invalid IDs or public keys stop sign-in without overwriting
state. No automatic reset/repair is offered. Both auth paths require a valid,
non-nil UUID `device_id` response and save it with the unchanged key before
session admission (older backends omitting this field fail closed). A failed
adoption write also blocks admission; retry retains the key for backend
resolution. Registration retries in the same page retain their account draft
in RAM; interrupted account creation/recovery-code display is not resumable
from preferences. If creation succeeded but the response was lost, use sign-in.
No token, password, verifier, recovery code, private key or confirmed label goes
in the install record. Existing naming confirmation remains independently keyed
to server/account/device/root and is never copied to a newly adopted identity.
Installed lifecycle acceptance (#237) remains separate. See
[duplicate-device repair](DEVICE-REPAIR.md) for the bounded legacy repair API.
Identical valid public keys are only duplicate-enrollment candidates, not proof
of device-key possession or the same physical install. Earlier clients generated
distinct keys on each login; platform/name similarity is never a repair guard.
Distinct-key orphan spaces require manual account-owner review, not automatic merge.

Retirement is separate from device security revocation. It retains every encrypted
root/file and marks a duplicate as retired to an explicit live same-account,
same-key canonical. Its tokens are revoked permanently; restoration clears only
retirement metadata. General request and SSE admission reject retired devices;
enrollment refuses explicit retired IDs. Revoked retired rows remain visible to
key resolution, and security-revoked identities cannot be restored by repair.
Enrollment, additional-token minting, retirement and device revocation use the
account gate so a pre-admitted mint cannot publish a usable bound credential
after retirement. Already admitted ordinary requests are not forcibly cancelled;
SSE retains its documented bounded revalidation lease. This does not rotate the
AMK, retract already downloaded data, or authorize cleanup on old backend replicas.

## Presentation-only device archive (#234 bounded slices)

The bounded duplicate report exposes independent `archived_at`/`archive_revision`
metadata. The set-archive operation validates fresh archive, repair, last-seen and
explicit nullable root observations under the existing namespace/account gate,
then writes only archive metadata and an opaque ID/state/revision audit event.
The acting credential is revalidated on that transaction connection after the
gate, including invalidations while waiting. Tenant scope and the current-device
archive exclusion apply; a device-less owner credential has no inferred active
installation. An archive is not a security action: it does not revoke/restore
tokens, alter enrollment, bypass same-key retirement, hide roots or change data.
Login does not implicitly unarchive. Flutter now requires fresh observations and
explicit confirmation, then verifies exact archive state/revision and unchanged
security/retirement/root metadata. Old/malformed reports fail closed for archive;
security fallback remains independent. Labels stay in session RAM, roots are not
filtered, and ambiguity requires reload without retry/undo. See the
[bounded archive contract](DEVICE-ARCHIVE-DESIGN.md); installed acceptance is #237.

## Live event-stream authorization

`GET /api/v1/events/stream` revalidates the original token ID, SHA-256 digest,
account and device binding against the shared database before every batch (up
to 200 changes). The bearer secret is not retained; the digest has redacted
`Debug`. Checks reject revoked or expired tokens, disabled accounts and revoked
or missing bound devices; device-less tokens and NULL expiry remain supported.
No process-local notification is required for invalidations on other replicas.

The poll interval and in-batch authorization lease are **2 seconds**. A batch's
check plus fetch has a **2-second deadline**; failures/timeouts close the stream
without returning database diagnostics. On an actively polled idle body, closure
is normally within one poll and at most **4 seconds** (poll plus DB deadline,
excluding runtime scheduling delays). Backpressure may suspend polling; before
resuming changes from a batch older than 2 seconds the server rechecks authority,
with the same deadline. This is bounded polling, not instantaneous revocation:
frames admitted during a still-valid lease or already buffered in HTTP/proxies
cannot be retracted. Clients must reconnect and authenticate again after closure.

## Cryptographic choices

| Purpose | Primitive |
|---|---|
| Content encryption | XChaCha20-Poly1305 (RustCrypto) |
| Password / recovery KDF | Argon2id v1.3, 64 MiB, t=3, p=1 |
| Key separation | HKDF-SHA256, length-prefixed domain strings |
| Content hash / chunk id | BLAKE3 |
| Shard integrity | SHA-256 |
| Device key agreement | X25519 (dalek) + HKDF-SHA256 |
| Token storage | SHA-256 of a 256-bit random bearer token |
| Provider secret at rest | XChaCha20-Poly1305 with `NNTDRIVE_SECRET_KEY` |

No algorithm is implemented by this project.

## Key management procedures

- **Create**: password → keyfile; recovery kit + code exported and stored
  offline (not on the backend host, not in the same backup).
- **New device**: existing device wraps the AMK to the new device's X25519 public
  key. Enrollment is authenticated by the account token; current release has no
  separate approval UI.
- **Lose a device**: revoke its token/device in the API or admin UI, then rotate
  the AMK epoch (`KeyFile::rotate` / `rotate_account_key`). The rotated keyfile
  keeps earlier epochs wrapped, so old revisions stay readable, and remaining
  devices fetch it from `GET /account/keyfile` after unlocking it with the
  account password. New content uses the new epoch; a revoked device can no
  longer fetch the keyfile. There is no in-app rotation control yet, and a
  recovery kit created before a rotation still restores only its own epoch, so
  create a fresh kit afterwards. See #8 and the follow-up issue for the
  remaining client wiring.
- **Password change**: re-wrap the AMK under a new password/salt; the old keyfile
  is invalidated client-side.
- **Recovery**: restore the keyfile from the kit + code, or rebuild a keyfile
  with `nntdrive recovery-restore`. Then restore the database backup.

## Logging and data handling

- Structured logs contain IDs, counts, timings and error classes; never tokens,
  passwords, verifier values, article bodies, names, or keys.
- The article cache stores ciphertext only and is disposable.
- Backup dumps contain ciphertext and metadata, plus provider passwords
  encrypted with `NNTDRIVE_SECRET_KEY`. Treat them as sensitive.

## Deployment hardening checklist

- For fresh image-only installs, use the generate-once launcher and protect/back
  up `.nntdrive-secrets/`. For other installs, explicitly set a strong
  `POSTGRES_PASSWORD` and stable `NNTDRIVE_SECRET_KEY`; keep `.env` private.
  Do not delete/replace saved secrets to retry startup or automatically rotate
  keys over existing data. See [deployment threat model](../deploy/README-IMAGES.md#threat-model-and-interrupted-initialization).
- Keep `NNTDRIVE_ALLOW_REGISTRATION=false` unless onboarding.
- Put the backend behind a TLS reverse proxy; expose only 80/443.
- Restrict the admin UI to trusted networks or add SSO/reverse-proxy auth.
- Run backups off-host and verify restores regularly.
- Monitor failed jobs, missing/corrupt shard counts and unrecoverable stripes.
- Rotate tokens/devices on personnel or laptop loss.

## Known gaps (tracked, not hidden)

- No PAKE (OPAQUE/SRP): the verifier is password-equivalent over TLS. A
  compromised TLS endpoint could replay it to the backend.
- No server-side rollback protection for manifests.
- Device removal does not automatically rotate the AMK epoch: rotation is a
  client operation exposed by the SDK, with no in-app control yet. Content that
  the removed device already downloaded stays readable to it.
- Sharing/link endpoints are incomplete; do not advertise secure sharing yet.
- No security audit has been performed. Treat this as alpha software.
