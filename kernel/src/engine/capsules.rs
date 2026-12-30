//! Domain-scoped Memory Capsules (`~/.local/share/loop/capsules/<id>.json`).
//!
//! Each capsule isolates shared Markdown memory recall (`memory_projects`),
//! repository pointers (`repos`), preferred MCPs (`mcps`), domain
//! skills/runbooks (`skills_and_runbooks`), and routing hints (`routing_hint`)
//! so unrelated projects never bleed into a task's prompt context.
//!
//! Design invariants:
//! - Single human-readable JSON file per capsule under `<capsules_root>/<id>.json`.
//! - Three built-in presets (`strategy-dev`, `loop-dev`, `infra-ops`) are seeded
//!   on demand when absent; existing user edits on disk are never overwritten.
//! - Auto resolution (`auto` / `None`) uses System 1 JEV (when enabled and
//!   configured) with deterministic keyword + workspace heuristics, and
//!   auto-incubates a fresh `origin = "auto"` capsule on domain miss so new
//!   repos/domains never pollute existing capsules.

use crate::engine::{
    Result, model, repo_steward,
    supervisor::{
        SupervisorConfig,
        jev::{JevAnswer, JevClient, JevQuestion},
    },
    workspace_memory::{self, WorkspaceMemoryRow},
};
use chrono::{DateTime, SecondsFormat, Utc};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Write,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::{
        Mutex, MutexGuard, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
};

static ATOMIC_TMP_SEQ: AtomicU64 = AtomicU64::new(0);
static CAPSULES_IO_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

fn io_lock() -> &'static Mutex<()> {
    CAPSULES_IO_LOCK.get_or_init(|| Mutex::new(()))
}

struct CapsuleWriteGuard {
    _flock: fs::File,
    _mutex: MutexGuard<'static, ()>,
}

fn acquire_capsule_write_lock(root: &Path) -> Result<CapsuleWriteGuard> {
    let mutex = io_lock()
        .lock()
        .map_err(|_| "CAPSULE_LOCK_POISONED".to_owned())?;
    let flock = acquire_capsule_sync_lock(root)?;
    Ok(CapsuleWriteGuard {
        _flock: flock,
        _mutex: mutex,
    })
}

const JEV_MATCH_CONFIDENCE: f64 = 0.65;
const HEURISTIC_MATCH_THRESHOLD: usize = 30;
const NEW_DOMAIN_CHOICE: &str = "__new_domain__";
const CAPSULE_TOMBSTONES_FILE: &str = ".tombstones.json";
const MAX_CAPSULE_TOMBSTONES: usize = 256;

fn is_builtin_capsule_id(slug: &str) -> bool {
    matches!(slug, "strategy-dev" | "loop-dev" | "infra-ops")
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CapsuleOrigin {
    Builtin,
    Auto,
    Custom,
}

impl CapsuleOrigin {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Builtin => "builtin",
            Self::Auto => "auto",
            Self::Custom => "custom",
        }
    }
}

pub const MAX_CAPSULE_PREFERENCES: usize = 20;
pub const MAX_CAPSULE_SKILLS: usize = 6;
pub const MAX_SKILL_TITLE_CHARS: usize = 36;
pub const MAX_SKILL_BODY_CHARS: usize = 240;
pub const MAX_INJECTED_SKILLS_PER_PROMPT: usize = 4;
pub const MAX_INJECTED_SKILLS_CHARS: usize = 1000;
pub const MAX_V2_INLINE_SKILLS: usize = 3;
pub const MAX_V2_INLINE_SKILLS_CHARS: usize = 460;
pub const MAX_SKILL_PATHS: usize = 8;
pub const SKILL_DECAY_DAYS: i64 = 30;

fn is_false(v: &bool) -> bool {
    !*v
}

fn is_zero_i32(v: &i32) -> bool {
    *v == 0
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CapsuleSkill {
    pub id: String,
    pub title: String,
    pub body: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub paths: Vec<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub always_on: bool,
    #[serde(default)]
    pub hits: u64,
    #[serde(default, skip_serializing_if = "is_zero_i32")]
    pub utility_score: i32,
    #[serde(default)]
    pub created_at: String,
    #[serde(default)]
    pub last_used_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_hint: Option<String>,
}

/// Structured JSON handoff ledger (`<capsules_root>/ledgers/<id>.json`) for multi-task continuity.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CapsuleLedger {
    pub capsule_id: String,
    #[serde(default)]
    pub active_goal: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub verified_artifacts: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub open_blockers: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_step: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_task_ref: Option<String>,
    #[serde(default)]
    pub updated_at: String,
}

/// Result of rendering a Capsule V2 progressive-disclosure header.
#[derive(Clone, Debug, Default)]
pub struct CapsuleV2Render {
    pub block: String,
    pub inlined_skill_ids: Vec<String>,
    pub deferred_skills: Vec<CapsuleSkill>,
}

fn default_external_source_enabled() -> bool {
    true
}

fn default_external_source_max_items() -> usize {
    4
}

/// Read-only external signal source for Proactive Cruise Outer Loop.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExternalSourceSpec {
    pub id: String,
    pub label: String,
    /// Supported kinds: "arxiv", "atom_rss"
    pub kind: String,
    /// arXiv search query (for "arxiv") or HTTPS Atom/RSS URL (for "atom_rss")
    pub target: String,
    #[serde(default = "default_external_source_enabled")]
    pub enabled: bool,
    #[serde(default = "default_external_source_max_items")]
    pub max_items: usize,
}

/// Default Outer Loop external sources for built-in capsules.
/// Used both when seeding new built-in capsules and as a non-destructive fallback
/// for existing on-disk capsules that predate `external_sources`.
pub fn default_external_sources_for_capsule(capsule_id: &str) -> Vec<ExternalSourceSpec> {
    match capsule_id {
        "strategy-dev" => vec![
            ExternalSourceSpec {
                id: "arxiv-qfin-microstructure".to_owned(),
                label: "arXiv 量化前沿".to_owned(),
                kind: "arxiv".to_owned(),
                target: "cat:q-fin.TR OR cat:q-fin.ST".to_owned(),
                enabled: true,
                max_items: 4,
            },
            ExternalSourceSpec {
                id: "binance-api-changelog".to_owned(),
                label: "Binance API 动态".to_owned(),
                kind: "github_commits".to_owned(),
                target: "binance/binance-spot-api-docs@master".to_owned(),
                enabled: true,
                max_items: 3,
            },
            ExternalSourceSpec {
                id: "bybit-api-changelog".to_owned(),
                label: "Bybit API 动态".to_owned(),
                kind: "github_commits".to_owned(),
                target: "bybit-exchange/docs@main".to_owned(),
                enabled: true,
                max_items: 3,
            },
            ExternalSourceSpec {
                id: "hyperliquid-sdk-updates".to_owned(),
                label: "Hyperliquid 动态".to_owned(),
                kind: "github_commits".to_owned(),
                target: "hyperliquid-dex/hyperliquid-rust-sdk@master".to_owned(),
                enabled: true,
                max_items: 2,
            },
            ExternalSourceSpec {
                id: "janestreet-tech-blog".to_owned(),
                label: "Jane Street Tech Blog".to_owned(),
                kind: "atom_rss".to_owned(),
                target: "https://blog.janestreet.com/feed.xml".to_owned(),
                enabled: true,
                max_items: 2,
            },
            ExternalSourceSpec {
                id: "hftbacktest-updates".to_owned(),
                label: "hftbacktest 撮合演进".to_owned(),
                kind: "github_commits".to_owned(),
                target: "nkaz001/hftbacktest@master".to_owned(),
                enabled: true,
                max_items: 2,
            },
            ExternalSourceSpec {
                id: "lilian-weng-blog".to_owned(),
                label: "Lil'Log 深度综述".to_owned(),
                kind: "atom_rss".to_owned(),
                target: "https://lilianweng.github.io/index.xml".to_owned(),
                enabled: true,
                max_items: 2,
            },
            ExternalSourceSpec {
                id: "ahead-of-ai".to_owned(),
                label: "Ahead of AI 架构前沿".to_owned(),
                kind: "atom_rss".to_owned(),
                target: "https://magazine.sebastianraschka.com/feed".to_owned(),
                enabled: true,
                max_items: 2,
            },
        ],
        "loop-dev" => vec![
            ExternalSourceSpec {
                id: "arxiv-cs-se-ai-agents".to_owned(),
                label: "arXiv Agent/工程前沿".to_owned(),
                kind: "arxiv".to_owned(),
                target: "cat:cs.SE OR cat:cs.AI".to_owned(),
                enabled: true,
                max_items: 4,
            },
            ExternalSourceSpec {
                id: "simon-willison-blog".to_owned(),
                label: "Simon Willison Agent/MCP".to_owned(),
                kind: "atom_rss".to_owned(),
                target: "https://simonwillison.net/atom/everything/".to_owned(),
                enabled: true,
                max_items: 3,
            },
            ExternalSourceSpec {
                id: "matklad-blog".to_owned(),
                label: "matklad Rust 架构".to_owned(),
                kind: "atom_rss".to_owned(),
                target: "https://matklad.github.io/feed.xml".to_owned(),
                enabled: true,
                max_items: 2,
            },
            ExternalSourceSpec {
                id: "this-week-in-rust".to_owned(),
                label: "This Week in Rust".to_owned(),
                kind: "atom_rss".to_owned(),
                target: "https://this-week-in-rust.org/rss.xml".to_owned(),
                enabled: true,
                max_items: 2,
            },
        ],
        "infra-ops" => vec![
            ExternalSourceSpec {
                id: "brendan-gregg-blog".to_owned(),
                label: "Brendan Gregg 系统性能".to_owned(),
                kind: "atom_rss".to_owned(),
                target: "https://www.brendangregg.com/blog/rss.xml".to_owned(),
                enabled: true,
                max_items: 2,
            },
            ExternalSourceSpec {
                id: "easyperf-blog".to_owned(),
                label: "Easyperf CPU/SIMD 压榨".to_owned(),
                kind: "atom_rss".to_owned(),
                target: "https://easyperf.net/feed.xml".to_owned(),
                enabled: true,
                max_items: 2,
            },
            ExternalSourceSpec {
                id: "lwn-headlines".to_owned(),
                label: "LWN.net 内核周报".to_owned(),
                kind: "atom_rss".to_owned(),
                target: "https://lwn.net/headlines/rss".to_owned(),
                enabled: true,
                max_items: 3,
            },
            ExternalSourceSpec {
                id: "julia-evans-blog".to_owned(),
                label: "Julia Evans 系统排障".to_owned(),
                kind: "atom_rss".to_owned(),
                target: "https://jvns.ca/atom.xml".to_owned(),
                enabled: true,
                max_items: 2,
            },
        ],
        _ => Vec::new(),
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CapsulePreferences {
    #[serde(default)]
    pub liked: Vec<String>,
    #[serde(default)]
    pub disliked: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RepoFactsStatus {
    pub repo: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    pub exists: bool,
    pub line_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
}

#[derive(Clone, Debug, Serialize)]
pub struct CapsulePageItem {
    #[serde(flatten)]
    pub capsule: MemoryCapsule,
    pub repo_facts: Vec<RepoFactsStatus>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ledger: Option<CapsuleLedger>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct MemoryCapsule {
    pub id: String,
    pub name: String,
    pub icon: String,
    pub origin: CapsuleOrigin,
    pub description: String,
    #[serde(default)]
    pub repos: Vec<String>,
    #[serde(default)]
    pub memory_projects: Vec<String>,
    #[serde(default)]
    pub mcps: Vec<String>,
    #[serde(default)]
    pub skills_and_runbooks: Vec<String>,
    #[serde(default)]
    pub routing_hint: String,
    #[serde(default)]
    pub keywords: Vec<String>,
    #[serde(default)]
    pub use_count: u64,
    #[serde(default)]
    pub updated_at: String,
    #[serde(default)]
    pub preference_signals: CapsulePreferences,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub external_sources: Vec<ExternalSourceSpec>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub learned_skills: Vec<CapsuleSkill>,
}

impl MemoryCapsule {
    /// Return unified procedural skills for this capsule (capped at `MAX_CAPSULE_SKILLS`).
    /// Transparently projects legacy `skills_and_runbooks` strings when `learned_skills` is empty.
    pub fn effective_skills(&self) -> Vec<CapsuleSkill> {
        if !self.learned_skills.is_empty() {
            return self
                .learned_skills
                .iter()
                .cloned()
                .take(MAX_CAPSULE_SKILLS)
                .collect();
        }
        let fallback_ts = if self.updated_at.trim().is_empty() {
            model::now()
        } else {
            self.updated_at.clone()
        };
        self.skills_and_runbooks
            .iter()
            .filter_map(|raw| parse_legacy_skill(raw, &fallback_ts))
            .take(MAX_CAPSULE_SKILLS)
            .collect()
    }

    /// Mirror `learned_skills` back into `skills_and_runbooks` so legacy readers stay in sync.
    pub fn sync_legacy_skills_from_learned(&mut self) {
        self.skills_and_runbooks = self
            .learned_skills
            .iter()
            .take(MAX_CAPSULE_SKILLS)
            .map(|s| {
                if s.body.trim().is_empty() {
                    s.title.clone()
                } else {
                    format!("{}：{}", s.title, s.body)
                }
            })
            .collect();
    }

    /// Return configured Outer Loop external sources, falling back to built-in
    /// defaults only for legacy on-disk capsules that predate `external_sources`.
    pub fn effective_external_sources(&self) -> Vec<ExternalSourceSpec> {
        if !self.external_sources.is_empty() {
            self.external_sources.clone()
        } else {
            default_external_sources_for_capsule(&self.id)
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct CapsuleResolution {
    pub mode: String,
    pub capsule: Option<MemoryCapsule>,
    pub confidence: f64,
    pub reason: String,
}

/// Resolve the capsules directory colocated with a specific `engine.sqlite3`
/// path (respecting `LOOP_CAPSULES_DIR` and `LOOP_MEMORY_DIR` overrides).
pub fn capsules_root_for_db(db_path: &Path) -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_CAPSULES_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    if let Some(mem_custom) = std::env::var_os("LOOP_MEMORY_DIR").filter(|v| !v.is_empty()) {
        let mem_path = PathBuf::from(mem_custom);
        if let Some(parent) = mem_path.parent().filter(|p| !p.as_os_str().is_empty()) {
            return parent.join("capsules");
        }
    }
    if let Some(parent) = db_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        return parent.join("capsules");
    }
    capsules_root()
}

/// Default capsules directory (`~/.local/share/loop/capsules`).
pub fn capsules_root() -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_CAPSULES_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    if let Some(mem_custom) = std::env::var_os("LOOP_MEMORY_DIR").filter(|v| !v.is_empty()) {
        let mem_path = PathBuf::from(mem_custom);
        if let Some(parent) = mem_path.parent().filter(|p| !p.as_os_str().is_empty()) {
            return parent.join("capsules");
        }
    }
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        return PathBuf::from(xdg).join("loop/capsules");
    }
    std::env::var_os("HOME")
        .map(|h| PathBuf::from(h).join(".local/share/loop/capsules"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop-capsules"))
}

/// Derive the sibling capsules directory for a given memory root directory.
pub fn capsules_root_for_memory_root(memory_root: &Path) -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_CAPSULES_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    memory_root
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .map(|p| p.join("capsules"))
        .unwrap_or_else(capsules_root)
}

/// Built-in preset definitions in canonical display order.
pub fn builtin_capsules() -> Vec<MemoryCapsule> {
    let ts = model::now();
    vec![
        MemoryCapsule {
            id: "strategy-dev".to_owned(),
            name: "策略研发".to_owned(),
            icon: "chart.line.uptrend.xyaxis".to_owned(),
            origin: CapsuleOrigin::Builtin,
            description: "量化策略研究、ORION/microfm 建模、回测与特征工程".to_owned(),
            repos: vec!["ORION".to_owned(), "orion-microfm".to_owned()],
            memory_projects: vec![
                "orion".to_owned(),
                "orion-hft".to_owned(),
                "orion-microfm".to_owned(),
                "regime_x".to_owned(),
            ],
            mcps: vec!["orion-hft".to_owned()],
            skills_and_runbooks: vec![
                "服务器 Runbook：所有回测、hft-replay/orion-sim、参数扫描、OOS 与模型训练统一走 loop-exp run（自动接入指标与实验卡片）；仅编译/数据预处理/运维长任务走 loop-job run，禁止手工轮询与散落状态文件".to_owned(),
                "RAW 数据调用与展开：按统一数据契约读取与展开原始逐笔/订单簿 RAW 数据".to_owned(),
                "交易所标的分类：严格区分交易所与合约/现货标的分组、费率及滑点假设".to_owned(),
                "训练数据类型与零样本防过拟合门禁：校验训练数据类型、样本内外时间切分与零样本防过拟合门禁（PASS / MARGINAL / NO_GO）".to_owned(),
                "Pi 套件与只读审计（loop-pi-kit）：读取陌生 .json/.jsonl/.zst/.omfm/.osig/.film 产物前先调 inspect_artifact 探明结构与魔数；独立审计与上线前预检传 read_only: true 启用内核只读双锁".to_owned(),
            ],
            routing_hint: "复杂策略建模与零样本评估优先高推理档位（Neon / Carbon high），回测与实验统一走 loop-exp run".to_owned(),
            keywords: vec![
                "orion".to_owned(),
                "orion-hft".to_owned(),
                "orion-microfm".to_owned(),
                "microfm".to_owned(),
                "regime_x".to_owned(),
                "strategy".to_owned(),
                "backtest".to_owned(),
                "hft-replay".to_owned(),
                "orion-sim".to_owned(),
                "leadmm".to_owned(),
                "alpha".to_owned(),
                "策略".to_owned(),
                "回测".to_owned(),
                "因子".to_owned(),
                "特征".to_owned(),
                "滑点".to_owned(),
                "零样本".to_owned(),
                "过拟合".to_owned(),
                "标的".to_owned(),
            ],
            use_count: 0,
            updated_at: ts.clone(),
            preference_signals: CapsulePreferences::default(),
            external_sources: default_external_sources_for_capsule("strategy-dev"),
            learned_skills: Vec::new(),
        },
        MemoryCapsule {
            id: "loop-dev".to_owned(),
            name: "Loop 开发".to_owned(),
            icon: "arrow.triangle.2.circlepath".to_owned(),
            origin: CapsuleOrigin::Builtin,
            description: "LOOP 引擎 Rust 内核、macOS SwiftUI 客户端与多 Agent 协作开发".to_owned(),
            repos: vec!["loop".to_owned()],
            memory_projects: vec!["loop".to_owned()],
            mcps: vec![
                "github".to_owned(),
                "imac-loop".to_owned(),
                "loop".to_owned(),
            ],
            skills_and_runbooks: vec![
                "Linear 极简 UI：MonitorApp 严格遵循 DesignTokens.swift 与 Linear 极简美学，零冗余副标题与花哨卡片".to_owned(),
                "ADR-007 纯 Rust 后端：Rust 为唯一后端运行时与状态权威，Swift 仅负责 macOS UI，禁止新增 Python 运行时或业务逻辑；新增模块须更新 architecture/source-policy.json 并跑 loop-source-audit --check-project".to_owned(),
                "Repo Steward 与 FACTS.md：直接信赖根目录 FACTS.md，禁止私建临时 git worktree；FACTS.md 仅由 Repo Steward 自动原地覆写（<=60行）".to_owned(),
                "Gemini Desktop 协作契约与模型路由：DeepSeek 走 Pi，Gemini 全系走 AGY；遵循 L0 DeepSeek Flash -> L1 AGY Helium -> L2-Eng DeepSeek Flash (5h<25% 切 AGY Neon) / L2-Research AGY Neon -> L3 AGY Carbon 路由与 loop-mcp 工具契约".to_owned(),
                "Pi 套件与只读双锁（loop-pi-kit）：Pi 默认挂载 loop-pi-kit（5 扩展 + +codemode + inspect_artifact + loop-mem-* 动态记忆覆盖）；只读审计任务传 read_only: true 强制 LOOP_READONLY=1 与 --exclude-tools write,edit".to_owned(),
            ],
            routing_hint: "Rust 内核与 SwiftUI 工程任务默认 L2-Eng Pi DeepSeek V4.1 Flash（5h<25% 回退 AGY Neon），简单单测走 AGY Helium，复杂架构/核心状态机走 AGY Carbon".to_owned(),
            keywords: vec![
                "loop".to_owned(),
                "loop-engine".to_owned(),
                "loop-mcp".to_owned(),
                "loop-supervisor".to_owned(),
                "monitorapp".to_owned(),
                "swiftui".to_owned(),
                "adr-007".to_owned(),
                "repo_steward".to_owned(),
                "facts.md".to_owned(),
                "source-policy".to_owned(),
                "composer".to_owned(),
                "observer".to_owned(),
                "capsule".to_owned(),
                "记忆体".to_owned(),
                "胶囊".to_owned(),
            ],
            use_count: 0,
            updated_at: ts.clone(),
            preference_signals: CapsulePreferences::default(),
            external_sources: default_external_sources_for_capsule("loop-dev"),
            learned_skills: Vec::new(),
        },
        MemoryCapsule {
            id: "infra-ops".to_owned(),
            name: "数据与运维".to_owned(),
            icon: "server.rack".to_owned(),
            origin: CapsuleOrigin::Builtin,
            description: "多节点基础设施拓扑、行情录制、存储同步与运维巡检".to_owned(),
            repos: vec!["orion-mkt-recorder".to_owned(), "infra".to_owned()],
            memory_projects: vec![
                "imac".to_owned(),
                "p620".to_owned(),
                "orion-mkt-recorder".to_owned(),
                "infra".to_owned(),
            ],
            mcps: vec!["imac-loop".to_owned(), "loop".to_owned()],
            skills_and_runbooks: vec![
                "iMac / Air / P620 / 东京 / GCP 拓扑：P620 为主算力与记忆 Hub，iMac 为主开发与客户端，Air 为便携节点，东京/GCP 为远端行情与执行节点".to_owned(),
                "/cold 与 /hot 盘同步清理 Runbook：历史大文件归档走 /cold，热数据与缓存关注 /hot 与 /work/cache 配额，清理前确认归档完整且无进程占用".to_owned(),
            ],
            routing_hint: "常规巡检与只读诊断优先 L0/L1（Pi DeepSeek Flash / AGY Helium），生产配置或跨机同步变更须审慎校验".to_owned(),
            keywords: vec![
                "imac".to_owned(),
                "p620".to_owned(),
                "air".to_owned(),
                "gcp".to_owned(),
                "tokyo".to_owned(),
                "orion-mkt-recorder".to_owned(),
                "recorder".to_owned(),
                "infra".to_owned(),
                "tailscale".to_owned(),
                "systemd".to_owned(),
                "launchd".to_owned(),
                "/cold".to_owned(),
                "/hot".to_owned(),
                "东京".to_owned(),
                "运维".to_owned(),
                "磁盘".to_owned(),
                "巡检".to_owned(),
                "录制".to_owned(),
            ],
            use_count: 0,
            updated_at: ts,
            preference_signals: CapsulePreferences::default(),
            external_sources: default_external_sources_for_capsule("infra-ops"),
            learned_skills: Vec::new(),
        },
    ]
}

/// Seed missing built-in presets into `root/<id>.json` without overwriting
/// existing files, then return all capsules in canonical display order.
pub fn ensure_builtin_capsules(root: &Path) -> Result<Vec<MemoryCapsule>> {
    let _lock = acquire_capsule_write_lock(root)?;
    ensure_builtin_capsules_unlocked(root)
}

fn ensure_builtin_capsules_unlocked(root: &Path) -> Result<Vec<MemoryCapsule>> {
    fs::create_dir_all(root).map_err(|e| format!("CAPSULE_DIR_CREATE:{e}"))?;
    let _ = fs::set_permissions(root, fs::Permissions::from_mode(0o700));
    for preset in builtin_capsules() {
        let path = capsule_file_path(root, &preset.id);
        if !path.exists() {
            save_capsule_unlocked(root, &preset)?;
        }
    }
    list_capsules(root)
}

/// Read all valid `<root>/<id>.json` files without creating missing builtins.
/// If `root` does not exist yet, callers needing presets should call
/// `ensure_builtin_capsules` first.
pub fn list_capsules(root: &Path) -> Result<Vec<MemoryCapsule>> {
    if !root.exists() {
        return Ok(Vec::new());
    }
    let tombstones = load_capsule_tombstones_unlocked(root);
    let mut items = Vec::new();
    let entries = fs::read_dir(root).map_err(|e| format!("CAPSULE_DIR_READ:{e}"))?;
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() || path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        if path
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n.starts_with('.'))
        {
            continue;
        }
        let Ok(raw) = fs::read_to_string(&path) else {
            continue;
        };
        let Ok(mut cap) = serde_json::from_str::<MemoryCapsule>(&raw) else {
            continue;
        };
        if cap.id.trim().is_empty() {
            continue;
        }
        cap.id = sanitize_capsule_slug(&cap.id);
        if cap.id.is_empty() || is_capsule_suppressed_by_tombstones(&cap, &tombstones) {
            continue;
        }
        items.push(cap);
    }
    sort_capsules(&mut items);
    Ok(items)
}

/// Ensure builtins exist and return a `/v1/capsules` HTTP envelope.
pub fn list_capsules_page(root: &Path) -> Result<serde_json::Value> {
    list_capsules_page_with_workspaces(root, &[])
}

/// Ensure builtins exist and return a `/v1/capsules` HTTP envelope enriched with local
/// `FACTS.md` status for each capsule's associated repositories.
pub fn list_capsules_page_with_workspaces(
    root: &Path,
    known_workspaces: &[WorkspaceMemoryRow],
) -> Result<serde_json::Value> {
    let items = ensure_builtin_capsules(root)?;
    let enriched: Vec<CapsulePageItem> = items
        .into_iter()
        .map(|mut capsule| {
            if capsule.external_sources.is_empty() {
                capsule.external_sources = capsule.effective_external_sources();
            }
            let repo_facts = probe_repo_facts_for_capsule(&capsule, known_workspaces);
            let ledger = load_capsule_ledger(root, &capsule.id).ok().flatten();
            CapsulePageItem {
                capsule,
                repo_facts,
                ledger,
            }
        })
        .collect();
    Ok(json!({
        "schema_version": "1",
        "items": enriched,
    }))
}

pub fn probe_repo_facts_for_capsule(
    capsule: &MemoryCapsule,
    known_workspaces: &[WorkspaceMemoryRow],
) -> Vec<RepoFactsStatus> {
    let mut out = Vec::new();
    let mut seen = BTreeSet::new();
    for raw_repo in &capsule.repos {
        let repo = raw_repo.trim();
        if repo.is_empty() || !seen.insert(repo.to_ascii_lowercase()) {
            continue;
        }
        let resolved = resolve_repo_path(repo, None, known_workspaces);
        let status = match resolved {
            Some(dir) => {
                let facts_path = dir.join("FACTS.md");
                if let Ok(meta) = fs::metadata(&facts_path)
                    && meta.is_file()
                {
                    let line_count = fs::read_to_string(&facts_path)
                        .map(|raw| raw.lines().count())
                        .unwrap_or(0);
                    let updated_at = meta.modified().ok().map(|t| {
                        DateTime::<Utc>::from(t).to_rfc3339_opts(SecondsFormat::Secs, true)
                    });
                    RepoFactsStatus {
                        repo: repo.to_owned(),
                        path: Some(facts_path.to_string_lossy().into_owned()),
                        exists: true,
                        line_count,
                        updated_at,
                    }
                } else {
                    RepoFactsStatus {
                        repo: repo.to_owned(),
                        path: Some(facts_path.to_string_lossy().into_owned()),
                        exists: false,
                        line_count: 0,
                        updated_at: None,
                    }
                }
            }
            None => RepoFactsStatus {
                repo: repo.to_owned(),
                path: None,
                exists: false,
                line_count: 0,
                updated_at: None,
            },
        };
        out.push(status);
    }
    out
}

fn clean_capsule_list(values: Vec<String>, limit: Option<usize>) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen = BTreeSet::new();
    for raw in values {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        if seen.insert(trimmed.to_ascii_lowercase()) {
            out.push(trimmed.to_owned());
            if let Some(max) = limit
                && out.len() >= max
            {
                break;
            }
        }
    }
    out
}

/// Create or update a Memory Capsule on disk, preserving `use_count` (unless a higher
/// value is explicitly provided) and supporting promoting `origin: Auto` -> `Custom`.
pub fn upsert_capsule(root: &Path, input: MemoryCapsule) -> Result<MemoryCapsule> {
    let name = input.name.trim().to_owned();
    if name.is_empty() {
        return Err("CAPSULE_NAME_REQUIRED".into());
    }
    let raw_id = input.id.trim();
    let slug = if raw_id.is_empty() {
        let derived = sanitize_capsule_slug(&name);
        if derived.is_empty() {
            format!("capsule-{}", &model::sha(name.as_bytes())[..6])
        } else {
            derived
        }
    } else {
        sanitize_capsule_slug(raw_id)
    };
    if slug.is_empty() || slug == "auto" || slug == "none" {
        return Err("CAPSULE_ID_INVALID".into());
    }

    let _lock = acquire_capsule_write_lock(root)?;
    let _ = ensure_builtin_capsules_unlocked(root)?;
    let existing = load_capsule_unlocked(root, &slug)?;
    let origin = match existing.as_ref().map(|e| &e.origin) {
        Some(CapsuleOrigin::Builtin) => CapsuleOrigin::Builtin,
        Some(CapsuleOrigin::Auto) => match input.origin {
            CapsuleOrigin::Custom => CapsuleOrigin::Custom,
            CapsuleOrigin::Auto | CapsuleOrigin::Builtin => CapsuleOrigin::Auto,
        },
        Some(CapsuleOrigin::Custom) | None => match input.origin {
            CapsuleOrigin::Builtin => CapsuleOrigin::Custom,
            other => other,
        },
    };
    let use_count = existing
        .as_ref()
        .map(|e| e.use_count.max(input.use_count))
        .unwrap_or(input.use_count);
    let icon = {
        let trimmed = input.icon.trim();
        if trimmed.is_empty() {
            "sparkles".to_owned()
        } else {
            trimmed.to_owned()
        }
    };

    let external_sources = if !input.external_sources.is_empty() {
        normalize_external_source_list(input.external_sources)
    } else if let Some(ref prev) = existing {
        prev.external_sources.clone()
    } else {
        default_external_sources_for_capsule(&slug)
    };

    let learned_skills = if !input.learned_skills.is_empty() {
        normalize_skill_list(input.learned_skills)
    } else if let Some(ref prev) = existing {
        prev.learned_skills.clone()
    } else {
        Vec::new()
    };
    let updated_at = next_capsule_updated_at_unlocked(
        root,
        &slug,
        existing.as_ref().map(|c| c.updated_at.as_str()),
    );
    let mut capsule = MemoryCapsule {
        id: slug,
        name,
        icon,
        origin,
        description: input.description.trim().to_owned(),
        repos: clean_capsule_list(input.repos, None),
        memory_projects: clean_capsule_list(input.memory_projects, None),
        mcps: clean_capsule_list(input.mcps, None),
        skills_and_runbooks: clean_capsule_list(input.skills_and_runbooks, None),
        routing_hint: input.routing_hint.trim().to_owned(),
        keywords: clean_capsule_list(input.keywords, None),
        use_count,
        updated_at,
        preference_signals: CapsulePreferences {
            liked: clean_capsule_list(
                input.preference_signals.liked,
                Some(MAX_CAPSULE_PREFERENCES),
            ),
            disliked: clean_capsule_list(
                input.preference_signals.disliked,
                Some(MAX_CAPSULE_PREFERENCES),
            ),
        },
        external_sources,
        learned_skills,
    };
    if !capsule.learned_skills.is_empty() && capsule.skills_and_runbooks.is_empty() {
        capsule.sync_legacy_skills_from_learned();
    }
    save_capsule_unlocked(root, &capsule)?;
    Ok(capsule)
}

/// Delete a non-builtin Memory Capsule `<id>.json` from disk and record an LWW tombstone
/// in `<root>/.tombstones.json` so cross-host sync never resurrects older copies or ledgers.
pub fn delete_capsule(root: &Path, id: &str) -> Result<()> {
    let slug = sanitize_capsule_slug(id);
    if slug.is_empty() {
        return Err("CAPSULE_ID_INVALID".into());
    }
    let _lock = acquire_capsule_write_lock(root)?;
    let _ = ensure_builtin_capsules_unlocked(root)?;
    let Some(mut existing) = load_capsule_raw_unlocked(root, &slug)? else {
        return Err("CAPSULE_NOT_FOUND".into());
    };
    existing.id = slug.clone();
    if existing.origin == CapsuleOrigin::Builtin || is_builtin_capsule_id(&slug) {
        return Err("CAPSULE_BUILTIN_PROTECTED".into());
    }
    let mut tombstones = load_capsule_tombstones_unlocked(root);
    let prev_tomb = tombstones.get(&slug).cloned();
    let ledger_floor = max_local_ledger_updated_at_for_slug_unlocked(root, &slug);
    let floor = max_timestamp_str(
        [
            Some(existing.updated_at.as_str()),
            prev_tomb.as_deref(),
            ledger_floor.as_deref(),
        ]
        .into_iter()
        .flatten(),
    );
    let deleted_at = monotonic_now_after(floor);
    tombstones
        .entry(slug.clone())
        .and_modify(|prev| {
            if should_replace_tombstone_ts(&deleted_at, prev) {
                *prev = deleted_at.clone();
            }
        })
        .or_insert(deleted_at);
    prune_excess_tombstones(&mut tombstones, Some(&slug));
    // Persist `.tombstones.json` BEFORE deleting ledger/capsule files so any mid-delete crash
    // or IO error self-heals under tombstone suppression instead of leaving a resurrection window.
    save_capsule_tombstones_unlocked(root, &tombstones)?;
    remove_capsule_ledger_files_unlocked(root, &slug)?;
    let path = capsule_file_path(root, &slug);
    match fs::remove_file(&path) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(format!("CAPSULE_DELETE:{e}")),
    }
    Ok(())
}

