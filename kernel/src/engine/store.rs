//! SQLite WAL store for tasks, executions and events.
//!
//! The engine is the only state-machine writer. `loop-mcp` performs two short
//! cross-process writes (enqueue and cancel-request) in an IMMEDIATE
//! transaction; WAL plus a five-second busy timeout serialize those.

use crate::engine::{
    EVENT_PAYLOAD_LIMIT, MAX_PROMPT_BYTES, Result, SCHEMA_VERSION,
    model::{self, EVENT_COLUMNS, EXEC_COLUMNS, EventRow, ExecutionRow, TASK_COLUMNS, TaskRow},
    tmux,
};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::Mutex,
    time::Duration,
};

const MIGRATION: &str = r#"
CREATE TABLE IF NOT EXISTS meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS tasks (
  task_ref        TEXT PRIMARY KEY,
  workspace       TEXT NOT NULL,
  project         TEXT NOT NULL,
  title           TEXT NOT NULL,
  host            TEXT NOT NULL DEFAULT 'p620',
  provider        TEXT NOT NULL CHECK (provider IN ('claude','agy','pi')),
  model           TEXT,
  prompt          TEXT NOT NULL,
  effective_prompt TEXT NOT NULL,
  state           TEXT NOT NULL CHECK (state IN
                    ('QUEUED','RUNNING','COMPLETED','FAILED','CANCELLED')),
  stage           TEXT NOT NULL,
  queue_reason    TEXT,
  priority        INTEGER NOT NULL DEFAULT 0,
  retry_required  INTEGER NOT NULL DEFAULT 0,
  created_at      TEXT NOT NULL,
  updated_at      TEXT NOT NULL,
  started_at      TEXT,
  last_progress_at TEXT,
  completed_at    TEXT,
  cancel_requested_at TEXT,
  steer_requested_at TEXT,
  error_code      TEXT,
  error_message   TEXT,
  result_status   TEXT,
  result_text     TEXT,
  parent_task_id  TEXT REFERENCES tasks(task_ref),
  tmux_session    TEXT,
  tmux_tag        TEXT,
  execution_mode  TEXT NOT NULL DEFAULT 'stdio',
  continue_session INTEGER NOT NULL DEFAULT 0,
  parent_session_id TEXT,
  capsule_id      TEXT,
  capsule_name    TEXT,
  callback_chat   TEXT,
  isolation_mode  TEXT NOT NULL DEFAULT 'auto',
  source_workspace TEXT,
  worktree_path   TEXT,
  worktree_branch TEXT
) STRICT;

CREATE TABLE IF NOT EXISTS executions (
  execution_ref  TEXT PRIMARY KEY,
  task_ref       TEXT NOT NULL REFERENCES tasks(task_ref) ON DELETE CASCADE,
  attempt        INTEGER NOT NULL,
  provider       TEXT NOT NULL,
  provider_handle TEXT,
  connection_generation INTEGER NOT NULL DEFAULT 1,
  state          TEXT NOT NULL CHECK (state IN
                   ('STARTING','RUNNING','COMPLETED','FAILED','CANCELLED')),
  pid            INTEGER,
  started_at     TEXT,
  completed_at   TEXT,
  exit_code      INTEGER,
  cancel_requested INTEGER NOT NULL DEFAULT 0,
  error_code     TEXT,
  execution_mode TEXT NOT NULL DEFAULT 'stdio',
  tmux_session   TEXT,
  tmux_pane      TEXT,
  UNIQUE (task_ref, attempt)
) STRICT;

