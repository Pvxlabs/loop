//! Parallel scheduler with workspace exclusion and staggered starts.
//!
//! A single scheduler thread owns admission; each admitted task runs on its
//! own thread. The database is the shared truth, so a restarted engine can
//! recover interrupted work without trusting in-memory state.

use crate::engine::{
    EngineConfig, Result, Store,
    model::{self, TaskRow},
    runner,
    store::Finish,
    tmux,
};
use serde_json::json;
use std::{
    collections::{HashMap, HashSet},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    thread::{self, JoinHandle},
    time::Duration,
};

pub struct Scheduler {
    store: Arc<Store>,
    config: Arc<EngineConfig>,
    /// Tasks admitted but not yet claimed, mapped to their exclusive workspace lock (None if read-only / non-exclusive).
    pending: Mutex<HashMap<String, Option<String>>>,
    /// Tasks with a live runner thread.
    running: Mutex<HashSet<String>>,
    heartbeat: Arc<AtomicU64>,
    stop: Arc<AtomicBool>,
}

impl Scheduler {
    pub fn new(store: Arc<Store>, config: Arc<EngineConfig>) -> Arc<Self> {
        Arc::new(Self {
            store,
            config,
            pending: Mutex::new(HashMap::new()),
            running: Mutex::new(HashSet::new()),
            heartbeat: Arc::new(AtomicU64::new(model::unix_now())),
            stop: Arc::new(AtomicBool::new(false)),
        })
    }

    pub fn heartbeat(&self) -> Arc<AtomicU64> {
        self.heartbeat.clone()
    }

    pub fn start(self: &Arc<Self>) -> JoinHandle<()> {
        if self.config.tmux_reaper_enabled {
            tmux::spawn_reaper(self.store.clone(), self.config.clone(), self.stop.clone());
        }
        self.reattach_running();
        let this = self.clone();
        thread::spawn(move || {
            while !this.stop.load(Ordering::Acquire) {
                this.tick();
                thread::sleep(Duration::from_millis(250));
            }
        })
    }

    /// Adopt live `tmux` turns preserved across an engine restart so their
    /// transcripts, hooks, and completion events continue streaming seamlessly.
    fn reattach_running(self: &Arc<Self>) {
        let Ok(active) = self.store.list_running_tmux_reattach() else {
            return;
        };
        for (task, execution) in active {
            let inserted = self
                .running
                .lock()
                .map(|mut set| set.insert(task.task_ref.clone()))
                .unwrap_or(false);
            if !inserted {
                continue;
            }
            let this = self.clone();
            thread::spawn(move || {
                if let Err(code) = crate::engine::tmux_runner::reattach(
                    &this.store,
                    &this.config,
                    &task,
                    &execution,
                ) {
                    fail_if_running(&this.store, &task.task_ref, &execution.execution_ref, &code);
                }
                if let Ok(mut set) = this.running.lock() {
                    set.remove(&task.task_ref);
                }
            });
        }
    }

    pub fn stop(&self) {
        self.stop.store(true, Ordering::Release);
    }

