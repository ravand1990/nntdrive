//! Authentication, devices, bearer tokens and the admin extractor.

use crate::error::{b64, random_token, sha256, ApiError, ApiResult};
use crate::state::{encrypt_secret, AppState};
use axum::extract::{ConnectInfo, FromRequestParts, Path, State};
use axum::http::request::Parts;
use axum::http::StatusCode;
use axum::response::IntoResponse;
use axum::Json;
use chrono::{DateTime, Utc};
use serde::Deserialize;
use serde_json::{json, Value};
use std::net::SocketAddr;
use uuid::Uuid;

type DeviceListRow = (
    Uuid,
    String,
    String,
    Option<DateTime<Utc>>,
    Option<DateTime<Utc>>,
    Option<DateTime<Utc>>,
    Option<Uuid>,
    i64,
);
type DeviceListFullRow = (
    Uuid,
    String,
    String,
    DateTime<Utc>,
    Option<DateTime<Utc>>,
    Option<DateTime<Utc>>,
    Option<DateTime<Utc>>,
    Option<Uuid>,
    i64,
);

#[derive(Clone)]
struct TokenHash([u8; 32]);

impl std::fmt::Debug for TokenHash {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("[REDACTED]")
    }
}

#[derive(Debug, Clone)]
pub struct Auth {
    pub account_id: Uuid,
    pub device_id: Option<Uuid>,
    pub token_id: Uuid,
    pub is_admin: bool,
    // Retain only a redacted digest, never the bearer credential, for live checks.
    token_hash: TokenHash,
}

impl Auth {
    /// Recheck the exact credential and tenant captured at request admission.
    /// Query the shared database so invalidations on other replicas are visible.
    pub(crate) async fn revalidate(&self, state: &AppState) -> ApiResult<()> {
        self.revalidate_on(&state.pool).await
    }

    /// Reuse a transaction's connection after acquiring the account gate. Taking
    /// another pool connection here can deadlock even a single request when the
    /// pool has one connection, or exhaust larger pools under concurrent load.
    /// Expiry uses wall-clock time, not the transaction's pre-lock start time.
    pub(crate) async fn revalidate_on<'e>(
        &self,
        executor: impl sqlx::PgExecutor<'e>,
    ) -> ApiResult<()> {
        let valid: bool = sqlx::query_scalar(
            "SELECT EXISTS (
                SELECT 1 FROM api_tokens t JOIN accounts a ON a.id = t.account_id
                LEFT JOIN devices d ON d.id = t.device_id AND d.account_id = a.id
                WHERE t.id = $1 AND t.account_id = $2 AND t.token_hash = $3
                  AND t.device_id IS NOT DISTINCT FROM $4
                  AND t.revoked_at IS NULL AND NOT a.disabled
                  AND (t.expires_at IS NULL OR t.expires_at > clock_timestamp())
                  AND (t.device_id IS NULL OR (d.id IS NOT NULL AND d.revoked_at IS NULL AND d.retired_at IS NULL))
            )",
        )
        .bind(self.token_id)
        .bind(self.account_id)
        .bind(self.token_hash.0.as_slice())
        .bind(self.device_id)
        .fetch_one(executor)
        .await?;
        if !valid {
            return Err(ApiError::Unauthorized);
        }
        Ok(())
    }
}

impl FromRequestParts<AppState> for Auth {
    type Rejection = ApiError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let header = parts
            .headers
            .get(axum::http::header::AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .ok_or(ApiError::Unauthorized)?;
        let token = header
            .strip_prefix("Bearer ")
            .ok_or(ApiError::Unauthorized)?
            .trim();
        if token.len() < 20 {
            return Err(ApiError::Unauthorized);
        }
        let hash = sha256(token.as_bytes());
        let row = sqlx::query_as::<_, (Uuid, Uuid, Option<Uuid>, bool, bool, Option<i64>)>(
            "SELECT t.id, a.id, t.device_id, a.is_admin, a.disabled, a.quota_bytes
             FROM api_tokens t JOIN accounts a ON a.id = t.account_id
             LEFT JOIN devices d ON d.id = t.device_id AND d.account_id = a.id
             WHERE t.token_hash = $1 AND t.revoked_at IS NULL
               AND (t.device_id IS NULL OR (d.id IS NOT NULL AND d.revoked_at IS NULL AND d.retired_at IS NULL))
               AND (t.expires_at IS NULL OR t.expires_at > now())",
        )
        .bind(hash.as_slice())
        .fetch_optional(&state.pool)
        .await?
        .ok_or(ApiError::Unauthorized)?;
        if row.4 {
            return Err(ApiError::Unauthorized);
        }
        Ok(Auth {
            token_id: row.0,
            account_id: row.1,
            device_id: row.2,
            is_admin: row.3,
            token_hash: TokenHash(hash),
        })
    }
}

