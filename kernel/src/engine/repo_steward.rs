//! Silent Loop Repo Steward:
//! 1. Pre-removal `/cold` archive guarantee (`archive_worktree_before_remove`):
//!    every non-empty non-main worktree is archived (`branch.bundle`,
//!    `uncommitted.patch`, `untracked.tar.gz`, `meta.json`) and verified on
//!    disk BEFORE any `git worktree remove` executes. On hosts without `/cold`
//!    (`imac` / `air`), archives land atomically in local staging and are
//!    pushed asynchronously to `p620:/cold/loop-worktree-archive/`.
//! 2. Silent worktree convergence & orphan sweep (`converge_and_sweep_worktrees`):
//!    auto-commits and merges completed task worktrees back into the default
//!    branch (aborting safely on conflict), archives & removes failed/cancelled
//!    worktrees, and sweeps merged/empty orphan worktrees while strictly
//!    protecting active `RUNNING` / `QUEUED` tasks and active Campaigns.
//! 3. Live repository snapshot (`FACTS.md`) background sync
//!    (`spawn_background_facts_sync`): uses JEV as a fast fact-change gate
//!    (with a conservative offline heuristic fallback) and System 2 DeepSeek
//!    for strict in-place <= 60 line rewrites, committed via isolated
//!    `git commit --only -- FACTS.md`.

use crate::engine::{
    Result, Store, memory, model,
    supervisor::{
        SupervisorConfig,
        jev::{JevAnswer, JevClient, JevQuestion, NoulCriteria},
        opencode_go::{ChatMessage, OpenCodeGoClient},
    },
    workspace_memory,
};
use chrono::{DateTime, Utc};
use flate2::{Compression, write::GzEncoder};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::{BTreeMap, HashSet},
    fs,
    path::{Component, Path, PathBuf},
    process::Command,
    sync::atomic::{AtomicU64, Ordering},
};

pub const COLD_MOUNT_ROOT: &str = "/cold";
pub const COLD_ARCHIVE_SUBDIR: &str = "loop-worktree-archive";
pub const FACTS_FILE_NAME: &str = "FACTS.md";
pub const MAX_FACTS_LINES: usize = 60;
pub const MAX_FACTS_CHARS: usize = 3600;
pub const AUTO_CONVERGE_BRANCH_PREFIX: &str = "loop-auto/";

pub const REQUIRED_FACTS_SECTIONS: [&str; 4] = [
    "## Core Modules & Entry Points",
    "## Environment & Data Paths",
    "## Current Version & Runtime State",
    "## Key Decisions & Conclusions",
];

const IGNORED_UNTRACKED_DIRS: [&str; 3] = ["target", "node_modules", ".git"];
const MANAGED_WORKTREE_MARKERS: [&str; 2] = [".loop/worktrees", ".claude/worktrees"];

static ATOMIC_SEQ: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Debug)]
pub struct ArchiveDestination {
    pub root: PathBuf,
    pub needs_remote_sync: bool,
}

