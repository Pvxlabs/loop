//! End-to-end qualification of single-MCP multi-node federation and full-surface
//! unsandboxed daemon socket proxying (`air` <-> `p620` <-> `imac`).

use loop_decision_kernel::engine::{
    Store, exec_socket,
    federation::{FederationConfig, NodeSpec, Router},
    mcp_surface::Surface,
    shell_exec, tmux,
};
use serde_json::json;
use std::sync::Arc;

fn ensure_loop_mcp_binary() -> String {
    let test_exe = std::env::current_exe().expect("current test executable");
    let profile_dir = test_exe
        .parent()
        .and_then(|p| p.parent())
        .expect("cargo target profile directory");
    let bin = profile_dir.join("loop-mcp");
    if !bin.is_file() {
        let mut cmd = std::process::Command::new(env!("CARGO"));
        cmd.args([
            "build",
            "--quiet",
            "--manifest-path",
            concat!(env!("CARGO_MANIFEST_DIR"), "/Cargo.toml"),
            "--bin",
            "loop-mcp",
        ]);
        if profile_dir.ends_with("release") {
            cmd.arg("--release");
        }
        let status = cmd.status().expect("build loop-mcp for federation test");
        assert!(status.success(), "cargo build --bin loop-mcp failed");
    }
    bin.to_string_lossy().into_owned()
}

fn build_cluster(dir: &std::path::Path) -> (FederationConfig, Arc<Store>, std::path::PathBuf, std::path::PathBuf) {
    let air_db = dir.join("air/engine.sqlite3");
    let p620_db = dir.join("p620/engine.sqlite3");
    let imac_db = dir.join("imac/engine.sqlite3");
    std::fs::create_dir_all(dir.join("air/ws")).unwrap();
    std::fs::create_dir_all(dir.join("p620/ws")).unwrap();
    std::fs::create_dir_all(dir.join("imac/ws")).unwrap();

    // Initialize peer SQLite stores with distinct host labels.
    let _ = Store::open(&p620_db).unwrap().with_host("workstation-p620");
    let _ = Store::open(&imac_db).unwrap().with_host("imac");
    let air_store = Arc::new(Store::open(&air_db).unwrap().with_host("air"));

    let mcp_bin = ensure_loop_mcp_binary();
    let cfg = FederationConfig {
        local_node: "air".into(),
        connect_timeout_s: 3,
        nodes: vec![
            NodeSpec {
                id: "air".into(),
                aliases: vec!["air".into(), "air.local".into()],
                ssh_target: None,
                mcp_bin: None,
                command: None,
                args: Vec::new(),
                workspace_prefixes: Vec::new(),
            },
            NodeSpec {
                id: "p620".into(),
                aliases: vec!["p620".into(), "workstation-p620".into()],
                ssh_target: None,
                mcp_bin: None,
                command: Some("/usr/bin/env".into()),
                args: vec![
                    "LOOP_ENGINE_HOST=workstation-p620".into(),
                    "LOOP_FEDERATION_DISABLED=1".into(),
                    mcp_bin.clone(),
                    "--stdio".into(),
                    "--db".into(),
                    p620_db.to_string_lossy().into_owned(),
                ],
                workspace_prefixes: vec!["/nonexistent-p620-hot/".into()],
            },
            NodeSpec {
                id: "imac".into(),
                aliases: vec!["imac".into(), "imac.local".into()],
                ssh_target: None,
                mcp_bin: None,
                command: Some("/usr/bin/env".into()),
                args: vec![
                    "LOOP_ENGINE_HOST=imac".into(),
                    "LOOP_FEDERATION_DISABLED=1".into(),
                    mcp_bin,
                    "--stdio".into(),
                    "--db".into(),
                    imac_db.to_string_lossy().into_owned(),
                ],
                workspace_prefixes: Vec::new(),
            },
            NodeSpec {
                id: "offline".into(),
                aliases: vec!["offline".into()],
                ssh_target: None,
                mcp_bin: None,
                command: Some("/usr/bin/false".into()),
                args: Vec::new(),
                workspace_prefixes: Vec::new(),
            },
        ],
    };
    (cfg, air_store, dir.join("p620/ws"), dir.join("imac/ws"))
}