#[derive(Debug, Clone)]
pub struct AdminUser(pub Auth);

impl FromRequestParts<AppState> for AdminUser {
    type Rejection = ApiError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let auth = Auth::from_request_parts(parts, state).await?;
        if !auth.is_admin {
            return Err(ApiError::Forbidden);
        }
        Ok(AdminUser(auth))
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct DevicePayload {
    #[serde(default)]
    pub id: Option<Uuid>,
    // Legacy `name` is deliberately an ignored unknown field. Never retain or
    // persist it: the only display label is the device root's sealed name_enc.
    #[serde(default)]
    pub platform: Option<String>,
    pub public_key: String,
}

#[derive(Debug, Deserialize)]
pub struct RegisterPayload {
    pub account_id: Uuid,
    pub email: String,
    pub verifier: String,
    pub keyfile: Value,
    #[serde(default)]
    pub recovery_kit: Option<Value>,
    #[serde(default)]
    pub display_name: Option<String>,
    pub device: DevicePayload,
}

pub async fn register(
    State(state): State<AppState>,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    Json(body): Json<RegisterPayload>,
) -> ApiResult<impl IntoResponse> {
    if !state.limiter.allow(addr.ip()).await {
        return Err(ApiError::TooManyRequests);
    }
    validate_email(&body.email)?;
    if body.verifier.len() != 64 || !body.verifier.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err(ApiError::BadRequest(
            "verifier must be 64 hex characters".into(),
        ));
    }
    let public_key = crate::error::unb64(&body.device.public_key)
        .map_err(|_| ApiError::BadRequest("device public_key must be base64".into()))?;
    if public_key.len() != 32 {
        return Err(ApiError::BadRequest(
            "device public_key must be 32 bytes".into(),
        ));
    }
    if !body.keyfile.is_object() {
        return Err(ApiError::BadRequest("keyfile must be an object".into()));
    }
    let hash = nntdrive_crypto::hash_verifier(&body.verifier)
        .map_err(|_| ApiError::Internal(anyhow::anyhow!("verifier hashing failed")))?;

    let mut tx = state.pool.begin().await?;
    let is_admin = nntdrive_storage::store::account_creation_is_admin(
        &mut tx,
        state.config.allow_registration,
        false,
    )
    .await?
    .ok_or(ApiError::Forbidden)?;
    let existing: Option<Uuid> =
        sqlx::query_scalar("SELECT id FROM accounts WHERE lower(email) = lower($1)")
            .bind(&body.email)
            .fetch_optional(&mut *tx)
            .await?;
    if existing.is_some() {
        return Err(ApiError::Conflict("email already registered".into()));
    }
    sqlx::query(
        "INSERT INTO accounts (id, email, password_hash, display_name, is_admin, keyfile, recovery_kit, quota_bytes)
         VALUES ($1, lower($2), $3, $4, $5, $6, $7, $8)",
    )
    .bind(body.account_id)
    .bind(body.email.trim())
    .bind(hash)
    .bind(body.display_name.unwrap_or_default())
    .bind(is_admin)
    .bind(&body.keyfile)
    .bind(&body.recovery_kit)
    .bind(state.config.default_quota_bytes)
    .execute(&mut *tx)
    .await?;
    let device_id = upsert_device_tx(
        &mut tx,
        body.account_id,
        body.device.id,
        body.device.platform.as_deref().unwrap_or("unknown"),
        &body.device.public_key,
    )
    .await?;
    let (token, token_id) =
        issue_token_tx(&mut tx, body.account_id, Some(device_id), "client").await?;
    tx.commit().await?;
    Ok((
        StatusCode::CREATED,
        Json(json!({
            "account_id": body.account_id,
            "device_id": device_id,
            "token": token,
            "token_id": token_id,
            "is_admin": is_admin,
        })),
    ))
}

