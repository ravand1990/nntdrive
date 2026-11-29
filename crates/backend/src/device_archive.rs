//! Account-private presentation metadata, never identity repair or security revocation.
use crate::{
    api::lock_namespace,
    auth::Auth,
    error::{ApiError, ApiResult},
    state::AppState,
};
use axum::{
    extract::{Path, State},
    Json,
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Deserializer};
use serde_json::{json, Value};
use sqlx::Row;
use uuid::Uuid;

// Unlike a bare Option, a deserialize_with field without default is required:
// omission must not be mistaken for the owner's explicit observation of absence.
fn explicit_nullable<'de, D, T>(deserializer: D) -> Result<Option<T>, D::Error>
where
    D: Deserializer<'de>,
    T: Deserialize<'de>,
{
    Option::<T>::deserialize(deserializer)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ArchivePayload {
    pub archived: bool,
    pub expected_archive_revision: i64,
    pub expected_repair_revision: i64,
    #[serde(deserialize_with = "explicit_nullable")]
    pub expected_last_seen_at: Option<DateTime<Utc>>,
    #[serde(deserialize_with = "explicit_nullable")]
    pub expected_node_id: Option<Uuid>,
}

pub async fn set_archive(
    State(state): State<AppState>,
    auth: Auth,
    Path(id): Path<Uuid>,
    Json(body): Json<ArchivePayload>,
) -> ApiResult<Json<Value>> {
    if body.expected_archive_revision < 0
        || body.expected_repair_revision < 0
        || body.expected_node_id.is_some_and(|id| id.is_nil())
    {
        return Err(ApiError::BadRequest("invalid archive observation".into()));
    }
    let mut tx = state.pool.begin().await?;
    // Root bootstrap is the sole production account_roots INSERT writer. It
    // takes lock_namespace before checking/creating a mapping. Take exactly its
    // advisory -> account row order here, then device row; never acquire an
    // advisory lock after locking a device/account. Absent mappings are protected
    // by the account gate too, not just by a lock on an existing root row.
    lock_namespace(&mut tx, auth.account_id).await?;
    auth.revalidate_on(&mut *tx).await?;
    let target = sqlx::query("SELECT archived_at, archive_revision, repair_revision, last_seen_at FROM devices WHERE account_id=$1 AND id=$2 FOR UPDATE")
        .bind(auth.account_id).bind(id).fetch_optional(&mut *tx).await?.ok_or(ApiError::NotFound)?;
    let node: Option<Uuid> = sqlx::query_scalar(
        "SELECT node_id FROM account_roots WHERE account_id=$1 AND device_id=$2 AND kind='device'",
    )
    .bind(auth.account_id)
    .bind(id)
    .fetch_optional(&mut *tx)
    .await?;
    let archived_at: Option<DateTime<Utc>> = target.get("archived_at");
    let revision: i64 = target.get("archive_revision");
    if (body.archived && auth.device_id == Some(id))
        || archived_at.is_some() == body.archived
        || revision != body.expected_archive_revision
        || revision == i64::MAX
        || target.get::<i64, _>("repair_revision") != body.expected_repair_revision
        || target.get::<Option<DateTime<Utc>>, _>("last_seen_at") != body.expected_last_seen_at
        || node != body.expected_node_id
    {
        return Err(ApiError::Conflict(
            "archive observation changed or action unavailable; reload report".into(),
        ));
    }
    let archived_at: Option<DateTime<Utc>> = sqlx::query_scalar("UPDATE devices SET archived_at=CASE WHEN $3 THEN now() ELSE NULL END, archive_revision=archive_revision+1 WHERE account_id=$1 AND id=$2 RETURNING archived_at")
        .bind(auth.account_id).bind(id).bind(body.archived).fetch_one(&mut *tx).await?;
    let revision = revision + 1;
    sqlx::query("INSERT INTO audit_log(account_id,device_id,action,detail) VALUES($1,$2,'device_set_archive',$3)")
        .bind(auth.account_id).bind(auth.device_id)
        .bind(json!({"device_id":id,"archived":body.archived,"archive_revision":revision}))
        .execute(&mut *tx).await?;
    tx.commit().await?;
    Ok(Json(
        json!({"device_id":id,"archived_at":archived_at,"archive_revision":revision}),
    ))
}