#[derive(Clone, Debug, Default)]
pub struct StewardOptions {
    pub archive_root_override: Option<PathBuf>,
    pub allow_remote_sync: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ArchiveMeta {
    pub task_ref: Option<String>,
    pub title: Option<String>,
    pub project: String,
    pub repo_root: String,
    pub worktree_path: String,
    pub branch: Option<String>,
    pub head_sha: Option<String>,
    pub base_branch: String,
    pub base_sha: Option<String>,
    pub commits_ahead: usize,
    pub archived_at: String,
    pub reason: String,
    pub branch_bundle: Option<String>,
    pub uncommitted_patch: Option<String>,
    pub untracked_tar_gz: Option<String>,
    pub untracked_count: usize,
    pub restore_commands: Vec<String>,
}

#[derive(Clone, Debug)]
pub struct ArchiveOutcome {
    pub skipped_empty: bool,
    pub archive_dir: Option<PathBuf>,
    pub meta: Option<ArchiveMeta>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WorktreeInfo {
    pub path: PathBuf,
    pub head: Option<String>,
    pub branch: Option<String>,
    pub is_main: bool,
    pub locked: bool,
    pub prunable: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WorktreeState {
    pub branch: Option<String>,
    pub head_sha: Option<String>,
    pub commits_ahead: usize,
    pub has_uncommitted: bool,
    pub untracked_files: Vec<String>,
}

impl WorktreeState {
    pub fn is_empty(&self) -> bool {
        self.commits_ahead == 0 && !self.has_uncommitted && self.untracked_files.is_empty()
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ConvergeOutcome {
    pub main_repo_root: Option<PathBuf>,
    pub task_worktree_action: String,
    pub archive_dir: Option<PathBuf>,
    pub swept_count: usize,
    pub swept_paths: Vec<PathBuf>,
    pub skipped_active_count: usize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FactsGateDecision {
    pub changed: bool,
    pub source: String,
    pub reason: String,
}

// ---------------------------------------------------------------------------
// 1. Archive destination & cross-node staging sync
// ---------------------------------------------------------------------------

pub fn local_staging_dir() -> PathBuf {
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        return PathBuf::from(xdg).join("loop/worktree-archive-staging");
    }
    std::env::var_os("HOME")
        .map(|h| PathBuf::from(h).join(".local/share/loop/worktree-archive-staging"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop-worktree-archive-staging"))
}

pub fn resolve_archive_destination(
    db_path: Option<&Path>,
    override_root: Option<&Path>,
) -> ArchiveDestination {
    if let Some(custom) = override_root {
        return ArchiveDestination {
            root: custom.to_path_buf(),
            needs_remote_sync: false,
        };
    }
    if let Some(env_dir) = std::env::var_os("LOOP_WORKTREE_ARCHIVE_DIR").filter(|v| !v.is_empty()) {
        return ArchiveDestination {
            root: PathBuf::from(env_dir),
            needs_remote_sync: false,
        };
    }
    if cfg!(test) {
        let base = db_path
            .and_then(Path::parent)
            .filter(|p| !p.as_os_str().is_empty())
            .map(|p| p.join("worktree-archive"))
            .unwrap_or_else(|| std::env::temp_dir().join("loop-test-worktree-archive"));
        return ArchiveDestination {
            root: base,
            needs_remote_sync: false,
        };
    }
    let cold_mount = Path::new(COLD_MOUNT_ROOT);
    if cold_mount.is_dir() {
        return ArchiveDestination {
            root: cold_mount.join(COLD_ARCHIVE_SUBDIR),
            needs_remote_sync: false,
        };
    }
    ArchiveDestination {
        root: local_staging_dir(),
        needs_remote_sync: true,
    }
}

/// Push staged worktree archives from `staging_dir` to `<peer>:/cold/loop-worktree-archive/`
/// via `ssh` + `rsync`, deleting local staged files only after transfer succeeds.
pub fn sync_staging_to_cold(staging_dir: &Path, peer_alias: &str) -> Result<usize> {
    let peer = peer_alias.trim();
    if peer.is_empty() {
        return Err("ARCHIVE_SYNC_PEER_REQUIRED".into());
    }
    if !staging_dir.is_dir() {
        return Ok(0);
    }
    let pending_bundles = count_staged_archive_dirs(staging_dir);
    if pending_bundles == 0 {
        return Ok(0);
    }

    let remote_root = format!("{COLD_MOUNT_ROOT}/{COLD_ARCHIVE_SUBDIR}");
    let mkdir_out = Command::new("/usr/bin/ssh")
        .args([
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=5",
            "-T",
            peer,
            &format!("test -d {COLD_MOUNT_ROOT} && mkdir -p {remote_root}"),
        ])
        .output()
        .map_err(|e| format!("ARCHIVE_SYNC_SSH_EXEC:{e}"))?;
    if !mkdir_out.status.success() {
        let stderr = String::from_utf8_lossy(&mkdir_out.stderr).trim().to_owned();
        return Err(format!("ARCHIVE_SYNC_REMOTE_PREP_FAILED:{stderr}"));
    }

    let mut src = staging_dir.to_string_lossy().into_owned();
    if !src.ends_with('/') {
        src.push('/');
    }
    let dest = format!("{peer}:{remote_root}/");
    let rsync_out = Command::new("rsync")
        .args([
            "-az",
            "--remove-source-files",
            "-e",
            "ssh -o BatchMode=yes -o ConnectTimeout=5",
            &src,
            &dest,
        ])
        .output()
        .map_err(|e| format!("ARCHIVE_SYNC_RSYNC_EXEC:{e}"))?;
    if !rsync_out.status.success() {
        let stderr = String::from_utf8_lossy(&rsync_out.stderr).trim().to_owned();
        return Err(format!("ARCHIVE_SYNC_RSYNC_FAILED:{stderr}"));
    }

    prune_empty_dirs_under(staging_dir);
    Ok(pending_bundles)
}

pub fn spawn_sync_staging_to_cold(staging_dir: PathBuf) {
    if cfg!(test) {
        return;
    }
    if count_staged_archive_dirs(&staging_dir) == 0 {
        return;
    }
    let Some(peer) = memory::default_sync_peer() else {
        return;
    };
    std::thread::spawn(move || {
        let _ = sync_staging_to_cold(&staging_dir, &peer);
    });
}

fn count_staged_archive_dirs(dir: &Path) -> usize {
    let mut count = 0usize;
    let Ok(entries) = fs::read_dir(dir) else {
        return 0;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            if path.join("meta.json").is_file() {
                count += 1;
            } else {
                count += count_staged_archive_dirs(&path);
            }
        }
    }
    count
}

fn prune_empty_dirs_under(dir: &Path) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            prune_empty_dirs_under(&path);
            let _ = fs::remove_dir(&path);
        }
    }
}

// ---------------------------------------------------------------------------
// 2. Pre-removal `/cold` archive guarantee
// ---------------------------------------------------------------------------

/// Archive a non-main worktree to `<archive_root>/<project>/<YYYY-MM-DD>/<task_ref_or_ts>_<sanitized_branch>/`
/// BEFORE removing it.
///
/// - Clean worktrees with 0 commits ahead return `skipped_empty = true` without writing heavy artifacts.
/// - Non-empty worktrees MUST finish writing and verifying `meta.json` plus any applicable
///   `branch.bundle`, `uncommitted.patch`, and `untracked.tar.gz`. Any failure returns `Err`,
///   and callers MUST abort worktree deletion.
pub fn archive_worktree_before_remove(
    main_repo_root: &Path,
    worktree_path: &Path,
    base_branch: &str,
    project: &str,
    task_ref: Option<&str>,
    title: Option<&str>,
    reason: &str,
    archive_root: &Path,
) -> Result<ArchiveOutcome> {
    let state = inspect_worktree_state(worktree_path, base_branch)?;
    if state.is_empty() {
        return Ok(ArchiveOutcome {
            skipped_empty: true,
            archive_dir: None,
            meta: None,
        });
    }

    let now_utc = DateTime::<Utc>::from(std::time::SystemTime::now());
    let day = now_utc.format("%Y-%m-%d").to_string();
    let ts_slug = now_utc.format("%Y%m%dT%H%M%SZ").to_string();
    let safe_project = sanitize_path_segment(
        if project.trim().is_empty() {
            main_repo_root
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("repo")
        } else {
            project
        },
        "repo",
    );
    let prefix = task_ref
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| sanitize_path_segment(s, &ts_slug))
        .unwrap_or(ts_slug);
    let branch_slug =
        sanitize_path_segment(state.branch.as_deref().unwrap_or("detached"), "detached");

    let parent_dir = archive_root.join(&safe_project).join(&day);
    fs::create_dir_all(&parent_dir).map_err(|e| format!("ARCHIVE_DIR_CREATE:{e}"))?;
    let archive_dir = unique_archive_dir(&parent_dir, &format!("{prefix}_{branch_slug}"))?;

    let base_sha = git_rev_parse(main_repo_root, base_branch)
        .or_else(|| git_rev_parse(worktree_path, base_branch));

    let result = (|| -> Result<ArchiveMeta> {
        let mut branch_bundle: Option<String> = None;
        let mut uncommitted_patch: Option<String> = None;
        let mut untracked_tar_gz: Option<String> = None;

        // 1. branch.bundle when there are commits ahead of base_branch.
        if state.commits_ahead > 0 {
            let bundle_path = archive_dir.join("branch.bundle");
            let tmp_bundle = archive_dir.join(".branch.bundle.tmp");
            let mut args = vec![
                "bundle".to_owned(),
                "create".to_owned(),
                tmp_bundle.to_string_lossy().into_owned(),
            ];
            if let Some(ref base) = base_sha {
                args.push(format!("^{base}"));
            }
            if let Some(ref br) = state.branch {
                args.push(format!("refs/heads/{br}"));
            }
            args.push("HEAD".to_owned());

            let out = Command::new("git")
                .args(&args)
                .current_dir(worktree_path)
                .output()
                .map_err(|e| format!("ARCHIVE_BUNDLE_EXEC:{e}"))?;
            if !out.status.success() {
                let stderr = String::from_utf8_lossy(&out.stderr).trim().to_owned();
                let _ = fs::remove_file(&tmp_bundle);
                return Err(format!("ARCHIVE_BUNDLE_CREATE_FAILED:{stderr}"));
            }
            let verify = Command::new("git")
                .args(["bundle", "verify", &tmp_bundle.to_string_lossy()])
                .current_dir(worktree_path)
                .output()
                .map_err(|e| format!("ARCHIVE_BUNDLE_VERIFY_EXEC:{e}"))?;
            if !verify.status.success() {
                let stderr = String::from_utf8_lossy(&verify.stderr).trim().to_owned();
                let _ = fs::remove_file(&tmp_bundle);
                return Err(format!("ARCHIVE_BUNDLE_VERIFY_FAILED:{stderr}"));
            }
            fs::rename(&tmp_bundle, &bundle_path).map_err(|e| {
                let _ = fs::remove_file(&tmp_bundle);
                format!("ARCHIVE_BUNDLE_RENAME:{e}")
            })?;
            ensure_non_empty_file(&bundle_path, "ARCHIVE_BUNDLE_EMPTY")?;
            branch_bundle = Some("branch.bundle".to_owned());
        }

        // 2. uncommitted.patch for tracked staged/unstaged changes against HEAD.
        if state.has_uncommitted {
            let diff_out = Command::new("git")
                .args(["diff", "--binary", "HEAD"])
                .current_dir(worktree_path)
                .output()
                .map_err(|e| format!("ARCHIVE_PATCH_EXEC:{e}"))?;
            if !diff_out.status.success() {
                let stderr = String::from_utf8_lossy(&diff_out.stderr).trim().to_owned();
                return Err(format!("ARCHIVE_PATCH_FAILED:{stderr}"));
            }
            if !diff_out.stdout.is_empty() {
                let patch_path = archive_dir.join("uncommitted.patch");
                write_bytes_atomic(&patch_path, &diff_out.stdout)?;
                ensure_non_empty_file(&patch_path, "ARCHIVE_PATCH_EMPTY")?;
                uncommitted_patch = Some("uncommitted.patch".to_owned());
            }
        }

        // 3. untracked.tar.gz for non-ignored untracked files (excluding target/, node_modules/, .git/).
        if !state.untracked_files.is_empty() {
            let tar_path = archive_dir.join("untracked.tar.gz");
            write_untracked_tar_gz(worktree_path, &state.untracked_files, &tar_path)?;
            ensure_non_empty_file(&tar_path, "ARCHIVE_TAR_EMPTY")?;
            untracked_tar_gz = Some("untracked.tar.gz".to_owned());
        }

        // 4. meta.json with restore instructions.
        let restore_branch = format!("recovered-{branch_slug}");
        let mut restore_commands = vec![format!(
            "cd {}",
            shell_quote(&main_repo_root.to_string_lossy())
        )];
        if branch_bundle.is_some() {
            let bundle_abs = archive_dir.join("branch.bundle");
            restore_commands.push(format!(
                "git fetch {} HEAD:refs/heads/{restore_branch} && git checkout {restore_branch}",
                shell_quote(&bundle_abs.to_string_lossy())
            ));
        } else if let Some(ref base) = base_sha {
            restore_commands.push(format!("git checkout -b {restore_branch} {base}"));
        }
        if uncommitted_patch.is_some() {
            let patch_abs = archive_dir.join("uncommitted.patch");
            restore_commands.push(format!(
                "git apply {}",
                shell_quote(&patch_abs.to_string_lossy())
            ));
        }
        if untracked_tar_gz.is_some() {
            let tar_abs = archive_dir.join("untracked.tar.gz");
            restore_commands.push(format!(
                "tar -xzf {} -C .",
                shell_quote(&tar_abs.to_string_lossy())
            ));
        }

        let meta = ArchiveMeta {
            task_ref: task_ref.map(str::to_owned),
            title: title.map(str::to_owned),
            project: safe_project,
            repo_root: main_repo_root.to_string_lossy().into_owned(),
            worktree_path: worktree_path.to_string_lossy().into_owned(),
            branch: state.branch.clone(),
            head_sha: state.head_sha.clone(),
            base_branch: base_branch.to_owned(),
            base_sha,
            commits_ahead: state.commits_ahead,
            archived_at: model::now(),
            reason: reason.to_owned(),
            branch_bundle,
            uncommitted_patch,
            untracked_tar_gz,
            untracked_count: state.untracked_files.len(),
            restore_commands,
        };

        let meta_json =
            serde_json::to_vec_pretty(&meta).map_err(|e| format!("ARCHIVE_META_ENCODE:{e}"))?;
        let meta_path = archive_dir.join("meta.json");
        write_bytes_atomic(&meta_path, &meta_json)?;
        ensure_non_empty_file(&meta_path, "ARCHIVE_META_EMPTY")?;
        Ok(meta)
    })();

    match result {
        Ok(meta) => Ok(ArchiveOutcome {
            skipped_empty: false,
            archive_dir: Some(archive_dir),
            meta: Some(meta),
        }),
        Err(err) => {
            let _ = fs::remove_dir_all(&archive_dir);
            Err(err)
        }
    }
}

fn write_untracked_tar_gz(worktree_path: &Path, rel_files: &[String], dest: &Path) -> Result<()> {
    let tmp = dest.with_file_name(format!(
        ".untracked.tar.gz.tmp.{}.{}",
        std::process::id(),
        ATOMIC_SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    let write_res = (|| -> Result<()> {
        let file = fs::File::create(&tmp).map_err(|e| format!("ARCHIVE_TAR_CREATE:{e}"))?;
        let enc = GzEncoder::new(file, Compression::default());
        let mut builder = tar::Builder::new(enc);
        builder.follow_symlinks(false);
        for rel in rel_files {
            let full = worktree_path.join(rel);
            let Ok(meta) = fs::symlink_metadata(&full) else {
                continue;
            };
            if meta.is_file() || meta.file_type().is_symlink() {
                builder
                    .append_path_with_name(&full, rel)
                    .map_err(|e| format!("ARCHIVE_TAR_APPEND:{rel}:{e}"))?;
            }
        }
        let enc = builder
            .into_inner()
            .map_err(|e| format!("ARCHIVE_TAR_FINISH:{e}"))?;
        enc.finish().map_err(|e| format!("ARCHIVE_GZ_FINISH:{e}"))?;
        Ok(())
    })();

    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    fs::rename(&tmp, dest).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("ARCHIVE_TAR_RENAME:{e}")
    })
}

fn unique_archive_dir(parent: &Path, base_name: &str) -> Result<PathBuf> {
    let first = parent.join(base_name);
    if !first.exists() {
        fs::create_dir(&first).map_err(|e| format!("ARCHIVE_SLOT_CREATE:{e}"))?;
        return Ok(first);
    }
    for idx in 1..=999 {
        let candidate = parent.join(format!("{base_name}_{idx}"));
        if !candidate.exists() {
            fs::create_dir(&candidate).map_err(|e| format!("ARCHIVE_SLOT_CREATE:{e}"))?;
            return Ok(candidate);
        }
    }
    Err("ARCHIVE_SLOT_EXHAUSTED".into())
}

fn ensure_non_empty_file(path: &Path, code: &str) -> Result<()> {
    let meta = fs::metadata(path).map_err(|e| format!("{code}:{e}"))?;
    if !meta.is_file() || meta.len() == 0 {
        return Err(code.into());
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// 3. Silent Worktree Convergence & Orphan Sweep
// ---------------------------------------------------------------------------

/// Converge a finished task's non-main worktree (if applicable) and sweep any
/// merged/empty residual worktrees while protecting active `RUNNING`/`QUEUED`
/// tasks and active Campaigns.
pub fn converge_and_sweep_worktrees(
    store: &Store,
    task: &model::TaskRow,
    final_state: &str,
    options: &StewardOptions,
) -> Result<ConvergeOutcome> {
    let ws = Path::new(&task.workspace);
    if !ws.exists() {
        return Ok(ConvergeOutcome {
            main_repo_root: None,
            task_worktree_action: "not_git".into(),
            archive_dir: None,
            swept_count: 0,
            swept_paths: Vec::new(),
            skipped_active_count: 0,
        });
    }

    let worktrees = match list_git_worktrees(ws) {
        Ok(list) if !list.is_empty() => list,
        _ => {
            return Ok(ConvergeOutcome {
                main_repo_root: None,
                task_worktree_action: "not_git".into(),
                archive_dir: None,
                swept_count: 0,
                swept_paths: Vec::new(),
                skipped_active_count: 0,
            });
        }
    };

    let main_wt = &worktrees[0];
    let main_root = main_wt.path.clone();
    let base_branch = detect_default_branch(&main_root, main_wt.branch.as_deref());
    let protected = store.active_worktree_paths()?;
    let dest =
        resolve_archive_destination(Some(store.path()), options.archive_root_override.as_deref());

    let ws_canon = canonical_or_raw(ws);
    let main_canon = canonical_or_raw(&main_root);

    let mut task_action = "main_worktree".to_owned();
    let mut task_archive_dir: Option<PathBuf> = None;
    let mut keep_paths: HashSet<PathBuf> = HashSet::new();

    if ws_canon != main_canon {
        if is_path_protected(&ws_canon, &protected) {
            task_action = "protected_active".to_owned();
            keep_paths.insert(ws_canon.clone());
        } else {
            let outcome = converge_single_task_worktree(
                store,
                task,
                final_state,
                &main_root,
                ws,
                &base_branch,
                &dest.root,
            )?;
            task_action = outcome.action;
            task_archive_dir = outcome.archive_dir;
            if outcome.keep_worktree {
                keep_paths.insert(ws_canon.clone());
            }
        }
    } else if final_state == model::TASK_COMPLETED {
        let outcome = converge_main_auto_branch(
            store,
            task,
            &main_root,
            &main_canon,
            &base_branch,
            &dest.root,
            &protected,
        )?;
        task_action = outcome.action;
        task_archive_dir = outcome.archive_dir;
    }

    // Sweep residual worktrees on main_root.
    let _ = Command::new("git")
        .args(["worktree", "prune"])
        .current_dir(&main_root)
        .output();

    let mut swept_paths = Vec::new();
    let mut skipped_active_count = 0usize;
    if let Ok(current_worktrees) = list_git_worktrees(&main_root) {
        for wt in current_worktrees.into_iter().skip(1) {
            if wt.is_main || wt.locked {
                continue;
            }
            let wt_canon = canonical_or_raw(&wt.path);
            if keep_paths.contains(&wt_canon) {
                continue;
            }
            if is_path_protected(&wt_canon, &protected) {
                skipped_active_count += 1;
                continue;
            }
            if !wt.path.exists() {
                continue;
            }
            let Ok(state) = inspect_worktree_state(&wt.path, &base_branch) else {
                continue;
            };
            // Only sweep worktrees that are already merged (0 commits ahead) or completely empty.
            if state.commits_ahead > 0 {
                continue;
            }
            let is_managed = is_managed_worktree_path(&wt.path);
            if !state.is_empty() {
                if !is_managed {
                    // Never disturb an external user-managed worktree with uncommitted edits.
                    continue;
                }
                match archive_worktree_before_remove(
                    &main_root,
                    &wt.path,
                    &base_branch,
                    &task.project,
                    None,
                    Some("orphan worktree sweep"),
                    "swept",
                    &dest.root,
                ) {
                    Ok(arch) => {
                        let _ = store.append_event(
                            &task.task_ref,
                            None,
                            "repo_steward.orphan_archived",
                            "exact",
                            None,
                            &json!({
                                "worktree": wt.path.to_string_lossy(),
                                "branch": wt.branch,
                                "archive_dir": arch.archive_dir.as_ref().map(|p| p.to_string_lossy().into_owned()),
                            }),
                        );
                    }
                    Err(err) => {
                        let _ = store.append_event(
                            &task.task_ref,
                            None,
                            "repo_steward.archive_failed",
                            "exact",
                            None,
                            &json!({
                                "worktree": wt.path.to_string_lossy(),
                                "branch": wt.branch,
                                "reason": "swept",
                                "error": err,
                            }),
                        );
                        continue;
                    }
                }
            } else {
                let _ = store.append_event(
                    &task.task_ref,
                    None,
                    "repo_steward.orphan_removed",
                    "exact",
                    None,
                    &json!({
                        "worktree": wt.path.to_string_lossy(),
                        "branch": wt.branch,
                        "reason": "empty_or_merged",
                    }),
                );
            }

            if remove_worktree_and_branch(&main_root, &wt.path, wt.branch.as_deref(), &base_branch)
                .is_ok()
            {
                cleanup_empty_managed_parents(&main_root, &wt.path);
                swept_paths.push(wt.path);
            }
        }
    }

    if options.allow_remote_sync && dest.needs_remote_sync {
        spawn_sync_staging_to_cold(dest.root);
    }

    Ok(ConvergeOutcome {
        main_repo_root: Some(main_root),
        task_worktree_action: task_action,
        archive_dir: task_archive_dir,
        swept_count: swept_paths.len(),
        swept_paths,
        skipped_active_count,
    })
}

struct SingleConvergeResult {
    action: String,
    archive_dir: Option<PathBuf>,
    keep_worktree: bool,
}

fn converge_single_task_worktree(
    store: &Store,
    task: &model::TaskRow,
    final_state: &str,
    main_root: &Path,
    worktree_path: &Path,
    base_branch: &str,
    archive_root: &Path,
) -> Result<SingleConvergeResult> {
    let mut state = inspect_worktree_state(worktree_path, base_branch)?;

    // Empty / read-only worktree: log event and remove directly without heavy archive.
    if state.is_empty() {
        let _ = store.append_event(
            &task.task_ref,
            None,
            "repo_steward.worktree_removed",
            "exact",
            None,
            &json!({
                "worktree": worktree_path.to_string_lossy(),
                "branch": state.branch,
                "reason": "empty",
            }),
        );
        remove_worktree_and_branch(
            main_root,
            worktree_path,
            state.branch.as_deref(),
            base_branch,
        )?;
        cleanup_empty_managed_parents(main_root, worktree_path);
        return Ok(SingleConvergeResult {
            action: "removed_empty".into(),
            archive_dir: None,
            keep_worktree: false,
        });
    }

    if final_state == model::TASK_COMPLETED {
        // Auto-commit uncommitted changes on TASK_COMPLETED.
        if state.has_uncommitted || !state.untracked_files.is_empty() {
            auto_commit_worktree(worktree_path, &task.title, &task.task_ref)?;
            state = inspect_worktree_state(worktree_path, base_branch)?;
        }

        if state.commits_ahead == 0 && state.is_empty() {
            let _ = store.append_event(
                &task.task_ref,
                None,
                "repo_steward.worktree_removed",
                "exact",
                None,
                &json!({
                    "worktree": worktree_path.to_string_lossy(),
                    "branch": state.branch,
                    "reason": "no_commits_ahead",
                }),
            );
            remove_worktree_and_branch(
                main_root,
                worktree_path,
                state.branch.as_deref(),
                base_branch,
            )?;
            cleanup_empty_managed_parents(main_root, worktree_path);
            return Ok(SingleConvergeResult {
                action: "removed_empty".into(),
                archive_dir: None,
                keep_worktree: false,
            });
        }

        // Archive BEFORE merging/removing. Abort if archive fails.
        let arch = match archive_worktree_before_remove(
            main_root,
            worktree_path,
            base_branch,
            &task.project,
            Some(&task.task_ref),
            Some(&task.title),
            "merged",
            archive_root,
        ) {
            Ok(arch) => arch,
            Err(err) => {
                let _ = store.append_event(
                    &task.task_ref,
                    None,
                    "repo_steward.archive_failed",
                    "exact",
                    None,
                    &json!({
                        "worktree": worktree_path.to_string_lossy(),
                        "branch": state.branch,
                        "reason": "merged",
                        "error": err,
                    }),
                );
                return Ok(SingleConvergeResult {
                    action: "archive_failed_kept".into(),
                    archive_dir: None,
                    keep_worktree: true,
                });
            }
        };

        let merge_ref = state
            .branch
            .as_deref()
            .or(state.head_sha.as_deref())
            .ok_or_else(|| "STEWARD_MISSING_MERGE_REF".to_owned())?;

        match merge_ref_into_main(main_root, merge_ref) {
            Ok(strategy) => {
                remove_worktree_and_branch(
                    main_root,
                    worktree_path,
                    state.branch.as_deref(),
                    base_branch,
                )?;
                cleanup_empty_managed_parents(main_root, worktree_path);
                let _ = store.append_event(
                    &task.task_ref,
                    None,
                    "repo_steward.worktree_merged",
                    "exact",
                    None,
                    &json!({
                        "worktree": worktree_path.to_string_lossy(),
                        "branch": state.branch,
                        "base_branch": base_branch,
                        "strategy": strategy,
                        "archive_dir": arch.archive_dir.as_ref().map(|p| p.to_string_lossy().into_owned()),
                    }),
                );
                return Ok(SingleConvergeResult {
                    action: "merged_and_removed".into(),
                    archive_dir: arch.archive_dir,
                    keep_worktree: false,
                });
            }
            Err(err) => {
                // Keep main clean and preserve the worktree for inspection.
                abort_merge_if_in_progress(main_root);
                let _ = store.append_event(
                    &task.task_ref,
                    None,
                    "repo_steward.merge_conflict",
                    "exact",
                    None,
                    &json!({
                        "worktree": worktree_path.to_string_lossy(),
                        "branch": state.branch,
                        "base_branch": base_branch,
                        "repo_root": main_root.to_string_lossy(),
                        "archive_dir": arch.archive_dir.as_ref().map(|p| p.to_string_lossy().into_owned()),
                        "error": err,
                    }),
                );
                return Ok(SingleConvergeResult {
                    action: "merge_conflict_kept".into(),
                    archive_dir: arch.archive_dir,
                    keep_worktree: true,
                });
            }
        }
    }

    // TASK_FAILED or TASK_CANCELLED with non-empty changes: archive FIRST, then remove.
    let reason = if final_state == model::TASK_CANCELLED {
        "cancelled"
    } else {
        "failed"
    };
    let arch = match archive_worktree_before_remove(
        main_root,
        worktree_path,
        base_branch,
        &task.project,
        Some(&task.task_ref),
        Some(&task.title),
        reason,
        archive_root,
    ) {
        Ok(arch) => arch,
        Err(err) => {
            let _ = store.append_event(
                &task.task_ref,
                None,
                "repo_steward.archive_failed",
                "exact",
                None,
                &json!({
                    "worktree": worktree_path.to_string_lossy(),
                    "branch": state.branch,
                    "reason": reason,
                    "error": err,
                }),
            );
            return Ok(SingleConvergeResult {
                action: "archive_failed_kept".into(),
                archive_dir: None,
                keep_worktree: true,
            });
        }
    };

    remove_worktree_and_branch(
        main_root,
        worktree_path,
        state.branch.as_deref(),
        base_branch,
    )?;
    cleanup_empty_managed_parents(main_root, worktree_path);
    let _ = store.append_event(
        &task.task_ref,
        None,
        "repo_steward.worktree_archived_and_removed",
        "exact",
        None,
        &json!({
            "worktree": worktree_path.to_string_lossy(),
            "branch": state.branch,
            "reason": reason,
            "archive_dir": arch.archive_dir.as_ref().map(|p| p.to_string_lossy().into_owned()),
        }),
    );
    Ok(SingleConvergeResult {
        action: "archived_and_removed".into(),
        archive_dir: arch.archive_dir,
        keep_worktree: false,
    })
}

fn converge_main_auto_branch(
    store: &Store,
    task: &model::TaskRow,
    main_root: &Path,
    main_canon: &Path,
    base_branch: &str,
    archive_root: &Path,
    protected: &HashSet<PathBuf>,
) -> Result<SingleConvergeResult> {
    let state = inspect_worktree_state(main_root, base_branch)?;
    let Some(branch) = state
        .branch
        .as_deref()
        .map(str::trim)
        .filter(|b| !b.is_empty())
    else {
        return Ok(SingleConvergeResult {
            action: "main_worktree".into(),
            archive_dir: None,
            keep_worktree: false,
        });
    };
    if !branch.starts_with(AUTO_CONVERGE_BRANCH_PREFIX) || branch == base_branch {
        return Ok(SingleConvergeResult {
            action: "main_worktree".into(),
            archive_dir: None,
            keep_worktree: false,
        });
    }
    if git_rev_parse(main_root, &format!("refs/heads/{base_branch}")).is_none() {
        let _ = store.append_event(
            &task.task_ref,
            None,
            "repo_steward.auto_branch_skipped",
            "exact",
            None,
            &json!({
                "repo_root": main_root.to_string_lossy(),
                "branch": branch,
                "base_branch": base_branch,
                "reason": "missing_base_branch",
            }),
        );
        return Ok(SingleConvergeResult {
            action: "auto_branch_missing_base_kept".into(),
            archive_dir: None,
            keep_worktree: true,
        });
    }

    // Gate 2: zero concurrency on main_root.
    if is_path_protected(main_canon, protected) {
        let _ = store.append_event(
            &task.task_ref,
            None,
            "repo_steward.auto_branch_skipped",
            "exact",
            None,
            &json!({
                "repo_root": main_root.to_string_lossy(),
                "branch": branch,
                "base_branch": base_branch,
                "reason": "protected_active",
            }),
        );
        return Ok(SingleConvergeResult {
            action: "auto_branch_protected_active".into(),
            archive_dir: None,
            keep_worktree: true,
        });
    }

    // Gate 3: clean working tree & no git operation in progress.
    if is_git_operation_in_progress(main_root) {
        let _ = store.append_event(
            &task.task_ref,
            None,
            "repo_steward.auto_branch_skipped",
            "exact",
            None,
            &json!({
                "repo_root": main_root.to_string_lossy(),
                "branch": branch,
                "base_branch": base_branch,
                "reason": "git_op_in_progress",
            }),
        );
        return Ok(SingleConvergeResult {
            action: "auto_branch_dirty_kept".into(),
            archive_dir: None,
            keep_worktree: true,
        });
    }
    if state.has_uncommitted || !state.untracked_files.is_empty() {
        let _ = store.append_event(
            &task.task_ref,
            None,
            "repo_steward.auto_branch_skipped",
            "exact",
            None,
            &json!({
                "repo_root": main_root.to_string_lossy(),
                "branch": branch,
                "base_branch": base_branch,
                "reason": "dirty_worktree",
                "has_uncommitted": state.has_uncommitted,
                "untracked_count": state.untracked_files.len(),
            }),
        );
        return Ok(SingleConvergeResult {
            action: "auto_branch_dirty_kept".into(),
            archive_dir: None,
            keep_worktree: true,
        });
    }

    // Empty auto-branch (0 commits ahead): switch back to base_branch and delete branch.
    if state.commits_ahead == 0 {
        if let Err(err) = git_checkout_branch(main_root, base_branch) {
            let _ = store.append_event(
                &task.task_ref,
                None,
                "repo_steward.auto_branch_skipped",
                "exact",
                None,
                &json!({
                    "repo_root": main_root.to_string_lossy(),
                    "branch": branch,
                    "base_branch": base_branch,
                    "reason": "checkout_failed",
                    "error": err,
                }),
            );
            return Ok(SingleConvergeResult {
                action: "auto_branch_checkout_failed_kept".into(),
                archive_dir: None,
                keep_worktree: true,
            });
        }
        let _ = Command::new("git")
            .args(["branch", "-D", branch])
            .current_dir(main_root)
            .output();
        let _ = store.append_event(
            &task.task_ref,
            None,
            "repo_steward.auto_branch_removed",
            "exact",
            None,
            &json!({
                "repo_root": main_root.to_string_lossy(),
                "branch": branch,
                "base_branch": base_branch,
                "reason": "no_commits_ahead",
            }),
        );
        return Ok(SingleConvergeResult {
            action: "auto_branch_removed_empty".into(),
            archive_dir: None,
            keep_worktree: false,
        });
    }

    // Gate 4: archive to /cold BEFORE merging or deleting the branch.
    let arch = match archive_worktree_before_remove(
        main_root,
        main_root,
        base_branch,
        &task.project,
        Some(&task.task_ref),
        Some(&task.title),
        "auto_branch_merged",
        archive_root,
    ) {
        Ok(arch) => arch,
        Err(err) => {
            let _ = store.append_event(
                &task.task_ref,
                None,
                "repo_steward.archive_failed",
                "exact",
                None,
                &json!({
                    "repo_root": main_root.to_string_lossy(),
                    "branch": branch,
                    "reason": "auto_branch_merged",
                    "error": err,
                }),
            );
            return Ok(SingleConvergeResult {
                action: "archive_failed_kept".into(),
                archive_dir: None,
                keep_worktree: true,
            });
        }
    };

    // Gate 5: checkout base_branch and safely merge; on conflict, abort & restore original branch.
    if let Err(err) = git_checkout_branch(main_root, base_branch) {
        let _ = store.append_event(
            &task.task_ref,
            None,
            "repo_steward.auto_branch_skipped",
            "exact",
            None,
            &json!({
                "repo_root": main_root.to_string_lossy(),
                "branch": branch,
                "base_branch": base_branch,
                "reason": "checkout_failed",
                "error": err,
            }),
        );
        return Ok(SingleConvergeResult {
            action: "auto_branch_checkout_failed_kept".into(),
            archive_dir: arch.archive_dir,
            keep_worktree: true,
        });
    }

    match merge_ref_into_main(main_root, branch) {
        Ok(strategy) => {
            let _ = Command::new("git")
                .args(["branch", "-D", branch])
                .current_dir(main_root)
                .output();
            let _ = store.append_event(
                &task.task_ref,
                None,
                "repo_steward.auto_branch_merged",
                "exact",
                None,
                &json!({
                    "repo_root": main_root.to_string_lossy(),
                    "branch": branch,
                    "base_branch": base_branch,
                    "strategy": strategy,
                    "archive_dir": arch.archive_dir.as_ref().map(|p| p.to_string_lossy().into_owned()),
                }),
            );
            Ok(SingleConvergeResult {
                action: "auto_branch_merged".into(),
                archive_dir: arch.archive_dir,
                keep_worktree: false,
            })
        }
        Err(err) => {
            abort_merge_if_in_progress(main_root);
            let _ = git_checkout_branch(main_root, branch);
            let _ = store.append_event(
                &task.task_ref,
                None,
                "repo_steward.merge_conflict",
                "exact",
                None,
                &json!({
                    "repo_root": main_root.to_string_lossy(),
                    "branch": branch,
                    "base_branch": base_branch,
                    "archive_dir": arch.archive_dir.as_ref().map(|p| p.to_string_lossy().into_owned()),
                    "error": err,
                }),
            );
            Ok(SingleConvergeResult {
                action: "merge_conflict_kept".into(),
                archive_dir: arch.archive_dir,
                keep_worktree: true,
            })
        }
    }
}

fn git_checkout_branch(repo_root: &Path, branch: &str) -> Result<()> {
    let out = Command::new("git")
        .args(["checkout", branch])
        .current_dir(repo_root)
        .output()
        .map_err(|e| format!("STEWARD_GIT_CHECKOUT_EXEC:{e}"))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_owned();
        return Err(format!("STEWARD_GIT_CHECKOUT_FAILED:{stderr}"));
    }
    Ok(())
}

fn auto_commit_worktree(worktree_path: &Path, title: &str, task_ref: &str) -> Result<()> {
    let add_out = Command::new("git")
        .args(["add", "-A"])
        .current_dir(worktree_path)
        .output()
        .map_err(|e| format!("STEWARD_GIT_ADD_EXEC:{e}"))?;
    if !add_out.status.success() {
        let stderr = String::from_utf8_lossy(&add_out.stderr).trim().to_owned();
        return Err(format!("STEWARD_GIT_ADD_FAILED:{stderr}"));
    }

    let cached_quiet = Command::new("git")
        .args(["diff", "--cached", "--quiet"])
        .current_dir(worktree_path)
        .status()
        .map_err(|e| format!("STEWARD_GIT_DIFF_CACHED:{e}"))?;
    if cached_quiet.success() {
        return Ok(());
    }

    let msg = concise_commit_message(title, task_ref);
    let commit_out = git_commit_command(worktree_path)
        .args(["commit", "-m", &msg])
        .output()
        .map_err(|e| format!("STEWARD_GIT_COMMIT_EXEC:{e}"))?;
    if !commit_out.status.success() {
        let stderr = String::from_utf8_lossy(&commit_out.stderr)
            .trim()
            .to_owned();
        return Err(format!("STEWARD_GIT_COMMIT_FAILED:{stderr}"));
    }
    Ok(())
}

fn merge_ref_into_main(main_root: &Path, merge_ref: &str) -> Result<&'static str> {
    let ff = Command::new("git")
        .args(["merge", "--ff-only", merge_ref])
        .current_dir(main_root)
        .output()
        .map_err(|e| format!("STEWARD_MERGE_FF_EXEC:{e}"))?;
    if ff.status.success() {
        return Ok("ff-only");
    }

    let merge = git_commit_command(main_root)
        .args(["merge", "--no-edit", merge_ref])
        .output()
        .map_err(|e| format!("STEWARD_MERGE_EXEC:{e}"))?;
    if merge.status.success() {
        return Ok("merge");
    }

    let stderr = String::from_utf8_lossy(&merge.stderr).trim().to_owned();
    let stdout = String::from_utf8_lossy(&merge.stdout).trim().to_owned();
    let detail = if !stderr.is_empty() { stderr } else { stdout };
    Err(format!("STEWARD_MERGE_CONFLICT:{detail}"))
}

fn abort_merge_if_in_progress(main_root: &Path) {
    let in_progress = Command::new("git")
        .args(["rev-parse", "-q", "--verify", "MERGE_HEAD"])
        .current_dir(main_root)
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false);
    if in_progress {
        let _ = Command::new("git")
            .args(["merge", "--abort"])
            .current_dir(main_root)
            .output();
    }
}

fn remove_worktree_and_branch(
    main_root: &Path,
    worktree_path: &Path,
    branch: Option<&str>,
    base_branch: &str,
) -> Result<()> {
    let remove = Command::new("git")
        .args([
            "worktree",
            "remove",
            "--force",
            &worktree_path.to_string_lossy(),
        ])
        .current_dir(main_root)
        .output()
        .map_err(|e| format!("STEWARD_WT_REMOVE_EXEC:{e}"))?;
    if !remove.status.success() && worktree_path.exists() {
        let _ = fs::remove_dir_all(worktree_path);
    }
    let _ = Command::new("git")
        .args(["worktree", "prune"])
        .current_dir(main_root)
        .output();

    if let Some(br) = branch.map(str::trim).filter(|b| !b.is_empty())
        && br != base_branch
        && !matches!(br, "main" | "master")
    {
        let _ = Command::new("git")
            .args(["branch", "-D", br])
            .current_dir(main_root)
            .output();
    }
    Ok(())
}

fn cleanup_empty_managed_parents(main_root: &Path, worktree_path: &Path) {
    let mut cur = worktree_path.parent();
    while let Some(dir) = cur {
        if canonical_or_raw(dir) == canonical_or_raw(main_root) {
            break;
        }
        let norm = dir.to_string_lossy().replace('\\', "/");
        if !MANAGED_WORKTREE_MARKERS.iter().any(|m| norm.contains(m)) {
            break;
        }
        if fs::remove_dir(dir).is_err() {
            break;
        }
        cur = dir.parent();
    }
}

// ---------------------------------------------------------------------------
// 4. Live Repo Snapshot (`FACTS.md`) reading & background JEV + DeepSeek sync
// ---------------------------------------------------------------------------

/// Read `<repo_root>/FACTS.md` for prompt injection, capped at 60 lines and 3600 chars.
/// Resolves enclosing git root (preferring the main repository root when inside a linked worktree),
/// and falls back to non-Git workspace directories (such as `/hot/orion-research/orion-microfm`).
pub const MAX_WORKSPACE_LAYOUT_CHARS: usize = 480;
const MAX_LAYOUT_L1_DIRS: usize = 16;
const MAX_LAYOUT_L2_DIRS_PER_L1: usize = 4;

fn is_skipped_layout_dir(name: &str) -> bool {
    if name.is_empty() {
        return true;
    }
    if name.starts_with('.') {
        return name != ".cargo";
    }
    matches!(
        name,
        "target" | "node_modules" | "__pycache__" | "DerivedData" | "venv" | "Pods"
    )
}

fn is_notable_layout_file(name: &str) -> bool {
    matches!(
        name,
        "Cargo.toml"
            | "Package.swift"
            | "pyproject.toml"
            | "package.json"
            | "Makefile"
            | "Justfile"
            | "CMakeLists.txt"
            | "AGENTS.md"
            | "FACTS.md"
            | "build.rs"
    )
}

fn is_broad_scan_root(path: &Path) -> bool {
    let raw = path.to_string_lossy();
    if raw == "/" || workspace_memory::is_node_root(&raw) {
        return true;
    }
    let canon = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    workspace_memory::default_scan_roots().into_iter().any(|r| {
        let rc = fs::canonicalize(&r).unwrap_or(r);
        rc == canon
    })
}

/// Build a deterministic, zero-LLM 2-level workspace directory & manifest skeleton
/// (`<= 480` chars) so CLI agents never guess renamed top-level directories
/// (`train-v04/` vs `train/`) or workspace `.venv/bin/python` paths on cold start.
pub fn read_workspace_layout_snapshot(workspace: &Path) -> Option<String> {
    if !workspace.is_dir() || is_broad_scan_root(workspace) {
        return None;
    }
    let git_root = workspace_memory::enclosing_git_root(workspace);
    let scan_root = git_root
        .as_deref()
        .filter(|r| !is_broad_scan_root(r))
        .unwrap_or(workspace);
    let main_repo = git_root
        .as_deref()
        .and_then(|gr| list_git_worktrees(gr).ok())
        .and_then(|list| list.into_iter().next())
        .map(|wt| wt.path)
        .filter(|main| canonical_or_raw(main) != canonical_or_raw(scan_root));
    let venv_py = crate::engine::config::resolve_workspace_venv(workspace)
        .map(|venv| crate::engine::config::workspace_venv_python(&venv));

    let entries = fs::read_dir(scan_root).ok()?;
    let mut l1_dirs: Vec<String> = Vec::new();
    let mut l1_files: Vec<String> = Vec::new();
    for entry in entries.flatten() {
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        let name = entry.file_name().to_string_lossy().into_owned();
        if ft.is_dir() {
            if !is_skipped_layout_dir(&name) {
                l1_dirs.push(name);
            }
        } else if (ft.is_file() || ft.is_symlink()) && is_notable_layout_file(&name) {
            l1_files.push(name);
        }
    }
    l1_dirs.sort();
    l1_files.sort();

    if l1_dirs.is_empty() && l1_files.is_empty() && venv_py.is_none() {
        return None;
    }

    let total_l1_dirs = l1_dirs.len();
    let mut formatted_dirs: Vec<String> = Vec::new();
    for dir_name in l1_dirs.into_iter().take(MAX_LAYOUT_L1_DIRS) {
        let mut l2_dirs: Vec<String> = Vec::new();
        if let Ok(sub_entries) = fs::read_dir(scan_root.join(&dir_name)) {
            for sub in sub_entries.flatten() {
                let Ok(sub_ft) = sub.file_type() else {
                    continue;
                };
                if sub_ft.is_dir() {
                    let sub_name = sub.file_name().to_string_lossy().into_owned();
                    if !is_skipped_layout_dir(&sub_name) {
                        l2_dirs.push(sub_name);
                    }
                }
            }
        }
        l2_dirs.sort();
        if l2_dirs.is_empty() {
            formatted_dirs.push(format!("{dir_name}/"));
        } else {
            let more = l2_dirs.len() > MAX_LAYOUT_L2_DIRS_PER_L1;
            let mut shown: Vec<String> = l2_dirs
                .into_iter()
                .take(MAX_LAYOUT_L2_DIRS_PER_L1)
                .map(|s| format!("{s}/"))
                .collect();
            if more {
                shown.push("…".to_owned());
            }
            formatted_dirs.push(format!("{dir_name}/ ({})", shown.join(", ")));
        }
    }
    if total_l1_dirs > MAX_LAYOUT_L1_DIRS {
        formatted_dirs.push("…".to_owned());
    }

    let mut lines: Vec<String> = Vec::new();
    if let Some(main) = main_repo {
        lines.push(format!("main_repo: {}", main.display()));
    }
    if let Some(py) = venv_py {
        lines.push(format!("venv: {}", py.display()));
    }
    if !formatted_dirs.is_empty() {
        lines.push(format!("dirs: {}", formatted_dirs.join(", ")));
    }
    if !l1_files.is_empty() {
        lines.push(format!("files: {}", l1_files.join(", ")));
    }
    clamp_facts_for_prompt(&lines.join("\n"), 8, MAX_WORKSPACE_LAYOUT_CHARS)
}

pub fn read_live_repo_facts(workspace: &Path) -> Option<String> {
    let candidate = if let Some(git_root) = workspace_memory::enclosing_git_root(workspace) {
        let main_root = list_git_worktrees(&git_root)
            .ok()
            .and_then(|list| list.into_iter().next())
            .map(|wt| wt.path);
        main_root
            .as_deref()
            .map(|m| m.join(FACTS_FILE_NAME))
            .filter(|p| p.is_file())
            .or_else(|| {
                let local = git_root.join(FACTS_FILE_NAME);
                local.is_file().then_some(local)
            })
    } else {
        non_git_workspace_facts_path(workspace)
    }?;

    let raw = fs::read_to_string(candidate).ok()?;
    clamp_facts_for_prompt(&raw, MAX_FACTS_LINES, MAX_FACTS_CHARS)
}

fn non_git_workspace_facts_path(workspace: &Path) -> Option<PathBuf> {
    let mut cur = Some(workspace);
    let mut depth = 0usize;
    while let Some(dir) = cur {
        let raw = dir.to_string_lossy();
        if raw == "/" || workspace_memory::is_node_root(&raw) {
            break;
        }
        let candidate = dir.join(FACTS_FILE_NAME);
        if candidate.is_file() {
            return Some(candidate);
        }
        depth += 1;
        if depth >= 4 {
            break;
        }
        cur = dir.parent();
    }
    None
}

pub fn clamp_facts_for_prompt(raw: &str, max_lines: usize, max_chars: usize) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let mut out = String::new();
    let mut used_chars = 0usize;
    for (idx, line) in trimmed.lines().enumerate() {
        if idx >= max_lines {
            break;
        }
        let line_chars = line.chars().count();
        let sep_chars = usize::from(!out.is_empty());
        if used_chars + sep_chars + line_chars > max_chars {
            let remaining = max_chars.saturating_sub(used_chars + sep_chars);
            if remaining > 0 {
                if !out.is_empty() {
                    out.push('\n');
                }
                let partial: String = line.chars().take(remaining).collect();
                out.push_str(partial.trim_end());
            }
            break;
        }
        if !out.is_empty() {
            out.push('\n');
            used_chars += 1;
        }
        out.push_str(line);
        used_chars += line_chars;
    }
    let final_text = out.trim().to_owned();
    (!final_text.is_empty()).then_some(final_text)
}