const MAX_RFC3339_TIMESTAMP_NANOS: &str = "9999-12-31T23:59:59.999999999Z";

fn is_plausible_timestamp_str(s: &str) -> bool {
    let trimmed = s.trim();
    DateTime::parse_from_rfc3339(trimmed).is_ok()
        || (trimmed.len() >= 4
            && trimmed.as_bytes()[..4].iter().all(u8::is_ascii_digit)
            && trimmed <= MAX_RFC3339_TIMESTAMP_NANOS)
}

fn compare_capsule_timestamps(a: &str, b: &str) -> std::cmp::Ordering {
    let ta = a.trim();
    let tb = b.trim();
    match (
        is_plausible_timestamp_str(ta),
        is_plausible_timestamp_str(tb),
    ) {
        (true, true) => crate::engine::memory::compare_timestamps(ta, tb),
        (true, false) => std::cmp::Ordering::Greater,
        (false, true) => std::cmp::Ordering::Less,
        (false, false) => ta.cmp(tb),
    }
}

fn is_timestamp_at_or_before(ts: &str, cutoff: &str) -> bool {
    compare_capsule_timestamps(ts, cutoff) != std::cmp::Ordering::Greater
}

fn should_replace_tombstone_ts(candidate: &str, existing: &str) -> bool {
    let cand = candidate.trim();
    let prev = existing.trim();
    match compare_capsule_timestamps(cand, prev) {
        std::cmp::Ordering::Greater => true,
        std::cmp::Ordering::Less => false,
        std::cmp::Ordering::Equal => cand > prev,
    }
}

fn max_timestamp_str<'a>(candidates: impl IntoIterator<Item = &'a str>) -> Option<&'a str> {
    let mut best: Option<&'a str> = None;
    for raw in candidates {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        best = Some(match best {
            None => trimmed,
            Some(prev) => {
                if should_replace_tombstone_ts(trimmed, prev) {
                    trimmed
                } else {
                    prev
                }
            }
        });
    }
    best
}

fn advance_non_rfc3339_floor(floor: &str) -> String {
    for fmt in ["%Y-%m-%dT%H:%M:%S%.f", "%Y-%m-%d %H:%M:%S%.f"] {
        if let Ok(ndt) = chrono::NaiveDateTime::parse_from_str(floor, fmt) {
            let cand = (ndt.and_utc() + chrono::Duration::milliseconds(1))
                .to_rfc3339_opts(SecondsFormat::Millis, true);
            if cand.as_str() > floor {
                return cand;
            }
        }
    }
    if let Ok(nd) = chrono::NaiveDate::parse_from_str(floor, "%Y-%m-%d")
        && let Some(ndt) = nd.and_hms_milli_opt(0, 0, 0, 1)
    {
        let cand = ndt.and_utc().to_rfc3339_opts(SecondsFormat::Millis, true);
        if cand.as_str() > floor {
            return cand;
        }
    }
    if floor.len() >= 4
        && floor.as_bytes()[..4].iter().all(u8::is_ascii_digit)
        && let Ok(year) = floor[..4].parse::<i32>()
        && year < 9999
        && let Some(nd) = chrono::NaiveDate::from_ymd_opt(year + 1, 1, 1)
        && let Some(ndt) = nd.and_hms_milli_opt(0, 0, 0, 0)
    {
        let cand = ndt.and_utc().to_rfc3339_opts(SecondsFormat::Millis, true);
        if cand.as_str() > floor {
            return cand;
        }
    }
    for fallback in ["9999-12-31T23:59:59.999Z", MAX_RFC3339_TIMESTAMP_NANOS] {
        if fallback > floor {
            return fallback.to_owned();
        }
    }
    model::now()
}

fn monotonic_now_after(floor_ts: Option<&str>) -> String {
    let now = model::now();
    let Some(raw_floor) = floor_ts else {
        return now;
    };
    let floor = raw_floor.trim();
    if floor.is_empty() {
        return now;
    }
    if let (Ok(now_dt), Ok(floor_dt)) = (
        DateTime::parse_from_rfc3339(&now),
        DateTime::parse_from_rfc3339(floor),
    ) {
        if now_dt <= floor_dt {
            let stepped = (floor_dt.with_timezone(&Utc) + chrono::Duration::milliseconds(1))
                .to_rfc3339_opts(SecondsFormat::Millis, true);
            if DateTime::parse_from_rfc3339(&stepped).is_ok_and(|dt| dt > floor_dt) {
                return stepped;
            }
            return (floor_dt.with_timezone(&Utc) + chrono::Duration::nanoseconds(1))
                .to_rfc3339_opts(SecondsFormat::Nanos, true);
        }
        return now;
    }
    if !is_plausible_timestamp_str(floor) || now.as_str() > floor {
        return now;
    }
    advance_non_rfc3339_floor(floor)
}

fn is_capsule_suppressed_by_tombstones(
    cap: &MemoryCapsule,
    tombstones: &BTreeMap<String, String>,
) -> bool {
    if cap.origin == CapsuleOrigin::Builtin || is_builtin_capsule_id(&cap.id) {
        return false;
    }
    tombstones
        .get(&cap.id)
        .is_some_and(|deleted_at| is_timestamp_at_or_before(&cap.updated_at, deleted_at))
}

fn has_live_capsule_file_with_tombstones(
    root: &Path,
    slug: &str,
    tombstones: &BTreeMap<String, String>,
) -> bool {
    if is_builtin_capsule_id(slug) {
        return true;
    }
    load_capsule_raw_unlocked(root, slug)
        .ok()
        .flatten()
        .is_some_and(|mut cap| {
            cap.id = slug.to_owned();
            !is_capsule_suppressed_by_tombstones(&cap, tombstones)
        })
}

fn is_ledger_suppressed_by_tombstones(
    root: &Path,
    slug: &str,
    ledger_updated_at: &str,
    tombstones: &BTreeMap<String, String>,
) -> bool {
    let Some(tombstone_ts) = tombstones.get(slug) else {
        return false;
    };
    !has_live_capsule_file_with_tombstones(root, slug, tombstones)
        || is_timestamp_at_or_before(ledger_updated_at, tombstone_ts)
}

fn should_remove_ledger_file_for_tombstone(
    path: &Path,
    tombstone_ts: &str,
    has_live_capsule: bool,
) -> Result<bool> {
    if !has_live_capsule {
        return Ok(true);
    }
    let raw = match fs::read_to_string(path) {
        Ok(raw) => raw,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(format!("CAPSULE_LEDGER_READ:{e}")),
    };
    match serde_json::from_str::<CapsuleLedger>(&raw) {
        Ok(parsed) => Ok(is_timestamp_at_or_before(&parsed.updated_at, tombstone_ts)),
        Err(_) => Ok(true),
    }
}

fn remove_suppressed_ledger_files_for_slug_unlocked(
    root: &Path,
    slug: &str,
    tombstone_ts: &str,
    has_live_capsule: bool,
) -> Result<()> {
    let expected_name = format!("{slug}.json");
    let canonical_path = ledger_file_path(root, slug);
    if canonical_path.is_file()
        && should_remove_ledger_file_for_tombstone(&canonical_path, tombstone_ts, has_live_capsule)?
    {
        match fs::remove_file(&canonical_path) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(format!("CAPSULE_LEDGER_DELETE:{e}")),
        }
    }
    let ledgers_dir = root.join("ledgers");
    let entries = match fs::read_dir(&ledgers_dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(format!("CAPSULE_LEDGER_DIR_READ:{e}")),
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        if let Some(name) = entry.file_name().to_str()
            && name.eq_ignore_ascii_case(&expected_name)
            && should_remove_ledger_file_for_tombstone(&path, tombstone_ts, has_live_capsule)?
        {
            match fs::remove_file(&path) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(format!("CAPSULE_LEDGER_DELETE:{e}")),
            }
        }
    }
    Ok(())
}

fn remove_capsule_ledger_files_unlocked(root: &Path, slug: &str) -> Result<()> {
    remove_suppressed_ledger_files_for_slug_unlocked(root, slug, "", false)
}

fn max_local_ledger_updated_at_for_slug_unlocked(root: &Path, slug: &str) -> Option<String> {
    let mut timestamps = Vec::new();
    let canonical_path = ledger_file_path(root, slug);
    if let Ok(raw) = fs::read_to_string(&canonical_path)
        && let Ok(parsed) = serde_json::from_str::<CapsuleLedger>(&raw)
        && !parsed.updated_at.trim().is_empty()
    {
        timestamps.push(parsed.updated_at);
    }
    let expected_name = format!("{slug}.json");
    let ledgers_dir = root.join("ledgers");
    if let Ok(entries) = fs::read_dir(&ledgers_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_file() {
                continue;
            }
            if let Some(name) = entry.file_name().to_str()
                && name.eq_ignore_ascii_case(&expected_name)
                && let Ok(raw) = fs::read_to_string(&path)
                && let Ok(parsed) = serde_json::from_str::<CapsuleLedger>(&raw)
                && !parsed.updated_at.trim().is_empty()
            {
                timestamps.push(parsed.updated_at);
            }
        }
    }
    max_timestamp_str(timestamps.iter().map(String::as_str)).map(str::to_owned)
}

fn tombstones_file_path(root: &Path) -> PathBuf {
    root.join(CAPSULE_TOMBSTONES_FILE)
}

fn prune_excess_tombstones(
    tombstones: &mut BTreeMap<String, String>,
    protected_slug: Option<&str>,
) {
    if tombstones.len() <= MAX_CAPSULE_TOMBSTONES {
        return;
    }
    let excess = tombstones.len() - MAX_CAPSULE_TOMBSTONES;
    let mut ranked: Vec<(String, String)> = tombstones
        .iter()
        .filter(|(slug, _)| Some(slug.as_str()) != protected_slug)
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    ranked.sort_by(|a, b| {
        compare_capsule_timestamps(&a.1, &b.1)
            .then_with(|| a.1.cmp(&b.1))
            .then_with(|| a.0.cmp(&b.0))
    });
    for (old_slug, _) in ranked.into_iter().take(excess) {
        tombstones.remove(&old_slug);
    }
}

fn sanitize_tombstones_map(raw: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for (slug, ts) in raw {
        let clean_slug = sanitize_capsule_slug(slug);
        let clean_ts = ts.trim();
        if clean_slug.is_empty()
            || clean_slug != slug.as_str()
            || clean_ts.is_empty()
            || is_builtin_capsule_id(&clean_slug)
        {
            continue;
        }
        out.entry(clean_slug)
            .and_modify(|existing: &mut String| {
                if should_replace_tombstone_ts(clean_ts, existing) {
                    *existing = clean_ts.to_owned();
                }
            })
            .or_insert_with(|| clean_ts.to_owned());
    }
    prune_excess_tombstones(&mut out, None);
    out
}

/// Read the local non-builtin capsule LWW tombstones (`slug -> deleted_at`).
pub fn load_capsule_tombstones(root: &Path) -> BTreeMap<String, String> {
    load_capsule_tombstones_unlocked(root)
}

fn load_capsule_tombstones_unlocked(root: &Path) -> BTreeMap<String, String> {
    let path = tombstones_file_path(root);
    let Ok(raw) = fs::read_to_string(&path) else {
        return BTreeMap::new();
    };
    let Ok(parsed) = serde_json::from_str::<BTreeMap<String, String>>(&raw) else {
        return BTreeMap::new();
    };
    sanitize_tombstones_map(&parsed)
}

fn save_capsule_tombstones_unlocked(
    root: &Path,
    tombstones: &BTreeMap<String, String>,
) -> Result<()> {
    let path = tombstones_file_path(root);
    let json = serde_json::to_string_pretty(tombstones)
        .map_err(|e| format!("CAPSULE_TOMBSTONES_ENCODE:{e}"))?;
    write_atomic(&path, &format!("{json}\n"))
}

pub fn load_capsule(root: &Path, id: &str) -> Result<Option<MemoryCapsule>> {
    load_capsule_unlocked(root, id)
}

fn load_capsule_raw_unlocked(root: &Path, id: &str) -> Result<Option<MemoryCapsule>> {
    let slug = sanitize_capsule_slug(id);
    if slug.is_empty() {
        return Ok(None);
    }
    let path = capsule_file_path(root, &slug);
    let raw = match fs::read_to_string(&path) {
        Ok(raw) => raw,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("CAPSULE_READ:{e}")),
    };
    let mut cap: MemoryCapsule =
        serde_json::from_str(&raw).map_err(|e| format!("CAPSULE_DECODE:{e}"))?;
    cap.id = slug;
    Ok(Some(cap))
}

fn load_capsule_unlocked(root: &Path, id: &str) -> Result<Option<MemoryCapsule>> {
    let Some(cap) = load_capsule_raw_unlocked(root, id)? else {
        return Ok(None);
    };
    if cap.origin != CapsuleOrigin::Builtin && !is_builtin_capsule_id(&cap.id) {
        let tombstones = load_capsule_tombstones_unlocked(root);
        if is_capsule_suppressed_by_tombstones(&cap, &tombstones) {
            return Ok(None);
        }
    }
    Ok(Some(cap))
}

fn next_capsule_updated_at_unlocked(
    root: &Path,
    slug: &str,
    existing_updated_at: Option<&str>,
) -> String {
    let tombstones = load_capsule_tombstones_unlocked(root);
    let floor = max_timestamp_str(
        [
            existing_updated_at,
            tombstones.get(slug).map(String::as_str),
        ]
        .into_iter()
        .flatten(),
    );
    monotonic_now_after(floor)
}

pub fn save_capsule(root: &Path, capsule: &MemoryCapsule) -> Result<PathBuf> {
    let _lock = acquire_capsule_write_lock(root)?;
    save_capsule_unlocked(root, capsule)
}

fn save_capsule_unlocked(root: &Path, capsule: &MemoryCapsule) -> Result<PathBuf> {
    let slug = sanitize_capsule_slug(&capsule.id);
    if slug.is_empty() {
        return Err("CAPSULE_ID_INVALID".into());
    }
    let mut normalized = capsule.clone();
    normalized.id = slug.clone();
    let mut tombstones = load_capsule_tombstones_unlocked(root);
    let is_builtin = normalized.origin == CapsuleOrigin::Builtin || is_builtin_capsule_id(&slug);
    if is_builtin {
        if normalized.updated_at.trim().is_empty() {
            normalized.updated_at = model::now();
        }
    } else {
        let tomb_floor = tombstones.get(&slug).map(String::as_str);
        if normalized.updated_at.trim().is_empty()
            || tomb_floor.is_some_and(|t| is_timestamp_at_or_before(&normalized.updated_at, t))
        {
            normalized.updated_at = monotonic_now_after(tomb_floor);
        }
    }
    let path = capsule_file_path(root, &slug);
    let json =
        serde_json::to_string_pretty(&normalized).map_err(|e| format!("CAPSULE_ENCODE:{e}"))?;
    write_atomic(&path, &format!("{json}\n"))?;
    if is_builtin {
        if tombstones.remove(&slug).is_some() {
            save_capsule_tombstones_unlocked(root, &tombstones)?;
        }
    } else if let Some(deleted_at) = tombstones.get(&slug) {
        // Keep `deleted_at` in `.tombstones.json` as a persistent lower-bound watermark for `slug`
        // so stale pre-deletion ledgers on remote hubs never flow back onto recreated capsules.
        remove_suppressed_ledger_files_for_slug_unlocked(root, &slug, deleted_at, true)?;
    }
    Ok(path)
}

fn capsule_file_path(root: &Path, id: &str) -> PathBuf {
    root.join(format!("{id}.json"))
}

fn sort_capsules(items: &mut Vec<MemoryCapsule>) {
    let builtin_rank = |id: &str| -> usize {
        match id {
            "strategy-dev" => 0,
            "loop-dev" => 1,
            "infra-ops" => 2,
            _ => 3,
        }
    };
    items.sort_by(|a, b| {
        let oa = matches!(a.origin, CapsuleOrigin::Builtin);
        let ob = matches!(b.origin, CapsuleOrigin::Builtin);
        ob.cmp(&oa)
            .then_with(|| builtin_rank(&a.id).cmp(&builtin_rank(&b.id)))
            .then_with(|| b.use_count.cmp(&a.use_count))
            .then_with(|| compare_capsule_timestamps(&b.updated_at, &a.updated_at))
            .then_with(|| a.id.cmp(&b.id))
    });
}

/// Sanitize a candidate string into a safe lowercase kebab-case slug (`[a-z0-9-]`).
pub fn sanitize_capsule_slug(raw: &str) -> String {
    let mut slug = String::new();
    let mut last_dash = false;
    for ch in raw.trim().to_ascii_lowercase().chars() {
        if ch.is_ascii_alphanumeric() {
            slug.push(ch);
            last_dash = false;
        } else if !last_dash && !slug.is_empty() {
            slug.push('-');
            last_dash = true;
        }
        if slug.len() >= 48 {
            break;
        }
    }
    slug.trim_matches('-').to_owned()
}

