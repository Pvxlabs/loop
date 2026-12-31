//! `loop-job` — agent-side registration CLI for managed long-running jobs.
//!
//! The kernel treats an agent turn as finished when the provider stops
//! producing events, even if the agent started a two-hour training run. This
//! CLI bridges that gap: the agent launches its work through `loop-job run
//! --detach`, the detached supervisor owns the process group, writes exact
//! exit codes into `task_jobs`, and the engine's `JobWatcher` resumes the task
//! when every job is done.
//!
//! Modes:
//!   run [opts] -- <cmd> [args...]     foreground (no `--detach`) or detached
//!   _supervise [opts] --job <ref> -- <cmd>   internal detached supervisor
//!   status --task <ref>               list a task's jobs
//!   update --job <ref> [--progress <json>] [--metrics <json>]
//!   cancel --job <ref>                SIGTERM then SIGKILL the process group
#![forbid(unsafe_code)]

use loop_decision_kernel::engine::{
    Result, Store, campaigns, config, dataprep, experiments, jobs, model,
    store::{CampaignCreate, CampaignFilter, ExperimentFilter, ExperimentWrite, JobRegistration},
};
use serde_json::{Value, json};
use std::{
    env,
    fs::{self, OpenOptions},
    os::unix::fs::PermissionsExt,
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, Instant},
};

const SUPERVISE: &str = "_supervise";
const PIPED_POLL: Duration = Duration::from_millis(500);
const START_HANDSHAKE: Duration = Duration::from_secs(3);
const DEFAULT_PREFLIGHT_TIMEOUT_SECS: u64 = 60;
const MAX_PREFLIGHT_TIMEOUT_SECS: u64 = 600;
const MAX_PREFLIGHT_OUTPUT_BYTES: usize = 12_288;
static PREFLIGHT_SEQ: AtomicU64 = AtomicU64::new(0);

#[derive(Default, Debug)]
struct Options {
    task: Option<String>,
    execution_ref: Option<String>,
    db: Option<PathBuf>,
    job: Option<String>,
    name: Option<String>,
    tag: Option<String>,
    hypothesis: Option<String>,
    cwd: Option<PathBuf>,
    params: Option<String>,
    progress_file: Option<PathBuf>,
    metrics_file: Option<PathBuf>,
    expected_artifacts: Option<String>,
    on_complete: Option<String>,
    log: Option<PathBuf>,
    preflight: Option<String>,
    preflight_timeout_secs: Option<u64>,
    detach: bool,
    is_experiment: bool,
    progress: Option<String>,
    metrics: Option<String>,
    command: Vec<String>,
}

#[derive(Default, Debug)]
struct ExpOptions {
    subcommand: String,
    db: Option<PathBuf>,
    workspace: Option<String>,
    tag: Option<String>,
    verdict: Option<String>,
    task: Option<String>,
    sort: Option<String>,
    limit: usize,
    note: Option<String>,
    hypothesis: Option<String>,
    json: bool,
    positional: Vec<String>,
}

#[derive(Default, Debug)]
struct CampaignOptions {
    subcommand: String,
    db: Option<PathBuf>,
    workspace: Option<String>,
    title: Option<String>,
    goal: Option<String>,
    tag: Option<String>,
    provider: Option<String>,
    model: Option<String>,
    critic_provider: Option<String>,
    critic_model: Option<String>,
    mode: Option<String>,
    max_rounds: Option<i64>,
    max_wall_time: Option<i64>,
    max_no_improve: Option<i64>,
    primary_metric: Option<String>,
    funnel: Option<String>,
    state: Option<String>,
    note: Option<String>,
    continue_research: bool,
    keep_worktrees: bool,
    limit: usize,
    json: bool,
    positional: Vec<String>,
}

fn main() {
    match run() {
        Ok(code) => std::process::exit(code),
        Err(error) => {
            eprintln!("loop-job: {error}");
            std::process::exit(2);
        }
    }
}

fn invoked_as_loop_exp() -> bool {
    env::args()
        .next()
        .and_then(|arg0| {
            Path::new(&arg0)
                .file_name()
                .and_then(|n| n.to_str())
                .map(str::to_owned)
        })
        .is_some_and(|name| name == "loop-exp")
}

fn run() -> Result<i32> {
    let mut args = env::args().skip(1);
    if invoked_as_loop_exp() {
        return run_exp(args.collect());
    }
    let Some(mode) = args.next() else {
        print_usage();
        return Ok(0);
    };
    if matches!(mode.as_str(), "--help" | "-h" | "help") {
        print_usage();
        return Ok(0);
    }
    if mode == "exp" {
        return run_exp(args.collect());
    }
    if mode == "campaign" {
        return run_campaign(args.collect());
    }
    if mode == "inspect" {
        return run_inspect(args.collect());
    }
    if mode == "preview" {
        return run_preview(args.collect());
    }
    let options = parse(args.collect())?;
    match mode.as_str() {
        "run" => run_foreground_or_detach(options),
        SUPERVISE => supervise(options),
        "status" => status(&options),
        "update" => update(&options),
        "cancel" => cancel(&options),
        other => Err(format!("JOB_UNKNOWN_MODE:{other}")),
    }
}

fn parse_inspect_args(args: Vec<String>) -> Result<dataprep::ArtifactInspectOptions> {
    let mut opts = dataprep::ArtifactInspectOptions::default();
    let mut it = args.into_iter();
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--cwd" => {
                let val = it
                    .next()
                    .ok_or_else(|| "JOB_ARGUMENT_MISSING:--cwd".to_owned())?;
                opts.cwd = Some(PathBuf::from(val));
            }
            "--max-depth" => {
                let val = it
                    .next()
                    .ok_or_else(|| "JOB_ARGUMENT_MISSING:--max-depth".to_owned())?;
                let n: usize = val.parse().map_err(|_| "MAX_DEPTH_INVALID".to_owned())?;
                if !(1..=6).contains(&n) {
                    return Err("MAX_DEPTH_INVALID".into());
                }
                opts.max_depth = n;
            }
            "--sample-records" => {
                let val = it
                    .next()
                    .ok_or_else(|| "JOB_ARGUMENT_MISSING:--sample-records".to_owned())?;
                let n: usize = val
                    .parse()
                    .map_err(|_| "SAMPLE_RECORDS_INVALID".to_owned())?;
                if !(1..=20).contains(&n) {
                    return Err("SAMPLE_RECORDS_INVALID".into());
                }
                opts.sample_records = n;
            }
            "--sha256" => opts.compute_sha256 = Some(true),
            "--no-sha256" => opts.compute_sha256 = Some(false),
            other if other.starts_with("--") => {
                return Err(format!("JOB_ARGUMENT_UNKNOWN:{other}"));
            }
            positional => {
                if !opts.path.as_os_str().is_empty() {
                    return Err("INSPECT_SINGLE_PATH_REQUIRED".into());
                }
                opts.path = PathBuf::from(positional);
            }
        }
    }
    if opts.path.as_os_str().is_empty() {
        return Err("PATH_REQUIRED".into());
    }
    Ok(opts)
}

fn run_inspect(args: Vec<String>) -> Result<i32> {
    let opts = parse_inspect_args(args)?;
    let report = dataprep::inspect_artifact(&opts)?;
    let pretty =
        serde_json::to_string_pretty(&report).map_err(|e| format!("INSPECT_ENCODE_FAILED:{e}"))?;
    println!("{pretty}");
    Ok(0)
}

fn print_preview_usage() {
    println!(
        "\
loop-job preview — control Loop.app's embedded Design Preview browser pane

Usage:
  loop-job preview open <url_or_port_or_query> [--pane <uuid>] [--viewport <desktop|tablet|mobile>] [--task <ref>] [--db <path>]
  loop-job preview reload [--pane <uuid>] [--task <ref>] [--db <path>]
  loop-job preview viewport <desktop|tablet|mobile> [--pane <uuid>] [--task <ref>] [--db <path>]"
    );
}

