use std::collections::HashMap;
use std::pin::Pin;
use std::str::FromStr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use futures_util::stream::StreamExt;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use sqlx::sqlite::{SqliteConnectOptions, SqliteConnection, SqliteRow};
use sqlx::{Column, Connection, Either, Executor, Row, TypeInfo, ValueRef};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

#[derive(Deserialize)]
struct Request {
    op: String,
    #[serde(default)]
    conn_id: u64,
    #[serde(default)]
    cursor_id: u64,
    #[serde(default)]
    url: String,
    #[serde(default)]
    sql: String,
    #[serde(default)]
    params: Vec<Value>,
    #[serde(default = "default_batch_size")]
    batch_size: usize,
    #[serde(default)]
    foreign_keys: Option<bool>,
    #[serde(default)]
    busy_timeout: Option<u64>,
    #[serde(default)]
    journal_mode: Option<String>,
    #[serde(default)]
    synchronous: Option<String>,
}

fn default_batch_size() -> usize {
    64
}

#[derive(Serialize)]
struct ColumnMeta {
    name: String,
    decl_type: String,
    nullable: Option<bool>,
}

#[derive(Serialize)]
struct Response {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    conn_id: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    cursor_id: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    rows: Option<Vec<Value>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    eof: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    rows_affected: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    last_insert_rowid: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    columns: Option<Vec<ColumnMeta>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    param_count: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    schema_version: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

impl Response {
    fn ok_empty() -> Self {
        Self {
            ok: true,
            conn_id: None,
            cursor_id: None,
            rows: None,
            eof: None,
            rows_affected: None,
            last_insert_rowid: None,
            columns: None,
            param_count: None,
            schema_version: None,
            error: None,
        }
    }

    fn err(msg: impl Into<String>) -> Self {
        Self {
            ok: false,
            conn_id: None,
            cursor_id: None,
            rows: None,
            eof: None,
            rows_affected: None,
            last_insert_rowid: None,
            columns: None,
            param_count: None,
            schema_version: None,
            error: Some(msg.into()),
        }
    }
}

struct CursorState {
    conn_id: u64,
    sql: String,
    params: Vec<Value>,
    offset: usize,
    eof: bool,
}

struct State {
    next_conn_id: u64,
    next_cursor_id: u64,
    conns: HashMap<u64, SqliteConnection>,
    cursors: HashMap<u64, CursorState>,
}

impl State {
    fn new() -> Self {
        Self {
            next_conn_id: 1,
            next_cursor_id: 1,
            conns: HashMap::new(),
            cursors: HashMap::new(),
        }
    }
}

fn bind_params<'q>(
    mut q: sqlx::query::Query<'q, sqlx::Sqlite, sqlx::sqlite::SqliteArguments<'q>>,
    params: &'q [Value],
) -> Result<sqlx::query::Query<'q, sqlx::Sqlite, sqlx::sqlite::SqliteArguments<'q>>, String> {
    for p in params {
        q = match p {
            Value::Null => q.bind(Option::<String>::None),
            Value::Bool(b) => q.bind(*b),
            Value::Number(n) => {
                if let Some(i) = n.as_i64() {
                    q.bind(i)
                } else if let Some(u) = n.as_u64() {
                    q.bind(u as i64)
                } else if let Some(f) = n.as_f64() {
                    q.bind(f)
                } else {
                    return Err("unsupported numeric parameter".to_string());
                }
            }
            Value::String(s) => q.bind(s.as_str()),
            other => q.bind(other.to_string()),
        };
    }
    Ok(q)
}