/// Resolve the active Memory Capsule for a fresh prompt + workspace.
///
/// - `capsule_id == Some("none")`: bare mode (no capsule bound).
/// - `capsule_id == Some(explicit_id)`: load that capsule and bump `use_count`.
/// - `capsule_id == None | Some("auto")`: score existing capsules using JEV
///   (when `allow_jev` and API key are available) with deterministic keyword +
///   workspace heuristics; on miss, auto-incubate a fresh `origin = "auto"`
///   capsule on disk so new domains never pollute existing ones.
pub fn resolve_capsule_for_prompt(
    capsules_root: &Path,
    capsule_id: Option<&str>,
    prompt: &str,
    workspace: Option<&Path>,
    allow_jev: bool,
) -> Result<CapsuleResolution> {
    resolve_capsule_internal(
        capsules_root,
        capsule_id,
        prompt,
        workspace,
        allow_jev,
        true,
    )
}

/// Resolve a candidate Memory Capsule for direct skill learning without prematurely
/// writing a new `auto` capsule or incrementing `use_count` on disk. Call
/// `commit_learned_capsule_skills` once planning succeeds with non-empty skills.
pub fn resolve_capsule_for_learning(
    capsules_root: &Path,
    capsule_id: Option<&str>,
    prompt: &str,
    workspace: Option<&Path>,
    allow_jev: bool,
) -> Result<CapsuleResolution> {
    resolve_capsule_internal(
        capsules_root,
        capsule_id,
        prompt,
        workspace,
        allow_jev,
        false,
    )
}

fn resolve_capsule_internal(
    capsules_root: &Path,
    capsule_id: Option<&str>,
    prompt: &str,
    workspace: Option<&Path>,
    allow_jev: bool,
    persist: bool,
) -> Result<CapsuleResolution> {
    let capsules = ensure_builtin_capsules(capsules_root)?;
    let requested = capsule_id.map(str::trim).filter(|s| !s.is_empty());

    if let Some(req) = requested {
        if req.eq_ignore_ascii_case("none") {
            return Ok(CapsuleResolution {
                mode: "none".to_owned(),
                capsule: None,
                confidence: 1.0,
                reason: "caller selected bare mode (none)".to_owned(),
            });
        }
        if !req.eq_ignore_ascii_case("auto") {
            let slug = sanitize_capsule_slug(req);
            let matched = capsules
                .into_iter()
                .find(|c| c.id == slug || c.id.eq_ignore_ascii_case(req))
                .ok_or_else(|| "CAPSULE_NOT_FOUND".to_owned())?;
            let resolved = if persist {
                bump_capsule_usage(capsules_root, matched)?
            } else {
                matched
            };
            return Ok(CapsuleResolution {
                mode: "explicit".to_owned(),
                capsule: Some(resolved),
                confidence: 1.0,
                reason: format!("explicit capsule '{req}'"),
            });
        }
    }

    // Auto mode: first evaluate deterministic workspace + keyword scores so we
    // understand whether `workspace` is an already-known repo or a brand-new one.
    let heuristic = best_heuristic_match(&capsules, prompt, workspace);

    // Strong workspace repo match or high-confidence heuristic hit can also be
    // cross-checked with JEV when enabled; when JEV is available, let JEV make
    // the primary classification unless workspace explicitly belongs to a known repo.
    let ws_is_concrete_unknown_repo = is_concrete_unknown_repo(workspace, &capsules);

    if allow_jev {
        let cfg = SupervisorConfig::load();
        if let Some(key) = cfg.typesafe_api_key.filter(|k| !k.trim().is_empty()) {
            let client = JevClient::new(key).with_model(cfg.jev_model);
            if let Ok(Some(decision)) =
                route_capsule_with_jev(&client, &capsules, prompt, workspace)
            {
                match decision {
                    JevCapsuleChoice::Existing {
                        capsule,
                        confidence,
                        elapsed_ms,
                    } => {
                        // Guard against JEV shoehorning a brand-new repository into an old capsule.
                        if !ws_is_concrete_unknown_repo || heuristic.is_some() {
                            let resolved = if persist {
                                bump_capsule_usage(capsules_root, capsule)?
                            } else {
                                capsule
                            };
                            return Ok(CapsuleResolution {
                                mode: "jev_matched".to_owned(),
                                capsule: Some(resolved),
                                confidence,
                                reason: format!(
                                    "JEV matched capsule (confidence={confidence:.2}, {elapsed_ms}ms)"
                                ),
                            });
                        }
                    }
                    JevCapsuleChoice::NewDomain {
                        confidence,
                        elapsed_ms,
                    } => {
                        if let Some((best, score)) = heuristic
                            && score >= HEURISTIC_MATCH_THRESHOLD + 25
                            && !ws_is_concrete_unknown_repo
                        {
                            let resolved = if persist {
                                bump_capsule_usage(capsules_root, best)?
                            } else {
                                best
                            };
                            return Ok(CapsuleResolution {
                                mode: "heuristic_matched".to_owned(),
                                capsule: Some(resolved),
                                confidence: ((score as f64) / 100.0).min(0.99),
                                reason: format!(
                                    "strong heuristic override over JEV new_domain (score={score})"
                                ),
                            });
                        }
                        let incubated = if persist {
                            incubate_capsule(capsules_root, &capsules, prompt, workspace)?
                        } else {
                            build_incubated_capsule_candidate(&capsules, prompt, workspace)
                        };
                        return Ok(CapsuleResolution {
                            mode: "auto_incubated".to_owned(),
                            capsule: Some(incubated),
                            confidence,
                            reason: format!(
                                "JEV detected new domain (confidence={confidence:.2}, {elapsed_ms}ms); incubated fresh capsule"
                            ),
                        });
                    }
                }
            }
        }
    }

    if let Some((best, score)) = heuristic
        && (!ws_is_concrete_unknown_repo || score >= HEURISTIC_MATCH_THRESHOLD + 40)
    {
        let confidence = ((score as f64) / 100.0).clamp(0.6, 0.99);
        let resolved = if persist {
            bump_capsule_usage(capsules_root, best)?
        } else {
            best
        };
        return Ok(CapsuleResolution {
            mode: "heuristic_matched".to_owned(),
            capsule: Some(resolved),
            confidence,
            reason: format!("matched capsule heuristics (score={score})"),
        });
    }

    // Miss on all existing capsules -> auto-incubate a clean domain capsule.
    let incubated = if persist {
        incubate_capsule(capsules_root, &capsules, prompt, workspace)?
    } else {
        build_incubated_capsule_candidate(&capsules, prompt, workspace)
    };
    Ok(CapsuleResolution {
        mode: "auto_incubated".to_owned(),
        capsule: Some(incubated),
        confidence: 1.0,
        reason: "no existing capsule matched; auto-incubated fresh domain capsule".to_owned(),
    })
}

fn bump_capsule_usage(capsules_root: &Path, fallback: MemoryCapsule) -> Result<MemoryCapsule> {
    let _lock = acquire_capsule_write_lock(capsules_root)?;
    let mut cap = load_capsule_unlocked(capsules_root, &fallback.id)?.unwrap_or(fallback);
    cap.use_count = cap.use_count.saturating_add(1);
    cap.updated_at =
        next_capsule_updated_at_unlocked(capsules_root, &cap.id, Some(&cap.updated_at));
    save_capsule_unlocked(capsules_root, &cap)?;
    Ok(cap)
}

enum JevCapsuleChoice {
    Existing {
        capsule: MemoryCapsule,
        confidence: f64,
        elapsed_ms: u64,
    },
    NewDomain {
        confidence: f64,
        elapsed_ms: u64,
    },
}

fn route_capsule_with_jev(
    client: &JevClient,
    capsules: &[MemoryCapsule],
    prompt: &str,
    workspace: Option<&Path>,
) -> Result<Option<JevCapsuleChoice>> {
    let mut criteria = BTreeMap::new();
    let mut by_key: BTreeMap<String, MemoryCapsule> = BTreeMap::new();

    criteria.insert(
        NEW_DOMAIN_CHOICE.to_owned(),
        json!(
            "None of the existing capsules fit well: the prompt or workspace introduces a brand-new repository, project, or distinct technical domain that should get its own isolated memory capsule."
        ),
    );

    for cap in capsules.iter().take(24) {
        let desc = format!(
            "{} ({}). Repos: [{}]. Memory projects: [{}]. Keywords: [{}].",
            cap.name,
            cap.description,
            cap.repos.join(", "),
            cap.memory_projects.join(", "),
            cap.keywords
                .iter()
                .take(12)
                .cloned()
                .collect::<Vec<_>>()
                .join(", "),
        );
        criteria.insert(cap.id.clone(), json!(desc));
        by_key.insert(cap.id.clone(), cap.clone());
    }

    let mut questions = BTreeMap::new();
    questions.insert(
        "capsule_id".to_owned(),
        JevQuestion::Choice {
            instructions: json!(
                "Select the best Memory Capsule for this task based on its prompt and workspace, or choose __new_domain__ if it does not clearly belong to any existing capsule."
            ),
            criteria,
        },
    );

    let ws_display = workspace
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default();
    let ws_name = workspace
        .filter(|p| !is_node_root_path(p))
        .map(model::project_name)
        .unwrap_or_default();
    let state = json!({
        "prompt": prompt.chars().take(1200).collect::<String>(),
        "workspace": ws_display,
        "repo_name": ws_name,
    });
    let resp = client.evaluate(state, questions)?;
    Ok(interpret_jev_capsule_response(&resp, &by_key))
}

fn interpret_jev_capsule_response(
    resp: &crate::engine::supervisor::jev::JevResponse,
    by_key: &BTreeMap<String, MemoryCapsule>,
) -> Option<JevCapsuleChoice> {
    let Some(JevAnswer::Choice {
        choice, confidence, ..
    }) = resp.answers.get("capsule_id")
    else {
        return None;
    };
    if choice == NEW_DOMAIN_CHOICE {
        return Some(JevCapsuleChoice::NewDomain {
            confidence: *confidence,
            elapsed_ms: resp.elapsed_ms,
        });
    }
    if *confidence >= JEV_MATCH_CONFIDENCE
        && let Some(cap) = by_key.get(choice)
    {
        return Some(JevCapsuleChoice::Existing {
            capsule: cap.clone(),
            confidence: *confidence,
            elapsed_ms: resp.elapsed_ms,
        });
    }
    if *confidence < JEV_MATCH_CONFIDENCE {
        return Some(JevCapsuleChoice::NewDomain {
            confidence: *confidence,
            elapsed_ms: resp.elapsed_ms,
        });
    }
    None
}

fn is_node_root_path(path: &Path) -> bool {
    let raw = path.to_string_lossy();
    workspace_memory::is_node_root(&raw) || raw == "/"
}

fn workspace_repo_name(workspace: Option<&Path>) -> Option<String> {
    let ws = workspace?;
    if is_node_root_path(ws) {
        return None;
    }
    let name = model::project_name(ws);
    let trimmed = name.trim();
    if trimmed.is_empty() || trimmed == "/" {
        None
    } else {
        Some(trimmed.to_owned())
    }
}

fn matches_repo_entry(entry: &str, repo_name: &str, workspace_str: &str) -> bool {
    let clean = entry.trim();
    if clean.is_empty() {
        return false;
    }
    if clean.eq_ignore_ascii_case(repo_name) {
        return true;
    }
    if !workspace_str.is_empty()
        && (workspace_str.eq_ignore_ascii_case(clean)
            || workspace_str
                .to_ascii_lowercase()
                .ends_with(&format!("/{}", clean.to_ascii_lowercase())))
    {
        return true;
    }
    false
}

fn is_concrete_unknown_repo(workspace: Option<&Path>, capsules: &[MemoryCapsule]) -> bool {
    let Some(ws) = workspace else {
        return false;
    };
    let Some(repo_name) = workspace_repo_name(Some(ws)) else {
        return false;
    };
    let ws_str = ws.to_string_lossy();
    !capsules.iter().any(|cap| {
        cap.repos
            .iter()
            .chain(cap.memory_projects.iter())
            .any(|r| matches_repo_entry(r, &repo_name, &ws_str))
    })
}

fn best_heuristic_match(
    capsules: &[MemoryCapsule],
    prompt: &str,
    workspace: Option<&Path>,
) -> Option<(MemoryCapsule, usize)> {
    let lower_prompt = prompt.to_ascii_lowercase();
    let repo_name = workspace_repo_name(workspace);
    let ws_str = workspace
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default();
    let tokens: BTreeSet<String> = workspace_memory::extract_keywords(prompt)
        .into_iter()
        .map(|t| t.to_ascii_lowercase())
        .collect();

    let mut best: Option<(MemoryCapsule, usize)> = None;
    for cap in capsules {
        let mut score = 0usize;
        if let Some(ref rn) = repo_name
            && cap
                .repos
                .iter()
                .chain(cap.memory_projects.iter())
                .any(|entry| matches_repo_entry(entry, rn, &ws_str))
        {
            score += 70;
        }
        if !cap.name.is_empty() && lower_prompt.contains(&cap.name.to_ascii_lowercase()) {
            score += 35;
        }
        let mut kw_hits = 0usize;
        for kw in &cap.keywords {
            let k = kw.trim().to_ascii_lowercase();
            if k.is_empty() {
                continue;
            }
            let matched = if k.is_ascii() && k.len() <= 4 && !k.starts_with('/') {
                tokens.contains(&k)
            } else {
                tokens.contains(&k) || lower_prompt.contains(&k)
            };
            if matched {
                kw_hits += 1;
            }
        }
        for repo in &cap.repos {
            let r = repo.trim().to_ascii_lowercase();
            if !r.is_empty() && (tokens.contains(&r) || lower_prompt.contains(&r)) {
                kw_hits += 2;
            }
        }
        score += kw_hits * 15;

        if score >= HEURISTIC_MATCH_THRESHOLD {
            let replace = match &best {
                None => true,
                Some((prev_cap, prev_score)) => {
                    score > *prev_score
                        || (score == *prev_score && cap.use_count > prev_cap.use_count)
                }
            };
            if replace {
                best = Some((cap.clone(), score));
            }
        }
    }
    best
}

/// Build an in-memory `origin = "auto"` capsule candidate for a previously unseen
/// repository or domain without writing to disk.
fn build_incubated_capsule_candidate(
    existing: &[MemoryCapsule],
    prompt: &str,
    workspace: Option<&Path>,
) -> MemoryCapsule {
    let (base_slug, display_name, repos, mem_projects, keywords) =
        derive_auto_capsule_identity(prompt, workspace);

    let existing_ids: BTreeSet<&str> = existing.iter().map(|c| c.id.as_str()).collect();
    let slug = if !existing_ids.contains(base_slug.as_str()) {
        base_slug
    } else {
        // Collision with an unrelated existing capsule slug: disambiguate cleanly.
        let suffix = &model::sha(prompt.as_bytes())[..4];
        let candidate = sanitize_capsule_slug(&format!("{base_slug}-{suffix}"));
        if candidate.is_empty() {
            format!("auto-{suffix}")
        } else {
            candidate
        }
    };

    MemoryCapsule {
        id: slug,
        name: display_name.clone(),
        icon: "sparkles".to_owned(),
        origin: CapsuleOrigin::Auto,
        description: format!("自动孵化的领域记忆体：{}", display_name),
        repos,
        memory_projects: mem_projects,
        mcps: Vec::new(),
        skills_and_runbooks: Vec::new(),
        routing_hint: String::new(),
        keywords,
        use_count: 1,
        updated_at: model::now(),
        preference_signals: CapsulePreferences::default(),
        external_sources: Vec::new(),
        learned_skills: Vec::new(),
    }
}

/// Auto-incubate a fresh `origin = "auto"` capsule for a previously unseen
/// repository or domain, persisting `<capsules_root>/<slug>.json`.
fn incubate_capsule(
    capsules_root: &Path,
    _existing_snapshot: &[MemoryCapsule],
    prompt: &str,
    workspace: Option<&Path>,
) -> Result<MemoryCapsule> {
    let (base_slug, _, _, _, _) = derive_auto_capsule_identity(prompt, workspace);

    let _lock = acquire_capsule_write_lock(capsules_root)?;
    let existing = list_capsules(capsules_root)?;
    if let Some(repo_name) = workspace_repo_name(workspace)
        && let Some(mut concurrent) = existing
            .iter()
            .find(|c| {
                c.id == base_slug && c.repos.iter().any(|r| r.eq_ignore_ascii_case(&repo_name))
            })
            .cloned()
    {
        concurrent.use_count = concurrent.use_count.saturating_add(1);
        concurrent.updated_at = next_capsule_updated_at_unlocked(
            capsules_root,
            &concurrent.id,
            Some(&concurrent.updated_at),
        );
        save_capsule_unlocked(capsules_root, &concurrent)?;
        return Ok(concurrent);
    }

    let mut capsule = build_incubated_capsule_candidate(&existing, prompt, workspace);
    capsule.updated_at = next_capsule_updated_at_unlocked(capsules_root, &capsule.id, None);
    save_capsule_unlocked(capsules_root, &capsule)?;
    Ok(capsule)
}

fn is_synthetic_bracket_header_line(line: &str) -> bool {
    let trimmed = line.trim();
    if !(trimmed.starts_with('[') && trimmed.ends_with(']')) || trimmed.len() < 3 {
        return false;
    }
    let inner = trimmed[1..trimmed.len() - 1].trim();
    !inner.is_empty() && !inner.contains('[') && !inner.contains(']')
}

fn strip_leading_synthetic_headers(prompt: &str) -> String {
    let mut lines = prompt.lines().peekable();
    while let Some(line) = lines.peek() {
        let trimmed = line.trim();
        if trimmed.is_empty() || is_synthetic_bracket_header_line(trimmed) {
            lines.next();
        } else {
            break;
        }
    }
    lines.collect::<Vec<_>>().join("\n")
}

fn derive_auto_capsule_identity(
    prompt: &str,
    workspace: Option<&Path>,
) -> (String, String, Vec<String>, Vec<String>, Vec<String>) {
    let cleaned_prompt = strip_leading_synthetic_headers(prompt);
    let extracted = workspace_memory::extract_keywords(&cleaned_prompt);

    if let Some(repo_name) = workspace_repo_name(workspace) {
        let mut slug = sanitize_capsule_slug(&repo_name);
        if slug.is_empty() {
            let short = &model::sha(repo_name.as_bytes())[..6];
            slug = format!("repo-{short}");
        }
        let proj_key = crate::engine::memory::sanitize_project(&repo_name);
        let mut keywords = vec![repo_name.to_ascii_lowercase()];
        for kw in extracted.into_iter().take(10) {
            let low = kw.to_ascii_lowercase();
            if !keywords.contains(&low) {
                keywords.push(low);
            }
        }
        return (
            slug,
            repo_name.clone(),
            vec![repo_name],
            vec![proj_key],
            keywords,
        );
    }

    // Node-root / workspace-less prompt: derive a crisp domain name and slug.
    let ascii_terms: Vec<String> = extracted
        .iter()
        .filter(|t| t.is_ascii() && t.len() >= 3)
        .take(2)
        .cloned()
        .collect();
    let mut slug = if !ascii_terms.is_empty() {
        sanitize_capsule_slug(&ascii_terms.join("-"))
    } else {
        String::new()
    };
    if slug.is_empty() {
        let hash_source = if cleaned_prompt.is_empty() {
            prompt
        } else {
            cleaned_prompt.as_str()
        };
        let short = &model::sha(hash_source.as_bytes())[..6];
        slug = format!("domain-{short}");
    }

    let display_name = derive_short_domain_name(&cleaned_prompt, &ascii_terms, &slug);
    let keywords: Vec<String> = extracted
        .into_iter()
        .map(|k| k.to_ascii_lowercase())
        .take(12)
        .collect();
    let mem_proj = crate::engine::memory::sanitize_project(&slug);
    (slug, display_name, Vec::new(), vec![mem_proj], keywords)
}

fn derive_short_domain_name(prompt: &str, ascii_terms: &[String], fallback_slug: &str) -> String {
    let first_line = prompt
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty() && !is_synthetic_bracket_header_line(l))
        .unwrap_or("");
    let cleaned = first_line
        .trim_start_matches(|c: char| c.is_whitespace() || matches!(c, '#' | '*' | '-' | '>' | '`'))
        .trim();
    if !cleaned.is_empty() {
        let short: String = cleaned.chars().take(16).collect();
        let trimmed = short.trim().to_owned();
        if trimmed.chars().count() >= 2 {
            return trimmed;
        }
    }
    if !ascii_terms.is_empty() {
        return ascii_terms.join(" ");
    }
    fallback_slug.to_owned()
}

/// Format `[Active Memory Capsule: <name>]` block for fresh prompt injection.
///
/// Primary repository automatically references/attaches `FACTS.md`; secondary
/// associated repositories list their path pointers (and `FACTS.md` pointer when
/// discoverable on disk).
pub fn render_capsule_block(
    capsule: &MemoryCapsule,
    current_workspace: Option<&Path>,
    known_workspaces: &[WorkspaceMemoryRow],
    current_workspace_has_facts: bool,
) -> String {
    render_capsule_block_for_prompt(
        capsule,
        current_workspace,
        known_workspaces,
        current_workspace_has_facts,
        None,
    )
    .0
}

/// Format `[Active Memory Capsule: <name>]` block with Top-N / char-budgeted skill selection
/// (`MAX_INJECTED_SKILLS_PER_PROMPT`, `MAX_INJECTED_SKILLS_CHARS`), returning `(rendered, selected_skill_ids)`.
pub fn render_capsule_block_for_prompt(
    capsule: &MemoryCapsule,
    current_workspace: Option<&Path>,
    known_workspaces: &[WorkspaceMemoryRow],
    current_workspace_has_facts: bool,
    prompt: Option<&str>,
) -> (String, Vec<String>) {
    render_capsule_block_for_prompt_with_provider(
        capsule,
        current_workspace,
        known_workspaces,
        current_workspace_has_facts,
        prompt,
        None,
    )
}

fn adapt_skill_for_provider(skill: &CapsuleSkill, provider: Option<&str>) -> Option<CapsuleSkill> {
    let is_non_pi = provider
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .is_some_and(|p| !p.eq_ignore_ascii_case("pi"));
    if !is_non_pi {
        return Some(skill.clone());
    }
    let has_pi_only = |text: &str| {
        let low = text.to_ascii_lowercase();
        let without_cross_cli = low.replace("loop_inspect_artifact", "");
        without_cross_cli.contains("inspect_artifact")
            || without_cross_cli.contains("codemode")
            || without_cross_cli.contains("loop-pi-kit")
    };
    if !has_pi_only(&skill.title) && !has_pi_only(&skill.body) {
        return Some(skill.clone());
    }
    let kept_clauses: Vec<&str> = skill
        .body
        .split(['；', ';'])
        .map(str::trim)
        .filter(|clause| !clause.is_empty() && !has_pi_only(clause))
        .collect();
    if kept_clauses.is_empty() {
        return None;
    }
    let cleaned_title = skill
        .title
        .replace("（loop-pi-kit）", "")
        .replace("(loop-pi-kit)", "")
        .replace("Pi 套件与", "")
        .trim()
        .to_owned();
    let mut adapted = skill.clone();
    if !cleaned_title.is_empty() {
        adapted.title = cleaned_title;
    }
    adapted.body = kept_clauses.join("；");
    Some(adapted)
}

pub fn render_capsule_block_for_prompt_with_provider(
    capsule: &MemoryCapsule,
    current_workspace: Option<&Path>,
    known_workspaces: &[WorkspaceMemoryRow],
    current_workspace_has_facts: bool,
    prompt: Option<&str>,
    provider: Option<&str>,
) -> (String, Vec<String>) {
    let mut lines = vec![format!("[Active Memory Capsule: {}]", capsule.name)];
    lines.push(format!(
        "- Capsule: {} ({}) — {}",
        capsule.id,
        capsule.origin.as_str(),
        capsule.description
    ));

    let cur_repo_name = current_workspace.map(model::project_name);
    let repo_entries: Vec<(&str, Option<PathBuf>, bool)> = capsule
        .repos
        .iter()
        .map(|repo| {
            let resolved_path = resolve_repo_path(repo, current_workspace, known_workspaces);
            let is_current = cur_repo_name
                .as_deref()
                .is_some_and(|n| n.eq_ignore_ascii_case(repo))
                || resolved_path
                    .as_ref()
                    .zip(current_workspace)
                    .is_some_and(|(rp, cw)| rp == cw);
            (repo.as_str(), resolved_path, is_current)
        })
        .collect();
    let primary_idx = repo_entries
        .iter()
        .position(|(_, _, is_current)| *is_current)
        .or_else(|| (!current_workspace_has_facts && !repo_entries.is_empty()).then_some(0));

    for (idx, (repo, resolved_path, is_current)) in repo_entries.into_iter().enumerate() {
        if Some(idx) == primary_idx {
            if is_current && current_workspace_has_facts {
                let path_note = resolved_path
                    .as_ref()
                    .map(|p| format!(" ({})", p.display()))
                    .unwrap_or_default();
                lines.push(format!(
                    "- Primary Repo: {repo}{path_note} — FACTS.md loaded in [Live Repo Facts (FACTS.md)]"
                ));
            } else if let Some(ref path) = resolved_path {
                if let Some(facts) = repo_steward::read_live_repo_facts(path) {
                    let facts_file = path.join("FACTS.md");
                    lines.push(format!(
                        "- Primary Repo: {repo} ({}) — FACTS.md attached below:",
                        facts_file.display()
                    ));
                    for fl in facts.lines().take(24) {
                        lines.push(format!("  {fl}"));
                    }
                } else {
                    lines.push(format!("- Primary Repo: {repo} -> {}", path.display()));
                }
            } else {
                lines.push(format!("- Primary Repo: {repo}"));
            }
        } else if let Some(ref path) = resolved_path {
            let facts_file = path.join("FACTS.md");
            if facts_file.is_file() {
                lines.push(format!(
                    "- Linked Repo: {repo} -> {} (FACTS: {})",
                    path.display(),
                    facts_file.display()
                ));
            } else {
                lines.push(format!("- Linked Repo: {repo} -> {}", path.display()));
            }
        } else {
            lines.push(format!("- Linked Repo: {repo}"));
        }
    }

    if !capsule.memory_projects.is_empty() {
        lines.push(format!(
            "- Memory Scope (whitelist): {}",
            capsule.memory_projects.join(", ")
        ));
    } else {
        lines.push("- Memory Scope (whitelist): (isolated empty)".to_owned());
    }

    if !capsule.mcps.is_empty() {
        lines.push(format!("- MCP Whitelist: {}", capsule.mcps.join(", ")));
    }

    let selected_skills = select_skills_for_prompt(capsule, prompt.unwrap_or(""));
    let mut selected_ids = Vec::with_capacity(selected_skills.len());
    for skill in selected_skills {
        let Some(adapted) = adapt_skill_for_provider(&skill, provider) else {
            continue;
        };
        let line = format_skill_prompt_line(&adapted);
        selected_ids.push(skill.id);
        lines.push(line);
    }

    if !capsule.routing_hint.trim().is_empty() {
        lines.push(format!("- Routing Hint: {}", capsule.routing_hint.trim()));
    }

    (lines.join("\n"), selected_ids)
}