CREATE TABLE IF NOT EXISTS events (
  seq            INTEGER PRIMARY KEY AUTOINCREMENT,
  task_ref       TEXT NOT NULL REFERENCES tasks(task_ref) ON DELETE CASCADE,
  execution_ref  TEXT,
  kind           TEXT NOT NULL,
  correlation    TEXT NOT NULL DEFAULT 'unknown',
  occurred_at    TEXT,
  recorded_at    TEXT NOT NULL,
  payload        TEXT NOT NULL,
  payload_bytes  INTEGER NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS tasks_state_created  ON tasks(state, created_at DESC);
CREATE INDEX IF NOT EXISTS tasks_workspace      ON tasks(workspace, state);
CREATE INDEX IF NOT EXISTS tasks_created        ON tasks(created_at DESC);
CREATE INDEX IF NOT EXISTS executions_task      ON executions(task_ref, attempt);
CREATE INDEX IF NOT EXISTS events_task_seq      ON events(task_ref, seq);
CREATE INDEX IF NOT EXISTS events_execution_seq ON events(execution_ref, seq);

CREATE TABLE IF NOT EXISTS archived_tasks (
  task_ref      TEXT PRIMARY KEY,
  execution_ref TEXT,
  title         TEXT NOT NULL,
  archived_at   TEXT NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS archived_tasks_archived_at
  ON archived_tasks(archived_at DESC);

CREATE TABLE IF NOT EXISTS task_jobs (
  job_ref      TEXT PRIMARY KEY,
  task_ref     TEXT NOT NULL REFERENCES tasks(task_ref),
  execution_ref TEXT,
  name         TEXT NOT NULL,
  command      TEXT NOT NULL,
  cwd          TEXT NOT NULL,
  pid          INTEGER,
  pgid         INTEGER,
  state        TEXT NOT NULL CHECK (state IN
                 ('STARTING','RUNNING','COMPLETED','FAILED','CANCELLED')),
  exit_code    INTEGER,
  log_path     TEXT,
  params_json  TEXT,
  progress_file TEXT,
  metrics_file TEXT,
  progress_json TEXT,
  metrics_json TEXT,
  expected_artifacts_json TEXT,
  on_complete_prompt TEXT,
  cpu_pct      REAL,
  rss_bytes    INTEGER,
  io_read_bps  REAL,
  io_write_bps REAL,
  disk_io_bps  REAL,
  started_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  completed_at TEXT
) STRICT;

CREATE INDEX IF NOT EXISTS task_jobs_task_state
  ON task_jobs(task_ref, state);
"#;

/// Read-only observation tables for externally discovered CLI sessions.
///
/// `external_*` rows are a separate namespace: nothing here is referenced by
/// the scheduler, workspace exclusion, the 4-slot admission count or
/// `recover_interrupted`. The observer is the only writer.
const EXTERNAL_MIGRATION: &str = r#"
CREATE TABLE IF NOT EXISTS external_sessions (
  task_ref           TEXT PRIMARY KEY,
  execution_ref      TEXT NOT NULL UNIQUE,
  provider           TEXT NOT NULL,
  session_identity   TEXT NOT NULL,
  project            TEXT NOT NULL,
  workspace          TEXT NOT NULL,
  title              TEXT NOT NULL,
  tmux_session       TEXT,
  tty                TEXT,
  pid                INTEGER,
  pid_start_ticks    INTEGER,
  boot_id            TEXT,
  transcript_path    TEXT,
  transcript_offset  INTEGER NOT NULL DEFAULT 0,
  state              TEXT NOT NULL,
  stage              TEXT NOT NULL,
  started_at         TEXT NOT NULL,
  last_progress_at   TEXT,
  completed_at       TEXT,
  result_status      TEXT,
  result_text        TEXT,
  result_written     INTEGER NOT NULL DEFAULT 0,
  error_code         TEXT,
  created_at         TEXT NOT NULL,
  updated_at         TEXT NOT NULL,
  UNIQUE (provider, session_identity)
) STRICT;

CREATE TABLE IF NOT EXISTS external_executions (
  execution_ref        TEXT PRIMARY KEY,
  task_ref             TEXT NOT NULL,
  attempt              INTEGER NOT NULL DEFAULT 1,
  provider             TEXT NOT NULL,
  provider_handle      TEXT,
  connection_generation INTEGER NOT NULL DEFAULT 1,
  state                TEXT NOT NULL,
  pid                  INTEGER,
  started_at           TEXT,
  completed_at         TEXT,
  exit_code            INTEGER,
  cancel_requested     INTEGER NOT NULL DEFAULT 0,
  error_code           TEXT,
  execution_mode       TEXT NOT NULL DEFAULT 'external',
  tmux_session         TEXT,
  tmux_pane            TEXT,
  UNIQUE (task_ref, attempt)
) STRICT;

CREATE TABLE IF NOT EXISTS external_events (
  seq            INTEGER PRIMARY KEY AUTOINCREMENT,
  task_ref       TEXT NOT NULL,
  execution_ref  TEXT,
  kind           TEXT NOT NULL,
  correlation    TEXT NOT NULL DEFAULT 'unknown',
  occurred_at    TEXT,
  recorded_at    TEXT NOT NULL,
  payload        TEXT NOT NULL,
  payload_bytes  INTEGER NOT NULL,
  event_key      TEXT UNIQUE
) STRICT;

CREATE INDEX IF NOT EXISTS external_sessions_state
  ON external_sessions(state, last_progress_at DESC);
CREATE INDEX IF NOT EXISTS external_events_task_seq
  ON external_events(task_ref, seq);
CREATE INDEX IF NOT EXISTS external_events_execution_seq
  ON external_events(execution_ref, seq);
CREATE INDEX IF NOT EXISTS external_events_recorded
  ON external_events(recorded_at);
"#;

/// Passive experiment ledger linked 1:1 with `task_jobs`.
///
/// Every managed job passively syncs into `experiments` on start/completion
/// without requiring any mandatory flags or blocking exploratory runs.
const EXPERIMENT_MIGRATION: &str = r#"
CREATE TABLE IF NOT EXISTS experiments (
  exp_ref          TEXT PRIMARY KEY,
  job_ref          TEXT NOT NULL UNIQUE,
  task_ref         TEXT NOT NULL,
  workspace        TEXT NOT NULL,
  project          TEXT NOT NULL,
  name             TEXT NOT NULL,
  strategy_tag     TEXT,
  hypothesis       TEXT,
  command          TEXT NOT NULL,
  cwd              TEXT NOT NULL,
  git_sha          TEXT,
  git_branch       TEXT,
  git_dirty        INTEGER,
  state            TEXT NOT NULL,
  exit_code        INTEGER,
  duration_seconds INTEGER,
  params_json      TEXT,
  metrics_json     TEXT,
  artifacts_json   TEXT,
  verdict          TEXT NOT NULL DEFAULT 'EXPLORE' CHECK (verdict IN ('EXPLORE','PASS','MARGINAL','NO_GO')),
  verdict_note     TEXT,
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL,
  completed_at     TEXT
) STRICT;

CREATE INDEX IF NOT EXISTS experiments_workspace_created
  ON experiments(workspace, created_at DESC);
CREATE INDEX IF NOT EXISTS experiments_project_created
  ON experiments(project, created_at DESC);
CREATE INDEX IF NOT EXISTS experiments_tag_created
  ON experiments(strategy_tag, created_at DESC);
CREATE INDEX IF NOT EXISTS experiments_verdict_created
  ON experiments(verdict, created_at DESC);
"#;

/// Opt-in multi-round autonomous research campaigns, staged funnels,
/// isolated worktrees and independent Critic audit tracking.
const CAMPAIGN_MIGRATION: &str = r#"
CREATE TABLE IF NOT EXISTS campaigns (
  campaign_ref          TEXT PRIMARY KEY,
  workspace             TEXT NOT NULL,
  project               TEXT NOT NULL,
  title                 TEXT NOT NULL,
  goal                  TEXT NOT NULL,
  strategy_tag          TEXT,
  provider              TEXT NOT NULL CHECK (provider IN ('claude','agy','pi')),
  model                 TEXT,
  critic_provider       TEXT CHECK (critic_provider IS NULL OR critic_provider IN ('claude','agy','pi')),
  critic_model          TEXT,
  execution_mode        TEXT NOT NULL DEFAULT 'tmux',
  state                 TEXT NOT NULL CHECK (state IN
                          ('RUNNING','WAITING_CRITIC','WAITING_APPROVAL',
                           'PROMOTED','STOPPED_NOGO','CANCELLED','FAILED')),
  current_round         INTEGER NOT NULL DEFAULT 1,
  current_stage         INTEGER NOT NULL DEFAULT 1,
  max_rounds            INTEGER NOT NULL DEFAULT 6,
  max_wall_time_s       INTEGER NOT NULL DEFAULT 14400,
  max_no_improve_streak INTEGER NOT NULL DEFAULT 3,
  no_improve_streak     INTEGER NOT NULL DEFAULT 0,
  funnel_stages_json    TEXT,
  primary_metric        TEXT,
  best_metric           REAL,
  best_exp_ref          TEXT,
  active_task_ref       TEXT,
  critic_task_ref       TEXT,
  last_decision_json    TEXT,
  stop_reason           TEXT,
  created_at            TEXT NOT NULL,
  updated_at            TEXT NOT NULL,
  completed_at          TEXT
) STRICT;

CREATE TABLE IF NOT EXISTS campaign_rounds (
  id              INTEGER PRIMARY KEY AUTOINCREMENT,
  campaign_ref    TEXT NOT NULL REFERENCES campaigns(campaign_ref) ON DELETE CASCADE,
  round_num       INTEGER NOT NULL,
  stage           INTEGER NOT NULL,
  role            TEXT NOT NULL CHECK (role IN ('RESEARCHER','CRITIC')),
  task_ref        TEXT NOT NULL UNIQUE,
  worktree_path   TEXT,
  git_branch      TEXT,
  decision_action TEXT,
  decision_json   TEXT,
  metric_value    REAL,
  created_at      TEXT NOT NULL,
  completed_at    TEXT
) STRICT;

CREATE INDEX IF NOT EXISTS campaigns_state_updated
  ON campaigns(state, updated_at DESC);
CREATE INDEX IF NOT EXISTS campaigns_workspace_created
  ON campaigns(workspace, created_at DESC);
CREATE INDEX IF NOT EXISTS campaign_rounds_campaign
  ON campaign_rounds(campaign_ref, round_num ASC, id ASC);
"#;

/// Hub-replicated task snapshots pushed from peer nodes (e.g. Air/iMac -> P620).
/// Kept strictly separate from `tasks` so local scheduling/recovery authority
/// never mutates or reaps remote executions.
const FEDERATED_TASKS_MIGRATION: &str = r#"
CREATE TABLE IF NOT EXISTS federated_tasks (
  task_ref     TEXT PRIMARY KEY,
  origin_host  TEXT NOT NULL,
  state        TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  synced_at    TEXT NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS federated_tasks_state_updated
  ON federated_tasks(state, updated_at DESC);
"#;

/// Node-local workspace discovery & behavioral memory for zero-friction prompt routing.
const WORKSPACE_MEMORY_MIGRATION: &str = r#"
CREATE TABLE IF NOT EXISTS workspace_memory (
  workspace      TEXT PRIMARY KEY,
  name           TEXT NOT NULL,
  git_remote     TEXT,
  summary        TEXT,
  keywords       TEXT NOT NULL DEFAULT '',
  use_count      INTEGER NOT NULL DEFAULT 0,
  last_used_at   TEXT,
  discovered_at  TEXT NOT NULL,
  updated_at     TEXT NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS workspace_memory_rank
  ON workspace_memory(use_count DESC, last_used_at DESC, updated_at DESC);
"#;

/// External event retention: keep seven days and at most this many rows per
/// session. Both bounds are applied transactionally after every append.
pub const EXTERNAL_EVENT_RETENTION_DAYS: i64 = 7;
pub const EXTERNAL_EVENT_PER_SESSION: usize = 2_000;
/// Managed event retention on terminal tasks: prune intermediate stream events
/// older than 14 days and cap each terminal task at 2,000 rows while preserving
/// task/execution/engine lifecycle, session-resume and terminal result records.
pub const MANAGED_EVENT_RETENTION_DAYS: i64 = 14;
pub const MANAGED_EVENT_PER_TASK: usize = 2_000;
/// External sessions merged into the first `list_tasks` page.
pub const EXTERNAL_LIST_LIMIT: usize = 50;

pub const WEB_PREVIEW_EVENT_KIND: &str = "ui.web_preview";

const PROTECTED_MANAGED_EVENT_SQL: &str = "(kind LIKE 'task.%' OR kind LIKE 'execution.%' \
    OR kind LIKE 'engine.%' OR kind IN ('provider.result','provider.tmux.launch',\
    'provider.tmux.resume','provider.tmux.started','provider.tmux.pane_dead',\
    'provider.tmux.input_injected','provider.tmux.prompt_submit_retry',\
    'provider.tmux.start_retry','provider.engine.waiting_input',\
    'provider.engine.input_received','provider.hook.session_start','provider.hook.stop',\
    'memory.expanded','memory.settled','ui.web_preview'))";

/// Columns added after `engine-1`. `Store::open` replays these with
/// `ALTER TABLE ... ADD COLUMN` inside an IMMEDIATE transaction so an existing
/// database upgrades in place without a destructive migration.
const ADDED_COLUMNS: [(&str, &str, &str); 22] = [
    ("tasks", "tmux_session", "TEXT"),
    ("tasks", "tmux_tag", "TEXT"),
    ("tasks", "execution_mode", "TEXT NOT NULL DEFAULT 'stdio'"),
    ("tasks", "continue_session", "INTEGER NOT NULL DEFAULT 0"),
    ("tasks", "parent_session_id", "TEXT"),
    (
        "executions",
        "execution_mode",
        "TEXT NOT NULL DEFAULT 'stdio'",
    ),
    ("executions", "tmux_session", "TEXT"),
    ("executions", "tmux_pane", "TEXT"),
    ("tasks", "pending_question", "TEXT"),
    // Set once a WAITING_JOBS task is re-queued from the job summary. The
    // runner must then keep the appended summary instead of recomputing the
    // upstream parent context.
    ("tasks", "jobs_resume", "INTEGER NOT NULL DEFAULT 0"),
    // Structured operator answer written by `loop_send_input` when replying to
    // a cross-CLI `loop_ask_user` / `loop-ask` question card.
    ("tasks", "pending_answer", "TEXT"),
    ("tasks", "capsule_id", "TEXT"),
    ("tasks", "capsule_name", "TEXT"),
    ("tasks", "callback_chat", "TEXT"),
    ("tasks", "isolation_mode", "TEXT NOT NULL DEFAULT 'auto'"),
    ("tasks", "source_workspace", "TEXT"),
    ("tasks", "worktree_path", "TEXT"),
    ("tasks", "worktree_branch", "TEXT"),
    ("tasks", "steer_requested_at", "TEXT"),
    ("task_jobs", "io_read_bps", "REAL"),
    ("task_jobs", "io_write_bps", "REAL"),
    ("task_jobs", "disk_io_bps", "REAL"),
];

/// A follow-up task may share the parent's live tmux session, so the session
/// name is unique only among *non-terminal* tasks. Terminal tasks (the parent
/// and every finished follow-up) may retain the same name as history.
const TMUX_INDEX: &str = "CREATE UNIQUE INDEX IF NOT EXISTS tasks_tmux_session ON tasks(tmux_session) \
     WHERE tmux_session IS NOT NULL \
       AND state NOT IN ('COMPLETED','FAILED','CANCELLED')";

fn db<T>(value: rusqlite::Result<T>) -> Result<T> {
    value.map_err(|error| {
        eprintln!("loop-engine store error: {error}");
        "ENGINE_STORE_UNAVAILABLE".to_string()
    })
}

/// Preserve a stable, actionable code for a uniqueness violation instead of
/// collapsing every write error into `ENGINE_STORE_UNAVAILABLE`.
fn store_write_error(error: rusqlite::Error, conflict: &str) -> String {
    if let rusqlite::Error::SqliteFailure(inner, message) = &error
        && inner.code == rusqlite::ErrorCode::ConstraintViolation
        && message
            .as_deref()
            .is_some_and(|text| text.contains("tmux_session"))
    {
        return conflict.to_owned();
    }
    eprintln!("loop-engine store error: {error}");
    "ENGINE_STORE_UNAVAILABLE".to_string()
}

/// Additive schema migration. `engine-1` databases gain the tmux columns in
/// place; the schema marker is upserted in the same IMMEDIATE transaction.
fn migrate(connection: &mut Connection) -> Result<()> {
    let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
    for (table, column, definition) in ADDED_COLUMNS {
        let mut statement = db(transaction.prepare(&format!("PRAGMA table_info({table})")))?;
        let rows = db(statement.query_map([], |row| row.get::<_, String>(1)))?;
        let present = db(rows.collect::<rusqlite::Result<Vec<_>>>())?
            .iter()
            .any(|name| name == column);
        drop(statement);
        if !present {
            db(transaction.execute(
                &format!("ALTER TABLE {table} ADD COLUMN {column} {definition}"),
                [],
            ))?;
        }
    }
    // Recreate the index only when an existing database still carries the old
    // "all rows" uniqueness; a follow-up may share its parent's session name.
    let existing_index: Option<String> = db(transaction
        .query_row(
            "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'tasks_tmux_session'",
            [],
            |row| row.get(0),
        )
        .optional())?;
    if existing_index
        .as_deref()
        .is_none_or(|sql| !sql.contains("state NOT IN"))
    {
        db(transaction.execute_batch("DROP INDEX IF EXISTS tasks_tmux_session"))?;
        db(transaction.execute_batch(TMUX_INDEX))?;
    }
    db(transaction.execute_batch(EXTERNAL_MIGRATION))?;
    db(transaction.execute_batch(EXPERIMENT_MIGRATION))?;
    db(transaction.execute_batch(CAMPAIGN_MIGRATION))?;
    db(transaction.execute_batch(FEDERATED_TASKS_MIGRATION))?;
    db(transaction.execute_batch(WORKSPACE_MEMORY_MIGRATION))?;
    db(transaction.execute(
        "INSERT INTO meta (key, value) VALUES ('schema_version', ?1) \
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        params![SCHEMA_VERSION],
    ))?;
    db(transaction.commit())?;
    relax_provider_checks(connection)
}

/// `pi` widened the provider CHECK constraints after `engine-2` shipped.
/// SQLite cannot alter a CHECK in place, so an existing database rebuilds the
/// `tasks` and `campaigns` tables with the same columns, data, indexes and
/// foreign keys. Additive migrations have already run by the time this is
/// called, so every column named below exists even on the oldest database.
fn relax_provider_checks(connection: &mut Connection) -> Result<()> {
    // Fast path: an already-migrated database pays no write lock. The checks
    // are repeated inside the transaction below in case another process
    // commits the rebuild between these reads and our write lock.
    if !provider_check_is_old(connection, "tasks")?
        && !provider_check_is_old(connection, "campaigns")?
    {
        return Ok(());
    }
    // Table rebuilds require enforcement off; SQLite ignores the pragma inside
    // a transaction. The final foreign_key_check proves nothing broke.
    db(connection.pragma_update(None, "foreign_keys", "OFF"))?;
    let result = (|| -> Result<()> {
        // Decide inside the IMMEDIATE transaction: engine and loop-mcp may both
        // open an old database at startup, and only the first may rebuild.
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let tasks_old = provider_check_is_old(&transaction, "tasks")?;
        let campaigns_old = provider_check_is_old(&transaction, "campaigns")?;
        if tasks_old {
            db(transaction.execute_batch(TASKS_PROVIDER_PI_REBUILD))?;
        }
        if campaigns_old {
            db(transaction.execute_batch(CAMPAIGNS_PROVIDER_PI_REBUILD))?;
        }
        db(transaction.commit())
    })();
    let restored = db(connection.pragma_update(None, "foreign_keys", "ON"));
    result?;
    restored?;
    let violations: i64 = db(connection.query_row(
        "SELECT COUNT(*) FROM pragma_foreign_key_check",
        [],
        |row| row.get(0),
    ))?;
    if violations > 0 {
        return Err("ENGINE_PROVIDER_MIGRATION_FK_VIOLATION".into());
    }
    Ok(())
}

fn provider_check_is_old(connection: &Connection, table: &str) -> Result<bool> {
    let sql: Option<String> = db(connection
        .query_row(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?1",
            params![table],
            |row| row.get(0),
        )
        .optional())?;
    Ok(sql.is_some_and(|sql| sql.contains("provider IN ('claude','agy')")))
}

/// Rebuild `tasks` with the `pi`-wide provider CHECK. `jobs_resume` and
/// `pending_answer` are internal recovery state absent from `TASK_COLUMNS`, so
/// they are copied explicitly rather than lost.
const TASKS_PROVIDER_PI_REBUILD: &str = r#"
CREATE TABLE tasks_provider_pi (
  task_ref        TEXT PRIMARY KEY,
  workspace       TEXT NOT NULL,
  project         TEXT NOT NULL,
  title           TEXT NOT NULL,
  host            TEXT NOT NULL DEFAULT 'p620',
  provider        TEXT NOT NULL CHECK (provider IN ('claude','agy','pi')),
  model           TEXT,
  prompt          TEXT NOT NULL,
  effective_prompt TEXT NOT NULL,
  state           TEXT NOT NULL CHECK (state IN
                    ('QUEUED','RUNNING','COMPLETED','FAILED','CANCELLED')),
  stage           TEXT NOT NULL,
  queue_reason    TEXT,
  priority        INTEGER NOT NULL DEFAULT 0,
  retry_required  INTEGER NOT NULL DEFAULT 0,
  created_at      TEXT NOT NULL,
  updated_at      TEXT NOT NULL,
  started_at      TEXT,
  last_progress_at TEXT,
  completed_at    TEXT,
  cancel_requested_at TEXT,
  steer_requested_at TEXT,
  error_code      TEXT,
  error_message   TEXT,
  result_status   TEXT,
  result_text     TEXT,
  parent_task_id  TEXT REFERENCES tasks(task_ref),
  tmux_session    TEXT,
  tmux_tag        TEXT,
  execution_mode  TEXT NOT NULL DEFAULT 'stdio',
  continue_session INTEGER NOT NULL DEFAULT 0,
  parent_session_id TEXT,
  pending_question TEXT,
  jobs_resume     INTEGER NOT NULL DEFAULT 0,
  pending_answer  TEXT,
  capsule_id      TEXT,
  capsule_name    TEXT,
  callback_chat   TEXT,
  isolation_mode  TEXT NOT NULL DEFAULT 'auto',
  source_workspace TEXT,
  worktree_path   TEXT,
  worktree_branch TEXT
) STRICT;

INSERT INTO tasks_provider_pi (
  task_ref, workspace, project, title, host, provider, model, prompt,
  effective_prompt, state, stage, queue_reason, priority, retry_required,
  created_at, updated_at, started_at, last_progress_at, completed_at,
  cancel_requested_at, steer_requested_at, error_code, error_message, result_status, result_text,
  parent_task_id, tmux_session, tmux_tag, execution_mode, continue_session,
  parent_session_id, pending_question, jobs_resume, pending_answer,
  capsule_id, capsule_name, callback_chat,
  isolation_mode, source_workspace, worktree_path, worktree_branch
)
SELECT
  task_ref, workspace, project, title, host, provider, model, prompt,
  effective_prompt, state, stage, queue_reason, priority, retry_required,
  created_at, updated_at, started_at, last_progress_at, completed_at,
  cancel_requested_at, steer_requested_at, error_code, error_message, result_status, result_text,
  parent_task_id, tmux_session, tmux_tag, execution_mode, continue_session,
  parent_session_id, pending_question, jobs_resume, pending_answer,
  capsule_id, capsule_name, callback_chat,
  isolation_mode, source_workspace, worktree_path, worktree_branch
FROM tasks;

DROP TABLE tasks;
ALTER TABLE tasks_provider_pi RENAME TO tasks;

CREATE INDEX IF NOT EXISTS tasks_state_created ON tasks(state, created_at DESC);
CREATE INDEX IF NOT EXISTS tasks_workspace ON tasks(workspace, state);
CREATE INDEX IF NOT EXISTS tasks_created ON tasks(created_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS tasks_tmux_session ON tasks(tmux_session)
  WHERE tmux_session IS NOT NULL
    AND state NOT IN ('COMPLETED','FAILED','CANCELLED');
"#;

const CAMPAIGNS_PROVIDER_PI_REBUILD: &str = r#"
CREATE TABLE campaigns_provider_pi (
  campaign_ref          TEXT PRIMARY KEY,
  workspace             TEXT NOT NULL,
  project               TEXT NOT NULL,
  title                 TEXT NOT NULL,
  goal                  TEXT NOT NULL,
  strategy_tag          TEXT,
  provider              TEXT NOT NULL CHECK (provider IN ('claude','agy','pi')),
  model                 TEXT,
  critic_provider       TEXT CHECK (critic_provider IS NULL OR critic_provider IN ('claude','agy','pi')),
  critic_model          TEXT,
  execution_mode        TEXT NOT NULL DEFAULT 'tmux',
  state                 TEXT NOT NULL CHECK (state IN
                          ('RUNNING','WAITING_CRITIC','WAITING_APPROVAL',
                           'PROMOTED','STOPPED_NOGO','CANCELLED','FAILED')),
  current_round         INTEGER NOT NULL DEFAULT 1,
  current_stage         INTEGER NOT NULL DEFAULT 1,
  max_rounds            INTEGER NOT NULL DEFAULT 6,
  max_wall_time_s       INTEGER NOT NULL DEFAULT 14400,
  max_no_improve_streak INTEGER NOT NULL DEFAULT 3,
  no_improve_streak     INTEGER NOT NULL DEFAULT 0,
  funnel_stages_json    TEXT,
  primary_metric        TEXT,
  best_metric           REAL,
  best_exp_ref          TEXT,
  active_task_ref       TEXT,
  critic_task_ref       TEXT,
  last_decision_json    TEXT,
  stop_reason           TEXT,
  created_at            TEXT NOT NULL,
  updated_at            TEXT NOT NULL,
  completed_at          TEXT
) STRICT;

INSERT INTO campaigns_provider_pi (
  campaign_ref, workspace, project, title, goal, strategy_tag, provider, model,
  critic_provider, critic_model, execution_mode, state, current_round,
  current_stage, max_rounds, max_wall_time_s, max_no_improve_streak,
  no_improve_streak, funnel_stages_json, primary_metric, best_metric,
  best_exp_ref, active_task_ref, critic_task_ref, last_decision_json,
  stop_reason, created_at, updated_at, completed_at
)
SELECT
  campaign_ref, workspace, project, title, goal, strategy_tag, provider, model,
  critic_provider, critic_model, execution_mode, state, current_round,
  current_stage, max_rounds, max_wall_time_s, max_no_improve_streak,
  no_improve_streak, funnel_stages_json, primary_metric, best_metric,
  best_exp_ref, active_task_ref, critic_task_ref, last_decision_json,
  stop_reason, created_at, updated_at, completed_at
FROM campaigns;

DROP TABLE campaigns;
ALTER TABLE campaigns_provider_pi RENAME TO campaigns;

CREATE INDEX IF NOT EXISTS campaigns_state_updated
  ON campaigns(state, updated_at DESC);
CREATE INDEX IF NOT EXISTS campaigns_workspace_created
  ON campaigns(workspace, created_at DESC);
"#;

pub struct Store {
    path: PathBuf,
    /// Node identity for rows this process writes. Defaults to `p620` so
    /// existing single-node tests and databases keep their old value.
    host: String,
    /// Root of engine-managed `pi` session files. Restart recovery reads it to
    /// prove a turn finished while the process was down.
    pi_session_dir: PathBuf,
    connection: Mutex<Connection>,
}

pub struct SubmitRequest {
    pub provider: String,
    pub workspace: String,
    pub prompt: String,
    pub title: Option<String>,
    pub project: Option<String>,
    pub model: Option<String>,
    pub parent_task_id: Option<String>,
    pub execution_mode: Option<String>,
    pub tmux_tag: Option<String>,
    /// Submit a follow-up turn in the terminal parent's native session.
    pub continue_session: bool,
    /// Optional Memory Capsule selector (`"auto"`, `"none"`, or explicit slug).
    pub capsule_id: Option<String>,
    /// Optional originating Gemini Desktop conversation title for callback routing.
    pub callback_chat: Option<String>,
}

#[derive(Clone, Debug, Default)]
pub struct TaskIsolationRequest {
    pub isolation_mode: Option<String>,
    pub source_workspace: Option<String>,
    pub worktree_path: Option<String>,
    pub worktree_branch: Option<String>,
}

#[derive(Clone, Debug)]
pub struct TmuxTaskRow {
    pub task_ref: String,
    pub tmux_session: String,
    pub state: String,
    pub created_at: String,
    pub completed_at: Option<String>,
}

#[derive(Clone, Debug)]
pub struct PostCompletionTmuxTask {
    pub task_ref: String,
    pub execution_ref: String,
    pub provider: String,
    pub workspace: String,
    pub tmux_session: String,
    pub provider_handle: String,
    pub state: String,
    pub stage: String,
    pub completed_at: Option<String>,
}

pub struct Finish {
    pub state: &'static str,
    pub result_status: Option<String>,
    pub result_text: Option<String>,
    pub error_code: Option<String>,
    pub error_message: Option<String>,
}

/// Idempotent `task_jobs` upsert written by `loop-job`. Re-registering the same
/// `job_ref` (supervisor restart) updates the launch facts without losing the
/// terminal state a concurrent completion already wrote.
#[derive(Clone, Debug)]
pub struct JobRegistration {
    pub job_ref: String,
    pub task_ref: String,
    pub execution_ref: Option<String>,
    pub name: String,
    pub command: String,
    pub cwd: String,
    pub pid: Option<i64>,
    pub pgid: Option<i64>,
    pub state: String,
    pub log_path: Option<String>,
    pub params_json: Option<String>,
    pub progress_file: Option<String>,
    pub metrics_file: Option<String>,
    pub expected_artifacts_json: Option<String>,
    pub on_complete_prompt: Option<String>,
    pub started_at: String,
}

/// Idempotent passive ledger write for one experiment run.
#[derive(Clone, Debug)]
pub struct ExperimentWrite {
    pub job_ref: String,
    pub task_ref: String,
    pub workspace: String,
    pub project: String,
    pub name: String,
    pub strategy_tag: Option<String>,
    pub hypothesis: Option<String>,
    pub command: String,
    pub cwd: String,
    pub git_sha: Option<String>,
    pub git_branch: Option<String>,
    pub git_dirty: Option<bool>,
    pub state: String,
    pub exit_code: Option<i64>,
    pub duration_seconds: Option<i64>,
    pub params_json: Option<String>,
    pub metrics_json: Option<String>,
    pub artifacts_json: Option<String>,
    pub created_at: String,
    pub completed_at: Option<String>,
}

/// Query filter for `Store::list_experiments`.
#[derive(Clone, Debug, Default)]
pub struct ExperimentFilter {
    pub workspace: Option<String>,
    pub strategy_tag: Option<String>,
    pub verdict: Option<String>,
    pub task_ref: Option<String>,
    pub sort_metric: Option<String>,
    pub limit: usize,
}

/// Creation request for an opt-in multi-round research Campaign.
#[derive(Clone, Debug)]
pub struct CampaignCreate {
    pub workspace: String,
    pub title: Option<String>,
    pub goal: String,
    pub strategy_tag: Option<String>,
    pub provider: String,
    pub model: Option<String>,
    pub critic_provider: Option<String>,
    pub critic_model: Option<String>,
    pub execution_mode: Option<String>,
    pub max_rounds: i64,
    pub max_wall_time_s: i64,
    pub max_no_improve_streak: i64,
    pub funnel_stages_json: Option<String>,
    pub primary_metric: Option<String>,
}

/// Registration record linking one task to a Campaign round/stage/role.
#[derive(Clone, Debug)]
pub struct CampaignRoundCreate {
    pub campaign_ref: String,
    pub round_num: i64,
    pub stage: i64,
    pub role: String,
    pub task_ref: String,
    pub worktree_path: Option<String>,
    pub git_branch: Option<String>,
}

/// Query filter for `Store::list_campaigns`.
#[derive(Clone, Debug, Default)]
pub struct CampaignFilter {
    pub state: Option<String>,
    pub workspace: Option<String>,
    pub limit: usize,
}

/// One server-side archived task. `archived_at` is an ISO-8601 UTC timestamp;
/// the table is a presentation preference only and never changes task state.
#[derive(Clone, Debug)]
pub struct ArchivedTaskRow {
    pub task_ref: String,
    pub execution_ref: Option<String>,
    pub title: String,
    pub archived_at: String,
}

/// A client-supplied archive write. `archived_at` defaults to the store clock
/// so a single-item POST needs only `task_ref` and `title`.
#[derive(Clone, Debug)]
pub struct ArchiveWrite {
    pub task_ref: String,
    pub execution_ref: Option<String>,
    pub title: String,
    pub archived_at: Option<String>,
}

/// One externally observed CLI session. Identity is the provider session UUID;
/// a resumed process therefore resolves to the same external task/execution.
#[derive(Clone, Debug, Default)]
pub struct ExternalSessionWrite {
    pub provider: String,
    pub session_identity: String,
    pub project: String,
    pub workspace: String,
    pub title: String,
    pub tmux_session: Option<String>,
    pub tty: Option<String>,
    pub pid: Option<i64>,
    pub pid_start_ticks: Option<i64>,
    pub boot_id: Option<String>,
    pub transcript_path: Option<String>,
    pub started_at: String,
}

#[derive(Clone, Debug)]
pub struct ExternalEventWrite {
    pub kind: String,
    pub correlation: String,
    pub occurred_at: Option<String>,
    pub payload: Value,
    /// Stable per-transcript-position key; makes a replayed poll idempotent.
    pub event_key: String,
}

#[derive(Clone, Debug)]
pub struct ExternalSessionRow {
    pub task_ref: String,
    pub execution_ref: String,
    pub provider: String,
    pub session_identity: String,
    pub project: String,
    pub workspace: String,
    pub title: String,
    pub tmux_session: Option<String>,
    pub tty: Option<String>,
    pub pid: Option<i64>,
    pub pid_start_ticks: Option<i64>,
    pub boot_id: Option<String>,
    pub transcript_path: Option<String>,
    pub transcript_offset: i64,
    pub state: String,
    pub stage: String,
    pub started_at: String,
    pub last_progress_at: Option<String>,
    pub completed_at: Option<String>,
    pub result_status: Option<String>,
    pub result_text: Option<String>,
    pub result_written: bool,
    pub error_code: Option<String>,
    pub created_at: String,
    pub updated_at: String,
}

/// External sessions projected into the 28-column `TaskRow` shape. `?2` is the
/// Store's configured node identity, so an iMac engine reports `host=imac`
/// rather than the P620 default. Literals keep a fallback row identical to what
/// `tasks` would return.
const EXTERNAL_TASK_SELECT: &str = "task_ref, workspace, project, title, ?2, provider, \
     NULL, '', '', state, stage, NULL, 0, 0, created_at, updated_at, started_at, \
     last_progress_at, completed_at, NULL, error_code, NULL, result_status, result_text, \
     NULL, tmux_session, NULL, 'external', 0, session_identity, NULL, NULL, NULL, NULL, \
     'shared', NULL, NULL, NULL";

/// The recent page files an alive-but-idle session under `COMPLETED` so the
/// client shows it in Recent. `stage` stays `IDLE` and `result_status` /
/// `result_text` stay untouched: no provider result is written until the
/// process verifiably exits.
const EXTERNAL_RECENT_TASK_SELECT: &str = "task_ref, workspace, project, title, ?2, provider, \
     NULL, '', '', CASE WHEN stage = 'IDLE' THEN 'COMPLETED' ELSE state END, stage, NULL, 0, 0, \
     created_at, updated_at, started_at, last_progress_at, completed_at, NULL, error_code, NULL, \
     result_status, result_text, NULL, tmux_session, NULL, 'external', 0, session_identity, NULL, NULL, NULL, NULL, \
     'shared', NULL, NULL, NULL";

const EXTERNAL_SESSION_COLUMNS: &str = "task_ref, execution_ref, provider, session_identity, \
     project, workspace, title, tmux_session, tty, pid, pid_start_ticks, boot_id, \
     transcript_path, transcript_offset, state, stage, started_at, last_progress_at, \
     completed_at, result_status, result_text, result_written, error_code, created_at, updated_at";

fn external_session_from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ExternalSessionRow> {
    Ok(ExternalSessionRow {
        task_ref: row.get(0)?,
        execution_ref: row.get(1)?,
        provider: row.get(2)?,
        session_identity: row.get(3)?,
        project: row.get(4)?,
        workspace: row.get(5)?,
        title: row.get(6)?,
        tmux_session: row.get(7)?,
        tty: row.get(8)?,
        pid: row.get(9)?,
        pid_start_ticks: row.get(10)?,
        boot_id: row.get(11)?,
        transcript_path: row.get(12)?,
        transcript_offset: row.get(13)?,
        state: row.get(14)?,
        stage: row.get(15)?,
        started_at: row.get(16)?,
        last_progress_at: row.get(17)?,
        completed_at: row.get(18)?,
        result_status: row.get(19)?,
        result_text: row.get(20)?,
        result_written: row.get::<_, i64>(21)? != 0,
        error_code: row.get(22)?,
        created_at: row.get(23)?,
        updated_at: row.get(24)?,
    })
}

#[derive(Clone, Copy, Debug)]
enum ActivityQuery {
    After(i64),
    Before(i64),
    Latest,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum CancelOutcome {
    Cancelled,
    Requested,
    Terminal,
}

impl Store {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|_| "ENGINE_DATA_DIR_UNAVAILABLE")?;
            let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
        }
        let mut connection = db(Connection::open(path))?;
        db(connection.busy_timeout(Duration::from_secs(5)))?;
        let _ = connection.pragma_update(None, "auto_vacuum", "INCREMENTAL");
        let mode: String =
            db(connection.query_row("PRAGMA journal_mode=WAL", [], |row| row.get(0)))?;
        if !mode.eq_ignore_ascii_case("wal") {
            return Err("ENGINE_STORE_WAL_UNAVAILABLE".into());
        }
        db(connection.pragma_update(None, "synchronous", "NORMAL"))?;
        db(connection.pragma_update(None, "foreign_keys", "ON"))?;
        db(connection.pragma_update(None, "wal_autocheckpoint", 1000))?;
        db(connection.execute_batch(MIGRATION))?;
        migrate(&mut connection)?;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
        let pi_session_dir = path
            .parent()
            .map(|parent| parent.join("pi-sessions"))
            .unwrap_or_else(|| PathBuf::from("/tmp/loop-pi-sessions"));
        Ok(Self {
            path: path.to_path_buf(),
            host: "p620".into(),
            pi_session_dir,
            connection: Mutex::new(connection),
        })
    }

    /// Set the node identity written into `tasks.host` and external projections.
    /// A blank value is ignored so the historical `p620` default survives.
    pub fn with_host(mut self, host: impl Into<String>) -> Self {
        let host = host.into().trim().to_owned();
        if !host.is_empty() {
            self.host = host;
        }
        self
    }

    /// Point restart recovery at the configured `pi` session store.
    pub fn with_pi_session_dir(mut self, dir: impl Into<PathBuf>) -> Self {
        self.pi_session_dir = dir.into();
        self
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn host(&self) -> &str {
        &self.host
    }

    fn lock(&self) -> Result<std::sync::MutexGuard<'_, Connection>> {
        self.connection
            .lock()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// Test-only probe: true when no SQLite connection guard is currently held.
    #[cfg(test)]
    pub(crate) fn lock_is_free(&self) -> bool {
        self.connection.try_lock().is_ok()
    }

    pub fn schema_version(&self) -> Result<String> {
        let connection = self.lock()?;
        db(connection.query_row(
            "SELECT value FROM meta WHERE key = 'schema_version'",
            [],
            |row| row.get(0),
        ))
    }

    pub fn submit(&self, request: SubmitRequest) -> Result<TaskRow> {
        self.submit_with_isolation(request, TaskIsolationRequest::default())
    }

    pub fn submit_with_isolation(
        &self,
        request: SubmitRequest,
        isolation: TaskIsolationRequest,
    ) -> Result<TaskRow> {
        let isolation_mode = model::normalize_isolation_mode(isolation.isolation_mode.as_deref())?;
        if !model::provider_supported(&request.provider) {
            return Err("PROVIDER_UNSUPPORTED".into());
        }
        let routing_policy = crate::engine::routing_policy::load_for_db(&self.path);
        if model::split_model_effort(request.model.as_deref())
            .0
            .is_some()
        {
            routing_policy.validate_submission(&request.provider, request.model.as_deref())?;
        }
        let mut prompt = request.prompt.trim().to_owned();
        if prompt.is_empty() {
            return Err("PROMPT_REQUIRED".into());
        }
        if prompt.len() > MAX_PROMPT_BYTES {
            return Err("PROMPT_TOO_LARGE".into());
        }
        let execution_mode =
            model::resolve_execution_mode(&request.provider, request.execution_mode.as_deref())?;
        let tmux_tag = request
            .tmux_tag
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty());
        if tmux_tag.is_some() && execution_mode != model::MODE_TMUX {
            return Err("TMUX_TAG_REQUIRES_TMUX_MODE".into());
        }
        if let Some(tag) = tmux_tag.as_deref() {
            tmux::validate_tag(tag)?;
        }
        let workspace = model::normalize_workspace(&request.workspace)?;
        let workspace = workspace.to_string_lossy().into_owned();
        let project = request
            .project
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| model::project_name(Path::new(&workspace)));
        let explicit_title = request
            .title
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty());
        let model = request
            .model
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty());
        if request.continue_session && execution_mode != model::MODE_TMUX {
            return Err("CONTINUE_SESSION_REQUIRES_TMUX".into());
        }
        let resolved_parent_task_id = match request.parent_task_id.as_deref() {
            Some(reference) if request.continue_session => {
                Some(self.resolve_continue_chain_tail(reference)?)
            }
            Some(reference) => Some(reference.to_owned()),
            None => None,
        };
        let parent = match resolved_parent_task_id.as_deref() {
            Some(reference) => Some(
                self.get_task(reference)?
                    .ok_or_else(|| "PARENT_TASK_NOT_FOUND".to_owned())?,
            ),
            None => None,
        };
        let auto_title = explicit_title.is_none() && parent.is_none();
        let title = explicit_title
            .or_else(|| {
                parent
                    .as_ref()
                    .map(|p| p.title.clone())
                    .filter(|value| !value.trim().is_empty())
            })
            .unwrap_or_else(|| model::default_title(&prompt));
        let parent_is_read_only = request.continue_session
            && parent
                .as_ref()
                .is_some_and(|p| crate::engine::tmux_runner::is_read_only_task(Some(self), p));
        if parent_is_read_only
            && !crate::engine::tmux_runner::prompt_or_title_has_readonly_marker(&prompt, &title)
        {
            prompt = format!("{}\n{prompt}", crate::engine::tmux_runner::READONLY_MARKER);
        }
        let is_readonly_submit = parent_is_read_only
            || crate::engine::tmux_runner::prompt_or_title_has_readonly_marker(&prompt, &title);

        let model = if request.continue_session {
            let Some(parent) = parent.as_ref() else {
                return Err("CONTINUE_SESSION_REQUIRES_PARENT".into());
            };
            if parent.provider != request.provider {
                return Err("PROVIDER_MISMATCH".into());
            }
            let (req_base, req_effort) = model::split_model_effort(model.as_deref());
            let (parent_base, parent_effort) = model::split_model_effort(parent.model.as_deref());
            let effective_base = req_base.or(parent_base);
            let effective_effort = if req_base.is_some() {
                req_effort
            } else {
                req_effort.or(parent_effort)
            };
            let effective = model::encode_model_effort(effective_base, effective_effort)?;
            routing_policy.validate_submission_with_mode(
                &request.provider,
                effective.as_deref(),
                is_readonly_submit,
                true,
            )?;
            effective
        } else {
            let (req_base, req_effort) = model::split_model_effort(model.as_deref());
            let resolved = if req_base.is_some() {
                model
            } else if let Some(def_base) = routing_policy.default_model_for(&request.provider) {
                model::encode_model_effort(Some(def_base), req_effort)?
            } else {
                model
            };
            routing_policy.validate_submission_with_mode(
                &request.provider,
                resolved.as_deref(),
                is_readonly_submit,
                true,
            )?;
            resolved
        };
        // A follow-up reuses the native session, so no `[Upstream Task
        // Context]` or `[Loop Shared Memory]` block is composed here; the tmux
        // runner only injects the upstream summary when it must fall back to a
        // fresh conversation.
        let (
            effective_prompt,
            resolved_capsule_id,
            resolved_capsule_name,
            exposed_memory_ids,
            inlined_skill_ids,
        ) = if request.continue_session {
            let cap_id = request
                .capsule_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .or_else(|| parent.as_ref().and_then(|p| p.capsule_id.clone()));
            let cap_name = if cap_id.as_deref() == Some("none") {
                None
            } else {
                parent.as_ref().and_then(|p| p.capsule_name.clone())
            };
            (prompt.clone(), cap_id, cap_name, Vec::new(), Vec::new())
        } else {
            let effective_capsule_req = match request
                .capsule_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(explicit) => Some(explicit),
                None if is_readonly_submit => Some("none"),
                None => None,
            };
            let capsules_dir = crate::engine::capsules::capsules_root_for_db(&self.path);
            let resolution = crate::engine::capsules::resolve_capsule_for_prompt(
                &capsules_dir,
                effective_capsule_req,
                &prompt,
                Some(Path::new(&workspace)),
                !cfg!(test),
            )?;
            let bare_mode = resolution.mode == "none";
            let known_workspaces = self.list_workspace_memory(32).unwrap_or_default();
            let base_effective = model::compose_prompt(&prompt, parent.as_ref());
            let injection = crate::engine::memory::compose_capsule_prompt_v2(
                &crate::engine::memory::memory_root_for_db(&self.path),
                Some(&project),
                Some(Path::new(&workspace)),
                resolution.capsule.as_ref(),
                bare_mode,
                &known_workspaces,
                &base_effective,
                crate::engine::memory::DEFAULT_PROMPT_MEMORY_CHARS,
                Some(&request.provider),
                is_readonly_submit,
            );
            let (cap_id, cap_name) = match resolution.capsule {
                Some(cap) => (Some(cap.id), Some(cap.name)),
                None if bare_mode => (Some("none".to_owned()), None),
                None => (None, None),
            };
            (
                injection.effective_prompt,
                cap_id,
                cap_name,
                injection.exposed_memory_ids,
                injection.inlined_skill_ids,
            )
        };
        let parent_active =
            request.continue_session && parent.as_ref().is_some_and(|p| !model::terminal(&p.state));
        let parent_session_id = match (request.continue_session, parent.as_ref()) {
            (true, Some(parent)) => self.native_session_id(&parent.provider, &parent.task_ref)?,
            _ => None,
        };
        let task_ref = model::new_task_ref()?;
        // While an upstream turn in the same `continue_session` chain is still
        // QUEUED or RUNNING, it owns the active `tasks_tmux_session` unique-index
        // slot. Defer inheriting `tmux_session` (and refresh `parent_session_id`)
        // until `claim()` runs after the parent turn settles.
        let tmux_session = if execution_mode != model::MODE_TMUX {
            None
        } else if parent_active && tmux_tag.is_none() {
            None
        } else {
            let reuse_session = parent
                .as_ref()
                .filter(|_| request.continue_session && tmux_tag.is_none())
                .and_then(|parent| {
                    (parent.workspace == workspace)
                        .then(|| parent.tmux_session.clone())
                        .flatten()
                });
            Some(match reuse_session {
                Some(session) => session,
                None => tmux::session_name(&task_ref, tmux_tag.as_deref())?,
            })
        };
        let initial_queue_reason = parent_active.then_some("WAITING_PARENT_TURN");
        let resolved_callback_chat = request
            .callback_chat
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .or_else(|| parent.as_ref().and_then(|p| p.callback_chat.clone()));
        let now = model::now();

        let source_workspace = isolation
            .source_workspace
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty());
        let worktree_path = isolation
            .worktree_path
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty());
        let worktree_branch = isolation
            .worktree_branch
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty());

        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let inserted = transaction.execute(
            &format!(
                "INSERT INTO tasks ({TASK_COLUMNS}) VALUES (?1,?2,?3,?4,?16,?5,?6,?7,?8,'QUEUED',\
                 'SUBMITTED',?24,0,0,?9,?9,NULL,?9,NULL,NULL,NULL,NULL,NULL,NULL,?10,?11,?12,?13,\
                 ?14,?15,NULL,?17,?18,?19,?20,?21,?22,?23)"
            ),
            params![
                task_ref,
                workspace,
                project,
                title,
                request.provider,
                model,
                prompt,
                effective_prompt,
                now,
                resolved_parent_task_id,
                tmux_session,
                tmux_tag,
                execution_mode,
                i64::from(request.continue_session),
                parent_session_id,
                &self.host,
                resolved_capsule_id,
                resolved_capsule_name,
                resolved_callback_chat,
                isolation_mode,
                source_workspace,
                worktree_path,
                worktree_branch,
                initial_queue_reason,
            ],
        );
        if let Err(error) = inserted {
            return Err(store_write_error(error, "TMUX_SESSION_CONFLICT"));
        }
        insert_event(
            &transaction,
            &task_ref,
            None,
            "task.queued",
            "unknown",
            Some(&now),
            &json!({
                "provider": request.provider,
                "workspace": workspace,
                "parent_task_id": resolved_parent_task_id,
                "execution_mode": execution_mode,
                "tmux_session": tmux_session,
                "continue_session": request.continue_session,
                "parent_session_id": parent_session_id,
                "auto_title": auto_title,
                "capsule_id": resolved_capsule_id,
                "capsule_name": resolved_capsule_name,
                "callback_chat": resolved_callback_chat,
                "exposed_memory_ids": exposed_memory_ids,
                "inlined_skill_ids": inlined_skill_ids,
            }),
        )?;
        db(transaction.commit())?;
        drop(connection);
        self.get_task(&task_ref)?
            .ok_or_else(|| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// True when a root task was submitted without an explicit title and has
    /// not yet received a background-generated semantic title.
    pub fn needs_auto_title(&self, task_ref: &str) -> Result<bool> {
        let Some(queued) = self.latest_event_payload(task_ref, "task.queued")? else {
            return Ok(false);
        };
        if !queued["auto_title"].as_bool().unwrap_or(false) {
            return Ok(false);
        }
        Ok(self
            .latest_event_payload(task_ref, "task.title_updated")?
            .is_none())
    }

    /// Replace a task's title and bump `updated_at` so Observer / Loop.app
    /// reflect the semantic title on the next poll.
    pub fn update_task_title(&self, task_ref: &str, title: &str) -> Result<bool> {
        let clean = title.trim();
        if clean.is_empty() {
            return Ok(false);
        }
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let changed = db(transaction.execute(
            "UPDATE tasks SET title = ?1, updated_at = ?2 WHERE task_ref = ?3 AND title <> ?1",
            params![clean, now, task_ref],
        ))?;
        if changed > 0 {
            insert_event(
                &transaction,
                task_ref,
                None,
                "task.title_updated",
                "exact",
                Some(&now),
                &json!({"title": clean}),
            )?;
        }
        db(transaction.commit())?;
        Ok(changed > 0)
    }

    pub fn get_task(&self, task_ref: &str) -> Result<Option<TaskRow>> {
        let connection = self.lock()?;
        let managed = db(connection
            .query_row(
                &format!("SELECT {TASK_COLUMNS} FROM tasks WHERE task_ref = ?1"),
                params![task_ref],
                model::task_from_row,
            )
            .optional())?;
        drop(connection);
        if managed.is_some() {
            return Ok(managed);
        }
        self.external_task(task_ref)
    }

    /// Project an external session row into the managed `TaskRow` shape. The
    /// state is RUNNING while the process lives (stage IDLE when the last
    /// transcript turn ended) and COMPLETED only after the process exits.
    fn external_task(&self, task_ref: &str) -> Result<Option<TaskRow>> {
        let connection = self.lock()?;
        db(connection
            .query_row(
                &format!(
                    "SELECT {EXTERNAL_TASK_SELECT} FROM external_sessions WHERE task_ref = ?1"
                ),
                params![task_ref, &self.host],
                model::task_from_row,
            )
            .optional())
    }

    pub fn latest_execution(&self, task_ref: &str) -> Result<Option<ExecutionRow>> {
        let connection = self.lock()?;
        let managed = db(connection
            .query_row(
                &format!(
                    "SELECT {EXEC_COLUMNS} FROM executions WHERE task_ref = ?1 \
                     ORDER BY attempt DESC LIMIT 1"
                ),
                params![task_ref],
                model::execution_from_row,
            )
            .optional())?;
        drop(connection);
        if managed.is_some() {
            return Ok(managed);
        }
        self.external_execution(task_ref, None)
    }

    fn external_execution(
        &self,
        task_ref: &str,
        execution_ref: Option<&str>,
    ) -> Result<Option<ExecutionRow>> {
        let connection = self.lock()?;
        let sql = if execution_ref.is_some() {
            "SELECT execution_ref, task_ref, attempt, provider, provider_handle, \
             connection_generation, state, pid, started_at, completed_at, exit_code, \
             cancel_requested, error_code, execution_mode, tmux_session, tmux_pane \
             FROM external_executions WHERE task_ref = ?1 AND execution_ref = ?2"
        } else {
            "SELECT execution_ref, task_ref, attempt, provider, provider_handle, \
             connection_generation, state, pid, started_at, completed_at, exit_code, \
             cancel_requested, error_code, execution_mode, tmux_session, tmux_pane \
             FROM external_executions WHERE task_ref = ?1 \
             ORDER BY attempt DESC LIMIT 1"
        };
        let row = if let Some(execution_ref) = execution_ref {
            db(connection
                .query_row(
                    sql,
                    params![task_ref, execution_ref],
                    model::execution_from_row,
                )
                .optional())?
        } else {
            db(connection
                .query_row(sql, params![task_ref], model::execution_from_row)
                .optional())?
        };
        Ok(row)
    }

    /// Exact execution lookup used by the activity projection. A stale
    /// execution reference must not read another task's events.
    pub fn execution_for_task(
        &self,
        task_ref: &str,
        execution_ref: &str,
    ) -> Result<Option<ExecutionRow>> {
        let connection = self.lock()?;
        let managed = db(connection
            .query_row(
                &format!(
                    "SELECT {EXEC_COLUMNS} FROM executions \
                     WHERE task_ref = ?1 AND execution_ref = ?2"
                ),
                params![task_ref, execution_ref],
                model::execution_from_row,
            )
            .optional())?;
        drop(connection);
        if managed.is_some() {
            return Ok(managed);
        }
        self.external_execution(task_ref, Some(execution_ref))
    }

    /// Latest payload for one event kind, used to recover the native provider
    /// session id from launch/resume evidence.
    fn latest_event_payload(&self, task_ref: &str, kind: &str) -> Result<Option<Value>> {
        let connection = self.lock()?;
        let payload: Option<String> = db(connection
            .query_row(
                "SELECT payload FROM events WHERE task_ref = ?1 AND kind = ?2 \
                 ORDER BY seq DESC LIMIT 1",
                params![task_ref, kind],
                |row| row.get(0),
            )
            .optional())?;
        Ok(payload.and_then(|text| serde_json::from_str::<Value>(&text).ok()))
    }

    /// The provider's own session identity for a task: the claude session UUID
    /// or the agy conversation id. Falls back to the terminal execution handle
    /// for stdio parents that never wrote a launch event.
    pub fn native_session_id(&self, provider: &str, task_ref: &str) -> Result<Option<String>> {
        if let Some(external) = self.external_session(task_ref)? {
            return Ok(Some(external.session_identity));
        }
        let connection = self.lock()?;
        native_session_id_in_conn(&connection, provider, task_ref)
    }

    /// SQL predicate restricting activity feed pagination to event kinds that
    /// `projection::activity_item` actually renders. Without this filter, bursts
    /// of non-rendered telemetry (such as `job.progress` ticks emitted while a
    /// background workload finishes after `provider.result`) can fill the entire
    /// `LIMIT 40` window and make a completed conversation appear blank.
    const ACTIVITY_EVENT_KIND_FILTER: &str = "kind IN ('provider.assistant.thinking','provider.assistant.message','provider.assistant.content','provider.assistant.tool_use','provider.user.tool_result','provider.user.message','provider.result','provider.error','provider.interrupted','provider.stalled','provider.session.init','provider.turn.accepted','task.started','execution.started','provider.tmux.started','provider.tmux.launch','provider.tmux.resume','provider.resume.fallback','provider.tmux.trust_accepted','provider.tmux.prompt_injected','provider.tmux.prompt_submit_retry','provider.tmux.start_retry','provider.tmux.cancel_requested','provider.tmux.pane_dead','provider.tmux.unavailable','provider.hook.session_start','provider.hook.stop','engine.cancel.requested','ui.web_preview')";

    const EPHEMERAL_EXECUTION_KINDS: &str =
        "'provider.assistant.thinking','provider.assistant.tool_use','provider.user.tool_result'";
    const PROSE_ANCHOR_KINDS: &str =
        "'provider.assistant.message','provider.assistant.content','provider.result'";

    fn managed_ephemeral_cutoff_seq(
        connection: &Connection,
        task_ref: &str,
        execution_ref: &str,
    ) -> i64 {
        let state: Option<String> = connection
            .query_row(
                "SELECT state FROM tasks WHERE task_ref = ?1",
                params![task_ref],
                |row| row.get(0),
            )
            .ok();
        if state.as_deref().is_some_and(model::terminal) {
            return i64::MAX;
        }
        connection
            .query_row(
                &format!(
                    "SELECT COALESCE(MAX(seq), 0) FROM events \
                     WHERE task_ref = ?1 AND execution_ref = ?2 AND kind IN ({})",
                    Self::PROSE_ANCHOR_KINDS
                ),
                params![task_ref, execution_ref],
                |row| row.get(0),
            )
            .unwrap_or(0)
    }

    fn external_ephemeral_cutoff_seq(
        connection: &Connection,
        task_ref: &str,
        execution_ref: &str,
    ) -> i64 {
        let status: Option<(String, String)> = connection
            .query_row(
                "SELECT state, stage FROM external_sessions WHERE task_ref = ?1",
                params![task_ref],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .ok();
        if let Some((state, stage)) = status
            && (model::terminal(&state) || stage == "IDLE")
        {
            return i64::MAX;
        }
        connection
            .query_row(
                &format!(
                    "SELECT COALESCE(MAX(seq), 0) FROM external_events \
                     WHERE task_ref = ?1 AND execution_ref = ?2 AND kind IN ({})",
                    Self::PROSE_ANCHOR_KINDS
                ),
                params![task_ref, execution_ref],
                |row| row.get(0),
            )
            .unwrap_or(0)
    }

    const PLAN_TOOL_PAYLOAD_SQL: &str = "(kind = 'provider.assistant.tool_use' AND \
        (INSTR(LOWER(payload), 'update_steps') > 0 OR INSTR(LOWER(payload), 'todowrite') > 0 \
         OR INSTR(LOWER(payload), 'todo_write') > 0 OR INSTR(LOWER(payload), 'update_plan') > 0))";

    fn activity_filter_clause(cutoff_seq: Option<i64>) -> String {
        match cutoff_seq {
            Some(cutoff) if cutoff == i64::MAX => format!(
                "{base} AND (kind NOT IN ({ephemeral}) OR seq > {cutoff})",
                base = Self::ACTIVITY_EVENT_KIND_FILTER,
                ephemeral = Self::EPHEMERAL_EXECUTION_KINDS,
            ),
            Some(cutoff) => format!(
                "{base} AND (kind NOT IN ({ephemeral}) OR seq > {cutoff} OR {plan})",
                base = Self::ACTIVITY_EVENT_KIND_FILTER,
                ephemeral = Self::EPHEMERAL_EXECUTION_KINDS,
                plan = Self::PLAN_TOOL_PAYLOAD_SQL,
            ),
            None => Self::ACTIVITY_EVENT_KIND_FILTER.to_owned(),
        }
    }

    pub fn latest_plan_event(
        &self,
        task_ref: &str,
        execution_ref: &str,
    ) -> Result<Option<EventRow>> {
        let connection = self.lock()?;
        let is_managed: bool = connection
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM tasks WHERE task_ref = ?1)",
                params![task_ref],
                |r| r.get(0),
            )
            .unwrap_or(false);
        let table = if is_managed {
            "events"
        } else {
            "external_events"
        };
        let mut statement = db(connection.prepare(&format!(
            "SELECT {EVENT_COLUMNS} FROM {table} \
             WHERE task_ref = ?1 AND execution_ref = ?2 AND {} \
             ORDER BY seq DESC",
            Self::PLAN_TOOL_PAYLOAD_SQL
        )))?;
        let mut rows = db(statement.query(params![task_ref, execution_ref]))?;
        while let Some(row) = db(rows.next())? {
            let event = db(model::event_from_row(row))?;
            if crate::engine::projection::is_plan_event(&event.kind, &event.payload) {
                return Ok(Some(event));
            }
        }
        Ok(None)
    }

    pub fn activity_after(
        &self,
        task_ref: &str,
        execution_ref: &str,
        after_seq: i64,
        limit: usize,
    ) -> Result<(Vec<EventRow>, bool)> {
        self.activity_after_opts(task_ref, execution_ref, after_seq, limit, false)
    }

    pub fn activity_after_opts(
        &self,
        task_ref: &str,
        execution_ref: &str,
        after_seq: i64,
        limit: usize,
        compact: bool,
    ) -> Result<(Vec<EventRow>, bool)> {
        let limit = limit.clamp(1, crate::engine::projection::MAX_ACTIVITY_PAGE);
        let (managed, is_managed_task) = {
            let connection = self.lock()?;
            let exists: bool = connection
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM tasks WHERE task_ref = ?1)",
                    params![task_ref],
                    |r| r.get(0),
                )
                .unwrap_or(false);
            if !exists {
                ((Vec::new(), false), false)
            } else {
                let cutoff = compact.then(|| {
                    Self::managed_ephemeral_cutoff_seq(&connection, task_ref, execution_ref)
                });
                let filter = Self::activity_filter_clause(cutoff);
                let mut statement = db(connection.prepare(&format!(
                    "SELECT {EVENT_COLUMNS} FROM events WHERE task_ref = ?1 AND execution_ref = ?2 AND seq > ?3 AND {filter} ORDER BY seq ASC LIMIT ?4"
                )))?;
                let rows = db(statement.query_map(
                    params![task_ref, execution_ref, after_seq, (limit + 1) as i64],
                    model::event_from_row,
                ))?;
                let mut events = rows
                    .collect::<rusqlite::Result<Vec<_>>>()
                    .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
                let has_more = events.len() > limit;
                events.truncate(limit);
                ((events, has_more), true)
            }
        };
        if !is_managed_task {
            return self.external_activity(
                task_ref,
                execution_ref,
                ActivityQuery::After(after_seq),
                limit,
                compact,
            );
        }
        Ok(managed)
    }

    pub fn activity_before(
        &self,
        task_ref: &str,
        execution_ref: &str,
        before_seq: i64,
        limit: usize,
    ) -> Result<(Vec<EventRow>, bool)> {
        self.activity_before_opts(task_ref, execution_ref, before_seq, limit, false)
    }

    pub fn activity_before_opts(
        &self,
        task_ref: &str,
        execution_ref: &str,
        before_seq: i64,
        limit: usize,
        compact: bool,
    ) -> Result<(Vec<EventRow>, bool)> {
        let limit = limit.clamp(1, crate::engine::projection::MAX_ACTIVITY_PAGE);
        let (managed, is_managed_task) = {
            let connection = self.lock()?;
            let exists: bool = connection
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM tasks WHERE task_ref = ?1)",
                    params![task_ref],
                    |r| r.get(0),
                )
                .unwrap_or(false);
            if !exists {
                ((Vec::new(), false), false)
            } else {
                let cutoff = compact.then(|| {
                    Self::managed_ephemeral_cutoff_seq(&connection, task_ref, execution_ref)
                });
                let filter = Self::activity_filter_clause(cutoff);
                let mut statement = db(connection.prepare(&format!(
                    "SELECT {EVENT_COLUMNS} FROM events WHERE task_ref = ?1 AND execution_ref = ?2 AND seq < ?3 AND {filter} ORDER BY seq DESC LIMIT ?4"
                )))?;
                let rows = db(statement.query_map(
                    params![task_ref, execution_ref, before_seq, (limit + 1) as i64],
                    model::event_from_row,
                ))?;
                let mut events = rows
                    .collect::<rusqlite::Result<Vec<_>>>()
                    .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
                let has_more = events.len() > limit;
                events.truncate(limit);
                events.reverse();
                ((events, has_more), true)
            }
        };
        if !is_managed_task {
            return self.external_activity(
                task_ref,
                execution_ref,
                ActivityQuery::Before(before_seq),
                limit,
                compact,
            );
        }
        Ok(managed)
    }

    pub fn activity_latest(
        &self,
        task_ref: &str,
        execution_ref: &str,
        limit: usize,
    ) -> Result<(Vec<EventRow>, bool)> {
        self.activity_latest_opts(task_ref, execution_ref, limit, false)
    }

    pub fn activity_latest_opts(
        &self,
        task_ref: &str,
        execution_ref: &str,
        limit: usize,
        compact: bool,
    ) -> Result<(Vec<EventRow>, bool)> {
        let limit = limit.clamp(1, crate::engine::projection::MAX_ACTIVITY_PAGE);
        let (managed, is_managed_task) = {
            let connection = self.lock()?;
            let exists: bool = connection
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM tasks WHERE task_ref = ?1)",
                    params![task_ref],
                    |r| r.get(0),
                )
                .unwrap_or(false);
            if !exists {
                ((Vec::new(), false), false)
            } else {
                let cutoff = compact.then(|| {
                    Self::managed_ephemeral_cutoff_seq(&connection, task_ref, execution_ref)
                });
                let filter = Self::activity_filter_clause(cutoff);
                let mut statement = db(connection.prepare(&format!(
                    "SELECT {EVENT_COLUMNS} FROM events WHERE task_ref = ?1 AND execution_ref = ?2 AND {filter} ORDER BY seq DESC LIMIT ?3"
                )))?;
                let rows = db(statement.query_map(
                    params![task_ref, execution_ref, (limit + 1) as i64],
                    model::event_from_row,
                ))?;
                let mut events = rows
                    .collect::<rusqlite::Result<Vec<_>>>()
                    .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
                let has_more = events.len() > limit;
                events.truncate(limit);
                events.reverse();
                ((events, has_more), true)
            }
        };
        if !is_managed_task {
            return self.external_activity(
                task_ref,
                execution_ref,
                ActivityQuery::Latest,
                limit,
                compact,
            );
        }
        Ok(managed)
    }

    fn external_activity(
        &self,
        task_ref: &str,
        execution_ref: &str,
        query: ActivityQuery,
        limit: usize,
        compact: bool,
    ) -> Result<(Vec<EventRow>, bool)> {
        let (sql, reverse) = match query {
            ActivityQuery::After(_) => (
                "SELECT {EVENT_COLUMNS} FROM external_events WHERE task_ref = ?1 AND execution_ref = ?2 AND seq > ?3 AND {FILTER} ORDER BY seq ASC LIMIT ?4",
                false,
            ),
            ActivityQuery::Before(_) => (
                "SELECT {EVENT_COLUMNS} FROM external_events WHERE task_ref = ?1 AND execution_ref = ?2 AND seq < ?3 AND {FILTER} ORDER BY seq DESC LIMIT ?4",
                true,
            ),
            ActivityQuery::Latest => (
                "SELECT {EVENT_COLUMNS} FROM external_events WHERE task_ref = ?1 AND execution_ref = ?2 AND {FILTER} ORDER BY seq DESC LIMIT ?4",
                true,
            ),
        };
        let connection = self.lock()?;
        let cutoff = compact
            .then(|| Self::external_ephemeral_cutoff_seq(&connection, task_ref, execution_ref));
        let filter = Self::activity_filter_clause(cutoff);
        let rendered_sql = sql
            .replace("{EVENT_COLUMNS}", EVENT_COLUMNS)
            .replace("{FILTER}", &filter);
        let mut statement = db(connection.prepare(&rendered_sql))?;
        let rows = match query {
            ActivityQuery::Latest => db(statement.query_map(
                params![task_ref, execution_ref, 0i64, (limit + 1) as i64],
                model::event_from_row,
            ))?,
            ActivityQuery::After(seq) | ActivityQuery::Before(seq) => db(statement.query_map(
                params![task_ref, execution_ref, seq, (limit + 1) as i64],
                model::event_from_row,
            ))?,
        };
        let mut events = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        let has_more = events.len() > limit;
        events.truncate(limit);
        if reverse {
            events.reverse();
        }
        Ok((events, has_more))
    }

    pub fn list_queued(&self, limit: usize) -> Result<Vec<TaskRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {TASK_COLUMNS} FROM tasks WHERE state = 'QUEUED' \
             ORDER BY priority DESC, created_at ASC, rowid ASC LIMIT ?1"
        )))?;
        let rows = db(statement.query_map(params![limit as i64], model::task_from_row))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    pub fn list_tasks(&self, kind: &str, limit: usize, offset: usize) -> Result<Vec<TaskRow>> {
        let filter = match kind {
            "active" => "state IN ('QUEUED','RUNNING')",
            "recent" => "state IN ('COMPLETED','FAILED','CANCELLED')",
            _ => "1 = 1",
        };
        let limit = limit.clamp(1, 200);
        let mut tasks = Vec::new();
        // External sessions lead the first page ordered by their own progress
        // clock. Pagination past offset zero keeps the existing managed-only
        // query so the client's offset contract is unchanged.
        if offset == 0 {
            tasks.extend(self.list_external_tasks(kind, limit.min(EXTERNAL_LIST_LIMIT))?);
        }
        let remaining = limit.saturating_sub(tasks.len());
        if remaining == 0 {
            return Ok(tasks);
        }
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {TASK_COLUMNS} FROM tasks WHERE {filter} \
             ORDER BY created_at DESC, task_ref DESC LIMIT ?1 OFFSET ?2"
        )))?;
        let rows = db(statement.query_map(
            params![remaining as i64, offset as i64],
            model::task_from_row,
        ))?;
        tasks.extend(
            rows.collect::<rusqlite::Result<Vec<_>>>()
                .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?,
        );
        Ok(tasks)
    }

    /// Every server-side archive, newest first. The table is independent of the
    /// task state machine so a restored client never mutates task/executions.
    pub fn list_archived_tasks(&self) -> Result<Vec<ArchivedTaskRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(
            "SELECT task_ref, execution_ref, title, archived_at FROM archived_tasks \
             ORDER BY archived_at DESC, task_ref ASC",
        ))?;
        let rows = db(statement.query_map([], |row| {
            Ok(ArchivedTaskRow {
                task_ref: row.get(0)?,
                execution_ref: row.get(1)?,
                title: row.get(2)?,
                archived_at: row.get(3)?,
            })
        }))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// Idempotent archive upsert for one or many entries. `INSERT OR REPLACE`
    /// keeps `task_ref` the primary identity so repeated client syncs converge.
    pub fn archive_tasks(&self, entries: &[ArchiveWrite]) -> Result<()> {
        if entries.is_empty() {
            return Ok(());
        }
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        for entry in entries {
            db(transaction.execute(
                "INSERT OR REPLACE INTO archived_tasks \
                 (task_ref, execution_ref, title, archived_at) VALUES (?1, ?2, ?3, ?4)",
                params![
                    entry.task_ref,
                    entry.execution_ref,
                    entry.title,
                    entry.archived_at.clone().unwrap_or_else(|| now.clone()),
                ],
            ))?;
        }
        db(transaction.commit())?;
        Ok(())
    }

    /// Remove one archive. Returns whether a row existed; a repeated delete is
    /// idempotent and still reports success at the HTTP layer.
    pub fn unarchive_task(&self, task_ref: &str) -> Result<bool> {
        let connection = self.lock()?;
        let removed = db(connection.execute(
            "DELETE FROM archived_tasks WHERE task_ref = ?1",
            params![task_ref],
        ))?;
        Ok(removed > 0)
    }

    fn list_external_tasks(&self, kind: &str, limit: usize) -> Result<Vec<TaskRow>> {
        // `IDLE` means the process is alive but waiting for the next prompt. It
        // no longer belongs in Active (only agents actually working do), and it
        // is projected into Recent as COMPLETED without writing a result.
        let (filter, select) = match kind {
            "active" => (
                "state IN ('RUNNING') AND stage <> 'IDLE'",
                EXTERNAL_TASK_SELECT,
            ),
            "recent" => (
                "state IN ('COMPLETED','FAILED','CANCELLED') OR stage = 'IDLE'",
                EXTERNAL_RECENT_TASK_SELECT,
            ),
            _ => ("1 = 1", EXTERNAL_TASK_SELECT),
        };
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {select} FROM external_sessions \
             WHERE ({filter}) \
               AND NOT EXISTS ( \
                 SELECT 1 FROM executions e \
                 WHERE e.provider = external_sessions.provider \
                   AND e.provider_handle IS NOT NULL \
                   AND LOWER(e.provider_handle) = LOWER(external_sessions.session_identity) \
               ) \
             ORDER BY COALESCE(last_progress_at, started_at) DESC, task_ref DESC LIMIT ?1"
        )))?;
        let rows =
            db(statement.query_map(params![limit as i64, &self.host], model::task_from_row))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// Insert or refresh an externally observed session. Only `external_*`
    /// tables are touched. A live session keeps its current stage (IDLE stays
    /// IDLE); a resumed session restarts as RUNNING.
    pub fn upsert_external_session(
        &self,
        write: &ExternalSessionWrite,
    ) -> Result<ExternalSessionRow> {
        let (task_ref, execution_ref) =
            model::external_refs(&write.provider, &write.session_identity);
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        db(transaction.execute(
            "INSERT INTO external_sessions (task_ref, execution_ref, provider, \
             session_identity, project, workspace, title, tmux_session, tty, pid, \
             pid_start_ticks, boot_id, transcript_path, transcript_offset, state, stage, \
             started_at, last_progress_at, completed_at, result_status, result_text, \
             result_written, error_code, created_at, updated_at) \
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,0,'RUNNING','RUNNING',\
             ?14,?14,NULL,NULL,NULL,0,NULL,?15,?15) \
             ON CONFLICT(provider, session_identity) DO UPDATE SET \
             execution_ref = excluded.execution_ref, project = excluded.project, \
             workspace = excluded.workspace, title = excluded.title, \
             tmux_session = excluded.tmux_session, tty = excluded.tty, pid = excluded.pid, \
             pid_start_ticks = excluded.pid_start_ticks, boot_id = excluded.boot_id, \
             transcript_path = excluded.transcript_path, \
             stage = CASE WHEN external_sessions.state = 'RUNNING' \
               THEN external_sessions.stage ELSE 'RUNNING' END, \
             state = 'RUNNING', completed_at = NULL, \
             result_status = CASE WHEN external_sessions.state = 'RUNNING' \
               THEN external_sessions.result_status ELSE NULL END, \
             result_written = CASE WHEN external_sessions.state = 'RUNNING' \
               THEN external_sessions.result_written ELSE 0 END, \
             updated_at = excluded.updated_at",
            params![
                task_ref,
                execution_ref,
                write.provider,
                write.session_identity,
                write.project,
                write.workspace,
                write.title,
                write.tmux_session,
                write.tty,
                write.pid,
                write.pid_start_ticks,
                write.boot_id,
                write.transcript_path,
                write.started_at,
                now,
            ],
        ))?;
        db(transaction.execute(
            "INSERT INTO external_executions (execution_ref, task_ref, attempt, provider, \
             provider_handle, connection_generation, state, pid, started_at, \
             execution_mode, tmux_session) \
             VALUES (?1,?2,1,?3,?4,1,'RUNNING',?5,?6,'external',?7) \
             ON CONFLICT(task_ref, attempt) DO UPDATE SET provider = excluded.provider, \
             provider_handle = excluded.provider_handle, state = 'RUNNING', \
             pid = excluded.pid, \
             started_at = COALESCE(external_executions.started_at, excluded.started_at), \
             completed_at = NULL, exit_code = NULL, error_code = NULL, \
             tmux_session = excluded.tmux_session",
            params![
                execution_ref,
                task_ref,
                write.provider,
                write.session_identity,
                write.pid,
                write.started_at,
                write.tmux_session,
            ],
        ))?;
        let row = db(transaction.query_row(
            &format!(
                "SELECT {EXTERNAL_SESSION_COLUMNS} FROM external_sessions WHERE task_ref = ?1"
            ),
            params![task_ref],
            external_session_from_row,
        ))?;
        db(transaction.commit())?;
        Ok(row)
    }

    pub fn external_session(&self, task_ref: &str) -> Result<Option<ExternalSessionRow>> {
        let connection = self.lock()?;
        db(connection
            .query_row(
                &format!(
                    "SELECT {EXTERNAL_SESSION_COLUMNS} FROM external_sessions WHERE task_ref = ?1"
                ),
                params![task_ref],
                external_session_from_row,
            )
            .optional())
    }

    pub fn list_external_sessions(&self) -> Result<Vec<ExternalSessionRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {EXTERNAL_SESSION_COLUMNS} FROM external_sessions ORDER BY task_ref"
        )))?;
        let rows = db(statement.query_map([], external_session_from_row))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// PIDs of managed executions that currently own a provider process. The
    /// observer excludes these so an engine-launched session can never be
    /// mistaken for an external one.
    pub fn active_execution_pids(&self) -> Result<HashSet<i64>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(
            "SELECT pid FROM executions WHERE state IN ('STARTING','RUNNING') \
             AND pid IS NOT NULL",
        ))?;
        let rows = db(statement.query_map([], |row| row.get::<_, i64>(0)))?;
        rows.collect::<rusqlite::Result<HashSet<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// Workspaces and worktree paths currently occupied by `RUNNING` / `QUEUED`
    /// tasks or non-terminal Campaigns so Repo Steward never disturbs active work.
    pub fn active_worktree_paths(&self) -> Result<HashSet<PathBuf>> {
        let connection = self.lock()?;
        let mut out = HashSet::new();
        {
            let mut stmt = db(connection.prepare(
                "SELECT workspace, worktree_path FROM tasks WHERE state IN ('RUNNING','QUEUED')",
            ))?;
            let rows = db(stmt.query_map([], |row| {
                Ok((
                    row.get::<_, Option<String>>(0)?,
                    row.get::<_, Option<String>>(1)?,
                ))
            }))?;
            for (ws, wt) in rows.flatten() {
                for raw in [ws, wt].into_iter().flatten() {
                    if raw.trim().is_empty() {
                        continue;
                    }
                    let p = PathBuf::from(raw);
                    if let Ok(canon) = fs::canonicalize(&p) {
                        out.insert(canon);
                    }
                    out.insert(p);
                }
            }
        }
        {
            let mut stmt = db(connection.prepare(
                "SELECT DISTINCT r.worktree_path FROM campaign_rounds r \
                 JOIN campaigns c ON c.campaign_ref = r.campaign_ref \
                 WHERE r.worktree_path IS NOT NULL AND r.worktree_path <> '' \
                   AND c.state NOT IN ('PROMOTED','STOPPED_NOGO','CANCELLED','FAILED')",
            ))?;
            let rows = db(stmt.query_map([], |row| row.get::<_, String>(0)))?;
            for raw in rows.flatten() {
                let p = PathBuf::from(raw);
                if let Ok(canon) = fs::canonicalize(&p) {
                    out.insert(canon);
                }
                out.insert(p);
            }
        }
        Ok(out)
    }

    /// `(provider, lowercase provider_handle)` pairs already owned by managed
    /// executions so the external observer never creates duplicate rows for
    /// managed stdio or tmux sessions.
    pub fn managed_provider_handles(&self) -> Result<HashSet<(String, String)>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(
            "SELECT provider, LOWER(provider_handle) FROM executions \
             WHERE provider_handle IS NOT NULL AND provider_handle <> ''",
        ))?;
        let rows = db(statement.query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        }))?;
        rows.collect::<rusqlite::Result<HashSet<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// Append transcript-derived events, advance the byte offset and apply
    /// retention. Never inserts into `events`.
    pub fn record_external_poll(
        &self,
        task_ref: &str,
        execution_ref: &str,
        events: &[ExternalEventWrite],
        offset: u64,
        stage: &str,
        last_text: Option<&str>,
        grew: bool,
    ) -> Result<usize> {
        let now = model::now();
        let cutoff = chrono::DateTime::<chrono::Utc>::from(
            std::time::SystemTime::now()
                - std::time::Duration::from_secs((EXTERNAL_EVENT_RETENTION_DAYS as u64) * 86_400),
        )
        .to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let mut inserted = 0usize;
        for event in events {
            let (encoded, bytes) = model::bounded_payload(&event.payload, EVENT_PAYLOAD_LIMIT);
            inserted += db(transaction.execute(
                "INSERT OR IGNORE INTO external_events (task_ref, execution_ref, kind, \
                 correlation, occurred_at, recorded_at, payload, payload_bytes, event_key) \
                 VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)",
                params![
                    task_ref,
                    execution_ref,
                    event.kind,
                    event.correlation,
                    event.occurred_at,
                    now,
                    encoded,
                    bytes,
                    event.event_key,
                ],
            ))?;
        }
        db(transaction.execute(
            "UPDATE external_sessions SET transcript_offset = ?1, stage = ?2, state = 'RUNNING', \
             updated_at = ?3, completed_at = NULL, \
             last_progress_at = CASE WHEN ?4 THEN ?3 ELSE last_progress_at END, \
             result_text = COALESCE(?5, result_text) WHERE task_ref = ?6",
            params![offset as i64, stage, now, grew, last_text, task_ref],
        ))?;
        db(transaction.execute(
            "UPDATE external_executions SET state = 'RUNNING', \
             started_at = COALESCE(started_at, ?1), completed_at = NULL \
             WHERE execution_ref = ?2",
            params![now, execution_ref],
        ))?;
        db(transaction.execute(
            "DELETE FROM external_events WHERE recorded_at < ?1",
            params![cutoff],
        ))?;
        db(transaction.execute(
            "DELETE FROM external_events WHERE task_ref = ?1 AND seq NOT IN \
             (SELECT seq FROM external_events WHERE task_ref = ?1 \
              ORDER BY seq DESC LIMIT ?2)",
            params![task_ref, EXTERNAL_EVENT_PER_SESSION as i64],
        ))?;
        db(transaction.commit())?;
        Ok(inserted)
    }

    /// Complete an external session after its process exits. Writes exactly one
    /// `provider.result`; the status is `CANCELLED` when the newest turn was
    /// aborted and `COMPLETED` otherwise. It never fabricates `PASS` and never
    /// runs while the process is alive.
    pub fn complete_external_session(
        &self,
        task_ref: &str,
        result_text: Option<&str>,
    ) -> Result<bool> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let row: Option<(String, String, i64, Option<String>, String)> = db(transaction
            .query_row(
                "SELECT state, execution_ref, result_written, result_text, stage \
                 FROM external_sessions WHERE task_ref = ?1",
                params![task_ref],
                |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                    ))
                },
            )
            .optional())?;
        let Some((state, execution_ref, result_written, existing_text, stage)) = row else {
            db(transaction.commit())?;
            return Ok(false);
        };
        if state != "RUNNING" || result_written != 0 {
            db(transaction.commit())?;
            return Ok(false);
        }
        let status = if stage == "CANCELLED" {
            "CANCELLED"
        } else {
            "COMPLETED"
        };
        let text = result_text.map(str::to_owned).or(existing_text);
        db(transaction.execute(
            "UPDATE external_sessions SET state = ?1, stage = ?1, \
             completed_at = ?2, updated_at = ?2, last_progress_at = ?2, \
             result_status = ?1, result_text = ?3, result_written = 1 \
             WHERE task_ref = ?4 AND result_written = 0",
            params![status, now, text, task_ref],
        ))?;
        db(transaction.execute(
            "UPDATE external_executions SET state = ?1, completed_at = ?2 \
             WHERE execution_ref = ?3",
            params![status, now, execution_ref],
        ))?;
        let payload = json!({
            "source": "external",
            "result_status": status,
            "text": text.clone().unwrap_or_default(),
        });
        let (encoded, bytes) = model::bounded_payload(&payload, EVENT_PAYLOAD_LIMIT);
        let event_key = format!("{execution_ref}:complete");
        db(transaction.execute(
            "INSERT OR IGNORE INTO external_events (task_ref, execution_ref, kind, \
             correlation, occurred_at, recorded_at, payload, payload_bytes, event_key) \
             VALUES (?1,?2,'provider.result','exact',?3,?3,?4,?5,?6)",
            params![task_ref, execution_ref, now, encoded, bytes, event_key],
        ))?;
        db(transaction.commit())?;
        Ok(true)
    }

    pub fn count_running(&self) -> Result<usize> {
        let connection = self.lock()?;
        let count: i64 = db(connection.query_row(
            "SELECT COUNT(*) FROM tasks WHERE state = 'RUNNING'",
            [],
            |row| row.get(0),
        ))?;
        Ok(count as usize)
    }

    /// Workspaces currently occupied by writable `RUNNING` tasks.
    /// Read-only tasks are exempt from exclusive workspace locking.
    pub fn running_workspaces(&self) -> Result<HashSet<String>> {
        let tasks = {
            let connection = self.lock()?;
            let mut statement = db(connection.prepare(&format!(
                "SELECT {TASK_COLUMNS} FROM tasks WHERE state = 'RUNNING'"
            )))?;
            let rows = db(statement.query_map([], model::task_from_row))?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
                .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?
        };
        let workspaces = tasks
            .into_iter()
            .filter(|task| !crate::engine::tmux_runner::is_read_only_task(Some(self), task))
            .map(|task| task.workspace)
            .collect();
        Ok(workspaces)
    }

    /// Bind an allocated Git worktree to a `QUEUED` task before execution.
    pub fn apply_task_worktree(
        &self,
        task_ref: &str,
        worktree_path: &str,
        worktree_branch: &str,
        source_workspace: &str,
    ) -> Result<bool> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let changed = db(transaction.execute(
            "UPDATE tasks SET workspace = ?1, source_workspace = ?2, worktree_path = ?1, \
             worktree_branch = ?3, updated_at = ?4 WHERE task_ref = ?5 AND state = 'QUEUED'",
            params![
                worktree_path,
                source_workspace,
                worktree_branch,
                now,
                task_ref
            ],
        ))?;
        if changed > 0 {
            insert_event(
                &transaction,
                task_ref,
                None,
                "task.worktree_isolated",
                "exact",
                Some(&now),
                &json!({
                    "worktree_path": worktree_path,
                    "worktree_branch": worktree_branch,
                    "source_workspace": source_workspace,
                }),
            )?;
        }
        db(transaction.commit())?;
        Ok(changed > 0)
    }

    fn record_isolation_completion_footer(
        &self,
        task_ref: &str,
        final_state: &str,
        converge: Option<&crate::engine::repo_steward::ConvergeOutcome>,
    ) {
        let Ok(Some(task)) = self.get_task(task_ref) else {
            return;
        };
        let read_only = crate::engine::tmux_runner::is_read_only_task(Some(self), &task);
        let isolated = task.is_worktree_isolated();
        let convergence_label = converge.map(|outcome| {
            crate::engine::repo_steward::describe_convergence_action(
                &outcome.task_worktree_action,
                outcome.archive_dir.as_deref(),
            )
        });
        let summary_line = if isolated {
            let branch = task.worktree_branch.as_deref().unwrap_or("-");
            let wt = task.worktree_path.as_deref().unwrap_or(&task.workspace);
            let origin = task.source_workspace.as_deref().unwrap_or("-");
            let conv = convergence_label.as_deref().unwrap_or("已记录隔离状态");
            format!(
                "[Workspace Isolation] 已启用 Git Worktree 隔离 | branch: {branch} | worktree: {wt} | origin: {origin} | convergence: {conv}"
            )
        } else if read_only {
            format!(
                "[Workspace Isolation] 只读免锁模式（未隔离工作区，禁止写入） | workspace: {}",
                task.workspace
            )
        } else {
            format!(
                "[Workspace Isolation] 未启用隔离（共享主工作区） | workspace: {}",
                task.workspace
            )
        };
        let existing = task.result_text.unwrap_or_default();
        let updated_text = if existing.contains("[Workspace Isolation]") {
            existing
        } else if existing.trim().is_empty() {
            summary_line.clone()
        } else {
            format!("{}\n\n---\n{summary_line}", existing.trim_end())
        };
        let now = model::now();
        if let Ok(mut connection) = self.lock()
            && let Ok(transaction) =
                connection.transaction_with_behavior(TransactionBehavior::Immediate)
        {
            let _ = transaction.execute(
                "UPDATE tasks SET result_text = ?1, updated_at = ?2 WHERE task_ref = ?3",
                params![updated_text, now, task_ref],
            );
            let _ = insert_event(
                &transaction,
                task_ref,
                None,
                "task.isolation_report",
                "exact",
                Some(&now),
                &json!({
                    "final_state": final_state,
                    "isolated": isolated,
                    "mode": if isolated { "worktree" } else if read_only { "read_only" } else { "shared" },
                    "requested_mode": task.isolation_mode,
                    "workspace": task.workspace,
                    "source_workspace": task.source_workspace,
                    "worktree_path": task.worktree_path,
                    "worktree_branch": task.worktree_branch,
                    "convergence_action": converge.map(|c| c.task_worktree_action.as_str()),
                    "convergence_label": convergence_label,
                    "summary": summary_line,
                }),
            );
            let _ = transaction.commit();
        }
    }

    pub fn count_queued(&self) -> Result<usize> {
        let connection = self.lock()?;
        let count: i64 = db(connection.query_row(
            "SELECT COUNT(*) FROM tasks WHERE state = 'QUEUED'",
            [],
            |row| row.get(0),
        ))?;
        Ok(count as usize)
    }

    pub fn active_task_count(&self) -> Result<usize> {
        let connection = self.lock()?;
        let count: i64 = db(connection.query_row(
            "SELECT COUNT(*) FROM tasks WHERE state IN ('QUEUED', 'RUNNING')",
            [],
            |row| row.get(0),
        ))?;
        Ok(count as usize)
    }

    pub fn last_activity_timestamp(&self) -> Result<Option<String>> {
        let connection = self.lock()?;
        let ts: Option<String> = db(connection.query_row(
            "SELECT MAX(COALESCE(last_progress_at, completed_at, started_at, updated_at, created_at)) FROM tasks",
            [],
            |row| row.get(0),
        ))?;
        Ok(ts)
    }

    /// Workspaces ordered by their newest task update. Used by the read-only
    /// engine status tool so an orchestrator can pick a free workspace without
    /// listing every task.
    pub fn recent_workspaces(&self, limit: usize) -> Result<Vec<String>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(
            "SELECT workspace FROM tasks GROUP BY workspace \
             ORDER BY MAX(updated_at) DESC LIMIT ?1",
        ))?;
        let rows = db(
            statement.query_map(params![limit.clamp(1, 50) as i64], |row| {
                row.get::<_, String>(0)
            }),
        )?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// Follow any active (`QUEUED`/`RUNNING`) `continue_session` children from
    /// `start_ref` so sequential mid-flight follow-ups form a linear FIFO chain.
    pub fn resolve_continue_chain_tail(&self, start_ref: &str) -> Result<String> {
        let connection = self.lock()?;
        let exists: bool = db(connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM tasks WHERE task_ref = ?1)",
            params![start_ref],
            |row| row.get(0),
        ))?;
        if !exists {
            return Err("PARENT_TASK_NOT_FOUND".into());
        }
        let mut current = start_ref.to_owned();
        let mut visited = HashSet::new();
        visited.insert(current.clone());
        for _ in 0..32 {
            let next: Option<String> = db(connection
                .query_row(
                    "SELECT task_ref FROM tasks \
                     WHERE parent_task_id = ?1 AND continue_session <> 0 \
                       AND state IN ('QUEUED','RUNNING') \
                     ORDER BY created_at DESC, rowid DESC LIMIT 1",
                    params![current],
                    |row| row.get(0),
                )
                .optional())?;
            match next {
                Some(child) if visited.insert(child.clone()) => current = child,
                _ => break,
            }
        }
        Ok(current)
    }

    /// True when `task` is a `continue_session` follow-up whose parent turn has
    /// not reached a terminal state yet.
    pub fn parent_turn_blocking(&self, task: &TaskRow) -> Result<bool> {
        if !task.continue_session {
            return Ok(false);
        }
        let Some(parent_ref) = task.parent_task_id.as_deref() else {
            return Ok(false);
        };
        let connection = self.lock()?;
        let parent_state: Option<String> = db(connection
            .query_row(
                "SELECT state FROM tasks WHERE task_ref = ?1",
                params![parent_ref],
                |row| row.get(0),
            )
            .optional())?;
        Ok(parent_state.is_some_and(|st| !model::terminal(&st)))
    }

    /// Atomically move one QUEUED task to RUNNING and create its execution.
    pub fn claim(&self, task_ref: &str, execution_ref: &str) -> Result<bool> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        type ClaimSeed = (
            String,
            String,
            String,
            bool,
            Option<String>,
            Option<String>,
            Option<String>,
            Option<String>,
        );
        let seed: Option<ClaimSeed> = db(transaction
            .query_row(
                "SELECT provider, workspace, execution_mode, continue_session <> 0, \
                 parent_task_id, parent_session_id, tmux_session, tmux_tag \
                 FROM tasks WHERE task_ref = ?1 AND state = 'QUEUED'",
                params![task_ref],
                |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                        row.get(5)?,
                        row.get(6)?,
                        row.get(7)?,
                    ))
                },
            )
            .optional())?;
        let Some((
            provider,
            workspace,
            execution_mode,
            continue_session,
            parent_task_id,
            existing_parent_session,
            existing_tmux_session,
            tmux_tag,
        )) = seed
        else {
            db(transaction.rollback())?;
            return Ok(false);
        };

        if continue_session && let Some(ref direct_parent) = parent_task_id {
            let parent_state: Option<String> = db(transaction
                .query_row(
                    "SELECT state FROM tasks WHERE task_ref = ?1",
                    params![direct_parent],
                    |row| row.get(0),
                )
                .optional())?;
            if parent_state
                .as_deref()
                .is_some_and(|st| !model::terminal(st))
            {
                db(transaction.rollback())?;
                return Ok(false);
            }
        }

        let mut resolved_parent_session = existing_parent_session
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty());
        let mut resolved_tmux_session = existing_tmux_session
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty());

        if continue_session
            && (resolved_parent_session.is_none()
                || (execution_mode == model::MODE_TMUX && resolved_tmux_session.is_none()))
        {
            let mut cursor = parent_task_id.clone();
            let mut visited = HashSet::new();
            for _ in 0..16 {
                let Some(anc_ref) = cursor else { break };
                if !visited.insert(anc_ref.clone()) {
                    break;
                }
                if resolved_parent_session.is_none() {
                    resolved_parent_session =
                        native_session_id_in_conn(&transaction, &provider, &anc_ref)?;
                }
                let anc_row: Option<(String, Option<String>, Option<String>, bool)> =
                    db(transaction
                        .query_row(
                            "SELECT workspace, tmux_session, parent_task_id, continue_session <> 0 \
                             FROM tasks WHERE task_ref = ?1",
                            params![anc_ref],
                            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
                        )
                        .optional())?;
                let Some((anc_ws, anc_tmux, next_parent, anc_cont)) = anc_row else {
                    break;
                };
                if execution_mode == model::MODE_TMUX
                    && resolved_tmux_session.is_none()
                    && tmux_tag.is_none()
                    && anc_ws == workspace
                    && let Some(candidate) = anc_tmux.filter(|s| !s.trim().is_empty())
                {
                    let busy_count: i64 = db(transaction.query_row(
                        "SELECT COUNT(*) FROM tasks \
                         WHERE tmux_session = ?1 \
                           AND state NOT IN ('COMPLETED','FAILED','CANCELLED') \
                           AND task_ref <> ?2",
                        params![candidate, task_ref],
                        |row| row.get(0),
                    ))?;
                    if busy_count == 0 {
                        resolved_tmux_session = Some(candidate);
                    }
                }
                if resolved_parent_session.is_some()
                    && (execution_mode != model::MODE_TMUX || resolved_tmux_session.is_some())
                {
                    break;
                }
                cursor = if anc_cont { next_parent } else { None };
            }
        }
        if execution_mode == model::MODE_TMUX && resolved_tmux_session.is_none() {
            resolved_tmux_session = Some(tmux::session_name(task_ref, tmux_tag.as_deref())?);
        }

        let changed = db(transaction.execute(
            "UPDATE tasks SET state = 'RUNNING', stage = 'STARTING', queue_reason = NULL, \
             parent_session_id = ?3, tmux_session = ?4, updated_at = ?1, \
             last_progress_at = ?1 WHERE task_ref = ?2 AND state = 'QUEUED'",
            params![
                now,
                task_ref,
                resolved_parent_session,
                resolved_tmux_session
            ],
        ))?;
        if changed == 0 {
            db(transaction.rollback())?;
            return Ok(false);
        }
        db(transaction.execute(
            "INSERT INTO executions (execution_ref, task_ref, attempt, provider, \
             connection_generation, state, started_at, execution_mode, tmux_session) \
             SELECT ?1, task_ref, \
               COALESCE((SELECT MAX(attempt) FROM executions WHERE task_ref = ?3), 0) + 1, \
               provider, 1, 'STARTING', ?2, execution_mode, tmux_session \
             FROM tasks WHERE task_ref = ?3",
            params![execution_ref, now, task_ref],
        ))?;
        insert_event(
            &transaction,
            task_ref,
            Some(execution_ref),
            "task.started",
            "unknown",
            Some(&now),
            &json!({}),
        )?;
        db(transaction.commit())?;
        Ok(true)
    }

    /// Atomically close a zero-side-effect failed startup attempt and open the
    /// next attempt (`attempt + 1`) under the same RUNNING task without
    /// releasing the workspace slot.
    pub fn begin_retry_execution(
        &self,
        task_ref: &str,
        failed_execution_ref: &str,
        next_execution_ref: &str,
        error_code: &str,
    ) -> Result<i64> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        db(transaction.execute(
            "UPDATE executions SET state = 'FAILED', completed_at = ?1, error_code = ?2 \
             WHERE execution_ref = ?3",
            params![now, error_code, failed_execution_ref],
        ))?;
        let next_attempt: i64 = db(transaction.query_row(
            "SELECT COALESCE(MAX(attempt), 0) + 1 FROM executions WHERE task_ref = ?1",
            params![task_ref],
            |row| row.get(0),
        ))?;
        db(transaction.execute(
            "INSERT INTO executions (execution_ref, task_ref, attempt, provider, \
             connection_generation, state, started_at, execution_mode, tmux_session) \
             SELECT ?1, task_ref, ?2, provider, 1, 'STARTING', ?3, execution_mode, tmux_session \
             FROM tasks WHERE task_ref = ?4",
            params![next_execution_ref, next_attempt, now, task_ref],
        ))?;
        db(transaction.execute(
            "UPDATE tasks SET state = 'RUNNING', stage = 'STARTING', updated_at = ?1, \
             last_progress_at = ?1, error_code = NULL, error_message = NULL \
             WHERE task_ref = ?2",
            params![now, task_ref],
        ))?;
        insert_event(
            &transaction,
            task_ref,
            Some(next_execution_ref),
            "provider.tmux.start_retry",
            "exact",
            Some(&now),
            &json!({
                "source": "tmux",
                "previous_execution_ref": failed_execution_ref,
                "next_execution_ref": next_execution_ref,
                "attempt": next_attempt,
                "error_code": error_code,
            }),
        )?;
        db(transaction.commit())?;
        Ok(next_attempt)
    }

    pub fn mark_execution_running(
        &self,
        task_ref: &str,
        execution_ref: &str,
        handle: &str,
        generation: u64,
    ) -> Result<()> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        db(transaction.execute(
            "UPDATE executions SET state = 'RUNNING', provider_handle = ?1, \
             connection_generation = ?2, started_at = COALESCE(started_at, ?3) \
             WHERE execution_ref = ?4",
            params![handle, generation as i64, now, execution_ref],
        ))?;
        db(transaction.execute(
            "UPDATE tasks SET stage = 'RUNNING', started_at = COALESCE(started_at, ?1), \
             last_progress_at = ?1, updated_at = ?1, queue_reason = NULL WHERE task_ref = ?2",
            params![now, task_ref],
        ))?;
        insert_event(
            &transaction,
            task_ref,
            Some(execution_ref),
            "execution.started",
            "unknown",
            Some(&now),
            &json!({"provider_handle": handle, "connection_generation": generation}),
        )?;
        db(transaction.commit())
    }

    /// Record the tmux pane that now owns a claimed execution. tmux mode
    /// reuses `executions.pid` / `executions.exit_code` for the pane pid and
    /// pane dead status; stdio executions leave them NULL.
    pub fn mark_tmux_running(
        &self,
        task_ref: &str,
        execution_ref: &str,
        session: &str,
        pane: Option<&str>,
        pane_pid: Option<i64>,
        provider_handle: &str,
    ) -> Result<()> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        db(transaction.execute(
            "UPDATE executions SET state = 'RUNNING', provider_handle = ?1, \
             tmux_session = ?2, tmux_pane = ?3, pid = ?4, \
             started_at = COALESCE(started_at, ?5) WHERE execution_ref = ?6",
            params![provider_handle, session, pane, pane_pid, now, execution_ref],
        ))?;
        db(transaction.execute(
            "UPDATE tasks SET stage = 'RUNNING', started_at = COALESCE(started_at, ?1), \
             last_progress_at = ?1, updated_at = ?1, queue_reason = NULL WHERE task_ref = ?2",
            params![now, task_ref],
        ))?;
        insert_event(
            &transaction,
            task_ref,
            Some(execution_ref),
            "provider.tmux.started",
            "exact",
            Some(&now),
            &json!({
                "source": "tmux",
                "tmux_session": session,
                "tmux_pane": pane,
                "pane_pid": pane_pid,
                "provider_handle": provider_handle,
            }),
        )?;
        db(transaction.commit())
    }

    /// Replace the execution handle with the provider's own conversation id
    /// once `agy` reports it through `SessionStart`. The tmux session stays in
    /// `tasks.tmux_session` / `executions.tmux_session`.
    pub fn set_provider_handle(&self, execution_ref: &str, handle: &str) -> Result<()> {
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE executions SET provider_handle = ?1 WHERE execution_ref = ?2",
            params![handle, execution_ref],
        ))?;
        Ok(())
    }

    /// Persist a pane exit that happened before the provider end-of-turn.
    pub fn record_pane_dead(
        &self,
        task_ref: &str,
        execution_ref: &str,
        exit_code: Option<i64>,
        signal: Option<&str>,
    ) -> Result<()> {
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE executions SET exit_code = ?1, error_code = 'PROVIDER_EXITED_EARLY' \
             WHERE execution_ref = ?2",
            params![exit_code, execution_ref],
        ))?;
        drop(connection);
        self.append_event(
            task_ref,
            Some(execution_ref),
            "provider.tmux.pane_dead",
            "exact",
            None,
            &json!({
                "source": "tmux",
                "pane_dead_status": exit_code,
                "pane_dead_signal": signal,
            }),
        )?;
        Ok(())
    }

    /// Fail a still-QUEUED task that could not be prepared for execution.
    ///
    /// This bypasses `finish()`, so it owns the terminal FAILED callback: only
    /// the call that actually flips `QUEUED -> FAILED` notifies, and the
    /// callback is spawned after the SQLite connection guard is released.
    pub fn fail_queued(&self, task_ref: &str, code: &str) -> Result<()> {
        let now = model::now();
        let connection = self.lock()?;
        let changed = db(connection.execute(
            "UPDATE tasks SET state = 'FAILED', stage = 'FAILED', completed_at = ?1, \
             updated_at = ?1, last_progress_at = ?1, error_code = ?2, \
             result_status = 'FAILED', queue_reason = NULL \
             WHERE task_ref = ?3 AND state = 'QUEUED'",
            params![now, code, task_ref],
        ))?;
        drop(connection);
        if changed > 0 {
            crate::engine::callback_notify::spawn_task_callback(self, task_ref, model::TASK_FAILED);
        }
        Ok(())
    }

    /// tmux sessions owned by tasks, for the reaper's retention policy.
    pub fn tmux_tasks(&self) -> Result<Vec<TmuxTaskRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(
            "SELECT task_ref, tmux_session, state, created_at, completed_at \
             FROM tasks WHERE tmux_session IS NOT NULL",
        ))?;
        let rows = db(statement.query_map([], |row| {
            Ok(TmuxTaskRow {
                task_ref: row.get(0)?,
                tmux_session: row.get(1)?,
                state: row.get(2)?,
                created_at: row.get(3)?,
                completed_at: row.get(4)?,
            })
        }))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// Latest managed task per `tmux_session` whose worker execution has already
    /// finished (`executions.state NOT IN ('STARTING','RUNNING')` and no `QUEUED`
    /// follow-up shares the session). Allows the external observer to track
    /// manual interactive turns typed directly via `tmux attach` inside a `loop-*`
    /// pane without creating a duplicate `tsk_ext_*` row.
    pub fn post_completion_tmux_tasks(&self) -> Result<Vec<PostCompletionTmuxTask>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(
            "SELECT t.task_ref, e.execution_ref, t.provider, t.workspace, \
             t.tmux_session, e.provider_handle, t.state, t.stage, t.completed_at \
             FROM tasks t \
             JOIN executions e ON e.task_ref = t.task_ref \
               AND e.attempt = (SELECT MAX(e2.attempt) FROM executions e2 WHERE e2.task_ref = t.task_ref) \
             WHERE t.tmux_session IS NOT NULL \
               AND e.state NOT IN ('STARTING','RUNNING') \
               AND e.provider_handle IS NOT NULL \
               AND e.provider_handle <> '' \
               AND e.provider_handle NOT LIKE 'loop-%' \
               AND NOT EXISTS ( \
                 SELECT 1 FROM tasks q \
                 WHERE q.tmux_session = t.tmux_session AND q.state = 'QUEUED' \
               ) \
               AND NOT EXISTS ( \
                 SELECT 1 FROM executions r \
                 WHERE r.tmux_session = t.tmux_session AND r.state IN ('STARTING','RUNNING') \
               ) \
               AND t.rowid = ( \
                 SELECT t2.rowid FROM tasks t2 \
                 WHERE t2.tmux_session = t.tmux_session \
                 ORDER BY t2.created_at DESC, t2.rowid DESC LIMIT 1 \
               )",
        ))?;
        let rows = db(statement.query_map([], |row| {
            Ok(PostCompletionTmuxTask {
                task_ref: row.get(0)?,
                execution_ref: row.get(1)?,
                provider: row.get(2)?,
                workspace: row.get(3)?,
                tmux_session: row.get(4)?,
                provider_handle: row.get(5)?,
                state: row.get(6)?,
                stage: row.get(7)?,
                completed_at: row.get(8)?,
            })
        }))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// Resolve an inherited `LOOP_TASK_REF` / `LOOP_EXECUTION_REF` (for example
    /// from Turn 1's shell environment inside a reused `continue_session` tmux
    /// pane) to the currently `RUNNING` descendant turn on the same conversation
    /// chain or `tmux_session`.
    pub fn resolve_active_turn_refs(
        &self,
        candidate_task_ref: &str,
        candidate_exec_ref: Option<&str>,
    ) -> Result<(String, Option<String>)> {
        let needle = candidate_task_ref.trim();
        if needle.is_empty() {
            return Ok((String::new(), candidate_exec_ref.map(str::to_owned)));
        }
        let connection = self.lock()?;
        Ok(
            resolve_active_turn_in_tx(&connection, needle, candidate_exec_ref)?
                .unwrap_or_else(|| (needle.to_owned(), candidate_exec_ref.map(str::to_owned))),
        )
    }

    /// Live `tmux` turns preserved across an engine restart (`tasks.state = 'RUNNING'`,
    /// `stage <> 'WAITING_JOBS'`, latest `executions.state IN ('STARTING','RUNNING')`),
    /// ready for `Scheduler` to spawn `tmux_runner::reattach` watcher threads.
    pub fn list_running_tmux_reattach(&self) -> Result<Vec<(TaskRow, ExecutionRow)>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {TASK_COLUMNS} FROM tasks t \
             WHERE t.state = 'RUNNING' AND t.stage <> 'WAITING_JOBS' \
               AND t.execution_mode = 'tmux' \
             ORDER BY COALESCE(t.started_at, t.created_at) ASC, t.rowid ASC"
        )))?;
        let rows = db(statement.query_map([], model::task_from_row))?;
        let tasks = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        drop(statement);
        let mut pairs = Vec::new();
        for task in tasks {
            let exec: Option<ExecutionRow> = db(connection
                .query_row(
                    &format!(
                        "SELECT {EXEC_COLUMNS} FROM executions WHERE task_ref = ?1 \
                         ORDER BY attempt DESC LIMIT 1"
                    ),
                    params![task.task_ref],
                    model::execution_from_row,
                )
                .optional())?;
            if let Some(exec) = exec
                && matches!(exec.state.as_str(), "STARTING" | "RUNNING")
                && exec.execution_mode == model::MODE_TMUX
            {
                pairs.push((task, exec));
            }
        }
        Ok(pairs)
    }

    /// Toggle `tasks.state` when the operator runs a manual turn directly inside
    /// a post-completion `loop-*` tmux pane. `executions.state` stays terminal so
    /// `recover_interrupted` and worker admission remain strictly unaffected,
    /// while clearing any stale `ENGINE_RESTARTED` markers to prevent split-brain.
    pub fn set_manual_tmux_state(
        &self,
        task_ref: &str,
        running: bool,
        last_text: Option<&str>,
    ) -> Result<()> {
        let now = model::now();
        let mut finished_running = false;
        {
            let mut connection = self.lock()?;
            let transaction =
                db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
            if running {
                db(transaction.execute(
                    "UPDATE tasks SET state = 'RUNNING', stage = 'RUNNING', \
                     completed_at = NULL, \
                     cancel_requested_at = CASE WHEN state IN ('COMPLETED','FAILED') THEN NULL ELSE cancel_requested_at END, \
                     error_code = NULL, error_message = NULL, \
                     retry_required = 0, result_status = NULL, \
                     updated_at = ?1, last_progress_at = ?1 \
                     WHERE task_ref = ?2 AND state <> 'CANCELLED'",
                    params![now, task_ref],
                ))?;
                // A manual turn typed into the live pane is new work on the same
                // task. Clear any historical `FAILED` on the newest attempt so the
                // read projection cannot paint the running task red.
                db(transaction.execute(
                    "UPDATE executions SET state = 'COMPLETED', error_code = NULL \
                     WHERE task_ref = ?1 AND state = 'FAILED' \
                       AND attempt = (SELECT MAX(attempt) FROM executions WHERE task_ref = ?1)",
                    params![task_ref],
                ))?;
            } else {
                let changed = db(transaction.execute(
                    "UPDATE tasks SET state = 'COMPLETED', stage = 'COMPLETED', \
                     cancel_requested_at = NULL, completed_at = ?1, updated_at = ?1, last_progress_at = ?1, \
                     error_code = NULL, error_message = NULL, retry_required = 0, \
                     result_status = COALESCE(result_status, 'PASS'), \
                     result_text = COALESCE(?2, result_text) \
                     WHERE task_ref = ?3 AND state = 'RUNNING' AND cancel_requested_at IS NULL",
                    params![now, last_text, task_ref],
                ))?;
                finished_running = changed > 0;
                if finished_running
                    && let Some(text) = last_text.map(str::trim).filter(|s| !s.is_empty())
                {
                    let latest_exec: Option<String> = db(transaction
                        .query_row(
                            "SELECT execution_ref FROM executions WHERE task_ref = ?1 \
                             ORDER BY attempt DESC LIMIT 1",
                            params![task_ref],
                            |row| row.get(0),
                        )
                        .optional())?;
                    insert_event(
                        &transaction,
                        task_ref,
                        latest_exec.as_deref(),
                        "provider.result",
                        "exact",
                        Some(&now),
                        &json!({
                            "source": "post_completion_tmux",
                            "result_status": "PASS",
                            "text": text,
                        }),
                    )?;
                }
            }
            db(transaction.commit())?;
        }
        if finished_running {
            let _ = crate::engine::campaigns::on_task_finished(self, task_ref);
        }
        Ok(())
    }

    pub fn touch(&self, task_ref: &str) -> Result<()> {
        let now = model::now();
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE tasks SET last_progress_at = ?1, updated_at = ?1 WHERE task_ref = ?2",
            params![now, task_ref],
        ))?;
        Ok(())
    }

    /// Record an agent-initiated `Loop.app` Design Preview navigation/reload/viewport command.
    pub fn record_web_preview_command(
        &self,
        task_ref: &str,
        execution_ref: Option<&str>,
        action: &str,
        url: Option<&str>,
        pane_id: Option<&str>,
        viewport: Option<&str>,
    ) -> Result<Value> {
        let clean_action = match action.trim().to_ascii_lowercase().as_str() {
            "open" => "open",
            "reload" | "refresh" => "reload",
            "viewport" => "viewport",
            _ => return Err("PREVIEW_ACTION_INVALID".into()),
        };
        let clean_url = url
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        if clean_action == "open" && clean_url.is_none() {
            return Err("PREVIEW_URL_REQUIRED".into());
        }
        let clean_viewport = match viewport.map(str::trim).filter(|s| !s.is_empty()) {
            None => None,
            Some(raw) => match raw.to_ascii_lowercase().as_str() {
                "desktop" | "responsive" => Some("responsive".to_owned()),
                "tablet" | "768" => Some("tablet".to_owned()),
                "mobile" | "390" => Some("mobile".to_owned()),
                _ => return Err("PREVIEW_VIEWPORT_INVALID".into()),
            },
        };
        if clean_action == "viewport" && clean_viewport.is_none() {
            return Err("PREVIEW_VIEWPORT_REQUIRED".into());
        }
        let clean_pane = pane_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        let command_id = format!("wp_{}", model::random_hex(16)?);
        let now = model::now();
        let payload = json!({
            "command_id": command_id,
            "action": clean_action,
            "url": clean_url,
            "pane_id": clean_pane,
            "viewport": clean_viewport,
            "issued_at": now,
        });
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let updated = db(transaction.execute(
            "UPDATE tasks SET last_progress_at = ?1, updated_at = ?1 WHERE task_ref = ?2",
            params![now, task_ref],
        ))?;
        if updated == 0 {
            return Err("TASK_NOT_FOUND".into());
        }
        insert_event(
            &transaction,
            task_ref,
            execution_ref,
            WEB_PREVIEW_EVENT_KIND,
            "exact",
            Some(&now),
            &payload,
        )?;
        db(transaction.commit())?;
        Ok(payload)
    }

    /// Return the latest Design Preview UI command emitted by a task, if any.
    pub fn latest_web_preview_command(&self, task_ref: &str) -> Result<Option<Value>> {
        self.latest_event_payload(task_ref, WEB_PREVIEW_EVENT_KIND)
    }

    /// Park a running task on a structured interactive question.
    ///
    /// Only `stage` and `pending_question` change; `state` stays `RUNNING` so
    /// admission, workspace exclusion and cancellation keep working. Returns
    /// `true` only for the transition that writes the audit event, so a
    /// repeated poll of the same question is idempotent.
    pub fn set_waiting_input(&self, task_ref: &str, question: &Value) -> Result<bool> {
        let encoded =
            serde_json::to_string(question).map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let changed = db(transaction.execute(
            "UPDATE tasks SET stage = 'WAITING_INPUT', pending_question = ?1, \
             updated_at = ?2, last_progress_at = ?2 WHERE task_ref = ?3 AND state = 'RUNNING' \
             AND (stage <> 'WAITING_INPUT' OR pending_question IS NULL OR pending_question <> ?1)",
            params![encoded, now, task_ref],
        ))?;
        if changed > 0 {
            insert_event(
                &transaction,
                task_ref,
                None,
                "provider.engine.waiting_input",
                "exact",
                Some(&now),
                question,
            )?;
        }
        db(transaction.commit())?;
        drop(connection);
        if changed > 0 {
            crate::engine::callback_notify::spawn_task_callback(
                self,
                task_ref,
                model::STAGE_WAITING_INPUT,
            );
        }
        Ok(changed > 0)
    }

    /// Clear a previously parked question and return the task to `RUNNING`.
    /// `source` is recorded on the audit event (`transcript` when the provider
    /// observed the answer, `operator` when `loop_send_input` was used).
    pub fn clear_waiting_input(&self, task_ref: &str, source: &str) -> Result<bool> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let changed = db(transaction.execute(
            "UPDATE tasks SET stage = 'RUNNING', pending_question = NULL, \
             updated_at = ?1, last_progress_at = ?1 \
             WHERE task_ref = ?2 AND state = 'RUNNING' AND stage = 'WAITING_INPUT'",
            params![now, task_ref],
        ))?;
        if changed > 0 {
            insert_event(
                &transaction,
                task_ref,
                None,
                "provider.engine.input_received",
                "exact",
                Some(&now),
                &json!({"source": source}),
            )?;
        }
        db(transaction.commit())?;
        Ok(changed > 0)
    }

    /// Structured question currently persisted for a task, if any. The runner
    /// uses this to tell "still waiting on the same question" from "the
    /// operator already answered through `loop_send_input`".
    pub fn pending_question(&self, task_ref: &str) -> Result<Option<String>> {
        let connection = self.lock()?;
        let value: Option<Option<String>> = db(connection
            .query_row(
                "SELECT pending_question FROM tasks WHERE task_ref = ?1",
                params![task_ref],
                |row| row.get(0),
            )
            .optional())?;
        Ok(value.flatten())
    }

    /// Record an operator injection and release the parked question.
    pub fn record_input_injected(
        &self,
        task_ref: &str,
        session: &str,
        bytes: usize,
        sha256: &str,
    ) -> Result<bool> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let cleared = db(transaction.execute(
            "UPDATE tasks SET stage = 'RUNNING', pending_question = NULL, \
             updated_at = ?1, last_progress_at = ?1 \
             WHERE task_ref = ?2 AND state = 'RUNNING' AND stage = 'WAITING_INPUT'",
            params![now, task_ref],
        ))?;
        insert_event(
            &transaction,
            task_ref,
            None,
            "provider.tmux.input_injected",
            "exact",
            Some(&now),
            &json!({
                "source": "operator",
                "approved": true,
                "tmux_session": session,
                "bytes": bytes,
                "sha256": sha256,
            }),
        )?;
        db(transaction.commit())?;
        Ok(cleared > 0)
    }

    /// Clear any stale `pending_answer` before parking a new `loop_ask_user`
    /// question so an old answer can never satisfy a subsequent prompt.
    pub fn clear_ask_answer(&self, task_ref: &str) -> Result<()> {
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE tasks SET pending_answer = NULL WHERE task_ref = ?1",
            params![task_ref],
        ))?;
        Ok(())
    }

    /// Deliver an operator answer directly to a waiting `loop_ask_user` /
    /// `loop-ask` call via SQLite instead of pasting keystrokes into tmux.
    pub fn record_ask_answer(
        &self,
        task_ref: &str,
        question_id: Option<&str>,
        answer: &str,
        bytes: usize,
        sha256: &str,
    ) -> Result<bool> {
        let now = model::now();
        let payload = serde_json::to_string(&json!({
            "tool_use_id": question_id,
            "answer": answer,
            "answered_at": now,
        }))
        .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let cleared = db(transaction.execute(
            "UPDATE tasks SET stage = 'RUNNING', pending_question = NULL, \
             pending_answer = ?1, updated_at = ?2, last_progress_at = ?2 \
             WHERE task_ref = ?3 AND state = 'RUNNING' AND stage = 'WAITING_INPUT'",
            params![payload, now, task_ref],
        ))?;
        if cleared > 0 {
            insert_event(
                &transaction,
                task_ref,
                None,
                "provider.engine.input_received",
                "exact",
                Some(&now),
                &json!({
                    "source": "loop_ask_user",
                    "approved": true,
                    "tool_use_id": question_id,
                    "bytes": bytes,
                    "sha256": sha256,
                }),
            )?;
        }
        db(transaction.commit())?;
        Ok(cleared > 0)
    }

    /// Atomically consume a delivered `pending_answer` for `task_ref`.
    pub fn take_ask_answer(
        &self,
        task_ref: &str,
        expected_question_id: Option<&str>,
    ) -> Result<Option<String>> {
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let raw: Option<Option<String>> = db(transaction
            .query_row(
                "SELECT pending_answer FROM tasks WHERE task_ref = ?1",
                params![task_ref],
                |row| row.get(0),
            )
            .optional())?;
        let Some(encoded) = raw.flatten() else {
            db(transaction.commit())?;
            return Ok(None);
        };
        let parsed: Value = serde_json::from_str(&encoded).unwrap_or(Value::Null);
        if let Some(expected) = expected_question_id
            && let Some(actual) = parsed["tool_use_id"].as_str()
            && actual != expected
        {
            db(transaction.commit())?;
            return Ok(None);
        }
        let answer = parsed["answer"].as_str().map(str::to_owned);
        db(transaction.execute(
            "UPDATE tasks SET pending_answer = NULL WHERE task_ref = ?1",
            params![task_ref],
        ))?;
        db(transaction.commit())?;
        Ok(answer)
    }

    /// Park `task_ref` at `WAITING_INPUT` with `question` and block until the
    /// operator answers via `Loop.app` / `loop_send_input`, the task stops
    /// running, or `timeout_s` elapses.
    pub fn ask_user_blocking(
        &self,
        task_ref: &str,
        question: &Value,
        timeout_s: u64,
    ) -> Result<Value> {
        let task = self
            .get_task(task_ref)?
            .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
        if task.state != model::TASK_RUNNING {
            return Err("TASK_NOT_RUNNING".into());
        }
        let tool_use_id = question["tool_use_id"].as_str().map(str::to_owned);
        self.clear_ask_answer(task_ref)?;
        self.set_waiting_input(task_ref, question)?;
        let deadline = std::time::Instant::now() + Duration::from_secs(timeout_s.clamp(5, 3600));
        loop {
            if let Some(answer) = self.take_ask_answer(task_ref, tool_use_id.as_deref())? {
                return Ok(json!({
                    "status": "answered",
                    "task_ref": task_ref,
                    "tool_use_id": tool_use_id,
                    "answer": answer,
                }));
            }
            if let Some(current) = self.get_task(task_ref)? {
                if current.state != model::TASK_RUNNING {
                    return Ok(json!({
                        "status": "cancelled",
                        "task_ref": task_ref,
                        "state": current.state,
                    }));
                }
            } else {
                return Err("TASK_NOT_FOUND".into());
            }
            if std::time::Instant::now() >= deadline {
                let _ = self.clear_waiting_input(task_ref, "timeout");
                return Ok(json!({
                    "status": "timeout",
                    "task_ref": task_ref,
                    "timeout_s": timeout_s,
                }));
            }
            std::thread::sleep(Duration::from_millis(200));
        }
    }

    pub fn finish(&self, task_ref: &str, execution_ref: &str, finish: Finish) -> Result<()> {
        let finish_state = model::validate_terminal_task_state(finish.state)?;
        if finish_state == model::TASK_CANCELLED {
            let _ = self.cancel_task_jobs(task_ref, "TASK_CANCELLED");
        }
        let now = model::now();
        let retry = i64::from(finish_state == model::TASK_FAILED);
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let was_steered: bool = db(transaction
            .query_row(
                "SELECT steer_requested_at IS NOT NULL FROM tasks WHERE task_ref = ?1",
                params![task_ref],
                |row| row.get(0),
            )
            .optional())?
        .unwrap_or(false);
        db(transaction.execute(
            "UPDATE executions SET state = ?1, completed_at = ?2, error_code = ?3 \
             WHERE execution_ref = ?4",
            params![finish_state, now, finish.error_code, execution_ref],
        ))?;
        db(transaction.execute(
            "UPDATE tasks SET state = ?1, stage = ?1, completed_at = ?2, updated_at = ?2, \
             last_progress_at = ?2, result_status = ?3, result_text = ?4, error_code = ?5, \
             error_message = ?6, retry_required = ?7, queue_reason = NULL, \
             pending_question = NULL, pending_answer = NULL, \
             cancel_requested_at = CASE WHEN ?1 = 'COMPLETED' THEN NULL ELSE cancel_requested_at END \
             WHERE task_ref = ?8",
            params![
                finish.state,
                now,
                finish.result_status,
                finish.result_text,
                finish.error_code,
                finish.error_message,
                retry,
                task_ref,
            ],
        ))?;
        let kind = match finish.state {
            model::TASK_COMPLETED => "task.completed",
            model::TASK_CANCELLED => "task.cancelled",
            _ => "task.failed",
        };
        insert_event(
            &transaction,
            task_ref,
            Some(execution_ref),
            kind,
            "unknown",
            Some(&now),
            &json!({
                "state": finish.state,
                "result_status": finish.result_status,
                "error_code": finish.error_code,
                "steered": was_steered,
            }),
        )?;
        let _ = prune_managed_events_tx(&transaction, Some(task_ref), &managed_event_cutoff())?;
        db(transaction.commit())?;
        let _ = connection.execute_batch("PRAGMA incremental_vacuum(64);");
        drop(connection);
        let _ = crate::engine::campaigns::on_task_finished(self, task_ref);
        let converge = crate::engine::repo_steward::on_task_finished(
            self,
            task_ref,
            finish.state,
            finish.result_text.as_deref(),
        );
        self.record_isolation_completion_footer(task_ref, finish.state, converge.as_ref());
        self.settle_memory_and_capsule_ledger(
            task_ref,
            execution_ref,
            finish.state,
            finish.result_text.as_deref(),
        );
        if !(finish_state == model::TASK_CANCELLED && was_steered) {
            crate::engine::callback_notify::spawn_task_callback(self, task_ref, finish_state);
        }
        if finish.state == model::TASK_COMPLETED
            && let Some(result_text) = finish
                .result_text
                .as_deref()
                .filter(|s| !s.trim().is_empty())
            && let Ok(Some(task)) = self.get_task(task_ref)
            && self.should_distill_completed_task(&task, finish.result_status.as_deref())
        {
            crate::engine::memory::spawn_background_distill(
                task.host,
                task.project,
                task.task_ref,
                task.prompt,
                result_text.to_owned(),
            );
        }
        Ok(())
    }

    /// True when a completed task represents a durable engineering/research outcome
    /// eligible for background shared-memory distillation (excluding read-only audits,
    /// explicit bare `capsule_id="none"` runs, external wild CLI sessions, failed result
    /// statuses, and `/tmp` or home-root scratch workspaces).
    pub fn should_distill_completed_task(
        &self,
        task: &TaskRow,
        result_status: Option<&str>,
    ) -> bool {
        if crate::engine::tmux_runner::is_read_only_task(Some(self), task)
            || crate::engine::tmux_runner::is_bare_capsule_task(task)
            || task.execution_mode == "external"
            || task.task_ref.starts_with("tsk_ext_")
        {
            return false;
        }
        if result_status.is_some_and(|st| {
            matches!(
                st.trim().to_ascii_uppercase().as_str(),
                "FAIL" | "FAILED" | "CANCELLED" | "ERROR" | "BLOCKED"
            )
        }) {
            return false;
        }
        let effective_ws = task.source_workspace.as_deref().unwrap_or(&task.workspace);
        !crate::engine::memory::should_skip_workspace_distill(effective_ws, &task.project)
    }

    fn settle_memory_and_capsule_ledger(
        &self,
        task_ref: &str,
        execution_ref: &str,
        finish_state: &str,
        result_text: Option<&str>,
    ) {
        let Ok(Some(task)) = self.get_task(task_ref) else {
            return;
        };
        if task.execution_mode == "external" {
            return;
        }
        let queued_payload = self
            .latest_event_payload(task_ref, "task.queued")
            .ok()
            .flatten();
        let exposed_memory_ids: Vec<String> = queued_payload
            .as_ref()
            .and_then(|p| {
                p.get("exposed_memory_ids")
                    .and_then(Value::as_array)
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|v| v.as_str().map(str::to_owned))
                            .collect()
                    })
            })
            .unwrap_or_default();
        let inlined_skill_ids: Vec<String> = queued_payload
            .as_ref()
            .and_then(|p| {
                p.get("inlined_skill_ids")
                    .and_then(Value::as_array)
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|v| v.as_str().map(str::to_owned))
                            .collect()
                    })
            })
            .unwrap_or_default();

        let (expanded_memory_ids, expanded_skill_ids, polarity, settled_seq) = {
            let Ok(mut conn) = self.lock() else {
                return;
            };
            let Ok(tx) = conn.transaction_with_behavior(TransactionBehavior::Immediate) else {
                return;
            };
            let settled_exists = tx
                .query_row(
                    "SELECT 1 FROM events WHERE task_ref = ?1 AND execution_ref = ?2 \
                     AND kind = 'memory.settled' LIMIT 1",
                    params![task_ref, execution_ref],
                    |_| Ok(()),
                )
                .is_ok();
            if settled_exists {
                return;
            }
            let is_first_attempt = tx
                .query_row(
                    "SELECT attempt FROM executions WHERE execution_ref = ?1",
                    params![execution_ref],
                    |r| r.get::<_, i64>(0),
                )
                .unwrap_or(1)
                <= 1;
            let mut exp_mem = Vec::new();
            let mut exp_skill = inlined_skill_ids;
            let expand_sql = if is_first_attempt {
                "SELECT payload FROM events WHERE task_ref = ?1 AND kind = 'memory.expanded' \
                 AND (execution_ref IS NULL OR execution_ref = ?2) ORDER BY seq ASC"
            } else {
                "SELECT payload FROM events WHERE task_ref = ?1 AND kind = 'memory.expanded' \
                 AND execution_ref = ?2 ORDER BY seq ASC"
            };
            if let Ok(mut stmt) = tx.prepare(expand_sql)
                && let Ok(rows) =
                    stmt.query_map(params![task_ref, execution_ref], |r| r.get::<_, String>(0))
            {
                for raw in rows.flatten() {
                    if let Ok(val) = serde_json::from_str::<Value>(&raw) {
                        if let Some(arr) = val.get("expanded_memory_ids").and_then(Value::as_array)
                        {
                            for v in arr.iter().filter_map(Value::as_str) {
                                if !exp_mem.iter().any(|e| e == v) {
                                    exp_mem.push(v.to_owned());
                                }
                            }
                        }
                        if let Some(arr) = val.get("expanded_skill_ids").and_then(Value::as_array) {
                            for v in arr.iter().filter_map(Value::as_str) {
                                if !exp_skill.iter().any(|e| e == v) {
                                    exp_skill.push(v.to_owned());
                                }
                            }
                        }
                    }
                }
            }

            let mut pass = false;
            let mut nogo = false;
            let exp_sql = if is_first_attempt {
                "SELECT e.verdict FROM experiments e \
                 LEFT JOIN task_jobs j ON j.job_ref = e.job_ref \
                 WHERE e.task_ref = ?1 AND (j.execution_ref IS NULL OR j.execution_ref = ?2)"
            } else {
                "SELECT e.verdict FROM experiments e \
                 JOIN task_jobs j ON j.job_ref = e.job_ref \
                 WHERE e.task_ref = ?1 AND j.execution_ref = ?2"
            };
            if let Ok(mut stmt) = tx.prepare(exp_sql)
                && let Ok(rows) =
                    stmt.query_map(params![task_ref, execution_ref], |r| r.get::<_, String>(0))
            {
                for verdict in rows.flatten() {
                    match verdict.as_str() {
                        "PASS" => pass = true,
                        "NO_GO" => nogo = true,
                        _ => {}
                    }
                }
            }

            let polarity = if finish_state == model::TASK_CANCELLED {
                crate::engine::memory::OutcomePolarity::Neutral
            } else if nogo || finish_state == model::TASK_FAILED {
                crate::engine::memory::OutcomePolarity::Negative(1)
            } else if pass {
                crate::engine::memory::OutcomePolarity::Positive(3)
            } else if finish_state == model::TASK_COMPLETED {
                crate::engine::memory::OutcomePolarity::Positive(2)
            } else {
                crate::engine::memory::OutcomePolarity::Neutral
            };

            let Ok(settled_seq) = insert_event(
                &tx,
                task_ref,
                Some(execution_ref),
                "memory.settled",
                "exact",
                None,
                &json!({
                    "execution_ref": execution_ref,
                    "polarity_delta": polarity.delta(),
                    "expanded_memory_count": exp_mem.len(),
                    "skill_count": exp_skill.len(),
                }),
            ) else {
                return;
            };
            let _ = prune_one_task_events(&tx, task_ref);
            if tx.commit().is_err() {
                return;
            }
            (exp_mem, exp_skill, polarity, settled_seq)
        };

        let mem_root = crate::engine::memory::memory_root_for_db(&self.path);
        let cap_root = crate::engine::capsules::capsules_root_for_db(&self.path);
        if (!exposed_memory_ids.is_empty()
            || !expanded_memory_ids.is_empty()
            || !expanded_skill_ids.is_empty())
            && crate::engine::memory::settle_task_memory_feedback(
                &mem_root,
                &cap_root,
                task.capsule_id.as_deref(),
                &exposed_memory_ids,
                &expanded_memory_ids,
                &expanded_skill_ids,
                polarity,
            )
            .is_err()
        {
            if let Ok(conn) = self.lock() {
                let _ = conn.execute("DELETE FROM events WHERE seq = ?1", params![settled_seq]);
            }
            return;
        }

        let is_read_only = crate::engine::tmux_runner::is_read_only_task(Some(self), &task);
        if !is_read_only
            && matches!(finish_state, model::TASK_COMPLETED | model::TASK_FAILED)
            && let Some(cap_id) = task
                .capsule_id
                .as_deref()
                .map(str::trim)
                .filter(|c| !c.is_empty() && *c != "none")
        {
            let _ = crate::engine::capsules::record_task_in_capsule_ledger(
                &cap_root,
                cap_id,
                &task.task_ref,
                &task.title,
                finish_state,
                result_text,
            );
        }
    }

    /// Sweep transient token-tick noise, expired intermediate stream events on
    /// terminal tasks and per-task excess beyond `MANAGED_EVENT_PER_TASK`.
    pub fn prune_managed_events(&self) -> Result<usize> {
        let cutoff = managed_event_cutoff();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let removed = prune_managed_events_tx(&transaction, None, &cutoff)?;
        db(transaction.commit())?;
        if removed > 0 {
            let _ = connection.execute_batch("PRAGMA incremental_vacuum(128);");
        }
        Ok(removed)
    }

    pub fn append_event(
        &self,
        task_ref: &str,
        execution_ref: Option<&str>,
        kind: &str,
        correlation: &str,
        occurred_at: Option<&str>,
        payload: &Value,
    ) -> Result<i64> {
        let connection = self.lock()?;
        let seq = insert_event(
            &connection,
            task_ref,
            execution_ref,
            kind,
            correlation,
            occurred_at,
            payload,
        )?;
        Ok(seq)
    }

    pub fn events_after(
        &self,
        task_ref: &str,
        after_seq: i64,
        limit: usize,
    ) -> Result<(Vec<EventRow>, bool)> {
        let limit = limit.clamp(1, 500);
        let managed = {
            let connection = self.lock()?;
            let mut statement = db(connection.prepare(&format!(
                "SELECT {EVENT_COLUMNS} FROM events WHERE task_ref = ?1 AND seq > ?2 \
                 ORDER BY seq ASC LIMIT ?3"
            )))?;
            let rows = db(statement.query_map(
                params![task_ref, after_seq, (limit + 1) as i64],
                model::event_from_row,
            ))?;
            let mut events = rows
                .collect::<rusqlite::Result<Vec<_>>>()
                .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
            let has_more = events.len() > limit;
            events.truncate(limit);
            (events, has_more)
        };
        if managed.0.is_empty() {
            return self.external_events_after(task_ref, after_seq, limit);
        }
        Ok(managed)
    }

    fn external_events_after(
        &self,
        task_ref: &str,
        after_seq: i64,
        limit: usize,
    ) -> Result<(Vec<EventRow>, bool)> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {EVENT_COLUMNS} FROM external_events WHERE task_ref = ?1 AND seq > ?2 \
             ORDER BY seq ASC LIMIT ?3"
        )))?;
        let rows = db(statement.query_map(
            params![task_ref, after_seq, (limit + 1) as i64],
            model::event_from_row,
        ))?;
        let mut events = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        let has_more = events.len() > limit;
        events.truncate(limit);
        Ok((events, has_more))
    }

    pub fn recent_events(&self, task_ref: &str, limit: usize) -> Result<Vec<EventRow>> {
        let limit = limit.clamp(1, 200) as i64;
        let managed = {
            let connection = self.lock()?;
            let mut statement = db(connection.prepare(&format!(
                "SELECT {EVENT_COLUMNS} FROM events WHERE task_ref = ?1 \
                 ORDER BY seq DESC LIMIT ?2"
            )))?;
            let rows = db(statement.query_map(params![task_ref, limit], model::event_from_row))?;
            let mut events = rows
                .collect::<rusqlite::Result<Vec<_>>>()
                .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
            events.reverse();
            events
        };
        if !managed.is_empty() {
            return Ok(managed);
        }
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {EVENT_COLUMNS} FROM external_events WHERE task_ref = ?1 \
             ORDER BY seq DESC LIMIT ?2"
        )))?;
        let rows = db(statement.query_map(params![task_ref, limit], model::event_from_row))?;
        let mut events = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        events.reverse();
        Ok(events)
    }

    pub fn is_cancel_requested(&self, task_ref: &str) -> Result<bool> {
        let connection = self.lock()?;
        let value: Option<Option<String>> = db(connection
            .query_row(
                "SELECT cancel_requested_at FROM tasks WHERE task_ref = ?1",
                params![task_ref],
                |row| row.get(0),
            )
            .optional())?;
        Ok(matches!(value, Some(Some(_))))
    }

    pub fn is_steer_requested(&self, task_ref: &str) -> Result<bool> {
        let connection = self.lock()?;
        let value: Option<Option<String>> = db(connection
            .query_row(
                "SELECT steer_requested_at FROM tasks WHERE task_ref = ?1",
                params![task_ref],
                |row| row.get(0),
            )
            .optional())?;
        Ok(matches!(value, Some(Some(_))))
    }

    /// Promote a `QUEUED` follow-up turn (`queued_task_ref`) to steer immediately:
    /// splices it directly behind the active `RUNNING` turn in its conversation
    /// chain (ahead of any earlier queued follow-ups) and requests a warm-TUI
    /// steer interrupt on that running turn.
    pub fn promote_queued_to_steer(&self, queued_task_ref: &str) -> Result<Value> {
        let now = model::now();
        let mut waiting_jobs_parent: Option<String> = None;
        let outcome = {
            let mut connection = self.lock()?;
            let transaction =
                db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
            let target_row: Option<(String, Option<String>, bool)> = db(transaction
                .query_row(
                    "SELECT state, parent_task_id, continue_session <> 0 \
                     FROM tasks WHERE task_ref = ?1",
                    params![queued_task_ref],
                    |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
                )
                .optional())?;
            let Some((target_state, direct_parent, is_continue)) = target_row else {
                db(transaction.rollback())?;
                return Err("TASK_NOT_FOUND".into());
            };
            if target_state != model::TASK_QUEUED || !is_continue {
                db(transaction.commit())?;
                return Ok(json!({
                    "task_ref": queued_task_ref,
                    "promoted": false,
                    "state": target_state,
                    "interrupted_task_ref": Value::Null,
                }));
            }

            let mut running_ancestor: Option<(String, String)> = None;
            let mut cursor = direct_parent.clone();
            let mut visited = HashSet::new();
            visited.insert(queued_task_ref.to_owned());
            for _ in 0..32 {
                let Some(anc_ref) = cursor else { break };
                if !visited.insert(anc_ref.clone()) {
                    break;
                }
                let anc: Option<(String, String, Option<String>, bool)> = db(transaction
                    .query_row(
                        "SELECT state, stage, parent_task_id, continue_session <> 0 \
                         FROM tasks WHERE task_ref = ?1",
                        params![anc_ref],
                        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
                    )
                    .optional())?;
                let Some((anc_state, anc_stage, next_parent, anc_cont)) = anc else {
                    break;
                };
                if anc_state == model::TASK_RUNNING {
                    running_ancestor = Some((anc_ref, anc_stage));
                    break;
                }
                if model::terminal(&anc_state) {
                    break;
                }
                cursor = if anc_cont { next_parent } else { None };
            }

            let mut interrupted_ref: Option<String> = None;
            if let Some((ref running_ref, ref running_stage)) = running_ancestor {
                if direct_parent.as_deref() != Some(running_ref.as_str()) {
                    // Splice `queued_task_ref` directly after `running_ref`:
                    // 1) bridge `queued_task_ref`'s own queued children to its old parent,
                    // 2) shift `running_ref`'s previous direct queued child behind `queued_task_ref`,
                    // 3) attach `queued_task_ref` directly to `running_ref`.
                    db(transaction.execute(
                        "UPDATE tasks SET parent_task_id = ?1, updated_at = ?2 \
                         WHERE parent_task_id = ?3 AND state = 'QUEUED' \
                           AND continue_session <> 0",
                        params![direct_parent, now, queued_task_ref],
                    ))?;
                    db(transaction.execute(
                        "UPDATE tasks SET parent_task_id = ?1, updated_at = ?2 \
                         WHERE parent_task_id = ?3 AND task_ref <> ?1 \
                           AND state = 'QUEUED' AND continue_session <> 0",
                        params![queued_task_ref, now, running_ref],
                    ))?;
                    db(transaction.execute(
                        "UPDATE tasks SET parent_task_id = ?1, updated_at = ?2 \
                         WHERE task_ref = ?3 AND state = 'QUEUED'",
                        params![running_ref, now, queued_task_ref],
                    ))?;
                }
                db(transaction.execute(
                    "UPDATE tasks SET steer_requested_at = COALESCE(steer_requested_at, ?1), \
                     cancel_requested_at = COALESCE(cancel_requested_at, ?1), \
                     updated_at = ?1 WHERE task_ref = ?2 AND state = 'RUNNING'",
                    params![now, running_ref],
                ))?;
                insert_event(
                    &transaction,
                    running_ref,
                    None,
                    "provider.tmux.cancel_requested",
                    "exact",
                    Some(&now),
                    &json!({
                        "source": "steer",
                        "reason": "steer",
                        "by_task_ref": queued_task_ref,
                    }),
                )?;
                if running_stage == model::STAGE_WAITING_JOBS {
                    waiting_jobs_parent = Some(running_ref.clone());
                }
                interrupted_ref = Some(running_ref.clone());
            }
            db(transaction.commit())?;
            json!({
                "task_ref": queued_task_ref,
                "promoted": true,
                "state": model::TASK_QUEUED,
                "interrupted_task_ref": interrupted_ref,
            })
        };
        if let Some(ref waiting_ref) = waiting_jobs_parent {
            let _ = self.request_cancel(waiting_ref);
        }
        Ok(outcome)
    }

    pub fn timestamp_older_than_secs(&self, iso_ts: &str, min_age_secs: i64) -> bool {
        let now_str = model::now();
        if let Some(age) = model::seconds_between(iso_ts, &now_str) {
            return age >= min_age_secs;
        }
        if let Ok(naive) = chrono::NaiveDateTime::parse_from_str(iso_ts.trim(), "%Y-%m-%d %H:%M:%S")
        {
            let ts = naive.and_utc().timestamp();
            let now_ts = model::unix_now() as i64;
            return (now_ts - ts) >= min_age_secs;
        }
        false
    }

    /// Check whether an `executions` row in `STARTING`/`RUNNING` is backed by a
    /// live OS process or tmux session (distinguishing an active runner from an
    /// orphaned DB row).
    pub fn execution_runner_alive(&self, execution: &ExecutionRow) -> bool {
        if !matches!(execution.state.as_str(), "STARTING" | "RUNNING") {
            return false;
        }
        if execution
            .pid
            .is_some_and(crate::engine::jobs::process_alive)
        {
            return true;
        }
        if execution.execution_mode == model::MODE_TMUX
            && let Some(session) = execution.tmux_session.as_deref()
            && tmux::has_session("tmux", session).unwrap_or(false)
            && tmux::pane_state("tmux", session)
                .ok()
                .is_some_and(|st| !st.pane_dead)
        {
            return true;
        }
        if execution.pid.is_none() && execution.state == "STARTING" {
            return execution
                .started_at
                .as_deref()
                .is_some_and(|ts| !self.timestamp_older_than_secs(ts, 30));
        }
        #[cfg(test)]
        if execution.pid.is_none() && execution.tmux_pane.is_some() {
            return true;
        }
        false
    }

    pub fn request_cancel(&self, task_ref: &str) -> Result<CancelOutcome> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let row: Option<(String, String, Option<String>, bool)> = db(transaction
            .query_row(
                "SELECT state, stage, parent_task_id, steer_requested_at IS NOT NULL \
                 FROM tasks WHERE task_ref = ?1",
                params![task_ref],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            )
            .optional())?;
        let Some((state, stage, parent_task_id, is_steered)) = row else {
            db(transaction.rollback())?;
            return Err("TASK_NOT_FOUND".into());
        };
        if model::terminal(&state) {
            db(transaction.commit())?;
            return Ok(CancelOutcome::Terminal);
        }
        if state == model::TASK_QUEUED {
            // Preserve any downstream queued follow-ups in the conversation chain
            // by bridging them directly to this cancelled turn's parent.
            db(transaction.execute(
                "UPDATE tasks SET parent_task_id = ?1, updated_at = ?2 \
                 WHERE parent_task_id = ?3 AND state = 'QUEUED' AND continue_session <> 0",
                params![parent_task_id, now, task_ref],
            ))?;
            db(transaction.execute(
                "UPDATE tasks SET state = 'CANCELLED', stage = 'CANCELLED', \
                 cancel_requested_at = COALESCE(cancel_requested_at, ?1), completed_at = ?1, \
                 updated_at = ?1, last_progress_at = ?1, result_status = 'CANCELLED', \
                 queue_reason = NULL WHERE task_ref = ?2 AND state = 'QUEUED'",
                params![now, task_ref],
            ))?;
            insert_event(
                &transaction,
                task_ref,
                None,
                "task.cancelled",
                "exact",
                Some(&now),
                &json!({"reason": "CANCELLED_WHILE_QUEUED"}),
            )?;
            db(transaction.commit())?;
            drop(connection);
            let _ = crate::engine::campaigns::on_task_finished(self, task_ref);
            let converge = crate::engine::repo_steward::on_task_finished(
                self,
                task_ref,
                model::TASK_CANCELLED,
                None,
            );
            self.record_isolation_completion_footer(
                task_ref,
                model::TASK_CANCELLED,
                converge.as_ref(),
            );
            // Terminal CANCELLED settled here never passes through `finish()`,
            // so emit the single user-cancel callback after the connection lock
            // is released (mirrors the `finish()` callback contract).
            crate::engine::callback_notify::spawn_task_callback(
                self,
                task_ref,
                model::TASK_CANCELLED,
            );
            return Ok(CancelOutcome::Cancelled);
        }
        if stage == model::STAGE_WAITING_JOBS {
            let latest_exec: Option<ExecutionRow> = db(transaction
                .query_row(
                    &format!(
                        "SELECT {EXEC_COLUMNS} FROM executions WHERE task_ref = ?1 \
                         ORDER BY attempt DESC LIMIT 1"
                    ),
                    params![task_ref],
                    model::execution_from_row,
                )
                .optional())?;
            let initial_active_refs = {
                let mut stmt = db(transaction.prepare(
                    "SELECT job_ref FROM task_jobs WHERE task_ref = ?1 \
                     AND state IN ('STARTING','RUNNING') \
                     ORDER BY started_at ASC, rowid ASC",
                ))?;
                let rows = db(stmt.query_map(params![task_ref], |row| row.get::<_, String>(0)))?;
                rows.collect::<rusqlite::Result<Vec<_>>>()
                    .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?
            };
            if !is_steered {
                cancel_queued_continue_descendants_in_tx(&transaction, task_ref, &now)?;
            }
            db(transaction.execute(
                "UPDATE tasks SET cancel_requested_at = COALESCE(cancel_requested_at, ?1), \
                 updated_at = ?1 WHERE task_ref = ?2 AND state = 'RUNNING'",
                params![now, task_ref],
            ))?;
            db(transaction.commit())?;
            drop(connection);

            if latest_exec
                .as_ref()
                .is_some_and(|exec| self.execution_runner_alive(exec))
            {
                self.append_event(
                    task_ref,
                    None,
                    "engine.cancel.requested",
                    "exact",
                    Some(&now),
                    &json!({}),
                )?;
                return Ok(CancelOutcome::Requested);
            }

            let mut signaled = self.terminate_active_task_jobs(task_ref)?;

            for _ in 0..4 {
                let settled_at = model::now();
                let mut connection = self.lock()?;
                let transaction =
                    db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
                let current_state: Option<String> = db(transaction
                    .query_row(
                        "SELECT state FROM tasks WHERE task_ref = ?1",
                        params![task_ref],
                        |row| row.get(0),
                    )
                    .optional())?;
                let Some(current_state) = current_state else {
                    db(transaction.rollback())?;
                    return Err("TASK_NOT_FOUND".into());
                };
                if model::terminal(&current_state) {
                    db(transaction.commit())?;
                    return Ok(CancelOutcome::Terminal);
                }
                let residual_active: Vec<(String, Option<i64>, Option<i64>)> = {
                    let mut stmt = db(transaction.prepare(
                        "SELECT job_ref, pid, pgid FROM task_jobs WHERE task_ref = ?1 \
                         AND state IN ('STARTING','RUNNING') \
                         ORDER BY started_at ASC, rowid ASC",
                    ))?;
                    let rows = db(stmt.query_map(params![task_ref], |row| {
                        Ok((
                            row.get::<_, String>(0)?,
                            row.get::<_, Option<i64>>(1)?,
                            row.get::<_, Option<i64>>(2)?,
                        ))
                    }))?;
                    rows.collect::<rusqlite::Result<Vec<_>>>()
                        .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?
                };
                let unsignaled: Vec<(String, Option<i64>, Option<i64>)> = residual_active
                    .iter()
                    .filter(|(jref, pid, pgid)| {
                        (pid.is_some() || pgid.is_some())
                            && !signaled.iter().any(|existing| existing == jref)
                    })
                    .cloned()
                    .collect();
                if !unsignaled.is_empty() {
                    db(transaction.rollback())?;
                    drop(connection);
                    for (jref, pid, pgid) in unsignaled {
                        crate::engine::jobs::terminate_job(pid, pgid);
                        if !signaled.iter().any(|existing| existing == &jref) {
                            signaled.push(jref);
                        }
                    }
                    continue;
                }

                let mut cancelled_job_refs = initial_active_refs.clone();
                for job_ref in &signaled {
                    if !cancelled_job_refs
                        .iter()
                        .any(|existing| existing == job_ref)
                    {
                        cancelled_job_refs.push(job_ref.clone());
                    }
                }
                for (job_ref, _, _) in &residual_active {
                    if !cancelled_job_refs
                        .iter()
                        .any(|existing| existing == job_ref)
                    {
                        cancelled_job_refs.push(job_ref.clone());
                    }
                }
                let changed = db(transaction.execute(
                    "UPDATE tasks SET state = 'CANCELLED', stage = 'CANCELLED', \
                     completed_at = ?1, updated_at = ?1, last_progress_at = ?1, \
                     result_status = 'CANCELLED', queue_reason = NULL \
                     WHERE task_ref = ?2 AND state = 'RUNNING' AND stage = 'WAITING_JOBS'",
                    params![settled_at, task_ref],
                ))?;
                if changed == 0 {
                    db(transaction.rollback())?;
                    return Ok(CancelOutcome::Requested);
                }
                if let Some(exec) = latest_exec.as_ref()
                    && matches!(exec.state.as_str(), "STARTING" | "RUNNING")
                {
                    db(transaction.execute(
                        "UPDATE executions SET state = 'CANCELLED', completed_at = ?1, \
                         error_code = COALESCE(error_code, 'CANCELLED') \
                         WHERE execution_ref = ?2 AND state IN ('STARTING','RUNNING')",
                        params![settled_at, exec.execution_ref],
                    ))?;
                }
                for job_ref in &cancelled_job_refs {
                    db(transaction.execute(
                        "UPDATE task_jobs SET state = 'CANCELLED', \
                         exit_code = COALESCE(exit_code, -15), \
                         completed_at = COALESCE(completed_at, ?1), updated_at = ?1 \
                         WHERE job_ref = ?2",
                        params![settled_at, job_ref],
                    ))?;
                }
                insert_event(
                    &transaction,
                    task_ref,
                    None,
                    "task.cancelled",
                    "exact",
                    Some(&settled_at),
                    &json!({
                        "reason": "CANCELLED_WHILE_WAITING_JOBS",
                        "job_refs": cancelled_job_refs,
                    }),
                )?;
                db(transaction.commit())?;
                drop(connection);

                for job_ref in &cancelled_job_refs {
                    let _ = self.sync_experiment_from_job(job_ref);
                }
                let _ = crate::engine::campaigns::on_task_finished(self, task_ref);
                let converge = crate::engine::repo_steward::on_task_finished(
                    self,
                    task_ref,
                    model::TASK_CANCELLED,
                    None,
                );
                self.record_isolation_completion_footer(
                    task_ref,
                    model::TASK_CANCELLED,
                    converge.as_ref(),
                );
                if let Some(exec) = latest_exec.as_ref() {
                    self.settle_memory_and_capsule_ledger(
                        task_ref,
                        &exec.execution_ref,
                        model::TASK_CANCELLED,
                        None,
                    );
                }
                // Terminal CANCELLED settled here never passes through `finish()`;
                // the connection lock is already released above, so notify once.
                crate::engine::callback_notify::spawn_task_callback(
                    self,
                    task_ref,
                    model::TASK_CANCELLED,
                );
                return Ok(CancelOutcome::Cancelled);
            }
            return Ok(CancelOutcome::Requested);
        }
        if !is_steered {
            cancel_queued_continue_descendants_in_tx(&transaction, task_ref, &now)?;
        }
        db(transaction.execute(
            "UPDATE tasks SET cancel_requested_at = COALESCE(cancel_requested_at, ?1), \
             updated_at = ?1 WHERE task_ref = ?2",
            params![now, task_ref],
        ))?;
        insert_event(
            &transaction,
            task_ref,
            None,
            "engine.cancel.requested",
            "exact",
            Some(&now),
            &json!({}),
        )?;
        db(transaction.commit())?;
        Ok(CancelOutcome::Requested)
    }

    pub fn update_queue_reason(&self, task_ref: &str, reason: Option<&str>) -> Result<()> {
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE tasks SET queue_reason = ?1 WHERE task_ref = ?2 AND state = 'QUEUED'",
            params![reason, task_ref],
        ))?;
        Ok(())
    }

    /// Move a still-queued follow-up onto a different tmux session when the
    /// parent's session is no longer alive. Uniqueness violations keep the
    /// stable `TMUX_SESSION_CONFLICT` code.
    /// Returns `false` when the scheduler already claimed the task; the runner
    /// then owns the session choice and the caller must not create a
    /// placeholder it will never use.
    pub fn retarget_tmux_session(&self, task_ref: &str, session: &str) -> Result<bool> {
        let now = model::now();
        let connection = self.lock()?;
        connection
            .execute(
                "UPDATE tasks SET tmux_session = ?1, updated_at = ?2 \
                 WHERE task_ref = ?3 AND state = 'QUEUED'",
                params![session, now, task_ref],
            )
            .map(|changed| changed > 0)
            .map_err(|error| store_write_error(error, "TMUX_SESSION_CONFLICT"))
    }

    /// Rebind `tasks.tmux_session` for an already-claimed `RUNNING` follow-up
    /// when `FastPath` falls back to an isolated fresh tmux session so the
    /// live parent pane is preserved untouched.
    pub fn rebind_running_tmux_session(&self, task_ref: &str, session: &str) -> Result<bool> {
        let now = model::now();
        let connection = self.lock()?;
        connection
            .execute(
                "UPDATE tasks SET tmux_session = ?1, updated_at = ?2 \
                 WHERE task_ref = ?3 AND state = 'RUNNING'",
                params![session, now, task_ref],
            )
            .map(|changed| changed > 0)
            .map_err(|error| store_write_error(error, "TMUX_SESSION_CONFLICT"))
    }

    /// Persist the prompt the runner actually injected. Follow-up turns decide
    /// between native continuation (raw prompt) and a fresh session with the
    /// upstream summary, so the submit-time value may be provisional.
    pub fn set_effective_prompt(&self, task_ref: &str, effective: &str) -> Result<()> {
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE tasks SET effective_prompt = ?1 WHERE task_ref = ?2",
            params![effective, task_ref],
        ))?;
        Ok(())
    }

    /// Recompute the effective prompt from the parent's latest result at start.
    ///
    /// Follow-up tasks keep their raw prompt: the tmux runner adds the upstream
    /// summary only when it cannot resume the native session.
    pub fn refresh_effective_prompt(&self, task_ref: &str) -> Result<String> {
        let task = self
            .get_task(task_ref)?
            .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
        if task.continue_session {
            return Ok(task.effective_prompt);
        }
        // A task resumed after its managed jobs finished already carries the
        // `[Managed Jobs Summary]` block in `effective_prompt`; recomposing
        // from the parent would silently drop it.
        let jobs_resume: Option<i64> = {
            let connection = self.lock()?;
            db(connection
                .query_row(
                    "SELECT jobs_resume FROM tasks WHERE task_ref = ?1",
                    params![task_ref],
                    |row| row.get(0),
                )
                .optional())?
        };
        if jobs_resume.unwrap_or(0) != 0 {
            return Ok(task.effective_prompt);
        }
        let Some(parent_ref) = task.parent_task_id.as_deref() else {
            return Ok(task.effective_prompt);
        };
        let parent = self.get_task(parent_ref)?;
        let effective = model::compose_prompt(&task.prompt, parent.as_ref());
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE tasks SET effective_prompt = ?1 WHERE task_ref = ?2",
            params![effective, task_ref],
        ))?;
        Ok(effective)
    }

    // ------------------------------------------------------------------
    // Managed long-running jobs (`task_jobs`).
    // ------------------------------------------------------------------

    /// Idempotent registration of one child job. A re-registration keeps any
    /// terminal state already written by a supervisor; only launch facts and
    /// still-active rows are refreshed.
    pub fn register_job(&self, job: &JobRegistration) -> Result<model::JobRow> {
        if !model::job_active(&job.state) && !model::job_terminal(&job.state) {
            return Err("JOB_STATE_INVALID".into());
        }
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        if model::job_active(&job.state) {
            let parent: Option<(String, Option<String>)> = db(transaction
                .query_row(
                    "SELECT state, cancel_requested_at FROM tasks WHERE task_ref = ?1",
                    params![job.task_ref],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .optional())?;
            if let Some((parent_state, cancel_req)) = parent
                && (matches!(
                    parent_state.as_str(),
                    model::TASK_FAILED | model::TASK_CANCELLED
                ) || cancel_req.is_some())
            {
                db(transaction.rollback())?;
                return Err("TASK_CANCELLED".into());
            }
        }
        db(transaction.execute(
            "INSERT INTO task_jobs (job_ref, task_ref, execution_ref, name, command, cwd, pid, \
             pgid, state, log_path, params_json, progress_file, metrics_file, \
             expected_artifacts_json, on_complete_prompt, started_at, updated_at) \
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17) \
             ON CONFLICT(job_ref) DO UPDATE SET \
             pid = COALESCE(excluded.pid, task_jobs.pid), \
             pgid = COALESCE(excluded.pgid, task_jobs.pgid), \
             log_path = COALESCE(excluded.log_path, task_jobs.log_path), \
             state = CASE WHEN task_jobs.state IN ('COMPLETED','FAILED','CANCELLED') \
               THEN task_jobs.state ELSE excluded.state END, \
             updated_at = excluded.updated_at",
            params![
                job.job_ref,
                job.task_ref,
                job.execution_ref,
                job.name,
                job.command,
                job.cwd,
                job.pid,
                job.pgid,
                job.state,
                job.log_path,
                job.params_json,
                job.progress_file,
                job.metrics_file,
                job.expected_artifacts_json,
                job.on_complete_prompt,
                job.started_at,
                now,
            ],
        ))?;
        let row = db(transaction.query_row(
            &format!(
                "SELECT {} FROM task_jobs WHERE job_ref = ?1",
                model::JOB_COLUMNS
            ),
            params![job.job_ref],
            model::job_from_row,
        ))?;
        db(transaction.commit())?;
        Ok(row)
    }

    pub fn get_job(&self, job_ref: &str) -> Result<Option<model::JobRow>> {
        let connection = self.lock()?;
        db(connection
            .query_row(
                &format!(
                    "SELECT {} FROM task_jobs WHERE job_ref = ?1",
                    model::JOB_COLUMNS
                ),
                params![job_ref],
                model::job_from_row,
            )
            .optional())
    }

    pub fn list_jobs_for_task(&self, task_ref: &str) -> Result<Vec<model::JobRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {} FROM task_jobs WHERE task_ref = ?1 \
             ORDER BY started_at ASC, rowid ASC",
            model::JOB_COLUMNS
        )))?;
        let rows = db(statement.query_map(params![task_ref], model::job_from_row))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// Jobs a live supervisor still owns, across every task.
    pub fn list_active_jobs(&self) -> Result<Vec<model::JobRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {} FROM task_jobs WHERE state IN ('STARTING','RUNNING') \
             ORDER BY started_at ASC, rowid ASC",
            model::JOB_COLUMNS
        )))?;
        let rows = db(statement.query_map([], model::job_from_row))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// Tasks parked on managed jobs. The watcher is the only caller.
    pub fn list_waiting_jobs_tasks(&self) -> Result<Vec<TaskRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {TASK_COLUMNS} FROM tasks \
             WHERE state = 'RUNNING' AND stage = 'WAITING_JOBS' \
               AND cancel_requested_at IS NULL \
             ORDER BY updated_at ASC"
        )))?;
        let rows = db(statement.query_map([], model::task_from_row))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// Detached `WAITING_JOBS` tasks carrying `cancel_requested_at` so the
    /// watcher can auto-converge stranded cancellations once child jobs exit.
    pub fn list_cancelling_waiting_jobs_tasks(&self) -> Result<Vec<TaskRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {TASK_COLUMNS} FROM tasks \
             WHERE state = 'RUNNING' AND stage = 'WAITING_JOBS' \
               AND cancel_requested_at IS NOT NULL \
             ORDER BY updated_at ASC"
        )))?;
        let rows = db(statement.query_map([], model::task_from_row))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    pub fn has_active_jobs(&self, task_ref: &str) -> Result<bool> {
        let connection = self.lock()?;
        let count: i64 = db(connection.query_row(
            "SELECT COUNT(*) FROM task_jobs WHERE task_ref = ?1 \
             AND state IN ('STARTING','RUNNING')",
            params![task_ref],
            |row| row.get(0),
        ))?;
        Ok(count > 0)
    }

    /// Refresh sampler-owned columns. `None` leaves the previous value intact;
    /// `progress_json` / `metrics_json` are written verbatim from the files the
    /// agent configured.
    #[allow(clippy::too_many_arguments)]
    pub fn update_job_telemetry(
        &self,
        job_ref: &str,
        pid: Option<i64>,
        pgid: Option<i64>,
        state: Option<&str>,
        cpu_pct: Option<f64>,
        rss_bytes: Option<i64>,
        progress_json: Option<&str>,
        metrics_json: Option<&str>,
    ) -> Result<()> {
        let now = model::now();
        let reporting_process = pid.is_some() || pgid.is_some();
        let kill_target = {
            let mut connection = self.lock()?;
            let transaction =
                db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
            let meta: Option<(String, Option<i64>, Option<i64>, String, Option<String>)> =
                db(transaction
                    .query_row(
                        "SELECT j.state, j.pid, j.pgid, t.state, t.cancel_requested_at \
                         FROM task_jobs j \
                         JOIN tasks t ON t.task_ref = j.task_ref \
                         WHERE j.job_ref = ?1",
                        params![job_ref],
                        |row| {
                            Ok((
                                row.get(0)?,
                                row.get(1)?,
                                row.get(2)?,
                                row.get(3)?,
                                row.get(4)?,
                            ))
                        },
                    )
                    .optional())?;
            let was_active = meta
                .as_ref()
                .is_some_and(|(j_st, _, _, _, _)| model::job_active(j_st));
            let never_recorded_process =
                meta.as_ref().is_some_and(|(_, cur_pid, cur_pgid, _, _)| {
                    cur_pid.is_none() && cur_pgid.is_none()
                });
            let should_signal = was_active || never_recorded_process;
            let parent_cancelling = meta.as_ref().is_some_and(|(j_st, _, _, t_st, cancel_req)| {
                j_st == model::JOB_CANCELLED
                    || matches!(t_st.as_str(), model::TASK_FAILED | model::TASK_CANCELLED)
                    || cancel_req.is_some()
            });
            // Only retire to `CANCELLED` here when the caller is actively attaching a
            // newly spawned `pid`/`pgid` (`loop-job` launch race). Passive `JobWatcher`
            // telemetry ticks (`pid == None && pgid == None`) must leave `state` in
            // `STARTING`/`RUNNING` so `terminate_active_task_jobs` signals the process.
            if parent_cancelling && reporting_process {
                let eff_pid = pid.or_else(|| meta.as_ref().and_then(|(_, p, _, _, _)| *p));
                let eff_pgid = pgid.or_else(|| meta.as_ref().and_then(|(_, _, g, _, _)| *g));
                db(transaction.execute(
                    "UPDATE task_jobs SET pid = COALESCE(?1, pid), pgid = COALESCE(?2, pgid), \
                     state = CASE WHEN state IN ('COMPLETED','FAILED','CANCELLED') THEN state ELSE 'CANCELLED' END, \
                     exit_code = COALESCE(exit_code, -15), \
                     completed_at = COALESCE(completed_at, ?3), updated_at = ?3 \
                     WHERE job_ref = ?4",
                    params![pid, pgid, now, job_ref],
                ))?;
                db(transaction.commit())?;
                Some((should_signal, eff_pid, eff_pgid))
            } else {
                let next_state = if parent_cancelling { None } else { state };
                db(transaction.execute(
                    "UPDATE task_jobs SET pid = COALESCE(?1, pid), pgid = COALESCE(?2, pgid), \
                     state = CASE WHEN state IN ('COMPLETED','FAILED','CANCELLED') THEN state ELSE COALESCE(?3, state) END, \
                     cpu_pct = COALESCE(?4, cpu_pct), \
                     rss_bytes = COALESCE(?5, rss_bytes), \
                     progress_json = COALESCE(?6, progress_json), \
                     metrics_json = COALESCE(?7, metrics_json), updated_at = ?8 \
                     WHERE job_ref = ?9",
                    params![
                        pid,
                        pgid,
                        next_state,
                        cpu_pct,
                        rss_bytes,
                        progress_json,
                        metrics_json,
                        now,
                        job_ref,
                    ],
                ))?;
                db(transaction.commit())?;
                None
            }
        };
        if let Some((should_signal, eff_pid, eff_pgid)) = kill_target {
            if should_signal {
                crate::engine::jobs::terminate_job(eff_pid, eff_pgid);
            }
            return Err("TASK_CANCELLED".into());
        }
        Ok(())
    }

    /// Refresh sampler-owned disk IO throughput columns (`bytes/sec`).
    /// `None` leaves the previously recorded value intact.
    pub fn update_job_io_telemetry(
        &self,
        job_ref: &str,
        io_read_bps: Option<f64>,
        io_write_bps: Option<f64>,
        disk_io_bps: Option<f64>,
    ) -> Result<()> {
        let now = model::now();
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE task_jobs SET io_read_bps = COALESCE(?1, io_read_bps), \
             io_write_bps = COALESCE(?2, io_write_bps), \
             disk_io_bps = COALESCE(?3, disk_io_bps), updated_at = ?4 \
             WHERE job_ref = ?5",
            params![io_read_bps, io_write_bps, disk_io_bps, now, job_ref],
        ))?;
        Ok(())
    }

    /// Force a job row to `CANCELLED`. Used by the explicit `loop-job cancel`
    /// path, where the supervisor may have raced ahead with `FAILED` for the
    /// signal exit; a user-initiated cancel must win.
    pub fn cancel_job(&self, job_ref: &str) -> Result<()> {
        let now = model::now();
        {
            let connection = self.lock()?;
            db(connection.execute(
                "UPDATE task_jobs SET state = 'CANCELLED', exit_code = COALESCE(exit_code, -15), \
                 completed_at = COALESCE(completed_at, ?1), updated_at = ?1 WHERE job_ref = ?2",
                params![now, job_ref],
            ))?;
        }
        let _ = self.sync_experiment_from_job(job_ref);
        Ok(())
    }

    /// Every row written by auto-adoption (`params_json.adopted = true`),
    /// active or terminal. Backs the one-shot sidecar purge.
    pub fn list_adopted_jobs(&self) -> Result<Vec<model::JobRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {} FROM task_jobs \
             WHERE params_json LIKE '%\"adopted\":true%' \
                OR params_json LIKE '%\"adopted\": true%' \
             ORDER BY started_at ASC, rowid ASC",
            model::JOB_COLUMNS
        )))?;
        let rows = db(statement.query_map([], model::job_from_row))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    /// Physically remove one job row and its passive experiment projection.
    ///
    /// Only the auto-adoption sidecar purge uses this: such a row records no
    /// business intent, so retiring it as `CANCELLED` would leave a phantom
    /// `0s exit -15` card on the task panel. Business cancellation keeps using
    /// [`Self::cancel_job`] so its audit trail survives.
    pub fn delete_job(&self, job_ref: &str) -> Result<()> {
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        db(transaction.execute(
            "DELETE FROM experiments WHERE job_ref = ?1",
            params![job_ref],
        ))?;
        db(transaction.execute("DELETE FROM task_jobs WHERE job_ref = ?1", params![job_ref]))?;
        db(transaction.commit())?;
        Ok(())
    }

    /// Write the terminal job state. An already terminal row (a cancel that
    /// raced the supervisor, or a watcher failure) keeps its state but still
    /// records the exit code when one is supplied.
    pub fn finish_job(&self, job_ref: &str, state: &str, exit_code: Option<i64>) -> Result<()> {
        if !model::job_terminal(state) {
            return Err("JOB_STATE_INVALID".into());
        }
        let now = model::now();
        {
            let connection = self.lock()?;
            db(connection.execute(
                "UPDATE task_jobs SET \
                 state = CASE \
                   WHEN state IN ('STARTING','RUNNING') THEN \
                     CASE \
                       WHEN EXISTS ( \
                         SELECT 1 FROM tasks \
                         WHERE tasks.task_ref = task_jobs.task_ref \
                           AND tasks.cancel_requested_at IS NOT NULL \
                       ) THEN 'CANCELLED' \
                       ELSE ?1 \
                     END \
                   ELSE state \
                 END, \
                 exit_code = COALESCE(?2, exit_code), \
                 completed_at = COALESCE(completed_at, ?3), updated_at = ?3 \
                 WHERE job_ref = ?4",
                params![state, exit_code, now, job_ref],
            ))?;
        }
        let _ = self.sync_experiment_from_job(job_ref);
        Ok(())
    }

    // ------------------------------------------------------------------
    // Passive experiment ledger (`experiments`).
    // ------------------------------------------------------------------

    /// Idempotent upsert keyed by `job_ref`. Preserves any existing `verdict`,
    /// `verdict_note`, `strategy_tag` and `hypothesis` already recorded.
    pub fn upsert_experiment(&self, write: &ExperimentWrite) -> Result<model::ExperimentRow> {
        let exp_ref = model::new_exp_ref()?;
        let now = model::now();
        let git_dirty = write.git_dirty.map(i64::from);
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        db(transaction.execute(
            "INSERT INTO experiments (exp_ref, job_ref, task_ref, workspace, project, name, \
             strategy_tag, hypothesis, command, cwd, git_sha, git_branch, git_dirty, state, \
             exit_code, duration_seconds, params_json, metrics_json, artifacts_json, verdict, \
             verdict_note, created_at, updated_at, completed_at) \
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,\
             'EXPLORE',NULL,?20,?21,?22) \
             ON CONFLICT(job_ref) DO UPDATE SET \
             workspace = excluded.workspace, \
             project = excluded.project, \
             name = excluded.name, \
             strategy_tag = COALESCE(experiments.strategy_tag, excluded.strategy_tag), \
             hypothesis = COALESCE(experiments.hypothesis, excluded.hypothesis), \
             command = excluded.command, \
             cwd = excluded.cwd, \
             git_sha = COALESCE(experiments.git_sha, excluded.git_sha), \
             git_branch = COALESCE(experiments.git_branch, excluded.git_branch), \
             git_dirty = COALESCE(experiments.git_dirty, excluded.git_dirty), \
             state = excluded.state, \
             exit_code = COALESCE(excluded.exit_code, experiments.exit_code), \
             duration_seconds = COALESCE(excluded.duration_seconds, experiments.duration_seconds), \
             params_json = COALESCE(excluded.params_json, experiments.params_json), \
             metrics_json = COALESCE(excluded.metrics_json, experiments.metrics_json), \
             artifacts_json = COALESCE(excluded.artifacts_json, experiments.artifacts_json), \
             updated_at = excluded.updated_at, \
             completed_at = COALESCE(excluded.completed_at, experiments.completed_at)",
            params![
                exp_ref,
                write.job_ref,
                write.task_ref,
                write.workspace,
                write.project,
                write.name,
                write.strategy_tag,
                write.hypothesis,
                write.command,
                write.cwd,
                write.git_sha,
                write.git_branch,
                git_dirty,
                write.state,
                write.exit_code,
                write.duration_seconds,
                write.params_json,
                write.metrics_json,
                write.artifacts_json,
                write.created_at,
                now,
                write.completed_at,
            ],
        ))?;
        let row = db(transaction.query_row(
            &format!(
                "SELECT {} FROM experiments WHERE job_ref = ?1",
                model::EXPERIMENT_COLUMNS
            ),
            params![write.job_ref],
            model::experiment_from_row,
        ))?;
        db(transaction.commit())?;
        Ok(row)
    }

    /// Passively sync a `task_jobs` row into `experiments`. Creates a row on
    /// the fly if the job started without any experiment flags.
    pub fn sync_experiment_from_job(&self, job_ref: &str) -> Result<Option<model::ExperimentRow>> {
        let Some(job) = self.get_job(job_ref)? else {
            return Ok(None);
        };
        let task = self.get_task(&job.task_ref)?;
        let (workspace, project) = match task {
            Some(task) => (task.workspace, task.project),
            None => (job.cwd.clone(), model::project_name(Path::new(&job.cwd))),
        };
        let existing = self.get_experiment(job_ref)?;
        if existing.is_none()
            && !crate::engine::experiments::is_experiment_command(
                &job.name,
                &job.command,
                job.params_json.as_deref(),
            )
        {
            return Ok(None);
        }
        let git = if existing
            .as_ref()
            .and_then(|row| row.git_sha.as_ref())
            .is_some()
        {
            crate::engine::experiments::GitSnapshot::default()
        } else {
            crate::engine::experiments::capture_git_snapshot(Path::new(&job.cwd))
        };
        let duration_seconds = model::seconds_between(
            &job.started_at,
            job.completed_at.as_deref().unwrap_or(&job.updated_at),
        );
        let artifacts =
            crate::engine::jobs::verify_artifacts(job.expected_artifacts_json.as_deref());
        let artifacts_json = (!artifacts.is_empty()).then(|| {
            Value::Array(artifacts.iter().map(|check| check.to_json()).collect()).to_string()
        });
        let strategy_tag =
            crate::engine::experiments::infer_strategy_tag(&job.name, &job.command, &job.cwd);
        let row = self.upsert_experiment(&ExperimentWrite {
            job_ref: job.job_ref,
            task_ref: job.task_ref,
            workspace,
            project,
            name: job.name,
            strategy_tag,
            hypothesis: None,
            command: job.command,
            cwd: job.cwd,
            git_sha: git.sha,
            git_branch: git.branch,
            git_dirty: git.dirty,
            state: job.state,
            exit_code: job.exit_code,
            duration_seconds,
            params_json: job.params_json,
            metrics_json: job.metrics_json,
            artifacts_json,
            created_at: job.started_at,
            completed_at: job.completed_at,
        })?;
        Ok(Some(row))
    }

    /// Resolve an experiment by exact `exp_ref` or `job_ref`, with unique
    /// prefix fallback when `reference.len() >= 8`.
    pub fn get_experiment(&self, reference: &str) -> Result<Option<model::ExperimentRow>> {
        let needle = reference.trim();
        if needle.is_empty() {
            return Ok(None);
        }
        let connection = self.lock()?;
        if let Some(exact) = db(connection
            .query_row(
                &format!(
                    "SELECT {} FROM experiments WHERE exp_ref = ?1 OR job_ref = ?1",
                    model::EXPERIMENT_COLUMNS
                ),
                params![needle],
                model::experiment_from_row,
            )
            .optional())?
        {
            return Ok(Some(exact));
        }
        if needle.len() < 8 {
            return Ok(None);
        }
        let prefix = format!("{needle}%");
        let mut statement = db(connection.prepare(&format!(
            "SELECT {} FROM experiments WHERE exp_ref LIKE ?1 OR job_ref LIKE ?1 LIMIT 2",
            model::EXPERIMENT_COLUMNS
        )))?;
        let rows = db(statement.query_map(params![prefix], model::experiment_from_row))?;
        let mut matches = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        match matches.len() {
            0 => Ok(None),
            1 => Ok(Some(matches.remove(0))),
            _ => Err("EXPERIMENT_REF_AMBIGUOUS".into()),
        }
    }

    /// List experiments filtered by workspace/project, tag, verdict or task,
    /// optionally ranked descending by a numeric metric key.
    pub fn list_experiments(&self, filter: &ExperimentFilter) -> Result<Vec<model::ExperimentRow>> {
        let limit = if filter.limit == 0 {
            20
        } else {
            filter.limit.clamp(1, 200)
        };
        let mut clauses: Vec<String> = Vec::new();
        let mut sql_params: Vec<rusqlite::types::Value> = Vec::new();
        if let Some(ws) = filter
            .workspace
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let pattern = format!("%{}%", ws.to_ascii_lowercase());
            sql_params.push(rusqlite::types::Value::Text(pattern.clone()));
            let idx1 = sql_params.len();
            sql_params.push(rusqlite::types::Value::Text(pattern));
            let idx2 = sql_params.len();
            clauses.push(format!(
                "(LOWER(workspace) LIKE ?{idx1} OR LOWER(project) LIKE ?{idx2})"
            ));
        }
        if let Some(tag) = filter
            .strategy_tag
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            sql_params.push(rusqlite::types::Value::Text(tag.to_ascii_lowercase()));
            let idx = sql_params.len();
            clauses.push(format!("LOWER(strategy_tag) = ?{idx}"));
        }
        if let Some(verdict) = filter
            .verdict
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let normalized = model::normalize_experiment_verdict(verdict)?;
            sql_params.push(rusqlite::types::Value::Text(normalized.to_owned()));
            let idx = sql_params.len();
            clauses.push(format!("verdict = ?{idx}"));
        }
        if let Some(task_ref) = filter
            .task_ref
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            sql_params.push(rusqlite::types::Value::Text(task_ref.to_owned()));
            let idx = sql_params.len();
            clauses.push(format!("task_ref = ?{idx}"));
        }
        let where_sql = if clauses.is_empty() {
            String::new()
        } else {
            format!("WHERE {}", clauses.join(" AND "))
        };
        let sort_key = filter
            .sort_metric
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let fetch_limit = if sort_key.is_some() { 500 } else { limit };
        sql_params.push(rusqlite::types::Value::Integer(fetch_limit as i64));
        let limit_idx = sql_params.len();
        let sql = format!(
            "SELECT {} FROM experiments {where_sql} ORDER BY created_at DESC, rowid DESC LIMIT ?{limit_idx}",
            model::EXPERIMENT_COLUMNS
        );
        let mut rows = {
            let connection = self.lock()?;
            let mut statement = db(connection.prepare(&sql))?;
            let mapped = db(statement.query_map(
                rusqlite::params_from_iter(sql_params),
                model::experiment_from_row,
            ))?;
            mapped
                .collect::<rusqlite::Result<Vec<_>>>()
                .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?
        };
        if let Some(metric_key) = sort_key {
            rows.sort_by(|a, b| {
                let va = crate::engine::experiments::extract_metric(
                    a.metrics_json.as_deref(),
                    metric_key,
                );
                let vb = crate::engine::experiments::extract_metric(
                    b.metrics_json.as_deref(),
                    metric_key,
                );
                match (vb, va) {
                    (Some(y), Some(x)) => y
                        .partial_cmp(&x)
                        .unwrap_or(std::cmp::Ordering::Equal)
                        .then_with(|| b.created_at.cmp(&a.created_at)),
                    (Some(_), None) => std::cmp::Ordering::Greater,
                    (None, Some(_)) => std::cmp::Ordering::Less,
                    (None, None) => b.created_at.cmp(&a.created_at),
                }
            });
            rows.truncate(limit);
        }
        Ok(rows)
    }

    /// Annotate an experiment's verdict, note, tag or hypothesis without
    /// altering recorded execution facts.
    pub fn annotate_experiment(
        &self,
        reference: &str,
        verdict: Option<&str>,
        verdict_note: Option<&str>,
        strategy_tag: Option<&str>,
        hypothesis: Option<&str>,
    ) -> Result<model::ExperimentRow> {
        let existing = self
            .get_experiment(reference)?
            .ok_or_else(|| "EXPERIMENT_NOT_FOUND".to_owned())?;
        let next_verdict = match verdict {
            Some(raw) => model::normalize_experiment_verdict(raw)?.to_owned(),
            None => existing.verdict.clone(),
        };
        let next_note = match verdict_note {
            Some(raw) => {
                let trimmed = raw.trim();
                (!trimmed.is_empty()).then(|| trimmed.to_owned())
            }
            None => existing.verdict_note.clone(),
        };
        let next_tag = match strategy_tag {
            Some(raw) => {
                let trimmed = raw.trim();
                (!trimmed.is_empty()).then(|| trimmed.to_owned())
            }
            None => existing.strategy_tag.clone(),
        };
        let next_hypothesis = match hypothesis {
            Some(raw) => {
                let trimmed = raw.trim();
                (!trimmed.is_empty()).then(|| trimmed.to_owned())
            }
            None => existing.hypothesis.clone(),
        };
        let now = model::now();
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE experiments SET verdict = ?1, verdict_note = ?2, strategy_tag = ?3, \
             hypothesis = ?4, updated_at = ?5 WHERE exp_ref = ?6",
            params![
                next_verdict,
                next_note,
                next_tag,
                next_hypothesis,
                now,
                existing.exp_ref,
            ],
        ))?;
        db(connection.query_row(
            &format!(
                "SELECT {} FROM experiments WHERE exp_ref = ?1",
                model::EXPERIMENT_COLUMNS
            ),
            params![existing.exp_ref],
            model::experiment_from_row,
        ))
    }

    /// Most recent `PASS` experiment ("Champion") for the same workspace and
    /// optional strategy tag, excluding `exclude_exp_ref` if provided.
    pub fn latest_champion(
        &self,
        workspace: &str,
        strategy_tag: Option<&str>,
        exclude_exp_ref: Option<&str>,
    ) -> Result<Option<model::ExperimentRow>> {
        let connection = self.lock()?;
        let tag = strategy_tag.map(str::trim).filter(|s| !s.is_empty());
        if let Some(tag) = tag {
            db(connection
                .query_row(
                    &format!(
                        "SELECT {} FROM experiments \
                         WHERE workspace = ?1 AND verdict = 'PASS' \
                           AND LOWER(strategy_tag) = LOWER(?2) \
                           AND (?3 IS NULL OR exp_ref <> ?3) \
                         ORDER BY updated_at DESC, created_at DESC, rowid DESC LIMIT 1",
                        model::EXPERIMENT_COLUMNS
                    ),
                    params![workspace, tag, exclude_exp_ref],
                    model::experiment_from_row,
                )
                .optional())
        } else {
            db(connection
                .query_row(
                    &format!(
                        "SELECT {} FROM experiments \
                         WHERE workspace = ?1 AND verdict = 'PASS' \
                           AND (?2 IS NULL OR exp_ref <> ?2) \
                         ORDER BY updated_at DESC, created_at DESC, rowid DESC LIMIT 1",
                        model::EXPERIMENT_COLUMNS
                    ),
                    params![workspace, exclude_exp_ref],
                    model::experiment_from_row,
                )
                .optional())
        }
    }

    // ------------------------------------------------------------------
    // Multi-round research Campaigns (`campaigns` & `campaign_rounds`).
    // ------------------------------------------------------------------

    pub fn create_campaign(&self, req: CampaignCreate) -> Result<model::CampaignRow> {
        if !model::provider_supported(&req.provider) {
            return Err("PROVIDER_UNSUPPORTED".into());
        }
        if let Some(cp) = req.critic_provider.as_deref()
            && !model::provider_supported(cp)
        {
            return Err("CRITIC_PROVIDER_UNSUPPORTED".into());
        }
        let goal = req.goal.trim().to_owned();
        if goal.is_empty() {
            return Err("CAMPAIGN_GOAL_REQUIRED".into());
        }
        let workspace = model::normalize_workspace(&req.workspace)?
            .to_string_lossy()
            .into_owned();
        let project = model::project_name(Path::new(&workspace));
        let title = req
            .title
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| model::default_title(&goal));
        let execution_mode =
            model::resolve_execution_mode(&req.provider, req.execution_mode.as_deref())?;
        let campaign_ref = model::new_campaign_ref()?;
        let max_rounds = req.max_rounds.clamp(1, 100);
        let max_wall_time_s = req.max_wall_time_s.max(0);
        let max_no_improve_streak = req.max_no_improve_streak.max(0);
        let now = model::now();

        let connection = self.lock()?;
        db(connection.execute(
            "INSERT INTO campaigns (campaign_ref, workspace, project, title, goal, strategy_tag, \
             provider, model, critic_provider, critic_model, execution_mode, state, \
             current_round, current_stage, max_rounds, max_wall_time_s, max_no_improve_streak, \
             no_improve_streak, funnel_stages_json, primary_metric, created_at, updated_at) \
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,'RUNNING',1,1,?12,?13,?14,0,?15,?16,?17,?17)",
            params![
                campaign_ref,
                workspace,
                project,
                title,
                goal,
                req.strategy_tag,
                req.provider,
                req.model,
                req.critic_provider,
                req.critic_model,
                execution_mode,
                max_rounds,
                max_wall_time_s,
                max_no_improve_streak,
                req.funnel_stages_json,
                req.primary_metric,
                now,
            ],
        ))?;
        db(connection.query_row(
            &format!(
                "SELECT {} FROM campaigns WHERE campaign_ref = ?1",
                model::CAMPAIGN_COLUMNS
            ),
            params![campaign_ref],
            model::campaign_from_row,
        ))
    }

    pub fn get_campaign(&self, reference: &str) -> Result<Option<model::CampaignRow>> {
        let needle = reference.trim();
        if needle.is_empty() {
            return Ok(None);
        }
        let connection = self.lock()?;
        if let Some(exact) = db(connection
            .query_row(
                &format!(
                    "SELECT {} FROM campaigns WHERE campaign_ref = ?1",
                    model::CAMPAIGN_COLUMNS
                ),
                params![needle],
                model::campaign_from_row,
            )
            .optional())?
        {
            return Ok(Some(exact));
        }
        if needle.len() < 8 {
            return Ok(None);
        }
        let prefix = format!("{needle}%");
        let mut statement = db(connection.prepare(&format!(
            "SELECT {} FROM campaigns WHERE campaign_ref LIKE ?1 LIMIT 2",
            model::CAMPAIGN_COLUMNS
        )))?;
        let rows = db(statement.query_map(params![prefix], model::campaign_from_row))?;
        let mut matches = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        match matches.len() {
            0 => Ok(None),
            1 => Ok(Some(matches.remove(0))),
            _ => Err("CAMPAIGN_REF_AMBIGUOUS".into()),
        }
    }

    pub fn list_campaigns(&self, filter: &CampaignFilter) -> Result<Vec<model::CampaignRow>> {
        let limit = if filter.limit == 0 {
            20
        } else {
            filter.limit.clamp(1, 200)
        };
        let mut clauses: Vec<String> = Vec::new();
        let mut sql_params: Vec<rusqlite::types::Value> = Vec::new();
        if let Some(state) = filter
            .state
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            sql_params.push(rusqlite::types::Value::Text(state.to_ascii_uppercase()));
            let idx = sql_params.len();
            clauses.push(format!("state = ?{idx}"));
        }
        if let Some(ws) = filter
            .workspace
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let pattern = format!("%{}%", ws.to_ascii_lowercase());
            sql_params.push(rusqlite::types::Value::Text(pattern.clone()));
            let idx1 = sql_params.len();
            sql_params.push(rusqlite::types::Value::Text(pattern));
            let idx2 = sql_params.len();
            clauses.push(format!(
                "(LOWER(workspace) LIKE ?{idx1} OR LOWER(project) LIKE ?{idx2})"
            ));
        }
        let where_sql = if clauses.is_empty() {
            String::new()
        } else {
            format!("WHERE {}", clauses.join(" AND "))
        };
        sql_params.push(rusqlite::types::Value::Integer(limit as i64));
        let limit_idx = sql_params.len();
        let sql = format!(
            "SELECT {} FROM campaigns {where_sql} ORDER BY updated_at DESC, created_at DESC LIMIT ?{limit_idx}",
            model::CAMPAIGN_COLUMNS
        );
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&sql))?;
        let rows = db(statement.query_map(
            rusqlite::params_from_iter(sql_params),
            model::campaign_from_row,
        ))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    pub fn record_campaign_round(
        &self,
        round: &CampaignRoundCreate,
    ) -> Result<model::CampaignRoundRow> {
        let now = model::now();
        let connection = self.lock()?;
        db(connection.execute(
            "INSERT INTO campaign_rounds (campaign_ref, round_num, stage, role, task_ref, \
             worktree_path, git_branch, created_at) VALUES (?1,?2,?3,?4,?5,?6,?7,?8)",
            params![
                round.campaign_ref,
                round.round_num,
                round.stage,
                round.role,
                round.task_ref,
                round.worktree_path,
                round.git_branch,
                now,
            ],
        ))?;
        db(connection.query_row(
            &format!(
                "SELECT {} FROM campaign_rounds WHERE task_ref = ?1",
                model::CAMPAIGN_ROUND_COLUMNS
            ),
            params![round.task_ref],
            model::campaign_round_from_row,
        ))
    }

    pub fn get_campaign_round_by_task(
        &self,
        task_ref: &str,
    ) -> Result<Option<model::CampaignRoundRow>> {
        let connection = self.lock()?;
        db(connection
            .query_row(
                &format!(
                    "SELECT {} FROM campaign_rounds WHERE task_ref = ?1",
                    model::CAMPAIGN_ROUND_COLUMNS
                ),
                params![task_ref],
                model::campaign_round_from_row,
            )
            .optional())
    }

    pub fn list_campaign_rounds(&self, campaign_ref: &str) -> Result<Vec<model::CampaignRoundRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {} FROM campaign_rounds WHERE campaign_ref = ?1 \
             ORDER BY round_num ASC, id ASC",
            model::CAMPAIGN_ROUND_COLUMNS
        )))?;
        let rows = db(statement.query_map(params![campaign_ref], model::campaign_round_from_row))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    pub fn complete_campaign_round(
        &self,
        task_ref: &str,
        decision_action: Option<&str>,
        decision_json: Option<&str>,
        metric_value: Option<f64>,
    ) -> Result<()> {
        let now = model::now();
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE campaign_rounds SET decision_action = COALESCE(?1, decision_action), \
             decision_json = COALESCE(?2, decision_json), \
             metric_value = COALESCE(?3, metric_value), \
             completed_at = COALESCE(completed_at, ?4) WHERE task_ref = ?5",
            params![decision_action, decision_json, metric_value, now, task_ref],
        ))?;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_campaign_progress(
        &self,
        campaign_ref: &str,
        state: &str,
        current_round: i64,
        current_stage: i64,
        no_improve_streak: i64,
        best_metric: Option<f64>,
        best_exp_ref: Option<&str>,
        active_task_ref: Option<&str>,
        critic_task_ref: Option<&str>,
        last_decision_json: Option<&str>,
        stop_reason: Option<&str>,
    ) -> Result<model::CampaignRow> {
        let now = model::now();
        let completed_at = model::campaign_terminal(state).then(|| now.clone());
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE campaigns SET state = ?1, current_round = ?2, current_stage = ?3, \
             no_improve_streak = ?4, best_metric = ?5, best_exp_ref = ?6, \
             active_task_ref = ?7, critic_task_ref = ?8, \
             last_decision_json = COALESCE(?9, last_decision_json), \
             stop_reason = ?10, updated_at = ?11, \
             completed_at = COALESCE(?12, completed_at) WHERE campaign_ref = ?13",
            params![
                state,
                current_round,
                current_stage,
                no_improve_streak,
                best_metric,
                best_exp_ref,
                active_task_ref,
                critic_task_ref,
                last_decision_json,
                stop_reason,
                now,
                completed_at,
                campaign_ref,
            ],
        ))?;
        db(connection.query_row(
            &format!(
                "SELECT {} FROM campaigns WHERE campaign_ref = ?1",
                model::CAMPAIGN_COLUMNS
            ),
            params![campaign_ref],
            model::campaign_from_row,
        ))
    }

    /// Park a RUNNING task on its live jobs. The execution that ended is
    /// `COMPLETED`; the task itself stays `RUNNING` at
    /// `stage = WAITING_JOBS`, which is what frees the scheduler slot without
    /// pretending the work is over.
    pub fn set_waiting_jobs(&self, task_ref: &str, execution_ref: &str) -> Result<bool> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        db(transaction.execute(
            "UPDATE executions SET state = 'COMPLETED', completed_at = ?1 \
             WHERE execution_ref = ?2 AND state IN ('STARTING','RUNNING')",
            params![now, execution_ref],
        ))?;
        let changed = db(transaction.execute(
            "UPDATE tasks SET state = 'RUNNING', stage = 'WAITING_JOBS', completed_at = NULL, \
             updated_at = ?1, last_progress_at = ?1, queue_reason = NULL \
             WHERE task_ref = ?2 AND state = 'RUNNING'",
            params![now, task_ref],
        ))?;
        if changed > 0 {
            insert_event(
                &transaction,
                task_ref,
                Some(execution_ref),
                "task.waiting_jobs",
                "exact",
                Some(&now),
                &json!({"execution_ref": execution_ref}),
            )?;
        }
        db(transaction.commit())?;
        Ok(changed > 0)
    }

    /// Move a `RUNNING` task between non-terminal stages without touching its
    /// execution or terminal fields.
    ///
    /// Used when a provider turn ended but its background work is still alive:
    /// the task is parked at `stage = WAITING_JOBS` while the *same* execution
    /// keeps watching the transcript, and returns to `stage = RUNNING` when the
    /// `<task-notification>` resumes the session. `state` stays `RUNNING` so
    /// admission, workspace exclusion and every read projection stay truthful.
    pub fn set_stage(&self, task_ref: &str, stage: &str) -> Result<bool> {
        let stage = model::validate_running_task_stage(stage)?;
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let changed = db(transaction.execute(
            "UPDATE tasks SET stage = ?1, updated_at = ?2, last_progress_at = ?2 \
             WHERE task_ref = ?3 AND state = 'RUNNING' AND stage <> ?1",
            params![stage, now, task_ref],
        ))?;
        if changed > 0 {
            insert_event(
                &transaction,
                task_ref,
                None,
                "task.stage_changed",
                "exact",
                Some(&now),
                &json!({"stage": stage}),
            )?;
        }
        db(transaction.commit())?;
        Ok(changed > 0)
    }

    /// Promote a `COMPLETED` managed tmux task back to `RUNNING` /
    /// `WAITING_JOBS` when the job watcher adopts a live workload that still
    /// belongs to it. Without this the sidebar keeps the green check while a
    /// background job is visibly running.
    pub fn reopen_for_jobs(&self, task_ref: &str) -> Result<bool> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let changed = db(transaction.execute(
            "UPDATE tasks SET state = 'RUNNING', stage = 'WAITING_JOBS', completed_at = NULL, \
             updated_at = ?1, last_progress_at = ?1, \
             error_code = NULL, error_message = NULL, retry_required = 0, result_status = NULL \
             WHERE task_ref = ?2 AND state = 'COMPLETED' AND execution_mode = 'tmux' \
               AND cancel_requested_at IS NULL",
            params![now, task_ref],
        ))?;
        if changed > 0 {
            insert_event(
                &transaction,
                task_ref,
                None,
                "task.reopened_for_jobs",
                "exact",
                Some(&now),
                &json!({"reason": "ACTIVE_JOB_ADOPTED"}),
            )?;
        }
        db(transaction.commit())?;
        Ok(changed > 0)
    }

    /// Continue a `WAITING_JOBS` task once every job has reached a terminal
    /// state. The same `task_ref` is re-queued for `attempt + 1` and the
    /// structured job summary is appended to `effective_prompt`.
    pub fn resume_from_jobs(&self, task_ref: &str) -> Result<Option<String>> {
        let Some(task) = self.get_task(task_ref)? else {
            return Ok(None);
        };
        if !(task.state == model::TASK_RUNNING
            && task.stage == model::STAGE_WAITING_JOBS
            && task.cancel_requested_at.is_none())
        {
            return Ok(None);
        }
        let jobs = self.list_jobs_for_task(task_ref)?;
        if jobs.iter().any(|job| model::job_active(&job.state)) {
            return Ok(None);
        }
        let mut notes: std::collections::BTreeMap<String, Vec<String>> =
            std::collections::BTreeMap::new();
        for job in &jobs {
            if let Ok(Some(exp)) = self.get_experiment(&job.job_ref) {
                let mut lines = Vec::new();
                if let Some(report) = crate::engine::experiments::evaluate_gates(&exp) {
                    lines.push(report.summary_line());
                }
                if let Ok(Some(champ)) = self.latest_champion(
                    &exp.workspace,
                    exp.strategy_tag.as_deref(),
                    Some(&exp.exp_ref),
                ) && let Some(delta_line) =
                    crate::engine::experiments::champion_delta_line(&exp, &champ)
                {
                    lines.push(delta_line);
                }
                if !lines.is_empty() {
                    notes.insert(job.job_ref.clone(), lines);
                }
            }
        }
        let summary = crate::engine::jobs::summary_block_with_notes(&task, &jobs, &notes);
        let effective = format!("{}\n\n{}", task.effective_prompt, summary);
        crate::engine::jobs::cap_prompt(&effective)?;
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let changed = db(transaction.execute(
            "UPDATE tasks SET state = 'QUEUED', stage = 'QUEUED', effective_prompt = ?1, \
             jobs_resume = 1, completed_at = NULL, updated_at = ?2, last_progress_at = ?2, \
             queue_reason = NULL WHERE task_ref = ?3 AND state = 'RUNNING' \
             AND stage = 'WAITING_JOBS' AND cancel_requested_at IS NULL",
            params![effective, now, task_ref],
        ))?;
        if changed > 0 {
            insert_event(
                &transaction,
                task_ref,
                None,
                "task.resumed_from_jobs",
                "exact",
                Some(&now),
                &json!({
                    "job_refs": jobs.iter().map(|job| job.job_ref.clone()).collect::<Vec<_>>(),
                    "summary_bytes": summary.len(),
                }),
            )?;
        }
        db(transaction.commit())?;
        Ok((changed > 0).then_some(effective))
    }

    /// Terminate every active job of a task and mark the rows `CANCELLED`.
    /// Signals are sent to the process group after the transaction commits so
    /// the store lock is never held while a process is dying.
    fn terminate_active_task_jobs(&self, task_ref: &str) -> Result<Vec<String>> {
        let mut signaled_refs = Vec::new();
        for _ in 0..4 {
            let active = {
                let connection = self.lock()?;
                let mut statement = db(connection.prepare(
                    "SELECT job_ref, pid, pgid FROM task_jobs WHERE task_ref = ?1 \
                     AND state IN ('STARTING','RUNNING') \
                     ORDER BY started_at ASC, rowid ASC",
                ))?;
                let rows = db(statement.query_map(params![task_ref], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, Option<i64>>(1)?,
                        row.get::<_, Option<i64>>(2)?,
                    ))
                }))?;
                rows.collect::<rusqlite::Result<Vec<_>>>()
                    .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?
            };
            let unsignaled: Vec<(String, Option<i64>, Option<i64>)> = active
                .into_iter()
                .filter(|(job_ref, pid, pgid)| {
                    (pid.is_some() || pgid.is_some())
                        && !signaled_refs.iter().any(|existing| existing == job_ref)
                })
                .collect();
            if unsignaled.is_empty() {
                break;
            }
            for (job_ref, pid, pgid) in unsignaled {
                crate::engine::jobs::terminate_job(pid, pgid);
                signaled_refs.push(job_ref);
            }
        }
        Ok(signaled_refs)
    }

    /// Terminate every active job of a task while keeping the store lock unheld
    /// during process teardown, then mark the rows `CANCELLED`.
    pub fn cancel_task_jobs(&self, task_ref: &str, reason: &str) -> Result<usize> {
        let mut signaled_refs = self.terminate_active_task_jobs(task_ref)?;
        for _ in 0..4 {
            let now = model::now();
            let mut connection = self.lock()?;
            let transaction =
                db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
            let residual: Vec<(String, Option<i64>, Option<i64>)> = {
                let mut statement = db(transaction.prepare(
                    "SELECT job_ref, pid, pgid FROM task_jobs WHERE task_ref = ?1 \
                     AND state IN ('STARTING','RUNNING') \
                     ORDER BY started_at ASC, rowid ASC",
                ))?;
                let rows = db(statement.query_map(params![task_ref], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, Option<i64>>(1)?,
                        row.get::<_, Option<i64>>(2)?,
                    ))
                }))?;
                rows.collect::<rusqlite::Result<Vec<_>>>()
                    .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?
            };
            let unsignaled: Vec<(String, Option<i64>, Option<i64>)> = residual
                .iter()
                .filter(|(jref, pid, pgid)| {
                    (pid.is_some() || pgid.is_some())
                        && !signaled_refs.iter().any(|existing| existing == jref)
                })
                .cloned()
                .collect();
            if !unsignaled.is_empty() {
                db(transaction.rollback())?;
                drop(connection);
                for (jref, pid, pgid) in unsignaled {
                    crate::engine::jobs::terminate_job(pid, pgid);
                    if !signaled_refs.iter().any(|existing| existing == &jref) {
                        signaled_refs.push(jref);
                    }
                }
                continue;
            }
            let mut cancelled_refs = signaled_refs;
            for (job_ref, _, _) in residual {
                if !cancelled_refs.iter().any(|existing| existing == &job_ref) {
                    cancelled_refs.push(job_ref);
                }
            }
            for job_ref in &cancelled_refs {
                db(transaction.execute(
                    "UPDATE task_jobs SET state = 'CANCELLED', exit_code = COALESCE(exit_code, -15), \
                     completed_at = COALESCE(completed_at, ?1), updated_at = ?1 WHERE job_ref = ?2",
                    params![now, job_ref],
                ))?;
            }
            if !cancelled_refs.is_empty() {
                insert_event(
                    &transaction,
                    task_ref,
                    None,
                    "task.jobs_cancelled",
                    "exact",
                    Some(&now),
                    &json!({
                        "reason": reason,
                        "job_refs": cancelled_refs,
                    }),
                )?;
            }
            db(transaction.commit())?;
            drop(connection);
            for job_ref in &cancelled_refs {
                let _ = self.sync_experiment_from_job(job_ref);
            }
            return Ok(cancelled_refs.len());
        }
        Ok(0)
    }

    /// Recover interrupted tasks/executions using the default `tmux` binary.
    pub fn recover_interrupted(&self) -> Result<usize> {
        self.recover_interrupted_with_tmux("tmux")
    }

    /// Recover tasks/executions across an engine restart without killing or
    /// falsely failing live `tmux` turns and detached/foreground `task_jobs`.
    pub fn recover_interrupted_with_tmux(&self, tmux_bin: &str) -> Result<usize> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;

        // 1. Rebind any active `task_jobs` (and matching `experiments`) that
        // attached to a terminal ancestor turn due to an inherited `LOOP_TASK_REF`
        // inside a reused multi-turn `tmux` pane.
        let misattached_jobs: Vec<(String, String)> = {
            let mut stmt = db(transaction.prepare(
                "SELECT j.job_ref, j.task_ref FROM task_jobs j \
                 JOIN tasks t ON t.task_ref = j.task_ref \
                 WHERE j.state IN ('STARTING','RUNNING') \
                   AND t.state IN ('COMPLETED','FAILED','CANCELLED')",
            ))?;
            let rows = db(stmt.query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            }))?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
                .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?
        };
        for (job_ref, old_task_ref) in &misattached_jobs {
            if let Some((active_task_ref, active_exec_ref)) =
                resolve_active_turn_in_tx(&transaction, old_task_ref, None)?
                && active_task_ref != *old_task_ref
            {
                db(transaction.execute(
                    "UPDATE task_jobs SET task_ref = ?1, \
                     execution_ref = COALESCE(?2, execution_ref), updated_at = ?3 \
                     WHERE job_ref = ?4",
                    params![active_task_ref, active_exec_ref, now, job_ref],
                ))?;
                db(transaction.execute(
                    "UPDATE experiments SET task_ref = ?1, updated_at = ?2 WHERE job_ref = ?3",
                    params![active_task_ref, now, job_ref],
                ))?;
                insert_event(
                    &transaction,
                    &active_task_ref,
                    active_exec_ref.as_deref(),
                    "engine.recovered",
                    "exact",
                    Some(&now),
                    &json!({
                        "outcome": "REBOUND_ACTIVE_JOB",
                        "job_ref": job_ref,
                        "from_task_ref": old_task_ref,
                    }),
                )?;
            }
        }

        // 2. Heal split-brain rows where `tasks.state = 'RUNNING'` while the
        // latest execution carries a stale `FAILED (ENGINE_RESTARTED)` or
        // `tasks.retry_required != 0`.
        let split_brain: Vec<(String, Option<String>, bool)> = {
            let mut stmt = db(transaction.prepare(
                "SELECT t.task_ref, e.execution_ref, \
                   COALESCE(e.state = 'FAILED' AND e.error_code = 'ENGINE_RESTARTED', 0) \
                 FROM tasks t \
                 LEFT JOIN executions e ON e.task_ref = t.task_ref \
                   AND e.attempt = (SELECT MAX(e2.attempt) FROM executions e2 WHERE e2.task_ref = t.task_ref) \
                 WHERE t.state = 'RUNNING' AND t.stage <> 'WAITING_JOBS' \
                   AND (t.retry_required <> 0 OR t.error_code IS NOT NULL \
                        OR (e.state = 'FAILED' AND e.error_code = 'ENGINE_RESTARTED'))",
            ))?;
            let rows = db(stmt.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, Option<String>>(1)?,
                    row.get::<_, i64>(2)? != 0,
                ))
            }))?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
                .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?
        };
        for (task_ref, exec_ref, exec_restarted_failed) in &split_brain {
            db(transaction.execute(
                "UPDATE tasks SET error_code = NULL, error_message = NULL, \
                 retry_required = 0, result_status = NULL, completed_at = NULL, \
                 updated_at = ?1 WHERE task_ref = ?2",
                params![now, task_ref],
            ))?;
            if *exec_restarted_failed && let Some(execution_ref) = exec_ref.as_deref() {
                // Re-open into RUNNING so Step 4 below applies unified completion
                // evidence and live tmux/PID liveness verification.
                db(transaction.execute(
                    "UPDATE executions SET state = 'RUNNING', completed_at = NULL, \
                     error_code = NULL WHERE execution_ref = ?1",
                    params![execution_ref],
                ))?;
            }
        }

        // 3. A WAITING_JOBS task has no live execution row (the turn that started
        // the jobs is already COMPLETED), so it is recovered separately: keep
        // the task parked while a supervised job process still lives, converge
        // cancelling tasks to CANCELLED, and fail genuinely interrupted tasks.
        let mut deferred_cancel_waiting: Vec<String> = Vec::new();
        // Terminal rows recovered here bypass `finish()`, so collect their
        // callback events and dispatch them only after the SQLite lock is
        // released below.
        let mut recovered_callbacks: Vec<(String, &'static str)> = Vec::new();
        let waiting: Vec<(String, Option<String>)> = {
            let mut statement = db(transaction.prepare(
                "SELECT task_ref, cancel_requested_at FROM tasks \
                 WHERE state = 'RUNNING' AND stage = 'WAITING_JOBS'",
            ))?;
            let rows = db(statement.query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, Option<String>>(1)?))
            }))?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
                .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?
        };
        for (task_ref, cancel_requested_at) in &waiting {
            let live_execution: bool = db(transaction.query_row(
                "SELECT EXISTS(SELECT 1 FROM executions WHERE task_ref = ?1 \
                   AND state IN ('STARTING','RUNNING'))",
                params![task_ref],
                |row| row.get(0),
            ))?;
            if live_execution {
                continue;
            }
            let (live, jobs) = live_task_jobs_in_tx(&transaction, task_ref)?;
            if live {
                db(transaction.execute(
                    "UPDATE tasks SET error_code = NULL, error_message = NULL, \
                     retry_required = 0 WHERE task_ref = ?1",
                    params![task_ref],
                ))?;
                insert_event(
                    &transaction,
                    task_ref,
                    None,
                    "engine.recovered",
                    "unknown",
                    Some(&now),
                    &json!({"stage": "WAITING_JOBS", "preserved_jobs": jobs.len()}),
                )?;
                if cancel_requested_at.is_some() {
                    deferred_cancel_waiting.push(task_ref.clone());
                }
                continue;
            }
            if cancel_requested_at.is_some() {
                for (job_ref, _, _) in &jobs {
                    db(transaction.execute(
                        "UPDATE task_jobs SET state = 'CANCELLED', \
                         exit_code = COALESCE(exit_code, -15), completed_at = ?1, \
                         updated_at = ?1 WHERE job_ref = ?2 AND state IN ('STARTING','RUNNING')",
                        params![now, job_ref],
                    ))?;
                }
                db(transaction.execute(
                    "UPDATE tasks SET state = 'CANCELLED', stage = 'CANCELLED', completed_at = ?1, \
                     updated_at = ?1, last_progress_at = ?1, result_status = 'CANCELLED', \
                     error_code = NULL, error_message = NULL, retry_required = 0, \
                     queue_reason = NULL WHERE task_ref = ?2",
                    params![now, task_ref],
                ))?;
                insert_event(
                    &transaction,
                    task_ref,
                    None,
                    "engine.recovered",
                    "exact",
                    Some(&now),
                    &json!({"outcome": "CANCELLED", "stage": "WAITING_JOBS"}),
                )?;
                recovered_callbacks.push((task_ref.clone(), model::TASK_CANCELLED));
                continue;
            }
            for (job_ref, _, _) in &jobs {
                db(transaction.execute(
                    "UPDATE task_jobs SET state = 'FAILED', exit_code = -1, completed_at = ?1, \
                     updated_at = ?1 WHERE job_ref = ?2 AND state IN ('STARTING','RUNNING')",
                    params![now, job_ref],
                ))?;
            }
            db(transaction.execute(
                "UPDATE tasks SET state = 'FAILED', stage = 'FAILED', completed_at = ?1, \
                 updated_at = ?1, last_progress_at = ?1, error_code = 'ENGINE_RESTARTED', \
                 retry_required = 1, queue_reason = NULL WHERE task_ref = ?2",
                params![now, task_ref],
            ))?;
            insert_event(
                &transaction,
                task_ref,
                None,
                "engine.recovered",
                "unknown",
                Some(&now),
                &json!({"error_code": "ENGINE_RESTARTED", "stage": "WAITING_JOBS"}),
            )?;
            recovered_callbacks.push((task_ref.clone(), model::TASK_FAILED));
        }

        // 4. Inspect unfinished executions: complete if terminal evidence already
        // landed on disk, preserve RUNNING if the tmux pane / provider PID survived
        // in its own cgroup/scope, park at WAITING_JOBS if only detached jobs remain
        // alive, and fail with ENGINE_RESTARTED only when genuinely dead.
        #[allow(clippy::type_complexity)]
        let interrupted: Vec<(
            String,
            String,
            String,
            Option<String>,
            String,
            Option<String>,
            Option<i64>,
            String,
            bool,
            Option<String>,
        )> = {
            let mut statement = db(transaction.prepare(
                "SELECT e.task_ref, e.execution_ref, e.provider, e.provider_handle, \
                   e.execution_mode, COALESCE(e.tmux_session, t.tmux_session), e.pid, \
                   t.prompt, t.continue_session, e.started_at \
                 FROM executions e \
                 JOIN tasks t ON t.task_ref = e.task_ref \
                 WHERE e.state IN ('STARTING','RUNNING')",
            ))?;
            let rows = db(statement.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, Option<String>>(3)?,
                    row.get::<_, String>(4)?,
                    row.get::<_, Option<String>>(5)?,
                    row.get::<_, Option<i64>>(6)?,
                    row.get::<_, String>(7)?,
                    row.get::<_, i64>(8)? != 0,
                    row.get::<_, Option<String>>(9)?,
                ))
            }))?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
                .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?
        };
        let agy_hook_root = self
            .path
            .parent()
            .map(|parent| parent.join("runs"))
            .unwrap_or_else(|| PathBuf::from("/tmp"));
        for (
            task_ref,
            execution_ref,
            provider,
            provider_handle,
            execution_mode,
            tmux_session,
            pid,
            task_prompt,
            continue_session,
            started_at,
        ) in &interrupted
        {
            let (live_jobs, active_jobs) = live_task_jobs_in_tx(&transaction, task_ref)?;
            if let Some((source, result_text)) = recover_completed_evidence(
                &transaction,
                &agy_hook_root,
                &self.pi_session_dir,
                task_ref,
                execution_ref,
                provider,
                provider_handle.as_deref(),
                started_at.as_deref(),
                task_prompt,
                *continue_session,
            )? {
                if live_jobs {
                    db(transaction.execute(
                        "UPDATE executions SET state = 'COMPLETED', completed_at = ?1, \
                         error_code = NULL WHERE execution_ref = ?2",
                        params![now, execution_ref],
                    ))?;
                    db(transaction.execute(
                        "UPDATE tasks SET state = 'RUNNING', stage = 'WAITING_JOBS', \
                         completed_at = NULL, updated_at = ?1, last_progress_at = ?1, \
                         error_code = NULL, error_message = NULL, retry_required = 0, \
                         queue_reason = NULL WHERE task_ref = ?2",
                        params![now, task_ref],
                    ))?;
                    insert_event(
                        &transaction,
                        task_ref,
                        Some(execution_ref),
                        "engine.recovered",
                        "exact",
                        Some(&now),
                        &json!({"outcome": "WAITING_JOBS", "source": source}),
                    )?;
                    continue;
                }
                let text_opt = (!result_text.trim().is_empty()).then_some(result_text);
                db(transaction.execute(
                    "UPDATE executions SET state = 'COMPLETED', completed_at = ?1, \
                     error_code = NULL WHERE execution_ref = ?2",
                    params![now, execution_ref],
                ))?;
                db(transaction.execute(
                    "UPDATE tasks SET state = 'COMPLETED', stage = 'COMPLETED', \
                     cancel_requested_at = NULL, completed_at = ?1, \
                     updated_at = ?1, last_progress_at = ?1, result_status = 'PASS', \
                     result_text = COALESCE(?2, result_text), error_code = NULL, \
                     error_message = NULL, retry_required = 0, queue_reason = NULL \
                     WHERE task_ref = ?3",
                    params![now, text_opt, task_ref],
                ))?;
                insert_event(
                    &transaction,
                    task_ref,
                    Some(execution_ref),
                    "engine.recovered",
                    "exact",
                    Some(&now),
                    &json!({"outcome": "COMPLETED", "source": source}),
                )?;
                continue;
            }

            let pid_alive = pid.is_some_and(crate::engine::jobs::process_alive);
            let live_pane = if execution_mode == model::MODE_TMUX {
                tmux_session.as_deref().and_then(|session| {
                    if !tmux::has_session(tmux_bin, session).unwrap_or(false) {
                        return None;
                    }
                    let state = tmux::pane_state(tmux_bin, session).ok()?;
                    (!state.pane_dead).then_some(state)
                })
            } else {
                None
            };
            let pane_alive = live_pane.is_some();

            if execution_mode == model::MODE_TMUX && (pid_alive || pane_alive) {
                let fresh_pid = live_pane.as_ref().and_then(|p| p.pane_pid).or(*pid);
                let fresh_pane = live_pane.as_ref().and_then(|p| p.pane_id.clone());
                db(transaction.execute(
                    "UPDATE executions SET state = 'RUNNING', completed_at = NULL, \
                     error_code = NULL, pid = COALESCE(?1, pid), \
                     tmux_pane = COALESCE(?2, tmux_pane) WHERE execution_ref = ?3",
                    params![fresh_pid, fresh_pane, execution_ref],
                ))?;
                db(transaction.execute(
                    "UPDATE tasks SET state = 'RUNNING', \
                     stage = CASE WHEN stage = 'WAITING_INPUT' THEN 'WAITING_INPUT' ELSE 'RUNNING' END, \
                     completed_at = NULL, updated_at = ?1, last_progress_at = ?1, \
                     error_code = NULL, error_message = NULL, retry_required = 0, \
                     result_status = NULL, queue_reason = NULL WHERE task_ref = ?2",
                    params![now, task_ref],
                ))?;
                insert_event(
                    &transaction,
                    task_ref,
                    Some(execution_ref),
                    "engine.recovered",
                    "exact",
                    Some(&now),
                    &json!({
                        "outcome": "PRESERVED_RUNNING",
                        "pid_alive": pid_alive,
                        "pane_alive": pane_alive,
                        "live_jobs": live_jobs,
                    }),
                )?;
                continue;
            }

            if live_jobs {
                db(transaction.execute(
                    "UPDATE executions SET state = 'COMPLETED', completed_at = ?1, \
                     error_code = NULL WHERE execution_ref = ?2",
                    params![now, execution_ref],
                ))?;
                db(transaction.execute(
                    "UPDATE tasks SET state = 'RUNNING', stage = 'WAITING_JOBS', \
                     completed_at = NULL, updated_at = ?1, last_progress_at = ?1, \
                     error_code = NULL, error_message = NULL, retry_required = 0, \
                     queue_reason = NULL WHERE task_ref = ?2",
                    params![now, task_ref],
                ))?;
                insert_event(
                    &transaction,
                    task_ref,
                    Some(execution_ref),
                    "engine.recovered",
                    "exact",
                    Some(&now),
                    &json!({
                        "outcome": "WAITING_JOBS",
                        "preserved_jobs": active_jobs.len(),
                    }),
                )?;
                continue;
            }

            for (job_ref, _, _) in &active_jobs {
                db(transaction.execute(
                    "UPDATE task_jobs SET state = 'FAILED', exit_code = -1, completed_at = ?1, \
                     updated_at = ?1 WHERE job_ref = ?2 AND state IN ('STARTING','RUNNING')",
                    params![now, job_ref],
                ))?;
            }
            db(transaction.execute(
                "UPDATE executions SET state = 'FAILED', completed_at = ?1, \
                 error_code = 'ENGINE_RESTARTED' WHERE execution_ref = ?2",
                params![now, execution_ref],
            ))?;
            db(transaction.execute(
                "UPDATE tasks SET state = 'FAILED', stage = 'FAILED', completed_at = ?1, \
                 updated_at = ?1, last_progress_at = ?1, error_code = 'ENGINE_RESTARTED', \
                 retry_required = 1, queue_reason = NULL WHERE task_ref = ?2",
                params![now, task_ref],
            ))?;
            insert_event(
                &transaction,
                task_ref,
                Some(execution_ref),
                "engine.recovered",
                "unknown",
                Some(&now),
                &json!({"outcome": "FAILED", "error_code": "ENGINE_RESTARTED"}),
            )?;
            recovered_callbacks.push((task_ref.clone(), model::TASK_FAILED));
        }
        db(transaction.commit())?;
        drop(connection);
        for task_ref in deferred_cancel_waiting {
            let _ = self.request_cancel(&task_ref);
        }
        // Restart-recovered terminal rows (FAILED with ENGINE_RESTARTED,
        // CANCELLED while WAITING_JOBS) are genuine terminal transitions that
        // bypass `finish()`. Notify once per task following the same callback
        // contract as `finish()`, strictly after the SQLite lock is released.
        // (`deferred_cancel_waiting` tasks are notified by `request_cancel`.)
        for (task_ref, event) in recovered_callbacks {
            crate::engine::callback_notify::spawn_task_callback(self, &task_ref, event);
        }
        let _ = crate::engine::campaigns::reconcile_active_campaigns(self);
        Ok(interrupted.len())
    }

    // ------------------------------------------------------------------
    // Node-local workspace memory (`workspace_memory`).
    // ------------------------------------------------------------------

    /// Insert or refresh discovered metadata for a repository without clobbering
    /// accumulated behavioral keywords or usage counters.
    pub fn upsert_workspace_memory(
        &self,
        workspace: &str,
        name: &str,
        git_remote: Option<&str>,
        summary: Option<&str>,
    ) -> Result<()> {
        let now = model::now();
        let connection = self.lock()?;
        db(connection.execute(
            "INSERT INTO workspace_memory (workspace, name, git_remote, summary, keywords, \
             use_count, last_used_at, discovered_at, updated_at) \
             VALUES (?1, ?2, ?3, ?4, '', 0, NULL, ?5, ?5) \
             ON CONFLICT(workspace) DO UPDATE SET \
             name = excluded.name, \
             git_remote = COALESCE(excluded.git_remote, workspace_memory.git_remote), \
             summary = COALESCE(excluded.summary, workspace_memory.summary), \
             updated_at = excluded.updated_at",
            params![workspace, name, git_remote, summary, now],
        ))?;
        Ok(())
    }

    /// Increment usage count and merge newly learned prompt keywords into a workspace row.
    pub fn record_workspace_usage(
        &self,
        workspace: &str,
        incoming_keywords: &[String],
    ) -> Result<()> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let existing: Option<String> = db(transaction
            .query_row(
                "SELECT keywords FROM workspace_memory WHERE workspace = ?1",
                params![workspace],
                |row| row.get(0),
            )
            .optional())?;
        let Some(existing_keywords) = existing else {
            db(transaction.commit())?;
            return Ok(());
        };
        let merged =
            crate::engine::workspace_memory::merge_keywords(&existing_keywords, incoming_keywords);
        db(transaction.execute(
            "UPDATE workspace_memory SET keywords = ?1, use_count = use_count + 1, \
             last_used_at = ?2, updated_at = ?2 WHERE workspace = ?3",
            params![merged, now, workspace],
        ))?;
        db(transaction.commit())
    }

    /// List known workspaces ordered by frequency and recency.
    pub fn list_workspace_memory(
        &self,
        limit: usize,
    ) -> Result<Vec<crate::engine::workspace_memory::WorkspaceMemoryRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(
            "SELECT workspace, name, git_remote, summary, keywords, use_count, \
             last_used_at, discovered_at, updated_at FROM workspace_memory \
             ORDER BY use_count DESC, COALESCE(last_used_at, '') DESC, updated_at DESC \
             LIMIT ?1",
        ))?;
        let rows = db(
            statement.query_map(params![limit.clamp(1, 200) as i64], |row| {
                Ok(crate::engine::workspace_memory::WorkspaceMemoryRow {
                    workspace: row.get(0)?,
                    name: row.get(1)?,
                    git_remote: row.get(2)?,
                    summary: row.get(3)?,
                    keywords: row.get(4)?,
                    use_count: row.get(5)?,
                    last_used_at: row.get(6)?,
                    discovered_at: row.get(7)?,
                    updated_at: row.get(8)?,
                })
            }),
        )?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }
}