/// Fast System 1 (JEV) gate deciding whether a completed task altered durable repo facts.
/// Falls back to conservative local heuristics when JEV is unconfigured or unreachable.
pub fn evaluate_facts_change_gate(
    config: &SupervisorConfig,
    existing_facts: &str,
    diff_stat: &str,
    changed_files: &[String],
    task_title: &str,
    result_summary: &str,
) -> FactsGateDecision {
    if diff_stat.trim().is_empty() && changed_files.is_empty() {
        return FactsGateDecision {
            changed: false,
            source: "heuristic".into(),
            reason: "no repository diff".into(),
        };
    }

    if let Some(api_key) = config
        .typesafe_api_key
        .as_deref()
        .filter(|k| !k.trim().is_empty())
    {
        let client = JevClient::new(api_key.to_owned()).with_model(config.jev_model.clone());
        let state = json!({
            "task_title": task_title.chars().take(180).collect::<String>(),
            "diff_stat": diff_stat.chars().take(1600).collect::<String>(),
            "changed_files": changed_files.iter().take(40).collect::<Vec<_>>(),
            "result_summary": result_summary.chars().take(1400).collect::<String>(),
            "existing_facts_present": !existing_facts.trim().is_empty(),
            "existing_facts_preview": existing_facts.chars().take(1600).collect::<String>(),
        });
        let mut criteria = BTreeMap::new();
        criteria.insert(
            "FACT_CHANGED".to_owned(),
            json!(
                "Core directory layout/modules/entry points, environment/data/cache paths, deployed version/schema/runtime state, or key architecture/experiment conclusions changed and FACTS.md should be updated."
            ),
        );
        criteria.insert(
            "NO_FACT_CHANGE".to_owned(),
            json!(
                "Routine small fix, style/UI tweak, refactor, unit test addition, or inspection that does not change high-level repo architecture, paths, schemas, versions, or key conclusions."
            ),
        );
        let mut questions = BTreeMap::new();
        questions.insert(
            "fact_gate".to_owned(),
            JevQuestion::Choice {
                instructions: json!(
                    "Determine whether this task changed durable repository facts tracked in FACTS.md."
                ),
                criteria,
            },
        );
        questions.insert(
            "needs_facts_sync".to_owned(),
            JevQuestion::Noul {
                instructions: json!(
                    "Should FACTS.md be rewritten in-place to reflect these changes?"
                ),
                criteria: Some(NoulCriteria {
                    when_true: json!(
                        "New/removed core module, binary, schema, data/build path, service contract, or major validated conclusion."
                    ),
                    when_false: json!(
                        "Minor bugfix, formatting, test-only tweak, UI polish, or ephemeral work."
                    ),
                }),
            },
        );

        if let Ok(resp) = client.evaluate(state, questions) {
            let (choice, conf) = match resp.answers.get("fact_gate") {
                Some(JevAnswer::Choice {
                    choice, confidence, ..
                }) => (choice.as_str(), *confidence),
                _ => ("NO_FACT_CHANGE", 0.0),
            };
            let noul = match resp.answers.get("needs_facts_sync") {
                Some(JevAnswer::Noul { noul }) => *noul,
                _ => 0.0,
            };
            let changed = choice == "FACT_CHANGED" && (conf >= 0.65 || noul >= 0.65);
            return FactsGateDecision {
                changed,
                source: "jev".into(),
                reason: format!("jev={choice}@{conf:.2}, noul={noul:.2}"),
            };
        }
    }

    let changed = heuristic_facts_changed(existing_facts, diff_stat, changed_files, result_summary);
    FactsGateDecision {
        changed,
        source: "heuristic".into(),
        reason: if changed {
            "structural/config/path change detected".into()
        } else {
            "routine change skipped by conservative heuristic".into()
        },
    }
}

