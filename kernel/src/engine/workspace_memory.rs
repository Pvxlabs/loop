//! Node-local workspace discovery, behavioral memory, and zero-friction prompt routing.
//!
//! Each node maintains a `workspace_memory` ledger in `engine.sqlite3` combining:
//! 1. Discovered `.git` repositories under common workspace roots (with git remote
//!    and README summary).
//! 2. Learned keywords/topics and usage frequency from past tasks in each repo.
//! 3. Fast submit-time resolution (`explicit` -> `path_in_prompt` -> `exact_name`
//!    -> System 1 JEV `Choice` -> `memory_keyword` -> `node_root`).

use crate::engine::{
    Result, Store, model,
    supervisor::{
        SupervisorConfig,
        jev::{JevAnswer, JevClient, JevQuestion},
    },
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
};

/// Minimum JEV Choice confidence required to auto-bind a prompt to a repository.
pub const JEV_AUTO_BIND_CONFIDENCE: f64 = 0.72;
/// Maximum number of candidate repositories sent to System 1 (JEV) per routing call.
const MAX_JEV_CANDIDATES: usize = 12;
/// Maximum length of the accumulated `keywords` string per repository.
const MAX_KEYWORDS_BYTES: usize = 640;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorkspaceMemoryRow {
    pub workspace: String,
    pub name: String,
    pub git_remote: Option<String>,
    pub summary: Option<String>,
    pub keywords: String,
    pub use_count: i64,
    pub last_used_at: Option<String>,
    pub discovered_at: String,
    pub updated_at: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct WorkspaceResolution {
    pub workspace: String,
    pub project: String,
    pub mode: String,
    pub confidence: f64,
    pub reason: String,
    pub is_node_root: bool,
}

/// Default node root directory (`$HOME`, falling back to `/tmp`).
pub fn node_root_dir() -> PathBuf {
    if let Some(home) = std::env::var_os("HOME").filter(|v| !v.is_empty()) {
        let path = PathBuf::from(home);
        if let Ok(canon) = fs::canonicalize(&path) {
            return canon;
        }
        return path;
    }
    PathBuf::from("/tmp")
}

/// True when `workspace` is the node's generic root directory (`$HOME` or `/tmp`)
/// rather than a dedicated project repository. Node-root tasks are allowed to run
/// concurrently without tripping `WORKSPACE_BUSY`.
pub fn is_node_root(workspace: &str) -> bool {
    let trimmed = workspace.trim();
    if trimmed.is_empty() {
        return true;
    }
    let candidate = Path::new(trimmed);
    let candidate_canon = fs::canonicalize(candidate).unwrap_or_else(|_| candidate.to_path_buf());
    let home = node_root_dir();
    if candidate_canon == home {
        return true;
    }
    if let Ok(tmp_canon) = fs::canonicalize("/tmp") {
        if candidate_canon == tmp_canon {
            return true;
        }
    } else if candidate_canon == Path::new("/tmp") {
        return true;
    }
    false
}

/// Standard roots scanned on a node to discover git repositories.
pub fn default_scan_roots() -> Vec<PathBuf> {
    let mut roots = Vec::new();
    if let Ok(extra) = std::env::var("LOOP_ENGINE_WORKSPACE_ROOTS") {
        for part in extra.split(':') {
            let trimmed = part.trim();
            if !trimmed.is_empty() {
                roots.push(expand_tilde(trimmed));
            }
        }
    }
    let home = node_root_dir();
    for rel in ["github", "Developer", "work", "src", "projects"] {
        roots.push(home.join(rel));
    }
    roots.push(PathBuf::from("/work/dev"));
    let mut seen = BTreeSet::new();
    roots
        .into_iter()
        .filter(|path| path.is_dir())
        .filter(|path| {
            let key = fs::canonicalize(path).unwrap_or_else(|_| path.clone());
            seen.insert(key)
        })
        .collect()
}

fn expand_tilde(raw: &str) -> PathBuf {
    if raw == "~" {
        return node_root_dir();
    }
    if let Some(rest) = raw.strip_prefix("~/") {
        return node_root_dir().join(rest);
    }
    PathBuf::from(raw)
}

/// Discover `.git` repositories under `roots` (1–2 levels deep) and upsert them
/// into `workspace_memory` without clobbering existing behavioral keywords or counts.
pub fn discover_and_sync(store: &Store, roots: &[PathBuf]) -> Result<usize> {
    let mut found: Vec<(PathBuf, Option<String>, Option<String>)> = Vec::new();
    let mut seen = BTreeSet::new();
    for root in roots {
        scan_dir_for_repos(root, 0, 2, &mut seen, &mut found);
    }
    // Also backfill any non-home workspaces already seen in historical `tasks`.
    if let Ok(recent) = store.recent_workspaces(30) {
        for ws in recent {
            let path = PathBuf::from(&ws);
            if path.is_dir() && !is_node_root(&ws) && seen.insert(canonical_or_self(&path)) {
                let remote = read_git_remote(&path);
                let summary = read_readme_summary(&path);
                found.push((path, remote, summary));
            }
        }
    }
    let mut count = 0usize;
    for (path, remote, summary) in found {
        let ws = canonical_or_self(&path).to_string_lossy().into_owned();
        let name = model::project_name(Path::new(&ws));
        if store
            .upsert_workspace_memory(&ws, &name, remote.as_deref(), summary.as_deref())
            .is_ok()
        {
            count += 1;
        }
    }
    Ok(count)
}

fn scan_dir_for_repos(
    dir: &Path,
    depth: usize,
    max_depth: usize,
    seen: &mut BTreeSet<PathBuf>,
    out: &mut Vec<(PathBuf, Option<String>, Option<String>)>,
) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        if name.starts_with('.') || name == "target" || name == "node_modules" || name == "Archives"
        {
            continue;
        }
        let Ok(file_type) = entry.file_type() else {
            continue;
        };
        if !file_type.is_dir() {
            continue;
        }
        if path.join(".git").exists() {
            let canon = canonical_or_self(&path);
            if seen.insert(canon.clone()) {
                let remote = read_git_remote(&canon);
                let summary = read_readme_summary(&canon);
                out.push((canon, remote, summary));
            }
            continue;
        }
        if depth + 1 < max_depth {
            scan_dir_for_repos(&path, depth + 1, max_depth, seen, out);
        }
    }
}