#[derive(Debug, Deserialize)]
pub struct LoginPayload {
    pub email: String,
    pub verifier: String,
    #[serde(default)]
    pub device: Option<DevicePayload>,
}

pub async fn login(
    State(state): State<AppState>,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    Json(body): Json<LoginPayload>,
) -> ApiResult<impl IntoResponse> {
    if !state.limiter.allow(addr.ip()).await {
        return Err(ApiError::TooManyRequests);
    }
    let row = sqlx::query_as::<_, (Uuid, String, bool, Option<Value>, Option<Value>)>(
        "SELECT id, password_hash, disabled, keyfile, recovery_kit FROM accounts WHERE lower(email) = lower($1)",
    )
    .bind(body.email.trim())
    .fetch_optional(&state.pool)
    .await?
    .ok_or(ApiError::Unauthorized)?;
    if row.2 {
        return Err(ApiError::Unauthorized);
    }
    if !nntdrive_crypto::verify_verifier(&body.verifier, &row.1) {
        return Err(ApiError::Unauthorized);
    }
    let account_id = row.0;
    let (device_id, token) = match body.device {
        Some(device) => {
            let public_key = crate::error::unb64(&device.public_key)
                .map_err(|_| ApiError::BadRequest("bad device key".into()))?;
            if public_key.len() != 32 {
                return Err(ApiError::BadRequest(
                    "device public_key must be 32 bytes".into(),
                ));
            }
            let mut tx = state.pool.begin().await?;
            let id = upsert_device_tx(
                &mut tx,
                account_id,
                device.id,
                device.platform.as_deref().unwrap_or("unknown"),
                &device.public_key,
            )
            .await?;
            let (token, _) = issue_token_tx(&mut tx, account_id, Some(id), "client").await?;
            tx.commit().await?;
            (Some(id), token)
        }
        None => {
            let mut tx = state.pool.begin().await?;
            let (token, _) = issue_token_tx(&mut tx, account_id, None, "client").await?;
            tx.commit().await?;
            (None, token)
        }
    };

    let (quota, usage): (Option<i64>, i64) = sqlx::query_as(
        "SELECT a.quota_bytes,
                (SELECT COALESCE(SUM(plaintext_len),0)::bigint FROM chunks c WHERE c.account_id = a.id)
         FROM accounts a WHERE a.id = $1",
    )
    .bind(account_id)
    .fetch_one(&state.pool)
    .await?;
    Ok(Json(json!({
        "account_id": account_id,
        "device_id": device_id,
        "token": token,
        "keyfile": row.3,
        "recovery_kit": row.4,
        "quota_bytes": quota,
        "used_bytes": usage,
    })))
}

/// Resolves an email to its account id so a new device can derive the
/// account-bound Argon2 verifier before logging in. Rate-limited and reveals
/// only the account UUID; it does not confirm credentials.
#[derive(Debug, Deserialize)]
pub struct LookupQuery {
    pub email: String,
}

pub async fn lookup_account(
    State(state): State<AppState>,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    axum::extract::Query(q): axum::extract::Query<LookupQuery>,
) -> ApiResult<impl IntoResponse> {
    if !state.limiter.allow(addr.ip()).await {
        return Err(ApiError::TooManyRequests);
    }
    let account_id: Option<Uuid> = sqlx::query_scalar(
        "SELECT id FROM accounts WHERE lower(email) = lower($1) AND disabled = FALSE",
    )
    .bind(q.email.trim())
    .fetch_optional(&state.pool)
    .await?;
    match account_id {
        Some(id) => Ok(Json(json!({ "account_id": id }))),
        None => Err(ApiError::NotFound),
    }
}

/// Reports whether this backend has no accounts yet, so a client can show the
/// first-run setup flow.
pub async fn setup_status(State(state): State<AppState>) -> ApiResult<impl IntoResponse> {
    let count: i64 = sqlx::query_scalar("SELECT count(*) FROM accounts")
        .fetch_one(&state.pool)
        .await?;
    Ok(Json(json!({
        "setup_required": count == 0,
        "registration_allowed": state.config.allow_registration,
    })))
}