/// Conservative offline fallback when JEV is unavailable.
pub fn heuristic_facts_changed(
    existing_facts: &str,
    diff_stat: &str,
    changed_files: &[String],
    result_summary: &str,
) -> bool {
    if diff_stat.trim().is_empty() && changed_files.is_empty() {
        return false;
    }
    let only_facts = !changed_files.is_empty()
        && changed_files
            .iter()
            .all(|entry| entry.trim().ends_with(FACTS_FILE_NAME));
    if only_facts {
        return false;
    }

    // Structural file additions/deletions or key manifest/schema/service changes.
    for entry in changed_files {
        let lower = entry.to_ascii_lowercase();
        let is_add_or_delete =
            entry.starts_with("A\t") || entry.starts_with("D\t") || entry.starts_with("R");
        if is_add_or_delete
            && (lower.contains("src/")
                || lower.contains("bin/")
                || lower.contains("scripts/")
                || lower.contains("systemd/")
                || lower.contains("launchd/"))
        {
            return true;
        }
        if lower.contains("cargo.toml")
            || lower.contains("package.swift")
            || lower.contains("package.json")
            || lower.contains("source-policy.json")
            || lower.contains("migration")
            || lower.contains("schema")
            || lower.contains("systemd/")
            || lower.contains("launchd/")
            || lower.contains("dockerfile")
            || lower.contains("agents.md")
        {
            return true;
        }
    }

    // If FACTS.md does not exist yet and multiple files changed, allow bootstrap.
    if existing_facts.trim().is_empty() && changed_files.len() >= 3 {
        return true;
    }

    // Strong architectural/path/version keywords in result summary paired with multi-file diff.
    if changed_files.len() >= 3 {
        let lower_res = result_summary.to_ascii_lowercase();
        if [
            "schema",
            "migration",
            "new module",
            "新增模块",
            "target-dir",
            "endpoint",
            "端口",
            "数据路径",
            "架构",
        ]
        .iter()
        .any(|kw| lower_res.contains(kw))
        {
            return true;
        }
    }

    false
}

