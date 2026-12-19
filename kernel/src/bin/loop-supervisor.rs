//! Lightweight CLI driver for the Loop two-tier Supervisor Harness, JEV router,
//! and cross-host shared memory store.
//!
//! Usage:
//!   loop-supervisor usage
//!   loop-supervisor route [--workspace <dir>] [--project <name>] [--host <name>] "<prompt>"
//!   loop-supervisor escalate --provider <claude|agy> [--model <m>] [--effort <e>] [--failures <n>] [--broad] [<error>]
//!   loop-supervisor memory-read [--project <name>] [--bucket <decisions|research>] [--limit <n>] [--include-deleted] [--include-invalidated] [<query>]
//!   loop-supervisor memory-write [--project <name>] [--bucket <decisions|research>] [--host <name>] [--task <tsk>] [--peer <alias>] [--no-sync] "<text>"
//!   loop-supervisor memory-edit --id <id> [--host <name>] [--peer <alias>] [--no-sync] "<text>"
//!   loop-supervisor memory-delete [--id] <id> [--peer <alias>] [--no-sync]
//!   loop-supervisor memory-invalidate [--id] <id> [--by <reason>] [--peer <alias>] [--no-sync]
//!   loop-supervisor memory-restore [--id] <id> [--peer <alias>] [--no-sync]
//!   loop-supervisor memory-prompt-preview [--project <name>] [--max-chars <n>] [<query>]
//!   loop-supervisor memory-sync [--peer <alias>]
//!   loop-supervisor memory-merge-stdin
//!   loop-supervisor memory-backfill [--days <n>] [--limit <n>] [--project <name>] [--host <name>] [--db <path>] [--dry-run] [--peer <alias>] [--no-sync]
//!   loop-supervisor memory-consolidate [--project <name|global>] [--host <name>] [--dry-run] [--peer <alias>] [--no-sync]
//!   loop-supervisor memory-learn [--capsule <id>] [--workspace <dir>] [--url <https://...>] [--file <path>] [--peer <alias>] [--no-sync] ["<text>"]
//!   loop-supervisor memory-skill-delete --capsule <id> --skill <skill_id> [--peer <alias>] [--no-sync]
//!   loop-supervisor source <list|add|remove|toggle> --capsule <id> [--kind <arxiv|github_commits|atom_rss>] [--label <name>] [--target <url_or_query>] [--id <source_id>] [--max-items <n>] [--enabled|--disabled] [--peer <alias>] [--no-sync]
//!   loop-supervisor triage "<waiting_prompt>"
//!   loop-supervisor run [--cwd <dir>] "<local_task_prompt>"
//!   loop-supervisor supervise [--cwd <dir>] "<waiting_prompt>"

use loop_decision_kernel::engine::{capsules, memory};
use loop_decision_kernel::engine::shell_exec::{Manager as ShellExecManager, default_child_path};
use loop_decision_kernel::engine::supervisor::router::{EscalationRequest, RouteRequest};
use loop_decision_kernel::engine::supervisor::{SupervisorConfig, SupervisorHarness};
use serde_json::json;
use std::io::Read;
use std::sync::Arc;

fn main() {
    if let Err(err) = run() {
        eprintln!("loop-supervisor error: {err}");
        std::process::exit(1);
    }
}