#[derive(Debug, Deserialize)]
pub struct NewTokenPayload {
    pub label: String,
}

/// Mints an additional bearer token for the authenticated account. Used by the
/// first-run flow to hand the user an admin dashboard token once.
pub async fn create_token(
    State(state): State<AppState>,
    auth: Auth,
    Json(body): Json<NewTokenPayload>,
) -> ApiResult<impl IntoResponse> {
    let label = body.label.trim();
    if label.is_empty()
        || label.len() > 64
        || !label
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        return Err(ApiError::BadRequest(
            "label must be 1-64 letters, digits, '-' or '_'".into(),
        ));
    }
    let token = random_token();
    let id = Uuid::new_v4();
    // Serialize additional bound credentials with retirement/revocation, so a
    // request admitted before retirement cannot mint a token after invalidation.
    let mut tx = state.pool.begin().await?;
    sqlx::query("SELECT id FROM accounts WHERE id=$1 FOR UPDATE")
        .bind(auth.account_id)
        .fetch_one(&mut *tx)
        .await?;
    auth.revalidate_on(&mut *tx).await?;
    let expires: DateTime<Utc> = sqlx::query_scalar(
        "INSERT INTO api_tokens (id, account_id, device_id, token_hash, scope, expires_at)
         VALUES ($1, $2, $3, $4, 'client', now() + interval '90 days')
         RETURNING expires_at",
    )
    .bind(id)
    .bind(auth.account_id)
    .bind(auth.device_id)
    .bind(sha256(token.as_bytes()).as_slice())
    .fetch_one(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok((
        StatusCode::CREATED,
        Json(json!({
            "id": id,
            "token": token,
            "label": label,
            "expires_at": expires,
        })),
    ))
}

async fn upsert_device_tx(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    account_id: Uuid,
    requested_id: Option<Uuid>,
    platform: &str,
    public_key: &str,
) -> ApiResult<Uuid> {
    // Serialize resolution and insertion across backend replicas, including the
    // empty-key case. No namespace/event writer is called while holding this gate.
    sqlx::query("SELECT id FROM accounts WHERE id = $1 FOR UPDATE")
        .bind(account_id)
        .fetch_one(&mut **tx)
        .await?;
    let existing: Option<(Uuid, String, Option<DateTime<Utc>>)> =
        match requested_id {
            Some(id) => sqlx::query_as(
                "SELECT account_id, public_key, COALESCE(revoked_at, retired_at) FROM devices WHERE id = $1 FOR UPDATE",
            )
            .bind(id)
            .fetch_optional(&mut **tx)
            .await?,
            None => None,
        };
    let id = if let Some((owner, key, revoked)) = existing {
        if owner != account_id || revoked.is_some() {
            return Err(ApiError::Unauthorized);
        }
        if key != public_key {
            return Err(ApiError::Conflict("device identity does not match".into()));
        }
        requested_id.expect("existing row requires a requested ID")
    } else {
        // Include revoked identities even when retired: a fresh ID must not
        // bypass security revocation. Explicit non-revoked retirements alone
        // leave resolution, never their roots. Bound legacy ambiguity detection.
        let matches: Vec<(Uuid, Option<DateTime<Utc>>)> = sqlx::query_as(
            "SELECT id, revoked_at FROM devices WHERE account_id = $1 AND public_key = $2 AND (retired_at IS NULL OR revoked_at IS NOT NULL) ORDER BY id LIMIT 2 FOR UPDATE",
        ).bind(account_id).bind(public_key).fetch_all(&mut **tx).await?;
        match matches.as_slice() {
            [] => {
                let id = requested_id.unwrap_or_else(Uuid::new_v4);
                let inserted: Option<Uuid> = sqlx::query_scalar(
                    "INSERT INTO devices (id, account_id, name, public_key, platform, last_seen_at)
                     VALUES ($1, $2, 'Device', $3, $4, now()) ON CONFLICT (id) DO NOTHING RETURNING id",
                ).bind(id).bind(account_id).bind(public_key).bind(platform)
                    .fetch_optional(&mut **tx).await?;
                // A concurrent different account can claim a requested UUID.
                return inserted.ok_or(ApiError::Unauthorized);
            }
            [(id, None)] => *id,
            [(_, Some(_))] => return Err(ApiError::Unauthorized),
            _ => {
                return Err(ApiError::Conflict(
                    "device identity is ambiguous; explicit repair required".into(),
                ))
            }
        }
    };
    sqlx::query(
        "UPDATE devices SET last_seen_at = now(), name = 'Device', platform = $2 WHERE id = $1 AND account_id = $3",
    ).bind(id).bind(platform).bind(account_id).execute(&mut **tx).await?;
    Ok(id)
}

