async fn wait_for_archive_gate(pool: &sqlx::PgPool, blocker: i32) {
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        loop {
            let waiting: bool = sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE $1 = ANY(pg_blocking_pids(pid)))")
                .bind(blocker).fetch_one(pool).await.unwrap();
            if waiting { break; }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    }).await.expect("router request must reach the held account gate");
}

#[tokio::test]
async fn archive_revalidates_actor_after_waiting_gate_without_any_writes() {
    for invalidation in [
        "token_revoke",
        "token_expire",
        "device_revoke",
        "device_retire",
    ] {
        let env = env().await;
        let alice = register(&env.state, None).await;
        let (target, _) = legacy_duplicate(&env.state, &alice, &alice.key).await;
        let body = archive_observation(&env.state, &alice.token, target, true).await;
        let mut gate = env.state.pool.begin().await.unwrap();
        sqlx::query("SELECT id FROM accounts WHERE id=$1 FOR UPDATE")
            .bind(alice.id)
            .execute(&mut *gate)
            .await
            .unwrap();
        let pid: i32 = sqlx::query_scalar("SELECT pg_backend_pid()")
            .fetch_one(&mut *gate)
            .await
            .unwrap();
        let state = env.state.clone();
        let token = alice.token.clone();
        let task = tokio::spawn(async move { archive_request(&state, &token, target, body).await });
        wait_for_archive_gate(&env.state.pool, pid).await;
        let query = match invalidation {
            "token_revoke" => "UPDATE api_tokens SET revoked_at=now() WHERE account_id=$1",
            "token_expire" => {
                "UPDATE api_tokens SET expires_at=now()-interval '1 second' WHERE account_id=$1"
            }
            "device_revoke" => "UPDATE devices SET revoked_at=now() WHERE account_id=$1",
            _ => "UPDATE devices SET retired_at=now(),retired_to=$2 WHERE account_id=$1 AND id<>$2",
        };
        if invalidation == "device_retire" {
            sqlx::query(query)
                .bind(alice.id)
                .bind(target)
                .execute(&mut *gate)
                .await
                .unwrap();
        } else {
            sqlx::query(query)
                .bind(alice.id)
                .execute(&mut *gate)
                .await
                .unwrap();
        }
        gate.commit().await.unwrap();
        assert_eq!(
            tokio::time::timeout(std::time::Duration::from_secs(5), task)
                .await
                .unwrap()
                .unwrap()
                .0,
            StatusCode::UNAUTHORIZED,
            "{invalidation}"
        );
        let unchanged: bool = sqlx::query_scalar("SELECT archived_at IS NULL AND archive_revision=0 FROM devices WHERE account_id=$1 AND id=$2")
            .bind(alice.id).bind(target).fetch_one(&env.state.pool).await.unwrap();
        assert!(unchanged);
        let audits: i64 = sqlx::query_scalar("SELECT count(*) FROM audit_log WHERE account_id=$1")
            .bind(alice.id)
            .fetch_one(&env.state.pool)
            .await
            .unwrap();
        assert_eq!(audits, 0);
    }
}