    fn tick(self: &Arc<Self>) {
        self.heartbeat.store(model::unix_now(), Ordering::Release);
        let running = self.running.lock().map(|set| set.len()).unwrap_or(0);
        let pending = self
            .pending
            .lock()
            .map(|map| map.clone())
            .unwrap_or_default();
        let Ok(queued) = self.store.list_queued(64) else {
            return;
        };
        if queued.is_empty() && pending.is_empty() && running == 0 {
            return;
        }
        let mut busy: HashSet<String> = self
            .store
            .running_workspaces()
            .unwrap_or_default()
            .into_iter()
            .filter(|ws| !crate::engine::workspace_memory::is_node_root(ws))
            .collect();
        for workspace in pending.values().flatten() {
            if !crate::engine::workspace_memory::is_node_root(workspace) {
                busy.insert(workspace.clone());
            }
        }
        let mut slots = self
            .config
            .max_concurrent
            .saturating_sub(running.saturating_add(pending.len()));
        let mut selected: Vec<(TaskRow, bool)> = Vec::new();
        for task in &queued {
            if slots == 0 {
                break;
            }
            if pending.contains_key(&task.task_ref) {
                continue;
            }
            if self.store.parent_turn_blocking(task).unwrap_or(false) {
                continue;
            }
            let read_only = crate::engine::tmux_runner::is_read_only_task(Some(&self.store), task);
            let exclusive =
                !read_only && !crate::engine::workspace_memory::is_node_root(&task.workspace);
            let mut admitted = task.clone();
            if exclusive && busy.contains(&admitted.workspace) {
                let can_auto_isolate = admitted.isolation_mode == model::ISOLATION_AUTO
                    && !admitted.is_worktree_isolated()
                    && !admitted.continue_session
                    && crate::engine::campaigns::is_git_repo(std::path::Path::new(
                        &admitted.workspace,
                    ));
                if can_auto_isolate {
                    let origin = admitted.workspace.clone();
                    match crate::engine::campaigns::create_task_worktree(
                        std::path::Path::new(&origin),
                        &admitted.task_ref,
                    ) {
                        Ok(allocation) => {
                            let wt_path = allocation.path.to_string_lossy().into_owned();
                            if matches!(
                                self.store.apply_task_worktree(
                                    &admitted.task_ref,
                                    &wt_path,
                                    &allocation.branch,
                                    &origin,
                                ),
                                Ok(true)
                            ) {
                                if let Ok(Some(reloaded)) = self.store.get_task(&admitted.task_ref)
                                {
                                    admitted = reloaded;
                                } else {
                                    admitted.workspace = wt_path.clone();
                                    admitted.source_workspace = Some(origin);
                                    admitted.worktree_path = Some(wt_path);
                                    admitted.worktree_branch = Some(allocation.branch);
                                }
                            } else {
                                continue;
                            }
                        }
                        Err(_) => continue,
                    }
                } else {
                    continue;
                }
            }
            if exclusive {
                busy.insert(admitted.workspace.clone());
            }
            selected.push((admitted, exclusive));
            slots -= 1;
        }
        for task in &queued {
            if selected
                .iter()
                .any(|(item, _)| item.task_ref == task.task_ref)
                || pending.contains_key(&task.task_ref)
            {
                continue;
            }
            let read_only = crate::engine::tmux_runner::is_read_only_task(Some(&self.store), task);
            let exclusive =
                !read_only && !crate::engine::workspace_memory::is_node_root(&task.workspace);
            let reason = if self.store.parent_turn_blocking(task).unwrap_or(false) {
                "WAITING_PARENT_TURN"
            } else if exclusive && busy.contains(&task.workspace) {
                "WORKSPACE_BUSY"
            } else {
                "CONCURRENCY_LIMIT"
            };
            let _ = self.store.update_queue_reason(&task.task_ref, Some(reason));
        }
        let batch = selected.len();
        for (index, (task, exclusive)) in selected.into_iter().enumerate() {
            let delay = if batch > 1 && self.config.jitter_ms > 0 {
                Duration::from_millis(
                    index as u64 * self.config.jitter_ms + model::random_below(300).unwrap_or(0),
                )
            } else {
                Duration::ZERO
            };
            if let Ok(mut map) = self.pending.lock() {
                map.insert(
                    task.task_ref.clone(),
                    exclusive.then(|| task.workspace.clone()),
                );
            }
            self.spawn(task, delay);
        }
    }

    fn spawn(self: &Arc<Self>, task: TaskRow, delay: Duration) {
        let this = self.clone();
        thread::spawn(move || {
            if !delay.is_zero() {
                thread::sleep(delay);
            }
            if this.stop.load(Ordering::Acquire) {
                if let Ok(mut map) = this.pending.lock() {
                    map.remove(&task.task_ref);
                }
                return;
            }
            let execution_ref = match model::new_execution_ref() {
                Ok(value) => value,
                Err(_) => {
                    if let Ok(mut map) = this.pending.lock() {
                        map.remove(&task.task_ref);
                    }
                    return;
                }
            };
            let claimed = this
                .store
                .claim(&task.task_ref, &execution_ref)
                .unwrap_or(false);
            if let Ok(mut map) = this.pending.lock() {
                map.remove(&task.task_ref);
            }
            if !claimed {
                return;
            }
            let task = this
                .store
                .get_task(&task.task_ref)
                .ok()
                .flatten()
                .unwrap_or(task);
            if this.store.needs_auto_title(&task.task_ref).unwrap_or(false) {
                crate::engine::memory::spawn_background_title_generation(
                    this.store.clone(),
                    task.task_ref.clone(),
                    task.project.clone(),
                    task.prompt.clone(),
                );
            }
            if let Ok(mut set) = this.running.lock() {
                set.insert(task.task_ref.clone());
            }
            if let Err(code) = runner::run(&this.store, &this.config, &task, &execution_ref) {
                fail_if_running(&this.store, &task.task_ref, &execution_ref, &code);
            }
            if let Ok(mut set) = this.running.lock() {
                set.remove(&task.task_ref);
            }
        });
    }
}

fn fail_if_running(store: &Store, task_ref: &str, execution_ref: &str, code: &str) {
    let Ok(Some(current)) = store.get_task(task_ref) else {
        return;
    };
    if current.state != model::TASK_RUNNING {
        return;
    }
    let _ = store.append_event(
        task_ref,
        Some(execution_ref),
        "provider.error",
        "unknown",
        None,
        &json!({"error_code": code}),
    );
    let _ = store.finish(
        task_ref,
        execution_ref,
        Finish {
            state: model::TASK_FAILED,
            result_status: Some("FAILED".into()),
            result_text: None,
            error_code: Some(code.to_owned()),
            error_message: None,
        },
    );
}

