//! Unified single-process task engine.
//!
//! Starts the parallel scheduler and the read-only Observer HTTP projection.
//! The SQLite store is the only authority; no authority/centre/tunnel process
//! participates.
#![forbid(unsafe_code)]
use loop_decision_kernel::{
    engine::{
        EngineConfig, Result, Store, cruise, exec_socket, external, federation, http, job_watcher,
        mcp_http, mcp_surface::Surface, scheduler::Scheduler, shell_exec,
        store::FederatedTaskRecord, tmux, workspace_memory,
    },
    observer_http,
};
use serde_json::json;
use std::{
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};

fn run() -> Result<()> {
    let mut database: Option<PathBuf> = None;
    let mut port: Option<u16> = None;
    let mut print_token = false;
    let mut check = false;
    let mut ingest_federated = false;
    let mut relay_callback = false;
    let mut args = std::env::args().skip(1);
    while let Some(argument) = args.next() {
        match argument.as_str() {
            "--db" => database = Some(PathBuf::from(args.next().ok_or("ENGINE_ARGUMENT_INVALID")?)),
            "--port" => {
                port = Some(
                    args.next()
                        .ok_or("ENGINE_ARGUMENT_INVALID")?
                        .parse()
                        .map_err(|_| "ENGINE_ARGUMENT_INVALID")?,
                )
            }
            "--print-token" => print_token = true,
            "--check-providers" => check = true,
            "--ingest-federated" => ingest_federated = true,
            "--relay-callback" => relay_callback = true,
            _ => return Err("ENGINE_ARGUMENT_INVALID".into()),
        }
    }
    if relay_callback {
        return loop_decision_kernel::engine::callback_notify::relay_callback_from_stdin();
    }
    let mut config = EngineConfig::from_env()?;
    if let Some(path) = database {
        config.db_path = path;
    }
    if let Some(value) = port {
        config.port = value;
    }
    if print_token {
        println!("{}", config.token);
        return Ok(());
    }
    if check {
        return check_providers(&config);
    }
    if ingest_federated {
        let mut buf = String::new();
        std::io::Read::read_to_string(&mut std::io::stdin(), &mut buf)
            .map_err(|_| "FEDERATION_INGEST_STDIN_ERROR")?;
        let records: Vec<FederatedTaskRecord> =
            serde_json::from_str(&buf).map_err(|_| "FEDERATION_INGEST_JSON_INVALID")?;
        let store = Store::open(&config.db_path)?.with_host(config.host.clone());
        let ingested = store.upsert_federated_tasks(&records)?;
        println!("{}", json!({ "ingested": ingested }));
        return Ok(());
    }
    eprintln!(
        "loop-engine: host={} providers claude={} agy={} pi={}",
        config.host, config.claude_bin, config.agy_bin, config.pi_bin
    );

    let store = Arc::new(
        Store::open(&config.db_path)?
            .with_host(config.host.clone())
            .with_pi_session_dir(config.pi_session_dir.clone()),
    );
    // Drop phantoms auto-adoption wrote for resident MCP/LSP/browser sidecars
    // before recovery reasons about live jobs, so a sidecar row can never be
    // preserved as a workload or fail its task with ENGINE_RESTARTED.
    let reaped_sidecars = job_watcher::purge_adopted_sidecar_rows(&store).unwrap_or(0);
    let recovered = store.recover_interrupted_with_tmux(&config.tmux_bin)?;
    let pruned = store.prune_managed_events().unwrap_or(0);
    let discovered =
        workspace_memory::discover_and_sync(&store, &workspace_memory::default_scan_roots())
            .unwrap_or(0);
    eprintln!(
        "loop-engine: db={} schema={} recovered={} reaped_sidecars={} pruned_events={} workspaces={}",
        config.db_path.display(),
        store.schema_version()?,
        recovered,
        reaped_sidecars,
        pruned,
        discovered
    );

    let config = Arc::new(config);
    let scheduler = Scheduler::new(store.clone(), config.clone());
    let scheduler_thread = scheduler.start();
    let external = external::start(store.clone(), config.clone());
    let job_watcher = job_watcher::start(store.clone());

    let shell_logs = config
        .db_path
        .parent()
        .map(|parent| parent.join("shell-exec"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop-shell-exec"));
    let shell_manager = Arc::new(shell_exec::Manager::new(shell_logs, config.child_path()));
    let daemon_surface = Arc::new(
        Surface::with_tmux_and_shell(
            store.clone(),
            tmux::Runtime::from_config(&config),
            shell_manager.clone(),
        )
        .with_config(&config)
        .without_exec_socket(),
    );
    let exec_sock_path = exec_socket::socket_path_for_db(&config.db_path);
    let exec_server = exec_socket::start_with_surface(
        exec_sock_path.clone(),
        shell_manager,
        daemon_surface.clone(),
    )?;
    eprintln!("loop-engine: exec_socket={}", exec_sock_path.display());

    let runtime = observer_http::Runtime::default();
    let heartbeat = scheduler.heartbeat();
    let make_callback = || {
        http::callback_with_surface(
            store.clone(),
            config.token.clone(),
            heartbeat.clone(),
            Some(daemon_surface.clone()),
        )
    };
    let bound = runtime.invoke(
        "observer_http.bind",
        &json!({"port": config.port, "audit_methods": false}),
        make_callback(),
    )?;
    runtime.invoke("observer_http.start", &bound, make_callback())?;
    eprintln!(
        "loop-engine: http=127.0.0.1:{}",
        bound["address"][1].as_u64().unwrap_or_default()
    );

    let mcp_http_server = if config.mcp_http_enabled {
        let mcp_cfg = mcp_http::McpHttpConfig::from_engine_config(&config)?;
        let server = mcp_http::start(mcp_cfg, daemon_surface.clone())?;
        eprintln!(
            "loop-engine: mcp_http=127.0.0.1:{} public_url={}",
            server.local_addr().port(),
            server.public_url()
        );
        Some(server)
    } else {
        None
    };

    let stop = Arc::new(AtomicBool::new(false));
    let cruise_watcher = cruise::spawn_idle_watcher(store.clone(), stop.clone());
    let memory_consolidate_watcher =
        loop_decision_kernel::engine::memory::spawn_auto_consolidate_watcher(
            store.clone(),
            stop.clone(),
        );
    let hub_pusher = federation::spawn_hub_task_pusher(store.clone(), config.clone(), stop.clone());
    let mut signals = Vec::new();
    for signal in [signal_hook::consts::SIGTERM, signal_hook::consts::SIGINT] {
        signals.push(
            signal_hook::flag::register(signal, stop.clone())
                .map_err(|_| "ENGINE_SIGNAL_REGISTRATION_FAILED")?,
        );
    }
    while !stop.load(Ordering::Acquire) {
        thread::sleep(Duration::from_millis(200));
    }
    if let Some(server) = mcp_http_server {
        server.stop();
    }
    exec_server.stop();
    if let Some(handle) = hub_pusher {
        let _ = handle.join();
    }
    let _ = memory_consolidate_watcher.join();
    let _ = cruise_watcher.join();
    if let Some(handle) = external {
        external::stop(handle);
    }
    job_watcher::stop(job_watcher);
    scheduler.stop();
    let _ = scheduler_thread.join();
    runtime.invoke("observer_http.close", &bound, make_callback())?;
    for signal in signals {
        signal_hook::low_level::unregister(signal);
    }
    Ok(())
}

fn check_providers(config: &EngineConfig) -> Result<()> {
    let path = config.child_path();
    let mut ok = true;
    for (name, binary) in [
        ("claude", &config.claude_bin),
        ("agy", &config.agy_bin),
        ("pi", &config.pi_bin),
    ] {
        match std::process::Command::new(binary)
            .arg("--version")
            .env("PATH", &path)
            .output()
        {
            Ok(output) if output.status.success() => {
                let text = String::from_utf8_lossy(&output.stdout);
                println!(
                    "{name}: OK {binary} ({})",
                    text.lines().next().unwrap_or("").trim()
                );
            }
            Ok(output) => {
                println!(
                    "{name}: FAIL {binary} (exit {})",
                    output.status.code().unwrap_or(-1)
                );
                ok = false;
            }
            Err(error) => {
                println!("{name}: FAIL {binary} ({error})");
                ok = false;
            }
        }
    }
    println!("PATH={path}");
    if ok {
        Ok(())
    } else {
        Err("PROVIDER_CHECK_FAILED".into())
    }
}

fn main() {
    if let Err(error) = run() {
        eprintln!("ENGINE_BLOCKED: {error}");
        std::process::exit(1);
    }
}