fn run_preview(args: Vec<String>) -> Result<i32> {
    let mut it = args.into_iter();
    let Some(action) = it.next() else {
        print_preview_usage();
        return Ok(0);
    };
    if matches!(action.as_str(), "--help" | "-h" | "help") {
        print_preview_usage();
        return Ok(0);
    }
    let mut opts = Options::default();
    let mut pane_id: Option<String> = None;
    let mut viewport: Option<String> = None;
    let mut positional: Vec<String> = Vec::new();
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--pane" | "--pane-id" => {
                pane_id = Some(
                    it.next()
                        .ok_or_else(|| "PREVIEW_ARGUMENT_MISSING:--pane".to_owned())?,
                );
            }
            "--viewport" => {
                viewport = Some(
                    it.next()
                        .ok_or_else(|| "PREVIEW_ARGUMENT_MISSING:--viewport".to_owned())?,
                );
            }
            "--task" | "--task-ref" => {
                opts.task = Some(
                    it.next()
                        .ok_or_else(|| "PREVIEW_ARGUMENT_MISSING:--task".to_owned())?,
                );
            }
            "--execution-ref" => {
                opts.execution_ref = Some(
                    it.next()
                        .ok_or_else(|| "PREVIEW_ARGUMENT_MISSING:--execution-ref".to_owned())?,
                );
            }
            "--db" => {
                let val = it
                    .next()
                    .ok_or_else(|| "PREVIEW_ARGUMENT_MISSING:--db".to_owned())?;
                opts.db = Some(PathBuf::from(val));
            }
            "--help" | "-h" => {
                print_preview_usage();
                return Ok(0);
            }
            other if other.starts_with("--") => {
                return Err(format!("PREVIEW_ARGUMENT_UNKNOWN:{other}"));
            }
            pos => positional.push(pos.to_owned()),
        }
    }

    let clean_action = action.trim().to_ascii_lowercase();
    let (url_arg, viewport_arg) = match clean_action.as_str() {
        "open" => {
            if positional.is_empty() {
                return Err("PREVIEW_URL_REQUIRED".into());
            }
            (Some(positional.join(" ")), viewport)
        }
        "reload" | "refresh" => (None, viewport),
        "viewport" => {
            let vp = viewport.or_else(|| positional.into_iter().next());
            if vp.is_none() {
                return Err("PREVIEW_VIEWPORT_REQUIRED".into());
            }
            (None, vp)
        }
        other => return Err(format!("PREVIEW_UNKNOWN_ACTION:{other}")),
    };

    let store = open_store(&opts)?;
    let (resolved_task, resolved_exec) = resolve_turn_refs(&store, &opts)?;
    let command = store.record_web_preview_command(
        &resolved_task,
        resolved_exec.as_deref(),
        &clean_action,
        url_arg.as_deref(),
        pane_id.as_deref(),
        viewport_arg.as_deref(),
    )?;
    println!(
        "{}",
        serde_json::to_string_pretty(&json!({
            "ok": true,
            "task_ref": resolved_task,
            "command": command,
        }))
        .unwrap_or_default()
    );
    Ok(0)
}

fn print_usage() {
    println!(
        "\
loop-job — register managed long-running jobs & query the experiment ledger

Usage:
  loop-job run [options] -- <cmd> [args...]
  loop-job exp run [options] -- <cmd> [args...]
  loop-job preview <open|reload|viewport> [target] [--pane <uuid>] [--viewport <desktop|tablet|mobile>]
  loop-job inspect <path> [--cwd <dir>] [--max-depth <1..6>] [--sample-records <1..20>] [--sha256|--no-sha256]
  loop-job status --task <ref>
  loop-job update --job <ref> [--progress <json>] [--metrics <json>]
  loop-job cancel --job <ref>
  loop-job exp <run|list|show|compare|note> [options]
  loop-job campaign <start|list|show|approve|reject|cancel> [options]
  loop-job --help

run options:
  --task <ref>               task to attach to (default: LOOP_TASK_REF)
  --db <path>                engine database (default: LOOP_ENGINE_DB)
  --name <name>              display name (default: command basename)
  --tag <tag>                optional strategy tag (auto-inferred if omitted)
  --hypothesis <text>        optional short hypothesis for the experiment ledger
  --exp                      mark as an experiment (auto-binds progress/metrics files)
  --cwd <dir>                working directory
  --params <json|@file>      structured parameters
  --progress-file <path>     file polled into progress_json
  --metrics-file <path>      file polled into metrics_json
  --expected-artifacts <json|@file>
                             paths verified before the task resumes
  --on-complete <prompt>     instruction added to the resume summary
  --log <path>               stdout/stderr log (default under /tmp/loop-jobs)
  --preflight <cmd|@file>    fast synchronous smoke check before registering/spawning the job
  --preflight-timeout <sec>  wall-clock timeout for --preflight (default: 60, range: 1..=600)
  --detach                   return immediately; a detached supervisor owns the job

Environment:
  LOOP_TASK_REF, LOOP_EXECUTION_REF, LOOP_ENGINE_DB,
  LOOP_EXP_MODE, LOOP_EXP_PROGRESS_FILE, LOOP_EXP_METRICS_FILE"
    );
}

fn parse(args: Vec<String>) -> Result<Options> {
    let mut options = Options::default();
    let mut args = args.into_iter().peekable();
    while let Some(argument) = args.next() {
        let mut next = |name: &str| -> Result<String> {
            args.next()
                .ok_or_else(|| format!("JOB_ARGUMENT_MISSING:{name}"))
        };
        match argument.as_str() {
            "--task" => options.task = Some(next("--task")?),
            "--execution-ref" => options.execution_ref = Some(next("--execution-ref")?),
            "--db" => options.db = Some(PathBuf::from(next("--db")?)),
            "--job" => options.job = Some(next("--job")?),
            "--name" => options.name = Some(next("--name")?),
            "--tag" => options.tag = Some(next("--tag")?),
            "--hypothesis" => options.hypothesis = Some(next("--hypothesis")?),
            "--cwd" => options.cwd = Some(PathBuf::from(next("--cwd")?)),
            "--params" => options.params = Some(read_inline(&next("--params")?)?),
            "--progress-file" => {
                options.progress_file = Some(PathBuf::from(next("--progress-file")?))
            }
            "--metrics-file" => options.metrics_file = Some(PathBuf::from(next("--metrics-file")?)),
            "--expected-artifacts" => {
                options.expected_artifacts = Some(read_inline(&next("--expected-artifacts")?)?)
            }
            "--on-complete" => options.on_complete = Some(next("--on-complete")?),
            "--log" => options.log = Some(PathBuf::from(next("--log")?)),
            "--progress" => options.progress = Some(next("--progress")?),
            "--metrics" => options.metrics = Some(next("--metrics")?),
            "--preflight" => {
                options.preflight = Some(read_inline(&next("--preflight")?)?);
            }
            "--preflight-timeout" => {
                let raw = next("--preflight-timeout")?;
                let secs: u64 = raw
                    .parse()
                    .map_err(|_| format!("JOB_PREFLIGHT_TIMEOUT_INVALID:{raw}"))?;
                if !(1..=MAX_PREFLIGHT_TIMEOUT_SECS).contains(&secs) {
                    return Err(format!("JOB_PREFLIGHT_TIMEOUT_INVALID:{raw}"));
                }
                options.preflight_timeout_secs = Some(secs);
            }
            "--detach" => options.detach = true,
            "--exp" => options.is_experiment = true,
            "--" => {
                options.command = args.by_ref().collect();
                break;
            }
            other if other.starts_with("--") => {
                return Err(format!("JOB_ARGUMENT_UNKNOWN:{other}"));
            }
            other => {
                // A bare command without `--` is accepted from position one.
                options.command.push(other.to_owned());
                options.command.extend(args.by_ref());
                break;
            }
        }
    }
    Ok(options)
}

/// `@path` reads a file; everything else is the literal value.
fn read_inline(value: &str) -> Result<String> {
    match value.strip_prefix('@') {
        Some(path) => fs::read_to_string(path).map_err(|_| "JOB_FILE_UNREADABLE".to_owned()),
        None => Ok(value.to_owned()),
    }
}

fn db_path(options: &Options) -> Result<PathBuf> {
    if let Some(path) = &options.db {
        return Ok(path.clone());
    }
    if let Ok(value) = env::var("LOOP_ENGINE_DB")
        && !value.trim().is_empty()
    {
        return Ok(PathBuf::from(value));
    }
    Ok(config::data_dir()?.join("engine.sqlite3"))
}

fn task_ref(options: &Options) -> Result<String> {
    options
        .task
        .clone()
        .or_else(|| {
            env::var("LOOP_TASK_REF")
                .ok()
                .map(|value| value.trim().to_owned())
                .filter(|value| !value.is_empty())
        })
        .ok_or_else(|| "JOB_TASK_REF_REQUIRED".into())
}

fn execution_ref(options: &Options) -> Option<String> {
    options.execution_ref.clone().or_else(|| {
        env::var("LOOP_EXECUTION_REF")
            .ok()
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty())
    })
}

/// When `--task` is omitted, resolve an inherited terminal `LOOP_TASK_REF` (from
/// Turn 1 of a reused `tmux` pane) to the currently `RUNNING` descendant turn.
fn resolve_turn_refs(store: &Store, options: &Options) -> Result<(String, Option<String>)> {
    let raw_task = task_ref(options)?;
    let raw_exec = execution_ref(options);
    if options.task.is_some() {
        return Ok((raw_task, raw_exec));
    }
    store.resolve_active_turn_refs(&raw_task, raw_exec.as_deref())
}

fn open_store(options: &Options) -> Result<Store> {
    Store::open(&db_path(options)?)
}

#[allow(clippy::too_many_arguments)]
fn registration(
    options: &Options,
    job_ref: &str,
    task_ref: &str,
    exec_ref: Option<&str>,
    pid: Option<i64>,
    pgid: Option<i64>,
    state: &str,
    log_path: Option<&Path>,
) -> JobRegistration {
    let command = options.command.join(" ");
    let name = options
        .name
        .clone()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| {
            options
                .command
                .first()
                .and_then(|arg| Path::new(arg).file_name())
                .and_then(|name| name.to_str())
                .unwrap_or("job")
                .to_owned()
        });
    let cwd = options
        .cwd
        .clone()
        .or_else(|| env::current_dir().ok())
        .unwrap_or_else(|| PathBuf::from("."));
    JobRegistration {
        job_ref: job_ref.to_owned(),
        task_ref: task_ref.to_owned(),
        execution_ref: exec_ref.map(str::to_owned),
        name,
        command,
        cwd: cwd.to_string_lossy().into_owned(),
        pid,
        pgid,
        state: state.to_owned(),
        log_path: log_path.map(|path| path.to_string_lossy().into_owned()),
        params_json: options.params.clone(),
        progress_file: options
            .progress_file
            .as_ref()
            .map(|path| path.to_string_lossy().into_owned()),
        metrics_file: options
            .metrics_file
            .as_ref()
            .map(|path| path.to_string_lossy().into_owned()),
        expected_artifacts_json: options.expected_artifacts.clone(),
        on_complete_prompt: options
            .on_complete
            .clone()
            .filter(|value| !value.trim().is_empty()),
        started_at: model::now(),
    }
}