#[tokio::test]
async fn archive_single_connection_concurrent_writes_and_security_separation() {
    let env = env().await;
    let alice = register(&env.state, None).await;
    let (target, target_token) = legacy_duplicate(&env.state, &alice, &alice.key).await;
    let schema = env._db.schema.clone();
    let pool = sqlx::postgres::PgPoolOptions::new()
        .max_connections(1)
        .acquire_timeout(std::time::Duration::from_secs(10))
        .after_connect(move |connection, _| {
            let query = format!("SET search_path TO \"{schema}\"");
            Box::pin(async move {
                sqlx::query(&query).execute(connection).await?;
                Ok(())
            })
        })
        .connect_with((*env.state.pool.connect_options()).clone())
        .await
        .unwrap();
    let nntp = Arc::new(NntpPool::new(vec![env._server.client_config()]).unwrap());
    let state = AppState::new(pool.clone(), nntp, (*env.state.config).clone()).unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        let body = archive_observation(&state, &alice.token, target, true).await;
        let (a, b) = tokio::join!(
            archive_request(&state, &alice.token, target, body.clone()),
            archive_request(&state, &alice.token, target, body)
        );
        let mut statuses = [a.0.as_u16(), b.0.as_u16()];
        statuses.sort();
        assert_eq!(statuses, [200, 409]);
        let readback = archive_observation(&state, &alice.token, target, false).await;
        assert_eq!(readback["expected_archive_revision"], 1);
        assert_eq!(
            call(
                &state,
                "GET",
                "/api/v1/me",
                Some(&target_token),
                Value::Null
            )
            .await
            .0,
            StatusCode::OK
        );
        // Login does not clear archive, and current archived rows remain in report.
        assert_eq!(
            identity_login(&state, &alice, Some(target), &alice.key)
                .await
                .0,
            StatusCode::OK
        );
        let (_, report) = call(
            &state,
            "GET",
            "/api/v1/devices/duplicate-report",
            Some(&target_token),
            Value::Null,
        )
        .await;
        let row = report["devices"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["id"] == json!(target))
            .unwrap();
        assert_eq!(row["current"], true);
        assert!(!row["archived_at"].is_null());
        assert_eq!(
            call(
                &state,
                "DELETE",
                &format!("/api/v1/devices/{target}"),
                Some(&alice.token),
                Value::Null
            )
            .await
            .0,
            StatusCode::OK
        );
        let body = archive_observation(&state, &alice.token, target, false).await;
        assert_eq!(
            archive_request(&state, &alice.token, target, body).await.0,
            StatusCode::OK
        );
        assert_eq!(
            call(
                &state,
                "GET",
                "/api/v1/me",
                Some(&target_token),
                Value::Null
            )
            .await
            .0,
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            identity_login(&state, &alice, Some(target), &alice.key)
                .await
                .0,
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(pool.size(), 1);
    })
    .await
    .expect("report/write/readback must not acquire a second pool connection");
    pool.close().await;
}

#[tokio::test]
async fn archive_rechecks_absent_mapping_after_real_root_writer_wins_gate() {
    let env = env().await;
    let alice = register(&env.state, None).await;
    let (target, token) = legacy_duplicate(&env.state, &alice, &alice.key).await;
    let body = archive_observation(&env.state, &alice.token, target, true).await;
    let mut gate = env.state.pool.begin().await.unwrap();
    sqlx::query("SELECT id FROM accounts WHERE id=$1 FOR UPDATE")
        .bind(alice.id)
        .execute(&mut *gate)
        .await
        .unwrap();
    let pid: i32 = sqlx::query_scalar("SELECT pg_backend_pid()")
        .fetch_one(&mut *gate)
        .await
        .unwrap();
    let node = Uuid::new_v4();
    let state = env.state.clone();
    let root = tokio::spawn(async move {
        call(
            &state,
            "POST",
            "/api/v1/roots",
            Some(&token),
            json!({"kind":"device","node_id":node,"name_enc":STANDARD.encode([1,2,3])}),
        )
        .await
    });
    wait_for_archive_gate(&env.state.pool, pid).await;
    // Bootstrap now owns the advisory lock and waits on the account row.
    // Archive must queue behind it rather than validating absence before the gate.
    let state = env.state.clone();
    let token = alice.token.clone();
    let archive = tokio::spawn(async move { archive_request(&state, &token, target, body).await });
    gate.commit().await.unwrap();
    assert_eq!(
        tokio::time::timeout(std::time::Duration::from_secs(5), root)
            .await
            .unwrap()
            .unwrap()
            .0,
        StatusCode::CREATED
    );
    assert_eq!(
        tokio::time::timeout(std::time::Duration::from_secs(5), archive)
            .await
            .unwrap()
            .unwrap()
            .0,
        StatusCode::CONFLICT
    );
    let body = archive_observation(&env.state, &alice.token, target, true).await;
    assert_eq!(body["expected_node_id"], json!(node));
    assert_eq!(
        archive_request(&env.state, &alice.token, target, body)
            .await
            .0,
        StatusCode::OK
    );
}