fn canonical_or_self(path: &Path) -> PathBuf {
    fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

fn normalize_lexical_path(path: &Path) -> PathBuf {
    use std::path::Component;

    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::Prefix(p) => out.push(p.as_os_str()),
            Component::RootDir => out.push(comp.as_os_str()),
            Component::CurDir => {}
            Component::ParentDir => {
                let can_pop = matches!(out.components().next_back(), Some(Component::Normal(_)));
                if can_pop {
                    out.pop();
                } else if !out.has_root() {
                    out.push("..");
                }
            }
            Component::Normal(seg) => out.push(seg),
        }
    }
    out
}

fn resolve_host_repo_from_common_git_dir(common_dir: &Path) -> Option<PathBuf> {
    let norm = fs::canonicalize(common_dir).unwrap_or_else(|_| normalize_lexical_path(common_dir));
    let name = norm.file_name().and_then(|n| n.to_str())?;
    if name == ".git" {
        return norm
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .map(canonical_or_self);
    }
    if let Some(stem) = name.strip_suffix(".git")
        && !stem.is_empty()
    {
        return Some(norm.with_file_name(stem));
    }
    if norm.join("config").is_file()
        || norm.join("HEAD").is_file()
        || norm.join("worktrees").is_dir()
    {
        return Some(norm);
    }
    None
}

/// Parse `origin` remote `owner/repo` directly from `.git/config` or the underlying worktree
/// common Git directory `config` (supporting both standard and bare repository worktrees).
pub fn read_git_remote(repo: &Path) -> Option<String> {
    let direct_config = repo.join(".git/config");
    let config_path = if direct_config.is_file() {
        direct_config
    } else if let Some(common_dir) = resolve_worktree_common_git_dir(repo) {
        let common_config = common_dir.join("config");
        if common_config.is_file() {
            common_config
        } else {
            resolve_host_repo_from_common_git_dir(&common_dir)?.join(".git/config")
        }
    } else {
        enclosing_git_root(repo)?.join(".git/config")
    };
    let content = fs::read_to_string(config_path).ok()?;
    let mut in_origin = false;
    for raw in content.lines() {
        let line = raw.trim();
        if line.starts_with('[') {
            in_origin = line.eq_ignore_ascii_case("[remote \"origin\"]");
            continue;
        }
        if in_origin
            && let Some(rest) = line.strip_prefix("url")
            && let Some((_, value)) = rest.split_once('=')
        {
            return normalize_git_remote(value.trim());
        }
    }
    None
}