fn resolved_name(options: &Options) -> String {
    options
        .name
        .clone()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| {
            options
                .command
                .first()
                .and_then(|arg| Path::new(arg).file_name())
                .and_then(|name| name.to_str())
                .unwrap_or("job")
                .to_owned()
        })
}

fn should_record_experiment(options: &Options, name: &str, command: &str) -> bool {
    options.is_experiment
        || options.tag.as_deref().is_some_and(|v| !v.trim().is_empty())
        || options
            .hypothesis
            .as_deref()
            .is_some_and(|v| !v.trim().is_empty())
        || experiments::is_experiment_command(name, command, options.params.as_deref())
}

fn default_exp_telemetry_paths(job_ref: &str) -> (PathBuf, PathBuf) {
    let dir = jobs::default_log_path(job_ref)
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("/tmp/loop-jobs"));
    (
        dir.join(format!("{job_ref}.progress.json")),
        dir.join(format!("{job_ref}.metrics.json")),
    )
}

fn prepare_experiment_options(options: &mut Options, job_ref: &str) {
    let command = options.command.join(" ");
    let name = resolved_name(options);
    if !should_record_experiment(options, &name, &command) {
        return;
    }
    options.is_experiment = true;
    let (default_progress, default_metrics) = default_exp_telemetry_paths(job_ref);
    if options.progress_file.is_none() {
        options.progress_file = Some(default_progress);
    }
    if options.metrics_file.is_none() {
        options.metrics_file = Some(default_metrics);
    }
    if let Some(p) = options.progress_file.as_deref() {
        let _ = jobs::ensure_parent(p);
    }
    if let Some(m) = options.metrics_file.as_deref() {
        let _ = jobs::ensure_parent(m);
    }

    let cwd = options
        .cwd
        .clone()
        .or_else(|| env::current_dir().ok())
        .unwrap_or_else(|| PathBuf::from("."));
    let cwd_str = cwd.to_string_lossy().into_owned();
    let strategy_tag = options
        .tag
        .as_deref()
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .map(str::to_owned)
        .or_else(|| experiments::infer_strategy_tag(&name, &command, &cwd_str));
    let hypothesis = options
        .hypothesis
        .as_deref()
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .map(str::to_owned);
    let git = experiments::capture_git_snapshot(&cwd);

    let mut map = options
        .params
        .as_deref()
        .and_then(|raw| serde_json::from_str::<Value>(raw).ok())
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default();
    map.insert("kind".to_owned(), Value::String("experiment".to_owned()));
    if let Some(tag) = strategy_tag
        && !map.contains_key("strategy_tag")
    {
        map.insert("strategy_tag".to_owned(), Value::String(tag));
    }
    if let Some(hyp) = hypothesis
        && !map.contains_key("hypothesis")
    {
        map.insert("hypothesis".to_owned(), Value::String(hyp));
    }
    if let Some(sha) = git.sha
        && !map.contains_key("git_sha")
    {
        map.insert("git_sha".to_owned(), Value::String(sha));
    }
    if let Some(branch) = git.branch
        && !map.contains_key("git_branch")
    {
        map.insert("git_branch".to_owned(), Value::String(branch));
    }
    if let Some(dirty) = git.dirty
        && !map.contains_key("git_dirty")
    {
        map.insert("git_dirty".to_owned(), Value::Bool(dirty));
    }
    options.params = Some(Value::Object(map).to_string());
}

fn flush_telemetry_files(store: &Store, options: &Options, job_ref: &str) {
    let progress = options
        .progress_file
        .as_deref()
        .and_then(|path| jobs::read_telemetry_file(&path.to_string_lossy()));
    let metrics = options
        .metrics_file
        .as_deref()
        .and_then(|path| jobs::read_telemetry_file(&path.to_string_lossy()));
    if progress.is_some() || metrics.is_some() {
        let _ = store.update_job_telemetry(
            job_ref,
            None,
            None,
            None,
            None,
            None,
            progress.as_deref(),
            metrics.as_deref(),
        );
        if metrics.is_some() {
            let _ = store.sync_experiment_from_job(job_ref);
        }
    }
}

fn run_foreground_or_detach(mut options: Options) -> Result<i32> {
    if options.command.is_empty() {
        return Err("JOB_COMMAND_REQUIRED".into());
    }
    if options.preflight.is_some() {
        let preflight_ms = run_preflight(&options)?;
        stamp_preflight_params(&mut options, preflight_ms);
    }
    let (task_ref, exec_ref) = match open_store(&options) {
        Ok(store) => resolve_turn_refs(&store, &options)?,
        Err(_) => (task_ref(&options)?, execution_ref(&options)),
    };
    let job_ref = model::new_job_ref()?;
    prepare_experiment_options(&mut options, &job_ref);
    let log_path = options
        .log
        .clone()
        .unwrap_or_else(|| jobs::default_log_path(&job_ref));
    if options.detach {
        detach(options, &task_ref, exec_ref.as_deref(), &job_ref, &log_path)
    } else {
        foreground(options, &task_ref, exec_ref.as_deref(), &job_ref, &log_path)
    }
}

fn spawn_args(
    options: &Options,
    job_ref: &str,
    task_ref: &str,
    exec_ref: Option<&str>,
    log_path: &Path,
    db: &Path,
) -> Vec<String> {
    let mut args = vec![
        SUPERVISE.to_owned(),
        "--job".to_owned(),
        job_ref.to_owned(),
        "--task".to_owned(),
        task_ref.to_owned(),
        "--db".to_owned(),
        db.to_string_lossy().into_owned(),
        "--log".to_owned(),
        log_path.to_string_lossy().into_owned(),
    ];
    if options.is_experiment {
        args.push("--exp".to_owned());
    }
    let mut push = |flag: &str, value: Option<&str>| {
        if let Some(value) = value {
            args.push(flag.to_owned());
            args.push(value.to_owned());
        }
    };
    push("--execution-ref", exec_ref);
    push("--name", options.name.as_deref());
    push("--tag", options.tag.as_deref());
    push("--hypothesis", options.hypothesis.as_deref());
    push(
        "--cwd",
        options
            .cwd
            .as_ref()
            .map(|path| path.to_string_lossy())
            .as_deref(),
    );
    push("--params", options.params.as_deref());
    push(
        "--progress-file",
        options
            .progress_file
            .as_ref()
            .map(|path| path.to_string_lossy())
            .as_deref(),
    );
    push(
        "--metrics-file",
        options
            .metrics_file
            .as_ref()
            .map(|path| path.to_string_lossy())
            .as_deref(),
    );
    push(
        "--expected-artifacts",
        options.expected_artifacts.as_deref(),
    );
    push("--on-complete", options.on_complete.as_deref());
    args.push("--".into());
    args.extend(options.command.iter().cloned());
    args
}

