use super::*;

pub(super) async fn enqueue(
    tx: &mut sqlx::Transaction<'_, sqlx::Sqlite>,
    repo: i64,
    event: &str,
    payload: &Value,
) -> Result<(), sqlx::Error> {
    if payload["action"] != "opened" {
        return Ok(());
    }
    let kind = match event {
        "issues" => "issue",
        "pull_request" => "pull_request",
        _ => return Ok(()),
    };
    // A fix PR is already being monitored by the issue worker.
    if kind == "pull_request"
        && payload
            .pointer("/pull_request/head/ref")
            .and_then(Value::as_str)
            .is_some_and(|branch| branch.starts_with("codex/stargate-"))
        && payload
            .pointer("/pull_request/head/repo/id")
            .and_then(Value::as_i64)
            == Some(repo)
    {
        return Ok(());
    }
    let Some(number) = payload[kind]["number"].as_i64().filter(|n| *n > 0) else {
        return Ok(());
    };
    sqlx::query(
        "INSERT OR IGNORE INTO agent_jobs(user_id,repo_id,number,kind)
        SELECT user_id,repo_id,?,? FROM agent_enabled WHERE repo_id=?",
    )
    .bind(number)
    .bind(kind)
    .bind(repo)
    .execute(&mut **tx)
    .await?;
    Ok(())
}

#[derive(Deserialize)]
pub(super) struct Input {
    machine: String,
    available: Vec<String>,
    priority: Option<Vec<String>>,
    repository: Option<String>,
    enabled: Option<bool>,
    confirm: Option<i64>,
    finished: Option<i64>,
    result: Option<String>,
}