fn normalize_git_remote(url: &str) -> Option<String> {
    let trimmed = url.trim().trim_end_matches('/').trim_end_matches(".git");
    if trimmed.is_empty() {
        return None;
    }
    if let Some((_, rhs)) = trimmed.split_once(':')
        && !trimmed.contains("://")
    {
        let clean = rhs.trim_start_matches('/');
        if !clean.is_empty() {
            return Some(clean.to_owned());
        }
    }
    let parts: Vec<&str> = trimmed.split('/').filter(|s| !s.is_empty()).collect();
    if parts.len() >= 2 {
        return Some(format!(
            "{}/{}",
            parts[parts.len() - 2],
            parts[parts.len() - 1]
        ));
    }
    Some(trimmed.to_owned())
}

/// Extract the first meaningful heading/paragraph line from README.md (<= 180 chars).
pub fn read_readme_summary(repo: &Path) -> Option<String> {
    for candidate in ["README.md", "README.MD", "readme.md", "CLAUDE.md"] {
        let path = repo.join(candidate);
        let Ok(text) = fs::read_to_string(path) else {
            continue;
        };
        let mut collected = Vec::new();
        for raw in text.lines().take(24) {
            let line = raw.trim().trim_start_matches('#').trim();
            if line.is_empty()
                || line.starts_with("![")
                || line.starts_with("[![")
                || line.starts_with("```")
                || line.starts_with("<!--")
                || line.starts_with("---")
            {
                continue;
            }
            collected.push(line.to_owned());
            if collected.len() >= 2 {
                break;
            }
        }
        if !collected.is_empty() {
            let joined = collected.join(" — ");
            return Some(truncate_chars(&joined, 180));
        }
    }
    None
}

/// Record that a prompt was executed in `workspace`, accumulating learned keywords
/// and incrementing `use_count` for future auto-inference.
pub fn record_task_usage(store: &Store, workspace: &str, prompt: &str) {
    if is_node_root(workspace) {
        return;
    }
    let path = Path::new(workspace);
    let canon = canonical_or_self(path);
    let ws = canon.to_string_lossy().into_owned();
    let name = model::project_name(&canon);
    let remote = read_git_remote(&canon);
    let summary = read_readme_summary(&canon);
    let _ = store.upsert_workspace_memory(&ws, &name, remote.as_deref(), summary.as_deref());
    let extracted = extract_keywords(prompt);
    let _ = store.record_workspace_usage(&ws, &extracted);
}

/// Merge new keywords into an existing space-separated keyword string, newest first,
/// capped at `MAX_KEYWORDS_BYTES`.
pub fn merge_keywords(existing: &str, incoming: &[String]) -> String {
    let mut ordered: Vec<String> = Vec::new();
    let mut seen: BTreeSet<String> = BTreeSet::new();
    for token in incoming
        .iter()
        .map(String::as_str)
        .chain(existing.split_whitespace())
    {
        let clean = token.trim();
        if clean.is_empty() {
            continue;
        }
        let key = clean.to_ascii_lowercase();
        if seen.insert(key) {
            ordered.push(clean.to_owned());
        }
    }
    let mut out = String::new();
    for token in ordered {
        let extra = if out.is_empty() {
            token.len()
        } else {
            token.len() + 1
        };
        if out.len() + extra > MAX_KEYWORDS_BYTES {
            break;
        }
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(&token);
    }
    out
}

/// Extract meaningful English & CJK tokens from a user prompt for behavioral memory.
pub fn extract_keywords(prompt: &str) -> Vec<String> {
    const STOP_WORDS: &[&str] = &[
        "the", "and", "for", "with", "that", "this", "from", "into", "have", "will", "just",
        "check", "please", "help", "make", "need", "want", "look", "show", "run", "test", "code",
        "file", "files", "update", "fix", "add", "remove", "change", "build",
    ];
    let mut out = Vec::new();
    let mut seen = BTreeSet::new();
    let mut current = String::new();
    let flush = |buf: &mut String, out: &mut Vec<String>, seen: &mut BTreeSet<String>| {
        let token = buf.trim_matches(|c: char| matches!(c, '-' | '_' | '.'));
        if !token.is_empty() {
            let is_cjk = token.chars().any(is_cjk_char);
            let char_len = token.chars().count();
            let lower = token.to_ascii_lowercase();
            let valid = if is_cjk {
                (2..=12).contains(&char_len)
            } else {
                (3..=32).contains(&char_len) && !STOP_WORDS.contains(&lower.as_str())
            };
            if valid && seen.insert(lower) {
                out.push(token.to_owned());
            }
        }
        buf.clear();
    };

    for ch in prompt.chars().take(600) {
        if ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_') {
            if current.chars().any(is_cjk_char) {
                flush(&mut current, &mut out, &mut seen);
            }
            current.push(ch);
        } else if is_cjk_char(ch) {
            if !current.is_empty() && !current.chars().any(is_cjk_char) {
                flush(&mut current, &mut out, &mut seen);
            }
            current.push(ch);
            if current.chars().count() >= 6 {
                flush(&mut current, &mut out, &mut seen);
            }
        } else {
            flush(&mut current, &mut out, &mut seen);
        }
        if out.len() >= 18 {
            break;
        }
    }
    flush(&mut current, &mut out, &mut seen);
    out
}