fn detach(
    options: Options,
    task_ref: &str,
    exec_ref: Option<&str>,
    job_ref: &str,
    log_path: &Path,
) -> Result<i32> {
    jobs::ensure_parent(log_path)?;
    OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(log_path)
        .map_err(|_| "JOB_LOG_UNAVAILABLE".to_owned())?;
    let db = db_path(&options)?;
    let binary = env::current_exe().map_err(|_| "JOB_BINARY_UNAVAILABLE".to_owned())?;
    let mut command = Command::new(binary);
    command
        .args(spawn_args(
            &options, job_ref, task_ref, exec_ref, log_path, &db,
        ))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let mut supervisor = command
        .spawn()
        .map_err(|_| "JOB_SUPERVISOR_UNAVAILABLE".to_owned())?;

    // The supervisor registers the job and then the command pid. Poll briefly
    // so the caller receives the real process identity, not just the wrapper.
    let store = Store::open(&db)?;
    let deadline = Instant::now() + START_HANDSHAKE;
    let mut row = None;
    // A registered row starts as `STARTING` with the supervisor's own pid; the
    // handshake is only complete once the command pid is recorded (`RUNNING`)
    // or the command already exited.
    while Instant::now() < deadline {
        if let Some(found) = store.get_job(job_ref)?
            && (found.state == model::JOB_RUNNING || model::job_terminal(&found.state))
        {
            row = Some(found);
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let Some(row) = row else {
        let _ = supervisor.kill();
        let _ = supervisor.wait();
        return Err("JOB_SUPERVISOR_UNREGISTERED".into());
    };
    println!(
        "{}",
        json!({
            "job_ref": row.job_ref,
            "task_ref": row.task_ref,
            "kind": if options.is_experiment { "experiment" } else { "job" },
            "pid": row.pid,
            "pgid": row.pgid,
            "log_path": row.log_path.unwrap_or_else(|| log_path.to_string_lossy().into_owned()),
            "progress_file": options.progress_file.as_ref().map(|p| p.to_string_lossy().into_owned()),
            "metrics_file": options.metrics_file.as_ref().map(|p| p.to_string_lossy().into_owned()),
        })
    );
    Ok(0)
}

fn record_experiment_start(store: &Store, reg: &JobRegistration, options: &Options) {
    if !should_record_experiment(options, &reg.name, &reg.command) {
        return;
    }
    let (workspace, project) = match store.get_task(&reg.task_ref).ok().flatten() {
        Some(task) => (task.workspace, task.project),
        None => (reg.cwd.clone(), model::project_name(Path::new(&reg.cwd))),
    };
    let git = experiments::capture_git_snapshot(Path::new(&reg.cwd));
    let strategy_tag = options
        .tag
        .as_deref()
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .map(str::to_owned)
        .or_else(|| experiments::infer_strategy_tag(&reg.name, &reg.command, &reg.cwd));
    let hypothesis = options
        .hypothesis
        .as_deref()
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .map(str::to_owned);
    let _ = store.upsert_experiment(&ExperimentWrite {
        job_ref: reg.job_ref.clone(),
        task_ref: reg.task_ref.clone(),
        workspace,
        project,
        name: reg.name.clone(),
        strategy_tag,
        hypothesis,
        command: reg.command.clone(),
        cwd: reg.cwd.clone(),
        git_sha: git.sha,
        git_branch: git.branch,
        git_dirty: git.dirty,
        state: reg.state.clone(),
        exit_code: None,
        duration_seconds: None,
        params_json: reg.params_json.clone(),
        metrics_json: None,
        artifacts_json: None,
        created_at: reg.started_at.clone(),
        completed_at: None,
    });
}

fn foreground(
    options: Options,
    task_ref: &str,
    exec_ref: Option<&str>,
    job_ref: &str,
    log_path: &Path,
) -> Result<i32> {
    let store = open_store(&options)?;
    // Only a `--log` run writes the file; without it the child inherits the
    // agent's stdio, so recording a log path would be misleading.
    let log = options.log.as_deref();
    let reg = registration(
        &options,
        job_ref,
        task_ref,
        exec_ref,
        None,
        None,
        model::JOB_STARTING,
        log,
    );
    store.register_job(&reg)?;
    record_experiment_start(&store, &reg, &options);
    let mut command = command_for(&options, job_ref)?;
    if options.log.is_some() {
        jobs::ensure_parent(log_path)?;
        let file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(log_path)
            .map_err(|_| "JOB_LOG_UNAVAILABLE".to_owned())?;
        let stderr = file
            .try_clone()
            .map_err(|_| "JOB_LOG_UNAVAILABLE".to_owned())?;
        command
            .stdout(Stdio::from(file))
            .stderr(Stdio::from(stderr));
    }
    let mut child = command.spawn().map_err(|_| "JOB_SPAWN_FAILED".to_owned())?;
    let pid = child.id() as i64;
    store.update_job_telemetry(
        job_ref,
        Some(pid),
        Some(pid),
        Some(model::JOB_RUNNING),
        None,
        None,
        None,
        None,
    )?;
    let status = if options.progress_file.is_some() || options.metrics_file.is_some() {
        loop {
            flush_telemetry_files(&store, &options, job_ref);
            match child.try_wait() {
                Ok(Some(status)) => break status,
                Ok(None) => std::thread::sleep(PIPED_POLL),
                Err(_) => {
                    flush_telemetry_files(&store, &options, job_ref);
                    store.finish_job(job_ref, model::JOB_FAILED, Some(-1))?;
                    return Err("JOB_WAIT_FAILED".into());
                }
            }
        }
    } else {
        child.wait().map_err(|_| "JOB_WAIT_FAILED".to_owned())?
    };
    flush_telemetry_files(&store, &options, job_ref);
    let code = status.code().unwrap_or(-1);
    let state = if status.success() {
        model::JOB_COMPLETED
    } else {
        model::JOB_FAILED
    };
    store.finish_job(job_ref, state, Some(code as i64))?;
    Ok(code)
}

struct TempFileDrop(PathBuf);

impl Drop for TempFileDrop {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

fn resolved_cwd(options: &Options) -> PathBuf {
    options
        .cwd
        .clone()
        .or_else(|| env::current_dir().ok())
        .unwrap_or_else(|| PathBuf::from("."))
}

fn workspace_child_path(cwd: &Path) -> (String, Option<PathBuf>) {
    let base_path = config::EngineConfig::from_env()
        .map(|cfg| cfg.child_path())
        .unwrap_or_else(|_| env::var("PATH").unwrap_or_default());
    let venv_dir = config::resolve_workspace_venv(cwd);
    let enriched = config::prepend_venv_to_path(&base_path, venv_dir.as_deref());
    (enriched, venv_dir)
}

fn resolve_program_in_path(program: &str, search_path: &str) -> PathBuf {
    if program.contains('/') {
        return PathBuf::from(program);
    }
    for dir in env::split_paths(search_path) {
        let candidate = dir.join(program);
        if let Ok(meta) = fs::metadata(&candidate)
            && meta.is_file()
            && (meta.permissions().mode() & 0o111) != 0
        {
            return candidate;
        }
    }
    PathBuf::from(program)
}

fn apply_workspace_runtime_env(command: &mut Command, cwd: &Path) -> String {
    let (child_path, venv_dir) = workspace_child_path(cwd);
    command.env("PATH", &child_path);
    if let Some(venv) = venv_dir
        && env::var_os("VIRTUAL_ENV").is_none()
    {
        command.env("VIRTUAL_ENV", venv);
    }
    if let Ok(raw_wrapper) = env::var("RUSTC_WRAPPER")
        && let Some(sanitized) =
            config::sanitize_rustc_wrapper_for_path(Some(&raw_wrapper), &child_path)
    {
        command.env("RUSTC_WRAPPER", sanitized);
    }
    child_path
}

fn read_bounded_utf8_tail(path: &Path, max_bytes: usize) -> String {
    let Ok(bytes) = fs::read(path) else {
        return String::new();
    };
    if bytes.is_empty() {
        return String::new();
    }
    if bytes.len() <= max_bytes {
        return String::from_utf8_lossy(&bytes).trim().to_owned();
    }
    let start = bytes.len() - max_bytes;
    let tail = String::from_utf8_lossy(&bytes[start..]);
    format!(
        "…[{} bytes omitted]…\n{}",
        start,
        tail.trim_start_matches('\u{FFFD}').trim()
    )
}

fn stamp_preflight_params(options: &mut Options, duration_ms: u64) {
    let mut map = options
        .params
        .as_deref()
        .and_then(|raw| serde_json::from_str::<Value>(raw).ok())
        .and_then(|val| val.as_object().cloned())
        .unwrap_or_default();
    if options
        .params
        .as_deref()
        .is_some_and(|raw| serde_json::from_str::<Value>(raw).is_ok_and(|v| !v.is_object()))
    {
        return;
    }
    map.entry("preflight_status".to_owned())
        .or_insert_with(|| Value::String("PASS".to_owned()));
    map.entry("preflight_ms".to_owned())
        .or_insert_with(|| json!(duration_ms));
    options.params = Some(Value::Object(map).to_string());
}

fn run_preflight(options: &Options) -> Result<u64> {
    let raw_cmd = options.preflight.as_deref().unwrap_or("");
    let preflight_cmd = raw_cmd.trim();
    if preflight_cmd.is_empty() {
        return Err("JOB_PREFLIGHT_EMPTY".into());
    }
    let timeout_secs = options
        .preflight_timeout_secs
        .unwrap_or(DEFAULT_PREFLIGHT_TIMEOUT_SECS)
        .clamp(1, MAX_PREFLIGHT_TIMEOUT_SECS);
    let cwd = resolved_cwd(options);
    let seq = PREFLIGHT_SEQ.fetch_add(1, Ordering::Relaxed);
    let log_path = env::temp_dir().join(format!("loop-preflight-{}-{seq}.log", std::process::id()));
    let _guard = TempFileDrop(log_path.clone());
    let out_file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(&log_path)
        .map_err(|e| format!("JOB_PREFLIGHT_LOG_OPEN:{e}"))?;
    let _ = fs::set_permissions(&log_path, fs::Permissions::from_mode(0o600));
    let err_file = out_file
        .try_clone()
        .map_err(|e| format!("JOB_PREFLIGHT_LOG_CLONE:{e}"))?;

    let mut cmd = Command::new("/bin/sh");
    cmd.args(["-c", preflight_cmd])
        .current_dir(&cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::from(out_file))
        .stderr(Stdio::from(err_file))
        .env("LOOP_PREFLIGHT", "1")
        .process_group(0);
    if options.is_experiment {
        cmd.env("LOOP_EXP_MODE", "1");
    }
    let _ = apply_workspace_runtime_env(&mut cmd, &cwd);

    let started = Instant::now();
    let deadline = started + Duration::from_secs(timeout_secs);
    let mut child = cmd
        .spawn()
        .map_err(|e| format!("JOB_PREFLIGHT_SPAWN_FAILED:{e}"))?;
    let pid = child.id() as i64;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) => {
                if Instant::now() >= deadline {
                    jobs::terminate_job(Some(pid), Some(pid));
                    let _ = child.wait();
                    let tail = read_bounded_utf8_tail(&log_path, MAX_PREFLIGHT_OUTPUT_BYTES);
                    eprintln!("[loop-preflight] TIMEOUT after {timeout_secs}s: {preflight_cmd}");
                    if !tail.is_empty() {
                        eprintln!("{tail}");
                    }
                    return Err(format!("JOB_PREFLIGHT_TIMEOUT:{timeout_secs}s"));
                }
                std::thread::sleep(Duration::from_millis(25));
            }
            Err(e) => {
                jobs::terminate_job(Some(pid), Some(pid));
                let _ = child.wait();
                return Err(format!("JOB_PREFLIGHT_WAIT_FAILED:{e}"));
            }
        }
    };
    let elapsed_ms = started.elapsed().as_millis() as u64;
    if !status.success() {
        let code = status.code().unwrap_or(-1);
        let tail = read_bounded_utf8_tail(&log_path, MAX_PREFLIGHT_OUTPUT_BYTES);
        eprintln!("[loop-preflight] FAILED (exit={code}, {elapsed_ms}ms): {preflight_cmd}");
        if !tail.is_empty() {
            eprintln!("{tail}");
        }
        return Err(format!("JOB_PREFLIGHT_FAILED:exit={code}"));
    }
    eprintln!("[loop-preflight] PASS ({elapsed_ms}ms)");
    Ok(elapsed_ms)
}

