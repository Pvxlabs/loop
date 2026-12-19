# LOOP Live Repository Facts

## Core Modules & Entry Points
- `kernel/` (`loop-decision-kernel`, Rust 2024): backend authority, SQLite WAL, task/campaign engine, MCP, supervisor, bins (`loop-engine`, `loop-mcp`, `loop-supervisor`, `loop-job`, `loop-ask`, `loop-admin`, `loop-source-audit`).
- `kernel/src/engine/`: `store.rs`, `scheduler.rs`, `routing_policy.rs`, `tmux_runner.rs`/`pi_session.rs`, `mcp_surface.rs`/`exec_socket.rs` (31-tool MCP incl. `loop_memory_expand`, firewall, `engine-exec.sock`), `federation.rs` (`p620`/`imac`/`air`), `http.rs`/`projection.rs`, `memory.rs`/`capsules.rs` (V2 progressive memory, path-scoped skills, `CapsuleLedger`), `cruise.rs` (Cruise 2.0 multi-lane), `campaigns.rs`, `jobs.rs`/`experiments.rs`/`job_watcher.rs`, `dataprep.rs`, `repo_steward.rs` (`/cold` archive, worktrees, `FACTS.md` sync).
- `kernel/src/engine/supervisor/`: System 1 JEV (`jev.rs`, `router.rs`), System 2 DeepSeek (`opencode_go.rs`), `usage.rs`.
- `MonitorApp/`: macOS SwiftUI (`Sources/Loop/` — observer, composer, Memory V2, Cruise 2.0, Flywheel, Experiment Card), iOS (`LoopRemoteApp/`), shared kit (`LoopRemoteKit/`).
- `native/opaque_pairing/` (`loop-opaque-core`); `architecture/source-policy.json` (`loop-source-audit`); `loop/mcp/engine-registry.json`.

## Environment & Data Paths
- Topology: `imac` (`/Users/tinzleung/github/loop`) sole dev host; `p620` (`/home/pvxlabs/dev/loop`, `/work/dev/loop`) Hub & Linux target; `air` consumer-only.
- P620 cache: `/work/cache/loop-engine-target` via `.cargo/config.toml` (no `kernel/target`).
- Local state: `~/.local/share/loop/{engine.sqlite3,engine-exec.sock,routing-policy.json,memory/,capsules/}` (LWW markdown + `__capsule_ledger__` sync via `p620`).
- Archive: `/cold/loop-worktree-archive/<project>/<YYYY-MM-DD>/` (P620); macOS `~/.local/share/loop/worktree-archive-staging/` (`rsync`).
- Binaries & secrets: `$HOME/.local/bin/` (`loop-mcp`, `loop-engine`, `loop-supervisor`, `loop-job`, `loop-exp -> loop-job`); `~/.config/loop/supervisor.env` (`TYPESAFE_API_KEY`, `OPENCODE_GO_API_KEY`).
- Session env: `LOOP_CAPSULE_ID` (e.g. `loop-dev`); `LOOP_READONLY=1` marks read-only capsules.

## Current Version & Runtime State
- Branch & schema: single `main` branch (`imac`, `origin`, `p620`); schema `engine-2` (SQLite WAL, `auto_vacuum = INCREMENTAL`).
- Prompt pipeline (Memory Capsule V2): `[Active Memory Capsule]` (identity + path-scoped skills `<=460` chars + `CapsuleLedger` handoff) -> `[Live Repo Facts (FACTS.md)]` -> `[Loop Memory Index]` (`<=900` chars L1 `m:<id>`/`s:<id>` pointers + inlined `[FALSIFIED]` guardrails; L2 via `loop_memory_expand`) -> `[Loop Runtime Capabilities]` -> `[User Task]` (`routing-policy.json` control-plane firewall replaces Global Iron Rules).
- Post-task hooks (`Store::finish`): `campaigns` -> `repo_steward` -> `settle_memory_and_capsule_ledger` (bi-temporal utility feedback + `CapsuleLedger`) -> `memory::spawn_background_distill`.
- Read-only tools (`LOOP_READONLY=1`): `read`, `bash`, `codemode` (+ `mcp__radius`), `inspect_artifact`, `loop_memory_expand` (no `write`/`edit`).

## Key Decisions & Conclusions
- Rust (`#![forbid(unsafe_code)]`) is sole backend; Swift is UI only; Shell is thin glue; zero Python (ADR-007).
- Dual-lock read-only (`LOOP_READONLY=1` + tool firewall) blocks mutating shell/git commands at engine/MCP boundary with zero `write`/`edit` tools.
- Non-empty non-main worktrees and completed `loop-auto/*` branches are archived under `/cold` before merge or removal.