fn is_cjk_char(ch: char) -> bool {
    matches!(ch as u32, 0x4E00..=0x9FFF | 0x3400..=0x4DBF)
}

/// Resolve the target workspace for a prompt when the caller omitted `workspace`
/// or passed `"auto"`.
pub fn resolve_for_prompt(
    store: &Store,
    prompt: &str,
    allow_jev: bool,
) -> Result<WorkspaceResolution> {
    if let Some(path) = extract_existing_path_from_prompt(prompt) {
        let repo_root = enclosing_git_root(&path).unwrap_or(path);
        let ws = canonical_or_self(&repo_root).to_string_lossy().into_owned();
        let project = model::project_name(Path::new(&ws));
        let root_flag = is_node_root(&ws);
        return Ok(WorkspaceResolution {
            workspace: ws,
            project,
            mode: "path_in_prompt".into(),
            confidence: 1.0,
            reason: "matched existing path mentioned in prompt".into(),
            is_node_root: root_flag,
        });
    }

    let mut candidates = store.list_workspace_memory(50)?;
    if candidates.is_empty() {
        let roots = default_scan_roots();
        let _ = discover_and_sync(store, &roots);
        candidates = store.list_workspace_memory(50)?;
    }
    candidates.retain(|row| Path::new(&row.workspace).is_dir() && !is_node_root(&row.workspace));

    if let Some(matched) = match_exact_repo_name(prompt, &candidates) {
        return Ok(WorkspaceResolution {
            workspace: matched.workspace.clone(),
            project: matched.name.clone(),
            mode: "exact_name".into(),
            confidence: 0.95,
            reason: format!("matched repository name '{}'", matched.name),
            is_node_root: false,
        });
    }

    if allow_jev && !candidates.is_empty() {
        let cfg = SupervisorConfig::load();
        if let Some(key) = cfg.typesafe_api_key.filter(|k| !k.trim().is_empty()) {
            let client = JevClient::new(key).with_model(cfg.jev_model);
            if let Ok(Some(resolved)) = route_with_jev(&client, prompt, &candidates, store.host()) {
                return Ok(resolved);
            }
        }
    }

    if let Some((matched, score)) = match_by_memory_keywords(prompt, &candidates) {
        return Ok(WorkspaceResolution {
            workspace: matched.workspace.clone(),
            project: matched.name.clone(),
            mode: "memory_keyword".into(),
            confidence: score,
            reason: format!("matched learned memory keywords for '{}'", matched.name),
            is_node_root: false,
        });
    }

    let home = node_root_dir();
    let ws = home.to_string_lossy().into_owned();
    Ok(WorkspaceResolution {
        workspace: ws,
        project: store.host().to_owned(),
        mode: "node_root".into(),
        confidence: 1.0,
        reason: "no specific repository matched; running as concurrent node-root task".into(),
        is_node_root: true,
    })
}