pub fn recover(store: &Store) -> Result<usize> {
    store.recover_interrupted()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::store::{Finish, SubmitRequest, TaskIsolationRequest};
    use std::process::Command;

    fn init_git_repo(dir: &std::path::Path) {
        std::fs::create_dir_all(dir).unwrap();
        let run = |args: &[&str]| {
            let out = Command::new("git")
                .args(args)
                .current_dir(dir)
                .output()
                .expect("git exec");
            assert!(
                out.status.success(),
                "git {:?} failed: {}",
                args,
                String::from_utf8_lossy(&out.stderr)
            );
        };
        run(&["init", "-b", "main"]);
        run(&["config", "user.email", "test@loop.local"]);
        run(&["config", "user.name", "Loop Test"]);
        std::fs::write(dir.join("README.md"), "# test\n").unwrap();
        run(&["add", "README.md"]);
        run(&["commit", "-m", "init"]);
    }

    fn test_request(workspace: &std::path::Path, prompt: &str) -> SubmitRequest {
        SubmitRequest {
            provider: "pi".into(),
            workspace: workspace.to_string_lossy().into_owned(),
            prompt: prompt.into(),
            title: Some("test task".into()),
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some(model::MODE_TMUX.into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: Some("none".into()),
            callback_chat: None,
        }
    }

    #[test]
    fn readonly_task_is_exempt_from_running_workspace_lock() {
        let tmp = tempfile::tempdir().unwrap();
        let ws = tmp.path().join("repo");
        std::fs::create_dir_all(&ws).unwrap();
        let store = Store::open(&tmp.path().join("engine.sqlite")).unwrap();

        let ro_prompt = format!(
            "{}\naudit code",
            crate::engine::tmux_runner::READONLY_MARKER
        );
        let ro = store.submit(test_request(&ws, &ro_prompt)).unwrap();
        assert!(store.claim(&ro.task_ref, "exe_ro").unwrap());

        // Read-only running task must NOT occupy the exclusive workspace lock.
        let busy = store.running_workspaces().unwrap();
        assert!(!busy.contains(&ro.workspace));

        let writer = store.submit(test_request(&ws, "edit code")).unwrap();
        assert!(store.claim(&writer.task_ref, "exe_wr").unwrap());
        let busy_after = store.running_workspaces().unwrap();
        assert!(busy_after.contains(&writer.workspace));
    }

    #[test]
    fn completion_footer_reports_isolated_shared_and_readonly_modes() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = tmp.path().join("repo");
        init_git_repo(&repo);
        let store = Store::open(&tmp.path().join("engine.sqlite")).unwrap();

        // 1. Shared write task
        let shared = store
            .submit_with_isolation(
                test_request(&repo, "shared write"),
                TaskIsolationRequest {
                    isolation_mode: Some(model::ISOLATION_SHARED.into()),
                    ..Default::default()
                },
            )
            .unwrap();
        assert!(store.claim(&shared.task_ref, "exe_s").unwrap());
        store
            .finish(
                &shared.task_ref,
                "exe_s",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("done shared".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let shared_done = store.get_task(&shared.task_ref).unwrap().unwrap();
        let shared_text = shared_done.result_text.unwrap_or_default();
        assert!(shared_text.contains("[Workspace Isolation] 未启用隔离（共享主工作区）"));

        // 2. Read-only task
        let ro_prompt = format!(
            "{}\nreadonly audit",
            crate::engine::tmux_runner::READONLY_MARKER
        );
        let ro = store.submit(test_request(&repo, &ro_prompt)).unwrap();
        assert!(store.claim(&ro.task_ref, "exe_r").unwrap());
        store
            .finish(
                &ro.task_ref,
                "exe_r",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("audit ok".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let ro_done = store.get_task(&ro.task_ref).unwrap().unwrap();
        let ro_text = ro_done.result_text.unwrap_or_default();
        assert!(ro_text.contains("[Workspace Isolation] 只读免锁模式"));

        // 3. Isolated worktree task
        let isolated = store.submit(test_request(&repo, "isolated edit")).unwrap();
        let alloc = crate::engine::campaigns::create_task_worktree(&repo, &isolated.task_ref)
            .expect("allocate worktree");
        let wt_str = alloc.path.to_string_lossy().into_owned();
        let origin_str = isolated.workspace.clone();
        assert!(
            store
                .apply_task_worktree(&isolated.task_ref, &wt_str, &alloc.branch, &origin_str)
                .unwrap()
        );
        assert!(store.claim(&isolated.task_ref, "exe_i").unwrap());
        store
            .finish(
                &isolated.task_ref,
                "exe_i",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("isolated ok".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let iso_done = store.get_task(&isolated.task_ref).unwrap().unwrap();
        let iso_text = iso_done.result_text.unwrap_or_default();
        assert!(iso_text.contains("[Workspace Isolation] 已启用 Git Worktree 隔离"));
        assert!(iso_text.contains(&alloc.branch));
        assert!(iso_text.contains(&origin_str));
    }

    #[test]
    fn non_git_directory_rejects_worktree_allocation() {
        let tmp = tempfile::tempdir().unwrap();
        let plain = tmp.path().join("plain");
        std::fs::create_dir_all(&plain).unwrap();
        let err =
            crate::engine::campaigns::create_task_worktree(&plain, "tsk_0123456789abcdef01234567")
                .unwrap_err();
        assert_eq!(err, "WORKTREE_REQUIRES_GIT_REPO");
    }
}