pub(super) async fn exchange(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(input): Json<Input>,
) -> WebResult<Json<Value>> {
    let device = authenticated(&state, &headers).await?;
    let user = sqlx::query_scalar::<_,i64>("SELECT user_id FROM devices WHERE id=? AND user_id IS NOT NULL AND inbox_credentials IS NOT NULL")
        .bind(device).fetch_optional(&state.db).await?.ok_or_else(WebError::unauthorized)?;
    let valid = |s: &String| !s.is_empty() && s.len() <= 256 && !s.chars().any(char::is_control);
    if !valid(&input.machine)
        || input.available.len() > 1000
        || input
            .priority
            .as_ref()
            .is_some_and(|p| p.len() > 128 || !p.iter().all(valid))
    {
        return Err(WebError::bad_request("Invalid agent host"));
    }
    let mut tx = state.db.begin().await?;
    // Take the write lock before selecting work, so concurrent claims serialize.
    sqlx::query("INSERT OR REPLACE INTO agent_hosts VALUES(?,?,?,unixepoch())")
        .bind(device)
        .bind(&input.machine)
        .bind(sqlx::types::Json(&input.available))
        .execute(&mut *tx)
        .await?;
    if let Some(names) = input.priority {
        sqlx::query("INSERT OR REPLACE INTO agent_priority VALUES(?,?)")
            .bind(user)
            .bind(sqlx::types::Json(names))
            .execute(&mut *tx)
            .await?;
    }
    if let Some(repo) = input.repository {
        let id = sqlx::query_scalar::<_, i64>(
            "SELECT repository_id FROM tracked WHERE device=? AND repository=?",
        )
        .bind(device)
        .bind(repo)
        .fetch_optional(&mut *tx)
        .await?
        .ok_or_else(|| WebError::bad_request("Repository is not registered"))?;
        if let Some(enabled) = input.enabled {
            if enabled {
                sqlx::query("INSERT OR IGNORE INTO agent_enabled VALUES(?,?)")
                    .bind(user)
                    .bind(id)
                    .execute(&mut *tx)
                    .await?;
            } else {
                sqlx::query("DELETE FROM agent_enabled WHERE user_id=? AND repo_id=?")
                    .bind(user)
                    .bind(id)
                    .execute(&mut *tx)
                    .await?;
                sqlx::query("UPDATE agent_jobs SET result='Cancelled' WHERE user_id=? AND repo_id=? AND result IS NULL")
                    .bind(user).bind(id).execute(&mut *tx).await?;
            }
        }
        if let Some(number) = input.confirm {
            let changed = sqlx::query(
                "UPDATE agent_jobs SET started=unixepoch()
                WHERE owner=? AND repo_id=? AND number=? AND result IS NULL AND user_id=?",
            )
            .bind(device)
            .bind(id)
            .bind(number)
            .bind(user)
            .execute(&mut *tx)
            .await?;
            if changed.rows_affected() != 1 {
                return Err(WebError::bad_request("Agent job cancelled or reassigned"));
            }
        }
        if let (Some(n), Some(result)) = (input.finished, input.result) {
            sqlx::query("UPDATE agent_jobs SET result=? WHERE owner=? AND repo_id=? AND number=? AND result IS NULL")
                .bind(result.chars().take(500).collect::<String>()).bind(device).bind(id).bind(n).execute(&mut *tx).await?;
        }
    }
    let order = sqlx::query_scalar::<_, String>("SELECT names FROM agent_priority WHERE user_id=?")
        .bind(user)
        .fetch_optional(&mut *tx)
        .await?
        .unwrap_or("[]".into());
    let mut names: Vec<String> = serde_json::from_str(&order).map_err(WebError::internal)?;
    let hosts = sqlx::query_scalar::<_,String>("SELECT DISTINCT name FROM agent_hosts JOIN devices ON devices.id=device WHERE user_id=? ORDER BY name")
        .bind(user).fetch_all(&mut *tx).await?;
    names.retain(|n| hosts.contains(n));
    for host in hosts {
        if !names.contains(&host) {
            names.push(host);
        }
    }
    let enabled = sqlx::query_scalar::<_,String>("SELECT repository FROM tracked JOIN agent_enabled ON repository_id=repo_id WHERE device=? AND user_id=?")
        .bind(device).bind(user).fetch_all(&mut *tx).await?;
    // A lost response or a sleeping worker can lose its reservation. Publishing requires
    // a fresh confirmation by the same owner. Never replay a confirmed job.
    sqlx::query("UPDATE agent_jobs SET owner=NULL,machine=NULL WHERE user_id=? AND started IS NULL AND reserved<unixepoch()-60")
        .bind(user).execute(&mut *tx).await?;
    sqlx::query("UPDATE agent_jobs SET result='Interrupted — check GitHub' WHERE user_id=? AND started<unixepoch()-3600 AND result IS NULL")
        .bind(user).execute(&mut *tx).await?;
    let mut claim = None;
    if !input.available.is_empty() {
        claim = claim_next(&mut tx, user, device, &input.machine, &names).await?;
    }
    let jobs = sqlx::query("SELECT repository,number,kind,machine,created,result,started FROM agent_jobs JOIN tracked ON repo_id=repository_id
        WHERE device=? AND user_id=? ORDER BY created DESC LIMIT 100").bind(device).bind(user).fetch_all(&mut *tx).await?
        .into_iter().map(|r|json!({"repository":r.get::<String,_>(0),"number":r.get::<i64,_>(1),"kind":r.get::<String,_>(2),
          "machine":r.get::<Option<String>,_>(3),"created":r.get::<i64,_>(4),"result":r.get::<Option<String>,_>(5),"started":r.get::<Option<i64>,_>(6)})).collect::<Vec<_>>();
    tx.commit().await?;
    Ok(Json(
        json!({"user":user,"priority":names,"enabled":enabled,"jobs":jobs,"claim":claim}),
    ))
}

async fn claim_next(
    tx: &mut sqlx::Transaction<'_, sqlx::Sqlite>,
    user: i64,
    device: Uuid,
    machine: &str,
    names: &[String],
) -> Result<Option<Value>, sqlx::Error> {
    // Give higher-ranked hosts first refusal. After a missed wake any ready host may take over.
    let row = sqlx::query("SELECT j.repo_id,j.number,j.kind,t.repository FROM agent_jobs j
        JOIN tracked t ON t.repository_id=j.repo_id AND t.device=?1
        JOIN agent_enabled e ON e.repo_id=j.repo_id AND e.user_id=j.user_id
        WHERE j.user_id=?2 AND j.owner IS NULL AND j.result IS NULL
        AND t.repository IN (SELECT value FROM json_each((SELECT available FROM agent_hosts WHERE device=?1)))
        AND (j.created<=unixepoch()-20 OR ?3=(
            SELECT h.name FROM agent_hosts h JOIN devices d ON d.id=h.device JOIN json_each(?4) p ON p.value=h.name
            WHERE d.user_id=?2 AND h.seen>=unixepoch()-40 AND t.repository IN (SELECT value FROM json_each(h.available))
            ORDER BY p.key LIMIT 1))
        ORDER BY j.created LIMIT 1")
        .bind(device).bind(user).bind(machine).bind(sqlx::types::Json(names)).fetch_optional(&mut **tx).await?;
    let Some(row) = row else { return Ok(None) };
    let id: i64 = row.get(0);
    let number: i64 = row.get(1);
    sqlx::query("UPDATE agent_jobs SET owner=?,machine=?,reserved=unixepoch() WHERE user_id=? AND repo_id=? AND number=?")
        .bind(device).bind(machine).bind(user).bind(id).bind(number).execute(&mut **tx).await?;
    Ok(Some(
        json!({"repository":row.get::<String,_>(3),"number":number,"kind":row.get::<String,_>(2),"repoID":id}),
    ))
}

#[tokio::test]
async fn one_claim_per_opening_with_priority_and_failover() -> Result<()> {
    let db = SqlitePool::connect("sqlite::memory:").await?;
    let mut tx = db.begin().await?;
    for sql in [
        include_str!("../schema.sql"),
        include_str!("../migration-3.sql"),
    ] {
        sqlx::raw_sql(sql).execute(&mut *tx).await?;
    }
    let first = Uuid::new_v4();
    let second = Uuid::new_v4();
    let names = ["A".to_string(), "B".to_string()];
    for (id, name) in [(first, "A"), (second, "B")] {
        sqlx::query("INSERT INTO devices(id,user_id) VALUES(?,1)")
            .bind(id)
            .execute(&mut *tx)
            .await?;
        sqlx::query("INSERT INTO tracked(device,repository,repository_id,installation_id) VALUES(?,'a/b',2,3)").bind(id).execute(&mut *tx).await?;
        sqlx::query(r#"INSERT INTO agent_hosts VALUES(?,?,'["a/b"]',unixepoch())"#)
            .bind(id)
            .bind(name)
            .execute(&mut *tx)
            .await?;
    }
    let issue = json!({"action":"opened","issue":{"number":4}});
    enqueue(&mut tx, 2, "issues", &issue).await?;
    sqlx::query("INSERT INTO agent_enabled VALUES(1,2)")
        .execute(&mut *tx)
        .await?;
    assert!(claim_next(&mut tx, 1, first, "A", &names).await?.is_none());
    enqueue(&mut tx, 2, "issues", &issue).await?;
    assert!(claim_next(&mut tx, 1, second, "B", &names).await?.is_none());
    assert_eq!(
        claim_next(&mut tx, 1, first, "A", &names).await?.unwrap()["number"],
        4
    );
    enqueue(&mut tx, 2, "issues", &issue).await?;
    enqueue(
        &mut tx,
        2,
        "pull_request",
        &json!({"action":"opened","pull_request":{"number":5}}),
    )
    .await?;
    sqlx::query("UPDATE agent_jobs SET created=0")
        .execute(&mut *tx)
        .await?;
    assert_eq!(
        claim_next(&mut tx, 1, second, "B", &names).await?.unwrap()["number"],
        5
    );
    assert!(claim_next(&mut tx, 1, first, "A", &names).await?.is_none());
    Ok(())
}