async fn issue_token_tx(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    account_id: Uuid,
    device_id: Option<Uuid>,
    scope: &str,
) -> ApiResult<(String, Uuid)> {
    let token = random_token();
    let id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO api_tokens (id, account_id, device_id, token_hash, scope, expires_at)
         VALUES ($1, $2, $3, $4, $5, now() + interval '90 days')",
    )
    .bind(id)
    .bind(account_id)
    .bind(device_id)
    .bind(sha256(token.as_bytes()).as_slice())
    .bind(scope)
    .execute(&mut **tx)
    .await?;
    Ok((token, id))
}

fn validate_email(email: &str) -> Result<(), ApiError> {
    let email = email.trim();
    if email.len() < 3
        || email.len() > 320
        || !email.contains('@')
        || email.contains(char::is_whitespace)
    {
        return Err(ApiError::BadRequest("invalid email".into()));
    }
    Ok(())
}

pub async fn logout(State(state): State<AppState>, auth: Auth) -> ApiResult<impl IntoResponse> {
    sqlx::query("UPDATE api_tokens SET revoked_at = now() WHERE id = $1")
        .bind(auth.token_id)
        .execute(&state.pool)
        .await?;
    Ok(crate::state::json_ok("logged out"))
}

pub async fn me(State(state): State<AppState>, auth: Auth) -> ApiResult<impl IntoResponse> {
    let (email, display_name, is_admin, quota, created_at): (
        String,
        String,
        bool,
        Option<i64>,
        DateTime<Utc>,
    ) = sqlx::query_as(
        "SELECT email, display_name, is_admin, quota_bytes, created_at FROM accounts WHERE id = $1",
    )
    .bind(auth.account_id)
    .fetch_one(&state.pool)
    .await?;
    let (_, used) = state.store.count_storage(auth.account_id).await?;
    let devices: Vec<DeviceListRow> = sqlx::query_as(
        "SELECT id, 'Device'::text, platform, last_seen_at, revoked_at, retired_at, retired_to, repair_revision FROM devices WHERE account_id = $1 ORDER BY created_at",
    )
    .bind(auth.account_id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "account_id": auth.account_id,
        "email": email,
        "display_name": display_name,
        "is_admin": is_admin,
        "quota_bytes": quota,
        "used_bytes": used,
        "created_at": created_at,
        "devices": devices.iter().map(|d| json!({
            "id": d.0, "name": d.1, "platform": d.2,
            "last_seen_at": d.3, "revoked_at": d.4,
            "retired_at": d.5, "retired_to": d.6, "repair_revision": d.7,
            "current": Some(d.0) == auth.device_id
        })).collect::<Vec<_>>(),
    })))
}

pub async fn list_devices(
    State(state): State<AppState>,
    auth: Auth,
) -> ApiResult<impl IntoResponse> {
    let devices: Vec<DeviceListFullRow> = sqlx::query_as(
        "SELECT id, 'Device'::text, platform, created_at, last_seen_at, revoked_at, retired_at, retired_to, repair_revision
             FROM devices WHERE account_id = $1 ORDER BY created_at",
    )
    .bind(auth.account_id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "devices": devices.iter().map(|d| json!({
            "id": d.0, "name": d.1, "platform": d.2, "created_at": d.3,
            "last_seen_at": d.4, "revoked_at": d.5, "current": Some(d.0) == auth.device_id,
            "retired_at": d.6, "retired_to": d.7, "repair_revision": d.8
        })).collect::<Vec<_>>()
    })))
}

