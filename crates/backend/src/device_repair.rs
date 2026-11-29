//! Explicit same-key retirement. No namespace rows or encryption envelopes change.
use crate::{
    auth::Auth,
    error::{unb64, ApiError, ApiResult},
    state::AppState,
};
use axum::{
    extract::{Path, Query, State},
    Json,
};
use chrono::{DateTime, Utc};
use serde::Deserialize;
use serde_json::{json, Value};
use sqlx::Row;
use uuid::Uuid;

#[derive(Deserialize)]
pub struct ReportQuery {
    pub after: Option<Uuid>,
}

/// One bounded page of all identities, including distinct-key orphans for manual
/// review. Only identical stored public keys are evidence of duplicate enrollment.
pub async fn report(
    State(state): State<AppState>,
    auth: Auth,
    Query(q): Query<ReportQuery>,
) -> ApiResult<Json<Value>> {
    let rows = sqlx::query(
        "SELECT d.id, d.platform, d.created_at, d.last_seen_at, d.revoked_at,
                d.retired_at, d.retired_to, d.repair_revision, d.public_key,
                d.archived_at, d.archive_revision,
                r.node_id,
                (SELECT count(*) FROM devices m WHERE m.account_id=d.account_id
                    AND m.public_key=d.public_key) AS same_key_count
         FROM devices d LEFT JOIN account_roots r ON r.account_id=d.account_id
            AND r.device_id=d.id AND r.kind='device'
         WHERE d.account_id=$1 AND ($2::uuid IS NULL OR d.id>$2)
         ORDER BY d.id LIMIT 101",
    )
    .bind(auth.account_id)
    .bind(q.after)
    .fetch_all(&state.pool)
    .await?;
    let next = if rows.len() > 100 {
        Some(rows[99].get::<Uuid, _>("id"))
    } else {
        None
    };
    let devices: Vec<Value> = rows
        .iter()
        .take(100)
        .map(|r| {
            let key: String = r.get("public_key");
            let valid_key = unb64(&key).is_ok_and(|bytes| bytes.len() == 32);
            json!({
                "id": r.get::<Uuid,_>("id"), "platform": r.get::<String,_>("platform"),
                "created_at": r.get::<DateTime<Utc>,_>("created_at"),
                "last_seen_at": r.get::<Option<DateTime<Utc>>,_>("last_seen_at"),
                "revoked_at": r.get::<Option<DateTime<Utc>>,_>("revoked_at"),
                "retired_at": r.get::<Option<DateTime<Utc>>,_>("retired_at"),
                "retired_to": r.get::<Option<Uuid>,_>("retired_to"),
                "archive_revision": r.get::<i64,_>("archive_revision"),
                "archived_at": r.get::<Option<DateTime<Utc>>,_>("archived_at"),
                "repair_revision": r.get::<i64,_>("repair_revision"),
                "node_id": r.get::<Option<Uuid>,_>("node_id"),
                "current": Some(r.get::<Uuid,_>("id")) == auth.device_id,
                "public_key": key, "valid_public_key": valid_key,
                "same_key_count": r.get::<i64,_>("same_key_count"),
                "duplicate_candidate": valid_key && r.get::<i64,_>("same_key_count") > 1
            })
        })
        .collect();
    Ok(Json(json!({"devices": devices, "next": next})))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RepairPayload {
    pub canonical_device_id: Uuid,
    pub expected_revision: i64,
    pub canonical_revision: i64,
}

pub async fn retire(
    State(state): State<AppState>,
    auth: Auth,
    Path(id): Path<Uuid>,
    Json(body): Json<RepairPayload>,
) -> ApiResult<Json<Value>> {
    change(&state, &auth, id, body, true).await
}
pub async fn restore(
    State(state): State<AppState>,
    auth: Auth,
    Path(id): Path<Uuid>,
    Json(body): Json<RepairPayload>,
) -> ApiResult<Json<Value>> {
    change(&state, &auth, id, body, false).await
}

async fn change(
    state: &AppState,
    auth: &Auth,
    id: Uuid,
    body: RepairPayload,
    retire: bool,
) -> ApiResult<Json<Value>> {
    if id == body.canonical_device_id || Some(id) == auth.device_id {
        return Err(ApiError::Conflict(
            "cannot repair self or the current device".into(),
        ));
    }
    let mut tx = state.pool.begin().await?;
    // Same account gate as enrollment and namespace writers. Lock identities too
    // so revocation cannot change eligibility between validation and publication.
    sqlx::query("SELECT id FROM accounts WHERE id=$1 FOR UPDATE")
        .bind(auth.account_id)
        .fetch_one(&mut *tx)
        .await?;
    auth.revalidate_on(&mut *tx).await?;
    let rows = sqlx::query("SELECT id, public_key, revoked_at, retired_to, repair_revision FROM devices WHERE account_id=$1 AND id=ANY($2) ORDER BY id FOR UPDATE")
        .bind(auth.account_id).bind(vec![id, body.canonical_device_id]).fetch_all(&mut *tx).await?;
    let target = rows
        .iter()
        .find(|r| r.get::<Uuid, _>("id") == id)
        .ok_or(ApiError::NotFound)?;
    let canonical = rows
        .iter()
        .find(|r| r.get::<Uuid, _>("id") == body.canonical_device_id)
        .ok_or(ApiError::NotFound)?;
    let key: String = target.get("public_key");
    if key != canonical.get::<String, _>("public_key") || !unb64(&key).is_ok_and(|b| b.len() == 32)
    {
        return Err(ApiError::Conflict(
            "repair requires identical valid public keys".into(),
        ));
    }
    let target_revision: i64 = target.get("repair_revision");
    if target_revision != body.expected_revision
        || canonical.get::<i64, _>("repair_revision") != body.canonical_revision
    {
        return Err(ApiError::Conflict(
            "device repair state changed; reload report".into(),
        ));
    }
    if target
        .get::<Option<DateTime<Utc>>, _>("revoked_at")
        .is_some()
        || canonical
            .get::<Option<DateTime<Utc>>, _>("revoked_at")
            .is_some()
        || canonical.get::<Option<Uuid>, _>("retired_to").is_some()
    {
        return Err(ApiError::Conflict(
            "revoked identities and retired canonicals cannot be repaired".into(),
        ));
    }
    let retired_to: Option<Uuid> = target.get("retired_to");
    if (retire && retired_to.is_some()) || (!retire && retired_to != Some(body.canonical_device_id))
    {
        return Err(ApiError::Conflict(
            "retirement state does not match request".into(),
        ));
    }
    let dependents: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM devices WHERE account_id=$1 AND retired_to=$2)",
    )
    .bind(auth.account_id)
    .bind(id)
    .fetch_one(&mut *tx)
    .await?;
    if dependents {
        return Err(ApiError::Conflict(
            "device is canonical for retired identities; restore them first".into(),
        ));
    }
    let revision: i64 = sqlx::query_scalar(
        "UPDATE devices SET retired_to=$3, retired_at=CASE WHEN $3::uuid IS NULL THEN NULL ELSE now() END,
            repair_revision=repair_revision+1 WHERE account_id=$1 AND id=$2 RETURNING repair_revision"
    ).bind(auth.account_id).bind(id).bind(if retire {Some(body.canonical_device_id)} else {None}).fetch_one(&mut *tx).await?;
    if retire {
        // Irreversible credential invalidation is deliberate. Reversal restores
        // enrollment eligibility, never resurrects any previously revoked token.
        sqlx::query("UPDATE api_tokens SET revoked_at=now() WHERE account_id=$1 AND device_id=$2 AND revoked_at IS NULL")
            .bind(auth.account_id).bind(id).execute(&mut *tx).await?;
    }
    sqlx::query("INSERT INTO audit_log(account_id,device_id,action,detail) VALUES($1,$2,$3,$4)")
        .bind(auth.account_id).bind(auth.device_id)
        .bind(if retire {"device_retire"} else {"device_restore"})
        .bind(json!({"device_id": id, "canonical_device_id": body.canonical_device_id, "repair_revision": revision}))
        .execute(&mut *tx).await?;
    tx.commit().await?;
    Ok(Json(
        json!({"device_id": id, "retired_to": if retire {Some(body.canonical_device_id)} else {None}, "repair_revision": revision, "tokens_restored": false}),
    ))
}