fn row_to_json(row: &SqliteRow) -> Value {
    let mut obj = Map::new();
    for (idx, col) in row.columns().iter().enumerate() {
        let name = col.name().to_string();
        let val = match row.try_get_raw(idx) {
            Ok(raw) if raw.is_null() => Value::Null,
            Ok(raw) => {
                let ty = raw.type_info().name().to_uppercase();
                match ty.as_str() {
                    "INTEGER" | "INT" | "BIGINT" | "SMALLINT" | "TINYINT" => {
                        if let Ok(v) = row.try_get::<i64, _>(idx) {
                            Value::from(v)
                        } else if let Ok(v) = row.try_get::<String, _>(idx) {
                            Value::from(v)
                        } else {
                            Value::Null
                        }
                    }
                    "BOOLEAN" | "BOOL" => {
                        if let Ok(v) = row.try_get::<bool, _>(idx) {
                            Value::from(v)
                        } else if let Ok(v) = row.try_get::<i64, _>(idx) {
                            Value::from(v != 0)
                        } else {
                            Value::Null
                        }
                    }
                    "REAL" | "FLOAT" | "DOUBLE" | "NUMERIC" => {
                        if let Ok(v) = row.try_get::<f64, _>(idx) {
                            Value::from(v)
                        } else {
                            Value::Null
                        }
                    }
                    "BLOB" => {
                        if let Ok(bytes) = row.try_get::<Vec<u8>, _>(idx) {
                            Value::from(String::from_utf8_lossy(&bytes).into_owned())
                        } else {
                            Value::Null
                        }
                    }
                    _ => {
                        if let Ok(v) = row.try_get::<String, _>(idx) {
                            Value::from(v)
                        } else if let Ok(v) = row.try_get::<i64, _>(idx) {
                            Value::from(v)
                        } else if let Ok(v) = row.try_get::<f64, _>(idx) {
                            Value::from(v)
                        } else if let Ok(v) = row.try_get::<bool, _>(idx) {
                            Value::from(v)
                        } else {
                            Value::Null
                        }
                    }
                }
            }
            Err(_) => Value::Null,
        };
        obj.insert(name, val);
    }
    Value::Object(obj)
}

struct OpenOpts {
    foreign_keys: bool,
    busy_timeout: u64,
    journal_mode: Option<String>,
    synchronous: Option<String>,
}

async fn open_sqlite(url: &str, open_opts: OpenOpts) -> Result<SqliteConnection, String> {
    let normalized = if url.eq_ignore_ascii_case("sqlite::memory:")
        || url.eq_ignore_ascii_case("sqlite://:memory:")
    {
        "sqlite::memory:".to_string()
    } else if let Some(rest) = url.strip_prefix("sqlite:///") {
        format!("sqlite:///{rest}")
    } else if let Some(rest) = url.strip_prefix("sqlite://") {
        format!("sqlite://{rest}")
    } else if let Some(rest) = url.strip_prefix("sqlite:") {
        format!("sqlite:{rest}")
    } else {
        return Err(format!("unsupported URL scheme for sqlite helper: {url}"));
    };

    let is_memory = normalized == "sqlite::memory:";
    let mut opts = SqliteConnectOptions::from_str(&normalized)
        .map_err(|e| format!("invalid sqlite URL: {e}"))?;
    if !is_memory {
        opts = opts.create_if_missing(true);
    }

    let mut conn = SqliteConnection::connect_with(&opts)
        .await
        .map_err(|e| format!("sqlite connect failed: {e}"))?;

    let fk_sql = if open_opts.foreign_keys {
        "PRAGMA foreign_keys = ON"
    } else {
        "PRAGMA foreign_keys = OFF"
    };
    conn.execute(fk_sql)
        .await
        .map_err(|e| format!("failed to set foreign_keys: {e}"))?;

    let bt_sql = format!("PRAGMA busy_timeout = {}", open_opts.busy_timeout);
    conn.execute(bt_sql.as_str())
        .await
        .map_err(|e| format!("failed to set busy_timeout: {e}"))?;

    if !is_memory {
        let mode = match open_opts.journal_mode.as_deref() {
            Some("wal") | None => "WAL",
            Some("delete") => "DELETE",
            Some("truncate") => "TRUNCATE",
            Some("persist") => "PERSIST",
            Some("memory") => "MEMORY",
            Some("off") => "OFF",
            Some(other) => return Err(format!("invalid journal_mode: {other}")),
        };
        set_journal_mode(&mut conn, mode, open_opts.busy_timeout).await?;
    } else if let Some(ref mode_raw) = open_opts.journal_mode {
        match mode_raw.as_str() {
            "wal" | "memory" | "off" | "delete" | "truncate" | "persist" => {
                // In-memory SQLite does not support WAL; keep default memory mode unless off.
                if mode_raw == "off" {
                    conn.execute("PRAGMA journal_mode = OFF")
                        .await
                        .map_err(|e| format!("failed to set journal_mode: {e}"))?;
                }
            }
            other => return Err(format!("invalid journal_mode: {other}")),
        }
    }

    if let Some(ref sync_raw) = open_opts.synchronous {
        let sync_mode = match sync_raw.as_str() {
            "off" => "OFF",
            "normal" => "NORMAL",
            "full" => "FULL",
            "extra" => "EXTRA",
            other => return Err(format!("invalid synchronous mode: {other}")),
        };
        let sync_sql = format!("PRAGMA synchronous = {sync_mode}");
        conn.execute(sync_sql.as_str())
            .await
            .map_err(|e| format!("failed to set synchronous: {e}"))?;
    }

    Ok(conn)
}