fn command_for(options: &Options, job_ref: &str) -> Result<Command> {
    let program = options
        .command
        .first()
        .ok_or_else(|| "JOB_COMMAND_REQUIRED".to_owned())?;
    let cwd = resolved_cwd(options);
    let (search_path, _) = workspace_child_path(&cwd);
    let resolved_prog = resolve_program_in_path(program, &search_path);
    let mut command = Command::new(resolved_prog);
    command.args(&options.command[1..]);
    let _ = apply_workspace_runtime_env(&mut command, &cwd);
    command.env("LOOP_JOB_REF", job_ref);
    if options.is_experiment {
        command.env("LOOP_EXP_MODE", "1");
    }
    if let Some(path) = &options.progress_file {
        command.env("LOOP_EXP_PROGRESS_FILE", path);
    }
    if let Some(path) = &options.metrics_file {
        command.env("LOOP_EXP_METRICS_FILE", path);
    }
    if let Some(cwd) = &options.cwd {
        command.current_dir(cwd);
    }
    // A dedicated process group lets cancellation signal the whole tree.
    command.process_group(0);
    Ok(command)
}

fn supervise(options: Options) -> Result<i32> {
    let job_ref = options
        .job
        .clone()
        .ok_or_else(|| "JOB_REF_REQUIRED".to_owned())?;
    let store = open_store(&options)?;
    let (task_ref, exec_ref) = resolve_turn_refs(&store, &options)?;
    let log_path = options
        .log
        .clone()
        .unwrap_or_else(|| jobs::default_log_path(&job_ref));
    // Detach from the agent's session so a tmux teardown cannot take the
    // supervisor (and the job it owns) with it.
    let _ = rustix::process::setsid();
    let reg = registration(
        &options,
        &job_ref,
        &task_ref,
        exec_ref.as_deref(),
        Some(std::process::id() as i64),
        Some(std::process::id() as i64),
        model::JOB_STARTING,
        Some(&log_path),
    );
    store.register_job(&reg)?;
    record_experiment_start(&store, &reg, &options);
    jobs::ensure_parent(&log_path)?;
    let file = OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_path)
        .map_err(|_| "JOB_LOG_UNAVAILABLE".to_owned())?;
    let stderr = file
        .try_clone()
        .map_err(|_| "JOB_LOG_UNAVAILABLE".to_owned())?;
    let mut command = command_for(&options, &job_ref)?;
    command
        .stdout(Stdio::from(file))
        .stderr(Stdio::from(stderr));
    let mut child = command.spawn().map_err(|_| "JOB_SPAWN_FAILED".to_owned())?;
    let pid = child.id() as i64;
    store.update_job_telemetry(
        &job_ref,
        Some(pid),
        Some(pid),
        Some(model::JOB_RUNNING),
        None,
        None,
        None,
        None,
    )?;

    loop {
        flush_telemetry_files(&store, &options, &job_ref);
        match child.try_wait() {
            Ok(Some(status)) => {
                flush_telemetry_files(&store, &options, &job_ref);
                let code = status.code().unwrap_or(-1);
                let state = if status.success() {
                    model::JOB_COMPLETED
                } else {
                    model::JOB_FAILED
                };
                store.finish_job(&job_ref, state, Some(code as i64))?;
                return Ok(0);
            }
            Ok(None) => std::thread::sleep(PIPED_POLL),
            Err(_) => {
                flush_telemetry_files(&store, &options, &job_ref);
                store.finish_job(&job_ref, model::JOB_FAILED, Some(-1))?;
                return Ok(0);
            }
        }
    }
}

fn status(options: &Options) -> Result<i32> {
    let store = open_store(options)?;
    let (task_ref, _) = resolve_turn_refs(&store, options)?;
    let task = store
        .get_task(&task_ref)?
        .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
    let task_jobs = store.list_jobs_for_task(&task_ref)?;
    let observed_at = model::now();
    println!(
        "{}",
        json!({
            "task_ref": task.task_ref,
            "state": task.state,
            "stage": task.stage,
            "jobs": jobs::jobs_json(&task_jobs, &observed_at),
        })
    );
    Ok(0)
}

fn update(options: &Options) -> Result<i32> {
    let job_ref = options
        .job
        .clone()
        .or_else(|| {
            env::var("LOOP_JOB_REF")
                .ok()
                .map(|v| v.trim().to_owned())
                .filter(|v| !v.is_empty())
        })
        .ok_or_else(|| "JOB_REF_REQUIRED".to_owned())?;
    let store = open_store(options)?;
    if store.get_job(&job_ref)?.is_none() {
        return Err("JOB_NOT_FOUND".into());
    }
    let progress = options.progress.as_deref().map(validate_json).transpose()?;
    let metrics = options.metrics.as_deref().map(validate_json).transpose()?;
    store.update_job_telemetry(
        &job_ref,
        None,
        None,
        None,
        None,
        None,
        progress.as_deref(),
        metrics.as_deref(),
    )?;
    if metrics.is_some() {
        let _ = store.sync_experiment_from_job(&job_ref);
    }
    println!("{}", json!({"job_ref": job_ref, "updated": true}));
    Ok(0)
}

fn validate_json(value: &str) -> Result<String> {
    let parsed: Value = serde_json::from_str(value).map_err(|_| "JOB_JSON_INVALID".to_owned())?;
    Ok(parsed.to_string())
}

fn cancel(options: &Options) -> Result<i32> {
    let job_ref = options
        .job
        .clone()
        .ok_or_else(|| "JOB_REF_REQUIRED".to_owned())?;
    let store = open_store(options)?;
    let job = store
        .get_job(&job_ref)?
        .ok_or_else(|| "JOB_NOT_FOUND".to_owned())?;
    if model::job_terminal(&job.state) {
        println!(
            "{}",
            json!({"job_ref": job_ref, "state": job.state, "cancelled": false})
        );
        return Ok(0);
    }
    jobs::terminate_job(job.pid, job.pgid);
    // The supervisor may observe the signal exit and write `FAILED` first; an
    // explicit cancel must own the final state.
    store.cancel_job(&job_ref)?;
    println!(
        "{}",
        json!({"job_ref": job_ref, "state": model::JOB_CANCELLED, "cancelled": true})
    );
    Ok(0)
}

fn print_exp_usage() {
    println!(
        "\
loop-exp — run, query, compare & annotate strategy experiments

Usage:
  loop-exp run [--name <name>] [--tag <tag>] [--hypothesis <text>] [--params <json|@file>]
               [--preflight <cmd|@file>] [--preflight-timeout <sec>]
               [--progress-file <path>] [--metrics-file <path>] [--detach] -- <cmd> [args...]
  loop-exp list [--workspace <substr>] [--tag <tag>] [--verdict <v>]
                [--task <ref>] [--sort <metric>] [--limit <n>] [--db <path>] [--json]
  loop-exp show <exp_ref|job_ref> [--db <path>] [--json]
  loop-exp compare <exp_a> <exp_b> [--db <path>] [--json]
  loop-exp note <exp_ref|job_ref> [--verdict <EXPLORE|PASS|MARGINAL|NO_GO>]
                [--note <text>] [--tag <tag>] [--hypothesis <text>] [--db <path>] [--json]

Notes:
  loop-exp run automatically marks kind=experiment, captures git provenance, and exports
  LOOP_EXP_MODE=1, LOOP_EXP_PROGRESS_FILE, and LOOP_EXP_METRICS_FILE to the child process."
    );
}