/// Normalize and strictly validate DeepSeek's `FACTS.md` output:
/// - strips markdown code fences
/// - requires all 4 fixed sections
/// - enforces <= 60 lines and <= 3600 chars hard ceilings
pub fn normalize_and_validate_facts_markdown(raw: &str) -> Result<String> {
    let mut text = raw.trim().to_owned();
    if let Some(rest) = text.strip_prefix("```") {
        let rest = rest.split_once('\n').map(|(_, body)| body).unwrap_or(rest);
        text = rest
            .trim_end()
            .strip_suffix("```")
            .unwrap_or(rest)
            .trim()
            .to_owned();
    }
    if text.is_empty() {
        return Err("FACTS_EMPTY_OUTPUT".into());
    }
    for section in REQUIRED_FACTS_SECTIONS {
        if !text.lines().any(|l| l.trim() == section) {
            return Err(format!("FACTS_MISSING_SECTION:{section}"));
        }
    }
    let lines: Vec<&str> = text.lines().collect();
    if lines.len() > MAX_FACTS_LINES {
        return Err(format!("FACTS_EXCEEDS_MAX_LINES:{}", lines.len()));
    }
    let mut normalized = lines.join("\n").trim_end().to_owned();
    let char_count = normalized.chars().count();
    if char_count > MAX_FACTS_CHARS {
        return Err(format!("FACTS_EXCEEDS_MAX_CHARS:{char_count}"));
    }
    normalized.push('\n');
    Ok(normalized)
}

/// Distill an updated in-place `FACTS.md` snapshot via System 2 (OpenCode Go / DeepSeek).
pub fn distill_facts_snapshot(
    config: &SupervisorConfig,
    project: &str,
    task_ref: &str,
    existing_facts: &str,
    diff_stat: &str,
    changed_files: &[String],
    task_title: &str,
    result_summary: &str,
) -> Result<Option<String>> {
    let Some(api_key) = config
        .opencode_go_api_key
        .as_deref()
        .filter(|k| !k.trim().is_empty())
    else {
        return Ok(None);
    };

    let client =
        OpenCodeGoClient::new(api_key.to_owned()).with_model(config.opencode_model.clone());
    let sys = "You maintain a repository's live root FACTS.md snapshot for coding agents.\n\
        Rules (STRICT):\n\
        - Output ONLY raw Markdown (no ``` fences, no commentary).\n\
        - Use EXACTLY these 4 level-2 headings in order:\n\
          ## Core Modules & Entry Points\n\
          ## Environment & Data Paths\n\
          ## Current Version & Runtime State\n\
          ## Key Decisions & Conclusions\n\
        - IN-PLACE OVERWRITE ONLY: update or replace outdated bullets in place.\n\
        - NEVER append dated changelog entries, timestamps, or chronological logs.\n\
        - HARD LIMIT: total output MUST be <= 60 lines and <= 3200 characters (aim for 25-45 crisp lines); every bullet MUST be a complete sentence and never stop mid-line.\n\
        - Preserve still-accurate facts from the existing FACTS.md; integrate verified new facts from the latest diff/result.";

    let files_list = changed_files
        .iter()
        .take(50)
        .cloned()
        .collect::<Vec<_>>()
        .join("\n");
    let user = format!(
        "project: {project}\ntask_ref: {task_ref}\ntask_title: {task_title}\n\n\
         [Existing FACTS.md]\n{}\n\n\
         [Changed Files]\n{}\n\n\
         [Git Diff Stat]\n{}\n\n\
         [Task Result Summary]\n{}",
        if existing_facts.trim().is_empty() {
            "(none yet — initialize concisely)"
        } else {
            existing_facts
        },
        files_list,
        diff_stat.chars().take(2000).collect::<String>(),
        result_summary.chars().take(2400).collect::<String>(),
    );

    let session_id = format!("loop-facts-sync-{task_ref}");
    let completion = client.chat(
        &session_id,
        &[ChatMessage::system(sys), ChatMessage::user(user)],
        &[],
        Some(6400),
    )?;
    if completion.finish_reason.eq_ignore_ascii_case("length") {
        return Err("FACTS_TRUNCATED_BY_MAX_TOKENS".into());
    }
    let raw = completion.content.unwrap_or_default();
    let validated = normalize_and_validate_facts_markdown(&raw)?;
    Ok(Some(validated))
}

/// Atomically write `<repo_root>/FACTS.md` and commit ONLY `FACTS.md` via
/// `git add -- FACTS.md && git commit --only -- FACTS.md -m "chore(facts): sync repo snapshot"`
/// without sweeping any other staged or dirty files into the commit.
///
/// Returns `Ok(true)` if a new commit was created, `Ok(false)` if content was unchanged
/// or the repo is mid-merge/rebase.
pub fn write_and_commit_facts_md(repo_root: &Path, new_content: &str) -> Result<bool> {
    if is_git_operation_in_progress(repo_root) {
        return Ok(false);
    }

    let normalized = normalize_and_validate_facts_markdown(new_content)?;
    let facts_path = repo_root.join(FACTS_FILE_NAME);
    if let Ok(existing) = fs::read_to_string(&facts_path)
        && existing.trim() == normalized.trim()
    {
        return Ok(false);
    }

    write_bytes_atomic(&facts_path, normalized.as_bytes())?;

    let status_out = Command::new("git")
        .args(["status", "--porcelain", "--", FACTS_FILE_NAME])
        .current_dir(repo_root)
        .output()
        .map_err(|e| format!("FACTS_GIT_STATUS_EXEC:{e}"))?;
    if !status_out.status.success() {
        let stderr = String::from_utf8_lossy(&status_out.stderr)
            .trim()
            .to_owned();
        return Err(format!("FACTS_GIT_STATUS_FAILED:{stderr}"));
    }
    if String::from_utf8_lossy(&status_out.stdout)
        .trim()
        .is_empty()
    {
        return Ok(false);
    }

    let add_out = Command::new("git")
        .args(["add", "--", FACTS_FILE_NAME])
        .current_dir(repo_root)
        .output()
        .map_err(|e| format!("FACTS_GIT_ADD_EXEC:{e}"))?;
    if !add_out.status.success() {
        let stderr = String::from_utf8_lossy(&add_out.stderr).trim().to_owned();
        return Err(format!("FACTS_GIT_ADD_FAILED:{stderr}"));
    }

    let commit_out = git_commit_command(repo_root)
        .args([
            "commit",
            "--only",
            "-m",
            "chore(facts): sync repo snapshot",
            "--",
            FACTS_FILE_NAME,
        ])
        .output()
        .map_err(|e| format!("FACTS_GIT_COMMIT_EXEC:{e}"))?;
    if !commit_out.status.success() {
        let stderr = String::from_utf8_lossy(&commit_out.stderr)
            .trim()
            .to_owned();
        return Err(format!("FACTS_GIT_COMMIT_FAILED:{stderr}"));
    }
    Ok(true)
}

/// Non-blocking background sync of `<repo_root>/FACTS.md` after a task completes.
pub fn spawn_background_facts_sync(
    repo_root: PathBuf,
    project: String,
    task_ref: String,
    task_title: String,
    prompt: String,
    result_text: String,
) {
    if cfg!(test) {
        return;
    }
    std::thread::spawn(move || {
        let config = SupervisorConfig::load();
        let (diff_stat, changed_files) = collect_recent_repo_changes(&repo_root);
        let existing_facts =
            fs::read_to_string(repo_root.join(FACTS_FILE_NAME)).unwrap_or_default();
        let clean_prompt = memory::strip_injected_memory_prefix(&prompt);
        let summary = if result_text.trim().is_empty() {
            clean_prompt.to_owned()
        } else {
            result_text
        };

        let decision = evaluate_facts_change_gate(
            &config,
            &existing_facts,
            &diff_stat,
            &changed_files,
            &task_title,
            &summary,
        );
        if !decision.changed {
            return;
        }
        if let Ok(Some(updated_md)) = distill_facts_snapshot(
            &config,
            &project,
            &task_ref,
            &existing_facts,
            &diff_stat,
            &changed_files,
            &task_title,
            &summary,
        ) {
            let _ = write_and_commit_facts_md(&repo_root, &updated_md);
        }
    });
}

/// Human-readable Chinese description for a `repo_steward` convergence action.
pub fn describe_convergence_action(action: &str, archive_dir: Option<&Path>) -> String {
    match action {
        "merged_and_removed" => "已自动合并至主分支并清理 worktree".into(),
        "removed_empty" => "无代码变更，已清理空 worktree".into(),
        "merge_conflict_kept" => "合并冲突，已中止合并并保留 worktree 供人工处理".into(),
        "archived_and_removed" => match archive_dir {
            Some(dir) => format!("已归档至冷盘 ({}) 并清理 worktree", dir.display()),
            None => "已归档至冷盘并清理 worktree".into(),
        },
        "archive_failed_kept" => "归档失败，已保留 worktree".into(),
        "protected_active" => "仍有活跃任务引用，暂保留 worktree".into(),
        "not_git_repo" => "非 Git 仓库，跳过收敛".into(),
        "not_task_worktree" => "主工作区，无需收敛".into(),
        other => other.to_owned(),
    }
}

/// Unified task completion hook invoked from `Store::finish` (and immediate cancel).
pub fn on_task_finished(
    store: &Store,
    task_ref: &str,
    final_state: &str,
    result_text: Option<&str>,
) -> Option<ConvergeOutcome> {
    let Ok(Some(task)) = store.get_task(task_ref) else {
        return None;
    };
    let options = StewardOptions {
        archive_root_override: None,
        allow_remote_sync: !cfg!(test),
    };
    let converge = converge_and_sweep_worktrees(store, &task, final_state, &options).ok();
    if final_state == model::TASK_COMPLETED
        && let Some(outcome) = converge.as_ref()
        && let Some(main_root) = outcome.main_repo_root.clone()
    {
        spawn_background_facts_sync(
            main_root,
            task.project,
            task.task_ref,
            task.title,
            task.prompt,
            result_text.unwrap_or("").to_owned(),
        );
    }
    converge
}

// ---------------------------------------------------------------------------
// 5. Git & filesystem helpers
// ---------------------------------------------------------------------------

pub fn list_git_worktrees(dir: &Path) -> Result<Vec<WorktreeInfo>> {
    let out = Command::new("git")
        .args(["worktree", "list", "--porcelain"])
        .current_dir(dir)
        .output()
        .map_err(|e| format!("GIT_WORKTREE_LIST_EXEC:{e}"))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_owned();
        return Err(format!("GIT_WORKTREE_LIST_FAILED:{stderr}"));
    }
    let text = String::from_utf8_lossy(&out.stdout);
    Ok(parse_worktree_porcelain(&text))
}

fn parse_worktree_porcelain(raw: &str) -> Vec<WorktreeInfo> {
    let mut list = Vec::new();
    let mut current: Option<WorktreeInfo> = None;

    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            if let Some(wt) = current.take() {
                list.push(wt);
            }
            continue;
        }
        if let Some(path) = trimmed.strip_prefix("worktree ") {
            if let Some(wt) = current.take() {
                list.push(wt);
            }
            current = Some(WorktreeInfo {
                path: PathBuf::from(path.trim()),
                head: None,
                branch: None,
                is_main: list.is_empty(),
                locked: false,
                prunable: false,
            });
        } else if let Some(ref mut wt) = current {
            if let Some(sha) = trimmed.strip_prefix("HEAD ") {
                wt.head = Some(sha.trim().to_owned());
            } else if let Some(br) = trimmed.strip_prefix("branch ") {
                let short = br.trim().strip_prefix("refs/heads/").unwrap_or(br.trim());
                wt.branch = Some(short.to_owned());
            } else if trimmed == "locked" || trimmed.starts_with("locked ") {
                wt.locked = true;
            } else if trimmed == "prunable" || trimmed.starts_with("prunable ") {
                wt.prunable = true;
            }
        }
    }
    if let Some(wt) = current {
        list.push(wt);
    }
    list
}