fn format_skill_prompt_line(skill: &CapsuleSkill) -> String {
    if skill.body.trim().is_empty() {
        format!("- Skill/Runbook: {}", skill.title.trim())
    } else {
        format!(
            "- Skill/Runbook: {}：{}",
            skill.title.trim(),
            skill.body.trim()
        )
    }
}

/// Clip whitespace-normalized skill text on a natural punctuation/word boundary within
/// `max_chars`, ensuring unclosed inline backticks or dangling open brackets are stripped.
pub fn clip_skill_text(raw: &str, max_chars: usize) -> String {
    if max_chars == 0 {
        return String::new();
    }
    let collapsed = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    let chars: Vec<char> = collapsed.chars().collect();
    if chars.len() <= max_chars {
        return collapsed;
    }
    let min_cut = max_chars.saturating_sub((max_chars / 3).clamp(12, 48));
    let mut cut = max_chars;
    for idx in (min_cut..max_chars).rev() {
        if matches!(chars[idx], '。' | '；' | ';' | '，' | ',' | ' ') {
            let candidate = if matches!(chars[idx], '。') {
                idx + 1
            } else {
                idx
            };
            if candidate >= min_cut {
                cut = candidate;
                break;
            }
        }
    }
    let mut out: String = chars[..cut].iter().collect();
    if out.chars().filter(|&c| c == '`').count() % 2 == 1
        && let Some(last_tick) = out.rfind('`')
    {
        out.truncate(last_tick);
    }
    out.trim_end_matches(|c: char| {
        c.is_whitespace()
            || matches!(
                c,
                '，' | ',' | '；' | ';' | ':' | '：' | '(' | '（' | '[' | '【' | '`'
            )
    })
    .trim()
    .to_owned()
}

/// Normalize path globs (`\\` -> `/`, trim leading `./`, deduplicate, cap at `MAX_SKILL_PATHS`).
pub fn normalize_path_globs(paths: Vec<String>) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen = BTreeSet::new();
    for raw in paths {
        let normalized = raw
            .trim()
            .replace('\\', "/")
            .trim_start_matches("./")
            .trim_matches('/')
            .to_owned();
        if normalized.is_empty() || normalized.len() > 120 {
            continue;
        }
        if seen.insert(normalized.to_ascii_lowercase()) {
            out.push(normalized);
            if out.len() >= MAX_SKILL_PATHS {
                break;
            }
        }
    }
    out
}

fn wildcard_match_segments(pat: &[&str], cand: &[&str]) -> bool {
    if pat.is_empty() {
        return cand.is_empty();
    }
    if pat[0] == "**" {
        if wildcard_match_segments(&pat[1..], cand) {
            return true;
        }
        return !cand.is_empty() && wildcard_match_segments(pat, &cand[1..]);
    }
    if cand.is_empty() {
        return false;
    }
    wildcard_match_token(pat[0], cand[0]) && wildcard_match_segments(&pat[1..], &cand[1..])
}

fn wildcard_match_token(pat: &str, text: &str) -> bool {
    let p: Vec<char> = pat.to_ascii_lowercase().chars().collect();
    let t: Vec<char> = text.to_ascii_lowercase().chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let (mut star_pi, mut star_ti) = (None::<usize>, 0usize);
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star_pi = Some(pi);
            pi += 1;
            star_ti = ti;
        } else if let Some(sp) = star_pi {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

/// Pure glob matcher supporting `*`, `**`, `?`, and repository-relative subpath suffixes.
pub fn path_glob_matches(pattern: &str, candidate: &str) -> bool {
    let pat = pattern
        .trim()
        .replace('\\', "/")
        .trim_start_matches("./")
        .trim_matches('/')
        .to_ascii_lowercase();
    let cand = candidate
        .trim()
        .replace('\\', "/")
        .trim_start_matches("./")
        .trim_matches('/')
        .to_ascii_lowercase();
    if pat.is_empty() || cand.is_empty() {
        return false;
    }
    let pat_segs: Vec<&str> = pat.split('/').filter(|s| !s.is_empty()).collect();
    let cand_segs: Vec<&str> = cand.split('/').filter(|s| !s.is_empty()).collect();
    if wildcard_match_segments(&pat_segs, &cand_segs) {
        return true;
    }
    let mut prefixed = Vec::with_capacity(pat_segs.len() + 1);
    prefixed.push("**");
    prefixed.extend_from_slice(&pat_segs);
    if wildcard_match_segments(&prefixed, &cand_segs) {
        return true;
    }
    if pat_segs.len() >= 2 && *pat_segs.last().unwrap() == "**" {
        let dir_only = &pat_segs[..pat_segs.len() - 1];
        if wildcard_match_segments(dir_only, &cand_segs) {
            return true;
        }
        let mut dir_prefixed = Vec::with_capacity(dir_only.len() + 1);
        dir_prefixed.push("**");
        dir_prefixed.extend_from_slice(dir_only);
        if wildcard_match_segments(&dir_prefixed, &cand_segs) {
            return true;
        }
    }
    false
}

/// Extract path-like tokens (`foo/bar.rs`, `MonitorApp/Sources`, `store.rs`) from a prompt.
pub fn extract_prompt_path_candidates(prompt: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen = BTreeSet::new();
    let known_exts = [
        ".rs", ".swift", ".toml", ".json", ".md", ".sh", ".sql", ".py", ".ts", ".tsx", ".js",
        ".yaml", ".yml",
    ];
    for raw in prompt.split(|c: char| {
        c.is_whitespace()
            || matches!(
                c,
                '`' | '"'
                    | '\''
                    | '('
                    | ')'
                    | '['
                    | ']'
                    | '{'
                    | '}'
                    | '<'
                    | '>'
                    | ','
                    | ';'
                    | '，'
                    | '。'
                    | '：'
                    | '、'
            )
    }) {
        let cleaned = raw.trim_matches(|c: char| matches!(c, ':' | '.'));
        if cleaned.len() < 3 {
            continue;
        }
        let looks_like_path = (cleaned.contains('/') && !cleaned.contains("://"))
            || known_exts
                .iter()
                .any(|ext| cleaned.to_ascii_lowercase().ends_with(ext));
        if looks_like_path && seen.insert(cleaned.to_ascii_lowercase()) {
            out.push(cleaned.to_owned());
        }
    }
    out
}

/// Return true when any glob in `patterns` matches `current_workspace` (relative to its enclosing
/// git root when available) or any file/path token mentioned in `prompt`.
pub fn any_path_glob_matches(
    patterns: &[String],
    current_workspace: Option<&Path>,
    prompt: &str,
) -> bool {
    if patterns.is_empty() {
        return false;
    }
    let mut candidates = extract_prompt_path_candidates(prompt);
    if let Some(ws) = current_workspace {
        if let Some(git_root) = workspace_memory::enclosing_git_root(ws) {
            if let Ok(rel) = ws.strip_prefix(&git_root) {
                let rel_s = rel.to_string_lossy().trim_matches('/').to_owned();
                if !rel_s.is_empty() {
                    candidates.push(rel_s);
                }
            }
        } else {
            candidates.push(ws.to_string_lossy().into_owned());
        }
    }
    patterns
        .iter()
        .any(|pat| candidates.iter().any(|cand| path_glob_matches(pat, cand)))
}

/// Render `[Active Memory Capsule]` in V2 progressive-disclosure mode:
/// - Inlines only `always_on`, path-matched, or strong keyword-matched skills (<= `MAX_V2_INLINE_SKILLS_CHARS`).
/// - Attaches compact 1-line `Active Ledger` state when `<capsules_root>/ledgers/<id>.json` exists.
/// - Defers non-matching skills into `deferred_skills` for 1-line `[Loop Memory Index]` listing.
pub fn render_capsule_v2_for_prompt(
    capsules_root: Option<&Path>,
    capsule: &MemoryCapsule,
    current_workspace: Option<&Path>,
    known_workspaces: &[WorkspaceMemoryRow],
    current_workspace_has_facts: bool,
    prompt: &str,
) -> CapsuleV2Render {
    render_capsule_v2_for_prompt_with_provider(
        capsules_root,
        capsule,
        current_workspace,
        known_workspaces,
        current_workspace_has_facts,
        prompt,
        None,
    )
}

pub fn render_capsule_v2_for_prompt_with_provider(
    capsules_root: Option<&Path>,
    capsule: &MemoryCapsule,
    current_workspace: Option<&Path>,
    known_workspaces: &[WorkspaceMemoryRow],
    current_workspace_has_facts: bool,
    prompt: &str,
    provider: Option<&str>,
) -> CapsuleV2Render {
    let mut lines = vec![format!("[Active Memory Capsule: {}]", capsule.name)];
    lines.push(format!(
        "- Capsule: {} ({}) — {}",
        capsule.id,
        capsule.origin.as_str(),
        capsule.description
    ));

    let cur_repo_name = current_workspace.map(model::project_name);
    let repo_entries: Vec<(&str, Option<PathBuf>, bool)> = capsule
        .repos
        .iter()
        .map(|repo| {
            let resolved_path = resolve_repo_path(repo, current_workspace, known_workspaces);
            let is_current = cur_repo_name
                .as_deref()
                .is_some_and(|n| n.eq_ignore_ascii_case(repo))
                || resolved_path
                    .as_ref()
                    .zip(current_workspace)
                    .is_some_and(|(rp, cw)| rp == cw);
            (repo.as_str(), resolved_path, is_current)
        })
        .collect();
    let primary_idx = repo_entries
        .iter()
        .position(|(_, _, is_current)| *is_current)
        .or_else(|| (!current_workspace_has_facts && !repo_entries.is_empty()).then_some(0));

    for (idx, (repo, resolved_path, is_current)) in repo_entries.into_iter().enumerate() {
        if Some(idx) == primary_idx {
            if is_current && current_workspace_has_facts {
                let path_note = resolved_path
                    .as_ref()
                    .map(|p| format!(" ({})", p.display()))
                    .unwrap_or_default();
                lines.push(format!(
                    "- Primary Repo: {repo}{path_note} — FACTS.md loaded in [Live Repo Facts (FACTS.md)]"
                ));
            } else if let Some(ref path) = resolved_path {
                let facts_file = path.join("FACTS.md");
                if facts_file.is_file() {
                    lines.push(format!(
                        "- Primary Repo: {repo} -> {} (FACTS: {})",
                        path.display(),
                        facts_file.display()
                    ));
                } else {
                    lines.push(format!("- Primary Repo: {repo} -> {}", path.display()));
                }
            } else {
                lines.push(format!("- Primary Repo: {repo}"));
            }
        } else if let Some(ref path) = resolved_path {
            let facts_file = path.join("FACTS.md");
            if facts_file.is_file() {
                lines.push(format!(
                    "- Linked Repo: {repo} -> {} (FACTS: {})",
                    path.display(),
                    facts_file.display()
                ));
            } else {
                lines.push(format!("- Linked Repo: {repo} -> {}", path.display()));
            }
        } else {
            lines.push(format!("- Linked Repo: {repo}"));
        }
    }

    if !capsule.memory_projects.is_empty() {
        lines.push(format!(
            "- Memory Scope (whitelist): {}",
            capsule.memory_projects.join(", ")
        ));
    } else {
        lines.push("- Memory Scope (whitelist): (isolated empty)".to_owned());
    }
    if !capsule.mcps.is_empty() {
        lines.push(format!("- MCP Whitelist: {}", capsule.mcps.join(", ")));
    }
    if let Some(root) = capsules_root
        && let Ok(Some(ledger)) = load_capsule_ledger(root, &capsule.id)
        && let Some(ledger_line) = render_capsule_ledger_line(&ledger)
    {
        lines.push(ledger_line);
    }

    let (inlined, deferred) = partition_skills_v2(capsule, prompt, current_workspace, provider);
    let mut inlined_skill_ids = Vec::with_capacity(inlined.len());
    for skill in inlined {
        lines.push(format_skill_prompt_line(&skill));
        inlined_skill_ids.push(skill.id);
    }

    if !capsule.routing_hint.trim().is_empty() {
        lines.push(format!("- Routing Hint: {}", capsule.routing_hint.trim()));
    }

    CapsuleV2Render {
        block: lines.join("\n"),
        inlined_skill_ids,
        deferred_skills: deferred,
    }
}

fn partition_skills_v2(
    capsule: &MemoryCapsule,
    prompt: &str,
    current_workspace: Option<&Path>,
    provider: Option<&str>,
) -> (Vec<CapsuleSkill>, Vec<CapsuleSkill>) {
    let skills: Vec<CapsuleSkill> = capsule
        .effective_skills()
        .into_iter()
        .filter_map(|s| adapt_skill_for_provider(&s, provider))
        .collect();
    if skills.is_empty() {
        return (Vec::new(), Vec::new());
    }
    let tokens: Vec<String> = workspace_memory::extract_keywords(prompt)
        .into_iter()
        .map(|t| t.to_ascii_lowercase())
        .collect();

    let mut candidates: Vec<(i64, bool, CapsuleSkill)> = Vec::new();
    let mut deferred = Vec::new();

    for skill in skills {
        let path_matched = !skill.paths.is_empty()
            && any_path_glob_matches(&skill.paths, current_workspace, prompt);
        if !skill.paths.is_empty() && !skill.always_on && !path_matched {
            deferred.push(skill);
            continue;
        }
        let hay = format!("{} {}", skill.title, skill.body).to_ascii_lowercase();
        let kw_hits = tokens.iter().filter(|t| hay.contains(t.as_str())).count();
        let eligible_inline = skill.always_on || path_matched || kw_hits > 0;
        if !eligible_inline {
            deferred.push(skill);
            continue;
        }
        let priority = (if skill.always_on { 1000 } else { 0 })
            + (if path_matched { 500 } else { 0 })
            + (kw_hits as i64) * 30
            + i64::from(skill.utility_score.clamp(-10, 50)) * 5
            + (skill.hits.min(20) as i64) * 2;
        candidates.push((priority, skill.always_on, skill));
    }

    candidates.sort_by(|(pa, _, a), (pb, _, b)| {
        pb.cmp(pa)
            .then_with(|| b.utility_score.cmp(&a.utility_score))
            .then_with(|| b.hits.cmp(&a.hits))
            .then_with(|| a.id.cmp(&b.id))
    });

    let mut inlined = Vec::new();
    let mut used_chars = 0usize;
    let mut always_on_count = 0usize;
    for (_, is_always, skill) in candidates {
        if is_always && always_on_count >= 2 {
            deferred.push(skill);
            continue;
        }
        if inlined.len() >= MAX_V2_INLINE_SKILLS {
            deferred.push(skill);
            continue;
        }
        let line_chars = format_skill_prompt_line(&skill).chars().count();
        if !inlined.is_empty() && used_chars + 1 + line_chars > MAX_V2_INLINE_SKILLS_CHARS {
            deferred.push(skill);
            continue;
        }
        used_chars += if inlined.is_empty() {
            line_chars
        } else {
            1 + line_chars
        };
        if is_always {
            always_on_count += 1;
        }
        inlined.push(skill);
    }
    (inlined, deferred)
}

/// Normalize and sanitize a single `CapsuleSkill` within hard title/body budgets.
pub fn normalize_skill(skill: CapsuleSkill) -> Option<CapsuleSkill> {
    let title = clip_skill_text(&skill.title, MAX_SKILL_TITLE_CHARS);
    let body = clip_skill_text(&skill.body, MAX_SKILL_BODY_CHARS);
    if title.is_empty() && body.is_empty() {
        return None;
    }
    let final_title = if title.is_empty() {
        clip_skill_text(&body, MAX_SKILL_TITLE_CHARS)
    } else {
        title
    };
    let raw_id = skill.id.trim();
    let id = {
        let candidate = if raw_id.is_empty() {
            sanitize_capsule_slug(&final_title)
        } else {
            sanitize_capsule_slug(raw_id)
        };
        if candidate.is_empty() {
            format!("sk-{}", &model::sha(final_title.as_bytes())[..8])
        } else {
            candidate
        }
    };
    let now = model::now();
    let created_at = if skill.created_at.trim().is_empty() {
        now.clone()
    } else {
        skill.created_at.trim().to_owned()
    };
    let last_used_at = if skill.last_used_at.trim().is_empty() {
        created_at.clone()
    } else {
        skill.last_used_at.trim().to_owned()
    };
    let source_hint = skill
        .source_hint
        .map(|s| s.trim().chars().take(120).collect::<String>())
        .filter(|s| !s.is_empty());
    Some(CapsuleSkill {
        id,
        title: final_title,
        body,
        paths: normalize_path_globs(skill.paths),
        always_on: skill.always_on,
        hits: skill.hits,
        utility_score: skill.utility_score.clamp(-10, 50),
        created_at,
        last_used_at,
        source_hint,
    })
}

/// Deduplicate by id/title and cap at `MAX_CAPSULE_SKILLS`.
pub fn normalize_skill_list(skills: Vec<CapsuleSkill>) -> Vec<CapsuleSkill> {
    let mut out = Vec::new();
    let mut seen_ids = BTreeSet::new();
    let mut seen_titles = BTreeSet::new();
    for raw in skills {
        let Some(skill) = normalize_skill(raw) else {
            continue;
        };
        let title_key = skill.title.to_ascii_lowercase();
        if !seen_ids.insert(skill.id.clone()) || !seen_titles.insert(title_key) {
            continue;
        }
        out.push(skill);
        if out.len() >= MAX_CAPSULE_SKILLS {
            break;
        }
    }
    out
}

fn infer_legacy_skill_scope(title: &str) -> (bool, Vec<String>) {
    let low = title.to_ascii_lowercase();
    if low.contains("adr-007") || title.contains("服务器 Runbook") || title.contains("拓扑") {
        return (true, Vec::new());
    }
    if low.contains("linear") || title.contains("极简 UI") {
        return (false, vec!["MonitorApp/**".to_owned()]);
    }
    if low.contains("raw") && title.contains("数据") {
        return (
            false,
            vec!["**/dataprep*".to_owned(), "crates/*data*/**".to_owned()],
        );
    }
    if title.contains("/cold") || title.contains("/hot") {
        return (
            false,
            vec!["scripts/**".to_owned(), "**/steward*".to_owned()],
        );
    }
    (false, Vec::new())
}

fn parse_legacy_skill(raw: &str, fallback_ts: &str) -> Option<CapsuleSkill> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let (title, body) = if let Some((l, r)) = trimmed.split_once('：') {
        (l.trim(), r.trim())
    } else if let Some((l, r)) = trimmed.split_once(": ") {
        (l.trim(), r.trim())
    } else {
        (trimmed, "")
    };
    let slug = sanitize_capsule_slug(title);
    let id = if slug.is_empty() {
        format!("sk-{}", &model::sha(title.as_bytes())[..8])
    } else {
        slug
    };
    let (always_on, paths) = infer_legacy_skill_scope(title);
    normalize_skill(CapsuleSkill {
        id,
        title: title.to_owned(),
        body: body.to_owned(),
        paths,
        always_on,
        hits: 0,
        utility_score: 0,
        created_at: fallback_ts.to_owned(),
        last_used_at: fallback_ts.to_owned(),
        source_hint: None,
    })
}

/// Select top `MAX_INJECTED_SKILLS_PER_PROMPT` skills within `MAX_INJECTED_SKILLS_CHARS`
/// ranked by prompt keyword relevance, path glob match, utility score, usage hits, and recency.
pub fn select_skills_for_prompt(capsule: &MemoryCapsule, prompt: &str) -> Vec<CapsuleSkill> {
    let skills = capsule.effective_skills();
    if skills.is_empty() {
        return Vec::new();
    }
    let tokens: Vec<String> = workspace_memory::extract_keywords(prompt)
        .into_iter()
        .map(|t| t.to_ascii_lowercase())
        .collect();
    let now = DateTime::<Utc>::from(std::time::SystemTime::now());
    let has_prompt = !prompt.trim().is_empty();

    let mut scored: Vec<(i64, CapsuleSkill)> = skills
        .into_iter()
        .filter_map(|skill| {
            let path_matched =
                !skill.paths.is_empty() && any_path_glob_matches(&skill.paths, None, prompt);
            if has_prompt && !skill.paths.is_empty() && !skill.always_on && !path_matched {
                return None;
            }
            let hay = format!("{} {}", skill.title, skill.body).to_ascii_lowercase();
            let kw_hits = tokens.iter().filter(|t| hay.contains(t.as_str())).count() as i64;
            let recency_bonus = DateTime::parse_from_rfc3339(&skill.last_used_at)
                .ok()
                .map(|dt| {
                    let age_days = (now - dt.with_timezone(&Utc)).num_days();
                    if age_days <= 7 {
                        10
                    } else if age_days <= SKILL_DECAY_DAYS {
                        4
                    } else {
                        0
                    }
                })
                .unwrap_or(0);
            let path_bonus = if path_matched { 35 } else { 0 };
            let utility_bonus = i64::from(skill.utility_score.clamp(-10, 50)) * 4;
            let score = kw_hits * 25
                + (skill.hits.min(20) as i64) * 2
                + recency_bonus
                + path_bonus
                + utility_bonus;
            Some((score, skill))
        })
        .collect();

    scored.sort_by(|(sa, a), (sb, b)| {
        sb.cmp(sa)
            .then_with(|| b.utility_score.cmp(&a.utility_score))
            .then_with(|| b.hits.cmp(&a.hits))
            .then_with(|| b.last_used_at.cmp(&a.last_used_at))
            .then_with(|| a.id.cmp(&b.id))
    });

    let mut selected = Vec::new();
    let mut used_chars = 0usize;
    for (_, skill) in scored {
        if selected.len() >= MAX_INJECTED_SKILLS_PER_PROMPT {
            break;
        }
        let line_chars = format_skill_prompt_line(&skill).chars().count();
        if !selected.is_empty() && used_chars + 1 + line_chars > MAX_INJECTED_SKILLS_CHARS {
            continue;
        }
        used_chars += if selected.is_empty() {
            line_chars
        } else {
            1 + line_chars
        };
        selected.push(skill);
    }
    selected
}

/// Prune skills that have `hits == 0` (and non-positive utility, non-`always_on`) and have been
/// unused for more than `SKILL_DECAY_DAYS` days.
pub fn prune_stale_skills(
    skills: Vec<CapsuleSkill>,
    now: DateTime<Utc>,
) -> (Vec<CapsuleSkill>, usize) {
    let mut kept = Vec::with_capacity(skills.len());
    let mut pruned = 0usize;
    for skill in skills {
        let is_stale = !skill.always_on
            && skill.hits == 0
            && skill.utility_score <= 0
            && DateTime::parse_from_rfc3339(&skill.last_used_at)
                .or_else(|_| DateTime::parse_from_rfc3339(&skill.created_at))
                .ok()
                .is_some_and(|dt| (now - dt.with_timezone(&Utc)).num_days() > SKILL_DECAY_DAYS);
        if is_stale {
            pruned += 1;
        } else {
            kept.push(skill);
        }
    }
    (kept, pruned)
}

/// Record usage hits & `last_used_at` on a capsule's skills after prompt injection or expansion.
pub fn record_skill_hits(root: &Path, capsule_id: &str, skill_ids: &[String]) -> Result<()> {
    if skill_ids.is_empty() {
        return Ok(());
    }
    let wanted: BTreeSet<&str> = skill_ids.iter().map(String::as_str).collect();
    let _lock = acquire_capsule_write_lock(root)?;
    let Some(mut cap) = load_capsule_unlocked(root, capsule_id)? else {
        return Ok(());
    };
    if cap.learned_skills.is_empty() && !cap.skills_and_runbooks.is_empty() {
        cap.learned_skills = cap.effective_skills();
    }
    let now = next_capsule_updated_at_unlocked(root, &cap.id, Some(&cap.updated_at));
    let mut touched = false;
    for skill in &mut cap.learned_skills {
        if wanted.contains(skill.id.as_str()) {
            skill.hits = skill.hits.saturating_add(1);
            skill.last_used_at = now.clone();
            touched = true;
        }
    }
    if touched {
        cap.updated_at = now;
        save_capsule_unlocked(root, &cap)?;
    }
    Ok(())
}