fn parse_exp(args: Vec<String>) -> Result<ExpOptions> {
    let mut iter = args.into_iter();
    let Some(sub) = iter.next() else {
        return Ok(ExpOptions {
            subcommand: "help".into(),
            ..Default::default()
        });
    };
    if matches!(sub.as_str(), "--help" | "-h" | "help") {
        return Ok(ExpOptions {
            subcommand: "help".into(),
            ..Default::default()
        });
    }
    let mut opts = ExpOptions {
        subcommand: sub,
        ..Default::default()
    };
    while let Some(arg) = iter.next() {
        let mut next = |name: &str| -> Result<String> {
            iter.next()
                .ok_or_else(|| format!("EXP_ARGUMENT_MISSING:{name}"))
        };
        match arg.as_str() {
            "--db" => opts.db = Some(PathBuf::from(next("--db")?)),
            "--workspace" => opts.workspace = Some(next("--workspace")?),
            "--tag" => opts.tag = Some(next("--tag")?),
            "--verdict" => opts.verdict = Some(next("--verdict")?),
            "--task" => opts.task = Some(next("--task")?),
            "--sort" => opts.sort = Some(next("--sort")?),
            "--limit" => {
                let raw = next("--limit")?;
                opts.limit = raw
                    .parse::<usize>()
                    .map_err(|_| format!("EXP_LIMIT_INVALID:{raw}"))?;
            }
            "--note" => opts.note = Some(next("--note")?),
            "--hypothesis" => opts.hypothesis = Some(next("--hypothesis")?),
            "--json" => opts.json = true,
            "--help" | "-h" => {
                opts.subcommand = "help".into();
                return Ok(opts);
            }
            other if other.starts_with("--") => {
                return Err(format!("EXP_ARGUMENT_UNKNOWN:{other}"));
            }
            other => opts.positional.push(other.to_owned()),
        }
    }
    Ok(opts)
}

fn open_exp_store(db: Option<&PathBuf>) -> Result<Store> {
    let path = if let Some(path) = db {
        path.clone()
    } else if let Ok(value) = env::var("LOOP_ENGINE_DB")
        && !value.trim().is_empty()
    {
        PathBuf::from(value)
    } else {
        config::data_dir()?.join("engine.sqlite3")
    };
    Store::open(&path)
}

fn run_exp(args: Vec<String>) -> Result<i32> {
    if args.first().map(String::as_str) == Some("run") {
        let rest: Vec<String> = args.into_iter().skip(1).collect();
        if rest.is_empty()
            || matches!(
                rest.first().map(String::as_str),
                Some("--help" | "-h" | "help")
            )
        {
            print_exp_usage();
            return Ok(0);
        }
        let mut options = parse(rest)?;
        options.is_experiment = true;
        return run_foreground_or_detach(options);
    }
    let opts = parse_exp(args)?;
    if opts.subcommand == "help" {
        print_exp_usage();
        return Ok(0);
    }
    let store = open_exp_store(opts.db.as_ref())?;
    match opts.subcommand.as_str() {
        "list" => {
            let rows = store.list_experiments(&ExperimentFilter {
                workspace: opts.workspace.clone(),
                strategy_tag: opts.tag.clone(),
                verdict: opts.verdict.clone(),
                task_ref: opts.task.clone(),
                sort_metric: opts.sort.clone(),
                limit: opts.limit,
            })?;
            if opts.json {
                let arr = Value::Array(rows.iter().map(experiments::experiment_json).collect());
                println!("{}", serde_json::to_string_pretty(&arr).unwrap_or_default());
            } else {
                print!(
                    "{}",
                    experiments::render_list_markdown(&rows, opts.sort.as_deref())
                );
            }
            Ok(0)
        }
        "show" => {
            let reference = opts
                .positional
                .first()
                .ok_or_else(|| "EXP_REF_REQUIRED".to_owned())?;
            let row = store
                .get_experiment(reference)?
                .ok_or_else(|| "EXPERIMENT_NOT_FOUND".to_owned())?;
            let gates = experiments::evaluate_gates(&row);
            let champion = store
                .latest_champion(
                    &row.workspace,
                    row.strategy_tag.as_deref(),
                    Some(&row.exp_ref),
                )
                .ok()
                .flatten();
            if opts.json {
                let mut val = experiments::experiment_json(&row);
                if let Some(obj) = val.as_object_mut() {
                    if let Some(report) = gates.as_ref() {
                        obj.insert("gates".into(), report.to_json());
                    }
                    if let Some(champ) = champion.as_ref()
                        && let Some(delta) = experiments::champion_delta_json(&row, champ)
                    {
                        obj.insert("vs_champion".into(), delta);
                    }
                }
                println!("{}", serde_json::to_string_pretty(&val).unwrap_or_default());
            } else {
                let git = match (
                    row.git_sha.as_deref(),
                    row.git_branch.as_deref(),
                    row.git_dirty,
                ) {
                    (Some(sha), Some(br), Some(true)) => format!("{sha} ({br}, dirty)"),
                    (Some(sha), Some(br), _) => format!("{sha} ({br})"),
                    (Some(sha), None, Some(true)) => format!("{sha} (dirty)"),
                    (Some(sha), None, _) => sha.to_owned(),
                    _ => "-".to_owned(),
                };
                println!("exp_ref:     {}", row.exp_ref);
                println!("job_ref:     {}", row.job_ref);
                println!("task_ref:    {}", row.task_ref);
                println!("project:     {} ({})", row.project, row.workspace);
                println!("name:        {}", row.name);
                println!(
                    "tag:         {}",
                    row.strategy_tag.as_deref().unwrap_or("-")
                );
                println!("git:         {git}");
                println!(
                    "state:       {} (exit={})",
                    row.state,
                    row.exit_code
                        .map(|c| c.to_string())
                        .unwrap_or_else(|| "-".into())
                );
                println!(
                    "duration:    {}",
                    row.duration_seconds
                        .map(|s| format!("{s}s"))
                        .unwrap_or_else(|| "-".into())
                );
                println!("verdict:     {}", row.verdict);
                if let Some(h) = row.hypothesis.as_deref() {
                    println!("hypothesis:  {h}");
                }
                if let Some(n) = row.verdict_note.as_deref() {
                    println!("note:        {n}");
                }
                if let Some(p) = row.params_json.as_deref() {
                    println!("params:      {p}");
                }
                if let Some(m) = row.metrics_json.as_deref() {
                    println!("metrics:     {m}");
                }
                if let Some(report) = gates.as_ref() {
                    println!("{}", report.summary_line());
                }
                if let Some(champ) = champion.as_ref()
                    && let Some(delta_line) = experiments::champion_delta_line(&row, champ)
                {
                    println!("{delta_line}");
                }
                if let Some(a) = row.artifacts_json.as_deref() {
                    println!("artifacts:   {a}");
                }
            }
            Ok(0)
        }
        "compare" => {
            let ref_a = opts
                .positional
                .first()
                .ok_or_else(|| "EXP_COMPARE_REQUIRES_TWO_REFS".to_owned())?;
            let ref_b = opts
                .positional
                .get(1)
                .ok_or_else(|| "EXP_COMPARE_REQUIRES_TWO_REFS".to_owned())?;
            let a = store
                .get_experiment(ref_a)?
                .ok_or_else(|| format!("EXPERIMENT_NOT_FOUND:{ref_a}"))?;
            let b = store
                .get_experiment(ref_b)?
                .ok_or_else(|| format!("EXPERIMENT_NOT_FOUND:{ref_b}"))?;
            if opts.json {
                let val = experiments::compare_json(&a, &b);
                println!("{}", serde_json::to_string_pretty(&val).unwrap_or_default());
            } else {
                print!("{}", experiments::render_compare_markdown(&a, &b));
            }
            Ok(0)
        }
        "note" => {
            let reference = opts
                .positional
                .first()
                .ok_or_else(|| "EXP_REF_REQUIRED".to_owned())?;
            if opts.verdict.is_none()
                && opts.note.is_none()
                && opts.tag.is_none()
                && opts.hypothesis.is_none()
            {
                return Err("EXP_NOTE_FIELDS_REQUIRED".into());
            }
            let updated = store.annotate_experiment(
                reference,
                opts.verdict.as_deref(),
                opts.note.as_deref(),
                opts.tag.as_deref(),
                opts.hypothesis.as_deref(),
            )?;
            println!(
                "{}",
                json!({
                    "exp_ref": updated.exp_ref,
                    "job_ref": updated.job_ref,
                    "verdict": updated.verdict,
                    "verdict_note": updated.verdict_note,
                    "strategy_tag": updated.strategy_tag,
                    "hypothesis": updated.hypothesis,
                })
            );
            Ok(0)
        }
        other => Err(format!("EXP_UNKNOWN_SUBCOMMAND:{other}")),
    }
}

fn print_campaign_usage() {
    println!(
        "\
loop-job campaign — opt-in multi-round autonomous research campaigns

Usage:
  loop-job campaign start --workspace <dir> --goal <text> [options]
  loop-job campaign list [--state <state>] [--workspace <substr>] [--limit <n>] [--db <path>] [--json]
  loop-job campaign show <campaign_ref> [--db <path>] [--json]
  loop-job campaign reconcile <campaign_ref> [--db <path>] [--json]
  loop-job campaign approve <campaign_ref> [--note <text>] [--db <path>] [--json]
  loop-job campaign reject <campaign_ref> [--note <text>] [--continue] [--db <path>] [--json]
  loop-job campaign cancel <campaign_ref> [--keep-worktrees] [--db <path>] [--json]

start options:
  --workspace <dir>            target git repository / workspace
  --goal <text>                research objective
  --title <title>              optional display title
  --tag <tag>                  optional strategy tag
  --provider <claude|agy|pi>   researcher provider (default: claude)
  --model <model>              optional researcher model
  --critic-provider <p>        optional independent Critic provider (default: researcher provider)
  --critic-model <model>       optional independent Critic model
  --mode <tmux|stdio>          execution mode (default: tmux)
  --max-rounds <n>             round hard cap (default: 6)
  --max-wall-time <seconds>    wall-time hard cap (default: 14400)
  --max-no-improve <n>         consecutive no-improve streak cap (default: 3)
  --primary-metric <key>       metric key tracked for improvement (e.g. net_bp)
  --funnel <json|@file>        staged funnel config JSON array
  --db <path>                  engine database (default: LOOP_ENGINE_DB)
  --json                       output structured JSON"
    );
}

