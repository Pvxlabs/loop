# LOOP Live Repository Facts

## Core Modules & Entry Points
- `kernel/` (`loop-decision-kernel`, Rust 2024): backend authority, SQLite WAL, task/campaign engine, MCP, supervisor, bins (`loop-engine`, `loop-mcp`, `loop-supervisor`, `loop-job`, `loop-ask`, `loop-admin`, `loop-source-audit`).
- `kernel/src/engine/`: `store.rs`, `scheduler.rs`, `tmux_runner.rs`/`pi_session.rs`, `mcp_surface.rs`/`exec_socket.rs` (30-tool MCP, firewall, `engine-exec.sock`), `federation.rs` (`p620`/`imac`/`air`), `http.rs`/`projection.rs`, `memory.rs`/`capsules.rs` (LWW memory, skills), `cruise.rs`, `campaigns.rs`, `jobs.rs`/`experiments.rs`/`job_watcher.rs`, `dataprep.rs`, `repo_steward.rs` (`/cold` archive, worktrees, `FACTS.md` sync).
- `kernel/src/engine/supervisor/`: System 1 JEV (`jev.rs`, `router.rs`), System 2 DeepSeek (`opencode_go.rs`), `usage.rs`.
- `MonitorApp/`: macOS SwiftUI (`Sources/Loop/` — observer, composer, Cruise, Flywheel, Experiment Card), iOS (`LoopRemoteApp/`), shared kit (`LoopRemoteKit/`).
- `native/opaque_pairing/` (`loop-opaque-core`); `architecture/source-policy.json` (`loop-source-audit`); `loop/mcp/engine-registry.json`.

## Environment & Data Paths
- Topology: `imac` (`/Users/tinzleung/github/loop`) sole dev host; `p620` (`/home/pvxlabs/dev/loop`, `/work/dev/loop`) Hub & Linux target; `air` consumer-only.
- P620 cache: `/work/cache/loop-engine-target` via `.cargo/config.toml` (no `kernel/target`).
- Local state: `~/.local/share/loop/{engine.sqlite3,engine-exec.sock,memory/}` (LWW sync via `p620`).
- Archive: `/cold/loop-worktree-archive/<project>/<YYYY-MM-DD>/` (P620); macOS `~/.local/share/loop/worktree-archive-staging/` (`rsync`).
- Binaries & secrets: `$HOME/.local/bin/` (`loop-mcp`, `loop-engine`, `loop-supervisor`, `loop-job`, `loop-exp -> loop-job`); `~/.config/loop/supervisor.env` (`TYPESAFE_API_KEY`, `OPENCODE_GO_API_KEY`).
- Session env: `LOOP_CAPSULE_ID` (e.g. `loop-dev`); `LOOP_READONLY=1` marks read-only capsules.

## Current Version & Runtime State
- Branch & schema: single `main` branch (`imac`, `origin`, `p620`); schema `engine-2` (SQLite WAL, `auto_vacuum = INCREMENTAL`).
- Prompt pipeline: `[Loop Global Iron Rules]` -> `[Loop Shared Memory]` -> `[Active Memory Capsule]` -> `[Live Repo Facts (FACTS.md)]` -> `[Loop Runtime Capabilities]` -> `[User Task]`.
- Post-task hooks (`Store::finish`): `campaigns` -> `repo_steward` -> `memory::spawn_background_distill`.
- Read-only tools (`LOOP_READONLY=1`): `read`, `bash`, `codemode` (+ `mcp__radius`), `inspect_artifact` (no `write`/`edit`).

## Key Decisions & Conclusions
- Rust (`#![forbid(unsafe_code)]`) is sole backend; Swift is UI only; Shell is thin glue; zero Python (ADR-007).
- Dual-lock read-only (`LOOP_READONLY=1` + tool firewall) blocks mutating shell/git commands at engine/MCP boundary with zero `write`/`edit` tools.
- Non-empty non-main worktrees and completed `loop-auto/*` branches are archived under `/cold` before merge or removal.