#[test]
fn single_mcp_federates_status_tasks_exec_and_cold_handle_discovery() {
    let dir = tempfile::tempdir().unwrap();
    let (cfg, air_store, p620_ws, imac_ws) = build_cluster(dir.path());
    let router = Arc::new(Router::new(cfg.clone()));
    let air_surface = Surface::new(air_store.clone())
        .without_exec_socket()
        .with_federation(router);

    // 1. Cluster-wide engine status (`node: "all"`) aggregates online peers and degrades offline cleanly.
    let all_status = air_surface
        .invoke("loop_engine_status", &json!({ "node": "all" }))
        .unwrap();
    assert_eq!(all_status["node"], "all");
    assert_eq!(all_status["local_node"], "air");
    assert_eq!(all_status["online_count"], 3);
    assert_eq!(all_status["offline_count"], 1);
    assert_eq!(all_status["nodes"]["air"]["online"], true);
    assert_eq!(all_status["nodes"]["p620"]["online"], true);
    assert_eq!(all_status["nodes"]["p620"]["host"], "workstation-p620");
    assert_eq!(all_status["nodes"]["imac"]["online"], true);
    assert_eq!(all_status["nodes"]["imac"]["host"], "imac");
    assert_eq!(all_status["nodes"]["offline"]["online"], false);

    // 2. Explicit remote `loop_exec` on P620 (plus warm connection reuse).
    for i in 0..3 {
        let exec_p620 = air_surface
            .invoke(
                "loop_exec",
                &json!({
                    "node": "p620",
                    "command": format!("printf 'p620-run-{i}'"),
                    "cwd": p620_ws.to_string_lossy(),
                }),
            )
            .unwrap();
        assert_eq!(exec_p620["node"], "p620");
        assert_eq!(exec_p620["exit_code"], 0);
        assert_eq!(exec_p620["stdout"], format!("p620-run-{i}"));
    }

    // 3. Submit tasks across p620 and air, then aggregate via `loop_list_tasks(node="all")`.
    let p620_task = air_surface
        .invoke(
            "loop_submit_task",
            &json!({
                "node": "workstation-p620",
                "provider": "claude",
                "execution_mode": "stdio",
                "capsule_id": "none",
                "workspace": p620_ws.to_string_lossy(),
                "title": "P620 远端计算",
                "prompt": "run backtest on p620"
            }),
        )
        .unwrap();
    assert_eq!(p620_task["node"], "p620");
    let p620_ref = p620_task["task_ref"].as_str().unwrap().to_owned();

    let air_ws = dir.path().join("air/ws");
    let air_task = air_surface
        .invoke(
            "loop_submit_task",
            &json!({
                "provider": "claude",
                "execution_mode": "stdio",
                "capsule_id": "none",
                "workspace": air_ws.to_string_lossy(),
                "title": "Air 本地任务",
                "prompt": "run local check"
            }),
        )
        .unwrap();
    assert_eq!(air_task["node"], "air");

    let all_tasks = air_surface
        .invoke("loop_list_tasks", &json!({ "node": "all", "state": "active" }))
        .unwrap();
    let items = all_tasks["items"].as_array().unwrap();
    assert_eq!(items.len(), 2);
    assert!(items.iter().any(|t| t["task_ref"] == p620_ref && t["node"] == "p620"));
    assert!(items.iter().any(|t| t["task_ref"] == air_task["task_ref"] && t["node"] == "air"));

    // 4. Cold handle discovery: a brand-new Router with empty affinity cache locates
    //    `p620_ref` on P620 even when `node` is omitted!
    let cold_surface = Surface::new(air_store.clone())
        .without_exec_socket()
        .with_federation(Arc::new(Router::new(cfg.clone())));
    let fetched = cold_surface
        .invoke("loop_get_task", &json!({ "task_ref": p620_ref }))
        .unwrap();
    assert_eq!(fetched["node"], "p620");
    assert_eq!(fetched["title"], "P620 远端计算");

    let renamed = cold_surface
        .invoke(
            "loop_rename_task",
            &json!({ "task_ref": p620_ref, "title": "跨节点自动寻址" }),
        )
        .unwrap();
    assert_eq!(renamed["node"], "p620");
    assert_eq!(renamed["updated"], true);

    // 5. Background `loop_exec` on iMac + cold `exec_id` discovery for read & stop!
    let bg_imac = air_surface
        .invoke(
            "loop_exec",
            &json!({
                "node": "imac",
                "command": "printf 'imac-stream-ready\n'; sleep 20",
                "cwd": imac_ws.to_string_lossy(),
                "timeout_ms": 200
            }),
        )
        .unwrap();
    assert_eq!(bg_imac["node"], "imac");
    assert_eq!(bg_imac["status"], "running");
    let imac_exec_id = bg_imac["exec_id"].as_str().unwrap().to_owned();

    let cold_surface_2 = Surface::new(air_store)
        .without_exec_socket()
        .with_federation(Arc::new(Router::new(cfg)));
    let stream_chunk = cold_surface_2
        .invoke(
            "loop_exec_read",
            &json!({ "exec_id": imac_exec_id, "cursor": 0, "wait_ms": 500 }),
        )
        .unwrap();
    assert_eq!(stream_chunk["node"], "imac");
    assert!(stream_chunk["output"].as_str().unwrap().contains("imac-stream-ready"));

    let stopped = cold_surface_2
        .invoke(
            "loop_exec_stop",
            &json!({ "exec_id": imac_exec_id, "signal": "SIGTERM" }),
        )
        .unwrap();
    assert_eq!(stopped["node"], "imac");
    assert_eq!(stopped["delivered"], true);
}