fn run() -> Result<(), String> {
    let mut args = std::env::args().skip(1);
    let Some(cmd) = args.next() else {
        return Err(
            "USAGE: loop-supervisor <usage|route|escalate|memory-read|memory-write|memory-edit|memory-delete|memory-invalidate|memory-restore|memory-prompt-preview|memory-sync|memory-merge-stdin|memory-backfill|memory-consolidate|memory-learn|memory-skill-delete|source|triage|run|supervise> [options] <text>".to_owned(),
        );
    };

    let mut cwd = std::env::current_dir()
        .map(|p| p.display().to_string())
        .unwrap_or_else(|_| ".".to_owned());
    let mut workspace: Option<String> = None;
    let mut project: Option<String> = None;
    let mut host: Option<String> = None;
    let mut provider: Option<String> = None;
    let mut model: Option<String> = None;
    let mut effort: Option<String> = None;
    let mut failures: u32 = 1;
    let mut broad = false;
    let mut bucket: Option<String> = None;
    let mut task_ref: Option<String> = None;
    let mut entry_id: Option<String> = None;
    let mut limit: Option<usize> = None;
    let mut days: u32 = memory::DEFAULT_BACKFILL_DAYS;
    let mut db_path: Option<std::path::PathBuf> = None;
    let mut dry_run = false;
    let mut max_chars: Option<usize> = None;
    let mut include_deleted = false;
    let mut include_invalidated = false;
    let mut superseded_by: Option<String> = None;
    let mut peer: Option<String> = None;
    let mut no_sync = false;
    let mut capsule_id: Option<String> = None;
    let mut url: Option<String> = None;
    let mut file_path: Option<std::path::PathBuf> = None;
    let mut skill_id: Option<String> = None;
    let mut source_kind: Option<String> = None;
    let mut source_label: Option<String> = None;
    let mut source_target: Option<String> = None;
    let mut source_max_items: Option<usize> = None;
    let mut source_enabled: Option<bool> = None;
    let mut rest = Vec::new();

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--cwd" => cwd = next_val(&mut args, "MISSING_CWD_VALUE")?,
            "--workspace" => workspace = Some(next_val(&mut args, "MISSING_WORKSPACE_VALUE")?),
            "--project" => project = Some(next_val(&mut args, "MISSING_PROJECT_VALUE")?),
            "--host" => host = Some(next_val(&mut args, "MISSING_HOST_VALUE")?),
            "--provider" => provider = Some(next_val(&mut args, "MISSING_PROVIDER_VALUE")?),
            "--model" => model = Some(next_val(&mut args, "MISSING_MODEL_VALUE")?),
            "--effort" => effort = Some(next_val(&mut args, "MISSING_EFFORT_VALUE")?),
            "--failures" => {
                failures = next_val(&mut args, "MISSING_FAILURES_VALUE")?
                    .parse::<u32>()
                    .map_err(|_| "INVALID_FAILURES_VALUE".to_owned())?;
            }
            "--broad" => broad = true,
            "--bucket" => bucket = Some(next_val(&mut args, "MISSING_BUCKET_VALUE")?),
            "--task" => task_ref = Some(next_val(&mut args, "MISSING_TASK_VALUE")?),
            "--id" => entry_id = Some(next_val(&mut args, "MISSING_ID_VALUE")?),
            "--limit" => {
                limit = Some(
                    next_val(&mut args, "MISSING_LIMIT_VALUE")?
                        .parse::<usize>()
                        .map_err(|_| "INVALID_LIMIT_VALUE".to_owned())?,
                );
            }
            "--days" => {
                days = next_val(&mut args, "MISSING_DAYS_VALUE")?
                    .parse::<u32>()
                    .map_err(|_| "INVALID_DAYS_VALUE".to_owned())?;
            }
            "--db" => {
                db_path = Some(std::path::PathBuf::from(next_val(
                    &mut args,
                    "MISSING_DB_VALUE",
                )?));
            }
            "--dry-run" => dry_run = true,
            "--max-chars" => {
                max_chars = Some(
                    next_val(&mut args, "MISSING_MAX_CHARS_VALUE")?
                        .parse::<usize>()
                        .map_err(|_| "INVALID_MAX_CHARS_VALUE".to_owned())?,
                );
            }
            "--include-deleted" => include_deleted = true,
            "--include-invalidated" => include_invalidated = true,
            "--by" => superseded_by = Some(next_val(&mut args, "MISSING_BY_VALUE")?),
            "--peer" => peer = Some(next_val(&mut args, "MISSING_PEER_VALUE")?),
            "--no-sync" => no_sync = true,
            "--capsule" => capsule_id = Some(next_val(&mut args, "MISSING_CAPSULE_VALUE")?),
            "--url" => url = Some(next_val(&mut args, "MISSING_URL_VALUE")?),
            "--file" => {
                file_path = Some(std::path::PathBuf::from(next_val(
                    &mut args,
                    "MISSING_FILE_VALUE",
                )?));
            }
            "--skill" => skill_id = Some(next_val(&mut args, "MISSING_SKILL_VALUE")?),
            "--kind" => source_kind = Some(next_val(&mut args, "MISSING_KIND_VALUE")?),
            "--label" => source_label = Some(next_val(&mut args, "MISSING_LABEL_VALUE")?),
            "--target" => source_target = Some(next_val(&mut args, "MISSING_TARGET_VALUE")?),
            "--max-items" => {
                source_max_items = Some(
                    next_val(&mut args, "MISSING_MAX_ITEMS_VALUE")?
                        .parse::<usize>()
                        .map_err(|_| "INVALID_MAX_ITEMS_VALUE".to_owned())?,
                );
            }
            "--enabled" => source_enabled = Some(true),
            "--disabled" => source_enabled = Some(false),
            "--prompt" | "--text" => rest.push(next_val(&mut args, "MISSING_TEXT_VALUE")?),
            _ => rest.push(arg),
        }
    }

    let text = rest.join(" ").trim().to_owned();

    match cmd.as_str() {
        "memory-read" => {
            let summary = memory::read_summary_json_with_full_options(
                &memory::memory_root(),
                project.as_deref(),
                bucket.as_deref(),
                (!text.is_empty()).then_some(text.as_str()),
                limit.unwrap_or(20).clamp(1, 100),
                include_deleted,
                include_invalidated || include_deleted,
            );
            println!(
                "{}",
                serde_json::to_string_pretty(&summary).map_err(|e| e.to_string())?
            );
            return Ok(());
        }
        "memory-write" => {
            if text.is_empty() {
                return Err("EMPTY_INPUT_TEXT".to_owned());
            }
            let root = memory::memory_root();
            let host_label = host.unwrap_or_else(memory::detect_host_label);
            let entry = memory::append_entry(
                &root,
                project.as_deref(),
                bucket.as_deref().unwrap_or("decisions"),
                &host_label,
                task_ref.as_deref(),
                &text,
            )?;
            let synced = maybe_sync_peer(&root, no_sync, peer);
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({"entry": entry, "synced": synced}))
                    .map_err(|e| e.to_string())?
            );
            return Ok(());
        }
        "memory-edit" => {
            let (target_id, new_text) = match entry_id {
                Some(id) => (id, text),
                None => {
                    let Some(first) = rest.first() else {
                        return Err("MEMORY_ID_REQUIRED".to_owned());
                    };
                    (first.trim().to_owned(), rest[1..].join(" ").trim().to_owned())
                }
            };
            if target_id.trim().is_empty() {
                return Err("MEMORY_ID_REQUIRED".to_owned());
            }
            if new_text.is_empty() {
                return Err("EMPTY_INPUT_TEXT".to_owned());
            }
            let root = memory::memory_root();
            let host_label = host.unwrap_or_else(memory::detect_host_label);
            let entry = memory::update_entry(&root, &target_id, &new_text, Some(&host_label))?;
            let synced = maybe_sync_peer(&root, no_sync, peer);
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({"entry": entry, "synced": synced}))
                    .map_err(|e| e.to_string())?
            );
            return Ok(());
        }
        "memory-delete" => {
            let target_id = entry_id.unwrap_or(text);
            if target_id.trim().is_empty() {
                return Err("MEMORY_ID_REQUIRED".to_owned());
            }
            let root = memory::memory_root();
            let entry = memory::delete_entry(&root, &target_id)?;
            let synced = maybe_sync_peer(&root, no_sync, peer);
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({"entry": entry, "synced": synced}))
                    .map_err(|e| e.to_string())?
            );
            return Ok(());
        }
        "memory-invalidate" => {
            let target_id = entry_id.unwrap_or(text);
            if target_id.trim().is_empty() {
                return Err("MEMORY_ID_REQUIRED".to_owned());
            }
            let root = memory::memory_root();
            let entry = memory::soft_invalidate_entry(&root, &target_id, superseded_by.as_deref())?;
            let synced = maybe_sync_peer(&root, no_sync, peer);
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({"entry": entry, "synced": synced}))
                    .map_err(|e| e.to_string())?
            );
            return Ok(());
        }
        "memory-restore" => {
            let target_id = entry_id.unwrap_or(text);
            if target_id.trim().is_empty() {
                return Err("MEMORY_ID_REQUIRED".to_owned());
            }
            let root = memory::memory_root();
            let entry = memory::restore_entry(&root, &target_id)?;
            let synced = maybe_sync_peer(&root, no_sync, peer);
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({"entry": entry, "synced": synced}))
                    .map_err(|e| e.to_string())?
            );
            return Ok(());
        }
        "memory-prompt-preview" => {
            let budget = max_chars.unwrap_or(memory::DEFAULT_PROMPT_MEMORY_CHARS);
            let root = memory::memory_root();
            let preview = if text.is_empty() {
                memory::render_prompt_preview(&root, project.as_deref(), budget)
            } else {
                memory::render_prompt_preview_with_query(
                    &root,
                    project.as_deref(),
                    Some(text.as_str()),
                    budget,
                )
            };
            println!(
                "{}",
                serde_json::to_string_pretty(&preview).map_err(|e| e.to_string())?
            );
            return Ok(());
        }
        "memory-sync" => {
            let target_peer = peer
                .or_else(memory::default_sync_peer)
                .ok_or_else(|| "MEMORY_SYNC_PEER_REQUIRED".to_owned())?;
            let report = memory::sync_with_peer(&memory::memory_root(), &target_peer)?;
            println!(
                "{}",
                serde_json::to_string_pretty(&report).map_err(|e| e.to_string())?
            );
            return Ok(());
        }
        "memory-merge-stdin" => {
            let mut stdin_raw = String::new();
            std::io::stdin()
                .read_to_string(&mut stdin_raw)
                .map_err(|e| format!("MEMORY_MERGE_STDIN_READ:{e}"))?;
            let merged_json = memory::merge_markdown_stdin_json(&memory::memory_root(), &stdin_raw)?;
            println!("{merged_json}");
            return Ok(());
        }
        "memory-backfill" => {
            let config = SupervisorConfig::load();
            let root = memory::memory_root();
            let host_label = host.unwrap_or_else(memory::detect_host_label);
            let opts = memory::BackfillOptions {
                db_path: db_path.unwrap_or_else(memory::default_engine_db_path),
                memory_root: root.clone(),
                days: days.max(1),
                limit: limit.unwrap_or(memory::DEFAULT_BACKFILL_LIMIT).max(1),
                project,
                host: host_label,
                dry_run,
                min_result_chars: memory::MIN_BACKFILL_RESULT_CHARS,
            };
            let report = memory::backfill_from_engine_db(&config, &opts)?;
            let synced = if !dry_run && report.entries_added_total > 0 {
                maybe_sync_peer(&root, no_sync, peer)
            } else {
                None
            };
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({"report": report, "synced": synced}))
                    .map_err(|e| e.to_string())?
            );
            return Ok(());
        }
        "memory-consolidate" => {
            let config = SupervisorConfig::load();
            let root = memory::memory_root();
            let host_label = host.unwrap_or_else(memory::detect_host_label);
            let is_all = project
                .as_deref()
                .is_some_and(|p| p.trim().eq_ignore_ascii_case("all") || p.trim() == "*");
            if is_all {
                let reports = memory::consolidate_all_active_scopes(
                    &config,
                    &root,
                    &host_label,
                    dry_run,
                    1,
                )?;
                let has_mutations = reports.iter().any(|r| {
                    r.merged_count > 0
                        || r.archived_count > 0
                        || r.demoted_to_project > 0
                        || r.promoted_to_global > 0
                        || r.skills_updated > 0
                        || r.skills_pruned > 0
                });
                let synced = if !dry_run && has_mutations {
                    maybe_sync_peer(&root, no_sync, peer)
                } else {
                    None
                };
                println!(
                    "{}",
                    serde_json::to_string_pretty(&json!({"reports": reports, "synced": synced}))
                        .map_err(|e| e.to_string())?
                );
                return Ok(());
            }
            let opts = memory::ConsolidateOptions {
                memory_root: root.clone(),
                project,
                host: host_label,
                dry_run,
            };
            let report = memory::consolidate_memory(&config, &opts)?;
            let has_mutations = report.merged_count > 0
                || report.archived_count > 0
                || report.demoted_to_project > 0
                || report.promoted_to_global > 0
                || report.skills_updated > 0
                || report.skills_pruned > 0;
            let synced = if !dry_run && has_mutations {
                maybe_sync_peer(&root, no_sync, peer)
            } else {
                None
            };
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({"report": report, "synced": synced}))
                    .map_err(|e| e.to_string())?
            );
            return Ok(());
        }
        "memory-learn" => {
            let config = SupervisorConfig::load();
            let root = memory::memory_root();
            let cap_root = capsules::capsules_root_for_memory_root(&root);
            let resolved_text = if !text.is_empty() {
                Some(text)
            } else if url.is_none() && file_path.is_none() {
                let mut stdin_raw = String::new();
                std::io::stdin()
                    .read_to_string(&mut stdin_raw)
                    .map_err(|e| format!("MEMORY_LEARN_STDIN_READ:{e}"))?;
                let trimmed = stdin_raw.trim().to_owned();
                (!trimmed.is_empty()).then_some(trimmed)
            } else {
                None
            };
            let opts = memory::LearnSkillOptions {
                memory_root: root.clone(),
                capsules_root: cap_root,
                capsule_id,
                workspace: workspace.map(std::path::PathBuf::from),
                text: resolved_text,
                url,
                file_path,
            };
            let report = memory::learn_skill_from_input(&config, &opts)?;
            let synced = maybe_sync_peer(&root, no_sync, peer);
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({"report": report, "synced": synced}))
                    .map_err(|e| e.to_string())?
            );
            return Ok(());
        }
        "memory-skill-delete" => {
            let target_capsule = capsule_id.ok_or_else(|| "CAPSULE_ID_REQUIRED".to_owned())?;
            let target_skill = skill_id
                .or_else(|| (!text.is_empty()).then_some(text))
                .ok_or_else(|| "SKILL_ID_REQUIRED".to_owned())?;
            let root = memory::memory_root();
            let cap_root = capsules::capsules_root_for_memory_root(&root);
            let capsule = capsules::delete_capsule_skill(&cap_root, &target_capsule, &target_skill)?;
            let synced = maybe_sync_peer(&root, no_sync, peer);
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({"capsule": capsule, "synced": synced}))
                    .map_err(|e| e.to_string())?
            );
            return Ok(());
        }
        "source" => {
            let action = rest
                .first()
                .map(|s| s.trim().to_ascii_lowercase())
                .unwrap_or_else(|| "list".to_owned());
            let root = memory::memory_root();
            let cap_root = capsules::capsules_root_for_memory_root(&root);
            match action.as_str() {
                "list" => {
                    let rows = capsules::list_external_sources(&cap_root, capsule_id.as_deref())?;
                    let payload: Vec<serde_json::Value> = rows
                        .into_iter()
                        .map(|(id, name, sources)| {
                            json!({
                                "capsule_id": id,
                                "capsule_name": name,
                                "external_sources": sources,
                            })
                        })
                        .collect();
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&payload).map_err(|e| e.to_string())?
                    );
                }
                "add" | "upsert" => {
                    let target_capsule =
                        capsule_id.ok_or_else(|| "CAPSULE_ID_REQUIRED".to_owned())?;
                    let kind = source_kind.unwrap_or_else(|| "atom_rss".to_owned());
                    let target = source_target
                        .or_else(|| url.clone())
                        .or_else(|| rest.get(1).cloned())
                        .ok_or_else(|| "EXTERNAL_SOURCE_TARGET_REQUIRED".to_owned())?;
                    let label = source_label.unwrap_or_else(|| target.clone());
                    let spec = capsules::ExternalSourceSpec {
                        id: entry_id.unwrap_or_default(),
                        label,
                        kind,
                        target,
                        enabled: source_enabled.unwrap_or(true),
                        max_items: source_max_items.unwrap_or(3),
                    };
                    let capsule = capsules::upsert_external_source(&cap_root, &target_capsule, spec)?;
                    let synced = maybe_sync_peer(&root, no_sync, peer);
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&json!({
                            "capsule_id": capsule.id,
                            "external_sources": capsule.external_sources,
                            "synced": synced,
                        }))
                        .map_err(|e| e.to_string())?
                    );
                }
                "remove" | "delete" | "rm" => {
                    let target_capsule =
                        capsule_id.ok_or_else(|| "CAPSULE_ID_REQUIRED".to_owned())?;
                    let source_id = entry_id
                        .or_else(|| rest.get(1).cloned())
                        .ok_or_else(|| "EXTERNAL_SOURCE_ID_REQUIRED".to_owned())?;
                    let capsule =
                        capsules::remove_external_source(&cap_root, &target_capsule, &source_id)?;
                    let synced = maybe_sync_peer(&root, no_sync, peer);
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&json!({
                            "capsule_id": capsule.id,
                            "external_sources": capsule.external_sources,
                            "synced": synced,
                        }))
                        .map_err(|e| e.to_string())?
                    );
                }
                "toggle" => {
                    let target_capsule =
                        capsule_id.ok_or_else(|| "CAPSULE_ID_REQUIRED".to_owned())?;
                    let source_id = entry_id
                        .or_else(|| rest.get(1).cloned())
                        .ok_or_else(|| "EXTERNAL_SOURCE_ID_REQUIRED".to_owned())?;
                    let capsule = capsules::toggle_external_source(
                        &cap_root,
                        &target_capsule,
                        &source_id,
                        source_enabled,
                    )?;
                    let synced = maybe_sync_peer(&root, no_sync, peer);
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&json!({
                            "capsule_id": capsule.id,
                            "external_sources": capsule.external_sources,
                            "synced": synced,
                        }))
                        .map_err(|e| e.to_string())?
                    );
                }
                other => {
                    return Err(format!(
                        "UNKNOWN_SOURCE_ACTION:{other} (expected list|add|remove|toggle)"
                    ));
                }
            }
            return Ok(());
        }
        _ => {}
    }

    let config = SupervisorConfig::load();
    let shell = Arc::new(ShellExecManager::new(
        default_shell_log_dir(),
        default_child_path(),
    ));
    let harness = SupervisorHarness::from_config(config, shell);
    let session_id = format!("loop-sup-{}", std::process::id());

    match cmd.as_str() {
        "usage" => {
            let outcome = harness.usage_report();
            println!(
                "{}",
                serde_json::to_string_pretty(&outcome).map_err(|e| e.to_string())?
            );
        }
        "route" => {
            if text.is_empty() {
                return Err("EMPTY_INPUT_TEXT".to_owned());
            }
            let decision = harness.route_task(RouteRequest {
                prompt: text,
                workspace,
                project,
                host,
                opencode_rolling_remaining_pct: None,
            });
            println!(
                "{}",
                serde_json::to_string_pretty(&decision).map_err(|e| e.to_string())?
            );
        }
        "escalate" => {
            let decision = harness.escalate_task(&EscalationRequest {
                current_provider: provider.unwrap_or_else(|| "claude".to_owned()),
                current_model: model,
                current_effort: effort,
                failure_count: failures,
                error_summary: (!text.is_empty()).then_some(text),
                broad_implementation: broad,
            });
            println!(
                "{}",
                serde_json::to_string_pretty(&decision).map_err(|e| e.to_string())?
            );
        }
        "triage" => {
            if text.is_empty() {
                return Err("EMPTY_INPUT_TEXT".to_owned());
            }
            let outcome = harness.triage_waiting_input(json!(text))?;
            println!(
                "{}",
                serde_json::to_string_pretty(&outcome).map_err(|e| e.to_string())?
            );
        }
        "run" => {
            if text.is_empty() {
                return Err("EMPTY_INPUT_TEXT".to_owned());
            }
            let outcome = harness.run_local_task(&session_id, &text, &cwd)?;
            println!(
                "{}",
                serde_json::to_string_pretty(&outcome).map_err(|e| e.to_string())?
            );
        }
        "supervise" => {
            if text.is_empty() {
                return Err("EMPTY_INPUT_TEXT".to_owned());
            }
            let outcome = harness.supervise_waiting_input(&session_id, json!(text), &cwd)?;
            println!(
                "{}",
                serde_json::to_string_pretty(&outcome).map_err(|e| e.to_string())?
            );
        }
        other => {
            return Err(format!("UNKNOWN_SUBCOMMAND:{other}"));
        }
    }
    Ok(())
}

fn maybe_sync_peer(
    root: &std::path::Path,
    no_sync: bool,
    peer: Option<String>,
) -> Option<memory::SyncReport> {
    if no_sync {
        None
    } else {
        peer.or_else(memory::default_sync_peer)
            .and_then(|p| memory::sync_with_peer(root, &p).ok())
    }
}

fn next_val(args: &mut impl Iterator<Item = String>, err: &str) -> Result<String, String> {
    args.next().ok_or_else(|| err.to_owned())
}

fn default_shell_log_dir() -> std::path::PathBuf {
    std::env::var_os("HOME")
        .map(|h| std::path::PathBuf::from(h).join(".local/share/loop/shell-exec"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop-shell-exec"))
}