/// `PRAGMA journal_mode` does not wait for busy_timeout when another connection is changing the mode too,
/// and answers with the old mode when it cannot change: try until the time is over, and look at the answer.
async fn set_journal_mode(conn: &mut SqliteConnection, mode: &str, timeout_ms: u64) -> Result<(), String> {
    let sql = format!("PRAGMA journal_mode = {mode}");
    let limit = Instant::now() + Duration::from_millis(timeout_ms);
    loop {
        let failure = match sqlx::query_scalar::<_, String>(&sql).fetch_one(&mut *conn).await {
            Ok(now) if now.eq_ignore_ascii_case(mode) => return Ok(()),
            Ok(now) => return Err(format!("journal_mode is {now}, and could not be changed to {mode}")),
            Err(e) => e.to_string(),
        };
        if !failure.contains("locked") || Instant::now() >= limit {
            return Err(format!("failed to set journal_mode: {failure}"));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// All the statements of a script, or none. SQLite separates them, and not this program: a ';' may be in a
/// string or in a trigger. A COMMIT or ROLLBACK in the script would leave a part of it done: the hook
/// refuses the first, and the savepoint, that is no longer there, shows the second.
async fn exec_script(conn: &mut SqliteConnection, sql: &str) -> Result<sqlx::sqlite::SqliteQueryResult, String> {
    const CONTROL: &str = "a script cannot control the transaction (BEGIN, COMMIT, ROLLBACK)";
    conn.execute("SAVEPOINT kylix_script").await.map_err(|e| e.to_string())?;
    let refused = Arc::new(AtomicBool::new(false));
    let seen = refused.clone();
    conn.lock_handle().await.map_err(|e| e.to_string())?.set_commit_hook(move || {
        seen.store(true, Ordering::Relaxed);
        false
    });
    let done = sqlx::raw_sql(sql).execute(&mut *conn).await;
    conn.lock_handle().await.map_err(|e| e.to_string())?.remove_commit_hook();
    let result = match done {
        _ if refused.load(Ordering::Relaxed) => Err(CONTROL.to_string()),
        Err(e) => Err(e.to_string()),
        Ok(done) => match conn.execute("RELEASE kylix_script").await {
            Ok(_) => return Ok(done),
            Err(_) => Err(CONTROL.to_string()),
        },
    };
    // Without a savepoint there is nothing to undo, and these fail.
    let _ = conn.execute("ROLLBACK TO kylix_script").await;
    let _ = conn.execute("RELEASE kylix_script").await;
    result
}

async fn handle(state: &mut State, req: Request) -> Response {
    match req.op.as_str() {
        "open" => {
            let open_opts = OpenOpts {
                foreign_keys: req.foreign_keys.unwrap_or(true),
                busy_timeout: req.busy_timeout.unwrap_or(5000),
                journal_mode: req.journal_mode,
                synchronous: req.synchronous,
            };
            match open_sqlite(&req.url, open_opts).await {
                Ok(conn) => {
                    let id = state.next_conn_id;
                    state.next_conn_id += 1;
                    state.conns.insert(id, conn);
                    let mut r = Response::ok_empty();
                    r.conn_id = Some(id);
                    r
                }
                Err(e) => Response::err(e),
            }
        }
        "close" => {
            state.cursors.retain(|_, c| c.conn_id != req.conn_id);
            if let Some(conn) = state.conns.remove(&req.conn_id) {
                let _ = conn.close().await;
            }
            Response::ok_empty()
        }
        "query" => {
            let Some(conn) = state.conns.get_mut(&req.conn_id) else {
                return Response::err(format!("unknown conn_id {}", req.conn_id));
            };
            let q = match bind_params(sqlx::query(&req.sql), &req.params) {
                Ok(q) => q,
                Err(e) => return Response::err(e),
            };
            match q.fetch_all(conn).await {
                Ok(rows) => {
                    let json_rows = rows.iter().map(row_to_json).collect();
                    let mut r = Response::ok_empty();
                    r.rows = Some(json_rows);
                    r
                }
                Err(e) => Response::err(format!("query failed: {e}")),
            }
        }
        "exec" => {
            let Some(conn) = state.conns.get_mut(&req.conn_id) else {
                return Response::err(format!("unknown conn_id {}", req.conn_id));
            };
            let q = match bind_params(sqlx::query(&req.sql), &req.params) {
                Ok(q) => q,
                Err(e) => return Response::err(e),
            };
            match q.execute(conn).await {
                Ok(done) => {
                    let mut r = Response::ok_empty();
                    r.rows_affected = Some(done.rows_affected());
                    r.last_insert_rowid = Some(done.last_insert_rowid());
                    r
                }
                Err(e) => Response::err(format!("exec failed: {e}")),
            }
        }
        "exec_script" => {
            let Some(conn) = state.conns.get_mut(&req.conn_id) else {
                return Response::err(format!("unknown conn_id {}", req.conn_id));
            };
            match exec_script(conn, &req.sql).await {
                Ok(done) => {
                    let mut r = Response::ok_empty();
                    r.rows_affected = Some(done.rows_affected());
                    r.last_insert_rowid = Some(done.last_insert_rowid());
                    r
                }
                Err(e) => Response::err(format!("exec_script failed: {e}")),
            }
        }
        "begin_tx" => {
            let Some(conn) = state.conns.get_mut(&req.conn_id) else {
                return Response::err(format!("unknown conn_id {}", req.conn_id));
            };
            match conn.execute("BEGIN IMMEDIATE").await {
                Ok(_) => Response::ok_empty(),
                Err(e) => Response::err(format!("begin_tx failed: {e}")),
            }
        }
        "commit" => {
            let Some(conn) = state.conns.get_mut(&req.conn_id) else {
                return Response::err(format!("unknown conn_id {}", req.conn_id));
            };
            match conn.execute("COMMIT").await {
                Ok(_) => Response::ok_empty(),
                Err(e) => Response::err(format!("commit failed: {e}")),
            }
        }
        "rollback" => {
            let Some(conn) = state.conns.get_mut(&req.conn_id) else {
                return Response::err(format!("unknown conn_id {}", req.conn_id));
            };
            match conn.execute("ROLLBACK").await {
                Ok(_) => Response::ok_empty(),
                Err(e) => Response::err(format!("rollback failed: {e}")),
            }
        }
        "open_cursor" => {
            if !state.conns.contains_key(&req.conn_id) {
                return Response::err(format!("unknown conn_id {}", req.conn_id));
            }
            let cid = state.next_cursor_id;
            state.next_cursor_id += 1;
            state.cursors.insert(
                cid,
                CursorState {
                    conn_id: req.conn_id,
                    sql: req.sql,
                    params: req.params,
                    offset: 0,
                    eof: false,
                },
            );
            let mut r = Response::ok_empty();
            r.cursor_id = Some(cid);
            r
        }
        "fetch_cursor" => {
            let batch_size = req.batch_size.max(1);
            let Some(cur) = state.cursors.get_mut(&req.cursor_id) else {
                return Response::err(format!("unknown cursor_id {}", req.cursor_id));
            };
            if cur.eof {
                let mut r = Response::ok_empty();
                r.rows = Some(Vec::new());
                r.eof = Some(true);
                return r;
            }
            let conn_id = cur.conn_id;
            let sql = cur.sql.clone();
            let params = cur.params.clone();
            let offset = cur.offset;

            let Some(conn) = state.conns.get_mut(&conn_id) else {
                return Response::err(format!("unknown conn_id {}", conn_id));
            };

            let q = match bind_params(sqlx::query(&sql), &params) {
                Ok(q) => q,
                Err(e) => return Response::err(e),
            };
            let mut stream: Pin<Box<dyn futures_util::Stream<Item = Result<SqliteRow, sqlx::Error>> + Send>> =
                q.fetch(conn);

            let mut skipped = 0usize;
            let mut batch = Vec::with_capacity(batch_size);
            let mut reached_eof = true;

            while let Some(item) = stream.next().await {
                match item {
                    Ok(row) => {
                        if skipped < offset {
                            skipped += 1;
                            continue;
                        }
                        if batch.len() < batch_size {
                            batch.push(row_to_json(&row));
                        } else {
                            reached_eof = false;
                            break;
                        }
                    }
                    Err(e) => return Response::err(format!("fetch_cursor failed: {e}")),
                }
            }
            drop(stream);

            if let Some(cur2) = state.cursors.get_mut(&req.cursor_id) {
                cur2.offset += batch.len();
                cur2.eof = reached_eof;
            }
            let mut r = Response::ok_empty();
            r.rows = Some(batch);
            r.eof = Some(reached_eof);
            r
        }
        "prepare" => {
            let Some(conn) = state.conns.get_mut(&req.conn_id) else {
                return Response::err(format!("unknown conn_id {}", req.conn_id));
            };
            let schema_ver = sqlx::query_scalar::<_, i64>("PRAGMA schema_version")
                .fetch_one(&mut *conn)
                .await
                .unwrap_or(0);
            match conn.describe(&req.sql).await {
                Ok(desc) => {
                    let cols: Vec<ColumnMeta> = desc
                        .columns()
                        .iter()
                        .map(|c| ColumnMeta {
                            name: c.name().to_string(),
                            decl_type: c.type_info().name().to_string(),
                            nullable: desc.nullable(c.ordinal()),
                        })
                        .collect();
                    let pcount = match desc.parameters() {
                        Some(Either::Left(ts)) => ts.len(),
                        Some(Either::Right(n)) => n,
                        None => 0,
                    };
                    let mut r = Response::ok_empty();
                    r.columns = Some(cols);
                    r.param_count = Some(pcount);
                    r.schema_version = Some(schema_ver);
                    r
                }
                Err(e) => Response::err(format!("prepare failed: {e}")),
            }
        }
        "schema_version" => {
            let Some(conn) = state.conns.get_mut(&req.conn_id) else {
                return Response::err(format!("unknown conn_id {}", req.conn_id));
            };
            let schema_ver = sqlx::query_scalar::<_, i64>("PRAGMA schema_version")
                .fetch_one(&mut *conn)
                .await
                .unwrap_or(0);
            let mut r = Response::ok_empty();
            r.schema_version = Some(schema_ver);
            r
        }
        "close_cursor" => {
            state.cursors.remove(&req.cursor_id);
            Response::ok_empty()
        }
        other => Response::err(format!("unknown op: {other}")),
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let mut stdin = tokio::io::stdin();
    let mut stdout = tokio::io::stdout();
    let mut state = State::new();

    loop {
        let mut len_buf = [0u8; 4];
        match stdin.read_exact(&mut len_buf).await {
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
            Err(_) => break,
        }
        let len = u32::from_be_bytes(len_buf) as usize;
        if len > 64 * 1024 * 1024 {
            break;
        }
        let mut payload = vec![0u8; len];
        if stdin.read_exact(&mut payload).await.is_err() {
            break;
        }

        let resp = match serde_json::from_slice::<Request>(&payload) {
            Ok(req) => handle(&mut state, req).await,
            Err(e) => Response::err(format!("invalid json request: {e}")),
        };

        let out = serde_json::to_vec(&resp).unwrap_or_else(|_| b"{\"ok\":false,\"error\":\"encode\"}".to_vec());
        let out_len = (out.len() as u32).to_be_bytes();
        if stdout.write_all(&out_len).await.is_err() {
            break;
        }
        if stdout.write_all(&out).await.is_err() {
            break;
        }
        if stdout.flush().await.is_err() {
            break;
        }
    }
}