pub fn detect_default_branch(main_root: &Path, main_wt_branch: Option<&str>) -> String {
    if let Some(br) = main_wt_branch
        .map(str::trim)
        .filter(|b| !b.is_empty() && !b.starts_with(AUTO_CONVERGE_BRANCH_PREFIX))
    {
        return br.to_owned();
    }
    if let Ok(out) = Command::new("git")
        .args(["symbolic-ref", "--short", "HEAD"])
        .current_dir(main_root)
        .output()
        && out.status.success()
    {
        let br = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        if !br.is_empty() && !br.starts_with(AUTO_CONVERGE_BRANCH_PREFIX) {
            return br;
        }
    }
    if let Ok(out) = Command::new("git")
        .args(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"])
        .current_dir(main_root)
        .output()
        && out.status.success()
    {
        let raw = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        let stripped = raw.strip_prefix("origin/").unwrap_or(&raw);
        if !stripped.is_empty() {
            return stripped.to_owned();
        }
    }
    for candidate in ["main", "master"] {
        if git_rev_parse(main_root, &format!("refs/heads/{candidate}")).is_some() {
            return candidate.to_owned();
        }
    }
    "main".to_owned()
}

pub fn inspect_worktree_state(worktree_path: &Path, base_branch: &str) -> Result<WorktreeState> {
    let branch = Command::new("git")
        .args(["symbolic-ref", "--short", "HEAD"])
        .current_dir(worktree_path)
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
        .filter(|s| !s.is_empty());

    let head_sha = git_rev_parse(worktree_path, "HEAD");

    let commits_ahead = Command::new("git")
        .args(["rev-list", "--count", &format!("{base_branch}..HEAD")])
        .current_dir(worktree_path)
        .output()
        .ok()
        .filter(|o| o.status.success())
        .and_then(|o| {
            String::from_utf8_lossy(&o.stdout)
                .trim()
                .parse::<usize>()
                .ok()
        })
        .unwrap_or(0);

    let tracked_status = Command::new("git")
        .args(["status", "--porcelain", "--untracked-files=no"])
        .current_dir(worktree_path)
        .output()
        .map_err(|e| format!("GIT_STATUS_EXEC:{e}"))?;
    let has_uncommitted = !String::from_utf8_lossy(&tracked_status.stdout)
        .trim()
        .is_empty();

    let untracked_out = Command::new("git")
        .args(["ls-files", "--others", "--exclude-standard", "-z"])
        .current_dir(worktree_path)
        .output()
        .map_err(|e| format!("GIT_UNTRACKED_EXEC:{e}"))?;
    let mut untracked_files = Vec::new();
    if untracked_out.status.success() {
        for raw in untracked_out
            .stdout
            .split(|b| *b == 0)
            .filter(|b| !b.is_empty())
        {
            if let Ok(rel) = std::str::from_utf8(raw)
                && !is_ignored_untracked_path(rel)
            {
                untracked_files.push(rel.to_owned());
            }
        }
    }

    Ok(WorktreeState {
        branch,
        head_sha,
        commits_ahead,
        has_uncommitted,
        untracked_files,
    })
}

fn is_ignored_untracked_path(rel: &str) -> bool {
    Path::new(rel).components().any(|comp| match comp {
        Component::Normal(seg) => {
            let name = seg.to_string_lossy();
            IGNORED_UNTRACKED_DIRS.iter().any(|d| *d == name)
        }
        _ => false,
    })
}

fn is_managed_worktree_path(path: &Path) -> bool {
    let norm = path.to_string_lossy().replace('\\', "/");
    MANAGED_WORKTREE_MARKERS.iter().any(|m| norm.contains(m))
}

fn is_path_protected(canon_path: &Path, protected: &HashSet<PathBuf>) -> bool {
    protected.iter().any(|p| canonical_or_raw(p) == canon_path)
}

fn canonical_or_raw(path: &Path) -> PathBuf {
    fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

fn git_rev_parse(dir: &Path, rev: &str) -> Option<String> {
    let out = Command::new("git")
        .args(["rev-parse", "--verify", rev])
        .current_dir(dir)
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let sha = String::from_utf8_lossy(&out.stdout).trim().to_owned();
    (!sha.is_empty()).then_some(sha)
}

fn is_git_operation_in_progress(repo_root: &Path) -> bool {
    for sentinel in [
        "MERGE_HEAD",
        "REBASE_HEAD",
        "CHERRY_PICK_HEAD",
        "BISECT_LOG",
    ] {
        if git_rev_parse(repo_root, sentinel).is_some() {
            return true;
        }
    }
    false
}

fn git_commit_command(dir: &Path) -> Command {
    let mut cmd = Command::new("git");
    cmd.current_dir(dir);
    let has_name = Command::new("git")
        .args(["config", "user.name"])
        .current_dir(dir)
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| !String::from_utf8_lossy(&o.stdout).trim().is_empty())
        .unwrap_or(false);
    let has_email = Command::new("git")
        .args(["config", "user.email"])
        .current_dir(dir)
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| !String::from_utf8_lossy(&o.stdout).trim().is_empty())
        .unwrap_or(false);
    if !has_name {
        cmd.env("GIT_AUTHOR_NAME", "Loop Repo Steward")
            .env("GIT_COMMITTER_NAME", "Loop Repo Steward");
    }
    if !has_email {
        cmd.env("GIT_AUTHOR_EMAIL", "loop-steward@local")
            .env("GIT_COMMITTER_EMAIL", "loop-steward@local");
    }
    cmd
}

fn collect_recent_repo_changes(repo_root: &Path) -> (String, Vec<String>) {
    let mut stat_parts = Vec::new();
    let mut files = Vec::new();

    if let Ok(out) = Command::new("git")
        .args([
            "show",
            "-m",
            "--first-parent",
            "--stat",
            "--oneline",
            "-n",
            "1",
            "HEAD",
        ])
        .current_dir(repo_root)
        .output()
        && out.status.success()
    {
        let text = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        if !text.is_empty() {
            stat_parts.push(text);
        }
    }
    if let Ok(out) = Command::new("git")
        .args([
            "diff-tree",
            "-m",
            "--first-parent",
            "--no-commit-id",
            "--name-status",
            "-r",
            "HEAD",
        ])
        .current_dir(repo_root)
        .output()
        && out.status.success()
    {
        for line in String::from_utf8_lossy(&out.stdout).lines() {
            let trimmed = line.trim();
            if !trimmed.is_empty() {
                files.push(trimmed.to_owned());
            }
        }
    }
    if let Ok(out) = Command::new("git")
        .args(["diff", "--stat"])
        .current_dir(repo_root)
        .output()
        && out.status.success()
    {
        let text = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        if !text.is_empty() {
            stat_parts.push(text);
        }
    }
    if let Ok(out) = Command::new("git")
        .args(["status", "--porcelain"])
        .current_dir(repo_root)
        .output()
        && out.status.success()
    {
        for line in String::from_utf8_lossy(&out.stdout).lines() {
            let trimmed = line.trim();
            if !trimmed.is_empty() {
                files.push(trimmed.to_owned());
            }
        }
    }

    (stat_parts.join("\n"), files)
}

fn concise_commit_message(title: &str, task_ref: &str) -> String {
    let cleaned: String = title
        .lines()
        .next()
        .unwrap_or("")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(72)
        .collect();
    let trimmed = cleaned.trim();
    if trimmed.is_empty() {
        format!("chore(steward): commit task {task_ref}")
    } else {
        format!("chore(steward): {trimmed}")
    }
}

fn sanitize_path_segment(raw: &str, fallback: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.') {
                c
            } else {
                '-'
            }
        })
        .collect();
    let collapsed = cleaned.trim_matches(|c| c == '.' || c == '-' || c == '_');
    if collapsed.is_empty() {
        fallback.to_owned()
    } else {
        collapsed.chars().take(64).collect()
    }
}

fn shell_quote(s: &str) -> String {
    if s.chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '/' | '.' | '-' | '_' | ':'))
    {
        s.to_owned()
    } else {
        format!("'{}'", s.replace('\'', "'\\''"))
    }
}