/// Settle outcome-weighted utility feedback (`+2` on PASS/COMPLETED, `-1` on FAILED/NO_GO) on
/// expanded or inlined capsule skills.
pub fn settle_skill_outcomes(
    root: &Path,
    capsule_id: &str,
    skill_ids: &[String],
    utility_delta: i32,
) -> Result<()> {
    if skill_ids.is_empty() || utility_delta == 0 {
        return Ok(());
    }
    let wanted: BTreeSet<&str> = skill_ids.iter().map(String::as_str).collect();
    let _lock = acquire_capsule_write_lock(root)?;
    let Some(mut cap) = load_capsule_unlocked(root, capsule_id)? else {
        return Ok(());
    };
    if cap.learned_skills.is_empty() && !cap.skills_and_runbooks.is_empty() {
        cap.learned_skills = cap.effective_skills();
    }
    let now = next_capsule_updated_at_unlocked(root, &cap.id, Some(&cap.updated_at));
    let mut touched = false;
    for skill in &mut cap.learned_skills {
        if wanted.contains(skill.id.as_str()) {
            skill.utility_score = (skill.utility_score + utility_delta).clamp(-10, 50);
            skill.last_used_at = now.clone();
            touched = true;
        }
    }
    if touched {
        cap.updated_at = now;
        save_capsule_unlocked(root, &cap)?;
    }
    Ok(())
}

/// Expand a skill by ID (`s:<id>` or `<id>`) from a specific capsule or across all capsules,
/// recording a usage hit when found.
pub fn expand_skill_by_id(
    root: &Path,
    capsule_id: Option<&str>,
    raw_skill_id: &str,
) -> Result<Option<(String, CapsuleSkill)>> {
    let clean_id = raw_skill_id
        .trim()
        .strip_prefix("s:")
        .unwrap_or(raw_skill_id.trim())
        .trim();
    if clean_id.is_empty() {
        return Ok(None);
    }
    let target_slug = sanitize_capsule_slug(clean_id);
    let all = ensure_builtin_capsules(root)?;
    let cap_filter = capsule_id
        .map(sanitize_capsule_slug)
        .filter(|s| !s.is_empty() && s != "auto" && s != "none");
    for cap in all {
        if let Some(ref wanted_cap) = cap_filter
            && &cap.id != wanted_cap
        {
            continue;
        }
        if let Some(found) = cap.effective_skills().into_iter().find(|sk| {
            sk.id.eq_ignore_ascii_case(clean_id)
                || (!target_slug.is_empty() && sk.id == target_slug)
        }) {
            let _ = record_skill_hits(root, &cap.id, std::slice::from_ref(&found.id));
            return Ok(Some((cap.id, found)));
        }
    }
    Ok(None)
}

fn ledger_file_path(root: &Path, capsule_id: &str) -> PathBuf {
    root.join("ledgers").join(format!("{capsule_id}.json"))
}

/// Collect local `<capsules_root>/ledgers/*.json` files for cross-node LWW sync.
pub fn collect_local_capsule_ledgers(root: &Path) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    let dir = root.join("ledgers");
    let Ok(entries) = fs::read_dir(&dir) else {
        return out;
    };
    let tombstones = load_capsule_tombstones_unlocked(root);
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !is_safe_capsule_filename(name) {
            continue;
        }
        let stem = name.trim_end_matches(".json");
        let slug = sanitize_capsule_slug(stem);
        if slug.is_empty() || slug == "none" || slug == "auto" || slug != stem {
            continue;
        }
        if let Ok(raw) = fs::read_to_string(&path)
            && let Ok(parsed) = serde_json::from_str::<CapsuleLedger>(&raw)
        {
            if is_ledger_suppressed_by_tombstones(root, &slug, &parsed.updated_at, &tombstones) {
                continue;
            }
            out.insert(name.to_owned(), raw);
        }
    }
    out
}

/// LWW-merge remote `ledgers/*.json` entries by `updated_at` under `.capsules.lock`.
pub fn merge_capsule_ledger_map_locked(
    root: &Path,
    incoming: &BTreeMap<String, String>,
) -> Result<BTreeMap<String, String>> {
    let _lock = acquire_capsule_write_lock(root)?;
    let tombstones = load_capsule_tombstones_unlocked(root);
    for (tomb_slug, tomb_ts) in &tombstones {
        let has_live = has_live_capsule_file_with_tombstones(root, tomb_slug, &tombstones);
        remove_suppressed_ledger_files_for_slug_unlocked(root, tomb_slug, tomb_ts, has_live)?;
    }
    let mut merged = collect_local_capsule_ledgers(root);
    let ledgers_dir = root.join("ledgers");
    if !incoming.is_empty() {
        fs::create_dir_all(&ledgers_dir).map_err(|e| format!("CAPSULE_LEDGER_DIR:{e}"))?;
    }
    for (filename, remote_raw) in incoming {
        let lowered_filename = filename.trim().to_ascii_lowercase();
        if !is_safe_capsule_filename(&lowered_filename) {
            return Err(format!("CAPSULE_LEDGER_FILENAME_INVALID:{filename}"));
        }
        let slug = sanitize_capsule_slug(lowered_filename.trim_end_matches(".json"));
        if slug.is_empty() || slug == "none" || slug == "auto" {
            return Err(format!("CAPSULE_LEDGER_ID_INVALID:{filename}"));
        }
        let canonical_key = format!("{slug}.json");
        let remote_ledger = serde_json::from_str::<CapsuleLedger>(remote_raw)
            .map_err(|e| format!("CAPSULE_LEDGER_DECODE:{filename}:{e}"))?;
        let keep_ts = remote_ledger.updated_at.trim().to_owned();
        if let Some(tombstone_ts) = tombstones.get(&slug) {
            let has_live = has_live_capsule_file_with_tombstones(root, &slug, &tombstones);
            if !has_live || is_timestamp_at_or_before(&keep_ts, tombstone_ts) {
                remove_suppressed_ledger_files_for_slug_unlocked(
                    root,
                    &slug,
                    tombstone_ts,
                    has_live,
                )?;
                if !has_live {
                    merged.remove(&canonical_key);
                    if filename != &canonical_key {
                        merged.remove(filename);
                    }
                }
                continue;
            }
        }
        let normalized_remote = sanitize_capsule_ledger(&slug, remote_ledger, keep_ts);
        let remote_encoded = serde_json::to_string_pretty(&normalized_remote)
            .map_err(|e| format!("CAPSULE_LEDGER_ENCODE:{filename}:{e}"))?;
        let should_take_remote = match merged
            .get(&canonical_key)
            .and_then(|raw| serde_json::from_str::<CapsuleLedger>(raw).ok())
        {
            Some(local_ledger) => match compare_capsule_timestamps(
                &normalized_remote.updated_at,
                &local_ledger.updated_at,
            ) {
                std::cmp::Ordering::Greater => true,
                std::cmp::Ordering::Less => false,
                std::cmp::Ordering::Equal => {
                    let local_norm = sanitize_capsule_ledger(
                        &slug,
                        local_ledger.clone(),
                        local_ledger.updated_at,
                    );
                    let local_encoded =
                        serde_json::to_string_pretty(&local_norm).unwrap_or_default();
                    remote_encoded > local_encoded
                }
            },
            None => true,
        };
        if should_take_remote {
            let saved = persist_capsule_ledger_unlocked(root, &slug, normalized_remote)?;
            let encoded = serde_json::to_string_pretty(&saved)
                .map_err(|e| format!("CAPSULE_LEDGER_ENCODE:{filename}:{e}"))?;
            if filename != &canonical_key {
                merged.remove(filename);
            }
            merged.insert(canonical_key, encoded);
        }
    }
    Ok(merged)
}

/// Load the structured JSON handoff ledger for `capsule_id`, if present.
pub fn load_capsule_ledger(root: &Path, capsule_id: &str) -> Result<Option<CapsuleLedger>> {
    let slug = sanitize_capsule_slug(capsule_id);
    if slug.is_empty() || slug == "none" || slug == "auto" {
        return Ok(None);
    }
    let tombstones = load_capsule_tombstones_unlocked(root);
    if tombstones.contains_key(&slug)
        && !has_live_capsule_file_with_tombstones(root, &slug, &tombstones)
    {
        return Ok(None);
    }
    let path = ledger_file_path(root, &slug);
    let raw = match fs::read_to_string(&path) {
        Ok(r) => r,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("CAPSULE_LEDGER_READ:{e}")),
    };
    let parsed: CapsuleLedger =
        serde_json::from_str(&raw).map_err(|e| format!("CAPSULE_LEDGER_DECODE:{e}"))?;
    if is_ledger_suppressed_by_tombstones(root, &slug, &parsed.updated_at, &tombstones) {
        return Ok(None);
    }
    Ok(Some(parsed))
}

/// Atomically persist a structured JSON handoff ledger for a Memory Capsule.
pub fn upsert_capsule_ledger(root: &Path, input: CapsuleLedger) -> Result<CapsuleLedger> {
    let slug = sanitize_capsule_slug(&input.capsule_id);
    if slug.is_empty() || slug == "none" || slug == "auto" {
        return Err("CAPSULE_ID_INVALID".into());
    }
    let _lock = acquire_capsule_write_lock(root)?;
    upsert_capsule_ledger_unlocked(root, &slug, input)
}

fn sanitize_capsule_ledger(
    slug: &str,
    mut input: CapsuleLedger,
    updated_at: String,
) -> CapsuleLedger {
    input.capsule_id = slug.to_owned();
    input.active_goal = input
        .active_goal
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(120)
        .collect();
    input.verified_artifacts = clean_capsule_list(input.verified_artifacts, Some(6));
    input.open_blockers = clean_capsule_list(input.open_blockers, Some(4));
    input.next_step = input
        .next_step
        .map(|s| {
            s.split_whitespace()
                .collect::<Vec<_>>()
                .join(" ")
                .chars()
                .take(120)
                .collect::<String>()
        })
        .filter(|s| !s.is_empty());
    input.last_task_ref = input
        .last_task_ref
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    input.updated_at = updated_at;
    input
}

fn persist_capsule_ledger_unlocked(
    root: &Path,
    slug: &str,
    normalized: CapsuleLedger,
) -> Result<CapsuleLedger> {
    let path = ledger_file_path(root, slug);
    let json = serde_json::to_string_pretty(&normalized)
        .map_err(|e| format!("CAPSULE_LEDGER_ENCODE:{e}"))?;
    write_atomic(&path, &format!("{json}\n"))?;
    if let (Some(expected_name), Some(parent), Ok(target_meta)) = (
        path.file_name().and_then(|n| n.to_str()),
        path.parent(),
        fs::metadata(&path),
    ) && let Ok(entries) = fs::read_dir(parent)
    {
        for entry in entries.flatten() {
            if let Some(actual_name) = entry.file_name().to_str()
                && actual_name != expected_name
                && actual_name.eq_ignore_ascii_case(expected_name)
                && let Ok(entry_meta) = entry.metadata()
                && entry_meta.dev() == target_meta.dev()
                && entry_meta.ino() == target_meta.ino()
            {
                let _ = fs::rename(entry.path(), &path);
                break;
            }
        }
    }
    Ok(normalized)
}

fn upsert_capsule_ledger_unlocked(
    root: &Path,
    slug: &str,
    input: CapsuleLedger,
) -> Result<CapsuleLedger> {
    let tombstones = load_capsule_tombstones_unlocked(root);
    let existing_ledger_ts = max_local_ledger_updated_at_for_slug_unlocked(root, slug)
        .filter(|ts| !is_ledger_suppressed_by_tombstones(root, slug, ts, &tombstones));
    let floor = max_timestamp_str(
        [
            tombstones.get(slug).map(String::as_str),
            existing_ledger_ts.as_deref(),
        ]
        .into_iter()
        .flatten(),
    );
    let updated_at = monotonic_now_after(floor);
    let normalized = sanitize_capsule_ledger(slug, input, updated_at);
    persist_capsule_ledger_unlocked(root, slug, normalized)
}

/// Update a capsule's JSON progress ledger upon terminal task completion under a single exclusive lock.
pub fn record_task_in_capsule_ledger(
    root: &Path,
    capsule_id: &str,
    task_ref: &str,
    title: &str,
    state: &str,
    verified_item: Option<&str>,
) -> Result<Option<CapsuleLedger>> {
    let slug = sanitize_capsule_slug(capsule_id);
    if slug.is_empty() || slug == "none" || slug == "auto" {
        return Ok(None);
    }
    let _lock = acquire_capsule_write_lock(root)?;
    let existing = load_capsule_ledger(root, &slug)?.unwrap_or_else(|| CapsuleLedger {
        capsule_id: slug.clone(),
        ..Default::default()
    });
    let mut next = existing;
    let clean_title: String = title
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(80)
        .collect();
    if !clean_title.is_empty() {
        next.active_goal = clean_title.clone();
    }
    next.last_task_ref = Some(task_ref.trim().to_owned());
    if state == "COMPLETED" {
        let artifact = verified_item
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.chars().take(96).collect::<String>())
            .unwrap_or_else(|| format!("{task_ref}: {clean_title}"));
        if !artifact.is_empty() {
            next.verified_artifacts.insert(0, artifact);
        }
        next.open_blockers.retain(|b| !b.contains(task_ref));
    } else if state == "FAILED" && !clean_title.is_empty() {
        next.open_blockers
            .insert(0, format!("{task_ref}: {clean_title}"));
    }
    upsert_capsule_ledger_unlocked(root, &slug, next).map(Some)
}

pub fn render_capsule_ledger_line(ledger: &CapsuleLedger) -> Option<String> {
    if ledger.active_goal.trim().is_empty()
        && ledger.verified_artifacts.is_empty()
        && ledger.open_blockers.is_empty()
    {
        return None;
    }
    let mut parts = Vec::new();
    if !ledger.active_goal.trim().is_empty() {
        parts.push(format!("goal=\"{}\"", ledger.active_goal.trim()));
    }
    if let Some(latest) = ledger.verified_artifacts.first() {
        parts.push(format!("verified=\"{}\"", latest));
    }
    if let Some(blocker) = ledger.open_blockers.first() {
        parts.push(format!("blocker=\"{}\"", blocker));
    }
    if let Some(ref step) = ledger.next_step {
        parts.push(format!("next=\"{}\"", step));
    }
    Some(format!("- Active Ledger: {}", parts.join(" | ")))
}

/// Atomically replace a capsule's `learned_skills` (normalized & capped at `MAX_CAPSULE_SKILLS`)
/// and keep legacy `skills_and_runbooks` mirrored.
pub fn replace_capsule_skills(
    root: &Path,
    capsule_id: &str,
    skills: Vec<CapsuleSkill>,
) -> Result<MemoryCapsule> {
    let _lock = acquire_capsule_write_lock(root)?;
    let _ = ensure_builtin_capsules_unlocked(root)?;
    let mut cap = load_capsule_unlocked(root, capsule_id)?
        .ok_or_else(|| format!("CAPSULE_NOT_FOUND:{capsule_id}"))?;
    cap.learned_skills = normalize_skill_list(skills);
    cap.sync_legacy_skills_from_learned();
    cap.updated_at = next_capsule_updated_at_unlocked(root, &cap.id, Some(&cap.updated_at));
    save_capsule_unlocked(root, &cap)?;
    Ok(cap)
}

/// Atomically persist learned skills for a candidate capsule returned by
/// `resolve_capsule_for_learning`: creates a new `auto` capsule on disk only now
/// (avoiding empty shells on planner failure), or bumps `use_count` and updates
/// skills on an existing capsule.
pub fn commit_learned_capsule_skills(
    root: &Path,
    candidate: &MemoryCapsule,
    is_new_auto: bool,
    skills: Vec<CapsuleSkill>,
) -> Result<MemoryCapsule> {
    let normalized_skills = normalize_skill_list(skills);
    if normalized_skills.is_empty() {
        return Err("LEARN_SKILL_EMPTY_RESULT".into());
    }
    let _lock = acquire_capsule_write_lock(root)?;
    let _ = ensure_builtin_capsules_unlocked(root)?;
    let mut cap = if let Some(existing) = load_capsule_unlocked(root, &candidate.id)? {
        if is_new_auto {
            let same_repo = !candidate.repos.is_empty()
                && existing
                    .repos
                    .iter()
                    .any(|r| candidate.repos.iter().any(|cr| r.eq_ignore_ascii_case(cr)));
            if same_repo {
                let mut c = existing;
                c.use_count = c.use_count.saturating_add(1);
                c
            } else {
                let all = list_capsules(root)?;
                let existing_ids: BTreeSet<&str> = all.iter().map(|c| c.id.as_str()).collect();
                let mut fresh = candidate.clone();
                let suffix =
                    &model::sha(format!("{}:{}", candidate.id, candidate.name).as_bytes())[..4];
                let mut slug = sanitize_capsule_slug(&format!("{}-{suffix}", candidate.id));
                if slug.is_empty() || existing_ids.contains(slug.as_str()) {
                    slug = format!("auto-{}", &model::sha(model::now().as_bytes())[..6]);
                }
                fresh.id = slug;
                fresh.use_count = fresh.use_count.max(1);
                fresh
            }
        } else {
            let mut c = existing;
            c.use_count = c.use_count.saturating_add(1);
            c
        }
    } else if is_new_auto {
        let mut fresh = candidate.clone();
        fresh.use_count = fresh.use_count.max(1);
        fresh
    } else {
        return Err(format!("CAPSULE_NOT_FOUND:{}", candidate.id));
    };

    cap.learned_skills = normalized_skills;
    cap.sync_legacy_skills_from_learned();
    cap.updated_at = next_capsule_updated_at_unlocked(root, &cap.id, Some(&cap.updated_at));
    save_capsule_unlocked(root, &cap)?;
    Ok(cap)
}

/// Delete one skill by `skill_id` from a capsule and persist atomically.
pub fn delete_capsule_skill(
    root: &Path,
    capsule_id: &str,
    skill_id: &str,
) -> Result<MemoryCapsule> {
    let target = skill_id.trim();
    if target.is_empty() {
        return Err("SKILL_ID_REQUIRED".into());
    }
    let _lock = acquire_capsule_write_lock(root)?;
    let _ = ensure_builtin_capsules_unlocked(root)?;
    let mut cap = load_capsule_unlocked(root, capsule_id)?
        .ok_or_else(|| format!("CAPSULE_NOT_FOUND:{capsule_id}"))?;
    if cap.learned_skills.is_empty() && !cap.skills_and_runbooks.is_empty() {
        cap.learned_skills = cap.effective_skills();
    }
    let before = cap.learned_skills.len();
    cap.learned_skills.retain(|s| s.id != target);
    if cap.learned_skills.len() == before {
        return Err(format!("SKILL_NOT_FOUND:{target}"));
    }
    cap.sync_legacy_skills_from_learned();
    cap.updated_at = next_capsule_updated_at_unlocked(root, &cap.id, Some(&cap.updated_at));
    save_capsule_unlocked(root, &cap)?;
    Ok(cap)
}

pub const ALLOWED_EXTERNAL_SOURCE_KINDS: [&str; 3] = ["arxiv", "github_commits", "atom_rss"];

/// Normalize and validate a single Outer Loop `ExternalSourceSpec`.
pub fn normalize_external_source(spec: ExternalSourceSpec) -> Result<ExternalSourceSpec> {
    let kind = spec.kind.trim().to_ascii_lowercase();
    if !ALLOWED_EXTERNAL_SOURCE_KINDS.contains(&kind.as_str()) {
        return Err(format!("EXTERNAL_SOURCE_KIND_INVALID:{kind}"));
    }
    let target = spec.target.trim().to_owned();
    if target.is_empty() {
        return Err("EXTERNAL_SOURCE_TARGET_REQUIRED".into());
    }
    if kind == "atom_rss" && !target.starts_with("https://") {
        return Err("EXTERNAL_SOURCE_HTTPS_REQUIRED".into());
    }
    let label = {
        let trimmed = spec.label.trim();
        if trimmed.is_empty() {
            target.chars().take(40).collect::<String>()
        } else {
            trimmed.chars().take(64).collect::<String>()
        }
    };
    let id = {
        let candidate = if spec.id.trim().is_empty() {
            sanitize_capsule_slug(&label)
        } else {
            sanitize_capsule_slug(&spec.id)
        };
        if candidate.is_empty() {
            format!("src-{}", &model::sha(target.as_bytes())[..8])
        } else {
            candidate
        }
    };
    Ok(ExternalSourceSpec {
        id,
        label,
        kind,
        target,
        enabled: spec.enabled,
        max_items: spec.max_items.clamp(1, 6),
    })
}

/// Normalize & deduplicate a list of Outer Loop external sources.
pub fn normalize_external_source_list(sources: Vec<ExternalSourceSpec>) -> Vec<ExternalSourceSpec> {
    let mut out = Vec::new();
    let mut seen_ids = BTreeSet::new();
    let mut seen_targets = BTreeSet::new();
    for raw in sources {
        let Ok(norm) = normalize_external_source(raw) else {
            continue;
        };
        let target_key = format!("{}:{}", norm.kind, norm.target.to_ascii_lowercase());
        if seen_ids.insert(norm.id.clone()) && seen_targets.insert(target_key) {
            out.push(norm);
        }
    }
    out
}

/// List effective Outer Loop external sources for one capsule (or all capsules when `None`).
pub fn list_external_sources(
    root: &Path,
    capsule_id: Option<&str>,
) -> Result<Vec<(String, String, Vec<ExternalSourceSpec>)>> {
    let all = ensure_builtin_capsules(root)?;
    let filter = capsule_id
        .map(sanitize_capsule_slug)
        .filter(|s| !s.is_empty());
    let mut out = Vec::new();
    for cap in all {
        if let Some(ref wanted) = filter
            && cap.id != *wanted
        {
            continue;
        }
        let sources = cap.effective_external_sources();
        out.push((cap.id, cap.name, sources));
    }
    if filter.is_some() && out.is_empty() {
        return Err(format!(
            "CAPSULE_NOT_FOUND:{}",
            capsule_id.unwrap_or_default()
        ));
    }
    Ok(out)
}

/// Add or update an Outer Loop external source inside a capsule JSON without touching code.
pub fn upsert_external_source(
    root: &Path,
    capsule_id: &str,
    spec: ExternalSourceSpec,
) -> Result<MemoryCapsule> {
    let norm = normalize_external_source(spec)?;
    let _lock = acquire_capsule_write_lock(root)?;
    let _ = ensure_builtin_capsules_unlocked(root)?;
    let mut cap = load_capsule_unlocked(root, capsule_id)?
        .ok_or_else(|| format!("CAPSULE_NOT_FOUND:{capsule_id}"))?;
    if cap.external_sources.is_empty() {
        cap.external_sources = cap.effective_external_sources();
    }
    if let Some(existing) = cap.external_sources.iter_mut().find(|s| {
        s.id == norm.id || (s.kind == norm.kind && s.target.eq_ignore_ascii_case(&norm.target))
    }) {
        *existing = norm;
    } else {
        cap.external_sources.push(norm);
    }
    cap.updated_at = next_capsule_updated_at_unlocked(root, &cap.id, Some(&cap.updated_at));
    save_capsule_unlocked(root, &cap)?;
    Ok(cap)
}

/// Remove an Outer Loop external source by `source_id` from a capsule.
pub fn remove_external_source(
    root: &Path,
    capsule_id: &str,
    source_id: &str,
) -> Result<MemoryCapsule> {
    let target = source_id.trim();
    if target.is_empty() {
        return Err("EXTERNAL_SOURCE_ID_REQUIRED".into());
    }
    let _lock = acquire_capsule_write_lock(root)?;
    let _ = ensure_builtin_capsules_unlocked(root)?;
    let mut cap = load_capsule_unlocked(root, capsule_id)?
        .ok_or_else(|| format!("CAPSULE_NOT_FOUND:{capsule_id}"))?;
    if cap.external_sources.is_empty() {
        cap.external_sources = cap.effective_external_sources();
    }
    let before = cap.external_sources.len();
    cap.external_sources
        .retain(|s| !s.id.eq_ignore_ascii_case(target));
    if cap.external_sources.len() == before {
        return Err(format!("EXTERNAL_SOURCE_NOT_FOUND:{target}"));
    }
    cap.updated_at = next_capsule_updated_at_unlocked(root, &cap.id, Some(&cap.updated_at));
    save_capsule_unlocked(root, &cap)?;
    Ok(cap)
}

/// Toggle (or explicitly set) `enabled` on an Outer Loop external source inside a capsule.
pub fn toggle_external_source(
    root: &Path,
    capsule_id: &str,
    source_id: &str,
    enabled: Option<bool>,
) -> Result<MemoryCapsule> {
    let target = source_id.trim();
    if target.is_empty() {
        return Err("EXTERNAL_SOURCE_ID_REQUIRED".into());
    }
    let _lock = acquire_capsule_write_lock(root)?;
    let _ = ensure_builtin_capsules_unlocked(root)?;
    let mut cap = load_capsule_unlocked(root, capsule_id)?
        .ok_or_else(|| format!("CAPSULE_NOT_FOUND:{capsule_id}"))?;
    if cap.external_sources.is_empty() {
        cap.external_sources = cap.effective_external_sources();
    }
    let Some(item) = cap
        .external_sources
        .iter_mut()
        .find(|s| s.id.eq_ignore_ascii_case(target))
    else {
        return Err(format!("EXTERNAL_SOURCE_NOT_FOUND:{target}"));
    };
    item.enabled = enabled.unwrap_or(!item.enabled);
    cap.updated_at = next_capsule_updated_at_unlocked(root, &cap.id, Some(&cap.updated_at));
    save_capsule_unlocked(root, &cap)?;
    Ok(cap)
}