fn live_task_jobs_in_tx(
    connection: &Connection,
    task_ref: &str,
) -> Result<(bool, Vec<(String, Option<i64>, Option<i64>)>)> {
    let mut stmt = db(connection.prepare(
        "SELECT job_ref, pid, pgid FROM task_jobs WHERE task_ref = ?1 \
         AND state IN ('STARTING','RUNNING')",
    ))?;
    let rows = db(stmt.query_map(params![task_ref], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, Option<i64>>(1)?,
            row.get::<_, Option<i64>>(2)?,
        ))
    }))?;
    let jobs = rows
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
    let live = jobs.iter().any(|(_, pid, pgid)| {
        pid.is_some_and(crate::engine::jobs::process_alive)
            || pgid.is_some_and(crate::engine::jobs::group_alive)
    });
    Ok((live, jobs))
}

fn resolve_active_turn_in_tx(
    connection: &Connection,
    candidate_task_ref: &str,
    candidate_exec_ref: Option<&str>,
) -> Result<Option<(String, Option<String>)>> {
    let current: Option<(String, Option<String>)> = db(connection
        .query_row(
            "SELECT state, tmux_session FROM tasks WHERE task_ref = ?1",
            params![candidate_task_ref],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional())?;
    let Some((state, tmux_session)) = current else {
        return Ok(None);
    };
    if !model::terminal(&state) {
        let exec = match candidate_exec_ref {
            Some(explicit) => Some(explicit.to_owned()),
            None => db(connection
                .query_row(
                    "SELECT execution_ref FROM executions WHERE task_ref = ?1 \
                     ORDER BY attempt DESC LIMIT 1",
                    params![candidate_task_ref],
                    |row| row.get::<_, String>(0),
                )
                .optional())?,
        };
        return Ok(Some((candidate_task_ref.to_owned(), exec)));
    }
    let descendant: Option<String> = db(connection
        .query_row(
            "WITH RECURSIVE descendants(task_ref, depth) AS ( \
               SELECT task_ref, 1 FROM tasks WHERE parent_task_id = ?1 \
               UNION ALL \
               SELECT t.task_ref, d.depth + 1 FROM tasks t \
               JOIN descendants d ON t.parent_task_id = d.task_ref \
               WHERE d.depth < 64 \
             ) \
             SELECT t.task_ref FROM tasks t \
             JOIN descendants d ON d.task_ref = t.task_ref \
             WHERE t.state = 'RUNNING' \
             ORDER BY t.created_at DESC, d.depth DESC \
             LIMIT 1",
            params![candidate_task_ref],
            |row| row.get(0),
        )
        .optional())?;
    let active_task = match descendant {
        Some(found) => Some(found),
        None => match tmux_session.as_deref() {
            Some(session) if !session.trim().is_empty() => db(connection
                .query_row(
                    "SELECT task_ref FROM tasks \
                     WHERE tmux_session = ?1 AND state = 'RUNNING' \
                     ORDER BY created_at DESC, rowid DESC LIMIT 1",
                    params![session],
                    |row| row.get(0),
                )
                .optional())?,
            _ => None,
        },
    };
    let Some(active_task_ref) = active_task else {
        return Ok(Some((
            candidate_task_ref.to_owned(),
            candidate_exec_ref.map(str::to_owned),
        )));
    };
    let latest_exec: Option<String> = db(connection
        .query_row(
            "SELECT execution_ref FROM executions WHERE task_ref = ?1 \
             ORDER BY attempt DESC LIMIT 1",
            params![active_task_ref],
            |row| row.get(0),
        )
        .optional())?;
    Ok(Some((active_task_ref, latest_exec)))
}

fn native_session_id_in_conn(
    connection: &Connection,
    provider: &str,
    task_ref: &str,
) -> Result<Option<String>> {
    let external_id: Option<String> = db(connection
        .query_row(
            "SELECT session_identity FROM external_sessions WHERE task_ref = ?1",
            params![task_ref],
            |row| row.get(0),
        )
        .optional())?;
    if let Some(id) = external_id.filter(|s| !s.trim().is_empty()) {
        return Ok(Some(id));
    }
    let (kinds, key): (&[&str], &str) = match provider {
        "agy" => (&["provider.hook.session_start"], "conversation_id"),
        _ => (
            &["provider.tmux.resume", "provider.tmux.launch"],
            "session_id",
        ),
    };
    for kind in kinds {
        let payload_raw: Option<String> = db(connection
            .query_row(
                "SELECT payload FROM events WHERE task_ref = ?1 AND kind = ?2 \
                 ORDER BY seq DESC LIMIT 1",
                params![task_ref, kind],
                |row| row.get(0),
            )
            .optional())?;
        if let Some(payload) = payload_raw.and_then(|t| serde_json::from_str::<Value>(&t).ok())
            && let Some(value) = payload[key]
                .as_str()
                .map(str::trim)
                .filter(|value| !value.is_empty())
            && (provider != "agy" || !value.starts_with(tmux::SESSION_PREFIX))
        {
            return Ok(Some(value.to_owned()));
        }
    }
    let handle: Option<Option<String>> = db(connection
        .query_row(
            "SELECT provider_handle FROM executions WHERE task_ref = ?1 \
             ORDER BY attempt DESC LIMIT 1",
            params![task_ref],
            |row| row.get(0),
        )
        .optional())?;
    Ok(handle
        .flatten()
        .filter(|value| !value.trim().is_empty())
        .filter(|value| !value.starts_with(tmux::SESSION_PREFIX)))
}

fn cancel_queued_continue_descendants_in_tx(
    connection: &Connection,
    root_task_ref: &str,
    now: &str,
) -> Result<Vec<String>> {
    let queued_refs: Vec<String> = {
        let mut stmt = db(connection.prepare(
            "WITH RECURSIVE descendants(task_ref, depth) AS ( \
               SELECT task_ref, 1 FROM tasks \
               WHERE parent_task_id = ?1 AND continue_session <> 0 AND state = 'QUEUED' \
               UNION ALL \
               SELECT t.task_ref, d.depth + 1 FROM tasks t \
               JOIN descendants d ON t.parent_task_id = d.task_ref \
               WHERE d.depth < 32 AND t.continue_session <> 0 AND t.state = 'QUEUED' \
             ) SELECT DISTINCT task_ref FROM descendants",
        ))?;
        let rows = db(stmt.query_map(params![root_task_ref], |row| row.get::<_, String>(0)))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?
    };
    for q_ref in &queued_refs {
        db(connection.execute(
            "UPDATE tasks SET state = 'CANCELLED', stage = 'CANCELLED', \
             cancel_requested_at = COALESCE(cancel_requested_at, ?1), completed_at = ?1, \
             updated_at = ?1, last_progress_at = ?1, result_status = 'CANCELLED', \
             queue_reason = NULL WHERE task_ref = ?2 AND state = 'QUEUED'",
            params![now, q_ref],
        ))?;
        insert_event(
            connection,
            q_ref,
            None,
            "task.cancelled",
            "exact",
            Some(now),
            &json!({"reason": "PARENT_CANCELLED", "cancelled_parent_task_ref": root_task_ref}),
        )?;
    }
    Ok(queued_refs)
}

fn locate_agy_sink_in_tx(
    connection: &Connection,
    agy_hook_root: &Path,
    task_ref: &str,
    continue_session: bool,
) -> Result<Option<(PathBuf, bool)>> {
    let own = crate::engine::agy_hooks::existing_sink_path(agy_hook_root, task_ref);
    if own.is_file() {
        return Ok(Some((own, false)));
    }
    if !continue_session {
        return Ok(None);
    }
    let mut cursor: Option<String> = db(connection
        .query_row(
            "SELECT parent_task_id FROM tasks WHERE task_ref = ?1",
            params![task_ref],
            |row| row.get::<_, Option<String>>(0),
        )
        .optional())?
    .flatten();
    let mut hops = 0usize;
    while let Some(parent_ref) = cursor {
        if hops >= 64 {
            break;
        }
        hops += 1;
        let inherited = crate::engine::agy_hooks::existing_sink_path(agy_hook_root, &parent_ref);
        if inherited.is_file() {
            return Ok(Some((inherited, true)));
        }
        cursor = db(connection
            .query_row(
                "SELECT parent_task_id FROM tasks WHERE task_ref = ?1",
                params![parent_ref],
                |row| row.get::<_, Option<String>>(0),
            )
            .optional())?
        .flatten();
    }
    Ok(None)
}

/// Check whether an execution left RUNNING across an engine/MCP restart had
/// already produced verifiable completion evidence before or during shutdown.
/// Prevents false `FAILED (ENGINE_RESTARTED)` verdicts when the provider turn
/// actually finished.
#[allow(clippy::too_many_arguments)]
fn recover_completed_evidence(
    connection: &Connection,
    agy_hook_root: &Path,
    pi_session_dir: &Path,
    task_ref: &str,
    execution_ref: &str,
    provider: &str,
    provider_handle: Option<&str>,
    started_at: Option<&str>,
    task_prompt: &str,
    continue_session: bool,
) -> Result<Option<(&'static str, String)>> {
    // 1. Persisted `provider.result` event for this execution.
    let result_payload: Option<String> = db(connection
        .query_row(
            "SELECT payload FROM events \
             WHERE task_ref = ?1 AND execution_ref = ?2 AND kind = 'provider.result' \
             ORDER BY seq DESC LIMIT 1",
            params![task_ref, execution_ref],
            |row| row.get(0),
        )
        .optional())?;
    if let Some(raw) = result_payload
        && let Ok(value) = serde_json::from_str::<Value>(&raw)
    {
        let status = value["result_status"]
            .as_str()
            .unwrap_or("")
            .to_ascii_uppercase();
        let failed = matches!(status.as_str(), "FAILED" | "CANCELLED" | "ERROR")
            || value["error_code"]
                .as_str()
                .is_some_and(|code| !code.trim().is_empty());
        if !failed {
            let text = value["text"]
                .as_str()
                .or_else(|| value["result_text"].as_str())
                .unwrap_or("")
                .to_owned();
            return Ok(Some(("event.provider.result", text)));
        }
    }

    // 2. Persisted `provider.hook.stop` event for this execution.
    let stop_payload: Option<String> = db(connection
        .query_row(
            "SELECT payload FROM events \
             WHERE task_ref = ?1 AND execution_ref = ?2 AND kind = 'provider.hook.stop' \
             ORDER BY seq DESC LIMIT 1",
            params![task_ref, execution_ref],
            |row| row.get(0),
        )
        .optional())?;
    if let Some(raw) = stop_payload
        && let Ok(value) = serde_json::from_str::<Value>(&raw)
    {
        let fully_idle = value
            .get("fully_idle")
            .or_else(|| value.get("fullyIdle"))
            .and_then(Value::as_bool);
        let has_error = value["error"]
            .as_str()
            .is_some_and(|err| !err.trim().is_empty());
        let terminal = match fully_idle {
            Some(true) => true,
            Some(false) => false,
            None => value
                .get("termination_reason")
                .or_else(|| value.get("terminationReason"))
                .and_then(Value::as_str)
                .is_some_and(|reason| !reason.trim().is_empty()),
        };
        if terminal && !has_error {
            let text = value
                .get("transcript_path")
                .or_else(|| value.get("transcriptPath"))
                .and_then(Value::as_str)
                .and_then(|path| crate::engine::agy_hooks::last_assistant_text(Path::new(path)))
                .or_else(|| value["text"].as_str().map(str::to_owned))
                .unwrap_or_default();
            return Ok(Some(("event.provider.hook.stop", text)));
        }
    }

    // 3. On-disk `agy` hook sink (Stop may have landed while the engine was restarting).
    // When an inherited parent sink is shared across FastPath turns, require
    // `lastUserInput` on the last Stop record to match `task_prompt` so an
    // ancestor turn's earlier Stop never completes an active child turn.
    if provider == "agy"
        && let Some((sink, inherited)) =
            locate_agy_sink_in_tx(connection, agy_hook_root, task_ref, continue_session)?
    {
        let mut tailer = crate::engine::agy_hooks::Tailer::new(sink);
        if let Ok(records) = tailer.poll()
            && let Some(stop) = records.iter().rev().find(|record| record.is_stop())
            && stop.is_terminal_stop()
            && !stop.failed()
        {
            let matches_turn = if inherited {
                let prompt_trimmed = task_prompt.trim();
                !prompt_trimmed.is_empty()
                    && stop.last_user_input.as_deref().is_some_and(|input| {
                        let inp = input.trim();
                        !inp.is_empty()
                            && (inp == prompt_trimmed
                                || inp.contains(prompt_trimmed)
                                || prompt_trimmed.starts_with(inp))
                    })
            } else {
                true
            };
            if matches_turn {
                let text = stop
                    .transcript_path
                    .as_deref()
                    .and_then(crate::engine::agy_hooks::last_assistant_text)
                    .unwrap_or_default();
                return Ok(Some(("disk.agy_hook_stop", text)));
            }
        }
    }

    // 4. On-disk `pi` session JSONL (turn may have ended during restart). Only
    // records written after this execution started count, so a shared follow-up
    // session's parent record can never stand in for the child turn.
    if provider == "pi"
        && let Some(handle) = provider_handle
            .map(str::trim)
            .filter(|handle| !handle.is_empty() && !handle.starts_with(tmux::SESSION_PREFIX))
        && let Some(crate::engine::pi_session::Terminal::Completed(text)) =
            crate::engine::pi_session::terminal_after(pi_session_dir, handle, started_at)
    {
        return Ok(Some(("disk.pi_session", text)));
    }

    // 5. On-disk Claude JSONL transcript (turn may have ended during restart).
    if provider == "claude"
        && let Some(handle) = provider_handle
            .map(str::trim)
            .filter(|handle| !handle.is_empty() && !handle.starts_with(tmux::SESSION_PREFIX))
        && let Ok(home) = std::env::var("HOME")
    {
        let projects_dir = PathBuf::from(home).join(".claude").join("projects");
        if projects_dir.is_dir() {
            let mut tailer = crate::engine::transcript::Tailer::from_start(handle);
            if tailer.poll(&projects_dir).is_ok()
                && tailer.last_end_turn()
                && !tailer.pending_tool_use()
            {
                let text = tailer.last_text().unwrap_or_default().to_owned();
                return Ok(Some(("disk.claude_transcript", text)));
            }
        }
    }

    Ok(None)
}

fn managed_event_cutoff() -> String {
    chrono::DateTime::<chrono::Utc>::from(
        std::time::SystemTime::now()
            - std::time::Duration::from_secs((MANAGED_EVENT_RETENTION_DAYS as u64) * 86_400),
    )
    .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

fn prune_managed_events_tx(
    connection: &Connection,
    focused_task: Option<&str>,
    cutoff: &str,
) -> Result<usize> {
    let mut removed = 0usize;
    removed += db(connection.execute(
        "DELETE FROM events WHERE kind = 'provider.system.thinking_tokens'",
        [],
    ))?;
    removed += db(connection.execute(
        &format!(
            "DELETE FROM events WHERE recorded_at < ?1 \
             AND NOT {PROTECTED_MANAGED_EVENT_SQL} \
             AND task_ref IN (SELECT task_ref FROM tasks \
               WHERE state IN ('COMPLETED','FAILED','CANCELLED'))"
        ),
        params![cutoff],
    ))?;
    if let Some(task_ref) = focused_task {
        removed += prune_one_task_events(connection, task_ref)?;
    } else {
        let mut statement = db(connection.prepare(
            "SELECT e.task_ref FROM events e \
             JOIN tasks t ON t.task_ref = e.task_ref \
             WHERE t.state IN ('COMPLETED','FAILED','CANCELLED') \
             GROUP BY e.task_ref HAVING COUNT(*) > ?1",
        ))?;
        let rows = db(
            statement.query_map(params![MANAGED_EVENT_PER_TASK as i64], |row| {
                row.get::<_, String>(0)
            }),
        )?;
        let over_limit = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        drop(statement);
        for task_ref in &over_limit {
            removed += prune_one_task_events(connection, task_ref)?;
        }
    }
    Ok(removed)
}

fn prune_one_task_events(connection: &Connection, task_ref: &str) -> Result<usize> {
    db(connection.execute(
        &format!(
            "DELETE FROM events WHERE task_ref = ?1 \
             AND NOT {PROTECTED_MANAGED_EVENT_SQL} \
             AND seq NOT IN (SELECT seq FROM events WHERE task_ref = ?1 \
               ORDER BY seq DESC LIMIT ?2)"
        ),
        params![task_ref, MANAGED_EVENT_PER_TASK as i64],
    ))
}

fn insert_event(
    connection: &Connection,
    task_ref: &str,
    execution_ref: Option<&str>,
    kind: &str,
    correlation: &str,
    occurred_at: Option<&str>,
    payload: &Value,
) -> Result<i64> {
    let (encoded, bytes) = model::bounded_payload(payload, EVENT_PAYLOAD_LIMIT);
    let recorded_at = model::now();
    db(connection.execute(
        "INSERT INTO events (task_ref, execution_ref, kind, correlation, occurred_at, \
         recorded_at, payload, payload_bytes) VALUES (?1,?2,?3,?4,?5,?6,?7,?8)",
        params![
            task_ref,
            execution_ref,
            kind,
            correlation,
            occurred_at,
            recorded_at,
            encoded,
            bytes,
        ],
    ))?;
    Ok(connection.last_insert_rowid())
}

/// Hub-replicated task snapshot pushed from a peer node.
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize, PartialEq, Eq)]
pub struct FederatedTaskRecord {
    pub task_ref: String,
    pub origin_host: String,
    pub state: String,
    pub updated_at: String,
    pub payload_json: String,
}

