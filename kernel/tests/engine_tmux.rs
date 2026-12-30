//! tmux native-execution qualification.
//!
//! Every test drives a fake tmux executable backed by a state directory; no
//! real session is created and the production `claude` binary is never run.

use loop_decision_kernel::engine::{
    EngineConfig, Store, mcp_surface::Surface, model, runner, store::SubmitRequest, tmux,
};
use serde_json::json;
use std::{
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    sync::Arc,
    time::{Duration, Instant},
};

const TOKEN: &str = "abcdefghijklmnopqrstuvwxyz012345";

const FAKE_TMUX: &str = r#"#!/bin/sh
set -u
STATE="__STATE__"
TROOT="__TROOT__"
FIXTURE="__FIXTURE__"
MODE="__MODE__"
mkdir -p "$STATE/sessions" "$STATE/buffers" "$TROOT/proj" 2>/dev/null
printf '%s\n' "$*" >> "$STATE/tmux.log"
cmd="${1:-}"
if [ $# -gt 0 ]; then shift; fi

target_name() {
  t=""
  prev=""
  for a in "$@"; do
    if [ "$prev" = "-t" ]; then t="$a"; fi
    prev="$a"
  done
  t="${t#=}"
  t="${t%:}"
  printf '%s' "$t"
}
opt() { grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2-; }

case "$cmd" in
  -V) echo "tmux 3.4"; exit 0;;
  has-session)
    name=$(target_name "$@")
    [ -d "$STATE/sessions/$name" ] && exit 0 || exit 1;;
  new-session)
    name=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "-s" ]; then name="$a"; fi
      prev="$a"
    done
    mkdir -p "$STATE/sessions/$name"
    printf 'pid=%s\ndead=0\nstatus=\nsignal=\ncommand=zsh\nattached=0\n' "$$" > "$STATE/sessions/$name/pane"
    : > "$STATE/sessions/$name/meta"
    exit 0;;
  set-option)
    name=$(target_name "$@")
    key=""
    val=""
    skip=""
    for a in "$@"; do
      if [ -n "$skip" ]; then skip=""; continue; fi
      case "$a" in
        -t) skip=1;;
        -p) ;;
        *) if [ -z "$key" ]; then key="$a"; elif [ -z "$val" ]; then val="$a"; fi;;
      esac
    done
    if [ -z "$key" ]; then key="remain-on-exit"; val="on"; fi
    printf '%s=%s\n' "$key" "$val" >> "$STATE/sessions/$name/meta"
    exit 0;;
  show-options)
    name=$(target_name "$@")
    key=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "-v" ]; then key="$a"; fi
      prev="$a"
    done
    opt "$STATE/sessions/$name/meta" "$key"
    exit 0;;
  respawn-pane)
    name=$(target_name "$@")
    dir="$STATE/sessions/$name"
    mkdir -p "$dir"
    printf 'pid=4242\ndead=0\nstatus=\nsignal=\ncommand=claude\nattached=0\n' > "$dir/pane"
    rm -f "$dir/saw_down" "$dir/trust_pending"
    found=0
    uuid=""
    hook=""
    ws=""
    prev=""
    for a in "$@"; do
      if [ "$found" = 1 ] && [ "$prev" = "--session-id" ]; then uuid="$a"; fi
      case "$a" in
        LOOP_HOOK_SINK=*) hook="${a#LOOP_HOOK_SINK=}";;
      esac
      if [ "$a" = "--" ]; then found=1; fi
      if [ "$prev" = "-c" ]; then ws="$a"; fi
      prev="$a"
    done
    case "$MODE" in
      agy|agy-nohook|agy-cancel|agy-screen|agy-submit-retry|agy-retry-once)
        respawn_cnt=$(( $(cat "$dir/respawn_count" 2>/dev/null || echo 0) + 1 ))
        printf '%s' "$respawn_cnt" > "$dir/respawn_count"
        rm -f "$dir/enter_count" "$dir/agy_pending_stop"
        printf 'pid=4242\ndead=0\nstatus=\nsignal=\ncommand=agy.real\nattached=0\n' > "$dir/pane"
        cat > "$dir/screen" <<'AGYREADY'
> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)
? for shortcuts
CTX: 1%
AGYREADY
        if [ "$MODE" = "agy-screen" ]; then printf 'AGY_SCREEN_RESULT\n' >> "$dir/screen"; fi
        if [ "$MODE" = "agy-nohook" ]; then printf 'AGY_NO_HOOK_TAIL\n' >> "$dir/screen"; fi
        tr="$dir/agy-transcript.jsonl"
        printf '%s\n' '{"type":"USER_INPUT","content":"do the thing"}' > "$tr"
        printf '%s\n' '{"type":"PLANNER_RESPONSE","content":"AGY_HOOK_OK"}' >> "$tr"
        printf '%s\n%s\n%s\n' "$hook" "$ws" "$tr" > "$dir/hook_meta"
        emit_now=1
        if [ "$MODE" = "agy-nohook" ] || [ "$MODE" = "agy-submit-retry" ]; then emit_now=0; fi
        if [ "$MODE" = "agy-retry-once" ] && [ "$respawn_cnt" -lt 2 ]; then emit_now=0; fi
        if [ -n "$hook" ] && [ "$emit_now" = 1 ]; then
          printf '%s\n' "{\"hookEventName\":\"SessionStart\",\"conversationId\":\"conv-fixture\",\"cwd\":\"$ws\",\"workspacePaths\":[\"$ws\"],\"transcriptPath\":\"$tr\",\"modelName\":\"fixture\"}" >> "$hook"
          if [ "$MODE" = "agy" ] || [ "$MODE" = "agy-screen" ] || [ "$MODE" = "agy-retry-once" ]; then
            stop_transcript="$tr"
            [ "$MODE" = "agy-screen" ] && stop_transcript="$dir/missing-transcript.jsonl"
            printf '%s\n' "{\"hookEventName\":\"Stop\",\"conversationId\":\"conv-fixture\",\"cwd\":\"$ws\",\"workspacePaths\":[\"$ws\"],\"transcriptPath\":\"$stop_transcript\",\"terminationReason\":\"NO_TOOL_CALL\",\"fullyIdle\":true,\"error\":\"\"}" > "$dir/agy_pending_stop"
          fi
        fi
        ;;
      dead)
        printf 'pid=4242\ndead=1\nstatus=3\nsignal=\ncommand=claude\nattached=0\n' > "$dir/pane"
        printf 'fixture-fatal: workspace not trusted (exit 1)\n' > "$dir/screen"
        ;;
      trust|trust-drop-first)
        touch "$dir/trust_pending"
        if [ "$MODE" = "trust-drop-first" ]; then touch "$dir/drop_first_down"; fi
        cat > "$dir/screen" <<'TRUST'
 Accessing workspace:
 /tmp/workspace

 Quick safety check: Is this a project you created or one you trust?

 ❯ No, exit
   Yes, I trust this folder

 Enter to confirm · Esc to cancel
TRUST
        ;;
      *)
        cat > "$dir/screen" <<'READY'
╭──────────────────────────────────────────────╮
│ >                                            │
╰──────────────────────────────────────────────╯
  ? for shortcuts                     bypass permissions on (shift+tab to cycle)