fn parse_campaign(args: Vec<String>) -> Result<CampaignOptions> {
    let mut iter = args.into_iter();
    let Some(sub) = iter.next() else {
        return Ok(CampaignOptions {
            subcommand: "help".into(),
            ..Default::default()
        });
    };
    if matches!(sub.as_str(), "--help" | "-h" | "help") {
        return Ok(CampaignOptions {
            subcommand: "help".into(),
            ..Default::default()
        });
    }
    let mut opts = CampaignOptions {
        subcommand: sub,
        ..Default::default()
    };
    while let Some(arg) = iter.next() {
        let mut next = |name: &str| -> Result<String> {
            iter.next()
                .ok_or_else(|| format!("CAMPAIGN_ARGUMENT_MISSING:{name}"))
        };
        match arg.as_str() {
            "--db" => opts.db = Some(PathBuf::from(next("--db")?)),
            "--workspace" => opts.workspace = Some(next("--workspace")?),
            "--title" => opts.title = Some(next("--title")?),
            "--goal" => opts.goal = Some(next("--goal")?),
            "--tag" => opts.tag = Some(next("--tag")?),
            "--provider" => opts.provider = Some(next("--provider")?),
            "--model" => opts.model = Some(next("--model")?),
            "--critic-provider" => opts.critic_provider = Some(next("--critic-provider")?),
            "--critic-model" => opts.critic_model = Some(next("--critic-model")?),
            "--mode" => opts.mode = Some(next("--mode")?),
            "--max-rounds" => {
                let raw = next("--max-rounds")?;
                opts.max_rounds = Some(
                    raw.parse::<i64>()
                        .map_err(|_| format!("CAMPAIGN_INT_INVALID:{raw}"))?,
                );
            }
            "--max-wall-time" => {
                let raw = next("--max-wall-time")?;
                opts.max_wall_time = Some(
                    raw.parse::<i64>()
                        .map_err(|_| format!("CAMPAIGN_INT_INVALID:{raw}"))?,
                );
            }
            "--max-no-improve" => {
                let raw = next("--max-no-improve")?;
                opts.max_no_improve = Some(
                    raw.parse::<i64>()
                        .map_err(|_| format!("CAMPAIGN_INT_INVALID:{raw}"))?,
                );
            }
            "--primary-metric" => opts.primary_metric = Some(next("--primary-metric")?),
            "--funnel" => opts.funnel = Some(read_inline(&next("--funnel")?)?),
            "--state" => opts.state = Some(next("--state")?),
            "--note" => opts.note = Some(next("--note")?),
            "--continue" => opts.continue_research = true,
            "--keep-worktrees" => opts.keep_worktrees = true,
            "--limit" => {
                let raw = next("--limit")?;
                opts.limit = raw
                    .parse::<usize>()
                    .map_err(|_| format!("CAMPAIGN_LIMIT_INVALID:{raw}"))?;
            }
            "--json" => opts.json = true,
            "--help" | "-h" => {
                opts.subcommand = "help".into();
                return Ok(opts);
            }
            other if other.starts_with("--") => {
                return Err(format!("CAMPAIGN_ARGUMENT_UNKNOWN:{other}"));
            }
            other => opts.positional.push(other.to_owned()),
        }
    }
    Ok(opts)
}