pub(crate) fn resolve_repo_path(
    repo: &str,
    current_workspace: Option<&Path>,
    known_workspaces: &[WorkspaceMemoryRow],
) -> Option<PathBuf> {
    let trimmed = repo.trim();
    if trimmed.is_empty() {
        return None;
    }
    let as_path = Path::new(trimmed);
    if as_path.is_absolute() && as_path.is_dir() {
        return Some(as_path.to_path_buf());
    }
    if let Some(ws) = current_workspace
        && model::project_name(ws).eq_ignore_ascii_case(trimmed)
        && ws.is_dir()
    {
        return Some(ws.to_path_buf());
    }
    if let Some(found) = known_workspaces
        .iter()
        .find(|row| row.name.eq_ignore_ascii_case(trimmed))
    {
        let p = PathBuf::from(&found.workspace);
        if p.is_dir() {
            return Some(p);
        }
    }
    for root in workspace_memory::default_scan_roots() {
        let candidate = root.join(trimmed);
        if candidate.is_dir() {
            return Some(candidate);
        }
        // Case-insensitive directory match under standard scan roots.
        if let Ok(entries) = fs::read_dir(&root) {
            for entry in entries.flatten() {
                let p = entry.path();
                if p.is_dir()
                    && p.file_name()
                        .and_then(|n| n.to_str())
                        .is_some_and(|n| n.eq_ignore_ascii_case(trimmed))
                {
                    return Some(p);
                }
            }
        }
    }
    None
}

/// Collect local `<id>.json` capsule files as `{ "<id>.json": "<content>" }` for peer sync.
pub fn collect_local_capsules(root: &Path) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    let Ok(entries) = fs::read_dir(root) else {
        return out;
    };
    let tombstones = load_capsule_tombstones_unlocked(root);
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() || path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        if let Some(name) = path.file_name().and_then(|n| n.to_str())
            && !name.starts_with('.')
            && let Ok(content) = fs::read_to_string(&path)
        {
            if !tombstones.is_empty()
                && let Ok(mut cap) = serde_json::from_str::<MemoryCapsule>(&content)
            {
                cap.id = sanitize_capsule_slug(name.trim_end_matches(".json"));
                if is_capsule_suppressed_by_tombstones(&cap, &tombstones) {
                    continue;
                }
            }
            out.insert(name.to_owned(), content);
        }
    }
    out
}

/// Record a distilled preference signal (`liked` / `disliked`) onto a capsule,
/// deduplicating case-insensitively and keeping at most `MAX_CAPSULE_PREFERENCES` items.
pub fn record_preference_signal(
    root: &Path,
    capsule_id: &str,
    liked: bool,
    signal: &str,
) -> Result<MemoryCapsule> {
    let clean = signal.split_whitespace().collect::<Vec<_>>().join(" ");
    if clean.is_empty() {
        return Err("CAPSULE_PREFERENCE_EMPTY".into());
    }
    let _lock = acquire_capsule_write_lock(root)?;
    let _ = ensure_builtin_capsules_unlocked(root)?;
    let mut capsule = load_capsule_unlocked(root, capsule_id)?
        .ok_or_else(|| format!("CAPSULE_NOT_FOUND:{capsule_id}"))?;
    let list = if liked {
        &mut capsule.preference_signals.liked
    } else {
        &mut capsule.preference_signals.disliked
    };
    push_dedup_preference(list, clean);
    capsule.updated_at =
        next_capsule_updated_at_unlocked(root, &capsule.id, Some(&capsule.updated_at));
    save_capsule_unlocked(root, &capsule)?;
    Ok(capsule)
}

fn push_dedup_preference(list: &mut Vec<String>, item: String) {
    let key = item.trim().to_ascii_lowercase();
    list.retain(|existing| existing.trim().to_ascii_lowercase() != key);
    list.insert(0, item);
    if list.len() > MAX_CAPSULE_PREFERENCES {
        list.truncate(MAX_CAPSULE_PREFERENCES);
    }
}

fn merge_preference_lists(primary: &[String], secondary: &[String]) -> Vec<String> {
    let mut merged = Vec::new();
    let mut seen = BTreeSet::new();
    for raw in primary.iter().chain(secondary.iter()) {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let key = trimmed.to_ascii_lowercase();
        if seen.insert(key) {
            merged.push(trimmed.to_owned());
            if merged.len() >= MAX_CAPSULE_PREFERENCES {
                break;
            }
        }
    }
    merged
}

fn merge_learned_skills(primary: &[CapsuleSkill], secondary: &[CapsuleSkill]) -> Vec<CapsuleSkill> {
    let mut by_id: BTreeMap<String, CapsuleSkill> = BTreeMap::new();
    for skill in primary.iter().chain(secondary.iter()) {
        let Some(norm) = normalize_skill(skill.clone()) else {
            continue;
        };
        by_id
            .entry(norm.id.clone())
            .and_modify(|existing| {
                let max_hits = existing.hits.max(norm.hits);
                let newest_used = if norm.last_used_at > existing.last_used_at {
                    norm.last_used_at.clone()
                } else {
                    existing.last_used_at.clone()
                };
                let earliest_created = if !norm.created_at.is_empty()
                    && (existing.created_at.is_empty() || norm.created_at < existing.created_at)
                {
                    norm.created_at.clone()
                } else {
                    existing.created_at.clone()
                };
                if norm.last_used_at > existing.last_used_at {
                    existing.title = norm.title.clone();
                    existing.body = norm.body.clone();
                    existing.utility_score = norm.utility_score;
                    existing.always_on = norm.always_on;
                    if !norm.paths.is_empty() {
                        existing.paths = norm.paths.clone();
                    }
                    if norm.source_hint.is_some() {
                        existing.source_hint = norm.source_hint.clone();
                    }
                } else {
                    existing.utility_score = existing.utility_score.max(norm.utility_score);
                    existing.always_on = existing.always_on || norm.always_on;
                    if existing.paths.is_empty() && !norm.paths.is_empty() {
                        existing.paths = norm.paths.clone();
                    }
                }
                existing.hits = max_hits;
                existing.last_used_at = newest_used;
                existing.created_at = earliest_created;
            })
            .or_insert(norm);
    }
    let mut merged: Vec<CapsuleSkill> = by_id.into_values().collect();
    merged.sort_by(|a, b| {
        b.always_on
            .cmp(&a.always_on)
            .then_with(|| b.utility_score.cmp(&a.utility_score))
            .then_with(|| b.hits.cmp(&a.hits))
            .then_with(|| b.last_used_at.cmp(&a.last_used_at))
            .then_with(|| a.id.cmp(&b.id))
    });
    merged.truncate(MAX_CAPSULE_SKILLS);
    merged
}

fn merge_capsule_structs(l: MemoryCapsule, r: MemoryCapsule) -> MemoryCapsule {
    let take_remote = match compare_capsule_timestamps(&r.updated_at, &l.updated_at) {
        std::cmp::Ordering::Greater => true,
        std::cmp::Ordering::Less => false,
        std::cmp::Ordering::Equal => {
            let l_json = serde_json::to_string(&l).unwrap_or_default();
            let r_json = serde_json::to_string(&r).unwrap_or_default();
            r_json > l_json
        }
    };
    let (mut winner, loser) = if take_remote {
        (r.clone(), &l)
    } else {
        (l.clone(), &r)
    };
    winner.use_count = l.use_count.max(r.use_count);
    winner.preference_signals.liked = merge_preference_lists(
        &winner.preference_signals.liked,
        &loser.preference_signals.liked,
    );
    winner.preference_signals.disliked = merge_preference_lists(
        &winner.preference_signals.disliked,
        &loser.preference_signals.disliked,
    );
    if winner.external_sources.is_empty() && !loser.external_sources.is_empty() {
        winner.external_sources = loser.external_sources.clone();
    }
    if !winner.learned_skills.is_empty() || !loser.learned_skills.is_empty() {
        winner.learned_skills = merge_learned_skills(&winner.learned_skills, &loser.learned_skills);
        winner.sync_legacy_skills_from_learned();
    }
    winner
}

/// Merge two capsule versions using `updated_at` LWW and max `use_count`.
pub fn merge_capsule_documents(local_raw: &str, remote_raw: &str) -> Option<MemoryCapsule> {
    let local = serde_json::from_str::<MemoryCapsule>(local_raw).ok();
    let remote = serde_json::from_str::<MemoryCapsule>(remote_raw).ok();
    match (local, remote) {
        (Some(l), Some(r)) => Some(merge_capsule_structs(l, r)),
        (Some(l), None) => Some(l),
        (None, Some(r)) => Some(r),
        (None, None) => None,
    }
}

pub fn is_safe_capsule_filename(name: &str) -> bool {
    if name.is_empty()
        || !name.ends_with(".json")
        || name.starts_with('.')
        || name.contains('/')
        || name.contains('\\')
        || name.contains("..")
        || name.contains('\0')
    {
        return false;
    }
    let stem = &name[..name.len() - 5];
    !stem.is_empty() && sanitize_capsule_slug(stem) == stem
}

fn acquire_capsule_sync_lock(root: &Path) -> Result<fs::File> {
    fs::create_dir_all(root).map_err(|e| format!("CAPSULE_DIR_CREATE:{e}"))?;
    let _ = fs::set_permissions(root, fs::Permissions::from_mode(0o700));
    let lock_path = root.join(".sync.lock");
    let file = fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .map_err(|e| format!("CAPSULE_LOCK_OPEN:{e}"))?;
    rustix::fs::flock(&file, rustix::fs::FlockOperation::LockExclusive)
        .map_err(|e| format!("CAPSULE_LOCK_FLOCK:{e}"))?;
    Ok(file)
}

/// Atomically merge incoming `{ "<id>.json": "<content>" }` capsule documents into `root`
/// under `<root>/.sync.lock` using `merge_capsule_documents`, returning the complete merged map.
pub fn merge_capsule_map_locked(
    root: &Path,
    incoming: &BTreeMap<String, String>,
) -> Result<BTreeMap<String, String>> {
    let (merged_map, _) =
        merge_capsule_map_with_tombstones_locked(root, incoming, &BTreeMap::new())?;
    Ok(merged_map)
}

/// Atomically merge incoming capsule documents and LWW deletion tombstones under
/// `<root>/.sync.lock`, returning `(merged_capsule_map, merged_tombstones)`.
///
/// For non-builtin capsules:
/// - If `cap.updated_at <= deleted_at`, the capsule is suppressed from the merged map and
///   physically deleted from `root` if present.
/// - If `cap.updated_at > deleted_at`, the newer capsule wins while `deleted_at` is retained in
///   `merged_tombstones` (capped at `MAX_CAPSULE_TOMBSTONES` oldest-evicted entries) as a
///   persistent lower-bound watermark so pre-deletion ledgers never flow back onto recreated capsules.
/// Builtin capsules (`origin == Builtin`) are never suppressed by tombstones.
pub fn merge_capsule_map_with_tombstones_locked(
    root: &Path,
    incoming: &BTreeMap<String, String>,
    incoming_tombstones: &BTreeMap<String, String>,
) -> Result<(BTreeMap<String, String>, BTreeMap<String, String>)> {
    let _lock = acquire_capsule_write_lock(root)?;
    let mut disk_map = collect_local_capsules(root);
    let local_tombstones = load_capsule_tombstones_unlocked(root);
    let mut merged_tombstones = local_tombstones.clone();
    for (slug, ts) in sanitize_tombstones_map(incoming_tombstones) {
        merged_tombstones
            .entry(slug)
            .and_modify(|existing| {
                if should_replace_tombstone_ts(&ts, existing) {
                    *existing = ts.clone();
                }
            })
            .or_insert(ts);
    }

    let mut all_names: BTreeSet<String> = BTreeSet::new();
    for name in disk_map.keys() {
        if is_safe_capsule_filename(name) {
            all_names.insert(name.clone());
        }
    }
    for name in incoming.keys() {
        if is_safe_capsule_filename(name) {
            all_names.insert(name.clone());
        }
    }

    let mut merged_map = BTreeMap::new();
    for name in all_names {
        let local_raw = disk_map.remove(&name).unwrap_or_default();
        let remote_raw = incoming.get(&name).map(String::as_str).unwrap_or("");
        let stem = &name[..name.len() - 5];
        let deleted_at = merged_tombstones.get(stem).map(String::as_str);

        let filter_live = |mut cap: MemoryCapsule| -> Option<MemoryCapsule> {
            cap.id = stem.to_owned();
            if cap.origin == CapsuleOrigin::Builtin || is_builtin_capsule_id(stem) {
                return Some(cap);
            }
            if let Some(tomb_ts) = deleted_at
                && is_timestamp_at_or_before(&cap.updated_at, tomb_ts)
            {
                return None;
            }
            Some(cap)
        };

        let local_cap = if local_raw.is_empty() {
            None
        } else {
            serde_json::from_str::<MemoryCapsule>(&local_raw)
                .ok()
                .and_then(&filter_live)
        };
        let remote_cap = if remote_raw.is_empty() {
            None
        } else {
            serde_json::from_str::<MemoryCapsule>(remote_raw)
                .ok()
                .and_then(&filter_live)
        };

        let merged_cap = match (local_cap, remote_cap) {
            (Some(l), Some(r)) => Some(merge_capsule_structs(l, r)),
            (Some(l), None) => Some(l),
            (None, Some(r)) => Some(r),
            (None, None) => None,
        };
        let Some(mut cap) = merged_cap else {
            continue;
        };
        cap.id = stem.to_owned();

        if cap.origin == CapsuleOrigin::Builtin || is_builtin_capsule_id(stem) {
            merged_tombstones.remove(stem);
        }

        let serialized = serde_json::to_string_pretty(&cap)
            .map(|s| format!("{s}\n"))
            .map_err(|e| format!("CAPSULE_ENCODE:{e}"))?;
        if serialized != local_raw {
            write_atomic(&root.join(&name), &serialized)?;
        }
        merged_map.insert(name, serialized);
    }

    for (tomb_slug, deleted_at) in &merged_tombstones {
        let cap_filename = format!("{tomb_slug}.json");
        let has_live = merged_map.contains_key(&cap_filename);
        if !has_live {
            let local_path = root.join(&cap_filename);
            if local_path.is_file() {
                match fs::remove_file(&local_path) {
                    Ok(()) => {}
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                    Err(e) => return Err(format!("CAPSULE_TOMBSTONE_DELETE:{e}")),
                }
            }
        }
        remove_suppressed_ledger_files_for_slug_unlocked(root, tomb_slug, deleted_at, has_live)?;
    }

    prune_excess_tombstones(&mut merged_tombstones, None);
    if merged_tombstones != local_tombstones {
        save_capsule_tombstones_unlocked(root, &merged_tombstones)?;
    }

    Ok((merged_map, merged_tombstones))
}