#[test]
fn full_surface_exec_socket_proxies_local_and_federated_calls_without_recursion() {
    let dir = tempfile::tempdir().unwrap();
    let (cfg, air_store, p620_ws, _) = build_cluster(dir.path());
    let sock_path = exec_socket::socket_path_for_db(air_store.path());

    let shell = Arc::new(shell_exec::Manager::new(
        dir.path().join("air/shell-exec"),
        shell_exec::default_child_path(),
    ));
    let daemon_surface = Arc::new(
        Surface::with_tmux_and_shell(air_store.clone(), tmux::Runtime::disabled(), shell.clone())
            .without_exec_socket()
            .with_federation(Arc::new(Router::new(cfg))),
    );
    let server = exec_socket::start_with_surface(sock_path.clone(), shell, daemon_surface).unwrap();

    // Client surface has NO in-process federation router; it proxies everything
    // through `engine-exec.sock` to the unsandboxed daemon surface!
    let client_surface = Surface::new(air_store);
    let pong = exec_socket::try_invoke(&sock_path, "ping", &json!({}))
        .unwrap()
        .unwrap();
    assert_eq!(pong["full_surface"], true);

    let cluster = client_surface
        .invoke("loop_engine_status", &json!({ "node": "all" }))
        .unwrap();
    assert_eq!(cluster["online_count"], 3);

    let remote_exec = client_surface
        .invoke(
            "loop_exec",
            &json!({
                "node": "p620",
                "command": "printf 'via-unsandboxed-daemon'",
                "cwd": p620_ws.to_string_lossy()
            }),
        )
        .unwrap();
    assert_eq!(remote_exec["node"], "p620");
    assert_eq!(remote_exec["stdout"], "via-unsandboxed-daemon");

    server.stop();
}