READY
        ;;
    esac
    if [ -n "$hook" ]; then printf '%s' "$hook" > "$dir/hook"; fi
    if [ -n "$uuid" ] && [ -f "$FIXTURE" ]; then
      printf '%s' "$uuid" > "$dir/uuid"
      printf '%s' "$TROOT/proj/$uuid.jsonl" > "$dir/transcript"
      sed "s/__SESSION_ID__/$uuid/g" "$FIXTURE" > "$TROOT/proj/$uuid.jsonl"
    elif [ -n "$uuid" ]; then
      printf '%s' "$uuid" > "$dir/uuid"
    fi
    if [ -n "${tr:-}" ]; then
      printf '%s' "$tr" > "$dir/agytranscript"
      printf '%s' "conv-fixture" > "$dir/conversation"
    fi
    exit 0;;
  list-panes)
    name=$(target_name "$@")
    f="$STATE/sessions/$name/pane"
    printf '%%0\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$(opt "$f" pid)" "$(opt "$f" dead)" "$(opt "$f" status)" \
      "$(opt "$f" signal)" "$(opt "$f" command)" "$(opt "$f" attached)"
    exit 0;;
  list-sessions)
    for d in "$STATE"/sessions/*; do
      [ -d "$d" ] || continue
      name=$(basename "$d")
      m="$d/meta"
      printf '%s\t%s\t%s\t%s\t%s\n' "$name" \
        "$(opt "$m" @loop_task_ref)" "$(opt "$m" @loop_owner)" \
        "$(opt "$m" @loop_created_at)" "$(opt "$m" @loop_keep)"
    done
    exit 0;;
  capture-pane)
    name=$(target_name "$@")
    dir="$STATE/sessions/$name"
    if [ -f "$dir/screen" ]; then
      cat "$dir/screen"
    else
      echo "Claude Code starting"
    fi
    exit 0;;
  load-buffer)
    buf=""
    prev=""
    file=""
    for a in "$@"; do
      if [ "$prev" = "-b" ]; then buf="$a"; fi
      file="$a"
      prev="$a"
    done
    cp "$file" "$STATE/buffers/$buf"
    exit 0;;
  paste-buffer)
    name=$(target_name "$@")
    dir="$STATE/sessions/$name"
    buf=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "-b" ]; then buf="$a"; fi
      prev="$a"
    done
    cat "$STATE/buffers/$buf" >> "$dir/injected"
    if [ -f "$dir/agy_pending_stop" ] && [ -f "$dir/hook" ]; then
      cat "$dir/agy_pending_stop" >> "$(cat "$dir/hook")"
      rm -f "$dir/agy_pending_stop"
    fi
    # A follow-up fast path has no respawn; the fake provider answers the new
    # injected turn by appending evidence the runner can tail from its offset.
    if [ -f "$dir/followup" ]; then
      if [ -f "$dir/transcript" ] && [ -f "$dir/uuid" ]; then
        printf '%s\n' "{\"type\":\"assistant\",\"sessionId\":\"$(cat "$dir/uuid")\",\"message\":{\"model\":\"fixture\",\"content\":[{\"type\":\"text\",\"text\":\"FOLLOWUP_OK\"}],\"stop_reason\":\"end_turn\"}}" >> "$(cat "$dir/transcript")"
      fi
      if [ -f "$dir/hook" ] && [ -f "$dir/agytranscript" ]; then
        printf '%s\n' "{\"hookEventName\":\"Stop\",\"conversationId\":\"$(cat "$dir/conversation")\",\"transcriptPath\":\"$(cat "$dir/agytranscript")\",\"terminationReason\":\"NO_TOOL_CALL\",\"fullyIdle\":true,\"error\":\"\"}" >> "$(cat "$dir/hook")"
      fi
    fi
    exit 0;;
  send-keys)
    name=$(target_name "$@")
    dir="$STATE/sessions/$name"
    key=""
    for a in "$@"; do key="$a"; done
    printf '%s\n' "$key" >> "$dir/keys"
    if [ "$MODE" = "agy-submit-retry" ] && [ "$key" = "Enter" ] && [ -f "$dir/hook_meta" ]; then
      ec=$(( $(cat "$dir/enter_count" 2>/dev/null || echo 0) + 1 ))
      printf '%s' "$ec" > "$dir/enter_count"
      # First Enter comes from inject_prompt (simulated as swallowed by Ink);
      # second Enter comes from prompt_submit_retry and starts the turn.
      if [ "$ec" -eq 2 ]; then
        hook=$(sed -n '1p' "$dir/hook_meta")
        ws=$(sed -n '2p' "$dir/hook_meta")
        tr=$(sed -n '3p' "$dir/hook_meta")
        printf 'Working on prompt...\n' > "$dir/screen"
        printf '%s\n' "{\"hookEventName\":\"SessionStart\",\"conversationId\":\"conv-retry-submit\",\"cwd\":\"$ws\",\"workspacePaths\":[\"$ws\"],\"transcriptPath\":\"$tr\",\"modelName\":\"fixture\"}" >> "$hook"
        ( sleep 1; printf '%s\n' "{\"hookEventName\":\"Stop\",\"conversationId\":\"conv-retry-submit\",\"cwd\":\"$ws\",\"workspacePaths\":[\"$ws\"],\"transcriptPath\":\"$tr\",\"terminationReason\":\"NO_TOOL_CALL\",\"fullyIdle\":true,\"error\":\"\"}" >> "$hook" ) >/dev/null 2>&1 </dev/null &
      fi
    fi
    if [ -f "$dir/trust_pending" ]; then
      case "$key" in
        Down)
          # `trust-drop-first` models startup keystrokes Ink silently drops
          # before its raw-mode stdin listener attaches.
          if [ -f "$dir/drop_first_down" ]; then
            rm -f "$dir/drop_first_down"
          else
            touch "$dir/saw_down"
            # Claude Code 2.1.333 repaints the selection when the cursor moves.
            cat > "$dir/screen" <<'TRUSTYES'
 Accessing workspace:
 /tmp/workspace

 Quick safety check: Is this a project you created or one you trust?

   No, exit
 ❯ Yes, I trust this folder

 Enter to confirm · Esc to cancel
TRUSTYES
          fi
          ;;
        Enter)
          if [ -f "$dir/saw_down" ]; then
            rm -f "$dir/trust_pending"
            cat > "$dir/screen" <<'READY'
╭──────────────────────────────────────────────╮
│ >                                            │
╰──────────────────────────────────────────────╯
  ? for shortcuts                     bypass permissions on (shift+tab to cycle)
READY
          else
            rm -f "$dir/trust_pending"
            printf "Claude Code didn't start because this folder isn't trusted.\n" > "$dir/screen"
            printf 'pid=4242\ndead=1\nstatus=1\nsignal=\ncommand=claude\nattached=0\n' > "$dir/pane"
          fi
          ;;
      esac
    fi
    exit 0;;
  kill-pane)
    name=$(target_name "$@")
    printf 'pid=4242\ndead=1\nstatus=143\nsignal=TERM\ncommand=claude\nattached=0\n' \
      > "$STATE/sessions/$name/pane"
    exit 0;;
  kill-session)
    name=$(target_name "$@")
    printf '%s\n' "$name" >> "$STATE/killed.log"
    rm -rf "$STATE/sessions/$name"
    exit 0;;
  *)
    exit 0;;
esac
"#;

struct Fixture {
    dir: tempfile::TempDir,
    store: Arc<Store>,
    config: EngineConfig,
    state: PathBuf,
}

impl Fixture {
    fn new(mode: &str, fixture: Option<&str>, idle_s: u64, grace_s: u64) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let state = dir.path().join("tmux-state");
        let transcript_root = dir.path().join("projects");
        let fixture_path = dir.path().join("fixture.jsonl");
        if let Some(content) = fixture {
            std::fs::write(&fixture_path, content).unwrap();
        }
        let script = FAKE_TMUX
            .replace("__STATE__", &state.to_string_lossy())
            .replace("__TROOT__", &transcript_root.to_string_lossy())
            .replace("__FIXTURE__", &fixture_path.to_string_lossy())
            .replace("__MODE__", mode);
        let tmux_bin = dir.path().join("fake-tmux");
        std::fs::write(&tmux_bin, script).unwrap();
        std::fs::set_permissions(&tmux_bin, std::fs::Permissions::from_mode(0o755)).unwrap();
        let claude = dir.path().join("claude-go");
        std::fs::write(&claude, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&claude, std::fs::Permissions::from_mode(0o755)).unwrap();
        let agy = dir.path().join("fake-agy");
        std::fs::write(
            &agy,
            "#!/bin/sh\nif [ \"${1:-}\" = \"--help\" ]; then echo \"Usage of agy:\" >&2; echo \"  --conversation  Resume a previous conversation by ID\" >&2; fi\nexit 0\n",
        )
        .unwrap();
        std::fs::set_permissions(&agy, std::fs::Permissions::from_mode(0o755)).unwrap();
        let db = dir.path().join("engine.sqlite3");
        let store = Arc::new(Store::open(&db).unwrap());
        let config = EngineConfig::for_tests(
            db,
            TOKEN,
            claude.to_string_lossy().into_owned(),
            agy.to_string_lossy().into_owned(),
        )
        .with_tmux(tmux_bin.to_string_lossy().into_owned())
        .with_transcript_root(&transcript_root)
        .with_prompt_dir(dir.path().join("prompts"))
        .with_agy_hook_root(dir.path().join("runs"))
        .with_tmux_timing(idle_s, grace_s);
        Self {
            dir,
            store,
            config,
            state,
        }
    }

    fn workspace(&self) -> PathBuf {
        let path = self.dir.path().join("workspace");
        std::fs::create_dir_all(&path).unwrap();
        path
    }

    fn submit(&self, provider: &str, mode: Option<&str>, tag: Option<&str>) -> model::TaskRow {
        self.store
            .submit(SubmitRequest {
                provider: provider.into(),
                workspace: self.workspace().to_string_lossy().into_owned(),
                prompt: "do the thing".into(),
                title: None,
                project: None,
                model: None,
                parent_task_id: None,
                execution_mode: mode.map(str::to_owned),
                tmux_tag: tag.map(str::to_owned),
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap()
    }

    fn submit_continue(&self, provider: &str, tag: Option<&str>, parent: &str) -> model::TaskRow {
        self.store
            .submit(SubmitRequest {
                provider: provider.into(),
                workspace: self.workspace().to_string_lossy().into_owned(),
                prompt: "follow up please".into(),
                title: None,
                project: None,
                model: None,
                parent_task_id: Some(parent.into()),
                execution_mode: None,
                tmux_tag: tag.map(str::to_owned),
                continue_session: true,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap()
    }

    fn mark_followup(&self, session: &str) {
        std::fs::write(self.session_dir(session).join("followup"), b"1").unwrap();
    }

    fn use_agy_without_resume(&mut self) {
        let path = self.dir.path().join("fake-agy-plain");
        std::fs::write(
            &path,
            "#!/bin/sh\nif [ \"${1:-}\" = \"--help\" ]; then echo \"Usage of agy:\"; echo \"  --print  Run one prompt\"; fi\nexit 0\n",
        )
        .unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        self.config.agy_bin = path.to_string_lossy().into_owned();
    }

    fn log(&self, name: &str) -> String {
        std::fs::read_to_string(self.state.join(name)).unwrap_or_default()
    }

    fn session_file(&self, session: &str, name: &str) -> String {
        std::fs::read_to_string(self.state.join("sessions").join(session).join(name))
            .unwrap_or_default()
    }

    fn session_dir(&self, session: &str) -> PathBuf {
        self.state.join("sessions").join(session)
    }
}

fn end_turn_fixture(session: &str) -> String {
    let record = json!({
        "type": "assistant",
        "sessionId": session,
        "message": {
            "model": "fixture",
            "content": [{"type": "text", "text": "TRANSCRIPT_OK"}],
            "stop_reason": "end_turn"
        }
    });
    format!("{record}\n")
}

fn stall_fixture(session: &str) -> String {
    let record = json!({
        "type": "user",
        "sessionId": session,
        "message": {"content": "still working"}
    });
    format!("{record}\n")
}

fn wait_until<F: FnMut() -> bool>(mut predicate: F, timeout: Duration, label: &str) {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if predicate() {
            return;
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    panic!("timeout waiting for {label}");
}

#[test]
fn session_names_use_exact_targets_and_validate_tags() {
    let task_ref = "tsk_0123456789abcdef01234567";
    assert_eq!(
        tmux::session_name(task_ref, None).unwrap(),
        "loop-0123456789ab"
    );
    assert_eq!(
        tmux::session_name(task_ref, Some("demo-1")).unwrap(),
        "loop-demo-1"
    );
    assert_eq!(tmux::target("loop-demo-1"), "=loop-demo-1:");
    for tag in [
        "default", "1abc", "UPPER", "a", "a_b", "a.b", "a/b", "a b@", "-x",
    ] {
        assert_eq!(
            tmux::session_name(task_ref, Some(tag)).unwrap_err(),
            "TMUX_TAG_INVALID",
            "{tag}"
        );
    }
}

#[test]
fn placeholder_creation_is_idempotent_and_detects_conflicts() {
    let fixture = Fixture::new("normal", None, 0, 0);
    let bin = &fixture.config.tmux_bin;
    let env = fixture.config.tmux_env();
    assert_eq!(
        tmux::ensure_placeholder(bin, "loop-idem", "tsk_a", &env).unwrap(),
        tmux::Placeholder::Created
    );
    assert_eq!(
        tmux::ensure_placeholder(bin, "loop-idem", "tsk_a", &env).unwrap(),
        tmux::Placeholder::Existing
    );
    assert_eq!(
        tmux::ensure_placeholder(bin, "loop-idem", "tsk_b", &env).unwrap_err(),
        "TMUX_SESSION_CONFLICT"
    );
    let meta = fixture.session_file("loop-idem", "meta");
    assert!(meta.contains("@loop_task_ref=tsk_a"));
    assert!(meta.contains("@loop_owner=loop-engine"));
    assert!(meta.contains("@loop_keep=0"));
    assert!(meta.contains("remain-on-exit=on"));
    assert!(meta.contains("mouse=on"), "{meta}");
}

#[test]
fn execution_mode_defaults_route_both_providers_to_tmux() {
    let fixture = Fixture::new("normal", None, 0, 0);
    let claude = fixture.submit("claude", None, None);
    assert_eq!(claude.execution_mode, "tmux");
    assert_eq!(
        claude.tmux_session.as_deref(),
        Some(tmux::session_name(&claude.task_ref, None).unwrap().as_str())
    );
    let agy = fixture.submit("agy", None, None);
    assert_eq!(agy.execution_mode, "tmux");
    assert_eq!(
        agy.tmux_session.as_deref(),
        Some(tmux::session_name(&agy.task_ref, None).unwrap().as_str())
    );

    let agy_tmux = fixture.submit("agy", Some("tmux"), Some("agy-explicit"));
    assert_eq!(agy_tmux.execution_mode, "tmux");
    assert_eq!(agy_tmux.tmux_session.as_deref(), Some("loop-agy-explicit"));

    let invalid = fixture
        .store
        .submit(SubmitRequest {
            provider: "agy".into(),
            workspace: fixture.workspace().to_string_lossy().into_owned(),
            prompt: "x".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("batch".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: None,
            callback_chat: None,
        })
        .unwrap_err();
    assert_eq!(invalid, "EXECUTION_MODE_INVALID");

    let stdio = fixture.submit("agy", Some("stdio"), None);
    assert_eq!(stdio.execution_mode, "stdio");
    assert!(stdio.tmux_session.is_none());

    let tagged = fixture.submit("claude", Some("tmux"), Some("demo-1"));
    assert_eq!(tagged.tmux_session.as_deref(), Some("loop-demo-1"));

    let duplicate = fixture
        .store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: fixture.workspace().to_string_lossy().into_owned(),
            prompt: "x".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("tmux".into()),
            tmux_tag: Some("demo-1".into()),
            continue_session: false,
            capsule_id: None,
            callback_chat: None,
        })
        .unwrap_err();
    assert_eq!(duplicate, "TMUX_SESSION_CONFLICT");
}

#[test]
fn migration_upgrades_engine_1_in_place() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("legacy.sqlite3");
    let connection = rusqlite::Connection::open(&path).unwrap();
    connection
        .execute_batch(
            r#"
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT;
CREATE TABLE tasks (
  task_ref TEXT PRIMARY KEY, workspace TEXT NOT NULL, project TEXT NOT NULL,
  title TEXT NOT NULL, host TEXT NOT NULL DEFAULT 'p620',
  provider TEXT NOT NULL, model TEXT, prompt TEXT NOT NULL,
  effective_prompt TEXT NOT NULL, state TEXT NOT NULL, stage TEXT NOT NULL,
  queue_reason TEXT, priority INTEGER NOT NULL DEFAULT 0,
  retry_required INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL, started_at TEXT, last_progress_at TEXT,
  completed_at TEXT, cancel_requested_at TEXT, error_code TEXT,
  error_message TEXT, result_status TEXT, result_text TEXT, parent_task_id TEXT
) STRICT;
CREATE TABLE executions (
  execution_ref TEXT PRIMARY KEY, task_ref TEXT NOT NULL, attempt INTEGER NOT NULL,
  provider TEXT NOT NULL, provider_handle TEXT,
  connection_generation INTEGER NOT NULL DEFAULT 1, state TEXT NOT NULL,
  pid INTEGER, started_at TEXT, completed_at TEXT, exit_code INTEGER,
  cancel_requested INTEGER NOT NULL DEFAULT 0, error_code TEXT,
  UNIQUE (task_ref, attempt)
) STRICT;
CREATE TABLE events (
  seq INTEGER PRIMARY KEY AUTOINCREMENT, task_ref TEXT NOT NULL, execution_ref TEXT,
  kind TEXT NOT NULL, correlation TEXT NOT NULL DEFAULT 'unknown',
  occurred_at TEXT, recorded_at TEXT NOT NULL, payload TEXT NOT NULL,
  payload_bytes INTEGER NOT NULL
) STRICT;
INSERT INTO meta (key, value) VALUES ('schema_version', 'engine-1');
INSERT INTO tasks (task_ref, workspace, project, title, provider, prompt, effective_prompt,
  state, stage, created_at, updated_at)
VALUES ('tsk_legacy', '/tmp', 'tmp', 'legacy', 'claude', 'p', 'p', 'QUEUED', 'SUBMITTED',
  '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z');
"#,
        )
        .unwrap();
    drop(connection);

    let store = Store::open(&path).unwrap();
    assert_eq!(store.schema_version().unwrap(), "engine-2");
    let task = store.get_task("tsk_legacy").unwrap().unwrap();
    assert_eq!(task.execution_mode, "stdio");
    assert!(task.tmux_session.is_none());
    assert!(task.tmux_tag.is_none());
    drop(store);

    let connection = rusqlite::Connection::open(&path).unwrap();
    let columns = |table: &str| {
        connection
            .prepare(&format!("PRAGMA table_info({table})"))
            .unwrap()
            .query_map([], |row| row.get::<_, String>(1))
            .unwrap()
            .collect::<rusqlite::Result<Vec<_>>>()
            .unwrap()
    };
    for column in ["tmux_session", "tmux_tag", "execution_mode"] {
        assert!(columns("tasks").contains(&column.to_owned()), "{column}");
    }
    for column in ["execution_mode", "tmux_session", "tmux_pane"] {
        assert!(
            columns("executions").contains(&column.to_owned()),
            "{column}"
        );
    }
    let index: i64 = connection
        .query_row(
            "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='tasks_tmux_session'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(index, 1);
    let index_sql: String = connection
        .query_row(
            "SELECT sql FROM sqlite_master WHERE type='index' AND name='tasks_tmux_session'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert!(index_sql.contains("state NOT IN"), "{index_sql}");
    assert!(index_sql.contains("COMPLETED"), "{index_sql}");
}

#[test]
fn tasks_tmux_session_index_allows_terminal_reuse_only() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("engine.sqlite3");
    {
        let _ = Store::open(&path).unwrap();
    }
    let connection = rusqlite::Connection::open(&path).unwrap();
    let insert = |task_ref: &str, state: &str, session: &str| {
        connection.execute(
            "INSERT INTO tasks (task_ref, workspace, project, title, provider, prompt, \
             effective_prompt, state, stage, created_at, updated_at, tmux_session) \
             VALUES (?1, '/tmp', 'tmp', 't', 'claude', 'p', 'p', ?2, ?2, \
             '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', ?3)",
            rusqlite::params![task_ref, state, session],
        )
    };
    insert("tsk_parent", "COMPLETED", "loop-shared").unwrap();
    insert("tsk_child1", "COMPLETED", "loop-shared").unwrap();
    insert("tsk_child2", "FAILED", "loop-shared").unwrap();
    insert("tsk_live", "QUEUED", "loop-live").unwrap();
    let duplicate = insert("tsk_live2", "RUNNING", "loop-live").unwrap_err();
    assert!(format!("{duplicate}").contains("UNIQUE"), "{duplicate}");
}

#[test]
fn tmux_runner_completes_on_end_turn_and_injects_prompt() {
    let fixture = Fixture::new("normal", Some(&end_turn_fixture("__SESSION_ID__")), 30, 10);
    let task = fixture.submit("claude", None, Some("normal"));
    let session = task.tmux_session.clone().unwrap();
    let mut snapshot = task.clone();
    let claimed = fixture.store.claim(&task.task_ref, "exe_normal").unwrap();
    assert!(claimed);
    snapshot.state = "RUNNING".into();
    runner::run(&fixture.store, &fixture.config, &snapshot, "exe_normal").unwrap();

    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_COMPLETED);
    assert_eq!(finished.result_status.as_deref(), Some("PASS"));
    assert_eq!(finished.result_text.as_deref(), Some("TRANSCRIPT_OK"));

    let injected = fixture.session_file(&session, "injected");
    assert!(injected.contains("do the thing"), "{injected}");
    let prompt_path = fixture
        .config
        .prompt_dir
        .join(format!("{}.prompt", task.task_ref));
    let mode = std::fs::metadata(&prompt_path)
        .unwrap()
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(mode, 0o600);

    let log = fixture.log("tmux.log");
    let respawn = log
        .lines()
        .find(|line| line.starts_with("respawn-pane"))
        .unwrap();
    assert!(respawn.contains("--session-id"), "{respawn}");
    assert!(!respawn.contains("--permission-mode"), "{respawn}");
    assert!(respawn.contains("LOOP_TASK_REF="), "{respawn}");

    let (events, _) = fixture.store.events_after(&task.task_ref, 0, 100).unwrap();
    let kinds = events
        .iter()
        .map(|event| event.kind.as_str())
        .collect::<Vec<_>>();
    assert!(
        kinds.contains(&"provider.tmux.prompt_injected"),
        "{kinds:?}"
    );
    assert!(kinds.contains(&"provider.result"), "{kinds:?}");
    let result = events
        .iter()
        .find(|event| event.kind == "provider.result")
        .unwrap();
    assert!(result.payload.contains("\"source\":\"transcript\""));
}

#[test]
fn tmux_runner_pretrusts_claude_workspace_before_launch() {
    let mut fixture = Fixture::new("normal", Some(&end_turn_fixture("__SESSION_ID__")), 30, 10);
    let claude_state = fixture.dir.path().join(".claude.json");
    fixture.config = fixture.config.clone().with_claude_state_path(&claude_state);
    let task = fixture.submit("claude", None, Some("pretrust"));
    fixture.store.claim(&task.task_ref, "exe_pretrust").unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(&fixture.store, &fixture.config, &snapshot, "exe_pretrust").unwrap();

    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_COMPLETED);

    let root: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&claude_state).unwrap()).unwrap();
    assert_eq!(
        root["projects"][&task.workspace]["hasTrustDialogAccepted"],
        json!(true)
    );

    let (events, _) = fixture.store.events_after(&task.task_ref, 0, 100).unwrap();
    let kinds = events
        .iter()
        .map(|event| event.kind.as_str())
        .collect::<Vec<_>>();
    assert!(
        kinds.contains(&"provider.tmux.workspace_pretrusted"),
        "{kinds:?}"
    );
    let pretrust_at = events
        .iter()
        .position(|event| event.kind == "provider.tmux.workspace_pretrusted")
        .unwrap();
    let launch_at = events
        .iter()
        .position(|event| event.kind == "provider.tmux.launch")
        .unwrap();
    assert!(pretrust_at < launch_at, "{kinds:?}");
}

#[test]
fn tmux_runner_fails_when_pane_exits_early() {
    let fixture = Fixture::new("dead", None, 30, 10);
    let task = fixture.submit("claude", None, Some("dead"));
    fixture.store.claim(&task.task_ref, "exe_dead").unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(&fixture.store, &fixture.config, &snapshot, "exe_dead").unwrap();

    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_FAILED);
    assert_eq!(
        finished.error_code.as_deref(),
        Some("PROVIDER_EXITED_EARLY")
    );
    let execution = fixture
        .store
        .latest_execution(&task.task_ref)
        .unwrap()
        .unwrap();
    assert_eq!(execution.exit_code, Some(3));
}

#[test]
fn tmux_runner_early_exit_surfaces_pane_tail_in_error_message() {
    let fixture = Fixture::new("dead", None, 30, 10);
    let task = fixture.submit("claude", None, Some("dead-tail"));
    fixture
        .store
        .claim(&task.task_ref, "exe_dead_tail")
        .unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(&fixture.store, &fixture.config, &snapshot, "exe_dead_tail").unwrap();

    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_FAILED);
    assert_eq!(
        finished.error_code.as_deref(),
        Some("PROVIDER_EXITED_EARLY")
    );
    let message = finished.error_message.as_deref().unwrap_or_default();
    assert!(
        message.contains("provider exited before end_turn"),
        "{message}"
    );
    assert!(
        message.contains("fixture-fatal: workspace not trusted"),
        "{message}"
    );

    let (events, _) = fixture.store.events_after(&task.task_ref, 0, 100).unwrap();
    let error = events
        .iter()
        .find(|event| event.kind == "provider.error")
        .unwrap();
    assert!(error.payload.contains("pane_tail"), "{}", error.payload);
    assert!(error.payload.contains("fixture-fatal"), "{}", error.payload);
}

#[test]
fn tmux_runner_accepts_workspace_trust_prompt_before_prompt_injection() {
    let fixture = Fixture::new("trust", Some(&end_turn_fixture("__SESSION_ID__")), 30, 10);
    let task = fixture.submit("claude", None, Some("trust"));
    let session = task.tmux_session.clone().unwrap();
    fixture.store.claim(&task.task_ref, "exe_trust").unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(&fixture.store, &fixture.config, &snapshot, "exe_trust").unwrap();

    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_COMPLETED);
    assert_eq!(finished.result_text.as_deref(), Some("TRANSCRIPT_OK"));

    // The trust dialog defaults to "No, exit": Down must precede the first
    // Enter, and the prompt Enter only comes after the dialog is gone.
    let keys = fixture
        .session_file(&session, "keys")
        .lines()
        .map(str::to_owned)
        .collect::<Vec<_>>();
    assert_eq!(keys.first().map(String::as_str), Some("Down"), "{keys:?}");
    assert_eq!(keys.get(1).map(String::as_str), Some("Enter"), "{keys:?}");
    assert!(
        keys.iter().filter(|key| key.as_str() == "Enter").count() >= 2,
        "{keys:?}"
    );

    assert!(
        fixture
            .session_file(&session, "injected")
            .contains("do the thing")
    );
    let screen = fixture.session_file(&session, "screen");
    assert!(!screen.contains("Quick safety check"), "{screen}");
    assert!(screen.contains("? for shortcuts"), "{screen}");

    let (events, _) = fixture.store.events_after(&task.task_ref, 0, 100).unwrap();
    let kinds = events
        .iter()
        .map(|event| event.kind.as_str())
        .collect::<Vec<_>>();
    assert!(kinds.contains(&"provider.tmux.trust_accepted"), "{kinds:?}");
    assert!(
        kinds.contains(&"provider.tmux.prompt_injected"),
        "{kinds:?}"
    );
    let trust_at = events
        .iter()
        .position(|event| event.kind == "provider.tmux.trust_accepted")
        .unwrap();
    let injected_at = events
        .iter()
        .position(|event| event.kind == "provider.tmux.prompt_injected")
        .unwrap();
    assert!(trust_at < injected_at, "{kinds:?}");
}

#[test]
fn tmux_runner_retries_trust_dialog_when_initial_keystroke_is_ignored() {
    // Claude Code 2.1.x drops the first Down sent before Ink attaches its
    // raw-mode stdin listener. The runner must retry instead of timing out.
    let fixture = Fixture::new(
        "trust-drop-first",
        Some(&end_turn_fixture("__SESSION_ID__")),
        30,
        10,
    );
    let task = fixture.submit("claude", None, Some("trust-drop-first"));
    let session = task.tmux_session.clone().unwrap();
    fixture
        .store
        .claim(&task.task_ref, "exe_trust_drop")
        .unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(&fixture.store, &fixture.config, &snapshot, "exe_trust_drop").unwrap();

    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_COMPLETED);
    assert_eq!(finished.result_text.as_deref(), Some("TRANSCRIPT_OK"));

    let keys = fixture
        .session_file(&session, "keys")
        .lines()
        .map(str::to_owned)
        .collect::<Vec<_>>();
    assert_eq!(keys.first().map(String::as_str), Some("Down"), "{keys:?}");
    assert_eq!(keys.get(1).map(String::as_str), Some("Down"), "{keys:?}");
    assert_eq!(keys.get(2).map(String::as_str), Some("Enter"), "{keys:?}");
    assert!(
        fixture
            .session_file(&session, "injected")
            .contains("do the thing")
    );

    let (events, _) = fixture.store.events_after(&task.task_ref, 0, 100).unwrap();
    let trust = events
        .iter()
        .filter(|event| event.kind == "provider.tmux.trust_accepted")
        .collect::<Vec<_>>();
    assert_eq!(trust.len(), 1, "{trust:?}");
    assert!(
        trust[0].payload.contains("\"action\":\"down+enter\""),
        "{}",
        trust[0].payload
    );
}

#[test]
fn tmux_runner_watchdog_marks_stalled() {
    let fixture = Fixture::new("normal", Some(&stall_fixture("__SESSION_ID__")), 1, 10);
    let task = fixture.submit("claude", None, Some("stall"));
    fixture.store.claim(&task.task_ref, "exe_stall").unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(&fixture.store, &fixture.config, &snapshot, "exe_stall").unwrap();
    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_FAILED);
    assert_eq!(finished.error_code.as_deref(), Some("PROVIDER_STALLED"));
}

#[test]
fn cancel_of_running_tmux_task_sends_escape_and_kills_pane() {
    let fixture = Fixture::new("normal", Some(&stall_fixture("__SESSION_ID__")), 60, 0);
    let task = fixture.submit("claude", None, Some("cancel"));
    let session = task.tmux_session.clone().unwrap();
    fixture.store.claim(&task.task_ref, "exe_cancel").unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    let store = fixture.store.clone();
    let config = fixture.config.clone();
    let reference = task.task_ref.clone();
    let handle = std::thread::spawn(move || {
        runner::run(&store, &config, &snapshot, "exe_cancel").unwrap();
    });
    wait_until(
        || {
            fixture
                .session_file(&session, "injected")
                .contains("do the thing")
        },
        Duration::from_secs(20),
        "prompt injection",
    );
    let outcome = fixture.store.request_cancel(&reference).unwrap();
    assert_eq!(
        outcome,
        loop_decision_kernel::engine::store::CancelOutcome::Requested
    );
    handle.join().unwrap();
    let finished = fixture.store.get_task(&reference).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_CANCELLED);
    assert!(fixture.session_file(&session, "keys").contains("Escape"));
}

#[test]
fn surface_projects_tmux_fields_and_cancels_queued_session() {
    let fixture = Fixture::new("normal", None, 0, 0);
    let runtime = tmux::Runtime::from_config(&fixture.config);
    let surface = Surface::with_tmux(fixture.store.clone(), runtime);
    let workspace = fixture.workspace().to_string_lossy().into_owned();
    let submitted = surface
        .invoke(
            "loop_submit_task",
            &json!({"provider": "claude", "workspace": workspace, "prompt": "hello", "tmux_tag": "surface"}),
        )
        .unwrap();
    assert_eq!(submitted["execution_mode"], "tmux");
    assert_eq!(submitted["tmux_session"], "loop-surface");
    assert_eq!(submitted["attach_command"], "tmux attach -t loop-surface");
    assert_eq!(submitted["attach_new_command"], "tmux new -As loop-surface");
    assert_eq!(submitted["attach_ready"], true);
    let task_ref = submitted["task_ref"].as_str().unwrap().to_owned();

    let detail = surface
        .invoke("loop_get_task", &json!({"task_ref": task_ref}))
        .unwrap();
    assert_eq!(detail["execution_mode"], "tmux");
    assert_eq!(detail["tmux_session"], "loop-surface");
    assert_eq!(detail["tmux"]["alive"], true);

    let listed = surface
        .invoke("loop_list_tasks", &json!({"state": "active"}))
        .unwrap();
    assert_eq!(listed["items"][0]["execution_mode"], "tmux");
    assert_eq!(listed["items"][0]["tmux_session"], "loop-surface");

    let cancelled = surface
        .invoke(
            "loop_cancel_task",
            &json!({"task_ref": task_ref, "approved": true}),
        )
        .unwrap();
    assert_eq!(cancelled["state"], "CANCELLED");
    assert_eq!(cancelled["tmux_session"], "loop-surface");
    assert!(fixture.log("killed.log").contains("loop-surface"));

    let agy = surface
        .invoke(
            "loop_submit_task",
            &json!({"provider": "agy", "workspace": fixture.workspace(), "prompt": "x", "tmux_tag": "agy-surface"}),
        )
        .unwrap();
    assert_eq!(agy["execution_mode"], "tmux");
    assert_eq!(agy["tmux_session"], "loop-agy-surface");
    assert_eq!(agy["attach_ready"], true);
}

#[test]
fn reaper_plan_never_touches_non_loop_and_honours_keep() {
    let tasks = vec![
        loop_decision_kernel::engine::store::TmuxTaskRow {
            task_ref: "tsk_done".into(),
            tmux_session: "loop-done".into(),
            state: model::TASK_COMPLETED.into(),
            created_at: "2000-01-01T00:00:00.000Z".into(),
            completed_at: Some("2000-01-01T00:00:00.000Z".into()),
        },
        loop_decision_kernel::engine::store::TmuxTaskRow {
            task_ref: "tsk_live".into(),
            tmux_session: "loop-live".into(),
            state: model::TASK_RUNNING.into(),
            created_at: "2000-01-01T00:00:00.000Z".into(),
            completed_at: None,
        },
    ];
    let sessions = vec![
        tmux::SessionInfo {
            name: "loop-done".into(),
            task_ref: Some("tsk_done".into()),
            owner: Some("loop-engine".into()),
            created_at: Some("2000-01-01T00:00:00.000Z".into()),
            keep: false,
        },
        tmux::SessionInfo {
            name: "loop-live".into(),
            task_ref: Some("tsk_live".into()),
            owner: Some("loop-engine".into()),
            created_at: Some("2000-01-01T00:00:00.000Z".into()),
            keep: false,
        },
        tmux::SessionInfo {
            name: "loop-keep".into(),
            task_ref: None,
            owner: Some("loop-engine".into()),
            created_at: Some("2000-01-01T00:00:00.000Z".into()),
            keep: true,
        },
        tmux::SessionInfo {
            name: "loop-orphan".into(),
            task_ref: None,
            owner: Some("loop-engine".into()),
            created_at: Some("2000-01-01T00:00:00.000Z".into()),
            keep: false,
        },
        tmux::SessionInfo {
            name: "someone-else".into(),
            task_ref: None,
            owner: None,
            created_at: Some("2000-01-01T00:00:00.000Z".into()),
            keep: false,
        },
    ];
    let kills = tmux::plan(&sessions, &tasks, model::unix_now(), 3_600, 3_600);
    assert_eq!(
        kills,
        vec!["loop-done".to_string(), "loop-orphan".to_string()]
    );
}

#[test]
fn reaper_kills_only_old_loop_sessions_on_disk() {
    let fixture = Fixture::new("normal", None, 0, 0);
    for (name, keep) in [
        ("loop-old", "0"),
        ("loop-keep", "1"),
        ("other-session", "0"),
    ] {
        let dir = fixture.session_dir(name);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("meta"),
            format!(
                "@loop_task_ref=\n@loop_owner=loop-engine\n@loop_created_at=2000-01-01T00:00:00.000Z\n@loop_keep={keep}\n"
            ),
        )
        .unwrap();
    }
    let killed = tmux::reap(&fixture.config.tmux_bin, &fixture.store, 3_600, 3_600).unwrap();
    assert_eq!(killed, vec!["loop-old".to_string()]);
    let log = fixture.log("killed.log");
    assert!(log.contains("loop-old"), "{log}");
    assert!(!log.contains("loop-keep"), "{log}");
    assert!(!log.contains("other-session"), "{log}");
}

#[test]
fn agy_native_tmux_completes_from_hooks_and_transcript() {
    let fixture = Fixture::new("agy", None, 30, 10);
    let task = fixture.submit("agy", None, Some("agy-ok"));
    let session = task.tmux_session.clone().unwrap();
    fixture.store.claim(&task.task_ref, "exe_agy_ok").unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(&fixture.store, &fixture.config, &snapshot, "exe_agy_ok").unwrap();

    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_COMPLETED);
    assert_eq!(finished.result_status.as_deref(), Some("PASS"));
    assert_eq!(finished.result_text.as_deref(), Some("AGY_HOOK_OK"));

    let execution = fixture
        .store
        .latest_execution(&task.task_ref)
        .unwrap()
        .unwrap();
    assert_eq!(execution.provider_handle.as_deref(), Some("conv-fixture"));
    assert_eq!(execution.tmux_session.as_deref(), Some(session.as_str()));

    let injected = fixture.session_file(&session, "injected");
    assert!(injected.contains("do the thing"), "{injected}");

    let log = fixture.log("tmux.log");
    let respawn = log
        .lines()
        .find(|line| line.starts_with("respawn-pane"))
        .unwrap();
    assert!(respawn.contains("--settings"), "{respawn}");
    assert!(respawn.contains("trustedWorkspaces"), "{respawn}");
    assert!(
        respawn.contains("--dangerously-skip-permissions"),
        "{respawn}"
    );
    assert!(respawn.contains("LOOP_HOOK_SINK="), "{respawn}");

    let meta = fixture.session_file(&session, "meta");
    assert!(meta.contains("mouse=on"), "{meta}");

    let (events, _) = fixture.store.events_after(&task.task_ref, 0, 100).unwrap();
    let kinds = events
        .iter()
        .map(|event| event.kind.as_str())
        .collect::<Vec<_>>();
    assert!(kinds.contains(&"provider.hook.session_start"), "{kinds:?}");
    assert!(kinds.contains(&"provider.hook.stop"), "{kinds:?}");
    assert!(
        kinds.contains(&"provider.tmux.prompt_injected"),
        "{kinds:?}"
    );
    assert!(kinds.contains(&"provider.result"), "{kinds:?}");
    let result = events
        .iter()
        .find(|event| event.kind == "provider.result")
        .unwrap();
    assert!(
        result.payload.contains("\"source\":\"hook\""),
        "{}",
        result.payload
    );
}

#[test]
fn agy_missing_session_start_fails_closed() {
    let mut fixture = Fixture::new("agy-nohook", None, 30, 10);
    fixture.config = fixture
        .config
        .with_agy_hook_grace(1)
        .with_agy_ready_stable_ms(100)
        .with_agy_submit_retry_delays_ms([250, 600]);
    let task = fixture.submit("agy", None, Some("agy-nohook"));
    fixture
        .store
        .claim(&task.task_ref, "exe_agy_nohook")
        .unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(&fixture.store, &fixture.config, &snapshot, "exe_agy_nohook").unwrap();

    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_FAILED);
    assert_eq!(
        finished.error_code.as_deref(),
        Some("AGY_SESSION_START_TIMEOUT")
    );
    let message = finished.error_message.as_deref().unwrap_or_default();
    assert!(message.contains("AGY_NO_HOOK_TAIL"), "{message}");

    let execution = fixture
        .store
        .latest_execution(&task.task_ref)
        .unwrap()
        .unwrap();
    assert_eq!(execution.attempt, 2);

    let (events, _) = fixture.store.events_after(&task.task_ref, 0, 100).unwrap();
    let kinds = events
        .iter()
        .map(|event| event.kind.as_str())
        .collect::<Vec<_>>();
    assert!(kinds.contains(&"provider.tmux.start_retry"), "{kinds:?}");
    assert!(
        kinds.contains(&"provider.tmux.prompt_submit_retry"),
        "{kinds:?}"
    );
    let error = events
        .iter()
        .find(|event| event.kind == "provider.error")
        .unwrap();
    assert!(
        error.payload.contains("AGY_SESSION_START_TIMEOUT"),
        "{}",
        error.payload
    );
}

#[test]
fn agy_hooks_not_configured_fails_fast_without_launch() {
    let mut fixture = Fixture::new("agy", None, 30, 10);
    let missing_hooks = fixture.dir.path().join("missing-hooks.json");
    fixture.config = fixture.config.with_agy_hooks_config_path(&missing_hooks);
    let task = fixture.submit("agy", None, Some("agy-no-cfg"));
    fixture
        .store
        .claim(&task.task_ref, "exe_agy_no_cfg")
        .unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(&fixture.store, &fixture.config, &snapshot, "exe_agy_no_cfg").unwrap();

    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_FAILED);
    assert_eq!(
        finished.error_code.as_deref(),
        Some("AGY_HOOK_NOT_CONFIGURED")
    );
    let execution = fixture
        .store
        .latest_execution(&task.task_ref)
        .unwrap()
        .unwrap();
    assert_eq!(execution.attempt, 1);
    // Fail-fast before spawning any tmux pane.
    let log = fixture.log("tmux.log");
    assert!(!log.contains("respawn-pane"), "{log}");
}

#[test]
fn agy_submit_retry_sends_enter_on_idle_banner_and_recovers() {
    let mut fixture = Fixture::new("agy-submit-retry", None, 30, 10);
    fixture.config = fixture
        .config
        .with_agy_hook_grace(5)
        .with_agy_ready_stable_ms(100)
        .with_agy_submit_retry_delays_ms([250, 600]);
    let task = fixture.submit("agy", None, Some("agy-submit-retry"));
    fixture
        .store
        .claim(&task.task_ref, "exe_agy_submit_retry")
        .unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(
        &fixture.store,
        &fixture.config,
        &snapshot,
        "exe_agy_submit_retry",
    )
    .unwrap();

    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_COMPLETED);
    assert_eq!(finished.result_text.as_deref(), Some("AGY_HOOK_OK"));
    let execution = fixture
        .store
        .latest_execution(&task.task_ref)
        .unwrap()
        .unwrap();
    assert_eq!(execution.attempt, 1);
    let (events, _) = fixture.store.events_after(&task.task_ref, 0, 100).unwrap();
    assert!(
        events
            .iter()
            .any(|event| event.kind == "provider.tmux.prompt_submit_retry"),
        "expected prompt_submit_retry event"
    );
}

#[test]
fn agy_session_start_timeout_auto_retries_once_and_succeeds_on_attempt_2() {
    let mut fixture = Fixture::new("agy-retry-once", None, 30, 10);
    fixture.config = fixture
        .config
        .with_agy_hook_grace(1)
        .with_agy_ready_stable_ms(100)
        .with_agy_submit_retry_delays_ms([300, 700]);
    let task = fixture.submit("agy", None, Some("agy-retry-once"));
    fixture
        .store
        .claim(&task.task_ref, "exe_agy_retry_once")
        .unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(
        &fixture.store,
        &fixture.config,
        &snapshot,
        "exe_agy_retry_once",
    )
    .unwrap();

    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_COMPLETED);
    assert_eq!(finished.result_status.as_deref(), Some("PASS"));
    assert_eq!(finished.result_text.as_deref(), Some("AGY_HOOK_OK"));
    let execution = fixture
        .store
        .latest_execution(&task.task_ref)
        .unwrap()
        .unwrap();
    assert_eq!(execution.attempt, 2);
    let (events, _) = fixture.store.events_after(&task.task_ref, 0, 100).unwrap();
    assert!(
        events
            .iter()
            .any(|event| event.kind == "provider.tmux.start_retry"),
        "expected start_retry event"
    );
}

#[test]
fn agy_result_falls_back_to_screen_when_transcript_is_missing() {
    let fixture = Fixture::new("agy-screen", None, 30, 10);
    let task = fixture.submit("agy", None, Some("agy-screen"));
    fixture
        .store
        .claim(&task.task_ref, "exe_agy_screen")
        .unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(&fixture.store, &fixture.config, &snapshot, "exe_agy_screen").unwrap();

    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_COMPLETED);
    let text = finished.result_text.as_deref().unwrap_or_default();
    assert!(text.contains("AGY_SCREEN_RESULT"), "{text}");

    let (events, _) = fixture.store.events_after(&task.task_ref, 0, 100).unwrap();
    let result = events
        .iter()
        .find(|event| event.kind == "provider.result")
        .unwrap();
    assert!(
        result.payload.contains("\"source\":\"screen\""),
        "{}",
        result.payload
    );
}

#[test]
fn agy_cancel_sends_ctrl_c_and_marks_cancelled() {
    let fixture = Fixture::new("agy-cancel", None, 60, 0);
    let task = fixture.submit("agy", None, Some("agy-cancel"));
    let session = task.tmux_session.clone().unwrap();
    fixture
        .store
        .claim(&task.task_ref, "exe_agy_cancel")
        .unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    let store = fixture.store.clone();
    let config = fixture.config.clone();
    let reference = task.task_ref.clone();
    let handle = std::thread::spawn(move || {
        runner::run(&store, &config, &snapshot, "exe_agy_cancel").unwrap();
    });
    wait_until(
        || {
            fixture
                .session_file(&session, "injected")
                .contains("do the thing")
        },
        Duration::from_secs(20),
        "agy prompt injection",
    );
    let outcome = fixture.store.request_cancel(&reference).unwrap();
    assert_eq!(
        outcome,
        loop_decision_kernel::engine::store::CancelOutcome::Requested
    );
    handle.join().unwrap();
    let finished = fixture.store.get_task(&reference).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_CANCELLED);
    let keys = fixture.session_file(&session, "keys");
    assert!(keys.contains("C-c"), "{keys}");
}

fn respawn_lines(fixture: &Fixture) -> Vec<String> {
    fixture
        .log("tmux.log")
        .lines()
        .filter(|line| line.starts_with("respawn-pane"))
        .map(str::to_owned)
        .collect()
}

fn run_task(fixture: &Fixture, task: &model::TaskRow, execution_ref: &str) {
    assert!(fixture.store.claim(&task.task_ref, execution_ref).unwrap());
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    runner::run(&fixture.store, &fixture.config, &snapshot, execution_ref).unwrap();
}

#[test]
fn claude_followup_pastes_into_the_live_pane_without_respawn() {
    let fixture = Fixture::new("normal", Some(&end_turn_fixture("__SESSION_ID__")), 30, 10);
    let parent = fixture.submit("claude", None, Some("claude-fast"));
    let session = parent.tmux_session.clone().unwrap();
    run_task(&fixture, &parent, "exe_parent");
    let parent_done = fixture.store.get_task(&parent.task_ref).unwrap().unwrap();
    assert_eq!(parent_done.state, model::TASK_COMPLETED);
    assert_eq!(parent_done.result_text.as_deref(), Some("TRANSCRIPT_OK"));
    assert_eq!(respawn_lines(&fixture).len(), 1);

    fixture.mark_followup(&session);
    let child = fixture.submit_continue("claude", None, &parent.task_ref);
    assert_eq!(child.tmux_session.as_deref(), Some(session.as_str()));
    assert!(child.continue_session);
    let parent_uuid = child.parent_session_id.clone().expect("parent session id");
    run_task(&fixture, &child, "exe_child");

    let child_done = fixture.store.get_task(&child.task_ref).unwrap().unwrap();
    assert_eq!(child_done.state, model::TASK_COMPLETED);
    assert_eq!(child_done.result_text.as_deref(), Some("FOLLOWUP_OK"));

    // No second respawn: the live TUI received the follow-up in place.
    assert_eq!(respawn_lines(&fixture).len(), 1);
    let injected = fixture.session_file(&session, "injected");
    assert!(injected.contains("follow up please"), "{injected}");
    assert!(!injected.contains("[Upstream Task Context"), "{injected}");

    let (events, _) = fixture.store.events_after(&child.task_ref, 0, 100).unwrap();
    let resume = events
        .iter()
        .find(|event| event.kind == "provider.tmux.resume")
        .expect("resume event");
    assert!(
        resume.payload.contains("\"mode\":\"fast_path\""),
        "{}",
        resume.payload
    );
    assert!(resume.payload.contains(&parent_uuid), "{}", resume.payload);
}

#[test]
fn claude_followup_resumes_a_dead_pane_with_the_parent_uuid() {
    let fixture = Fixture::new("normal", Some(&end_turn_fixture("__SESSION_ID__")), 30, 10);
    let parent = fixture.submit("claude", None, Some("claude-dead"));
    let session = parent.tmux_session.clone().unwrap();
    run_task(&fixture, &parent, "exe_parent");
    assert_eq!(respawn_lines(&fixture).len(), 1);

    // Simulate the reaper/orphan cleanup leaving a dead pane behind.
    std::fs::write(
        fixture.session_dir(&session).join("pane"),
        "pid=4242\ndead=1\nstatus=0\nsignal=\ncommand=claude\nattached=0\n",
    )
    .unwrap();
    fixture.mark_followup(&session);

    let child = fixture.submit_continue("claude", None, &parent.task_ref);
    let parent_uuid = child.parent_session_id.clone().expect("parent session id");
    run_task(&fixture, &child, "exe_child");

    let child_done = fixture.store.get_task(&child.task_ref).unwrap().unwrap();
    assert_eq!(child_done.state, model::TASK_COMPLETED);
    assert_eq!(child_done.result_text.as_deref(), Some("FOLLOWUP_OK"));

    let respawns = respawn_lines(&fixture);
    assert_eq!(respawns.len(), 2);
    assert!(respawns[1].contains("--resume"), "{}", respawns[1]);
    assert!(respawns[1].contains(&parent_uuid), "{}", respawns[1]);
    assert!(!respawns[1].contains("--session-id"), "{}", respawns[1]);
    let injected = fixture.session_file(&session, "injected");
    assert!(!injected.contains("[Upstream Task Context"), "{injected}");

    let (events, _) = fixture.store.events_after(&child.task_ref, 0, 100).unwrap();
    let resume = events
        .iter()
        .find(|event| event.kind == "provider.tmux.resume")
        .expect("resume event");
    assert!(
        resume.payload.contains("\"mode\":\"native_resume\""),
        "{}",
        resume.payload
    );
}

#[test]
fn agy_followup_reuses_the_live_pane_and_parent_hook_sink() {
    let fixture = Fixture::new("agy", None, 30, 10);
    let parent = fixture.submit("agy", None, Some("agy-fast"));
    let session = parent.tmux_session.clone().unwrap();
    run_task(&fixture, &parent, "exe_parent");
    let parent_done = fixture.store.get_task(&parent.task_ref).unwrap().unwrap();
    assert_eq!(parent_done.state, model::TASK_COMPLETED);
    assert_eq!(parent_done.result_text.as_deref(), Some("AGY_HOOK_OK"));
    assert_eq!(respawn_lines(&fixture).len(), 1);

    fixture.mark_followup(&session);
    let child = fixture.submit_continue("agy", None, &parent.task_ref);
    assert_eq!(child.tmux_session.as_deref(), Some(session.as_str()));
    assert_eq!(child.parent_session_id.as_deref(), Some("conv-fixture"));
    run_task(&fixture, &child, "exe_child");

    let child_done = fixture.store.get_task(&child.task_ref).unwrap().unwrap();
    assert_eq!(child_done.state, model::TASK_COMPLETED);
    assert_eq!(child_done.result_text.as_deref(), Some("AGY_HOOK_OK"));
    assert_eq!(respawn_lines(&fixture).len(), 1);

    let injected = fixture.session_file(&session, "injected");
    assert!(!injected.contains("[Upstream Task Context"), "{injected}");
    let (events, _) = fixture.store.events_after(&child.task_ref, 0, 100).unwrap();
    let resume = events
        .iter()
        .find(|event| event.kind == "provider.tmux.resume")
        .expect("resume event");
    assert!(
        resume.payload.contains("\"mode\":\"fast_path\""),
        "{}",
        resume.payload
    );
}

#[test]
fn agy_followup_resumes_the_conversation_when_the_pane_is_dead() {
    let fixture = Fixture::new("agy", None, 30, 10);
    let parent = fixture.submit("agy", None, Some("agy-dead"));
    let session = parent.tmux_session.clone().unwrap();
    run_task(&fixture, &parent, "exe_parent");
    std::fs::write(
        fixture.session_dir(&session).join("pane"),
        "pid=4242\ndead=1\nstatus=0\nsignal=\ncommand=agy\nattached=0\n",
    )
    .unwrap();

    let child = fixture.submit_continue("agy", None, &parent.task_ref);
    run_task(&fixture, &child, "exe_child");

    let child_done = fixture.store.get_task(&child.task_ref).unwrap().unwrap();
    assert_eq!(child_done.state, model::TASK_COMPLETED);
    assert_eq!(child_done.result_text.as_deref(), Some("AGY_HOOK_OK"));
    let respawns = respawn_lines(&fixture);
    assert_eq!(respawns.len(), 2);
    assert!(respawns[1].contains("--resume"), "{}", respawns[1]);
    assert!(respawns[1].contains("conv-fixture"), "{}", respawns[1]);
    let injected = fixture.session_file(&session, "injected");
    assert!(!injected.contains("[Upstream Task Context"), "{injected}");
    let (events, _) = fixture.store.events_after(&child.task_ref, 0, 100).unwrap();
    let resume = events
        .iter()
        .find(|event| event.kind == "provider.tmux.resume")
        .expect("resume event");
    assert!(
        resume.payload.contains("\"mode\":\"native_resume\""),
        "{}",
        resume.payload
    );
}

#[test]
fn agy_followup_falls_back_to_upstream_context_without_resume_support() {
    let mut fixture = Fixture::new("agy", None, 30, 10);
    fixture.use_agy_without_resume();
    let parent = fixture.submit("agy", None, Some("agy-fallback"));
    let session = parent.tmux_session.clone().unwrap();
    run_task(&fixture, &parent, "exe_parent");
    std::fs::write(
        fixture.session_dir(&session).join("pane"),
        "pid=4242\ndead=1\nstatus=0\nsignal=\ncommand=agy\nattached=0\n",
    )
    .unwrap();

    let child = fixture.submit_continue("agy", None, &parent.task_ref);
    run_task(&fixture, &child, "exe_child");

    let child_done = fixture.store.get_task(&child.task_ref).unwrap().unwrap();
    assert_eq!(child_done.state, model::TASK_COMPLETED);
    assert_eq!(child_done.result_text.as_deref(), Some("AGY_HOOK_OK"));
    let injected = fixture.session_file(&session, "injected");
    assert!(injected.contains("[Upstream Task Context:"), "{injected}");
    assert!(injected.contains("AGY_HOOK_OK"), "{injected}");
    let (events, _) = fixture.store.events_after(&child.task_ref, 0, 100).unwrap();
    let fallback = events
        .iter()
        .find(|event| event.kind == "provider.resume.fallback")
        .expect("fallback event");
    assert!(
        fallback.payload.contains("AGY_RESUME_UNSUPPORTED"),
        "{}",
        fallback.payload
    );
    assert!(
        fixture
            .store
            .get_task(&child.task_ref)
            .unwrap()
            .unwrap()
            .effective_prompt
            .contains("[Upstream Task Context")
    );
    let respawns = respawn_lines(&fixture);
    assert!(!respawns[1].contains("--resume"), "{}", respawns[1]);
}

#[test]
fn agy_followup_fast_path_accepts_native_1_6_post_turn_footer_without_ctx() {
    let mut fixture = Fixture::new("agy", None, 30, 10);
    fixture.config = fixture.config.with_agy_ready_stable_ms(50);
    let parent = fixture.submit("agy", None, Some("agy-imac-footer"));
    let session = parent.tmux_session.clone().unwrap();
    run_task(&fixture, &parent, "exe_parent");

    // Overwrite screen with exact post-Turn-1 `imac` agy 1.6.6 layout (no
    // `Auto mode:` placeholder and no stacked `CTX:` statusline).
    std::fs::write(
        fixture.session_dir(&session).join("screen"),
        "Prior audit verdict: HOLD\n────────────────────────────────────────\n>\n────────────────────────────────────────\n? for shortcuts                auto · Claude Opus 5.5 · high\n",
    )
    .unwrap();
    fixture.mark_followup(&session);

    let child = fixture.submit_continue("agy", None, &parent.task_ref);
    run_task(&fixture, &child, "exe_child");

    let child_done = fixture.store.get_task(&child.task_ref).unwrap().unwrap();
    assert_eq!(child_done.state, model::TASK_COMPLETED);
    assert!(
        child_done
            .result_text
            .as_deref()
            .unwrap_or_default()
            .starts_with("AGY_HOOK_OK")
    );
    assert_eq!(respawn_lines(&fixture).len(), 1);
    let exec = fixture
        .store
        .latest_execution(&child.task_ref)
        .unwrap()
        .unwrap();
    assert_eq!(exec.attempt, 1);
}

#[test]
fn agy_followup_fast_path_timeout_preserves_parent_pane_and_falls_back_to_fresh_session() {
    let mut fixture = Fixture::new("agy", None, 30, 10);
    fixture.config = fixture
        .config
        .with_agy_ready_stable_ms(50)
        .with_agy_fast_path_ready_timeout_ms(250);
    let parent = fixture.submit("agy", None, Some("agy-wedged-parent"));
    let parent_session = parent.tmux_session.clone().unwrap();
    run_task(&fixture, &parent, "exe_parent");
    assert_eq!(respawn_lines(&fixture).len(), 1);

    // Wedge the parent pane on a non-ready frame so FastPath times out.
    std::fs::write(
        fixture.session_dir(&parent_session).join("screen"),
        "wedged stream mid-sentence without interactive footer\n",
    )
    .unwrap();

    let child = fixture.submit_continue("agy", None, &parent.task_ref);
    assert_eq!(child.tmux_session.as_deref(), Some(parent_session.as_str()));
    run_task(&fixture, &child, "exe_child");

    let child_done = fixture.store.get_task(&child.task_ref).unwrap().unwrap();
    assert_eq!(child_done.state, model::TASK_COMPLETED);
    assert!(
        child_done
            .result_text
            .as_deref()
            .unwrap_or_default()
            .starts_with("AGY_HOOK_OK")
    );

    let expected_fresh_session = tmux::session_name(&child.task_ref, None).unwrap();
    assert_ne!(expected_fresh_session, parent_session);
    assert_eq!(
        child_done.tmux_session.as_deref(),
        Some(expected_fresh_session.as_str())
    );

    let exec = fixture
        .store
        .latest_execution(&child.task_ref)
        .unwrap()
        .unwrap();
    assert_eq!(exec.attempt, 2);
    assert_eq!(
        exec.tmux_session.as_deref(),
        Some(expected_fresh_session.as_str())
    );

    // Parent pane must be left intact (never killed, never respawned a 2nd time)
    // and its `@loop_task_ref` restored to the parent task.
    let parent_meta = fixture.session_file(&parent_session, "meta");
    assert!(
        parent_meta
            .lines()
            .rev()
            .find(|line| line.starts_with("@loop_task_ref="))
            == Some(&format!("@loop_task_ref={}", parent.task_ref)),
        "{parent_meta}"
    );
    assert_eq!(
        fixture
            .session_file(&parent_session, "respawn_count")
            .trim(),
        "1"
    );

    let fresh_injected = fixture.session_file(&expected_fresh_session, "injected");
    assert!(
        fresh_injected.contains("[Upstream Task Context:"),
        "{fresh_injected}"
    );
    assert!(fresh_injected.contains("AGY_HOOK_OK"), "{fresh_injected}");

    let (events, _) = fixture.store.events_after(&child.task_ref, 0, 100).unwrap();
    let kinds = events
        .iter()
        .map(|event| event.kind.as_str())
        .collect::<Vec<_>>();
    assert!(kinds.contains(&"provider.tmux.start_retry"), "{kinds:?}");
    let fallback = events
        .iter()
        .find(|event| event.kind == "provider.resume.fallback")
        .expect("fallback event");
    assert!(
        fallback.payload.contains("FAST_PATH_START_TIMEOUT"),
        "{}",
        fallback.payload
    );
}

#[test]
fn agy_followup_shell_dropped_parent_pane_skips_fast_path_and_resumes() {
    let mut fixture = Fixture::new("agy", None, 30, 10);
    fixture.config = fixture.config.with_agy_ready_stable_ms(50);
    let parent = fixture.submit("agy", None, Some("agy-shell-drop"));
    let session = parent.tmux_session.clone().unwrap();
    run_task(&fixture, &parent, "exe_parent");

    // Simulate `agy` exiting cleanly back to `zsh` (`dead=0`, `command=zsh`).
    std::fs::write(
        fixture.session_dir(&session).join("pane"),
        "pid=4242\ndead=0\nstatus=\nsignal=\ncommand=zsh\nattached=0\n",
    )
    .unwrap();

    let child = fixture.submit_continue("agy", None, &parent.task_ref);
    run_task(&fixture, &child, "exe_child");

    let child_done = fixture.store.get_task(&child.task_ref).unwrap().unwrap();
    assert_eq!(child_done.state, model::TASK_COMPLETED);
    let respawns = respawn_lines(&fixture);
    assert_eq!(respawns.len(), 2);
    assert!(respawns[1].contains("--resume"), "{}", respawns[1]);
}

fn question_fixture(session: &str) -> String {
    let record = json!({
        "type": "assistant",
        "sessionId": session,
        "message": {
            "model": "fixture",
            "content": [{
                "type": "tool_use",
                "id": "toolu_ask",
                "name": "AskUserQuestion",
                "input": {
                    "questions": [{
                        "question": "Approve the deploy?",
                        "header": "Deploy",
                        "multiSelect": false,
                        "options": [
                            {"label": "Yes", "description": "ship it"},
                            {"label": "No", "description": "hold"}
                        ]
                    }]
                }
            }],
            "stop_reason": "tool_use"
        }
    });
    format!("{record}\n")
}

#[test]
fn tmux_runner_parks_on_ask_user_question_without_stalling() {
    let fixture = Fixture::new("normal", Some(&question_fixture("__SESSION_ID__")), 1, 0);
    let task = fixture.submit("claude", None, Some("question"));
    fixture.store.claim(&task.task_ref, "exe_question").unwrap();
    let mut snapshot = task.clone();
    snapshot.state = "RUNNING".into();
    let store = fixture.store.clone();
    let config = fixture.config.clone();
    let handle =
        std::thread::spawn(move || runner::run(&store, &config, &snapshot, "exe_question"));

    wait_until(
        || {
            fixture
                .store
                .get_task(&task.task_ref)
                .unwrap()
                .unwrap()
                .stage
                == model::STAGE_WAITING_INPUT
        },
        Duration::from_secs(10),
        "WAITING_INPUT projection",
    );
    let waiting = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(waiting.state, "RUNNING");
    let question = waiting.pending_question.as_deref().expect("question");
    assert!(question.contains("Approve the deploy?"), "{question}");
    assert!(question.contains("toolu_ask"), "{question}");
    let events = fixture.store.recent_events(&task.task_ref, 5).unwrap();
    assert!(
        events
            .iter()
            .any(|event| event.kind == "provider.engine.waiting_input")
    );

    // The configured idle timeout is 1 second; a parked question must not be
    // converted into PROVIDER_STALLED.
    std::thread::sleep(Duration::from_millis(1_500));
    let still = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(still.state, "RUNNING");
    assert_eq!(still.stage, model::STAGE_WAITING_INPUT);
    assert!(still.error_code.is_none());

    fixture.store.request_cancel(&task.task_ref).unwrap();
    assert!(handle.join().unwrap().is_ok());
    let finished = fixture.store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(finished.state, model::TASK_CANCELLED);
}

#[test]
fn surface_send_input_injects_text_and_clears_the_question() {
    let fixture = Fixture::new("normal", None, 0, 0);
    let runtime = tmux::Runtime::from_config(&fixture.config);
    let surface = Surface::with_tmux(fixture.store.clone(), runtime);
    let workspace = fixture.workspace().to_string_lossy().into_owned();
    let submitted = surface
        .invoke(
            "loop_submit_task",
            &json!({"provider": "claude", "workspace": workspace, "prompt": "ask", "tmux_tag": "input"}),
        )
        .unwrap();
    let task_ref = submitted["task_ref"].as_str().unwrap().to_owned();
    fixture.store.claim(&task_ref, "exe_input").unwrap();
    fixture
        .store
        .set_waiting_input(
            &task_ref,
            &json!({"tool_use_id": "toolu_ask", "question": "Approve?"}),
        )
        .unwrap();

    let sent = surface
        .invoke(
            "loop_send_input",
            &json!({"task_ref": task_ref, "input": "Yes, use P620", "approved": true}),
        )
        .unwrap();
    assert_eq!(sent["waiting_input_cleared"], true);
    assert_eq!(sent["stage"], "RUNNING");
    assert!(sent["bytes"].as_u64().unwrap() > 0);
    assert!(sent["sha256"].as_str().unwrap().len() == 64);

    assert!(
        fixture
            .session_file("loop-input", "injected")
            .contains("Yes, use P620")
    );
    assert!(fixture.session_file("loop-input", "keys").contains("Enter"));
    let row = fixture.store.get_task(&task_ref).unwrap().unwrap();
    assert_eq!(row.stage, "RUNNING");
    assert!(row.pending_question.is_none());
    let events = fixture.store.recent_events(&task_ref, 5).unwrap();
    let audit = events
        .iter()
        .find(|event| event.kind == "provider.tmux.input_injected")
        .expect("audit event");
    assert!(audit.payload.contains("sha256"), "{}", audit.payload);
    assert!(
        !audit.payload.contains("Yes, use P620"),
        "raw operator input must not be persisted"
    );
}

#[test]
fn surface_peek_pane_captures_the_tail_and_redacts_secrets() {
    let fixture = Fixture::new("normal", None, 0, 0);
    let runtime = tmux::Runtime::from_config(&fixture.config);
    let surface = Surface::with_tmux(fixture.store.clone(), runtime);
    let workspace = fixture.workspace().to_string_lossy().into_owned();
    let submitted = surface
        .invoke(
            "loop_submit_task",
            &json!({"provider": "claude", "workspace": workspace, "prompt": "peek", "tmux_tag": "peek"}),
        )
        .unwrap();
    std::fs::write(
        fixture.session_dir("loop-peek").join("screen"),
        "assistant: using Bearer abcdefghijklmnop\n> token sk-abcdefghijklmnop\n",
    )
    .unwrap();

    let peeked = surface
        .invoke(
            "loop_peek_pane",
            &json!({"task_ref": submitted["task_ref"], "lines": 20}),
        )
        .unwrap();
    assert_eq!(peeked["available"], true);
    assert_eq!(peeked["alive"], true);
    assert_eq!(peeked["current_command"], "zsh");
    assert_eq!(peeked["lines"], 20);
    let text = peeked["text"].as_str().unwrap();
    assert!(text.contains("[REDACTED]"), "{text}");
    assert!(!text.contains("abcdefghijklmnop"), "{text}");
    assert_eq!(peeked["redaction"], "CREDENTIAL_PATTERNS");
}