fn run_campaign(args: Vec<String>) -> Result<i32> {
    let opts = parse_campaign(args)?;
    if opts.subcommand == "help" {
        print_campaign_usage();
        return Ok(0);
    }
    let store = open_exp_store(opts.db.as_ref())?;
    match opts.subcommand.as_str() {
        "start" => {
            let workspace = opts
                .workspace
                .or_else(|| env::current_dir().ok().map(|p| p.display().to_string()))
                .ok_or_else(|| "CAMPAIGN_WORKSPACE_REQUIRED".to_owned())?;
            let goal = opts
                .goal
                .ok_or_else(|| "CAMPAIGN_GOAL_REQUIRED".to_owned())?;
            let req = CampaignCreate {
                workspace,
                title: opts.title,
                goal,
                strategy_tag: opts.tag,
                provider: opts.provider.unwrap_or_else(|| "claude".into()),
                model: opts.model,
                critic_provider: opts.critic_provider,
                critic_model: opts.critic_model,
                execution_mode: opts.mode.or_else(|| Some("tmux".into())),
                max_rounds: opts.max_rounds.unwrap_or(6),
                max_wall_time_s: opts.max_wall_time.unwrap_or(14_400),
                max_no_improve_streak: opts.max_no_improve.unwrap_or(3),
                funnel_stages_json: opts.funnel,
                primary_metric: opts.primary_metric,
            };
            let (campaign, task) = campaigns::start_campaign(&store, req)?;
            if opts.json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&json!({
                        "campaign": campaigns::campaign_json(&campaign, &[]),
                        "initial_task_ref": task.task_ref,
                    }))
                    .unwrap_or_default()
                );
            } else {
                println!("campaign_ref:     {}", campaign.campaign_ref);
                println!("state:            {}", campaign.state);
                println!("workspace:        {}", campaign.workspace);
                println!("initial_task_ref: {}", task.task_ref);
                println!(
                    "budget:           max_rounds={}, max_wall_time_s={}, max_no_improve={}",
                    campaign.max_rounds, campaign.max_wall_time_s, campaign.max_no_improve_streak
                );
            }
            Ok(0)
        }
        "list" => {
            let rows = store.list_campaigns(&CampaignFilter {
                state: opts.state,
                workspace: opts.workspace,
                limit: opts.limit,
            })?;
            if opts.json {
                let arr = Value::Array(
                    rows.iter()
                        .map(|r| campaigns::campaign_json(r, &[]))
                        .collect(),
                );
                println!("{}", serde_json::to_string_pretty(&arr).unwrap_or_default());
            } else {
                print!("{}", campaigns::render_list_markdown(&rows));
            }
            Ok(0)
        }
        "show" => {
            let reference = opts
                .positional
                .first()
                .ok_or_else(|| "CAMPAIGN_REF_REQUIRED".to_owned())?;
            let row = store
                .get_campaign(reference)?
                .ok_or_else(|| "CAMPAIGN_NOT_FOUND".to_owned())?;
            let rounds = store.list_campaign_rounds(&row.campaign_ref)?;
            if opts.json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&campaigns::campaign_json(&row, &rounds))
                        .unwrap_or_default()
                );
            } else {
                println!("campaign_ref:  {}", row.campaign_ref);
                println!("title:         {}", row.title);
                println!("state:         {}", row.state);
                println!("project:       {} ({})", row.project, row.workspace);
                println!(
                    "round/stage:   {}/{} (stage {})",
                    row.current_round, row.max_rounds, row.current_stage
                );
                println!(
                    "streak:        {}/{}",
                    row.no_improve_streak, row.max_no_improve_streak
                );
                if let Some(m) = row.best_metric {
                    println!(
                        "best_metric:   {:.4} ({})",
                        m,
                        row.primary_metric.as_deref().unwrap_or("metric")
                    );
                }
                if let Some(reason) = row.stop_reason.as_deref() {
                    println!("stop_reason:   {reason}");
                }
                println!("rounds:        {}", rounds.len());
                for r in &rounds {
                    println!(
                        "  - R{} S{} [{}] task={} action={} metric={} worktree={}",
                        r.round_num,
                        r.stage,
                        r.role,
                        r.task_ref,
                        r.decision_action.as_deref().unwrap_or("-"),
                        r.metric_value
                            .map(|v| format!("{v:.4}"))
                            .unwrap_or_else(|| "-".into()),
                        r.worktree_path.as_deref().unwrap_or("-")
                    );
                }
            }
            Ok(0)
        }
        "approve" => {
            let reference = opts
                .positional
                .first()
                .ok_or_else(|| "CAMPAIGN_REF_REQUIRED".to_owned())?;
            let updated = campaigns::approve_campaign(&store, reference, opts.note.as_deref())?;
            println!(
                "{}",
                serde_json::to_string_pretty(&campaigns::campaign_json(&updated, &[]))
                    .unwrap_or_default()
            );
            Ok(0)
        }
        "reject" => {
            let reference = opts
                .positional
                .first()
                .ok_or_else(|| "CAMPAIGN_REF_REQUIRED".to_owned())?;
            let updated = campaigns::reject_campaign(
                &store,
                reference,
                opts.note.as_deref(),
                opts.continue_research,
            )?;
            println!(
                "{}",
                serde_json::to_string_pretty(&campaigns::campaign_json(&updated, &[]))
                    .unwrap_or_default()
            );
            Ok(0)
        }
        "reconcile" => {
            let reference = opts
                .positional
                .first()
                .ok_or_else(|| "CAMPAIGN_REF_REQUIRED".to_owned())?;
            let updated = campaigns::reconcile_campaign(&store, reference)?;
            let rounds = store.list_campaign_rounds(&updated.campaign_ref)?;
            println!(
                "{}",
                serde_json::to_string_pretty(&campaigns::campaign_json(&updated, &rounds))
                    .unwrap_or_default()
            );
            Ok(0)
        }
        "cancel" => {
            let reference = opts
                .positional
                .first()
                .ok_or_else(|| "CAMPAIGN_REF_REQUIRED".to_owned())?;
            let updated = campaigns::cancel_campaign(&store, reference, !opts.keep_worktrees)?;
            println!(
                "{}",
                serde_json::to_string_pretty(&campaigns::campaign_json(&updated, &[]))
                    .unwrap_or_default()
            );
            Ok(0)
        }
        other => Err(format!("CAMPAIGN_UNKNOWN_SUBCOMMAND:{other}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parser_splits_flags_and_command() {
        let options = parse(
            [
                "--task",
                "tsk_1",
                "--detach",
                "--name",
                "train",
                "--tag",
                "leadmm",
                "--hypothesis",
                "toxshield halt",
                "--",
                "python",
                "train.py",
                "--epochs",
                "2",
            ]
            .into_iter()
            .map(str::to_owned)
            .collect(),
        )
        .unwrap();
        assert_eq!(options.task.as_deref(), Some("tsk_1"));
        assert!(options.detach);
        assert_eq!(options.name.as_deref(), Some("train"));
        assert_eq!(options.tag.as_deref(), Some("leadmm"));
        assert_eq!(options.hypothesis.as_deref(), Some("toxshield halt"));
        assert_eq!(options.command, ["python", "train.py", "--epochs", "2"]);
    }

    #[test]
    fn parser_accepts_bare_command_start() {
        let options = parse(["sleep", "30"].into_iter().map(str::to_owned).collect()).unwrap();
        assert_eq!(options.command, ["sleep", "30"]);
    }

    #[test]
    fn parser_reads_params_from_file() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("params.json");
        fs::write(&path, r#"{"lr":0.1}"#).unwrap();
        let options = parse(
            ["--params", &format!("@{}", path.display())]
                .into_iter()
                .map(str::to_owned)
                .collect(),
        )
        .unwrap();
        assert_eq!(options.params.as_deref(), Some(r#"{"lr":0.1}"#));
    }

    #[test]
    fn exp_parser_handles_list_compare_and_note() {
        let list = parse_exp(
            [
                "list",
                "--workspace",
                "orion",
                "--tag",
                "leadmm",
                "--sort",
                "net_bp",
                "--limit",
                "15",
                "--json",
            ]
            .into_iter()
            .map(str::to_owned)
            .collect(),
        )
        .unwrap();
        assert_eq!(list.subcommand, "list");
        assert_eq!(list.workspace.as_deref(), Some("orion"));
        assert_eq!(list.tag.as_deref(), Some("leadmm"));
        assert_eq!(list.sort.as_deref(), Some("net_bp"));
        assert_eq!(list.limit, 15);
        assert!(list.json);

        let cmp = parse_exp(
            ["compare", "exp_a", "exp_b"]
                .into_iter()
                .map(str::to_owned)
                .collect(),
        )
        .unwrap();
        assert_eq!(cmp.subcommand, "compare");
        assert_eq!(cmp.positional, ["exp_a", "exp_b"]);

        let note = parse_exp(
            [
                "note",
                "exp_a",
                "--verdict",
                "NO_GO",
                "--note",
                "2.5ms boot_p05 negative",
            ]
            .into_iter()
            .map(str::to_owned)
            .collect(),
        )
        .unwrap();
        assert_eq!(note.subcommand, "note");
        assert_eq!(note.verdict.as_deref(), Some("NO_GO"));
        assert_eq!(note.note.as_deref(), Some("2.5ms boot_p05 negative"));
    }

    #[test]
    fn campaign_parser_handles_start_approve_and_reject() {
        let start = parse_campaign(
            [
                "start",
                "--workspace",
                "/work/dev/orion-hft",
                "--goal",
                "Optimize LeadMM toxshield",
                "--tag",
                "leadmm",
                "--max-rounds",
                "8",
                "--max-no-improve",
                "3",
                "--primary-metric",
                "net_bp",
                "--critic-provider",
                "agy",
                "--json",
            ]
            .into_iter()
            .map(str::to_owned)
            .collect(),
        )
        .unwrap();
        assert_eq!(start.subcommand, "start");
        assert_eq!(start.workspace.as_deref(), Some("/work/dev/orion-hft"));
        assert_eq!(start.max_rounds, Some(8));
        assert_eq!(start.max_no_improve, Some(3));
        assert_eq!(start.primary_metric.as_deref(), Some("net_bp"));
        assert_eq!(start.critic_provider.as_deref(), Some("agy"));
        assert!(start.json);

        let reject = parse_campaign(
            [
                "reject",
                "cmp_abc12345",
                "--note",
                "stress B weak",
                "--continue",
            ]
            .into_iter()
            .map(str::to_owned)
            .collect(),
        )
        .unwrap();
        assert_eq!(reject.subcommand, "reject");
        assert_eq!(reject.positional, ["cmp_abc12345"]);
        assert_eq!(reject.note.as_deref(), Some("stress B weak"));
        assert!(reject.continue_research);

        let ins = parse_inspect_args(
            [
                "/hot/orion-data/canonical/manifest.json",
                "--max-depth",
                "4",
                "--sample-records",
                "8",
                "--no-sha256",
            ]
            .into_iter()
            .map(str::to_owned)
            .collect(),
        )
        .unwrap();
        assert_eq!(
            ins.path,
            PathBuf::from("/hot/orion-data/canonical/manifest.json")
        );
        assert_eq!(ins.max_depth, 4);
        assert_eq!(ins.sample_records, 8);
        assert_eq!(ins.compute_sha256, Some(false));
    }

    #[test]
    fn preflight_gate_passes_fails_fast_and_times_out_without_dirty_job_rows() {
        let dir = tempfile::tempdir().unwrap();
        let db_file = dir.path().join("engine.sqlite3");
        let store = Store::open(&db_file).unwrap();
        let task = store
            .submit(loop_decision_kernel::engine::store::SubmitRequest {
                provider: "agy".into(),
                workspace: dir.path().display().to_string(),
                prompt: "run 20-core sweep".into(),
                title: Some("Run sweep".into()),
                project: Some("orion-microfm".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap();

        // 1. Failing preflight aborts before registering any SQLite job or experiment row.
        let fail_opts = parse(
            [
                "--task",
                &task.task_ref,
                "--db",
                &db_file.display().to_string(),
                "--exp",
                "--name",
                "bad-sweep",
                "--preflight",
                "echo 'KeyError: ALGO' >&2; exit 2",
                "--",
                "/usr/bin/true",
            ]
            .into_iter()
            .map(str::to_owned)
            .collect(),
        )
        .unwrap();
        let err = run_foreground_or_detach(fail_opts).unwrap_err();
        assert_eq!(err, "JOB_PREFLIGHT_FAILED:exit=2");
        assert!(store.list_jobs_for_task(&task.task_ref).unwrap().is_empty());
        assert!(
            store
                .list_experiments(&ExperimentFilter {
                    task_ref: Some(task.task_ref.clone()),
                    limit: 10,
                    ..Default::default()
                })
                .unwrap()
                .is_empty()
        );

        // 2. Timeout kills process group and aborts cleanly without registering a job row.
        let timeout_opts = parse(
            [
                "--task",
                &task.task_ref,
                "--db",
                &db_file.display().to_string(),
                "--preflight",
                "sleep 10",
                "--preflight-timeout",
                "1",
                "--",
                "/usr/bin/true",
            ]
            .into_iter()
            .map(str::to_owned)
            .collect(),
        )
        .unwrap();
        let t_err = run_foreground_or_detach(timeout_opts).unwrap_err();
        assert_eq!(t_err, "JOB_PREFLIGHT_TIMEOUT:1s");
        assert!(store.list_jobs_for_task(&task.task_ref).unwrap().is_empty());

        // 3. Invalid timeout bounds rejected at parse time.
        assert!(parse(vec!["--preflight-timeout".into(), "0".into()]).is_err());
        assert!(parse(vec!["--preflight-timeout".into(), "601".into()]).is_err());

        // 4. Passing preflight executes main job and records preflight_status="PASS" in params_json.
        let marker = dir.path().join("preflight.ok");
        let pass_opts = parse(
            [
                "--task",
                &task.task_ref,
                "--db",
                &db_file.display().to_string(),
                "--exp",
                "--name",
                "good-sweep",
                "--preflight",
                &format!(
                    "test \"$LOOP_PREFLIGHT\" = 1 && printf ok > '{}'",
                    marker.display()
                ),
                "--",
                "/usr/bin/true",
            ]
            .into_iter()
            .map(str::to_owned)
            .collect(),
        )
        .unwrap();
        let exit_code = run_foreground_or_detach(pass_opts).unwrap();
        assert_eq!(exit_code, 0);
        assert!(marker.is_file());
        let jobs_after = store.list_jobs_for_task(&task.task_ref).unwrap();
        assert_eq!(jobs_after.len(), 1);
        assert_eq!(jobs_after[0].state, model::JOB_COMPLETED);
        let params: Value =
            serde_json::from_str(jobs_after[0].params_json.as_deref().unwrap()).unwrap();
        assert_eq!(params["preflight_status"], "PASS");
    }
}