pub async fn revoke_device(
    State(state): State<AppState>,
    auth: Auth,
    Path(id): Path<Uuid>,
) -> ApiResult<impl IntoResponse> {
    let mut tx = state.pool.begin().await?;
    sqlx::query("SELECT id FROM accounts WHERE id=$1 FOR UPDATE")
        .bind(auth.account_id)
        .fetch_one(&mut *tx)
        .await?;
    auth.revalidate_on(&mut *tx).await?;
    let updated = sqlx::query(
        "UPDATE devices SET revoked_at = now(), repair_revision = repair_revision + 1 WHERE id = $1 AND account_id = $2 AND revoked_at IS NULL",
    )
    .bind(id)
    .bind(auth.account_id)
    .execute(&mut *tx)
    .await?
    .rows_affected();
    if updated == 0 {
        return Err(ApiError::NotFound);
    }
    sqlx::query("UPDATE api_tokens SET revoked_at = now() WHERE device_id = $1 AND account_id = $2 AND revoked_at IS NULL")
        .bind(id)
        .bind(auth.account_id)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    // Note: content encrypted under the old key epoch stays readable to the
    // removed device. Clients must rotate the AMK and re-wrap it for remaining
    // devices; the server reports this in the response.
    Ok(Json(json!({
        "status": "revoked",
        "key_rotation_required": true,
        "message": "rotate the account master key and wrap it for remaining devices"
    })))
}

/// Returns the account keyfile for an authenticated device. It is encrypted
/// with the account password, so the server still cannot read it. The stored
/// recovery kit is returned alongside it (encrypted with the offline recovery
/// code) so a client can tell whether a kit needs replacing after a rotation.
pub async fn get_keyfile(
    State(state): State<AppState>,
    auth: Auth,
) -> ApiResult<impl IntoResponse> {
    let row: Option<(Option<Value>, Option<Value>)> =
        sqlx::query_as("SELECT keyfile, recovery_kit FROM accounts WHERE id = $1")
            .bind(auth.account_id)
            .fetch_optional(&state.pool)
            .await?;
    match row {
        Some((Some(keyfile), recovery_kit)) if keyfile.is_object() => Ok(Json(
            json!({ "keyfile": keyfile, "recovery_kit": recovery_kit }),
        )),
        _ => Err(ApiError::NotFound),
    }
}

#[derive(Debug, Deserialize)]
pub struct PublishKeyfilePayload {
    pub keyfile: Value,
    pub expected_epoch: u32,
    /// Recovery kit minted for the new epoch. Required when the account already
    /// stores a kit: the old one cannot read post-rotation content.
    #[serde(default)]
    pub recovery_kit: Option<Value>,
}