fn route_with_jev(
    client: &JevClient,
    prompt: &str,
    candidates: &[WorkspaceMemoryRow],
    host: &str,
) -> Result<Option<WorkspaceResolution>> {
    let top: Vec<&WorkspaceMemoryRow> = candidates.iter().take(MAX_JEV_CANDIDATES).collect();
    let mut criteria = BTreeMap::new();
    criteria.insert(
        "__node_root__".to_owned(),
        json!(
            "General host/machine task not tied to a single git repository (e.g., checking disk space, processes, LaunchAgents, SSH, system diagnostics, or general questions)."
        ),
    );
    let mut by_key: BTreeMap<String, &WorkspaceMemoryRow> = BTreeMap::new();
    for (idx, row) in top.iter().enumerate() {
        let key = format!("repo_{idx}_{}", sanitize_choice_key(&row.name));
        let mut desc = format!("Repository '{}' at {}", row.name, row.workspace);
        if let Some(remote) = row.git_remote.as_deref() {
            desc.push_str(&format!(" (remote: {remote})"));
        }
        if let Some(summary) = row.summary.as_deref() {
            desc.push_str(&format!(". Summary: {summary}"));
        }
        if !row.keywords.is_empty() {
            desc.push_str(&format!(". Past topics: {}", row.keywords));
        }
        criteria.insert(key.clone(), json!(desc));
        by_key.insert(key, row);
    }

    let mut questions = BTreeMap::new();
    questions.insert(
        "target_workspace".to_owned(),
        JevQuestion::Choice {
            instructions: json!(
                "Select which repository on this machine the user's task refers to, or choose __node_root__ if it is a general host task not tied to one repository."
            ),
            criteria,
        },
    );

    let state = json!({
        "user_prompt": truncate_chars(prompt, 1200),
    });
    let resp = client.evaluate(state, questions)?;
    let Some(JevAnswer::Choice {
        choice, confidence, ..
    }) = resp.answers.get("target_workspace")
    else {
        return Ok(None);
    };
    if choice == "__node_root__" {
        let home = node_root_dir();
        return Ok(Some(WorkspaceResolution {
            workspace: home.to_string_lossy().into_owned(),
            project: host.to_owned(),
            mode: "node_root".into(),
            confidence: *confidence,
            reason: format!(
                "JEV routed to node_root (confidence={confidence:.2}, {}ms)",
                resp.elapsed_ms
            ),
            is_node_root: true,
        }));
    }
    if *confidence >= JEV_AUTO_BIND_CONFIDENCE
        && let Some(row) = by_key.get(choice)
    {
        return Ok(Some(WorkspaceResolution {
            workspace: row.workspace.clone(),
            project: row.name.clone(),
            mode: "jev_inferred".into(),
            confidence: *confidence,
            reason: format!(
                "JEV matched '{}' (confidence={confidence:.2}, {}ms)",
                row.name, resp.elapsed_ms
            ),
            is_node_root: false,
        }));
    }
    Ok(None)
}

fn sanitize_choice_key(name: &str) -> String {
    name.chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
        .take(24)
        .collect()
}

fn extract_existing_path_from_prompt(prompt: &str) -> Option<PathBuf> {
    for raw_token in prompt.split_whitespace() {
        let cleaned = raw_token.trim_matches(|c: char| {
            matches!(
                c,
                '`' | '\'' | '"' | ',' | ';' | ')' | '(' | '[' | ']' | '。' | '，' | '：'
            )
        });
        if !(cleaned.starts_with('/') || cleaned.starts_with("~/")) {
            continue;
        }
        if cleaned.len() < 3 {
            continue;
        }
        let path = expand_tilde(cleaned);
        if path.is_dir() {
            return Some(path);
        }
        if path.is_file()
            && let Some(parent) = path.parent()
            && parent.is_dir()
        {
            return Some(parent.to_path_buf());
        }
    }
    None
}

pub fn enclosing_git_root(path: &Path) -> Option<PathBuf> {
    let mut current = Some(path);
    while let Some(dir) = current {
        if dir.join(".git").exists() {
            return Some(dir.to_path_buf());
        }
        current = dir.parent();
    }
    None
}

/// Resolve the underlying common Git directory (`<host>/.git` or `<bare>.git`) when `path`
/// resides in a linked Git worktree whose `<git_root>/.git` is a pointer file.
pub fn resolve_worktree_common_git_dir(path: &Path) -> Option<PathBuf> {
    let git_root = enclosing_git_root(path)?;
    let dot_git = git_root.join(".git");
    if !dot_git.is_file() {
        return None;
    }
    let raw = fs::read_to_string(&dot_git).ok()?;
    let raw_gitdir = raw.lines().map(str::trim).find_map(|line| {
        let (k, v) = line.split_once(':')?;
        k.trim().eq_ignore_ascii_case("gitdir").then_some(v.trim())
    })?;
    if raw_gitdir.is_empty() {
        return None;
    }
    let gitdir_joined = if Path::new(raw_gitdir).is_absolute() {
        PathBuf::from(raw_gitdir)
    } else {
        git_root.join(raw_gitdir)
    };
    let gitdir =
        fs::canonicalize(&gitdir_joined).unwrap_or_else(|_| normalize_lexical_path(&gitdir_joined));

    let commondir_file = gitdir.join("commondir");
    if commondir_file.is_file()
        && let Ok(common_raw) = fs::read_to_string(&commondir_file)
    {
        let trimmed = common_raw.trim();
        if !trimmed.is_empty() {
            let common_joined = if Path::new(trimmed).is_absolute() {
                PathBuf::from(trimmed)
            } else {
                gitdir.join(trimmed)
            };
            return Some(
                fs::canonicalize(&common_joined)
                    .unwrap_or_else(|_| normalize_lexical_path(&common_joined)),
            );
        }
    }

    if let Some(parent) = gitdir.parent()
        && parent.file_name().and_then(|n| n.to_str()) == Some("worktrees")
        && let Some(common_dir) = parent.parent()
        && !common_dir.as_os_str().is_empty()
    {
        return Some(
            fs::canonicalize(common_dir).unwrap_or_else(|_| normalize_lexical_path(common_dir)),
        );
    }

    None
}

