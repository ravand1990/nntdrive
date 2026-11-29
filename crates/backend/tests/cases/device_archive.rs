// Included by device_privacy.rs to share its real-router disposable fixture.
async fn archive_request(
    state: &AppState,
    token: &str,
    id: Uuid,
    body: Value,
) -> (StatusCode, Value) {
    let request = Request::builder()
        .method("POST")
        .uri(format!("/api/v1/devices/{id}/set-archive"))
        .header("content-type", "application/json")
        .header("authorization", format!("Bearer {token}"))
        .body(Body::from(serde_json::to_vec(&body).unwrap()))
        .unwrap();
    let response = app(state.clone()).oneshot(request).await.unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (
        status,
        serde_json::from_slice(&bytes).unwrap_or(Value::Null),
    )
}

async fn archive_observation(state: &AppState, token: &str, id: Uuid, archived: bool) -> Value {
    let (status, report) = call(
        state,
        "GET",
        "/api/v1/devices/duplicate-report",
        Some(token),
        Value::Null,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let row = report["devices"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["id"] == json!(id))
        .unwrap();
    json!({"archived": archived, "expected_archive_revision": row["archive_revision"],
        "expected_repair_revision": row["repair_revision"], "expected_last_seen_at": row["last_seen_at"],
        "expected_node_id": row["node_id"]})
}

#[tokio::test]
async fn archive_router_contract_preserves_state_and_guards_observations() {
    let env = env().await;
    let alice = register(&env.state, None).await;
    let foreign = register(&env.state, None).await;
    let key = STANDARD.encode(DeviceKeypair::generate().public().0);
    let (status, login) = identity_login(&env.state, &alice, None, &key).await;
    assert_eq!(status, StatusCode::OK);
    let target = Uuid::parse_str(login["device_id"].as_str().unwrap()).unwrap();
    let target_token = login["token"].as_str().unwrap();
    let node = Uuid::new_v4();
    let master = MasterKey::generate(alice.id, 1);
    let sealed = master
        .seal_name(node, "Private archived root")
        .unwrap()
        .to_bytes();
    assert_eq!(
        call(
            &env.state,
            "POST",
            "/api/v1/roots",
            Some(target_token),
            json!({"kind":"device", "node_id":node, "name_enc": STANDARD.encode(&sealed)})
        )
        .await
        .0,
        StatusCode::CREATED
    );
    let child = Uuid::new_v4();
    assert_eq!(call(&env.state,"POST","/api/v1/files",Some(target_token),json!({"id":child,"parent_id":node,"name_enc":STANDARD.encode(master.seal_name(child,"Private history").unwrap().to_bytes()),"is_dir":false})).await.0,StatusCode::CREATED);
    let mut previous = None;
    let mut history = Vec::new();
    for _ in 0..2 {
        let revision = Uuid::new_v4();
        let manifest = nntdrive_storage::FileManifest::new(child, revision, 0, String::new());
        let ciphertext = master
            .seal_manifest(child, revision, &manifest.to_bytes())
            .unwrap()
            .to_bytes();
        assert_eq!(call(&env.state,"POST",&format!("/api/v1/files/{child}/versions"),Some(target_token),json!({"revision_id":revision,"parent_revision":previous,"base_revision":previous,"size":0,"sealed_manifest":STANDARD.encode(&ciphertext),"chunk_ids":[]})).await.0,StatusCode::CREATED);
        history.push((revision, manifest.to_bytes()));
        previous = Some(revision);
    }
    let before = account_namespace(&env.state, alice.id).await;
    let account_before: Value =
        sqlx::query_scalar("SELECT to_jsonb(a) FROM accounts a WHERE id=$1")
            .bind(alice.id)
            .fetch_one(&env.state.pool)
            .await
            .unwrap();
    let credentials: Value = sqlx::query_scalar(
        "SELECT jsonb_agg(to_jsonb(t) ORDER BY id) FROM api_tokens t WHERE account_id=$1",
    )
    .bind(alice.id)
    .fetch_one(&env.state.pool)
    .await
    .unwrap();
    let devices: Value = sqlx::query_scalar("SELECT jsonb_agg(to_jsonb(d)-'archived_at'-'archive_revision' ORDER BY id) FROM devices d WHERE account_id=$1")
        .bind(alice.id).fetch_one(&env.state.pool).await.unwrap();
    let body = archive_observation(&env.state, &alice.token, target, true).await;
    // Baseline has no route: this must fail with 404 before the server slice.
    let (status, result) = archive_request(&env.state, &alice.token, target, body.clone()).await;
    assert_eq!(status, StatusCode::OK, "{result}");
    assert_eq!(result.as_object().unwrap().len(), 3);
    assert_eq!(result["archive_revision"], 1);
    assert!(!result["archived_at"].is_null());
    assert_eq!(
        archive_request(&env.state, &alice.token, target, body)
            .await
            .0,
        StatusCode::CONFLICT
    );
    let fresh = archive_observation(&env.state, &alice.token, target, true).await;
    assert_eq!(
        archive_request(&env.state, &alice.token, target, fresh)
            .await
            .0,
        StatusCode::CONFLICT
    );
    let unarchive = archive_observation(&env.state, &alice.token, target, false).await;
    for (field, value) in [
        ("expected_archive_revision", json!(0)),
        ("expected_repair_revision", json!(1)),
        ("expected_last_seen_at", Value::Null),
        ("expected_node_id", Value::Null),
    ] {
        let mut stale = unarchive.clone();
        stale[field] = value;
        assert_eq!(
            archive_request(&env.state, &alice.token, target, stale)
                .await
                .0,
            StatusCode::CONFLICT,
            "{field}"
        );
    }
    sqlx::query("UPDATE accounts SET is_admin=true WHERE id=$1")
        .bind(foreign.id)
        .execute(&env.state.pool)
        .await
        .unwrap();
    assert_eq!(
        archive_request(&env.state, &foreign.token, target, unarchive.clone())
            .await
            .0,
        StatusCode::NOT_FOUND
    );
    for id in [foreign.device, Uuid::new_v4()] {
        assert_eq!(
            archive_request(&env.state, &alice.token, id, unarchive.clone())
                .await
                .0,
            StatusCode::NOT_FOUND
        );
    }
    let current = archive_observation(&env.state, &alice.token, alice.device, true).await;
    assert_eq!(
        archive_request(&env.state, &alice.token, alice.device, current)
            .await
            .0,
        StatusCode::CONFLICT
    );
    for field in ["expected_node_id", "expected_last_seen_at"] {
        let mut missing = unarchive.clone();
        missing.as_object_mut().unwrap().remove(field);
        assert!(archive_request(&env.state, &alice.token, target, missing)
            .await
            .0
            .is_client_error());
    }
    let mut unknown = unarchive.clone();
    unknown["private_label"] = json!("must reject");
    assert!(archive_request(&env.state, &alice.token, target, unknown)
        .await
        .0
        .is_client_error());
    let mut negative = unarchive.clone();
    negative["expected_archive_revision"] = json!(-1);
    assert!(archive_request(&env.state, &alice.token, target, negative)
        .await
        .0
        .is_client_error());
    let mut oversized = unarchive.clone();
    oversized["padding"] = json!("x".repeat(5000));
    assert_eq!(
        archive_request(&env.state, &alice.token, target, oversized)
            .await
            .0,
        StatusCode::PAYLOAD_TOO_LARGE
    );
    let (status, result) = archive_request(&env.state, &alice.token, target, unarchive).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(result["archive_revision"], 2);
    assert!(result["archived_at"].is_null());
    assert_eq!(before, account_namespace(&env.state, alice.id).await);
    let account_after: Value = sqlx::query_scalar("SELECT to_jsonb(a) FROM accounts a WHERE id=$1")
        .bind(alice.id)
        .fetch_one(&env.state.pool)
        .await
        .unwrap();
    assert_eq!(
        account_before, account_after,
        "account security and wrapped key material unchanged"
    );
    let after: Value = sqlx::query_scalar(
        "SELECT jsonb_agg(to_jsonb(t) ORDER BY id) FROM api_tokens t WHERE account_id=$1",
    )
    .bind(alice.id)
    .fetch_one(&env.state.pool)
    .await
    .unwrap();
    assert_eq!(credentials, after);
    let after: Value = sqlx::query_scalar("SELECT jsonb_agg(to_jsonb(d)-'archived_at'-'archive_revision' ORDER BY id) FROM devices d WHERE account_id=$1")
        .bind(alice.id).fetch_one(&env.state.pool).await.unwrap();
    assert_eq!(devices, after);
    for (revision, plaintext) in history {
        let request = Request::builder()
            .uri(format!(
                "/api/v1/files/{child}/manifest?revision={revision}"
            ))
            .header("authorization", format!("Bearer {target_token}"))
            .body(Body::empty())
            .unwrap();
        let response = app(env.state.clone()).oneshot(request).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let stored = response.into_body().collect().await.unwrap().to_bytes();
        assert_eq!(
            master
                .open_manifest(child, revision, &Envelope::from_bytes(&stored).unwrap())
                .unwrap(),
            plaintext
        );
    }
    assert_eq!(
        master
            .open_name(node, &Envelope::from_bytes(&sealed).unwrap())
            .unwrap(),
        "Private archived root"
    );
    assert_eq!(
        call(
            &env.state,
            "GET",
            "/api/v1/me",
            Some(target_token),
            Value::Null
        )
        .await
        .0,
        StatusCode::OK
    );
    let audit: Vec<Value> = sqlx::query_scalar("SELECT detail FROM audit_log WHERE account_id=$1 AND action='device_set_archive' ORDER BY id")
        .bind(alice.id).fetch_all(&env.state.pool).await.unwrap();
    assert_eq!(audit.len(), 2);
    for entry in audit {
        assert_eq!(entry.as_object().unwrap().len(), 3);
        assert_eq!(entry["device_id"], json!(target));
    }
}