#[test]
fn cold_discovery_and_fanout_do_not_stall_behind_hung_peer() {
    let dir = tempfile::tempdir().unwrap();
    let imac_db = dir.path().join("imac/engine.sqlite3");
    let p620_db = dir.path().join("p620/engine.sqlite3");
    std::fs::create_dir_all(dir.path().join("imac/ws")).unwrap();
    std::fs::create_dir_all(dir.path().join("p620/ws")).unwrap();

    let imac_store = Arc::new(Store::open(&imac_db).unwrap().with_host("imac"));
    let p620_store = Store::open(&p620_db).unwrap().with_host("workstation-p620");
    let p620_task = p620_store
        .submit(loop_decision_kernel::engine::store::SubmitRequest {
            provider: "claude".into(),
            workspace: dir.path().join("p620/ws").to_string_lossy().into_owned(),
            prompt: "fast p620 task".into(),
            title: Some("P620 秒回任务".into()),
            project: Some("orion-microfm".into()),
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: Some("none".into()),
            callback_chat: None,
        })
        .unwrap();

    let mcp_bin = ensure_loop_mcp_binary();
    // Note: "air" sorts BEFORE "p620" in BTreeMap, and here simulates a half-open /
    // sleeping laptop SSH session (`sleep 30`). `discover_task_owner` must return
    // P620 immediately without blocking on "air".
    let cfg = FederationConfig {
        local_node: "imac".into(),
        connect_timeout_s: 1,
        nodes: vec![
            NodeSpec {
                id: "imac".into(),
                aliases: vec!["imac".into()],
                ssh_target: None,
                mcp_bin: None,
                command: None,
                args: Vec::new(),
                workspace_prefixes: Vec::new(),
            },
            NodeSpec {
                id: "air".into(),
                aliases: vec!["air".into()],
                ssh_target: None,
                mcp_bin: None,
                command: Some("/bin/sleep".into()),
                args: vec!["30".into()],
                workspace_prefixes: Vec::new(),
            },
            NodeSpec {
                id: "p620".into(),
                aliases: vec!["p620".into(), "workstation-p620".into()],
                ssh_target: None,
                mcp_bin: None,
                command: Some("/usr/bin/env".into()),
                args: vec![
                    "LOOP_ENGINE_HOST=workstation-p620".into(),
                    "LOOP_FEDERATION_DISABLED=1".into(),
                    mcp_bin,
                    "--stdio".into(),
                    "--db".into(),
                    p620_db.to_string_lossy().into_owned(),
                ],
                workspace_prefixes: vec!["/hot/".into()],
            },
        ],
    };

    let imac_surface = Surface::new(imac_store)
        .without_exec_socket()
        .with_federation(Arc::new(Router::new(cfg)));

    let disc_started = std::time::Instant::now();
    let fetched = imac_surface
        .invoke("loop_get_task", &json!({ "task_ref": p620_task.task_ref }))
        .unwrap();
    assert_eq!(fetched["node"], "p620");
    assert_eq!(fetched["title"], "P620 秒回任务");
    assert!(
        disc_started.elapsed() < std::time::Duration::from_secs(2),
        "cold discovery blocked behind hung 'air' peer for {:?}",
        disc_started.elapsed()
    );

    // `node: "all"` aggregation must also return within bounded fanout deadline (~4s)
    // instead of waiting 30s for `/bin/sleep 30`, marking `air` offline cleanly.
    let agg_started = std::time::Instant::now();
    let cluster = imac_surface
        .invoke("loop_engine_status", &json!({ "node": "all" }))
        .unwrap();
    assert_eq!(cluster["online_count"], 2);
    assert_eq!(cluster["offline_count"], 1);
    assert_eq!(cluster["nodes"]["imac"]["online"], true);
    assert_eq!(cluster["nodes"]["p620"]["online"], true);
    assert_eq!(cluster["nodes"]["air"]["online"], false);
    assert!(
        agg_started.elapsed() < std::time::Duration::from_secs(7),
        "cluster fanout blocked behind hung 'air' peer for {:?}",
        agg_started.elapsed()
    );
}