/// Resolve the canonical host git repository root ONLY when `path` is inside a linked Git
/// worktree (`.git` pointer file resolving to a valid common Git directory). Returns `None`
/// for normal `.git` directories, plain folders, submodules, or malformed `.git` files so
/// existing workspace project names remain unchanged.
pub fn canonical_git_project_root(path: &Path) -> Option<PathBuf> {
    let common_dir = resolve_worktree_common_git_dir(path)?;
    resolve_host_repo_from_common_git_dir(&common_dir)
}

fn match_exact_repo_name<'a>(
    prompt: &str,
    candidates: &'a [WorkspaceMemoryRow],
) -> Option<&'a WorkspaceMemoryRow> {
    let prompt_lower = prompt.to_ascii_lowercase();
    let mut matches: Vec<(&WorkspaceMemoryRow, usize)> = Vec::new();
    for row in candidates {
        let name_lower = row.name.to_ascii_lowercase();
        if name_lower.len() >= 3 && contains_ascii_token(&prompt_lower, &name_lower) {
            matches.push((row, name_lower.len() * 10 + row.use_count.min(50) as usize));
            continue;
        }
        if let Some(remote) = row.git_remote.as_deref() {
            let remote_lower = remote.to_ascii_lowercase();
            if remote_lower.len() >= 5 && prompt_lower.contains(&remote_lower) {
                matches.push((
                    row,
                    remote_lower.len() * 12 + row.use_count.min(50) as usize,
                ));
            }
        }
    }
    matches.sort_by(|a, b| b.1.cmp(&a.1));
    matches.first().map(|(row, _)| *row)
}

fn contains_ascii_token(haystack: &str, needle: &str) -> bool {
    let bytes = haystack.as_bytes();
    let nlen = needle.len();
    let mut start = 0usize;
    while let Some(pos) = haystack[start..].find(needle) {
        let abs = start + pos;
        let left_ok = abs == 0 || !bytes[abs - 1].is_ascii_alphanumeric();
        let right_idx = abs + nlen;
        let right_ok = right_idx >= bytes.len() || !bytes[right_idx].is_ascii_alphanumeric();
        if left_ok && right_ok {
            return true;
        }
        start = abs + 1;
    }
    false
}