fn write_atomic(path: &Path, content: &str) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("CAPSULE_DIR_CREATE:{e}"))?;
        let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
    }
    let seq = ATOMIC_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = path.with_extension(format!("json.tmp.{}.{}", std::process::id(), seq));
    let write_res = (|| -> Result<()> {
        let mut file = fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&tmp)
            .map_err(|e| format!("CAPSULE_TMP_WRITE:{e}"))?;
        file.write_all(content.as_bytes())
            .map_err(|e| format!("CAPSULE_TMP_WRITE:{e}"))?;
        let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
        file.sync_all()
            .map_err(|e| format!("CAPSULE_TMP_SYNC:{e}"))?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    if let Err(err) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("CAPSULE_RENAME:{err}"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::supervisor::jev::JevResponse;

    #[test]
    fn ensure_builtin_capsules_seeds_three_presets_and_preserves_user_edits() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("capsules");

        let seeded = ensure_builtin_capsules(&root).unwrap();
        assert_eq!(seeded.len(), 3);
        assert_eq!(
            seeded.iter().map(|c| c.id.as_str()).collect::<Vec<_>>(),
            vec!["strategy-dev", "loop-dev", "infra-ops"]
        );
        assert!(root.join("strategy-dev.json").is_file());
        assert!(root.join("loop-dev.json").is_file());
        assert!(root.join("infra-ops.json").is_file());

        // User edits loop-dev on disk -> subsequent ensure_builtin_capsules must NOT overwrite.
        let mut edited = load_capsule(&root, "loop-dev").unwrap().unwrap();
        edited.routing_hint = "custom user routing hint".to_owned();
        edited.mcps.push("custom-mcp".to_owned());
        save_capsule(&root, &edited).unwrap();

        let reloaded = ensure_builtin_capsules(&root).unwrap();
        let loop_cap = reloaded.into_iter().find(|c| c.id == "loop-dev").unwrap();
        assert_eq!(loop_cap.routing_hint, "custom user routing hint");
        assert!(loop_cap.mcps.contains(&"custom-mcp".to_owned()));
    }

    #[test]
    fn resolve_handles_none_explicit_and_heuristic_hits() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("capsules");

        // 1. Bare mode ("none")
        let bare =
            resolve_capsule_for_prompt(&root, Some("none"), "任何任务", None, false).unwrap();
        assert_eq!(bare.mode, "none");
        assert!(bare.capsule.is_none());

        // 2. Explicit capsule selection bumps use_count
        let explicit =
            resolve_capsule_for_prompt(&root, Some("strategy-dev"), "check alpha", None, false)
                .unwrap();
        assert_eq!(explicit.mode, "explicit");
        let cap = explicit.capsule.unwrap();
        assert_eq!(cap.id, "strategy-dev");
        assert_eq!(cap.use_count, 1);

        // 3. Auto mode matches infra-ops from keywords
        let infra_ws = dir.path().join("orion-mkt-recorder");
        fs::create_dir_all(&infra_ws).unwrap();
        let auto_infra = resolve_capsule_for_prompt(
            &root,
            Some("auto"),
            "检查 P620 /cold 磁盘同步与 recorder 服务",
            Some(&infra_ws),
            false,
        )
        .unwrap();
        assert_eq!(auto_infra.mode, "heuristic_matched");
        assert_eq!(auto_infra.capsule.unwrap().id, "infra-ops");
    }

    #[test]
    fn auto_incubates_fresh_capsule_on_domain_or_repo_miss() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("capsules");
        let new_repo = dir.path().join("quantum-photonics-sim");
        fs::create_dir_all(&new_repo).unwrap();

        let res = resolve_capsule_for_prompt(
            &root,
            None,
            "Implement FDTD waveguide solver benchmarks",
            Some(&new_repo),
            false,
        )
        .unwrap();
        assert_eq!(res.mode, "auto_incubated");
        let cap = res.capsule.unwrap();
        assert_eq!(cap.origin, CapsuleOrigin::Auto);
        assert_eq!(cap.id, "quantum-photonics-sim");
        assert_eq!(cap.repos, vec!["quantum-photonics-sim".to_owned()]);
        assert_eq!(
            cap.memory_projects,
            vec!["quantum-photonics-sim".to_owned()]
        );
        assert_eq!(cap.use_count, 1);
        assert!(root.join("quantum-photonics-sim.json").is_file());

        // A second task in the same new repo hits the incubated capsule rather than re-incubating.
        let second = resolve_capsule_for_prompt(
            &root,
            Some("auto"),
            "Optimize FDTD grid boundary",
            Some(&new_repo),
            false,
        )
        .unwrap();
        assert_eq!(second.mode, "heuristic_matched");
        let second_cap = second.capsule.unwrap();
        assert_eq!(second_cap.id, "quantum-photonics-sim");
        assert_eq!(second_cap.use_count, 2);
    }

    #[test]
    fn jev_response_interpretation_supports_match_and_new_domain() {
        let builtins = builtin_capsules();
        let by_key: BTreeMap<String, MemoryCapsule> =
            builtins.into_iter().map(|c| (c.id.clone(), c)).collect();

        let mut answers = BTreeMap::new();
        answers.insert(
            "capsule_id".to_owned(),
            JevAnswer::Choice {
                choice: "strategy-dev".to_owned(),
                confidence: 0.91,
                probabilities: BTreeMap::new(),
            },
        );
        let resp = JevResponse {
            model: "jev-latest".to_owned(),
            answers,
            usage: None,
            elapsed_ms: 120,
        };
        match interpret_jev_capsule_response(&resp, &by_key) {
            Some(JevCapsuleChoice::Existing { capsule, .. }) => {
                assert_eq!(capsule.id, "strategy-dev");
            }
            _ => panic!("expected Existing strategy-dev"),
        }

        let mut new_answers = BTreeMap::new();
        new_answers.insert(
            "capsule_id".to_owned(),
            JevAnswer::Choice {
                choice: NEW_DOMAIN_CHOICE.to_owned(),
                confidence: 0.84,
                probabilities: BTreeMap::new(),
            },
        );
        let new_resp = JevResponse {
            model: "jev-latest".to_owned(),
            answers: new_answers,
            usage: None,
            elapsed_ms: 95,
        };
        assert!(matches!(
            interpret_jev_capsule_response(&new_resp, &by_key),
            Some(JevCapsuleChoice::NewDomain { .. })
        ));
    }

    #[test]
    fn render_capsule_block_attaches_primary_facts_and_links_secondary_repos() {
        let dir = tempfile::tempdir().unwrap();
        let orion = dir.path().join("ORION");
        let microfm = dir.path().join("orion-microfm");
        fs::create_dir_all(&orion).unwrap();
        fs::create_dir_all(&microfm).unwrap();
        fs::write(orion.join("FACTS.md"), "# ORION Facts\n- core path\n").unwrap();
        fs::write(microfm.join("FACTS.md"), "# microfm Facts\n").unwrap();

        let cap = builtin_capsules()
            .into_iter()
            .find(|c| c.id == "strategy-dev")
            .unwrap();
        let known = vec![
            WorkspaceMemoryRow {
                workspace: orion.to_string_lossy().into_owned(),
                name: "ORION".to_owned(),
                git_remote: None,
                summary: None,
                keywords: String::new(),
                use_count: 1,
                last_used_at: None,
                discovered_at: model::now(),
                updated_at: model::now(),
            },
            WorkspaceMemoryRow {
                workspace: microfm.to_string_lossy().into_owned(),
                name: "orion-microfm".to_owned(),
                git_remote: None,
                summary: None,
                keywords: String::new(),
                use_count: 1,
                last_used_at: None,
                discovered_at: model::now(),
                updated_at: model::now(),
            },
        ];

        let rendered = render_capsule_block(&cap, Some(&orion), &known, true);
        assert!(rendered.contains("[Active Memory Capsule: 策略研发]"));
        assert!(rendered.contains("FACTS.md loaded in [Live Repo Facts (FACTS.md)]"));
        assert!(rendered.contains("Linked Repo: orion-microfm ->"));
        assert!(rendered.contains("MCP Whitelist: orion-hft"));
        assert!(rendered.contains("Skill/Runbook:"));
        assert!(rendered.contains("Routing Hint:"));
    }

    #[test]
    fn preference_signals_deduplicate_cap_at_twenty_and_merge() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("capsules");

        for idx in 0..25 {
            record_preference_signal(&root, "loop-dev", true, &format!("Idea #{idx}")).unwrap();
        }
        // Re-recording an existing item case-insensitively moves it to front without duplicating.
        let cap = record_preference_signal(&root, "loop-dev", true, "idea #24").unwrap();
        assert_eq!(cap.preference_signals.liked.len(), MAX_CAPSULE_PREFERENCES);
        assert_eq!(cap.preference_signals.liked[0], "idea #24");
        assert!(cap.preference_signals.disliked.is_empty());

        record_preference_signal(&root, "loop-dev", false, "过度设计 UI").unwrap();
        let reloaded = load_capsule(&root, "loop-dev").unwrap().unwrap();
        assert_eq!(reloaded.preference_signals.disliked, vec!["过度设计 UI"]);

        let mut other = reloaded.clone();
        other.updated_at = "2099-01-01T00:00:00Z".to_owned();
        other.preference_signals.disliked = vec!["冗余卡片".to_owned(), "过度设计 UI".to_owned()];
        let merged = merge_capsule_documents(
            &serde_json::to_string(&reloaded).unwrap(),
            &serde_json::to_string(&other).unwrap(),
        )
        .unwrap();
        assert_eq!(
            merged.preference_signals.disliked,
            vec!["冗余卡片", "过度设计 UI"]
        );
    }

    #[test]
    fn upsert_delete_and_repo_facts_probing_work_end_to_end() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("capsules");
        let repo_dir = dir.path().join("alpha-sim");
        fs::create_dir_all(&repo_dir).unwrap();
        fs::write(
            repo_dir.join("FACTS.md"),
            "# Alpha Sim\n- line 2\n- line 3\n",
        )
        .unwrap();

        // 1. Upsert with empty id generates slug from name and preserves use_count on update.
        let created = upsert_capsule(
            &root,
            MemoryCapsule {
                id: String::new(),
                name: "Alpha Sim".to_owned(),
                icon: "cpu".to_owned(),
                origin: CapsuleOrigin::Auto,
                description: "Physics simulation".to_owned(),
                repos: vec![repo_dir.to_string_lossy().into_owned()],
                memory_projects: vec!["alpha-sim".to_owned()],
                mcps: vec!["loop".to_owned(), "LOOP".to_owned()],
                skills_and_runbooks: vec!["Runbook A".to_owned()],
                routing_hint: "Hydrogen".to_owned(),
                keywords: vec!["alpha".to_owned()],
                use_count: 4,
                updated_at: String::new(),
                preference_signals: CapsulePreferences::default(),
                external_sources: Vec::new(),
                learned_skills: Vec::new(),
            },
        )
        .unwrap();
        assert_eq!(created.id, "alpha-sim");
        assert_eq!(created.origin, CapsuleOrigin::Auto);
        assert_eq!(created.mcps, vec!["loop"]);
        assert_eq!(created.use_count, 4);

        // Promote Auto -> Custom and verify smaller input use_count preserves disk value.
        let mut promoted_input = created.clone();
        promoted_input.origin = CapsuleOrigin::Custom;
        promoted_input.use_count = 1;
        let promoted = upsert_capsule(&root, promoted_input).unwrap();
        assert_eq!(promoted.origin, CapsuleOrigin::Custom);
        assert_eq!(promoted.use_count, 4);

        // 2. list_capsules_page attaches repo_facts with FACTS.md line_count.
        let page = list_capsules_page(&root).unwrap();
        let alpha_json = page["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["id"] == "alpha-sim")
            .unwrap();
        let facts = alpha_json["repo_facts"].as_array().unwrap();
        assert_eq!(facts.len(), 1);
        assert_eq!(facts[0]["exists"], true);
        assert_eq!(facts[0]["line_count"], 3);
        assert!(facts[0]["updated_at"].as_str().is_some());

        // 3. Builtin deletion is protected; custom deletion removes file.
        let builtin_err = delete_capsule(&root, "loop-dev").unwrap_err();
        assert_eq!(builtin_err, "CAPSULE_BUILTIN_PROTECTED");
        assert!(root.join("loop-dev.json").is_file());

        delete_capsule(&root, "alpha-sim").unwrap();
        assert!(!root.join("alpha-sim.json").is_file());
        assert_eq!(
            delete_capsule(&root, "alpha-sim").unwrap_err(),
            "CAPSULE_NOT_FOUND"
        );
    }

    #[test]
    fn merge_capsule_map_locked_merges_lww_and_ignores_unsafe_keys() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("capsules");
        ensure_builtin_capsules(&root).unwrap();

        let local_custom = MemoryCapsule {
            id: "quant-alpha".to_owned(),
            name: "Quant Alpha".to_owned(),
            icon: "sparkles".to_owned(),
            origin: CapsuleOrigin::Custom,
            description: "Old desc".to_owned(),
            repos: vec!["ORION".to_owned()],
            memory_projects: vec!["orion".to_owned()],
            mcps: Vec::new(),
            skills_and_runbooks: Vec::new(),
            routing_hint: String::new(),
            keywords: Vec::new(),
            use_count: 5,
            updated_at: "2026-12-10T00:00:00Z".to_owned(),
            preference_signals: CapsulePreferences {
                liked: vec!["local idea".to_owned()],
                disliked: Vec::new(),
            },
            external_sources: Vec::new(),
            learned_skills: Vec::new(),
        };
        save_capsule(&root, &local_custom).unwrap();

        let mut remote_custom = local_custom.clone();
        remote_custom.description = "New desc".to_owned();
        remote_custom.use_count = 2;
        remote_custom.updated_at = "2026-12-11T00:00:00Z".to_owned();
        remote_custom.preference_signals.liked = vec!["remote idea".to_owned()];

        let mut incoming = BTreeMap::new();
        incoming.insert(
            "quant-alpha.json".to_owned(),
            serde_json::to_string(&remote_custom).unwrap(),
        );
        incoming.insert("../escape.json".to_owned(), "{}".to_owned());

        let merged = merge_capsule_map_locked(&root, &incoming).unwrap();
        assert!(!merged.contains_key("../escape.json"));
        let merged_cap: MemoryCapsule =
            serde_json::from_str(merged.get("quant-alpha.json").unwrap()).unwrap();
        assert_eq!(merged_cap.description, "New desc");
        assert_eq!(merged_cap.use_count, 5);
        assert_eq!(
            merged_cap.preference_signals.liked,
            vec!["remote idea", "local idea"]
        );
    }

    #[test]
    fn concurrent_capsule_preference_and_usage_updates_do_not_lose_writes() {
        use std::sync::{Arc, Barrier};

        let dir = tempfile::tempdir().unwrap();
        let root = Arc::new(dir.path().join("capsules"));
        ensure_builtin_capsules(&root).unwrap();

        let workers = 16usize;
        let barrier = Arc::new(Barrier::new(workers));
        let mut handles = Vec::with_capacity(workers);

        for idx in 0..8 {
            let root = Arc::clone(&root);
            let barrier = Arc::clone(&barrier);
            handles.push(std::thread::spawn(move || {
                barrier.wait();
                record_preference_signal(&root, "loop-dev", true, &format!("Liked Signal {idx}"))
                    .unwrap();
                if idx < 4 {
                    record_preference_signal(
                        &root,
                        "loop-dev",
                        false,
                        &format!("Disliked Signal {idx}"),
                    )
                    .unwrap();
                }
            }));
        }

        for _ in 0..8 {
            let root = Arc::clone(&root);
            let barrier = Arc::clone(&barrier);
            handles.push(std::thread::spawn(move || {
                barrier.wait();
                let res = resolve_capsule_for_prompt(
                    &root,
                    Some("loop-dev"),
                    "concurrent usage bump",
                    None,
                    false,
                )
                .unwrap();
                assert_eq!(res.mode, "explicit");
            }));
        }

        for h in handles {
            h.join().unwrap();
        }

        let final_cap = load_capsule(&root, "loop-dev").unwrap().unwrap();
        assert_eq!(final_cap.use_count, 8);
        assert_eq!(final_cap.preference_signals.liked.len(), 8);
        assert_eq!(final_cap.preference_signals.disliked.len(), 4);
        for idx in 0..8 {
            assert!(
                final_cap
                    .preference_signals
                    .liked
                    .contains(&format!("Liked Signal {idx}"))
            );
        }
        for idx in 0..4 {
            assert!(
                final_cap
                    .preference_signals
                    .disliked
                    .contains(&format!("Disliked Signal {idx}"))
            );
        }

        // Verify no orphan .tmp files remain after concurrent atomic writes.
        let leftover_tmps = fs::read_dir(&*root)
            .unwrap()
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().contains(".tmp."))
            .count();
        assert_eq!(leftover_tmps, 0);
    }

    #[test]
    fn skills_cap_prompt_budget_hits_decay_and_crdt_merge() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("capsules");
        ensure_builtin_capsules(&root).unwrap();

        let now = DateTime::<Utc>::from(std::time::SystemTime::now());
        let recent_ts = now.to_rfc3339_opts(SecondsFormat::Secs, true);
        let stale_ts = (now - chrono::Duration::days(SKILL_DECAY_DAYS + 5))
            .to_rfc3339_opts(SecondsFormat::Secs, true);

        // 1. Cap at MAX_CAPSULE_SKILLS (6) and enforce title/body char limits
        let mut raw_skills = Vec::new();
        for idx in 0..8 {
            raw_skills.push(CapsuleSkill {
                id: format!("skill-{idx}"),
                title: format!("技能标题 {idx} {}", "很长".repeat(30)),
                body: format!("技能正文 {idx} keyword{idx} {}", "步骤说明".repeat(50)),
                hits: idx as u64,
                created_at: recent_ts.clone(),
                last_used_at: recent_ts.clone(),
                source_hint: Some("test".to_owned()),
                ..Default::default()
            });
        }
        let updated = replace_capsule_skills(&root, "loop-dev", raw_skills).unwrap();
        assert_eq!(updated.learned_skills.len(), MAX_CAPSULE_SKILLS);
        assert_eq!(updated.skills_and_runbooks.len(), MAX_CAPSULE_SKILLS);
        for sk in &updated.learned_skills {
            assert!(sk.title.chars().count() <= MAX_SKILL_TITLE_CHARS);
            assert!(sk.body.chars().count() <= MAX_SKILL_BODY_CHARS);
        }

        // 2. Prompt selection respects Top-4 and MAX_INJECTED_SKILLS_CHARS (700), boosting keyword match
        let (rendered, selected_ids) = render_capsule_block_for_prompt(
            &updated,
            None,
            &[],
            false,
            Some("请处理 keyword0 问题"),
        );
        assert!(!selected_ids.is_empty());
        assert!(selected_ids.len() <= MAX_INJECTED_SKILLS_PER_PROMPT);
        assert_eq!(selected_ids[0], "skill-0");
        let skill_lines_chars: usize = rendered
            .lines()
            .filter(|l| l.starts_with("- Skill/Runbook:"))
            .map(|l| l.chars().count())
            .sum();
        assert!(skill_lines_chars <= MAX_INJECTED_SKILLS_CHARS + 10);

        // 3. Hit tracking bumps hits and last_used_at
        record_skill_hits(&root, "loop-dev", &["skill-0".to_owned()]).unwrap();
        let after_hit = load_capsule(&root, "loop-dev").unwrap().unwrap();
        let sk0 = after_hit
            .learned_skills
            .iter()
            .find(|s| s.id == "skill-0")
            .unwrap();
        assert_eq!(sk0.hits, 1);

        // 4. Prune stale skills (>30d & hits == 0) while keeping used or recent skills
        let prune_pool = vec![
            CapsuleSkill {
                id: "stale-zero".to_owned(),
                title: "过期未用".to_owned(),
                body: "应被自动淘汰".to_owned(),
                hits: 0,
                created_at: stale_ts.clone(),
                last_used_at: stale_ts.clone(),
                source_hint: None,
                ..Default::default()
            },
            CapsuleSkill {
                id: "stale-used".to_owned(),
                title: "老但常用".to_owned(),
                body: "有命中应保留".to_owned(),
                hits: 3,
                created_at: stale_ts.clone(),
                last_used_at: stale_ts,
                source_hint: None,
                ..Default::default()
            },
            CapsuleSkill {
                id: "fresh-zero".to_owned(),
                title: "新学未用".to_owned(),
                body: "30天内保留".to_owned(),
                hits: 0,
                created_at: recent_ts.clone(),
                last_used_at: recent_ts.clone(),
                source_hint: None,
                ..Default::default()
            },
        ];
        let (kept, pruned) = prune_stale_skills(prune_pool, now);
        assert_eq!(pruned, 1);
        assert_eq!(kept.len(), 2);
        assert!(kept.iter().all(|s| s.id != "stale-zero"));

        // 5. Delete one skill
        let after_del = delete_capsule_skill(&root, "loop-dev", "skill-1").unwrap();
        assert_eq!(after_del.learned_skills.len(), MAX_CAPSULE_SKILLS - 1);
        assert!(after_del.learned_skills.iter().all(|s| s.id != "skill-1"));

        // 6. CRDT merge takes max hits and latest body
        let mut peer_copy = after_del.clone();
        peer_copy.updated_at = "2099-01-01T00:00:00Z".to_owned();
        if let Some(s0) = peer_copy
            .learned_skills
            .iter_mut()
            .find(|s| s.id == "skill-0")
        {
            s0.hits = 9;
            s0.last_used_at = "2099-01-01T00:00:00Z".to_owned();
            s0.body = "远端升级后的精简技能正文".to_owned();
        }
        let merged = merge_capsule_documents(
            &serde_json::to_string(&after_del).unwrap(),
            &serde_json::to_string(&peer_copy).unwrap(),
        )
        .unwrap();
        let merged_s0 = merged
            .learned_skills
            .iter()
            .find(|s| s.id == "skill-0")
            .unwrap();
        assert_eq!(merged_s0.hits, 9);
        assert_eq!(merged_s0.body, "远端升级后的精简技能正文");
    }

    #[test]
    fn derive_identity_and_domain_name_strip_leading_synthetic_headers() {
        let (slug, name, _, _, keywords) = derive_auto_capsule_identity(
            "[Note]\n咖啡烘焙曲线控制：一爆后降低火力保持发展率",
            None,
        );
        assert_ne!(slug, "note");
        assert_ne!(name, "[Note]");
        assert!(!name.starts_with("[Note]"));
        assert!(!keywords.iter().any(|k| k == "note"));

        let (url_slug, url_name, _, _, _) = derive_auto_capsule_identity(
            "[URL: https://example.com/guide]\n[File: /tmp/doc.md]\nEspresso extraction ratio guide",
            None,
        );
        assert_ne!(url_slug, "url-https");
        assert!(url_slug.contains("espresso"));
        assert!(!url_name.starts_with("[URL"));
        assert!(!url_name.starts_with("[File"));

        assert_eq!(
            derive_short_domain_name("[Note]\n摄影曝光三角法则", &[], "domain-fallback"),
            "摄影曝光三角法则"
        );
        assert_eq!(
            derive_short_domain_name("[Note]", &[], "domain-fallback"),
            "domain-fallback"
        );
    }

    #[test]
    fn delete_capsule_writes_tombstone_prevents_resurrection_and_allows_newer_recreate() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("capsules");
        ensure_builtin_capsules(&root).unwrap();

        let old_cap = MemoryCapsule {
            id: "temp-domain".to_owned(),
            name: "Temp Domain".to_owned(),
            icon: "sparkles".to_owned(),
            origin: CapsuleOrigin::Auto,
            description: "Old version".to_owned(),
            repos: Vec::new(),
            memory_projects: vec!["temp-domain".to_owned()],
            mcps: Vec::new(),
            skills_and_runbooks: Vec::new(),
            routing_hint: String::new(),
            keywords: Vec::new(),
            use_count: 1,
            updated_at: "2026-12-10T00:00:00Z".to_owned(),
            preference_signals: CapsulePreferences::default(),
            external_sources: Vec::new(),
            learned_skills: Vec::new(),
        };
        save_capsule(&root, &old_cap).unwrap();
        assert!(root.join("temp-domain.json").is_file());

        // 1. Delete writes tombstone in `.tombstones.json` and does not pollute `list_capsules`.
        delete_capsule(&root, "temp-domain").unwrap();
        assert!(!root.join("temp-domain.json").is_file());
        let tombstones = load_capsule_tombstones(&root);
        let deleted_at = tombstones
            .get("temp-domain")
            .expect("tombstone should be recorded")
            .clone();
        assert!(!deleted_at.is_empty());
        assert!(
            list_capsules(&root)
                .unwrap()
                .iter()
                .all(|c| c.id != "temp-domain")
        );
        assert!(!collect_local_capsules(&root).contains_key(".tombstones.json"));

        // 2. Merging an older remote version must NOT resurrect the deleted capsule.
        let mut incoming = BTreeMap::new();
        incoming.insert(
            "temp-domain.json".to_owned(),
            serde_json::to_string(&old_cap).unwrap(),
        );
        let (merged_caps, merged_tombstones) =
            merge_capsule_map_with_tombstones_locked(&root, &incoming, &BTreeMap::new()).unwrap();
        assert!(!merged_caps.contains_key("temp-domain.json"));
        assert!(!root.join("temp-domain.json").is_file());
        assert_eq!(merged_tombstones.get("temp-domain"), Some(&deleted_at));

        // 3. Builtin capsule is never suppressed even if a remote tombstone tries to target it.
        let mut bogus_tombstones = BTreeMap::new();
        bogus_tombstones.insert("loop-dev".to_owned(), "2099-12-31T00:00:00Z".to_owned());
        let (merged_builtin, cleaned_tombstones) =
            merge_capsule_map_with_tombstones_locked(&root, &BTreeMap::new(), &bogus_tombstones)
                .unwrap();
        assert!(merged_builtin.contains_key("loop-dev.json"));
        assert!(!cleaned_tombstones.contains_key("loop-dev"));

        // 4. Explicit save with a strictly newer `updated_at` keeps the recreated capsule live
        //    while retaining `deleted_at` in `.tombstones.json` as a persistent ledger watermark.
        let mut recreated = old_cap.clone();
        recreated.description = "Recreated newer version".to_owned();
        recreated.updated_at = "2099-01-01T00:00:00Z".to_owned();
        save_capsule(&root, &recreated).unwrap();
        assert!(root.join("temp-domain.json").is_file());
        assert_eq!(
            load_capsule(&root, "temp-domain")
                .unwrap()
                .expect("recreated capsule must load")
                .description,
            "Recreated newer version"
        );
        assert!(
            list_capsules(&root)
                .unwrap()
                .iter()
                .any(|c| c.id == "temp-domain")
        );
        assert_eq!(
            load_capsule_tombstones(&root).get("temp-domain"),
            Some(&deleted_at)
        );

        // 5. Subsequent merge with a peer holding the tombstone keeps the newer capsule AND
        //    preserves the tombstone watermark in merged tombstones.
        let mut stale_remote_tombstones = BTreeMap::new();
        stale_remote_tombstones.insert("temp-domain".to_owned(), deleted_at.clone());
        let (final_caps, final_tombstones) = merge_capsule_map_with_tombstones_locked(
            &root,
            &BTreeMap::new(),
            &stale_remote_tombstones,
        )
        .unwrap();
        assert!(final_caps.contains_key("temp-domain.json"));
        assert_eq!(final_tombstones.get("temp-domain"), Some(&deleted_at));
    }

    #[test]
    fn secondary_and_unlisted_workspaces_do_not_double_inject_first_repo_facts() {
        let dir = tempfile::tempdir().unwrap();
        let hft = dir.path().join("orion-hft");
        let microfm = dir.path().join("orion-microfm");
        let sandbox = dir.path().join("sandbox");
        fs::create_dir_all(&hft).unwrap();
        fs::create_dir_all(&microfm).unwrap();
        fs::create_dir_all(&sandbox).unwrap();
        fs::write(
            hft.join("FACTS.md"),
            "# ORION-HFT Facts\n- live prod only\n",
        )
        .unwrap();
        fs::write(
            microfm.join("FACTS.md"),
            "# Orion-MicroFM Facts\n- research\n",
        )
        .unwrap();
        fs::write(sandbox.join("FACTS.md"), "# Sandbox Facts\n- isolated\n").unwrap();

        let mut cap = builtin_capsules()
            .into_iter()
            .find(|c| c.id == "strategy-dev")
            .unwrap();
        cap.repos = vec!["orion-hft".to_owned(), "orion-microfm".to_owned()];
        let known = vec![
            WorkspaceMemoryRow {
                workspace: hft.to_string_lossy().into_owned(),
                name: "orion-hft".to_owned(),
                git_remote: None,
                summary: None,
                keywords: String::new(),
                use_count: 1,
                last_used_at: None,
                discovered_at: model::now(),
                updated_at: model::now(),
            },
            WorkspaceMemoryRow {
                workspace: microfm.to_string_lossy().into_owned(),
                name: "orion-microfm".to_owned(),
                git_remote: None,
                summary: None,
                keywords: String::new(),
                use_count: 1,
                last_used_at: None,
                discovered_at: model::now(),
                updated_at: model::now(),
            },
        ];

        // 1. Secondary repo (orion-microfm at idx=1) becomes sole Primary Repo; orion-hft (idx=0) is Linked Repo.
        let microfm_rendered = render_capsule_block(&cap, Some(&microfm), &known, true);
        assert_eq!(microfm_rendered.matches("- Primary Repo:").count(), 1);
        assert!(microfm_rendered.contains("- Primary Repo: orion-microfm"));
        assert!(microfm_rendered.contains("- Linked Repo: orion-hft ->"));
        assert!(!microfm_rendered.contains("# ORION-HFT Facts"));

        // 2. Unlisted workspace with its own FACTS.md does NOT get idx=0 (orion-hft) FACTS.md injected.
        let sandbox_rendered = render_capsule_block(&cap, Some(&sandbox), &known, true);
        assert_eq!(sandbox_rendered.matches("- Primary Repo:").count(), 0);
        assert!(sandbox_rendered.contains("- Linked Repo: orion-hft ->"));
        assert!(!sandbox_rendered.contains("# ORION-HFT Facts"));

        // 3. Unlisted workspace WITHOUT FACTS.md still falls back to attaching idx=0 as Primary Repo.
        let no_facts_rendered = render_capsule_block(&cap, Some(&sandbox), &known, false);
        assert_eq!(no_facts_rendered.matches("- Primary Repo:").count(), 1);
        assert!(no_facts_rendered.contains("# ORION-HFT Facts"));
    }

    #[test]
    fn normalize_skill_preserves_240_char_runbooks_and_clips_without_dangling_backticks() {
        let complete = CapsuleSkill {
            id: "runbook".to_owned(),
            title: "实盘状态直查与对拍门禁".to_owned(),
            body: "在 P620 优先直接请求本地隧道 http://127.0.0.1:19100（orion-hft-aws-tunnel.service）或调用 ORION-HFT MCP 查询东京实盘 exporter；确需 SSH 时使用准确别名 `orion-next-core`；float32 对拍 4 ULP=3.81e-7，只读审计传 read_only: true".to_owned(),
            hits: 3,
            created_at: String::new(),
            last_used_at: String::new(),
            source_hint: None,
            ..Default::default()
        };
        let norm = normalize_skill(complete).unwrap();
        assert!(norm.body.contains("`orion-next-core`"));
        assert!(norm.body.contains("3.81e-7"));
        assert!(norm.body.contains("read_only: true"));

        let oversized = CapsuleSkill {
            id: "long-skill".to_owned(),
            title: "超长裁剪边界测试".to_owned(),
            body: format!(
                "{}；确需 SSH 时使用准确别名 `orion-next-core-very-long-alias-name` 并校验 3.81e-7",
                "前置固定检查步骤说明与参数约束细节".repeat(13)
            ),
            hits: 0,
            created_at: String::new(),
            last_used_at: String::new(),
            source_hint: None,
            ..Default::default()
        };
        let clipped = normalize_skill(oversized).unwrap();
        assert!(clipped.body.chars().count() <= MAX_SKILL_BODY_CHARS);
        assert_eq!(clipped.body.chars().filter(|&c| c == '`').count() % 2, 0);
    }

    #[test]
    fn v2_path_scoped_skills_defer_unmatched_and_ledger_renders_cleanly() {
        let dir = tempfile::tempdir().unwrap();
        let cap_root = dir.path().join("capsules");
        ensure_builtin_capsules(&cap_root).unwrap();

        let skills = vec![
            CapsuleSkill {
                id: "adr-core".to_owned(),
                title: "ADR-007 核心".to_owned(),
                body: "Rust 唯一后端状态权威".to_owned(),
                always_on: true,
                ..Default::default()
            },
            CapsuleSkill {
                id: "ui-linear".to_owned(),
                title: "Linear 极简 UI".to_owned(),
                body: "遵循 DesignTokens 零冗余副标题".to_owned(),
                paths: vec!["MonitorApp/**".to_owned()],
                ..Default::default()
            },
            CapsuleSkill {
                id: "sql-wal".to_owned(),
                title: "SQLite WAL 锁".to_owned(),
                body: "IMMEDIATE 事务与 5s busy_timeout".to_owned(),
                paths: vec!["kernel/src/engine/store.rs".to_owned()],
                ..Default::default()
            },
        ];
        let cap = replace_capsule_skills(&cap_root, "loop-dev", skills).unwrap();
        record_task_in_capsule_ledger(
            &cap_root,
            "loop-dev",
            "tsk_123456",
            "记忆胶囊 V2 渐进式披露",
            "COMPLETED",
            Some("84eaa54: routing-policy 落地"),
        )
        .unwrap();

        let backend_render = render_capsule_v2_for_prompt(
            Some(&cap_root),
            &cap,
            None,
            &[],
            true,
            "优化 kernel/src/engine/store.rs 的事务锁",
        );
        assert!(
            backend_render
                .inlined_skill_ids
                .contains(&"adr-core".to_owned())
        );
        assert!(
            backend_render
                .inlined_skill_ids
                .contains(&"sql-wal".to_owned())
        );
        assert!(
            !backend_render
                .inlined_skill_ids
                .contains(&"ui-linear".to_owned())
        );
        assert!(
            backend_render
                .deferred_skills
                .iter()
                .any(|s| s.id == "ui-linear")
        );
        assert!(backend_render.block.contains("Active Ledger:"));
        assert!(backend_render.block.contains("记忆胶囊 V2 渐进式披露"));
        let listed = list_capsules(&cap_root).unwrap();
        assert!(listed.iter().all(|c| c.id != "ledgers"));

        let (found_cap, expanded) = expand_skill_by_id(&cap_root, Some("loop-dev"), "s:ui-linear")
            .unwrap()
            .unwrap();
        assert_eq!(found_cap, "loop-dev");
        assert_eq!(expanded.id, "ui-linear");
        settle_skill_outcomes(&cap_root, "loop-dev", &["ui-linear".to_owned()], 2).unwrap();
        let reloaded = load_capsule(&cap_root, "loop-dev").unwrap().unwrap();
        let ui_sk = reloaded
            .learned_skills
            .iter()
            .find(|s| s.id == "ui-linear")
            .unwrap();
        assert_eq!(ui_sk.hits, 1);
        assert_eq!(ui_sk.utility_score, 2);
    }

    #[test]
    fn capsule_ledger_collect_and_merge_skip_invalid_exports_and_canonicalize_keys() {
        let dir = tempfile::tempdir().unwrap();
        let cap_root = dir.path().join("capsules");
        let ledgers_dir = cap_root.join("ledgers");
        fs::create_dir_all(&ledgers_dir).unwrap();

        let mk_ledger = |id: &str, goal: &str, ts: &str| {
            serde_json::to_string(&CapsuleLedger {
                capsule_id: id.to_owned(),
                active_goal: goal.to_owned(),
                verified_artifacts: vec!["capsules.rs".to_owned()],
                open_blockers: Vec::new(),
                next_step: None,
                last_task_ref: Some("tsk_test".to_owned()),
                updated_at: ts.to_owned(),
            })
            .unwrap()
        };

        // Seed stray legacy `auto.json`, `none.json`, non-canonical uppercase `Legacy-Upper.json`,
        // and canonical `loop-dev.json`.
        fs::write(
            ledgers_dir.join("auto.json"),
            mk_ledger("auto", "legacy auto", "2026-12-20T00:00:00Z"),
        )
        .unwrap();
        fs::write(
            ledgers_dir.join("none.json"),
            mk_ledger("none", "legacy none", "2026-12-20T00:00:00Z"),
        )
        .unwrap();
        fs::write(
            ledgers_dir.join("Legacy-Upper.json"),
            mk_ledger("Legacy-Upper", "legacy uppercase", "2026-12-20T00:00:00Z"),
        )
        .unwrap();
        fs::write(
            ledgers_dir.join("loop-dev.json"),
            mk_ledger("loop-dev", "canonical local", "2026-12-21T00:00:00Z"),
        )
        .unwrap();

        // 1. Export must exclude `auto.json`, `none.json`, and non-canonical `Legacy-Upper.json`.
        let exported = collect_local_capsule_ledgers(&cap_root);
        assert_eq!(
            exported.keys().cloned().collect::<Vec<_>>(),
            vec!["loop-dev.json".to_owned()]
        );

        // 2. Merging uppercase incoming filenames converges both disk files and returned keys to `<slug>.json`.
        let mut incoming = BTreeMap::new();
        incoming.insert(
            "Legacy-Upper.json".to_owned(),
            mk_ledger(
                "Legacy-Upper",
                "remote canonicalized",
                "2026-12-22T00:00:00Z",
            ),
        );
        incoming.insert(
            "Strategy-Dev.json".to_owned(),
            mk_ledger("Strategy-Dev", "remote strategy", "2026-12-23T00:00:00Z"),
        );
        let merged = merge_capsule_ledger_map_locked(&cap_root, &incoming).unwrap();
        assert_eq!(
            merged.keys().cloned().collect::<Vec<_>>(),
            vec![
                "legacy-upper.json".to_owned(),
                "loop-dev.json".to_owned(),
                "strategy-dev.json".to_owned(),
            ]
        );
        assert!(!merged.contains_key("Legacy-Upper.json"));
        assert!(!merged.contains_key("Strategy-Dev.json"));
        assert_eq!(
            load_capsule_ledger(&cap_root, "legacy-upper")
                .unwrap()
                .unwrap()
                .active_goal,
            "remote canonicalized"
        );
        assert_eq!(
            collect_local_capsule_ledgers(&cap_root)
                .keys()
                .cloned()
                .collect::<Vec<_>>(),
            vec![
                "legacy-upper.json".to_owned(),
                "loop-dev.json".to_owned(),
                "strategy-dev.json".to_owned(),
            ]
        );
    }

    #[test]
    fn delete_capsule_cleans_ledger_and_tombstone_suppresses_orphan_and_sync_resurrection() {
        let dir = tempfile::tempdir().unwrap();
        let cap_root = dir.path().join("capsules");
        ensure_builtin_capsules(&cap_root).unwrap();

        let mk_custom_capsule = |id: &str, name: &str| MemoryCapsule {
            id: id.to_owned(),
            name: name.to_owned(),
            icon: "sparkles".to_owned(),
            origin: CapsuleOrigin::Custom,
            description: format!("{name} desc"),
            repos: Vec::new(),
            memory_projects: vec![id.to_owned()],
            mcps: Vec::new(),
            skills_and_runbooks: Vec::new(),
            routing_hint: String::new(),
            keywords: Vec::new(),
            use_count: 1,
            updated_at: String::new(),
            preference_signals: CapsulePreferences::default(),
            external_sources: Vec::new(),
            learned_skills: Vec::new(),
        };

        // 1. `delete_capsule` removes both `<slug>.json` and `ledgers/<slug>.json`
        //    (including APFS / mixed-case same-directory variants).
        upsert_capsule(&cap_root, mk_custom_capsule("alpha-lab", "Alpha Lab")).unwrap();
        let old_alpha_ledger = upsert_capsule_ledger(
            &cap_root,
            CapsuleLedger {
                capsule_id: "alpha-lab".to_owned(),
                active_goal: "旧目标：删除前遗留".to_owned(),
                verified_artifacts: vec!["old_artifact.rs".to_owned()],
                open_blockers: vec!["tsk_old: 旧阻塞".to_owned()],
                next_step: Some("旧下一步".to_owned()),
                last_task_ref: Some("tsk_old".to_owned()),
                updated_at: String::new(),
            },
        )
        .unwrap();
        assert!(cap_root.join("ledgers/alpha-lab.json").is_file());
        let old_alpha_ledger_raw = serde_json::to_string(&old_alpha_ledger).unwrap();

        upsert_capsule(&cap_root, mk_custom_capsule("case-cap", "Case Cap")).unwrap();
        fs::create_dir_all(cap_root.join("ledgers")).unwrap();
        fs::write(
            cap_root.join("ledgers/Case-Cap.json"),
            serde_json::to_string(&CapsuleLedger {
                capsule_id: "case-cap".to_owned(),
                active_goal: "大小写变体台账".to_owned(),
                verified_artifacts: Vec::new(),
                open_blockers: Vec::new(),
                next_step: None,
                last_task_ref: None,
                updated_at: "2026-12-20T00:00:00Z".to_owned(),
            })
            .unwrap(),
        )
        .unwrap();
        delete_capsule(&cap_root, "case-cap").unwrap();
        assert!(!cap_root.join("case-cap.json").exists());
        assert!(!cap_root.join("ledgers/case-cap.json").exists());
        assert!(!cap_root.join("ledgers/Case-Cap.json").exists());
        assert!(
            load_capsule_ledger(&cap_root, "case-cap")
                .unwrap()
                .is_none()
        );

        delete_capsule(&cap_root, "alpha-lab").unwrap();
        assert!(!cap_root.join("alpha-lab.json").exists());
        assert!(!cap_root.join("ledgers/alpha-lab.json").exists());
        let tombstones = load_capsule_tombstones(&cap_root);
        let alpha_tombstone = tombstones
            .get("alpha-lab")
            .expect("alpha-lab tombstone must exist")
            .clone();
        assert!(
            load_capsule_ledger(&cap_root, "alpha-lab")
                .unwrap()
                .is_none()
        );
        assert!(!collect_local_capsule_ledgers(&cap_root).contains_key("alpha-lab.json"));

        // 2. If a pre-upgrade orphan `ledgers/alpha-lab.json` remains on disk or arrives via
        //    cross-host sync (`remote_ledger.updated_at <= tombstone_ts`), `.tombstones.json`
        //    suppresses `load_capsule_ledger` & `collect_local_capsule_ledgers`, and
        //    `merge_capsule_ledger_map_locked` silently ignores remote & purges local orphan.
        fs::write(
            cap_root.join("ledgers/alpha-lab.json"),
            &old_alpha_ledger_raw,
        )
        .unwrap();
        assert!(
            load_capsule_ledger(&cap_root, "alpha-lab")
                .unwrap()
                .is_none()
        );
        assert!(!collect_local_capsule_ledgers(&cap_root).contains_key("alpha-lab.json"));

        let mut remote_incoming = BTreeMap::new();
        remote_incoming.insert("alpha-lab.json".to_owned(), old_alpha_ledger_raw.clone());
        remote_incoming.insert("Alpha-Lab.json".to_owned(), old_alpha_ledger_raw.clone());
        remote_incoming.insert(
            "loop-dev.json".to_owned(),
            serde_json::to_string(&CapsuleLedger {
                capsule_id: "loop-dev".to_owned(),
                active_goal: "主线任务".to_owned(),
                verified_artifacts: Vec::new(),
                open_blockers: Vec::new(),
                next_step: None,
                last_task_ref: None,
                updated_at: "2026-12-24T00:00:00Z".to_owned(),
            })
            .unwrap(),
        );
        let merged = merge_capsule_ledger_map_locked(&cap_root, &remote_incoming).unwrap();
        assert!(!merged.contains_key("alpha-lab.json"));
        assert!(!merged.contains_key("Alpha-Lab.json"));
        assert!(merged.contains_key("loop-dev.json"));
        assert!(!cap_root.join("ledgers/alpha-lab.json").exists());
        assert!(
            load_capsule_ledger(&cap_root, "alpha-lab")
                .unwrap()
                .is_none()
        );

        // 3. Recreating a same-name capsule never resurrects old `active_goal` / `open_blockers`:
        //    (a) Even if an old orphan file (`updated_at <= tombstone_ts`) sat on disk before recreate:
        fs::write(
            cap_root.join("ledgers/alpha-lab.json"),
            &old_alpha_ledger_raw,
        )
        .unwrap();
        let recreated_alpha =
            upsert_capsule(&cap_root, mk_custom_capsule("alpha-lab", "Alpha Recreated")).unwrap();
        assert_eq!(recreated_alpha.id, "alpha-lab");
        assert!(
            load_capsule_ledger(&cap_root, "alpha-lab")
                .unwrap()
                .is_none()
        );

        //    (b) Even when `<slug>.json` coexists with `.tombstones.json` (`tombstone_ts`),
        //        any ledger with `updated_at <= tombstone_ts` stays suppressed while a fresh
        //        post-recreate ledger (`updated_at > tombstone_ts`) works normally.
        let mut pinned_tombstones = load_capsule_tombstones(&cap_root);
        pinned_tombstones.insert("alpha-lab".to_owned(), alpha_tombstone.clone());
        save_capsule_tombstones_unlocked(&cap_root, &pinned_tombstones).unwrap();
        fs::write(
            cap_root.join("ledgers/alpha-lab.json"),
            &old_alpha_ledger_raw,
        )
        .unwrap();
        assert!(
            load_capsule_ledger(&cap_root, "alpha-lab")
                .unwrap()
                .is_none()
        );
        assert!(!collect_local_capsule_ledgers(&cap_root).contains_key("alpha-lab.json"));

        let fresh_ledger = upsert_capsule_ledger(
            &cap_root,
            CapsuleLedger {
                capsule_id: "alpha-lab".to_owned(),
                active_goal: "新目标：重建后全新台账".to_owned(),
                verified_artifacts: vec!["new_artifact.rs".to_owned()],
                open_blockers: Vec::new(),
                next_step: Some("跑通 check.sh".to_owned()),
                last_task_ref: Some("tsk_new".to_owned()),
                updated_at: String::new(),
            },
        )
        .unwrap();
        assert!(!is_timestamp_at_or_before(
            &fresh_ledger.updated_at,
            &alpha_tombstone
        ));
        let loaded_fresh = load_capsule_ledger(&cap_root, "alpha-lab")
            .unwrap()
            .expect("post-recreate ledger with updated_at > tombstone_ts must load");
        assert_eq!(loaded_fresh.active_goal, "新目标：重建后全新台账");
        assert!(loaded_fresh.open_blockers.is_empty());
        assert!(collect_local_capsule_ledgers(&cap_root).contains_key("alpha-lab.json"));

        // Stale remote sync (`updated_at <= tombstone_ts`) must NOT overwrite or drop the fresh ledger.
        let mut stale_sync = BTreeMap::new();
        stale_sync.insert("alpha-lab.json".to_owned(), old_alpha_ledger_raw);
        let merged_after_recreate =
            merge_capsule_ledger_map_locked(&cap_root, &stale_sync).unwrap();
        assert!(merged_after_recreate.contains_key("alpha-lab.json"));
        assert_eq!(
            load_capsule_ledger(&cap_root, "alpha-lab")
                .unwrap()
                .unwrap()
                .active_goal,
            "新目标：重建后全新台账"
        );
    }

    #[test]
    fn delete_and_immediate_recreate_before_sync_blocks_hub_stale_ledger_backflow() {
        let dir = tempfile::tempdir().unwrap();
        let node_a = dir.path().join("node_a/capsules");
        let hub_b = dir.path().join("hub_b/capsules");
        ensure_builtin_capsules(&node_a).unwrap();
        ensure_builtin_capsules(&hub_b).unwrap();

        let mk_capsule = |desc: &str| MemoryCapsule {
            id: "quant-x".to_owned(),
            name: "Quant X".to_owned(),
            icon: "sparkles".to_owned(),
            origin: CapsuleOrigin::Custom,
            description: desc.to_owned(),
            repos: Vec::new(),
            memory_projects: vec!["quant-x".to_owned()],
            mcps: Vec::new(),
            skills_and_runbooks: Vec::new(),
            routing_hint: String::new(),
            keywords: Vec::new(),
            use_count: 1,
            updated_at: String::new(),
            preference_signals: CapsulePreferences::default(),
            external_sources: Vec::new(),
            learned_skills: Vec::new(),
        };

        // Seed initial capsule X and ledger (T0) identically onto Node A (`imac`) and Hub B (`p620`).
        let mut initial_cap = mk_capsule("T0 pre-delete capsule");
        initial_cap.use_count = 42;
        initial_cap.preference_signals.liked = vec!["stale pre-delete pref".to_owned()];
        initial_cap.updated_at = "2026-12-20T00:00:00.000Z".to_owned();
        save_capsule(&node_a, &initial_cap).unwrap();
        save_capsule(&hub_b, &initial_cap).unwrap();

        let stale_ledger = CapsuleLedger {
            capsule_id: "quant-x".to_owned(),
            active_goal: "旧 active_goal：T0 删除前遗留目标".to_owned(),
            verified_artifacts: vec!["old_t0.rs".to_owned()],
            open_blockers: vec!["tsk_t0: 旧阻塞".to_owned()],
            next_step: Some("旧下一步".to_owned()),
            last_task_ref: Some("tsk_t0".to_owned()),
            updated_at: "2026-12-20T00:05:00.000Z".to_owned(),
        };
        let stale_ledger_json = serde_json::to_string_pretty(&stale_ledger).unwrap();
        fs::create_dir_all(node_a.join("ledgers")).unwrap();
        fs::create_dir_all(hub_b.join("ledgers")).unwrap();
        fs::write(node_a.join("ledgers/quant-x.json"), &stale_ledger_json).unwrap();
        fs::write(hub_b.join("ledgers/quant-x.json"), &stale_ledger_json).unwrap();

        // Node A deletes X (recording tombstone T1 > T0) and IMMEDIATELY recreates X (T2 > T1)
        // offline BEFORE any sync with Hub B has occurred.
        delete_capsule(&node_a, "quant-x").unwrap();
        let t1 = load_capsule_tombstones(&node_a)
            .get("quant-x")
            .expect("tombstone T1 must exist after delete")
            .clone();
        assert!(!is_timestamp_at_or_before(&t1, &stale_ledger.updated_at));

        let recreated_on_a = upsert_capsule(&node_a, mk_capsule("T2 freshly recreated")).unwrap();
        assert!(!is_timestamp_at_or_before(&recreated_on_a.updated_at, &t1));
        assert_eq!(
            load_capsule_tombstones(&node_a).get("quant-x"),
            Some(&t1),
            "recreating capsule must retain T1 tombstone watermark"
        );
        assert!(load_capsule_ledger(&node_a, "quant-x").unwrap().is_none());

        // Even if Hub B's raw pre-sync ledger snapshot (T0 < T1) arrives at Node A first,
        // Node A's retained T1 watermark suppresses T0 rather than accepting `None => true`.
        let hub_b_pre_sync_ledgers = collect_local_capsule_ledgers(&hub_b);
        assert!(hub_b_pre_sync_ledgers.contains_key("quant-x.json"));
        let early_ledger_merge_on_a =
            merge_capsule_ledger_map_locked(&node_a, &hub_b_pre_sync_ledgers).unwrap();
        assert!(!early_ledger_merge_on_a.contains_key("quant-x.json"));
        assert!(load_capsule_ledger(&node_a, "quant-x").unwrap().is_none());

        // Execute full bidirectional capsule + tombstone + ledger sync between Node A and Hub B.
        let a_caps = collect_local_capsules(&node_a);
        let a_tombs = load_capsule_tombstones(&node_a);
        let a_ledgers = collect_local_capsule_ledgers(&node_a);
        assert!(a_caps.contains_key("quant-x.json"));
        assert_eq!(a_tombs.get("quant-x"), Some(&t1));
        assert!(!a_ledgers.contains_key("quant-x.json"));

        let (hub_merged_caps, hub_merged_tombs) =
            merge_capsule_map_with_tombstones_locked(&hub_b, &a_caps, &a_tombs).unwrap();
        let hub_merged_ledgers = merge_capsule_ledger_map_locked(&hub_b, &a_ledgers).unwrap();

        let (a_final_caps, a_final_tombs) =
            merge_capsule_map_with_tombstones_locked(&node_a, &hub_merged_caps, &hub_merged_tombs)
                .unwrap();
        let a_final_ledgers =
            merge_capsule_ledger_map_locked(&node_a, &hub_merged_ledgers).unwrap();

        // Verify Hub B's stale T0 ledger was suppressed & purged on Hub B and NEVER flowed back to Node A.
        assert!(!hub_merged_ledgers.contains_key("quant-x.json"));
        assert!(!a_final_ledgers.contains_key("quant-x.json"));
        assert!(!hub_b.join("ledgers/quant-x.json").exists());
        assert!(!node_a.join("ledgers/quant-x.json").exists());
        assert!(load_capsule_ledger(&hub_b, "quant-x").unwrap().is_none());
        assert!(load_capsule_ledger(&node_a, "quant-x").unwrap().is_none());
        assert_eq!(hub_merged_tombs.get("quant-x"), Some(&t1));
        assert_eq!(a_final_tombs.get("quant-x"), Some(&t1));
        assert!(a_final_caps.contains_key("quant-x.json"));

        // Verify pre-deletion capsule attributes (old use_count=42 / liked preferences) did not leak into T2.
        let hub_recreated = load_capsule(&hub_b, "quant-x").unwrap().unwrap();
        assert_eq!(hub_recreated.description, "T2 freshly recreated");
        assert_eq!(hub_recreated.use_count, 1);
        assert!(hub_recreated.preference_signals.liked.is_empty());
    }

    #[test]
    fn future_tombstone_clock_skew_preserves_recreated_capsule_and_ledger_across_sync() {
        let dir = tempfile::tempdir().unwrap();
        let node_a = dir.path().join("node_a/capsules");
        let hub_b = dir.path().join("hub_b/capsules");
        ensure_builtin_capsules(&node_a).unwrap();
        ensure_builtin_capsules(&hub_b).unwrap();

        // 1. If a capsule/ledger from a fast-clock peer has future `updated_at > Utc::now()`,
        //    `delete_capsule` advances `deleted_at` strictly beyond both `existing.updated_at`
        //    and `ledger.updated_at` so remote copies cannot resurrect.
        let future_existing = MemoryCapsule {
            id: "skew-cap".to_owned(),
            name: "Skew Cap".to_owned(),
            icon: "sparkles".to_owned(),
            origin: CapsuleOrigin::Custom,
            description: "Future peer copy".to_owned(),
            repos: Vec::new(),
            memory_projects: vec!["skew-cap".to_owned()],
            mcps: Vec::new(),
            skills_and_runbooks: Vec::new(),
            routing_hint: String::new(),
            keywords: Vec::new(),
            use_count: 1,
            updated_at: "2099-05-01T00:00:00.000Z".to_owned(),
            preference_signals: CapsulePreferences::default(),
            external_sources: Vec::new(),
            learned_skills: Vec::new(),
        };
        save_capsule(&node_a, &future_existing).unwrap();
        save_capsule(&hub_b, &future_existing).unwrap();
        fs::create_dir_all(node_a.join("ledgers")).unwrap();
        fs::write(
            node_a.join("ledgers/skew-cap.json"),
            serde_json::to_string(&CapsuleLedger {
                capsule_id: "skew-cap".to_owned(),
                active_goal: "远端快时钟旧台账".to_owned(),
                verified_artifacts: Vec::new(),
                open_blockers: Vec::new(),
                next_step: None,
                last_task_ref: None,
                updated_at: "2099-05-01T00:00:00.500Z".to_owned(),
            })
            .unwrap(),
        )
        .unwrap();

        delete_capsule(&node_a, "skew-cap").unwrap();
        let del_ts = load_capsule_tombstones(&node_a)
            .get("skew-cap")
            .expect("tombstone must exist")
            .clone();
        assert!(!is_timestamp_at_or_before(
            &del_ts,
            "2099-05-01T00:00:00.500Z"
        ));
        let (post_del_hub_caps, _) = merge_capsule_map_with_tombstones_locked(
            &hub_b,
            &collect_local_capsules(&node_a),
            &load_capsule_tombstones(&node_a),
        )
        .unwrap();
        assert!(!post_del_hub_caps.contains_key("skew-cap.json"));
        assert!(load_capsule(&hub_b, "skew-cap").unwrap().is_none());

        // 2. Seed an even further-future tombstone (`tombstone_ts > Utc::now()`) on both nodes,
        //    then recreate `skew-cap` and write a new ledger on Node A.
        let future_tombstone = "2099-10-01T12:00:00.000Z".to_owned();
        let mut seeded_tombs = BTreeMap::new();
        seeded_tombs.insert("skew-cap".to_owned(), future_tombstone.clone());
        save_capsule_tombstones_unlocked(&node_a, &seeded_tombs).unwrap();
        save_capsule_tombstones_unlocked(&hub_b, &seeded_tombs).unwrap();

        let recreated = upsert_capsule(
            &node_a,
            MemoryCapsule {
                id: "skew-cap".to_owned(),
                name: "Skew Cap Recreated".to_owned(),
                icon: "sparkles".to_owned(),
                origin: CapsuleOrigin::Custom,
                description: "Recreated under clock skew".to_owned(),
                repos: Vec::new(),
                memory_projects: vec!["skew-cap".to_owned()],
                mcps: Vec::new(),
                skills_and_runbooks: Vec::new(),
                routing_hint: String::new(),
                keywords: Vec::new(),
                use_count: 1,
                updated_at: String::new(),
                preference_signals: CapsulePreferences::default(),
                external_sources: Vec::new(),
                learned_skills: Vec::new(),
            },
        )
        .unwrap();
        assert!(DateTime::parse_from_rfc3339(&recreated.updated_at).is_ok());
        assert!(!is_timestamp_at_or_before(
            &recreated.updated_at,
            &future_tombstone
        ));

        let fresh_ledger = upsert_capsule_ledger(
            &node_a,
            CapsuleLedger {
                capsule_id: "skew-cap".to_owned(),
                active_goal: "时钟回拨/偏斜下新建的有效台账".to_owned(),
                verified_artifacts: vec!["capsules.rs".to_owned()],
                open_blockers: Vec::new(),
                next_step: Some("跨节点同步保留".to_owned()),
                last_task_ref: Some("tsk_skew_ok".to_owned()),
                updated_at: String::new(),
            },
        )
        .unwrap();
        assert!(DateTime::parse_from_rfc3339(&fresh_ledger.updated_at).is_ok());
        assert!(!is_timestamp_at_or_before(
            &fresh_ledger.updated_at,
            &future_tombstone
        ));
        assert_eq!(
            load_capsule_ledger(&node_a, "skew-cap")
                .unwrap()
                .expect("fresh ledger must not be suppressed by older future tombstone")
                .active_goal,
            "时钟回拨/偏斜下新建的有效台账"
        );

        // Bidirectional sync with Hub B (still holding `future_tombstone`) must preserve both
        // the recreated capsule and its fresh ledger on both nodes.
        let (hub_caps, hub_tombs) = merge_capsule_map_with_tombstones_locked(
            &hub_b,
            &collect_local_capsules(&node_a),
            &load_capsule_tombstones(&node_a),
        )
        .unwrap();
        let hub_ledgers =
            merge_capsule_ledger_map_locked(&hub_b, &collect_local_capsule_ledgers(&node_a))
                .unwrap();
        let (a_caps, _) =
            merge_capsule_map_with_tombstones_locked(&node_a, &hub_caps, &hub_tombs).unwrap();
        let a_ledgers = merge_capsule_ledger_map_locked(&node_a, &hub_ledgers).unwrap();

        assert!(a_caps.contains_key("skew-cap.json"));
        assert!(a_ledgers.contains_key("skew-cap.json"));
        assert_eq!(
            load_capsule(&node_a, "skew-cap")
                .unwrap()
                .expect("Node A capsule must survive sync")
                .description,
            "Recreated under clock skew"
        );
        assert_eq!(
            load_capsule(&hub_b, "skew-cap")
                .unwrap()
                .expect("Hub B must receive recreated capsule")
                .description,
            "Recreated under clock skew"
        );
        assert_eq!(
            load_capsule_ledger(&node_a, "skew-cap")
                .unwrap()
                .expect("Node A fresh ledger must survive sync")
                .active_goal,
            "时钟回拨/偏斜下新建的有效台账"
        );
        assert_eq!(
            load_capsule_ledger(&hub_b, "skew-cap")
                .unwrap()
                .expect("Hub B must receive fresh ledger")
                .active_goal,
            "时钟回拨/偏斜下新建的有效台账"
        );

        // Non-RFC3339 lexicographical floor fallback & >256 tombstone oldest-eviction bound.
        for non_rfc_floor in ["2099-11-01", "2099-11-01 08:30:00", "2099-99-99"] {
            let advanced = monotonic_now_after(Some(non_rfc_floor));
            assert!(
                DateTime::parse_from_rfc3339(&advanced).is_ok(),
                "expected valid RFC3339 for floor {non_rfc_floor}, got {advanced}"
            );
            assert!(advanced.as_str() > non_rfc_floor);
        }
        let mut many_tombs = BTreeMap::new();
        for idx in 0..(MAX_CAPSULE_TOMBSTONES + 10) {
            many_tombs.insert(
                format!("cap-{idx:04}"),
                format!("2026-01-01T00:{:02}:{:02}.000Z", idx / 60, idx % 60),
            );
        }
        let bounded = sanitize_tombstones_map(&many_tombs);
        assert_eq!(bounded.len(), MAX_CAPSULE_TOMBSTONES);
        assert!(!bounded.contains_key("cap-0000"));
        assert!(!bounded.contains_key("cap-0009"));
        assert!(bounded.contains_key("cap-0010"));
        assert!(bounded.contains_key(&format!("cap-{:04}", MAX_CAPSULE_TOMBSTONES + 9)));
    }
}