fn write_bytes_atomic(path: &Path, content: &[u8]) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("STEWARD_MKDIR:{e}"))?;
    }
    let seq = ATOMIC_SEQ.fetch_add(1, Ordering::Relaxed);
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("steward.tmp");
    let tmp = path.with_file_name(format!(".{file_name}.tmp.{}.{seq}", std::process::id()));
    fs::write(&tmp, content).map_err(|e| format!("STEWARD_WRITE:{e}"))?;
    fs::rename(&tmp, path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("STEWARD_RENAME:{e}")
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::store::{CampaignCreate, CampaignRoundCreate, Finish, SubmitRequest};
    use flate2::read::GzDecoder;
    use std::io::Read;

    fn run_git(dir: &Path, args: &[&str]) -> String {
        let out = Command::new("git")
            .args(args)
            .current_dir(dir)
            .env("GIT_AUTHOR_NAME", "Test User")
            .env("GIT_AUTHOR_EMAIL", "test@local")
            .env("GIT_COMMITTER_NAME", "Test User")
            .env("GIT_COMMITTER_EMAIL", "test@local")
            .output()
            .expect("git exec");
        assert!(
            out.status.success(),
            "git {:?} failed in {}:\nstdout: {}\nstderr: {}",
            args,
            dir.display(),
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stdout).trim().to_owned()
    }

    fn init_test_repo(dir: &Path) -> PathBuf {
        let repo = dir.join("repo");
        fs::create_dir_all(&repo).unwrap();
        run_git(&repo, &["init", "-b", "main"]);
        fs::write(repo.join("README.md"), "# demo\n").unwrap();
        fs::write(repo.join("shared.txt"), "line1\nline2\n").unwrap();
        run_git(&repo, &["add", "."]);
        run_git(&repo, &["commit", "-m", "initial commit"]);
        fs::canonicalize(&repo).unwrap_or(repo)
    }

    fn add_worktree(repo: &Path, rel_path: &str, branch: &str) -> PathBuf {
        let wt = repo.join(rel_path);
        if let Some(parent) = wt.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        run_git(
            repo,
            &[
                "worktree",
                "add",
                "-b",
                branch,
                &wt.to_string_lossy(),
                "main",
            ],
        );
        fs::canonicalize(&wt).unwrap_or(wt)
    }

    fn open_test_store(dir: &Path) -> Store {
        Store::open(&dir.join("engine.sqlite3")).unwrap()
    }

    fn create_finished_task(
        store: &Store,
        workspace: &Path,
        title: &str,
        state: &str,
    ) -> model::TaskRow {
        let task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: workspace.to_string_lossy().into_owned(),
                prompt: format!("work on {title}"),
                title: Some(title.into()),
                project: Some("demo-proj".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some(model::MODE_STDIO.into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        let exec_ref = format!("exec_{}", task.task_ref);
        assert!(store.claim(&task.task_ref, &exec_ref).unwrap());
        let conn = rusqlite::Connection::open(store.path()).unwrap();
        conn.execute(
            "UPDATE tasks SET state = ?1, stage = ?1 WHERE task_ref = ?2",
            rusqlite::params![state, &task.task_ref],
        )
        .unwrap();
        conn.execute(
            "UPDATE executions SET state = ?1 WHERE execution_ref = ?2",
            rusqlite::params![state, &exec_ref],
        )
        .unwrap();
        store.get_task(&task.task_ref).unwrap().unwrap()
    }

    fn sample_valid_facts(version_note: &str) -> String {
        format!(
            "# Demo Facts\n\n\
             ## Core Modules & Entry Points\n\
             - `src/main.rs`: CLI entry point.\n\n\
             ## Environment & Data Paths\n\
             - Cache: `/work/cache/demo`.\n\n\
             ## Current Version & Runtime State\n\
             - State: {version_note}\n\n\
             ## Key Decisions & Conclusions\n\
             - Keep repo clean via Repo Steward.\n"
        )
    }

    #[test]
    fn empty_worktree_is_removed_without_heavy_archive() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = init_test_repo(tmp.path());
        let archive_root = tmp.path().join("cold-archive");
        let wt = add_worktree(&repo, ".loop/worktrees/empty-run", "feat/empty-run");
        let store = open_test_store(tmp.path());

        let task = create_finished_task(&store, &wt, "Readonly inspection", model::TASK_COMPLETED);

        let outcome = converge_and_sweep_worktrees(
            &store,
            &task,
            model::TASK_COMPLETED,
            &StewardOptions {
                archive_root_override: Some(archive_root.clone()),
                allow_remote_sync: false,
            },
        )
        .unwrap();

        assert_eq!(outcome.task_worktree_action, "removed_empty");
        assert!(outcome.archive_dir.is_none());
        assert!(!wt.exists(), "empty worktree directory should be removed");
        assert!(
            !archive_root.exists(),
            "no heavy archive should be created for empty worktree"
        );
        let branches = run_git(&repo, &["branch", "--list", "feat/empty-run"]);
        assert!(branches.is_empty(), "temporary branch should be deleted");
    }

    #[test]
    fn archive_worktree_produces_bundle_patch_tar_meta_and_restores_cleanly() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = init_test_repo(tmp.path());
        let archive_root = tmp.path().join("cold-archive");
        let wt = add_worktree(&repo, ".loop/worktrees/rich-work", "feat/rich-work");

        // 1. Committed work ahead of main.
        fs::write(wt.join("feature.rs"), "pub fn answer() -> u32 { 42 }\n").unwrap();
        run_git(&wt, &["add", "feature.rs"]);
        run_git(&wt, &["commit", "-m", "add feature"]);

        // 2. Tracked uncommitted modification.
        fs::write(wt.join("README.md"), "# demo updated uncommitted\n").unwrap();

        // 3. Untracked files (plus excluded target/ and node_modules/).
        fs::write(wt.join("notes.txt"), "important untracked note\n").unwrap();
        fs::create_dir_all(wt.join("target/debug")).unwrap();
        fs::write(wt.join("target/debug/huge.bin"), "ignore me").unwrap();
        fs::create_dir_all(wt.join("node_modules/pkg")).unwrap();
        fs::write(wt.join("node_modules/pkg/index.js"), "ignore me too").unwrap();

        let outcome = archive_worktree_before_remove(
            &repo,
            &wt,
            "main",
            "demo-proj",
            Some("tsk_rich"),
            Some("Rich archive test"),
            "failed",
            &archive_root,
        )
        .unwrap();

        assert!(!outcome.skipped_empty);
        let dir = outcome.archive_dir.expect("archive_dir");
        let meta = outcome.meta.expect("meta");
        assert_eq!(meta.task_ref.as_deref(), Some("tsk_rich"));
        assert_eq!(meta.commits_ahead, 1);
        assert_eq!(meta.reason, "failed");
        assert_eq!(meta.branch_bundle.as_deref(), Some("branch.bundle"));
        assert_eq!(meta.uncommitted_patch.as_deref(), Some("uncommitted.patch"));
        assert_eq!(meta.untracked_tar_gz.as_deref(), Some("untracked.tar.gz"));
        assert_eq!(meta.untracked_count, 1);

        let bundle = dir.join("branch.bundle");
        let patch = dir.join("uncommitted.patch");
        let tar_gz = dir.join("untracked.tar.gz");
        let meta_file = dir.join("meta.json");
        assert!(bundle.is_file() && fs::metadata(&bundle).unwrap().len() > 0);
        assert!(patch.is_file() && fs::metadata(&patch).unwrap().len() > 0);
        assert!(tar_gz.is_file() && fs::metadata(&tar_gz).unwrap().len() > 0);
        assert!(meta_file.is_file() && fs::metadata(&meta_file).unwrap().len() > 0);

        // Verify meta.json parses back cleanly.
        let parsed: ArchiveMeta = serde_json::from_slice(&fs::read(&meta_file).unwrap()).unwrap();
        assert_eq!(parsed.project, "demo-proj");
        assert!(!parsed.restore_commands.is_empty());

        // Verify uncommitted.patch contains the README diff.
        let patch_text = fs::read_to_string(&patch).unwrap();
        assert!(patch_text.contains("demo updated uncommitted"));

        // Verify untracked.tar.gz includes notes.txt and excludes target/ & node_modules/.
        let gz = GzDecoder::new(fs::File::open(&tar_gz).unwrap());
        let mut archive = tar::Archive::new(gz);
        let mut entries = Vec::new();
        for entry in archive.entries().unwrap() {
            let mut e = entry.unwrap();
            let p = e.path().unwrap().to_string_lossy().into_owned();
            let mut body = String::new();
            e.read_to_string(&mut body).unwrap();
            entries.push((p, body));
        }
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].0, "notes.txt");
        assert!(entries[0].1.contains("important untracked note"));

        // Remove worktree & branch, then verify complete restoration from branch.bundle into main repo!
        remove_worktree_and_branch(&repo, &wt, Some("feat/rich-work"), "main").unwrap();
        assert!(!wt.exists());
        run_git(
            &repo,
            &[
                "fetch",
                &bundle.to_string_lossy(),
                "HEAD:refs/heads/restored-rich-work",
            ],
        );
        let restored = run_git(&repo, &["show", "restored-rich-work:feature.rs"]);
        assert_eq!(restored, "pub fn answer() -> u32 { 42 }");
    }

    #[test]
    fn completed_worktree_auto_commits_archives_merges_and_cleans_up() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = init_test_repo(tmp.path());
        let archive_root = tmp.path().join("cold-archive");
        let wt = add_worktree(&repo, ".loop/worktrees/auto-merge", "feat/auto-merge");
        let store = open_test_store(tmp.path());

        // One committed file + one uncommitted new file.
        fs::write(wt.join("committed.txt"), "part 1\n").unwrap();
        run_git(&wt, &["add", "committed.txt"]);
        run_git(&wt, &["commit", "-m", "part 1"]);
        fs::write(wt.join("auto_committed.txt"), "part 2\n").unwrap();

        let task =
            create_finished_task(&store, &wt, "Implement repo steward", model::TASK_COMPLETED);

        let outcome = converge_and_sweep_worktrees(
            &store,
            &task,
            model::TASK_COMPLETED,
            &StewardOptions {
                archive_root_override: Some(archive_root.clone()),
                allow_remote_sync: false,
            },
        )
        .unwrap();

        assert_eq!(outcome.task_worktree_action, "merged_and_removed");
        let arch = outcome
            .archive_dir
            .expect("must archive before merge/remove");
        assert!(arch.join("branch.bundle").is_file());
        assert!(arch.join("meta.json").is_file());
        assert!(!wt.exists(), "worktree should be destroyed after merge");
        assert!(run_git(&repo, &["branch", "--list", "feat/auto-merge"]).is_empty());

        // Main branch must now contain both files!
        assert_eq!(
            fs::read_to_string(repo.join("committed.txt")).unwrap(),
            "part 1\n"
        );
        assert_eq!(
            fs::read_to_string(repo.join("auto_committed.txt")).unwrap(),
            "part 2\n"
        );
        assert!(run_git(&repo, &["status", "--porcelain"]).is_empty());
    }

    #[test]
    fn failed_and_cancelled_dirty_worktree_archives_then_removes_and_aborts_on_archive_error() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = init_test_repo(tmp.path());
        let archive_root = tmp.path().join("cold-archive");
        let store = open_test_store(tmp.path());

        // Case 1: TASK_FAILED with dirty changes -> archived then deleted.
        let wt_fail = add_worktree(&repo, ".loop/worktrees/fail-case", "feat/fail-case");
        fs::write(wt_fail.join("README.md"), "# failed edit\n").unwrap();
        fs::write(wt_fail.join("draft.txt"), "unsaved draft\n").unwrap();

        let task_fail = create_finished_task(&store, &wt_fail, "Failed task", model::TASK_FAILED);

        let out_fail = converge_and_sweep_worktrees(
            &store,
            &task_fail,
            model::TASK_FAILED,
            &StewardOptions {
                archive_root_override: Some(archive_root.clone()),
                allow_remote_sync: false,
            },
        )
        .unwrap();

        assert_eq!(out_fail.task_worktree_action, "archived_and_removed");
        let arch_dir = out_fail.archive_dir.expect("archive dir");
        assert!(arch_dir.join("uncommitted.patch").is_file());
        assert!(arch_dir.join("untracked.tar.gz").is_file());
        assert!(arch_dir.join("meta.json").is_file());
        assert!(
            !wt_fail.exists(),
            "failed worktree should be removed after verified archive"
        );
        assert!(run_git(&repo, &["branch", "--list", "feat/fail-case"]).is_empty());
        assert_eq!(
            fs::read_to_string(repo.join("README.md")).unwrap(),
            "# demo\n"
        );

        // Case 2: Archive destination is blocked (points to a regular file) -> MUST NOT delete worktree!
        let blocked_archive = tmp.path().join("not-a-directory");
        fs::write(&blocked_archive, "blocker").unwrap();
        let wt_cancel = add_worktree(&repo, ".loop/worktrees/cancel-case", "feat/cancel-case");
        fs::write(wt_cancel.join("important.txt"), "never lose this\n").unwrap();

        let task_cancel =
            create_finished_task(&store, &wt_cancel, "Cancelled task", model::TASK_CANCELLED);

        let out_blocked = converge_and_sweep_worktrees(
            &store,
            &task_cancel,
            model::TASK_CANCELLED,
            &StewardOptions {
                archive_root_override: Some(blocked_archive),
                allow_remote_sync: false,
            },
        )
        .unwrap();

        assert_eq!(out_blocked.task_worktree_action, "archive_failed_kept");
        assert!(
            wt_cancel.exists(),
            "worktree MUST be preserved when archive fails"
        );
        assert!(wt_cancel.join("important.txt").is_file());
    }

    #[test]
    fn merge_conflict_aborts_cleanly_and_preserves_worktree() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = init_test_repo(tmp.path());
        let archive_root = tmp.path().join("cold-archive");
        let wt = add_worktree(&repo, ".loop/worktrees/conflict-wt", "feat/conflict-wt");
        let store = open_test_store(tmp.path());

        // Divergent edits to the same line on main and worktree branch.
        fs::write(repo.join("shared.txt"), "main-version\nline2\n").unwrap();
        run_git(&repo, &["add", "shared.txt"]);
        run_git(&repo, &["commit", "-m", "main edit"]);

        fs::write(wt.join("shared.txt"), "branch-version\nline2\n").unwrap();
        run_git(&wt, &["add", "shared.txt"]);
        run_git(&wt, &["commit", "-m", "branch edit"]);

        let task = create_finished_task(&store, &wt, "Conflicting edit", model::TASK_COMPLETED);

        let outcome = converge_and_sweep_worktrees(
            &store,
            &task,
            model::TASK_COMPLETED,
            &StewardOptions {
                archive_root_override: Some(archive_root),
                allow_remote_sync: false,
            },
        )
        .unwrap();

        assert_eq!(outcome.task_worktree_action, "merge_conflict_kept");
        assert!(wt.exists(), "conflicting worktree MUST be preserved");
        assert!(!run_git(&repo, &["branch", "--list", "feat/conflict-wt"]).is_empty());
        // Main repo must be completely clean (merge --abort succeeded; no tracked/staged remnants).
        assert!(git_rev_parse(&repo, "MERGE_HEAD").is_none());
        assert!(run_git(&repo, &["status", "--porcelain", "--untracked-files=no"]).is_empty());
        assert_eq!(
            fs::read_to_string(repo.join("shared.txt")).unwrap(),
            "main-version\nline2\n"
        );
        // Verify repo_steward.merge_conflict event was recorded.
        let (events, _) = store.events_after(&task.task_ref, 0, 50).unwrap();
        assert!(
            events
                .iter()
                .any(|e| e.kind == "repo_steward.merge_conflict"),
            "expected repo_steward.merge_conflict event"
        );
    }

    #[test]
    fn sweeper_cleans_merged_orphans_and_skips_active_worktrees() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = init_test_repo(tmp.path());
        let archive_root = tmp.path().join("cold-archive");
        let store = open_test_store(tmp.path());

        // 1. Active RUNNING task worktree -> MUST be skipped.
        let wt_running = add_worktree(
            &repo,
            ".loop/worktrees/active-running",
            "feat/active-running",
        );
        let active_task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: wt_running.to_string_lossy().into_owned(),
                prompt: "still running".into(),
                title: Some("Running".into()),
                project: Some("demo-proj".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some(model::MODE_STDIO.into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&active_task.task_ref, "exec_active_1").unwrap());

        // 2. Active Campaign round worktree -> MUST be skipped.
        let wt_camp = add_worktree(&repo, ".loop/worktrees/active-camp", "feat/active-camp");
        let camp = store
            .create_campaign(CampaignCreate {
                workspace: repo.to_string_lossy().into_owned(),
                title: Some("Active camp".into()),
                goal: "Optimize metric".into(),
                strategy_tag: None,
                provider: "claude".into(),
                model: None,
                critic_provider: None,
                critic_model: None,
                execution_mode: Some(model::MODE_STDIO.into()),
                max_rounds: 3,
                max_wall_time_s: 3600,
                max_no_improve_streak: 2,
                funnel_stages_json: Some("[]".into()),
                primary_metric: Some("sharpe".into()),
            })
            .unwrap();
        store
            .record_campaign_round(&CampaignRoundCreate {
                campaign_ref: camp.campaign_ref.clone(),
                round_num: 1,
                stage: 1,
                role: model::CAMPAIGN_ROLE_RESEARCHER.into(),
                task_ref: active_task.task_ref.clone(),
                worktree_path: Some(wt_camp.to_string_lossy().into_owned()),
                git_branch: Some("feat/active-camp".into()),
            })
            .unwrap();

        // 3. Orphan clean worktree under .claude/worktrees/ -> swept & removed.
        let wt_orphan_clean =
            add_worktree(&repo, ".claude/worktrees/stale-clean", "feat/stale-clean");

        // 4. Orphan dirty (0 commits ahead) under .loop/worktrees/ -> archived then swept.
        let wt_orphan_dirty =
            add_worktree(&repo, ".loop/worktrees/stale-dirty", "feat/stale-dirty");
        fs::write(wt_orphan_dirty.join("leftover.txt"), "keep in cold\n").unwrap();

        // Trigger convergence from a completed task on the main repo root.
        let main_task = create_finished_task(&store, &repo, "Main sweep", model::TASK_COMPLETED);

        let outcome = converge_and_sweep_worktrees(
            &store,
            &main_task,
            model::TASK_COMPLETED,
            &StewardOptions {
                archive_root_override: Some(archive_root.clone()),
                allow_remote_sync: false,
            },
        )
        .unwrap();

        assert_eq!(outcome.task_worktree_action, "main_worktree");
        assert_eq!(outcome.skipped_active_count, 2);
        assert_eq!(outcome.swept_count, 2);
        assert!(
            wt_running.exists(),
            "active RUNNING task worktree must be protected"
        );
        assert!(
            wt_camp.exists(),
            "active Campaign worktree must be protected"
        );
        assert!(
            !wt_orphan_clean.exists(),
            "orphan clean worktree should be swept"
        );
        assert!(
            !wt_orphan_dirty.exists(),
            "orphan dirty worktree should be archived & swept"
        );
        assert!(
            count_staged_archive_dirs(&archive_root) >= 1,
            "dirty orphan worktree must be archived before sweeping"
        );
    }

    #[test]
    fn facts_md_only_commit_leaves_other_staged_and_dirty_files_untouched() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = init_test_repo(tmp.path());

        // Create other staged file, dirty tracked file, and untracked file.
        fs::write(repo.join("other_staged.txt"), "staged content\n").unwrap();
        run_git(&repo, &["add", "other_staged.txt"]);
        fs::write(repo.join("shared.txt"), "unstaged dirty edit\n").unwrap();
        fs::write(repo.join("scratch.txt"), "untracked scratch\n").unwrap();

        // First sync commits ONLY FACTS.md.
        let committed = write_and_commit_facts_md(&repo, &sample_valid_facts("v1")).unwrap();
        assert!(committed);

        let head_msg = run_git(&repo, &["log", "-1", "--pretty=%s"]);
        assert_eq!(head_msg, "chore(facts): sync repo snapshot");
        let committed_files = run_git(&repo, &["show", "--name-only", "--pretty=format:", "HEAD"]);
        assert_eq!(committed_files, "FACTS.md");

        // Other staged file remains staged; dirty tracked file remains modified; scratch remains untracked.
        assert_eq!(
            run_git(&repo, &["diff", "--cached", "--name-only"]),
            "other_staged.txt"
        );
        assert_eq!(run_git(&repo, &["diff", "--name-only"]), "shared.txt");
        assert!(repo.join("scratch.txt").is_file());

        // Re-running with identical content is a no-op (no duplicate commit).
        let before_sha = run_git(&repo, &["rev-parse", "HEAD"]);
        let committed_again = write_and_commit_facts_md(&repo, &sample_valid_facts("v1")).unwrap();
        assert!(!committed_again);
        assert_eq!(run_git(&repo, &["rev-parse", "HEAD"]), before_sha);

        // Updating FACTS.md commits ONLY FACTS.md again.
        let updated = write_and_commit_facts_md(&repo, &sample_valid_facts("v2")).unwrap();
        assert!(updated);
        assert_eq!(
            run_git(&repo, &["show", "--name-only", "--pretty=format:", "HEAD"]),
            "FACTS.md"
        );
        assert_eq!(
            run_git(&repo, &["diff", "--cached", "--name-only"]),
            "other_staged.txt"
        );
    }

    #[test]
    fn facts_validation_and_heuristic_gate_behave_conservatively() {
        let fenced = format!("```markdown\n{}\n```", sample_valid_facts("ok"));
        let normalized = normalize_and_validate_facts_markdown(&fenced).unwrap();
        assert!(normalized.contains("## Core Modules & Entry Points"));
        assert!(normalized.lines().count() <= MAX_FACTS_LINES);

        // Missing section rejected.
        assert!(
            normalize_and_validate_facts_markdown("## Core Modules & Entry Points\n- a\n").is_err()
        );

        // Exceeding 60 lines rejected.
        let mut too_long = sample_valid_facts("ok");
        for i in 0..60 {
            too_long.push_str(&format!("- extra line {i}\n"));
        }
        assert!(normalize_and_validate_facts_markdown(&too_long).is_err());

        // Exceeding MAX_FACTS_CHARS (within <= 60 lines) rejected.
        let mut too_many_chars = sample_valid_facts("ok");
        too_many_chars.push_str(&format!("- {}\n", "x".repeat(MAX_FACTS_CHARS)));
        assert!(too_many_chars.lines().count() <= MAX_FACTS_LINES);
        assert!(normalize_and_validate_facts_markdown(&too_many_chars).is_err());

        // Live repository root FACTS.md must fit cleanly within MAX_FACTS_LINES & MAX_FACTS_CHARS.
        let repo_facts_path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .expect("repo root")
            .join(FACTS_FILE_NAME);
        if repo_facts_path.is_file() {
            let live_raw = fs::read_to_string(&repo_facts_path).unwrap();
            let live_norm = normalize_and_validate_facts_markdown(&live_raw)
                .expect("root FACTS.md must pass schema & budget validation");
            let clamped = clamp_facts_for_prompt(&live_raw, MAX_FACTS_LINES, MAX_FACTS_CHARS)
                .expect("clamped live FACTS.md");
            assert_eq!(
                clamped,
                live_norm.trim(),
                "root FACTS.md must inject with zero truncation"
            );
        }

        // Conservative heuristic gate.
        assert!(!heuristic_facts_changed("existing", "", &[], "nothing"));
        assert!(!heuristic_facts_changed(
            "existing",
            "1 file changed",
            &["M\tFACTS.md".into()],
            "sync facts"
        ));
        assert!(!heuristic_facts_changed(
            "existing",
            "1 file changed, 2 insertions(+)",
            &["M\tkernel/src/engine/http.rs".into()],
            "fixed minor typo"
        ));
        assert!(heuristic_facts_changed(
            "existing",
            "2 files changed",
            &["A\tkernel/src/engine/repo_steward.rs".into()],
            "added repo steward"
        ));
        assert!(heuristic_facts_changed(
            "existing",
            "1 file changed",
            &["M\tarchitecture/source-policy.json".into()],
            "updated source policy"
        ));
    }

    #[test]
    fn store_finish_hook_converges_worktree_end_to_end() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = init_test_repo(tmp.path());
        let wt = add_worktree(&repo, ".loop/worktrees/e2e-hook", "feat/e2e-hook");
        let store = open_test_store(tmp.path());

        let task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: wt.to_string_lossy().into_owned(),
                prompt: "add e2e file".into(),
                title: Some("E2E hook test".into()),
                project: Some("demo-proj".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some(model::MODE_STDIO.into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        let exec_ref = "exec_e2e_hook";
        assert!(store.claim(&task.task_ref, exec_ref).unwrap());

        fs::write(wt.join("hook_output.txt"), "wired via Store::finish\n").unwrap();

        store
            .finish(
                &task.task_ref,
                exec_ref,
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("COMPLETED".into()),
                    result_text: Some("done".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();

        assert!(
            !wt.exists(),
            "Store::finish should converge & remove the worktree"
        );
        assert_eq!(
            fs::read_to_string(repo.join("hook_output.txt")).unwrap(),
            "wired via Store::finish\n"
        );
        // Archive landed inside test-isolated store dir (not host /cold).
        let isolated_archive = tmp.path().join("worktree-archive");
        assert!(
            count_staged_archive_dirs(&isolated_archive) >= 1,
            "expected verified archive in isolated store archive dir"
        );
    }

    #[test]
    fn completed_main_loop_auto_branch_archives_merges_and_cleans_up() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = init_test_repo(tmp.path());
        let archive_root = tmp.path().join("cold-archive");
        let store = open_test_store(tmp.path());

        // Case 1: loop-auto/* branch with commits -> archived, merged into main, branch deleted.
        run_git(&repo, &["checkout", "-b", "loop-auto/upgrade-backtest"]);
        fs::write(repo.join("upgrade.txt"), "unified backtest base\n").unwrap();
        run_git(&repo, &["add", "upgrade.txt"]);
        run_git(&repo, &["commit", "-m", "upgrade backtest"]);

        let task = create_finished_task(&store, &repo, "Upgrade backtest", model::TASK_COMPLETED);
        let outcome = converge_and_sweep_worktrees(
            &store,
            &task,
            model::TASK_COMPLETED,
            &StewardOptions {
                archive_root_override: Some(archive_root.clone()),
                allow_remote_sync: false,
            },
        )
        .unwrap();

        assert_eq!(outcome.task_worktree_action, "auto_branch_merged");
        let arch = outcome.archive_dir.expect("must archive before merge");
        assert!(arch.join("branch.bundle").is_file());
        assert!(arch.join("meta.json").is_file());
        assert_eq!(run_git(&repo, &["symbolic-ref", "--short", "HEAD"]), "main");
        assert!(run_git(&repo, &["branch", "--list", "loop-auto/upgrade-backtest"]).is_empty());
        assert_eq!(
            fs::read_to_string(repo.join("upgrade.txt")).unwrap(),
            "unified backtest base\n"
        );
        let (events, _) = store.events_after(&task.task_ref, 0, 50).unwrap();
        assert!(
            events
                .iter()
                .any(|e| e.kind == "repo_steward.auto_branch_merged")
        );

        // Case 2: empty loop-auto/* branch (0 commits ahead) -> switch to main & delete branch.
        run_git(&repo, &["checkout", "-b", "loop-auto/empty-check"]);
        let empty_task = create_finished_task(&store, &repo, "Empty check", model::TASK_COMPLETED);
        let empty_out = converge_and_sweep_worktrees(
            &store,
            &empty_task,
            model::TASK_COMPLETED,
            &StewardOptions {
                archive_root_override: Some(archive_root),
                allow_remote_sync: false,
            },
        )
        .unwrap();
        assert_eq!(empty_out.task_worktree_action, "auto_branch_removed_empty");
        assert_eq!(run_git(&repo, &["symbolic-ref", "--short", "HEAD"]), "main");
        assert!(run_git(&repo, &["branch", "--list", "loop-auto/empty-check"]).is_empty());
    }

    #[test]
    fn main_normal_branch_and_failed_loop_auto_branch_are_left_untouched() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = init_test_repo(tmp.path());
        let archive_root = tmp.path().join("cold-archive");
        let store = open_test_store(tmp.path());

        // Normal branch (feat/*) on TASK_COMPLETED -> untouched for manual review.
        run_git(&repo, &["checkout", "-b", "feat/manual-review"]);
        fs::write(repo.join("manual.txt"), "needs review\n").unwrap();
        run_git(&repo, &["add", "manual.txt"]);
        run_git(&repo, &["commit", "-m", "manual feature"]);

        let ok_task = create_finished_task(&store, &repo, "Manual feature", model::TASK_COMPLETED);
        let ok_out = converge_and_sweep_worktrees(
            &store,
            &ok_task,
            model::TASK_COMPLETED,
            &StewardOptions {
                archive_root_override: Some(archive_root.clone()),
                allow_remote_sync: false,
            },
        )
        .unwrap();
        assert_eq!(ok_out.task_worktree_action, "main_worktree");
        assert_eq!(
            run_git(&repo, &["symbolic-ref", "--short", "HEAD"]),
            "feat/manual-review"
        );
        assert!(!run_git(&repo, &["branch", "--list", "feat/manual-review"]).is_empty());

        // loop-auto/* branch on TASK_FAILED -> untouched.
        run_git(&repo, &["checkout", "-b", "loop-auto/failed-run", "main"]);
        fs::write(repo.join("partial.txt"), "wip\n").unwrap();
        run_git(&repo, &["add", "partial.txt"]);
        run_git(&repo, &["commit", "-m", "partial commit"]);

        let fail_task = create_finished_task(&store, &repo, "Failed run", model::TASK_FAILED);
        let fail_out = converge_and_sweep_worktrees(
            &store,
            &fail_task,
            model::TASK_FAILED,
            &StewardOptions {
                archive_root_override: Some(archive_root),
                allow_remote_sync: false,
            },
        )
        .unwrap();
        assert_eq!(fail_out.task_worktree_action, "main_worktree");
        assert_eq!(
            run_git(&repo, &["symbolic-ref", "--short", "HEAD"]),
            "loop-auto/failed-run"
        );
        assert!(!run_git(&repo, &["branch", "--list", "loop-auto/failed-run"]).is_empty());
    }

    #[test]
    fn main_loop_auto_branch_skips_when_dirty_or_concurrent_task_active() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = init_test_repo(tmp.path());
        let archive_root = tmp.path().join("cold-archive");
        let store = open_test_store(tmp.path());

        run_git(&repo, &["checkout", "-b", "loop-auto/guarded-run"]);
        fs::write(repo.join("guarded.txt"), "committed\n").unwrap();
        run_git(&repo, &["add", "guarded.txt"]);
        run_git(&repo, &["commit", "-m", "guarded commit"]);

        // Case 1: dirty working tree -> skipped.
        fs::write(repo.join("untracked.txt"), "dirty\n").unwrap();
        let dirty_task = create_finished_task(&store, &repo, "Dirty run", model::TASK_COMPLETED);
        let dirty_out = converge_and_sweep_worktrees(
            &store,
            &dirty_task,
            model::TASK_COMPLETED,
            &StewardOptions {
                archive_root_override: Some(archive_root.clone()),
                allow_remote_sync: false,
            },
        )
        .unwrap();
        assert_eq!(dirty_out.task_worktree_action, "auto_branch_dirty_kept");
        assert_eq!(
            run_git(&repo, &["symbolic-ref", "--short", "HEAD"]),
            "loop-auto/guarded-run"
        );
        fs::remove_file(repo.join("untracked.txt")).unwrap();

        // Case 2: concurrent active RUNNING task on same repo -> skipped.
        let active = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: repo.to_string_lossy().into_owned(),
                prompt: "concurrent task".into(),
                title: Some("Concurrent".into()),
                project: Some("demo-proj".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some(model::MODE_STDIO.into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&active.task_ref, "exec_concurrent_1").unwrap());

        let task2 =
            create_finished_task(&store, &repo, "Clean but concurrent", model::TASK_COMPLETED);
        let conc_out = converge_and_sweep_worktrees(
            &store,
            &task2,
            model::TASK_COMPLETED,
            &StewardOptions {
                archive_root_override: Some(archive_root),
                allow_remote_sync: false,
            },
        )
        .unwrap();
        assert_eq!(
            conc_out.task_worktree_action,
            "auto_branch_protected_active"
        );
        assert_eq!(
            run_git(&repo, &["symbolic-ref", "--short", "HEAD"]),
            "loop-auto/guarded-run"
        );
        let (events, _) = store.events_after(&task2.task_ref, 0, 50).unwrap();
        assert!(
            events
                .iter()
                .any(|e| e.kind == "repo_steward.auto_branch_skipped")
        );
    }

    #[test]
    fn main_loop_auto_branch_conflict_aborts_and_restores_original_branch() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = init_test_repo(tmp.path());
        let archive_root = tmp.path().join("cold-archive");
        let store = open_test_store(tmp.path());

        // Divergent edit on loop-auto/* vs main.
        run_git(&repo, &["checkout", "-b", "loop-auto/conflict-run"]);
        fs::write(repo.join("shared.txt"), "auto-branch-version\nline2\n").unwrap();
        run_git(&repo, &["add", "shared.txt"]);
        run_git(&repo, &["commit", "-m", "auto branch edit"]);

        run_git(&repo, &["checkout", "main"]);
        fs::write(repo.join("shared.txt"), "main-version\nline2\n").unwrap();
        run_git(&repo, &["add", "shared.txt"]);
        run_git(&repo, &["commit", "-m", "main edit"]);

        run_git(&repo, &["checkout", "loop-auto/conflict-run"]);

        let task = create_finished_task(
            &store,
            &repo,
            "Conflicting auto branch",
            model::TASK_COMPLETED,
        );
        let outcome = converge_and_sweep_worktrees(
            &store,
            &task,
            model::TASK_COMPLETED,
            &StewardOptions {
                archive_root_override: Some(archive_root),
                allow_remote_sync: false,
            },
        )
        .unwrap();

        assert_eq!(outcome.task_worktree_action, "merge_conflict_kept");
        assert_eq!(
            run_git(&repo, &["symbolic-ref", "--short", "HEAD"]),
            "loop-auto/conflict-run"
        );
        assert!(git_rev_parse(&repo, "MERGE_HEAD").is_none());
        assert!(run_git(&repo, &["status", "--porcelain", "--untracked-files=no"]).is_empty());
        assert!(!run_git(&repo, &["branch", "--list", "loop-auto/conflict-run"]).is_empty());
        let (events, _) = store.events_after(&task.task_ref, 0, 50).unwrap();
        assert!(
            events
                .iter()
                .any(|e| e.kind == "repo_steward.merge_conflict")
        );
    }

    #[test]
    fn read_live_repo_facts_supports_non_git_research_workspaces() {
        let tmp = tempfile::tempdir().unwrap();
        let non_git_root = tmp.path().join("orion-microfm");
        let nested_sub = non_git_root.join("microfm-replay/src");
        fs::create_dir_all(&nested_sub).unwrap();
        fs::write(
            non_git_root.join("FACTS.md"),
            sample_valid_facts("non-git-v0.1.1"),
        )
        .unwrap();

        let root_facts = read_live_repo_facts(&non_git_root).expect("root facts loaded");
        assert!(root_facts.contains("non-git-v0.1.1"));

        let nested_facts = read_live_repo_facts(&nested_sub).expect("nested facts loaded");
        assert!(nested_facts.contains("non-git-v0.1.1"));
    }

    #[test]
    fn read_workspace_layout_snapshot_exposes_two_levels_and_skips_noise() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().unwrap();
        let repo = tmp.path().join("orion-microfm");
        fs::create_dir_all(repo.join("train-v04/orion_microfm")).unwrap();
        fs::create_dir_all(repo.join("rust-hotpath/src")).unwrap();
        fs::create_dir_all(repo.join(".cargo")).unwrap();
        fs::create_dir_all(repo.join("target/debug")).unwrap();
        fs::create_dir_all(repo.join("node_modules/pkg")).unwrap();
        fs::create_dir_all(repo.join(".git/objects")).unwrap();
        fs::create_dir_all(repo.join(".venv/bin")).unwrap();
        let py = repo.join(".venv/bin/python");
        fs::write(&py, b"#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(&py, fs::Permissions::from_mode(0o755)).unwrap();
        fs::write(repo.join("Cargo.toml"), "[workspace]\n").unwrap();
        fs::write(repo.join("AGENTS.md"), "# Agents\n").unwrap();
        fs::write(repo.join(".env.secret"), "SECRET=1\n").unwrap();

        let snap = read_workspace_layout_snapshot(&repo).expect("layout snapshot");
        assert!(snap.contains("train-v04/ (orion_microfm/)"), "got: {snap}");
        assert!(snap.contains("rust-hotpath/ (src/)"), "got: {snap}");
        assert!(snap.contains(".cargo/"), "got: {snap}");
        assert!(snap.contains("venv: "), "got: {snap}");
        assert!(snap.contains("files: AGENTS.md, Cargo.toml"), "got: {snap}");
        assert!(!snap.contains("target"), "got: {snap}");
        assert!(!snap.contains("node_modules"), "got: {snap}");
        assert!(!snap.contains(".env"), "got: {snap}");

        // Empty directory produces None so scratch dirs add zero prompt noise.
        let empty = tmp.path().join("empty-scratch");
        fs::create_dir_all(&empty).unwrap();
        assert!(read_workspace_layout_snapshot(&empty).is_none());
    }
}