fn match_by_memory_keywords<'a>(
    prompt: &str,
    candidates: &'a [WorkspaceMemoryRow],
) -> Option<(&'a WorkspaceMemoryRow, f64)> {
    let tokens = extract_keywords(prompt);
    if tokens.is_empty() {
        return None;
    }
    let mut best: Option<(&WorkspaceMemoryRow, usize)> = None;
    for row in candidates {
        let corpus = format!(
            "{} {} {}",
            row.name.to_ascii_lowercase(),
            row.summary.as_deref().unwrap_or("").to_ascii_lowercase(),
            row.keywords.to_ascii_lowercase()
        );
        let hits = tokens
            .iter()
            .filter(|t| corpus.contains(&t.to_ascii_lowercase()))
            .count();
        if hits >= 2 && best.is_none_or(|(_, b)| hits > b) {
            best = Some((row, hits));
        }
    }
    best.map(|(row, hits)| (row, (0.60 + (hits as f64 * 0.08)).min(0.88)))
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    text.chars().take(max_chars).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn discover_extracts_git_remote_and_readme_summary() {
        let root = tempfile::tempdir().unwrap();
        let repo = root.path().join("orion-hft");
        fs::create_dir_all(repo.join(".git")).unwrap();
        fs::write(
            repo.join(".git/config"),
            "[core]\n\trepositoryformatversion = 0\n[remote \"origin\"]\n\turl = git@github.com:Pvxlabs/orion-hft.git\n",
        )
        .unwrap();
        fs::write(
            repo.join("README.md"),
            "# Orion HFT\nHigh-frequency market making replay engine.\n",
        )
        .unwrap();

        let store = Store::open(&root.path().join("engine.sqlite3")).unwrap();
        let discovered = discover_and_sync(&store, &[root.path().to_path_buf()]).unwrap();
        assert_eq!(discovered, 1);

        let rows = store.list_workspace_memory(10).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].name, "orion-hft");
        assert_eq!(rows[0].git_remote.as_deref(), Some("Pvxlabs/orion-hft"));
        assert!(
            rows[0]
                .summary
                .as_deref()
                .unwrap()
                .contains("High-frequency market making")
        );
    }

    #[test]
    fn resolver_matches_explicit_path_exact_name_memory_and_node_root() {
        let root = tempfile::tempdir().unwrap();
        let repo_loop = root.path().join("loop");
        let repo_orion = root.path().join("orion-hft");
        fs::create_dir_all(repo_loop.join(".git")).unwrap();
        fs::create_dir_all(repo_orion.join(".git")).unwrap();

        let store = Store::open(&root.path().join("engine.sqlite3")).unwrap();
        discover_and_sync(&store, &[root.path().to_path_buf()]).unwrap();

        record_task_usage(
            &store,
            &repo_orion.to_string_lossy(),
            "优化 leadmm 回测脚本和盘口滑点参数",
        );

        let r1 = resolve_for_prompt(
            &store,
            &format!("请检查 {} 里的配置", repo_loop.display()),
            false,
        )
        .unwrap();
        assert_eq!(r1.mode, "path_in_prompt");
        assert_eq!(r1.project, "loop");
        assert!(!r1.is_node_root);

        let r2 = resolve_for_prompt(&store, "帮我看看 loop 的侧边栏进度条", false).unwrap();
        assert_eq!(r2.mode, "exact_name");
        assert_eq!(r2.project, "loop");

        let r3 = resolve_for_prompt(&store, "重新跑一下 leadmm 回测脚本", false).unwrap();
        assert_eq!(r3.mode, "memory_keyword");
        assert_eq!(r3.project, "orion-hft");

        let r4 = resolve_for_prompt(&store, "查一下磁盘剩余空间", false).unwrap();
        assert_eq!(r4.mode, "node_root");
        assert!(r4.is_node_root);
        assert!(is_node_root(&r4.workspace));
    }

    #[test]
    fn git_worktree_pointer_resolves_canonical_host_repo_project_name_and_remote() {
        let root = tempfile::tempdir().unwrap();
        let host_repo = root.path().join("loop");
        let wt_gitdir_rel = host_repo.join(".git/worktrees/tsk_rel");
        let wt_gitdir_abs = host_repo.join(".git/worktrees/tsk_abs");
        fs::create_dir_all(&wt_gitdir_rel).unwrap();
        fs::create_dir_all(&wt_gitdir_abs).unwrap();
        fs::write(
            host_repo.join(".git/config"),
            "[core]\n\trepositoryformatversion = 0\n[remote \"origin\"]\n\turl = git@github.com:Pvxlabs/loop.git\n",
        )
        .unwrap();
        fs::write(wt_gitdir_rel.join("commondir"), "../..\n").unwrap();

        // 1. Worktree with relative `gitdir:` + `commondir` pointer file.
        let wt_rel = host_repo.join(".loop/worktrees/tsk_rel");
        let wt_rel_sub = wt_rel.join("kernel/src/engine");
        fs::create_dir_all(&wt_rel_sub).unwrap();
        fs::write(
            wt_rel.join(".git"),
            "gitdir: ../../../.git/worktrees/tsk_rel\n",
        )
        .unwrap();

        let expected_host = fs::canonicalize(&host_repo).unwrap();
        assert_eq!(
            canonical_git_project_root(&wt_rel),
            Some(expected_host.clone())
        );
        assert_eq!(
            canonical_git_project_root(&wt_rel_sub),
            Some(expected_host.clone())
        );
        assert_eq!(crate::engine::model::project_name(&wt_rel), "loop");
        assert_eq!(crate::engine::model::project_name(&wt_rel_sub), "engine");
        assert_eq!(read_git_remote(&wt_rel).as_deref(), Some("Pvxlabs/loop"));

        // 2. Sibling worktree with absolute `gitdir:` and `/worktrees/<wt>` parent fallback (no commondir file).
        let wt_abs = root.path().join("external-worktrees/tsk_abs");
        fs::create_dir_all(&wt_abs).unwrap();
        fs::write(
            wt_abs.join(".git"),
            format!("gitdir: {}\n", wt_gitdir_abs.display()),
        )
        .unwrap();
        assert_eq!(canonical_git_project_root(&wt_abs), Some(expected_host));
        assert_eq!(crate::engine::model::project_name(&wt_abs), "loop");
        assert_eq!(read_git_remote(&wt_abs).as_deref(), Some("Pvxlabs/loop"));
    }

    #[test]
    fn project_name_preserves_non_worktree_workspaces_and_resolves_bare_worktree_remote() {
        use std::os::unix::fs::symlink;

        let root = tempfile::tempdir().unwrap();

        // 1. Ordinary git repository (`.git` directory) & subdirectory workspace keep leaf directory names.
        let host_repo = root.path().join("loop");
        let repo_subdir = host_repo.join("kernel");
        fs::create_dir_all(host_repo.join(".git")).unwrap();
        fs::create_dir_all(&repo_subdir).unwrap();
        fs::write(
            host_repo.join(".git/config"),
            "[remote \"origin\"]\n\turl = git@github.com:Pvxlabs/loop.git\n",
        )
        .unwrap();
        assert_eq!(canonical_git_project_root(&host_repo), None);
        assert_eq!(canonical_git_project_root(&repo_subdir), None);
        assert_eq!(crate::engine::model::project_name(&host_repo), "loop");
        assert_eq!(crate::engine::model::project_name(&repo_subdir), "kernel");
        assert_eq!(
            read_git_remote(&repo_subdir).as_deref(),
            Some("Pvxlabs/loop")
        );

        // 2. Dotfiles `$HOME` with `.git` directory must NOT hijack non-git child workspaces.
        let dotfiles_home = root.path().join("alice");
        let scratch_ws = dotfiles_home.join("workspaces/my-scratch-app");
        fs::create_dir_all(dotfiles_home.join(".git")).unwrap();
        fs::create_dir_all(&scratch_ws).unwrap();
        assert_eq!(
            crate::engine::model::project_name(&scratch_ws),
            "my-scratch-app"
        );

        // 3. Submodule `.git` file (`modules/...`) and malformed `.git` file keep their own leaf names.
        let submod = host_repo.join("vendor/opaque-core");
        fs::create_dir_all(host_repo.join(".git/modules/opaque-core")).unwrap();
        fs::create_dir_all(&submod).unwrap();
        fs::write(
            submod.join(".git"),
            "gitdir: ../../.git/modules/opaque-core\n",
        )
        .unwrap();
        assert_eq!(crate::engine::model::project_name(&submod), "opaque-core");

        let broken_wt = root.path().join("broken-wt");
        fs::create_dir_all(&broken_wt).unwrap();
        fs::write(broken_wt.join(".git"), "not a valid gitdir pointer\n").unwrap();
        assert_eq!(crate::engine::model::project_name(&broken_wt), "broken-wt");

        // 4. Bare repository worktrees (`orion.git`) resolve both host project name ("orion") and `origin` remote.
        let bare_repo = root.path().join("orion.git");
        let bare_wt_gitdir_a = bare_repo.join("worktrees/tsk_bare_a");
        let bare_wt_gitdir_b = bare_repo.join("worktrees/tsk_bare_b");
        fs::create_dir_all(&bare_wt_gitdir_a).unwrap();
        fs::create_dir_all(&bare_wt_gitdir_b).unwrap();
        fs::write(
            bare_repo.join("config"),
            "[core]\n\trepositoryformatversion = 0\n\tbare = true\n[remote \"origin\"]\n\turl = https://github.com/Pvxlabs/orion.git\n",
        )
        .unwrap();
        fs::write(bare_wt_gitdir_a.join("commondir"), "../..\n").unwrap();

        let wt_bare_a = root.path().join("worktrees/tsk_bare_a");
        fs::create_dir_all(&wt_bare_a).unwrap();
        fs::write(
            wt_bare_a.join(".git"),
            "gitdir: ../../orion.git/worktrees/tsk_bare_a\n",
        )
        .unwrap();
        assert_eq!(crate::engine::model::project_name(&wt_bare_a), "orion");
        assert_eq!(
            read_git_remote(&wt_bare_a).as_deref(),
            Some("Pvxlabs/orion")
        );

        let wt_bare_b = root.path().join("worktrees/tsk_bare_b");
        fs::create_dir_all(&wt_bare_b).unwrap();
        fs::write(
            wt_bare_b.join(".git"),
            format!("gitdir: {}\n", bare_wt_gitdir_b.display()),
        )
        .unwrap();
        assert_eq!(crate::engine::model::project_name(&wt_bare_b), "orion");
        assert_eq!(
            read_git_remote(&wt_bare_b).as_deref(),
            Some("Pvxlabs/orion")
        );

        // 5. Symlink workspace paths always keep the symlink's own file_name().
        let sym_repo = root.path().join("loop-alias");
        let sym_wt = root.path().join("orion-wt-alias");
        symlink(&host_repo, &sym_repo).unwrap();
        symlink(&wt_bare_a, &sym_wt).unwrap();
        assert_eq!(crate::engine::model::project_name(&sym_repo), "loop-alias");
        assert_eq!(
            crate::engine::model::project_name(&sym_wt),
            "orion-wt-alias"
        );
    }
}
