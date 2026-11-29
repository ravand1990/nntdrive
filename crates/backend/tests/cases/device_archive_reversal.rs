#[tokio::test]
async fn archive_deviceless_current_reversal_and_retired_identity_do_not_restore_credentials() {
    let env = env().await;
    let alice = register(&env.state, None).await;
    let (_, owner) = call(
        &env.state,
        "POST",
        "/api/v1/auth/login",
        None,
        json!({"email":alice.email,"verifier":"ab".repeat(32)}),
    )
    .await;
    let owner = owner["token"].as_str().unwrap();
    let body = archive_observation(&env.state, owner, alice.device, true).await;
    assert_eq!(
        archive_request(&env.state, owner, alice.device, body)
            .await
            .0,
        StatusCode::OK
    );
    // The owner's device-less credential has no current installation to infer.
    // The still-valid current device can explicitly undo, never implicitly clear.
    let body = archive_observation(&env.state, &alice.token, alice.device, false).await;
    assert_eq!(
        archive_request(&env.state, &alice.token, alice.device, body)
            .await
            .0,
        StatusCode::OK
    );
    let (target, token) = legacy_duplicate(&env.state, &alice, &alice.key).await;
    assert_eq!(
        repair(
            &env.state,
            &alice.token,
            target,
            alice.device,
            0,
            0,
            "retire"
        )
        .await
        .0,
        StatusCode::OK
    );
    let before: Value = sqlx::query_scalar("SELECT to_jsonb(d)-'archived_at'-'archive_revision' FROM devices d WHERE account_id=$1 AND id=$2")
        .bind(alice.id).bind(target).fetch_one(&env.state.pool).await.unwrap();
    for archived in [true, false] {
        let body = archive_observation(&env.state, owner, target, archived).await;
        assert_eq!(
            archive_request(&env.state, owner, target, body).await.0,
            StatusCode::OK
        );
        assert_eq!(
            call(&env.state, "GET", "/api/v1/me", Some(&token), Value::Null)
                .await
                .0,
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            identity_login(&env.state, &alice, Some(target), &alice.key)
                .await
                .0,
            StatusCode::UNAUTHORIZED
        );
    }
    let after: Value = sqlx::query_scalar("SELECT to_jsonb(d)-'archived_at'-'archive_revision' FROM devices d WHERE account_id=$1 AND id=$2")
        .bind(alice.id).bind(target).fetch_one(&env.state.pool).await.unwrap();
    assert_eq!(before, after);
}

#[tokio::test]
async fn archive_audit_failure_rolls_back_state_and_revision() {
    let env = env().await;
    let alice = register(&env.state, None).await;
    let (target, _) = legacy_duplicate(&env.state, &alice, &alice.key).await;
    let body = archive_observation(&env.state, &alice.token, target, true).await;
    // Synthetic task-owned schema only. Fail after UPDATE, before commit.
    sqlx::raw_sql("CREATE FUNCTION refuse_archive_audit() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'synthetic audit failure'; END $$; CREATE TRIGGER refuse_archive_audit BEFORE INSERT ON audit_log FOR EACH ROW EXECUTE FUNCTION refuse_archive_audit();")
        .execute(&env.state.pool).await.unwrap();
    assert_eq!(
        archive_request(&env.state, &alice.token, target, body)
            .await
            .0,
        StatusCode::INTERNAL_SERVER_ERROR
    );
    let unchanged: bool = sqlx::query_scalar("SELECT archived_at IS NULL AND archive_revision=0 FROM devices WHERE account_id=$1 AND id=$2")
        .bind(alice.id).bind(target).fetch_one(&env.state.pool).await.unwrap();
    assert!(unchanged);
    let count: i64 = sqlx::query_scalar("SELECT count(*) FROM audit_log WHERE account_id=$1")
        .bind(alice.id)
        .fetch_one(&env.state.pool)
        .await
        .unwrap();
    assert_eq!(count, 0);
}