/// Publishes a rotated keyfile. Rotation happens client-side, so the server
/// only stores the new password-wrapped keyfile and refuses stale writers:
/// `expected_epoch` must still be the stored epoch and the new keyfile must
/// carry exactly the next one. Repeating an already applied publish returns
/// success, because a client cannot tell a lost response from a lost request.
///
/// A kit supplied with the keyfile is validated for the same account and the
/// new epoch and stored in the same transaction, so the stored kit never
/// disagrees with the stored keyfile.
pub async fn publish_keyfile(
    State(state): State<AppState>,
    auth: Auth,
    Json(body): Json<PublishKeyfilePayload>,
) -> ApiResult<impl IntoResponse> {
    if !body.keyfile.is_object() {
        return Err(ApiError::BadRequest("keyfile must be an object".into()));
    }
    let account_id: Uuid = body
        .keyfile
        .get("account_id")
        .and_then(Value::as_str)
        .and_then(|raw| raw.parse().ok())
        .ok_or_else(|| ApiError::BadRequest("keyfile account_id is required".into()))?;
    if account_id != auth.account_id {
        return Err(ApiError::Forbidden);
    }
    let epoch = body
        .keyfile
        .get("epoch")
        .and_then(Value::as_u64)
        .ok_or_else(|| ApiError::BadRequest("keyfile epoch is required".into()))?;
    let next_epoch = u64::from(body.expected_epoch) + 1;
    if epoch != next_epoch {
        return Err(ApiError::BadRequest(
            "keyfile epoch must follow the expected epoch".into(),
        ));
    }
    let key_epoch = i32::try_from(epoch)
        .map_err(|_| ApiError::BadRequest("keyfile epoch is out of range".into()))?;
    if let Some(kit) = &body.recovery_kit {
        if !kit.is_object() {
            return Err(ApiError::BadRequest(
                "recovery_kit must be an object".into(),
            ));
        }
        let kit_account: Uuid = kit
            .get("account_id")
            .and_then(Value::as_str)
            .and_then(|raw| raw.parse().ok())
            .ok_or_else(|| ApiError::BadRequest("recovery kit account_id is required".into()))?;
        if kit_account != auth.account_id {
            return Err(ApiError::Forbidden);
        }
        let kit_epoch = kit
            .get("epoch")
            .and_then(Value::as_u64)
            .ok_or_else(|| ApiError::BadRequest("recovery kit epoch is required".into()))?;
        if kit_epoch != epoch {
            return Err(ApiError::BadRequest(
                "recovery kit epoch must match the new keyfile epoch".into(),
            ));
        }
    }

    let mut tx = state.pool.begin().await?;
    let stored: Option<(Option<Value>, Option<Value>)> =
        sqlx::query_as("SELECT keyfile, recovery_kit FROM accounts WHERE id = $1 FOR UPDATE")
            .bind(auth.account_id)
            .fetch_optional(&mut *tx)
            .await?;
    let (stored_keyfile, stored_kit) = stored.ok_or(ApiError::NotFound)?;
    let stored_keyfile = stored_keyfile.ok_or(ApiError::NotFound)?;
    if stored_keyfile == body.keyfile {
        // A repeated publish must not leave the kit behind the keyfile.
        if let Some(kit) = &body.recovery_kit {
            if stored_kit.as_ref() != Some(kit) {
                sqlx::query("UPDATE accounts SET recovery_kit = $2 WHERE id = $1")
                    .bind(auth.account_id)
                    .bind(kit)
                    .execute(&mut *tx)
                    .await?;
            }
        }
        tx.commit().await?;
        return Ok(Json(json!({ "epoch": epoch, "already_applied": true })));
    }
    let stored_epoch = stored_keyfile
        .get("epoch")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    if stored_epoch != u64::from(body.expected_epoch) {
        tx.rollback().await?;
        return Err(ApiError::Conflict(
            "keyfile epoch changed; reload the account key".into(),
        ));
    }
    if stored_kit.is_some() && body.recovery_kit.is_none() {
        tx.rollback().await?;
        return Err(ApiError::Conflict(
            "account stores a recovery kit; publish the kit for the new epoch with the keyfile"
                .into(),
        ));
    }
    sqlx::query("UPDATE accounts SET keyfile = $2, recovery_kit = $3 WHERE id = $1")
        .bind(auth.account_id)
        .bind(&body.keyfile)
        .bind(&body.recovery_kit)
        .execute(&mut *tx)
        .await?;
    if let Some(device_id) = auth.device_id {
        sqlx::query("UPDATE devices SET key_epoch = $3 WHERE account_id = $1 AND id = $2")
            .bind(auth.account_id)
            .bind(device_id)
            .bind(key_epoch)
            .execute(&mut *tx)
            .await?;
    }
    tx.commit().await?;
    Ok(Json(json!({ "epoch": epoch })))
}

/// Stores an encrypted provider password for the admin API. Never returns it.
pub fn seal_provider_password(state: &AppState, password: &str) -> Vec<u8> {
    encrypt_secret(&state.config.secret_key, password.as_bytes())
}

pub fn public_device_key(public_key: &str) -> String {
    public_key.to_string()
}

pub fn token_hash_hex(token: &str) -> String {
    hex(&sha256(token.as_bytes()))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn redacted_key(keyfile: &Value) -> Value {
    json!({ "present": keyfile.is_object() })
}

pub fn _unused_b64() -> String {
    b64(b"")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn live_auth_debug_redacts_credential_digest() {
        let auth = Auth {
            account_id: Uuid::nil(),
            device_id: None,
            token_id: Uuid::nil(),
            is_admin: false,
            token_hash: TokenHash([123; 32]),
        };
        let debug = format!("{auth:?}");
        assert!(debug.contains("token_hash: [REDACTED]"));
        assert!(!debug.contains("123"));
    }
}