impl Store {
    const MAX_FEDERATED_TASKS: usize = 500;

    /// Last-write-wins upsert of peer task snapshots into `federated_tasks`.
    /// Local `tasks` rows always retain authority and are never shadowed.
    pub fn upsert_federated_tasks(&self, records: &[FederatedTaskRecord]) -> Result<usize> {
        if records.is_empty() {
            return Ok(0);
        }
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let mut ingested = 0usize;
        for rec in records {
            let task_ref = rec.task_ref.trim();
            if task_ref.is_empty() {
                continue;
            }
            let exists_locally: bool = db(transaction.query_row(
                "SELECT EXISTS(SELECT 1 FROM tasks WHERE task_ref = ?1)",
                params![task_ref],
                |row| row.get::<_, i64>(0),
            ))? != 0;
            if exists_locally {
                continue;
            }
            let changed = db(transaction.execute(
                "INSERT INTO federated_tasks (task_ref, origin_host, state, updated_at, payload_json, synced_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                 ON CONFLICT(task_ref) DO UPDATE SET
                   origin_host = excluded.origin_host,
                   state = excluded.state,
                   updated_at = excluded.updated_at,
                   payload_json = excluded.payload_json,
                   synced_at = excluded.synced_at
                 WHERE excluded.updated_at >= federated_tasks.updated_at",
                params![
                    task_ref,
                    rec.origin_host.trim(),
                    rec.state.trim(),
                    rec.updated_at.trim(),
                    &rec.payload_json,
                    &now,
                ],
            ))?;
            ingested += changed;
        }
        let _ = transaction.execute(
            "DELETE FROM federated_tasks WHERE task_ref IN (
                SELECT task_ref FROM federated_tasks
                ORDER BY updated_at DESC
                LIMIT -1 OFFSET ?1
            )",
            params![Self::MAX_FEDERATED_TASKS as i64],
        );
        db(transaction.commit())?;
        Ok(ingested)
    }

    pub fn list_federated_tasks(
        &self,
        state: &str,
        limit: usize,
    ) -> Result<Vec<FederatedTaskRecord>> {
        let clause = match state {
            "active" => "state IN ('QUEUED','RUNNING')",
            "recent" => "state IN ('COMPLETED','FAILED','CANCELLED')",
            _ => "1 = 1",
        };
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT task_ref, origin_host, state, updated_at, payload_json
             FROM federated_tasks
             WHERE {clause}
             ORDER BY updated_at DESC
             LIMIT ?1"
        )))?;
        let rows = db(statement.query_map(params![limit as i64], |row| {
            Ok(FederatedTaskRecord {
                task_ref: row.get(0)?,
                origin_host: row.get(1)?,
                state: row.get(2)?,
                updated_at: row.get(3)?,
                payload_json: row.get(4)?,
            })
        }))?;
        db(rows.collect::<rusqlite::Result<Vec<_>>>())
    }

    pub fn get_federated_task(&self, task_ref: &str) -> Result<Option<FederatedTaskRecord>> {
        let connection = self.lock()?;
        db(connection
            .query_row(
                "SELECT task_ref, origin_host, state, updated_at, payload_json
                 FROM federated_tasks WHERE task_ref = ?1",
                params![task_ref],
                |row| {
                    Ok(FederatedTaskRecord {
                        task_ref: row.get(0)?,
                        origin_host: row.get(1)?,
                        state: row.get(2)?,
                        updated_at: row.get(3)?,
                        payload_json: row.get(4)?,
                    })
                },
            )
            .optional())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(task_ref: &str, title: &str, archived_at: &str) -> ArchiveWrite {
        ArchiveWrite {
            task_ref: task_ref.into(),
            execution_ref: Some(format!("exe_{task_ref}")),
            title: title.into(),
            archived_at: Some(archived_at.into()),
        }
    }

    #[test]
    fn pi_widens_provider_checks_on_an_existing_database() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("legacy.sqlite3");
        let workspace = dir.path().display().to_string();
        let now = model::now();
        {
            let connection = rusqlite::Connection::open(&path).unwrap();
            // Recreate exactly the pre-pi schema: old CHECKs and none of the
            // additive columns, which Store::open must upgrade before rebuild.
            let old_migration = MIGRATION.replace(
                "provider IN ('claude','agy','pi')",
                "provider IN ('claude','agy')",
            );
            connection.execute_batch(&old_migration).unwrap();
            let old_campaigns = CAMPAIGN_MIGRATION.replace(
                "provider IN ('claude','agy','pi')",
                "provider IN ('claude','agy')",
            );
            connection.execute_batch(&old_campaigns).unwrap();
            connection
                .execute(
                    "INSERT INTO tasks (task_ref, workspace, project, title, host, provider, \
                     prompt, effective_prompt, state, stage, created_at, updated_at) \
                     VALUES ('tsk_legacy', ?1, 'legacy', 'legacy', 'p620', 'agy', 'p', 'p', \
                     'COMPLETED', 'COMPLETED', ?2, ?2)",
                    params![workspace, now],
                )
                .unwrap();
            connection
                .execute(
                    "INSERT INTO campaigns (campaign_ref, workspace, project, title, goal, \
                     provider, state, created_at, updated_at) \
                     VALUES ('cmp_legacy', ?1, 'legacy', 'legacy', 'goal', 'agy', 'RUNNING', ?2, ?2)",
                    params![workspace, now],
                )
                .unwrap();
            connection
                .execute(
                    "INSERT INTO campaign_rounds (campaign_ref, round_num, stage, role, \
                     task_ref, created_at) \
                     VALUES ('cmp_legacy', 1, 1, 'RESEARCHER', 'tsk_legacy', ?1)",
                    params![now],
                )
                .unwrap();
            connection
                .execute(
                    "INSERT INTO executions (execution_ref, task_ref, attempt, provider, \
                     state, started_at) \
                     VALUES ('exe_legacy', 'tsk_legacy', 1, 'agy', 'COMPLETED', ?1)",
                    params![now],
                )
                .unwrap();
            connection
                .execute(
                    "INSERT INTO events (task_ref, kind, correlation, recorded_at, payload, \
                     payload_bytes) \
                     VALUES ('tsk_legacy', 'task.completed', 'exact', ?1, '{}', 2)",
                    params![now],
                )
                .unwrap();
        }

        let store = Store::open(&path).unwrap();
        assert_eq!(
            store.get_task("tsk_legacy").unwrap().unwrap().provider,
            "agy"
        );
        assert_eq!(
            store
                .list_campaigns(&CampaignFilter::default())
                .unwrap()
                .len(),
            1
        );

        let task = store
            .submit(SubmitRequest {
                provider: "pi".into(),
                workspace: workspace.clone(),
                prompt: "pi task".into(),
                title: None,
                project: None,
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert_eq!(task.provider, "pi");
        let campaign = store
            .create_campaign(CampaignCreate {
                workspace,
                title: Some("pi campaign".into()),
                goal: "goal".into(),
                strategy_tag: None,
                provider: "pi".into(),
                model: None,
                critic_provider: Some("pi".into()),
                critic_model: None,
                execution_mode: Some("tmux".into()),
                max_rounds: 2,
                max_wall_time_s: 60,
                max_no_improve_streak: 1,
                funnel_stages_json: None,
                primary_metric: None,
            })
            .unwrap();
        assert_eq!(campaign.provider, "pi");
        assert_eq!(campaign.critic_provider.as_deref(), Some("pi"));

        let connection = store.lock().unwrap();
        let count = |sql: &str| -> i64 { connection.query_row(sql, [], |row| row.get(0)).unwrap() };
        assert_eq!(
            count("SELECT COUNT(*) FROM executions WHERE execution_ref = 'exe_legacy'"),
            1
        );
        assert_eq!(
            count("SELECT COUNT(*) FROM events WHERE task_ref = 'tsk_legacy'"),
            1
        );
        assert_eq!(
            count("SELECT COUNT(*) FROM campaign_rounds WHERE campaign_ref = 'cmp_legacy'"),
            1
        );
        let tasks_sql: String = connection
            .query_row(
                "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'tasks'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert!(tasks_sql.contains("'pi'"));
        let violations: i64 = connection
            .query_row("SELECT COUNT(*) FROM pragma_foreign_key_check", [], |row| {
                row.get(0)
            })
            .unwrap();
        assert_eq!(violations, 0);
    }

    #[test]
    fn archived_tasks_are_idempotent_and_newest_first() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("archive.sqlite3")).unwrap();
        store
            .archive_tasks(&[
                entry("tsk_b", "Second", "2026-01-01T00:00:00Z"),
                entry("tsk_a", "First", "2026-01-02T00:00:00Z"),
            ])
            .unwrap();

        let rows = store.list_archived_tasks().unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].task_ref, "tsk_a");
        assert_eq!(rows[1].task_ref, "tsk_b");

        // Re-archiving the same task_ref replaces rather than duplicates.
        store
            .archive_tasks(&[entry("tsk_b", "Second revised", "2026-01-03T00:00:00Z")])
            .unwrap();
        let rows = store.list_archived_tasks().unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].task_ref, "tsk_b");
        assert_eq!(rows[0].title, "Second revised");
        assert_eq!(rows[0].execution_ref.as_deref(), Some("exe_tsk_b"));
    }

    #[test]
    fn archive_defaults_timestamp_and_unarchive_is_idempotent() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("archive.sqlite3")).unwrap();
        store
            .archive_tasks(&[ArchiveWrite {
                task_ref: "tsk_one".into(),
                execution_ref: None,
                title: "One".into(),
                archived_at: None,
            }])
            .unwrap();
        let rows = store.list_archived_tasks().unwrap();
        assert_eq!(rows.len(), 1);
        assert!(!rows[0].archived_at.is_empty());

        assert!(store.unarchive_task("tsk_one").unwrap());
        assert!(!store.unarchive_task("tsk_one").unwrap());
        assert!(store.list_archived_tasks().unwrap().is_empty());
    }

    #[test]
    fn managed_event_retention_drops_thinking_tokens_and_preserves_lifecycle() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("retention.sqlite3")).unwrap();
        let task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "inspect retention".into(),
                title: Some("Retention".into()),
                project: None,
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        let exec_ref = "exe_retention_1";
        assert!(store.claim(&task.task_ref, exec_ref).unwrap());
        store
            .append_event(
                &task.task_ref,
                Some(exec_ref),
                "provider.tmux.launch",
                "exact",
                None,
                &json!({"session_id": "11111111-2222-4333-8444-555555555555"}),
            )
            .unwrap();
        for i in 0..10 {
            store
                .append_event(
                    &task.task_ref,
                    Some(exec_ref),
                    "provider.system.thinking_tokens",
                    "exact",
                    None,
                    &json!({"tokens": i}),
                )
                .unwrap();
        }
        for i in 0..(MANAGED_EVENT_PER_TASK + 25) {
            store
                .append_event(
                    &task.task_ref,
                    Some(exec_ref),
                    "provider.assistant.message",
                    "exact",
                    None,
                    &json!({"step": i}),
                )
                .unwrap();
        }
        store
            .append_event(
                &task.task_ref,
                Some(exec_ref),
                "provider.result",
                "exact",
                None,
                &json!({"text": "ok"}),
            )
            .unwrap();
        store
            .finish(
                &task.task_ref,
                exec_ref,
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("ok".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();

        let conn = store.lock().unwrap();
        let thinking_left: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM events WHERE kind = 'provider.system.thinking_tokens'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(thinking_left, 0);
        let total_left: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM events WHERE task_ref = ?1",
                params![task.task_ref],
                |row| row.get(0),
            )
            .unwrap();
        // Protected early events (task.queued, task.started, provider.tmux.launch)
        // plus the post-finish task.isolation_report survive pruning.
        assert!(total_left <= (MANAGED_EVENT_PER_TASK as i64) + 4);
        drop(conn);
        assert_eq!(
            store.native_session_id("claude", &task.task_ref).unwrap(),
            Some("11111111-2222-4333-8444-555555555555".into())
        );
    }

    #[test]
    fn update_job_io_telemetry_persists_and_preserves_previous_values() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("io_telemetry.sqlite3")).unwrap();
        let task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "check io".into(),
                title: Some("IO Check".into()),
                project: None,
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        store
            .register_job(&JobRegistration {
                job_ref: "job_io_0001".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: None,
                name: "replay".into(),
                command: "microfm-replay".into(),
                cwd: dir.path().display().to_string(),
                pid: Some(1234),
                pgid: Some(1234),
                state: model::JOB_RUNNING.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();

        store
            .update_job_io_telemetry(
                "job_io_0001",
                Some(52_428_800.0),
                Some(10_485_760.0),
                Some(62_914_560.0),
            )
            .unwrap();
        let row = store.get_job("job_io_0001").unwrap().unwrap();
        assert_eq!(row.io_read_bps, Some(52_428_800.0));
        assert_eq!(row.io_write_bps, Some(10_485_760.0));
        assert_eq!(row.disk_io_bps, Some(62_914_560.0));

        // Passing None preserves previously recorded values.
        store
            .update_job_io_telemetry("job_io_0001", None, Some(2_097_152.0), None)
            .unwrap();
        let row2 = store.get_job("job_io_0001").unwrap().unwrap();
        assert_eq!(row2.io_read_bps, Some(52_428_800.0));
        assert_eq!(row2.io_write_bps, Some(2_097_152.0));
        assert_eq!(row2.disk_io_bps, Some(62_914_560.0));
    }

    #[test]
    fn finish_job_passively_syncs_experiment_and_supports_annotate_and_sort() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("exp.sqlite3")).unwrap();
        let task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "run leadmm grid".into(),
                title: Some("LeadMM Grid".into()),
                project: Some("orion-hft".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();

        let mk_job = |job_ref: &str, name: &str| JobRegistration {
            job_ref: job_ref.into(),
            task_ref: task.task_ref.clone(),
            execution_ref: None,
            name: name.into(),
            command: "hft-replay --symbol SKHYNIX".into(),
            cwd: dir.path().display().to_string(),
            pid: Some(100),
            pgid: Some(100),
            state: model::JOB_RUNNING.into(),
            log_path: None,
            params_json: Some(r#"{"max_inv":1}"#.into()),
            progress_file: None,
            metrics_file: None,
            expected_artifacts_json: None,
            on_complete_prompt: None,
            started_at: model::now(),
        };

        store
            .register_job(&mk_job("job_exp_aaaa1111", "leadmm-a"))
            .unwrap();
        store
            .update_job_telemetry(
                "job_exp_aaaa1111",
                None,
                None,
                None,
                None,
                None,
                None,
                Some(r#"{"net_bp": 1.25, "boot_p05": 0.02}"#),
            )
            .unwrap();
        store
            .finish_job("job_exp_aaaa1111", model::JOB_COMPLETED, Some(0))
            .unwrap();

        store
            .register_job(&mk_job("job_exp_bbbb2222", "leadmm-b"))
            .unwrap();
        store
            .update_job_telemetry(
                "job_exp_bbbb2222",
                None,
                None,
                None,
                None,
                None,
                None,
                Some(r#"{"net_bp": 3.39, "boot_p05": -0.02}"#),
            )
            .unwrap();
        store
            .finish_job("job_exp_bbbb2222", model::JOB_COMPLETED, Some(0))
            .unwrap();

        let exp_a = store.get_experiment("job_exp_aaaa1111").unwrap().unwrap();
        assert_eq!(exp_a.verdict, model::EXP_VERDICT_EXPLORE);
        assert_eq!(exp_a.strategy_tag.as_deref(), Some("leadmm"));
        assert_eq!(exp_a.project, "orion-hft");

        let annotated = store
            .annotate_experiment(
                &exp_a.exp_ref,
                Some("PASS"),
                Some("2.5ms stress passed"),
                None,
                Some("test toxshield"),
            )
            .unwrap();
        assert_eq!(annotated.verdict, model::EXP_VERDICT_PASS);
        assert_eq!(
            annotated.verdict_note.as_deref(),
            Some("2.5ms stress passed")
        );

        let ranked = store
            .list_experiments(&ExperimentFilter {
                workspace: Some("orion".into()),
                strategy_tag: Some("leadmm".into()),
                verdict: None,
                task_ref: None,
                sort_metric: Some("net_bp".into()),
                limit: 10,
            })
            .unwrap();
        assert_eq!(ranked.len(), 2);
        assert_eq!(ranked[0].job_ref, "job_exp_bbbb2222");
        assert_eq!(ranked[1].job_ref, "job_exp_aaaa1111");

        let passed_only = store
            .list_experiments(&ExperimentFilter {
                verdict: Some("pass".into()),
                limit: 10,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(passed_only.len(), 1);
        assert_eq!(passed_only[0].exp_ref, exp_a.exp_ref);
    }

    #[test]
    fn resume_from_jobs_injects_advisory_gates_and_champion_delta() {
        let dir = tempfile::tempdir().unwrap();
        let loop_dir = dir.path().join(".loop");
        fs::create_dir_all(&loop_dir).unwrap();
        fs::write(
            loop_dir.join("gates.toml"),
            r#"
[[gate]]
name = "2.5ms_boot_p05"
metric = "2.5ms.boot_p05"
op = ">"
value = 0.0
"#,
        )
        .unwrap();

        let store = Store::open(&dir.path().join("resume_gates.sqlite3")).unwrap();
        let task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "evaluate leadmm candidate".into(),
                title: Some("LeadMM Eval".into()),
                project: Some("orion-hft".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&task.task_ref, "exe_gate_1").unwrap());

        // Record a prior PASS champion experiment in the same workspace & tag.
        let champ = store
            .upsert_experiment(&ExperimentWrite {
                job_ref: "job_champ_0001".into(),
                task_ref: task.task_ref.clone(),
                workspace: task.workspace.clone(),
                project: "orion-hft".into(),
                name: "leadmm-baseline".into(),
                strategy_tag: Some("leadmm".into()),
                hypothesis: None,
                command: "hft-replay".into(),
                cwd: task.workspace.clone(),
                git_sha: Some("43e8d87".into()),
                git_branch: Some("main".into()),
                git_dirty: Some(false),
                state: model::JOB_COMPLETED.into(),
                exit_code: Some(0),
                duration_seconds: Some(60),
                params_json: None,
                metrics_json: Some(r#"{"net_bp": 3.60, "2.5ms": {"boot_p05": 0.01}}"#.into()),
                artifacts_json: None,
                created_at: model::now(),
                completed_at: Some(model::now()),
            })
            .unwrap();
        store
            .annotate_experiment(&champ.exp_ref, Some("PASS"), Some("champion"), None, None)
            .unwrap();

        // Register a candidate job, park task in WAITING_JOBS, finish job, then resume.
        store
            .register_job(&JobRegistration {
                job_ref: "job_cand_0002".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_gate_1".into()),
                name: "leadmm-cand".into(),
                command: "hft-replay --symbol SKHYNIX".into(),
                cwd: task.workspace.clone(),
                pid: Some(200),
                pgid: Some(200),
                state: model::JOB_RUNNING.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();
        assert!(
            store
                .set_waiting_jobs(&task.task_ref, "exe_gate_1")
                .unwrap()
        );
        store
            .update_job_telemetry(
                "job_cand_0002",
                None,
                None,
                None,
                None,
                None,
                None,
                Some(r#"{"net_bp": 4.45, "2.5ms": {"boot_p05": -0.02}}"#),
            )
            .unwrap();
        store
            .finish_job("job_cand_0002", model::JOB_COMPLETED, Some(0))
            .unwrap();

        let resumed = store
            .resume_from_jobs(&task.task_ref)
            .unwrap()
            .expect("resumed effective prompt");
        assert!(resumed.contains("gates (advisory): FAIL (0/1 passed)"));
        assert!(resumed.contains("vs champion ("));
        assert!(resumed.contains("net_bp +0.85 bp"));
    }

    #[test]
    fn recover_interrupted_completes_finished_executions_instead_of_failing() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("recover.sqlite3")).unwrap();

        // Case 1: Execution already logged `provider.result` before engine restarted.
        let t_result = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "finish before restart".into(),
                title: Some("Finished Result".into()),
                project: None,
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&t_result.task_ref, "exe_rec_result").unwrap());
        store
            .append_event(
                &t_result.task_ref,
                Some("exe_rec_result"),
                "provider.result",
                "exact",
                None,
                &json!({"result_status": "PASS", "text": "all done before restart"}),
            )
            .unwrap();

        // Case 2: agy task wrote terminal Stop hook to disk while engine was restarting.
        let t_agy = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: dir.path().display().to_string(),
                prompt: "agy finish during restart".into(),
                title: Some("Agy Finished".into()),
                project: None,
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&t_agy.task_ref, "exe_rec_agy").unwrap());
        let transcript = dir.path().join("transcript_full.jsonl");
        fs::write(
            &transcript,
            format!(
                "{}\n",
                json!({"type": "PLANNER_RESPONSE", "content": "agy completed cleanly"})
            ),
        )
        .unwrap();
        let sink =
            crate::engine::agy_hooks::sink_path(&dir.path().join("runs"), &t_agy.task_ref).unwrap();
        fs::write(
            &sink,
            format!(
                "{}\n",
                json!({
                    "hookEventName": "Stop",
                    "conversationId": "conv-recover-1",
                    "transcriptPath": transcript.display().to_string(),
                    "terminationReason": "NO_TOOL_CALL",
                    "fullyIdle": true,
                    "error": ""
                })
            ),
        )
        .unwrap();

        // Case 3: Truly interrupted execution with no completion evidence must still fail.
        let t_interrupted = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "interrupted mid flight".into(),
                title: Some("Interrupted".into()),
                project: None,
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert!(
            store
                .claim(&t_interrupted.task_ref, "exe_rec_fail")
                .unwrap()
        );

        assert_eq!(store.recover_interrupted().unwrap(), 3);

        let r1 = store.get_task(&t_result.task_ref).unwrap().unwrap();
        assert_eq!(r1.state, model::TASK_COMPLETED);
        assert_eq!(r1.result_status.as_deref(), Some("PASS"));
        assert_eq!(r1.result_text.as_deref(), Some("all done before restart"));
        assert_eq!(r1.error_code, None);
        assert!(!r1.retry_required);

        let r2 = store.get_task(&t_agy.task_ref).unwrap().unwrap();
        assert_eq!(r2.state, model::TASK_COMPLETED);
        assert_eq!(r2.result_status.as_deref(), Some("PASS"));
        assert_eq!(r2.result_text.as_deref(), Some("agy completed cleanly"));
        assert_eq!(r2.error_code, None);
        assert!(!r2.retry_required);

        let r3 = store.get_task(&t_interrupted.task_ref).unwrap().unwrap();
        assert_eq!(r3.state, model::TASK_FAILED);
        assert_eq!(r3.error_code.as_deref(), Some("ENGINE_RESTARTED"));
        assert!(r3.retry_required);
    }

    #[test]
    fn recover_preserves_live_tmux_heals_split_brain_and_rebinds_multi_turn_jobs() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("live_takeover.sqlite3")).unwrap();

        // Turn 1 (COMPLETED root)
        let t1 = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: dir.path().display().to_string(),
                prompt: "turn 1 inspect".into(),
                title: Some("Turn 1".into()),
                project: Some("orion-hft".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&t1.task_ref, "exe_t1").unwrap());
        store
            .mark_tmux_running(
                &t1.task_ref,
                "exe_t1",
                "loop-shared123456",
                Some("%1"),
                Some(111),
                "conv-flywheel-1",
            )
            .unwrap();
        // Write Turn 1's Stop hook to the shared sink (must NOT falsely complete Turn 3!).
        let sink =
            crate::engine::agy_hooks::sink_path(&dir.path().join("runs"), &t1.task_ref).unwrap();
        fs::write(
            &sink,
            format!(
                "{}\n",
                json!({
                    "hookEventName": "Stop",
                    "conversationId": "conv-flywheel-1",
                    "terminationReason": "NO_TOOL_CALL",
                    "fullyIdle": true,
                    "lastUserInput": "turn 1 inspect",
                    "error": ""
                })
            ),
        )
        .unwrap();
        store
            .finish(
                &t1.task_ref,
                "exe_t1",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("turn 1 ok".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();

        // Turn 2 (COMPLETED follow-up)
        let t2 = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: dir.path().display().to_string(),
                prompt: "turn 2 build dataset".into(),
                title: Some("Turn 2".into()),
                project: Some("orion-hft".into()),
                model: None,
                parent_task_id: Some(t1.task_ref.clone()),
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: true,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&t2.task_ref, "exe_t2").unwrap());
        store
            .mark_tmux_running(
                &t2.task_ref,
                "exe_t2",
                "loop-shared123456",
                Some("%1"),
                Some(111),
                "conv-flywheel-1",
            )
            .unwrap();
        store
            .finish(
                &t2.task_ref,
                "exe_t2",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("turn 2 ok".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();

        // Turn 3 (actively RUNNING with a live PID = current test process PID)
        let t3 = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: dir.path().display().to_string(),
                prompt: "turn 3 run 04_golden_and_arena".into(),
                title: Some("Turn 3".into()),
                project: Some("orion-hft".into()),
                model: None,
                parent_task_id: Some(t2.task_ref.clone()),
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: true,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&t3.task_ref, "exe_t3").unwrap());
        let live_pid = std::process::id() as i64;
        store
            .mark_tmux_running(
                &t3.task_ref,
                "exe_t3",
                "loop-shared123456",
                Some("%1"),
                Some(live_pid),
                "conv-flywheel-1",
            )
            .unwrap();

        // Verify `resolve_active_turn_refs` resolves inherited Turn 1 env to Turn 3.
        let (resolved_task, resolved_exec) = store
            .resolve_active_turn_refs(&t1.task_ref, Some("exe_t1"))
            .unwrap();
        assert_eq!(resolved_task, t3.task_ref);
        assert_eq!(resolved_exec.as_deref(), Some("exe_t3"));

        // Simulate a misattached active job registered under Turn 1 + split-brain
        // state (`tasks.state = 'RUNNING'` while `executions.state = 'FAILED'`).
        store
            .register_job(&JobRegistration {
                job_ref: "job_arena_live".into(),
                task_ref: t1.task_ref.clone(),
                execution_ref: Some("exe_t1".into()),
                name: "04_golden_and_arena".into(),
                command: "python3 04_golden_and_arena.py".into(),
                cwd: dir.path().display().to_string(),
                pid: Some(live_pid),
                pgid: Some(live_pid),
                state: model::JOB_RUNNING.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();
        store.sync_experiment_from_job("job_arena_live").unwrap();

        {
            let conn = store.lock().unwrap();
            conn.execute(
                "UPDATE executions SET state = 'FAILED', error_code = 'ENGINE_RESTARTED', \
                 completed_at = '2026-12-09T23:58:05Z' WHERE execution_ref = 'exe_t3'",
                [],
            )
            .unwrap();
            conn.execute(
                "UPDATE tasks SET state = 'RUNNING', stage = 'RUNNING', \
                 error_code = 'ENGINE_RESTARTED', retry_required = 1 WHERE task_ref = ?1",
                params![t3.task_ref],
            )
            .unwrap();
        }

        assert_eq!(store.recover_interrupted().unwrap(), 1);

        // Turn 3 must remain RUNNING with zero error_code / retry_required,
        // its execution restored to RUNNING, and ready for Scheduler::reattach!
        let healed_t3 = store.get_task(&t3.task_ref).unwrap().unwrap();
        assert_eq!(healed_t3.state, model::TASK_RUNNING);
        assert_eq!(healed_t3.error_code, None);
        assert!(!healed_t3.retry_required);
        let healed_exec = store.latest_execution(&t3.task_ref).unwrap().unwrap();
        assert_eq!(healed_exec.state, "RUNNING");
        assert_eq!(healed_exec.error_code, None);

        let reattach = store.list_running_tmux_reattach().unwrap();
        assert_eq!(reattach.len(), 1);
        assert_eq!(reattach[0].0.task_ref, t3.task_ref);
        assert_eq!(reattach[0].1.execution_ref, "exe_t3");

        // Misattached active job + experiment must now belong to Turn 3.
        let rebound_job = store.get_job("job_arena_live").unwrap().unwrap();
        assert_eq!(rebound_job.task_ref, t3.task_ref);
        assert_eq!(rebound_job.execution_ref.as_deref(), Some("exe_t3"));
        let rebound_exp = store.get_experiment("job_arena_live").unwrap().unwrap();
        assert_eq!(rebound_exp.task_ref, t3.task_ref);

        // Also verify `set_manual_tmux_state(true)` clears stale ENGINE_RESTARTED.
        {
            let conn = store.lock().unwrap();
            conn.execute(
                "UPDATE executions SET state = 'FAILED', error_code = 'ENGINE_RESTARTED' \
                 WHERE execution_ref = 'exe_t3'",
                [],
            )
            .unwrap();
            conn.execute(
                "UPDATE tasks SET state = 'FAILED', error_code = 'ENGINE_RESTARTED', \
                 retry_required = 1 WHERE task_ref = ?1",
                params![t3.task_ref],
            )
            .unwrap();
        }
        store
            .set_manual_tmux_state(&t3.task_ref, true, None)
            .unwrap();
        let manual_t3 = store.get_task(&t3.task_ref).unwrap().unwrap();
        assert_eq!(manual_t3.state, model::TASK_RUNNING);
        assert_eq!(manual_t3.error_code, None);
        assert!(!manual_t3.retry_required);
        let manual_exec = store.latest_execution(&t3.task_ref).unwrap().unwrap();
        assert_eq!(manual_exec.state, "COMPLETED");
        assert_eq!(manual_exec.error_code, None);
    }

    #[test]
    fn auto_title_flag_parent_inheritance_and_update_lifecycle() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("auto_title.sqlite3")).unwrap();

        // 1. Untitled root task marks auto_title = true.
        let untitled = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "请在 workstation-p620 上构建 Stage 4 热路径推理库".into(),
                title: None,
                project: Some("orion-microfm".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert!(store.needs_auto_title(&untitled.task_ref).unwrap());

        // Updating the title writes task.title_updated, clears needs_auto_title, and updates row.
        assert!(
            store
                .update_task_title(&untitled.task_ref, "Stage 4 热路径推理库")
                .unwrap()
        );
        let refreshed = store.get_task(&untitled.task_ref).unwrap().unwrap();
        assert_eq!(refreshed.title, "Stage 4 热路径推理库");
        assert!(!store.needs_auto_title(&untitled.task_ref).unwrap());

        // 2. Explicit title never triggers auto_title.
        let explicit = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "check status".into(),
                title: Some("Orion-MicroFM Stage 4".into()),
                project: Some("orion-microfm".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert_eq!(explicit.title, "Orion-MicroFM Stage 4");
        assert!(!store.needs_auto_title(&explicit.task_ref).unwrap());

        // 3. Untitled follow-up inherits parent title and does not trigger auto_title.
        let child = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "继续跑下一组参数".into(),
                title: None,
                project: Some("orion-microfm".into()),
                model: None,
                parent_task_id: Some(refreshed.task_ref.clone()),
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert_eq!(child.title, "Stage 4 热路径推理库");
        assert!(!store.needs_auto_title(&child.task_ref).unwrap());
    }

    #[test]
    fn begin_retry_execution_advances_attempt_and_records_start_retry_event() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("retry.sqlite3")).unwrap();
        let task = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: dir.path().display().to_string(),
                prompt: "readonly probe".into(),
                title: Some("Agy Start Retry".into()),
                project: None,
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&task.task_ref, "exe_retry_1").unwrap());

        let attempt = store
            .begin_retry_execution(
                &task.task_ref,
                "exe_retry_1",
                "exe_retry_2",
                "AGY_SESSION_START_TIMEOUT",
            )
            .unwrap();
        assert_eq!(attempt, 2);

        let first = store
            .execution_for_task(&task.task_ref, "exe_retry_1")
            .unwrap()
            .unwrap();
        assert_eq!(first.state, model::TASK_FAILED);
        assert_eq!(
            first.error_code.as_deref(),
            Some("AGY_SESSION_START_TIMEOUT")
        );

        let second = store.latest_execution(&task.task_ref).unwrap().unwrap();
        assert_eq!(second.execution_ref, "exe_retry_2");
        assert_eq!(second.attempt, 2);
        assert_eq!(second.state, "STARTING");

        let refreshed = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(refreshed.state, model::TASK_RUNNING);
        assert_eq!(refreshed.stage, "STARTING");
        assert!(refreshed.error_code.is_none());

        let (events, _) = store.events_after(&task.task_ref, 0, 50).unwrap();
        let retry_event = events
            .iter()
            .find(|event| event.kind == "provider.tmux.start_retry")
            .expect("provider.tmux.start_retry event recorded");
        assert_eq!(retry_event.execution_ref.as_deref(), Some("exe_retry_2"));
        let payload: Value = serde_json::from_str(&retry_event.payload).unwrap();
        assert_eq!(payload["attempt"].as_i64(), Some(2));
        assert_eq!(
            payload["error_code"].as_str(),
            Some("AGY_SESSION_START_TIMEOUT")
        );
    }

    #[test]
    fn readonly_defaults_to_bare_capsule_and_skips_background_distill() {
        let dir = tempfile::tempdir().unwrap();
        let repo_ws = dir.path().join("loop");
        std::fs::create_dir_all(&repo_ws).unwrap();
        std::fs::write(repo_ws.join("FACTS.md"), "# Loop Facts\n").unwrap();
        let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();

        let ro_task = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: repo_ws.to_string_lossy().into_owned(),
                prompt: "[LOOP_READONLY]\n精确审计 capsules.rs L1660-L1730".into(),
                title: Some("切片审计胶囊渲染".into()),
                project: Some("loop".into()),
                model: Some("claude-opus-5-5-high@high".into()),
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert_eq!(ro_task.capsule_id.as_deref(), Some("none"));
        assert_eq!(ro_task.effective_prompt, ro_task.prompt);
        assert!(!store.should_distill_completed_task(&ro_task, Some("PASS")));

        let explicit_cap_ro = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: repo_ws.to_string_lossy().into_owned(),
                prompt: "[LOOP_READONLY]\n带胶囊审计".into(),
                title: Some("带胶囊审计".into()),
                project: Some("loop".into()),
                model: Some("claude-opus-5-5-high@high".into()),
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("loop-dev".into()),
                callback_chat: None,
            })
            .unwrap();
        assert_eq!(explicit_cap_ro.capsule_id.as_deref(), Some("loop-dev"));
        assert!(!explicit_cap_ro.effective_prompt.contains("loop-pi-kit"));
        assert!(
            explicit_cap_ro
                .effective_prompt
                .contains("loop_inspect_artifact")
        );
        assert!(!store.should_distill_completed_task(&explicit_cap_ro, Some("PASS")));

        let normal_task = store
            .submit(SubmitRequest {
                provider: "pi".into(),
                workspace: repo_ws.to_string_lossy().into_owned(),
                prompt: "实现保留期裁剪单测".into(),
                title: Some("实现保留期裁剪单测".into()),
                project: Some("loop".into()),
                model: Some("opencode-go/deepseek-v4.1-flash".into()),
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("loop-dev".into()),
                callback_chat: None,
            })
            .unwrap();
        assert!(normal_task.effective_prompt.contains("inspect_artifact"));
        assert!(store.should_distill_completed_task(&normal_task, Some("PASS")));
        assert!(!store.should_distill_completed_task(&normal_task, Some("FAILED")));
    }

    #[test]
    fn v2_submit_expand_finish_settles_memory_utility_and_updates_capsule_ledger() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("engine.sqlite3");
        let store = Store::open(&db_path).unwrap().with_host("imac");
        let mem_root = crate::engine::memory::memory_root_for_db(store.path());
        let cap_root = crate::engine::capsules::capsules_root_for_db(store.path());
        crate::engine::capsules::ensure_builtin_capsules(&cap_root).unwrap();

        let ws = dir.path().join("loop");
        std::fs::create_dir_all(&ws).unwrap();

        let m_expanded = crate::engine::memory::append_entry_with_meta(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_seed_1"),
            "Store::finish 必须在 prune_managed_events 之后保留 memory.expanded 事件并结算效用分",
            Some("Store::finish 结算记忆效用分规范"),
            vec!["kernel/src/engine/store.rs".into()],
        )
        .unwrap();
        let m_ignored = crate::engine::memory::append_entry_with_meta(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_seed_2"),
            "MonitorApp 侧边栏胶囊芯片保持 Linear 极简中性色层级",
            Some("MonitorApp 胶囊芯片视觉层级"),
            vec!["MonitorApp/**".into()],
        )
        .unwrap();

        let task = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: "更新 kernel/src/engine/store.rs 的终态结算逻辑并对齐 MonitorApp 胶囊展示"
                    .into(),
                title: Some("落地记忆终态效用结算".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("loop-dev".into()),
                callback_chat: None,
            })
            .unwrap();
        assert!(task.effective_prompt.contains("[Loop Memory Index"));

        let queued = store
            .latest_event_payload(&task.task_ref, "task.queued")
            .unwrap()
            .unwrap();
        let exposed: Vec<String> = queued["exposed_memory_ids"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|v| v.as_str().map(str::to_owned))
            .collect();
        assert!(exposed.contains(&m_expanded.id));
        assert!(exposed.contains(&m_ignored.id));

        assert!(store.claim(&task.task_ref, "exe_v2_1").unwrap());
        store
            .append_event(
                &task.task_ref,
                Some("exe_v2_1"),
                "memory.expanded",
                "exact",
                None,
                &json!({
                    "requested_ids": [format!("m:{}", m_expanded.id)],
                    "expanded_memory_ids": [m_expanded.id],
                    "expanded_skill_ids": [],
                    "not_found": [],
                }),
            )
            .unwrap();

        store
            .finish(
                &task.task_ref,
                "exe_v2_1",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("已完成 store.rs 终态效用结算与胶囊台账写入".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();

        // Protected event survived terminal pruning
        assert!(
            store
                .latest_event_payload(&task.task_ref, "memory.expanded")
                .unwrap()
                .is_some()
        );

        let entries = crate::engine::memory::read_entries(&mem_root, Some("loop"), None, None, 10);
        let refreshed_exp = entries.iter().find(|e| e.id == m_expanded.id).unwrap();
        let refreshed_ign = entries.iter().find(|e| e.id == m_ignored.id).unwrap();
        assert_eq!(refreshed_exp.utility, 2);
        assert_eq!(refreshed_exp.exposures, 0);
        assert!(refreshed_exp.expansions >= 1);
        assert_eq!(refreshed_ign.utility, 0);
        assert_eq!(refreshed_ign.exposures, 1);

        let ledger = crate::engine::capsules::load_capsule_ledger(&cap_root, "loop-dev")
            .unwrap()
            .expect("capsule ledger created on finish");
        assert_eq!(
            ledger.last_task_ref.as_deref(),
            Some(task.task_ref.as_str())
        );
        assert_eq!(ledger.active_goal, "落地记忆终态效用结算");
        assert!(!ledger.verified_artifacts.is_empty());
    }

    #[test]
    fn continue_session_omitting_model_revalidates_inherited_parent_and_preserves_readonly_policy()
    {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("continue_firewall.sqlite3");
        let ws = dir.path().join("repo");
        std::fs::create_dir_all(&ws).unwrap();
        let store = Store::open(&db_path).unwrap().with_host("imac");

        let mut policy = crate::engine::routing_policy::RoutingPolicy::default();
        policy.providers.get_mut("agy").unwrap().allow_cli_default = false;
        crate::engine::routing_policy::save_for_db(&db_path, policy.clone()).unwrap();

        // Audit model (`claude-opus-5-5-high`) without read-only marker must be rejected.
        let writable_audit_err = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: "尝试以可写模式运行审计模型".into(),
                title: Some("违规可写审计".into()),
                project: Some("loop".into()),
                model: Some("claude-opus-5-5-high@medium".into()),
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap_err();
        assert_eq!(writable_audit_err, "MODEL_ROUTING_POLICY_INVALID");

        // Read-only audit parent succeeds.
        let parent = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: "[LOOP_READONLY]\n初审 store.rs L1150-L1210".into(),
                title: Some("初审防火墙".into()),
                project: Some("loop".into()),
                model: Some("claude-opus-5-5-high@medium".into()),
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&parent.task_ref, "exe_p1").unwrap());
        store
            .finish(
                &parent.task_ref,
                "exe_p1",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("ready for round 2".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();

        // Direct `Store::submit` continue omitting base model (passing effort-only `@high` and no
        // `[LOOP_READONLY]` in child prompt) must inherit BOTH `claude-opus-5-5-high` and read-only.
        let child_effort_only = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: "复核新增切片".into(),
                title: None,
                project: Some("loop".into()),
                model: Some("@high".into()),
                parent_task_id: Some(parent.task_ref.clone()),
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: true,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert_eq!(
            child_effort_only.model.as_deref(),
            Some("claude-opus-5-5-high@high")
        );
        assert!(crate::engine::tmux_runner::is_read_only_task(
            Some(&store),
            &child_effort_only
        ));

        // Hot-reload policy revoking `claude-opus-5-5`: omitting model (both `None` and `@high`)
        // on `continue_session` must now be blocked by the firewall.
        policy
            .providers
            .get_mut("agy")
            .unwrap()
            .allowed_models
            .retain(|m| !m.contains("claude-opus-5-5"));
        policy.audit_policy.model = "gemini-4-carbon-high".into();
        crate::engine::routing_policy::save_for_db(&db_path, policy).unwrap();

        for omitted_model in [None, Some("@high".to_owned())] {
            let err = store
                .submit(SubmitRequest {
                    provider: "agy".into(),
                    workspace: ws.to_string_lossy().into_owned(),
                    prompt: "策略吊销后继续会话".into(),
                    title: None,
                    project: Some("loop".into()),
                    model: omitted_model,
                    parent_task_id: Some(parent.task_ref.clone()),
                    execution_mode: Some("tmux".into()),
                    tmux_tag: None,
                    continue_session: true,
                    capsule_id: None,
                    callback_chat: None,
                })
                .unwrap_err();
            assert_eq!(err, "MODEL_ROUTING_POLICY_INVALID");
        }
    }

    #[test]
    fn set_stage_enforces_running_substage_whitelist_and_finish_validates_terminal_states() {
        let dir = tempfile::tempdir().unwrap();
        let ws = dir.path().join("ws");
        std::fs::create_dir_all(&ws).unwrap();
        let store = Store::open(&dir.path().join("stage_whitelist.sqlite3")).unwrap();

        let task = store
            .submit(SubmitRequest {
                provider: "pi".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: "verify stage whitelist".into(),
                title: Some("校验阶段白名单".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&task.task_ref, "exe_stage_wl").unwrap());

        for valid in model::VALID_TASK_STAGES {
            assert!(model::is_valid_task_stage(valid));
            assert_eq!(model::validate_task_stage(valid).unwrap(), valid);
        }
        for running_stage in model::RUNNING_TASK_STAGES {
            assert!(model::is_valid_running_task_stage(running_stage));
            store.set_stage(&task.task_ref, running_stage).unwrap();
            let row = store.get_task(&task.task_ref).unwrap().unwrap();
            assert_eq!(row.stage, running_stage);
        }

        store
            .set_stage(&task.task_ref, model::TASK_RUNNING)
            .unwrap();
        for disallowed in [
            "",
            "SUBITTED",
            "SUBMITTED",
            "BOGUS",
            "IDLE",
            "running",
            " RUNNING ",
            model::TASK_QUEUED,
            model::TASK_COMPLETED,
            model::TASK_FAILED,
            model::TASK_CANCELLED,
        ] {
            assert!(!model::is_valid_running_task_stage(disallowed));
            let err = store.set_stage(&task.task_ref, disallowed).unwrap_err();
            assert_eq!(err, "TASK_STAGE_INVALID");
        }
        for bad_finish in ["QUEUED", "RUNNING", "WAITING_JOBS", "BOGUS"] {
            let err = store
                .finish(
                    &task.task_ref,
                    "exe_stage_wl",
                    Finish {
                        state: bad_finish,
                        result_status: None,
                        result_text: None,
                        error_code: None,
                        error_message: None,
                    },
                )
                .unwrap_err();
            assert_eq!(err, "TASK_STATE_INVALID");
        }
        let after = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(after.stage, model::TASK_RUNNING);
    }

    #[test]
    fn cancelling_live_runner_parked_background_requests_cooperative_cancel() {
        let dir = tempfile::tempdir().unwrap();
        let ws = dir.path().join("ws_live_bg");
        std::fs::create_dir_all(&ws).unwrap();
        let store = Store::open(&dir.path().join("live_bg.sqlite3")).unwrap();

        let task = store
            .submit(SubmitRequest {
                provider: "pi".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: "parked background turn".into(),
                title: Some("活跃会话后台等待取消".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&task.task_ref, "exe_live_bg").unwrap());
        store
            .mark_tmux_running(
                &task.task_ref,
                "exe_live_bg",
                "loop-live-bg",
                Some("%1"),
                None,
                "pi",
            )
            .unwrap();
        assert!(
            store
                .set_stage(&task.task_ref, model::STAGE_WAITING_JOBS)
                .unwrap()
        );
        store
            .register_job(&JobRegistration {
                job_ref: "job_live_bg".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_live_bg".into()),
                name: "bg_cmd".into(),
                command: "echo ok".into(),
                cwd: ws.to_string_lossy().into_owned(),
                pid: None,
                pgid: None,
                state: model::JOB_RUNNING.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();

        let outcome = store.request_cancel(&task.task_ref).unwrap();
        assert_eq!(outcome, CancelOutcome::Requested);
        assert!(store.is_cancel_requested(&task.task_ref).unwrap());
        let mid = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(mid.state, model::TASK_RUNNING);

        store
            .finish(
                &task.task_ref,
                "exe_live_bg",
                Finish {
                    state: model::TASK_CANCELLED,
                    result_status: Some("CANCELLED".into()),
                    result_text: None,
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let job = store.get_job("job_live_bg").unwrap().unwrap();
        assert_eq!(job.state, model::JOB_CANCELLED);
    }
    #[test]
    #[cfg(unix)]
    fn cancelling_waiting_jobs_holds_workspace_lock_until_process_dies_and_fires_campaign_hooks() {
        use std::os::unix::process::CommandExt;
        use std::sync::{
            Arc,
            atomic::{AtomicBool, Ordering},
        };

        let dir = tempfile::tempdir().unwrap();
        let ws = dir.path().join("repo");
        std::fs::create_dir_all(&ws).unwrap();
        let ready_file = dir.path().join("job.ready");
        let sigterm_file = dir.path().join("job.sigterm");
        let store = Arc::new(Store::open(&dir.path().join("cancel_wj.sqlite3")).unwrap());

        let campaign = store
            .create_campaign(CampaignCreate {
                workspace: ws.to_string_lossy().into_owned(),
                title: Some("取消顺序回归实验".into()),
                goal: "verify waiting_jobs cancel ordering".into(),
                strategy_tag: None,
                provider: "pi".into(),
                model: None,
                critic_provider: None,
                critic_model: None,
                execution_mode: Some("tmux".into()),
                max_rounds: 1,
                max_wall_time_s: 600,
                max_no_improve_streak: 1,
                funnel_stages_json: None,
                primary_metric: None,
            })
            .unwrap();

        let task = store
            .submit(SubmitRequest {
                provider: "pi".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: "run managed job".into(),
                title: Some("等待后台作业取消测试".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap();
        store
            .record_campaign_round(&CampaignRoundCreate {
                campaign_ref: campaign.campaign_ref.clone(),
                round_num: 1,
                stage: 1,
                role: model::CAMPAIGN_ROLE_RESEARCHER.into(),
                task_ref: task.task_ref.clone(),
                worktree_path: None,
                git_branch: None,
            })
            .unwrap();

        assert!(store.claim(&task.task_ref, "exe_wj_1").unwrap());

        let script = format!(
            "trap 'echo term > \"{}\"; sleep 0.25; exit 0' TERM; echo ready > \"{}\"; i=0; while [ $i -lt 100 ]; do sleep 0.05; i=$((i+1)); done",
            sigterm_file.display(),
            ready_file.display()
        );
        let mut child = std::process::Command::new("/bin/sh")
            .args(["-c", &script])
            .process_group(0)
            .spawn()
            .unwrap();
        let child_pid = child.id() as i64;
        let reaper = std::thread::spawn(move || {
            let _ = child.wait();
        });
        for _ in 0..100 {
            if ready_file.exists() {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        assert!(ready_file.exists(), "child job must enter trap loop");

        store
            .register_job(&JobRegistration {
                job_ref: "job_wj_order".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_wj_1".into()),
                name: "slow_shutdown_job".into(),
                command: "sleep".into(),
                cwd: ws.to_string_lossy().into_owned(),
                pid: Some(child_pid),
                pgid: Some(child_pid),
                state: model::JOB_RUNNING.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();
        store
            .upsert_experiment(&ExperimentWrite {
                job_ref: "job_wj_order".into(),
                task_ref: task.task_ref.clone(),
                workspace: ws.to_string_lossy().into_owned(),
                project: "loop".into(),
                name: "slow_shutdown_exp".into(),
                strategy_tag: None,
                hypothesis: None,
                command: "sleep".into(),
                cwd: ws.to_string_lossy().into_owned(),
                git_sha: None,
                git_branch: None,
                git_dirty: None,
                state: model::JOB_RUNNING.into(),
                exit_code: None,
                duration_seconds: None,
                params_json: None,
                metrics_json: None,
                artifacts_json: None,
                created_at: model::now(),
                completed_at: None,
            })
            .unwrap();
        assert!(store.set_waiting_jobs(&task.task_ref, "exe_wj_1").unwrap());

        let observed_mid_shutdown = Arc::new(AtomicBool::new(false));
        let store_obs = Arc::clone(&store);
        let task_ref_obs = task.task_ref.clone();
        let ws_str = task.workspace.clone();
        let sigterm_obs = sigterm_file.clone();
        let flag_obs = Arc::clone(&observed_mid_shutdown);
        let observer = std::thread::spawn(move || {
            for _ in 0..300 {
                if sigterm_obs.exists() {
                    let late_err = store_obs
                        .register_job(&JobRegistration {
                            job_ref: "job_late_escape".into(),
                            task_ref: task_ref_obs.clone(),
                            execution_ref: Some("exe_wj_1".into()),
                            name: "late_escape".into(),
                            command: "echo nope".into(),
                            cwd: ws_str.clone(),
                            pid: None,
                            pgid: None,
                            state: model::JOB_STARTING.into(),
                            log_path: None,
                            params_json: None,
                            progress_file: None,
                            metrics_file: None,
                            expected_artifacts_json: None,
                            on_complete_prompt: None,
                            started_at: model::now(),
                        })
                        .unwrap_err();
                    assert_eq!(late_err, "TASK_CANCELLED");
                    // P1-A: passive sampler telemetry (`pid = None, pgid = None`) while cancelling
                    // must NOT prematurely flip `job_wj_order` to `CANCELLED` before signal teardown.
                    store_obs
                        .update_job_telemetry(
                            "job_wj_order",
                            None,
                            None,
                            None,
                            Some(12.5),
                            Some(4096),
                            None,
                            None,
                        )
                        .unwrap();
                    assert_eq!(
                        store_obs.get_job("job_wj_order").unwrap().unwrap().state,
                        model::JOB_RUNNING
                    );
                    let snap = store_obs.get_task(&task_ref_obs).unwrap().unwrap();
                    assert_eq!(snap.state, model::TASK_RUNNING);
                    assert!(snap.cancel_requested_at.is_some());
                    assert!(store_obs.running_workspaces().unwrap().contains(&ws_str));
                    assert!(store_obs.list_waiting_jobs_tasks().unwrap().is_empty());
                    store_obs
                        .finish_job("job_wj_order", model::JOB_FAILED, Some(-15))
                        .unwrap();
                    assert_eq!(
                        store_obs.resume_from_jobs(&task_ref_obs).unwrap(),
                        None,
                        "cancelling WAITING_JOBS task must never be requeued by watcher"
                    );
                    flag_obs.store(true, Ordering::Release);
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
        });

        let outcome = store.request_cancel(&task.task_ref).unwrap();
        assert_eq!(outcome, CancelOutcome::Cancelled);
        observer.join().unwrap();
        reaper.join().unwrap();
        assert!(
            observed_mid_shutdown.load(Ordering::Acquire),
            "observer must witness workspace lock held during SIGTERM grace window"
        );
        assert!(!crate::engine::jobs::group_alive(child_pid));

        assert!(
            !store
                .running_workspaces()
                .unwrap()
                .contains(&task.workspace)
        );
        let final_task = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(final_task.state, model::TASK_CANCELLED);
        assert_eq!(final_task.stage, model::TASK_CANCELLED);
        let final_job = store.get_job("job_wj_order").unwrap().unwrap();
        assert_eq!(final_job.state, model::JOB_CANCELLED);
        assert_eq!(final_job.exit_code, Some(-15));
        let final_exp = store.get_experiment("job_wj_order").unwrap().unwrap();
        assert_eq!(final_exp.state, model::JOB_CANCELLED);

        let rounds = store.list_campaign_rounds(&campaign.campaign_ref).unwrap();
        assert_eq!(rounds.len(), 1);
        assert!(
            rounds[0].completed_at.is_some(),
            "Campaign round must receive on_task_finished callback when cancelled in WAITING_JOBS"
        );
    }

    #[test]
    fn completed_turn_clears_stale_cancel_request_and_recover_converges_stranded_cancelling_jobs() {
        let dir = tempfile::tempdir().unwrap();
        let ws = dir.path().join("ws_p22");
        std::fs::create_dir_all(&ws).unwrap();
        let store = Store::open(&dir.path().join("p22.sqlite3")).unwrap();

        let t1 = store
            .submit(SubmitRequest {
                provider: "pi".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: "normal completion beats cancel".into(),
                title: Some("正常完成清理取消标记".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&t1.task_ref, "exe_p22_1").unwrap());
        assert_eq!(
            store.request_cancel(&t1.task_ref).unwrap(),
            CancelOutcome::Requested
        );
        store
            .finish(
                &t1.task_ref,
                "exe_p22_1",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("done".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let done_t1 = store.get_task(&t1.task_ref).unwrap().unwrap();
        assert!(done_t1.cancel_requested_at.is_none());

        store
            .register_job(&JobRegistration {
                job_ref: "job_reopened_ok".into(),
                task_ref: t1.task_ref.clone(),
                execution_ref: Some("exe_p22_1".into()),
                name: "adopted_bg".into(),
                command: "echo bg".into(),
                cwd: ws.to_string_lossy().into_owned(),
                pid: None,
                pgid: None,
                state: model::JOB_RUNNING.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();
        assert!(store.reopen_for_jobs(&t1.task_ref).unwrap());
        assert_eq!(store.list_waiting_jobs_tasks().unwrap().len(), 1);
        store
            .finish_job("job_reopened_ok", model::JOB_COMPLETED, Some(0))
            .unwrap();
        assert_eq!(
            store.get_job("job_reopened_ok").unwrap().unwrap().state,
            model::JOB_COMPLETED
        );
        assert!(store.resume_from_jobs(&t1.task_ref).unwrap().is_some());

        let t2 = store
            .submit(SubmitRequest {
                provider: "pi".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: "crash mid cancel".into(),
                title: Some("崩溃恢复收敛取消态".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&t2.task_ref, "exe_p22_2").unwrap());
        store
            .register_job(&JobRegistration {
                job_ref: "job_crashed_cancel".into(),
                task_ref: t2.task_ref.clone(),
                execution_ref: Some("exe_p22_2".into()),
                name: "dead_job".into(),
                command: "sleep 1".into(),
                cwd: ws.to_string_lossy().into_owned(),
                pid: None,
                pgid: None,
                state: model::JOB_RUNNING.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();
        assert!(store.set_waiting_jobs(&t2.task_ref, "exe_p22_2").unwrap());
        {
            let conn = store.lock().unwrap();
            conn.execute(
                "UPDATE tasks SET cancel_requested_at = ?1 WHERE task_ref = ?2",
                params![model::now(), t2.task_ref],
            )
            .unwrap();
        }
        store.recover_interrupted().unwrap();
        let healed_t2 = store.get_task(&t2.task_ref).unwrap().unwrap();
        assert_eq!(healed_t2.state, model::TASK_CANCELLED);
        assert_eq!(healed_t2.stage, model::TASK_CANCELLED);
        assert!(!healed_t2.retry_required);
        assert_eq!(
            store.get_job("job_crashed_cancel").unwrap().unwrap().state,
            model::JOB_CANCELLED
        );
    }

    #[test]
    #[cfg(unix)]
    fn late_pid_telemetry_after_starting_job_cancelled_terminates_newly_spawned_child() {
        use std::os::unix::process::CommandExt;

        let dir = tempfile::tempdir().unwrap();
        let ws = dir.path().join("ws_p1b");
        std::fs::create_dir_all(&ws).unwrap();
        let store = Store::open(&dir.path().join("p1b.sqlite3")).unwrap();

        let task = store
            .submit(SubmitRequest {
                provider: "pi".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: "starting job pid race".into(),
                title: Some("启动竞态补报进程终止".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&task.task_ref, "exe_p1b").unwrap());
        store
            .register_job(&JobRegistration {
                job_ref: "job_p1b_starting".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_p1b".into()),
                name: "race_job".into(),
                command: "sleep 30".into(),
                cwd: ws.to_string_lossy().into_owned(),
                pid: None,
                pgid: None,
                state: model::JOB_STARTING.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();
        assert!(store.set_waiting_jobs(&task.task_ref, "exe_p1b").unwrap());

        // Cancel completes while the job row still has pid=None, pgid=None.
        assert_eq!(
            store.request_cancel(&task.task_ref).unwrap(),
            CancelOutcome::Cancelled
        );
        let cancelled_job = store.get_job("job_p1b_starting").unwrap().unwrap();
        assert_eq!(cancelled_job.state, model::JOB_CANCELLED);
        assert!(cancelled_job.pid.is_none());

        // Simulate `loop-job` spawning its detached process group moments after
        // `register_job` and reporting `Some(pid)` via `update_job_telemetry`.
        let mut child = std::process::Command::new("/bin/sh")
            .args(["-c", "sleep 30"])
            .process_group(0)
            .spawn()
            .unwrap();
        let child_pid = child.id() as i64;
        let err = store
            .update_job_telemetry(
                "job_p1b_starting",
                Some(child_pid),
                Some(child_pid),
                Some(model::JOB_RUNNING),
                None,
                None,
                None,
                None,
            )
            .unwrap_err();
        assert_eq!(err, "TASK_CANCELLED");

        let mut reaped = false;
        for _ in 0..40 {
            if let Ok(Some(_)) = child.try_wait() {
                reaped = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        if !reaped {
            let _ = child.kill();
            let _ = child.wait();
        }
        assert!(
            reaped,
            "late-reported child process must be terminated on P1-B race"
        );
        let updated_job = store.get_job("job_p1b_starting").unwrap().unwrap();
        assert_eq!(updated_job.pid, Some(child_pid));
        assert_eq!(updated_job.pgid, Some(child_pid));
    }

    #[test]
    fn fail_queued_emits_terminal_failed_callback_once_outside_lock() {
        use crate::engine::callback_notify::{EVENT_FAILED, should_notify, test_hook};

        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("fail_queued_callback.sqlite3")).unwrap();
        let task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "do work".into(),
                title: Some("Queued Failure".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: Some("gemini-chat-fail-queued".into()),
            })
            .unwrap();

        store.fail_queued(&task.task_ref, "PREPARE_FAILED").unwrap();

        let failed = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(failed.state, model::TASK_FAILED);
        assert_eq!(failed.error_code.as_deref(), Some("PREPARE_FAILED"));
        assert!(should_notify(
            &failed.task_ref,
            &failed.execution_mode,
            failed.callback_chat.as_deref(),
            false,
        ));
        let recorded = test_hook::take(&task.task_ref);
        assert_eq!(recorded.len(), 1);
        assert_eq!(recorded[0].event, EVENT_FAILED);
        assert!(
            recorded[0].lock_free,
            "callback must spawn after the SQLite connection lock is released"
        );

        // A second call is a no-op because the task already left QUEUED.
        store.fail_queued(&task.task_ref, "PREPARE_FAILED").unwrap();
        assert!(test_hook::take(&task.task_ref).is_empty());
    }

    #[test]
    fn queued_cancel_emits_cancelled_callback_once_outside_lock() {
        use crate::engine::callback_notify::{EVENT_CANCELLED, test_hook};

        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("cancel_callback.sqlite3")).unwrap();
        let task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "do work".into(),
                title: Some("Queued Cancel".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: Some("gemini-chat-cancel-queued".into()),
            })
            .unwrap();

        assert_eq!(
            store.request_cancel(&task.task_ref).unwrap(),
            CancelOutcome::Cancelled
        );
        let recorded = test_hook::take(&task.task_ref);
        assert_eq!(recorded.len(), 1);
        assert_eq!(recorded[0].event, EVENT_CANCELLED);
        assert!(
            recorded[0].lock_free,
            "callback must spawn after the SQLite connection lock is released"
        );

        // Repeating cancel on a terminal task neither rewrites nor re-notifies.
        assert_eq!(
            store.request_cancel(&task.task_ref).unwrap(),
            CancelOutcome::Terminal
        );
        assert!(test_hook::take(&task.task_ref).is_empty());
    }

    #[test]
    fn settle_memory_and_capsule_ledger_is_idempotent_across_repeat_and_prune() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("settle_idempotent.sqlite3");
        let store = Store::open(&db_path).unwrap().with_host("imac");
        let mem_root = crate::engine::memory::memory_root_for_db(store.path());
        let cap_root = crate::engine::capsules::capsules_root_for_db(store.path());
        crate::engine::capsules::ensure_builtin_capsules(&cap_root).unwrap();

        let ws = dir.path().join("loop");
        std::fs::create_dir_all(&ws).unwrap();

        let m_expanded = crate::engine::memory::append_entry_with_meta(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_idem_seed_1"),
            "Store::settle_memory_and_capsule_ledger 必须在单事务内原子写入 memory.settled",
            Some("原子结算哨兵约束"),
            vec!["kernel/src/engine/store.rs".into()],
        )
        .unwrap();
        let m_ignored = crate::engine::memory::append_entry_with_meta(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_idem_seed_2"),
            "MonitorApp 侧边栏胶囊芯片保持中性色层级",
            Some("胶囊芯片视觉规范"),
            vec!["MonitorApp/**".into()],
        )
        .unwrap();

        let task = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: "修改 kernel/src/engine/store.rs 原子结算逻辑并检查 MonitorApp 展示".into(),
                title: Some("原子结算幂等测试".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("loop-dev".into()),
                callback_chat: None,
            })
            .unwrap();

        let queued = store
            .latest_event_payload(&task.task_ref, "task.queued")
            .unwrap()
            .unwrap();
        let exposed: Vec<String> = queued["exposed_memory_ids"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|v| v.as_str().map(str::to_owned))
            .collect();
        assert!(exposed.contains(&m_expanded.id));
        assert!(exposed.contains(&m_ignored.id));

        let exec_ref = "exe_settle_idem_1";
        assert!(store.claim(&task.task_ref, exec_ref).unwrap());
        store
            .append_event(
                &task.task_ref,
                Some(exec_ref),
                "memory.expanded",
                "exact",
                None,
                &json!({
                    "requested_ids": [format!("m:{}", m_expanded.id)],
                    "expanded_memory_ids": [m_expanded.id],
                    "expanded_skill_ids": [],
                    "not_found": [],
                }),
            )
            .unwrap();

        store
            .finish(
                &task.task_ref,
                exec_ref,
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("首次终态结算完成".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();

        // Immediate repeat settlement (both direct and via finish) must be no-ops.
        store.settle_memory_and_capsule_ledger(
            &task.task_ref,
            exec_ref,
            model::TASK_COMPLETED,
            Some("首次终态结算完成"),
        );

        // Exceed MANAGED_EVENT_PER_TASK and prune; protected `memory.settled` must survive.
        for i in 0..(MANAGED_EVENT_PER_TASK + 25) {
            store
                .append_event(
                    &task.task_ref,
                    Some(exec_ref),
                    "provider.assistant.message",
                    "exact",
                    None,
                    &json!({"step": i}),
                )
                .unwrap();
        }
        assert!(store.prune_managed_events().unwrap() > 0);

        store
            .finish(
                &task.task_ref,
                exec_ref,
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("裁剪后重复 finish".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        store.settle_memory_and_capsule_ledger(
            &task.task_ref,
            exec_ref,
            model::TASK_COMPLETED,
            Some("裁剪后再次直接结算"),
        );

        let entries = crate::engine::memory::read_entries(&mem_root, Some("loop"), None, None, 10);
        let refreshed_exp = entries.iter().find(|e| e.id == m_expanded.id).unwrap();
        let refreshed_ign = entries.iter().find(|e| e.id == m_ignored.id).unwrap();
        assert_eq!(refreshed_exp.utility, 2);
        assert_eq!(refreshed_exp.exposures, 0);
        assert!(refreshed_exp.expansions >= 1);
        assert_eq!(refreshed_ign.utility, 0);
        assert_eq!(refreshed_ign.exposures, 1);

        let settled_count: i64 = {
            let conn = store.lock().unwrap();
            conn.query_row(
                "SELECT COUNT(*) FROM events WHERE task_ref = ?1 AND execution_ref = ?2 \
                 AND kind = 'memory.settled'",
                params![task.task_ref, exec_ref],
                |r| r.get(0),
            )
            .unwrap()
        };
        assert_eq!(settled_count, 1);

        let ledger = crate::engine::capsules::load_capsule_ledger(&cap_root, "loop-dev")
            .unwrap()
            .expect("capsule ledger created on finish");
        assert_eq!(ledger.verified_artifacts.len(), 1);
    }

    #[test]
    fn settle_empty_memory_and_skills_writes_sentinel_and_prevents_duplicate_capsule_ledger() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("settle_empty_sentinel.sqlite3");
        let store = Store::open(&db_path).unwrap().with_host("imac");
        let cap_root = crate::engine::capsules::capsules_root_for_db(store.path());

        let empty_cap = crate::engine::capsules::MemoryCapsule {
            id: "empty-ledger-cap".into(),
            name: "Empty Ledger Capsule".into(),
            icon: "circle".into(),
            origin: crate::engine::capsules::CapsuleOrigin::Custom,
            description: "Test capsule with zero skills".into(),
            repos: Vec::new(),
            memory_projects: Vec::new(),
            mcps: Vec::new(),
            skills_and_runbooks: Vec::new(),
            routing_hint: String::new(),
            keywords: Vec::new(),
            use_count: 0,
            updated_at: model::now(),
            preference_signals: Default::default(),
            external_sources: Vec::new(),
            learned_skills: Vec::new(),
        };
        crate::engine::capsules::save_capsule(&cap_root, &empty_cap).unwrap();

        let ws = dir.path().join("empty_ws");
        std::fs::create_dir_all(&ws).unwrap();

        let task = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: "无记忆与技能的普通任务".into(),
                title: Some("空记忆哨兵幂等".into()),
                project: Some("empty_proj".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("empty-ledger-cap".into()),
                callback_chat: None,
            })
            .unwrap();

        let queued = store
            .latest_event_payload(&task.task_ref, "task.queued")
            .unwrap()
            .unwrap();
        assert!(queued["exposed_memory_ids"].as_array().unwrap().is_empty());
        assert!(queued["inlined_skill_ids"].as_array().unwrap().is_empty());

        let exec_ref = "exe_empty_sentinel_1";
        assert!(store.claim(&task.task_ref, exec_ref).unwrap());
        store
            .finish(
                &task.task_ref,
                exec_ref,
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("空列表终态完成".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();

        // Sentinel must be recorded even when exposed/expanded memory and skills are all empty.
        let settled_payload = store
            .latest_event_payload(&task.task_ref, "memory.settled")
            .unwrap()
            .expect("memory.settled sentinel must exist for empty memory/skill settlement");
        assert_eq!(settled_payload["execution_ref"], exec_ref);
        assert_eq!(settled_payload["expanded_memory_count"], 0);
        assert_eq!(settled_payload["skill_count"], 0);

        // Repeat settlement must not append a duplicate CapsuleLedger artifact or second sentinel.
        store.settle_memory_and_capsule_ledger(
            &task.task_ref,
            exec_ref,
            model::TASK_COMPLETED,
            Some("空列表重复结算"),
        );

        let settled_count: i64 = {
            let conn = store.lock().unwrap();
            conn.query_row(
                "SELECT COUNT(*) FROM events WHERE task_ref = ?1 AND execution_ref = ?2 \
                 AND kind = 'memory.settled'",
                params![task.task_ref, exec_ref],
                |r| r.get(0),
            )
            .unwrap()
        };
        assert_eq!(settled_count, 1);

        let ledger = crate::engine::capsules::load_capsule_ledger(&cap_root, "empty-ledger-cap")
            .unwrap()
            .expect("capsule ledger created on first finish");
        assert_eq!(ledger.verified_artifacts.len(), 1);
        assert_eq!(ledger.verified_artifacts[0], "空列表终态完成");
    }
}
