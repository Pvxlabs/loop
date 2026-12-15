# 统一单进程任务引擎 V1（M0）

用途：P620 用户态单进程多路并行任务引擎的现状、契约与操作入口。
适用范围：`kernel/src/engine/`、`loop-engine`、`loop-mcp` 与新 `loop/mcp/engine-registry.json`。
状态：CURRENT（M0 垂直切片）。验证：`cargo test --test engine_*`、`loop-engine` 冒烟流程。

## 1. 边界

一个用户态进程同时承担：

- **调度器**：SQLite 队列、最多 4 个并行任务、同 workspace 互斥、批量启动阶梯错峰；
- **执行器**：复用 `ClaudeStreamAdapter` / `GeminiCliAdapter` 驱动 `claude-go` 与 `agy`；
- **只读投影**：复用 `observer_http` 的 Bearer 鉴权与 GET-only 路由，供 MonitorApp 直接连接。

旧 `authority` / `centre` / `tunnel` / `mDNS` 模块在 M0 仍编译但不可达（回滚安全）；
M1 再物理删除。`loop-runtime` 等旧二进制不属于本引擎的启动路径。

## 2. 存储

路径：`~/.local/share/loop/engine.sqlite3`（`XDG_DATA_HOME` 可用；目录 0700、文件 0600）。

WAL + `synchronous=NORMAL` + `busy_timeout=5000`。表：

| 表 | 作用 |
| --- | --- |
| `meta` | `schema_version = engine-2` |
| `tasks` | 任务、父任务、原始/生效 prompt、状态、stage、队列原因、结果、`pending_question` |
| `executions` | 每次尝试的 provider、opaque handle、代际、起止 |
| `events` | 自增 `seq` 游标、kind、correlation、有界 payload（>64 KiB 存摘要） |

写者纪律：引擎是状态机唯一写者；`loop-mcp` 只做入队与取消请求两条短事务。

## 3. 调度语义

- 全局并发上限 `4`（`LOOP_ENGINE_MAX_CONCURRENT`，1..16）。
- 同一 `workspace`（canonicalize 后）只允许 1 个 RUNNING；其余 `queue_reason=WORKSPACE_BUSY`。
- 一轮选中 ≥2 个任务时，第 i 个延迟 `i × 1500ms + rand(0..300ms)`（`LOOP_ENGINE_JITTER_MS`）。
- **不自动重试**：失败即 `FAILED` + `retry_required=1`；重新执行需新提交任务。
- 取消：QUEUED 直接 `CANCELLED`；RUNNING 调用 adapter `interrupt`，claude 等终态 `result`，
  agy 以子进程 EOF 为取消证据；10 秒未确认则强制关闭。
- 崩溃恢复：启动时把遗留 RUNNING/STARTING 标为 `FAILED`（`ENGINE_RESTARTED`）并写
  `engine.recovered` 事件。

## 3.5 tmux 原生执行（方案 B 第二期）

- `claude`、`agy` 与 `pi` 都默认 `execution_mode=tmux`：提交时预创建
  `loop-<12 hex>`（或 `loop-<tmux_tag>`）占位会话，`loop_submit_task` 返回
  `attach_command` / `attach_new_command` / `attach_ready`。显式
  `execution_mode=stdio` 保留旧 headless adapter 作为回滚通道。
- 调度器 claim 后用 `respawn-pane -k` 启动 provider：
  - `claude`（裸 `claude` 才补 `--permission-mode`）通过 `--session-id` 跟踪
    `~/.claude/projects/*/<uuid>.jsonl`，`stop_reason=end_turn` 即完成；
  - `agy` 通过 `--settings` 会话级预信任当前 workspace（不写用户全局配置）
    并加 `--dangerously-skip-permissions`，以 `SessionStart`/`Stop` hook 判定
    开始与结束；`Stop` 的 `transcript_full.jsonl` 中最后一条非空
    `PLANNER_RESPONSE.content` 作为结果文本，不可读时回退 `capture-pane` 并
    标记 `source=screen`。
  - `pi`（pi.dev CLI）加 `--approve` 预信任 workspace，使用引擎自有
    `--session-dir ~/.local/share/loop/pi-sessions`（`LOOP_ENGINE_PI_SESSION_DIR`
    可覆盖）与 Loop 生成的 `--session-id`。session JSONL
    `<timestamp>_<session-id>.jsonl` 中 assistant 记录的
    `stopReason=stop|length` 为完成、`toolUse|pending|deferred` 继续等待、
    `error|aborted` 为失败；`invalid_grant`/`invalid_dpop_proof` 映射
    `PI_AUTH_EXPIRED`，429/quota 映射 `PI_RATE_LIMITED`，其余为
    `PI_PROVIDER_ERROR`。模型默认 `google-ai-ultra/gemini-4-neon`；简写
    `deepseek-*` 自动归属 `opencode-go`（如 `opencode-go/deepseek-v4.1-flash`），
    其余简写模型自动归属 `google-ai-ultra`（如 `gemini-4-hydrogen`、`gemini-4-neon`），
    完整 `provider/model` 原样传递；Loop `effort` 映射为 `--thinking <level>`。
    `pi` 仅支持 tmux 模式。自动路由分工：`pi` 专跑 OpenCode Go 的
    `opencode-go/deepseek-v4.1-flash`（L0 批处理与 L2-Eng 工程/修 Bug/DataOps；
    严禁调用 `deepseek-v4-pro` 及其他模型）；其余全部模型统一走 `agy` CLI
    （L1 `gemini-4-hydrogen`、L2-Research `gemini-4-neon-high`、L0/L2-Eng 配额回退
    以及 L3 `gemini-4-carbon-high` / `gemini-pro-orchestrator` / `claude-opus-5-5-high`），
    因 `pi` 的 Gemini 4 第三方额度池已耗尽（429）不再用于 Gemini 4 路由。
- `agy` 的 hook sink 为 `~/.local/share/loop/runs/<task_ref>/agy-hooks.ndjson`
  （`LOOP_ENGINE_AGY_HOOK_ROOT` 可覆盖），由
  `~/.gemini/config/hooks.json` 的 `loop-task` 条目在设置 `LOOP_HOOK_SINK`
  时写入；未设置时该 hook 完全 no-op：

  ```json
  "loop-task": {
    "SessionStart": [{"type": "command", "command": "/bin/sh -c 'if [ -n \"${LOOP_HOOK_SINK:-}\" ]; then mkdir -p \"$(dirname \"$LOOP_HOOK_SINK\")\" 2>/dev/null; /usr/bin/env cat >> \"$LOOP_HOOK_SINK\"; printf \"\\n\" >> \"$LOOP_HOOK_SINK\"; else /usr/bin/env cat >/dev/null 2>&1; fi; printf \"%s\\n\" \"{}\"'", "timeout": 10}],
    "Stop": [{"type": "command", "command": "/bin/sh -c 'if [ -n \"${LOOP_HOOK_SINK:-}\" ]; then mkdir -p \"$(dirname \"$LOOP_HOOK_SINK\")\" 2>/dev/null; /usr/bin/env cat >> \"$LOOP_HOOK_SINK\"; printf \"\\n\" >> \"$LOOP_HOOK_SINK\"; else /usr/bin/env cat >/dev/null 2>&1; fi; printf \"%s\\n\" \"{}\"'", "timeout": 10}]
  }
  ```

  修改前先对 `hooks.json` 做时间戳备份；`orca-status` 等其他条目保持不变。
  `SessionStart` 超过
  `LOOP_ENGINE_AGY_HOOK_GRACE_S`（默认 60 秒）未到达则 fail-closed 为
  `AGY_HOOK_UNAVAILABLE`；workspace 不一致为 `AGY_WORKSPACE_MISMATCH`。
- 取消：`claude` 与 `pi` 发送 `Escape`，`agy` 发送 `C-c`；都在宽限期后
  `kill-pane` 并标记 `CANCELLED`。
- `loop-*` 会话统一设置 `mouse on`：本机没有 `~/.tmux.conf`，全局默认
  `mouse off`，而 `agy` 主视图不启用 mouse reporting、也不停留在备用屏，
  滚轮因此完全不会进入 copy-mode。会话级 `mouse on` 让 tmux 默认
  `WheelUpPane` 对 `agy` 进入 copy-mode，对自带 mouse reporting 的
  `claude` 仍转发滚轮。
- 相关环境变量：`LOOP_ENGINE_TMUX_BIN`、`LOOP_ENGINE_TMUX_IDLE_TIMEOUT_S`
  （默认 1800，0 关闭）、`LOOP_ENGINE_TMUX_KEEP_S`（默认 86400）、
  `LOOP_ENGINE_TMUX_ORPHAN_KEEP_S`（默认 3600）、
  `LOOP_ENGINE_TMUX_CANCEL_GRACE_S`（默认 10）、
  `LOOP_ENGINE_AGY_HOOK_GRACE_S`（默认 60）、`LOOP_ENGINE_AGY_HOOK_ROOT`、
  `LOOP_ENGINE_PI_BIN`、`LOOP_ENGINE_PI_ENV`、`LOOP_ENGINE_PI_SESSION_DIR`。
- 所有 tmux 目标使用 `=<name>:` 精确匹配；reaper 只扫描 `loop-*`，尊重
  `@loop_keep=1`，绝不触碰其他会话。

## 3.6 交互式等待与输入注入

- `claude` transcript 中出现的 `AskUserQuestion`（以及
  `mcp__<server>__ask_user_question` 等同类确认工具）会被归一化为结构化
  `pending_question`：`tool_use_id`、首个 `question`/`header`/`options`/
  `multi_select`，以及完整 `questions` 数组。tool 输入在落库前按字段裁剪
  （问题 2000 字符、header 200、每个选项描述 1000）。
- 任务此时 `state=RUNNING`、`stage=WAITING_INPUT`：仍占用并发槽与 workspace，
  可取消，但 idle watchdog 不把它判成 `PROVIDER_STALLED`。`pending_question`
  持久化在 `tasks.pending_question`（JSON），并写入
  `provider.engine.waiting_input` 审计事件。
- 回答有两条路径：操作员直接在 pane 中输入，transcript 的 `tool_result`
  到达后 runner 把 stage 恢复 `RUNNING` 并写
  `provider.engine.input_received`；或用 MCP `loop_send_input`
  （`approved=true`，仅限 `state=RUNNING`）把答复文本经 0600 文件 paste 到
  存活 pane 并回车，用后删除该文件，写 `provider.tmux.input_injected`
  （只记录字节数与 SHA-256，不落原文）。`QUEUED` 任务仍是占位 shell，注入会
  被执行成 shell 命令，因此返回 `TASK_NOT_RUNNING`。
- `loop_wait_task` 默认在 `WAITING_INPUT` 立即返回（`wake_on_waiting_input`
  默认 `true`），`loop_get_task` / HTTP 投影同时返回 `pending_question`。

## 4. 上游上下文（任务接力）

`loop_submit_task` 可带 `parent_task_id`。提交时注入父任务当时的 `result_text`；
执行开始前会重新读取父任务结果并刷新 `effective_prompt`：

```text
[Upstream Task Context: tsk_…]
status: COMPLETED
result:
<父任务 result_text，最多 16 KiB>

[Your Task]
<原始 prompt>
```

`loop_get_task` 同时返回 `parent_task_id` 与完整 `result_text`。

## 5. MCP 工具

| 工具 | 说明 |
| --- | --- |
| `loop_submit_task` | `provider`(pi\|agy\|auto\|claude，默认 `auto` 优先 `pi` 跑 DeepSeek/Hydrogen/Neon、`agy` 跑 L3 Carbon)、`workspace`、`prompt`、可选 `title/project/model/effort/parent_task_id` |
| `loop_list_tasks` | `state`(active\|recent\|all)、`limit`、`offset` |
| `loop_get_task` | 任务、execution、result、父任务；`WAITING_INPUT` 时含 `pending_question` |
| `loop_get_events` | 按 `after` 游标分页；`tail=N`(1..200，与 `after` 互斥) 取最新 N 条；`compact=true` 省略 thinking 正文、将 >500 B 的 tool_result 截断为预览+字节数 |
| `loop_wait_task` | 阻塞等待终态或 `WAITING_INPUT`；`timeout_s`(1..300，默认 20)、`poll_ms`(250..5000，默认 1500)、`wake_on_waiting_input`(默认 true)，额外返回 `timed_out`/`waited_ms`/`wake_reason`/`last_event_kind`/`last_activity_summary` |
| `loop_cancel_task` | `approved=true` |
| `loop_send_input` | `task_ref`、`input`(≤16 KiB)、`approved=true`；仅限 RUNNING 任务，向存活 pane 注入答复并清除 `pending_question`，记录字节数与 SHA-256 审计 |
| `loop_peek_pane` | 只读；`lines`(1..200，默认 60)，返回 pane 尾部文本、`pane_current_command`、存活状态，凭据/token 脱敏 |
| `loop_engine_status` | 只读；`host`、`max_concurrent`、`active_count`、`queued_count`、`sqlite_bytes`、`providers`、`active_workspaces` |

注册到 Claude Code：

```sh
claude mcp add loop -- "$HOME/.local/bin/loop-mcp" --stdio
```

MCP 注册使用已安装的固定路径，不要指向 `kernel/target` 等可清理的构建目录。

`--db` 可显式指定数据库；默认读取 `LOOP_ENGINE_DB` 或 XDG 路径。

## 6. 运行

```sh
# 构建（CARGO_TARGET_DIR 指向 /work/cache）
CARGO_TARGET_DIR=/work/cache/loop-engine-target \
  cargo build --locked --manifest-path kernel/Cargo.toml --bins

# 前台启动；token 首次运行自动生成到 ~/.config/loop/engine-token (0600)
LOOP_ENGINE_PORT=18788 /work/cache/loop-engine-target/debug/loop-engine

# 读取 token（用于 Mac Keychain）
/work/cache/loop-engine-target/debug/loop-engine --print-token

# 验证 claude / agy / pi 可探测且可执行（systemd user 环境同样适用）
/home/pvxlabs/.local/bin/loop-engine --check-providers
```

### systemd（用户级）

`systemd/loop-engine.service` 为模板；安装到 `~/.config/systemd/user/` 后：

```sh
systemctl --user daemon-reload
systemctl --user enable --now loop-engine
```

### macOS（iMac 节点，launchd）

iMac 与 P620 对等运行同一个 `loop-engine` / `loop-mcp`，各自持有本机
SQLite（`~/.local/share/loop/engine.sqlite3`）与本机 tmux/provider。

节点身份来自 `LOOP_ENGINE_HOST`：取 trim 后的非空值，否则取本机短
hostname（小写、去掉 `.local` 等域名后缀，`iMac.local` → `imac`），都不可得
时回退 `p620`。该值写入 `tasks.host`，外部会话投影同样使用它；启动日志会打印
`host=<host>`。模板 `/work/dev/loop/launchd/com.pvxlabs.loop.engine.plist`
固定 `LOOP_ENGINE_HOST=imac`。

构建并安装（macOS 上同样使用外置 `CARGO_TARGET_DIR` 指向本机缓存目录，避免污染仓库工作树）：

```sh
CARGO_TARGET_DIR="$HOME/Library/Caches/loop-target" \
  cargo build --locked --release --manifest-path kernel/Cargo.toml --bin loop-engine --bin loop-mcp
install -m 0755 "$HOME/Library/Caches/loop-target/release/loop-engine" ~/.local/bin/loop-engine
install -m 0755 "$HOME/Library/Caches/loop-target/release/loop-mcp"    ~/.local/bin/loop-mcp
```

launchd 用户级启动（`@HOME@` 会替换为当前用户家目录）：

```sh
sed "s|@HOME@|$HOME|g" launchd/com.pvxlabs.loop.engine.plist \
  > ~/Library/LaunchAgents/com.pvxlabs.loop.engine.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.pvxlabs.loop.engine.plist
launchctl print gui/$(id -u)/com.pvxlabs.loop.engine | head
```

日志：`~/Library/Logs/loop-engine.log`。`KeepAlive` 仅在非 0 退出时重启；
升级二进制后：

```sh
launchctl kickstart -k gui/$(id -u)/com.pvxlabs.loop.engine
```

`launchd` 的极简 `PATH` 不包含 Homebrew 前缀，引擎已把
`/opt/homebrew/bin`、`/opt/homebrew/sbin` 加入 provider 解析与子进程 `PATH`，
因此 `tmux`、`claude`、`agy`、`pi` 可直接由 brew 安装；`pi` 还会通过
`~/.nvm/versions/node/*/bin` 解析，并把同级 `node` 带入子进程 `PATH`。

Tailnet TLS 暴露（与 P620 相同）：

```sh
tailscale serve --bg --https=18789 http://127.0.0.1:18788
```

MacBook Air 端通过 SSH 注册 iMac 的 MCP（stdio 直连 iMac 本机引擎）：

```sh
claude mcp add loop-imac -- ssh imac ~/.local/bin/loop-mcp --stdio
```

若 SSH 目标使用 Tailscale MagicDNS，`imac` 即 `imac.<tailnet>.ts.net`；需要显式
指定数据库时追加 `--db ~/.local/share/loop/engine.sqlite3`。
外部 CLI 观察器依赖 Linux `procfs`；macOS 上扫描为空列表，引擎不会刷错误日志，
其余调度、tmux 与 MCP 行为与 P620 一致。

### MonitorApp 接入

App 只接受 HTTPS。引擎只监听 `127.0.0.1:18788`，经 Tailnet TLS 暴露：

```sh
tailscale serve --bg --https=18789 http://127.0.0.1:18788
```

Mac 上将同一 token 写入 Keychain（account 固定为 `p620-observer`）：

```sh
security add-generic-password -U -a p620-observer \
  -s com.pvxlabs.loop.observer -w '<token>'
```

App → Settings → Connection → `https://<host>.<tailnet>.ts.net:18789`。

## 7. HTTP 契约

| 路由 | 行为 |
| --- | --- |
| `GET /v1/health` | `schema_version=1`、`read_only=true`、`authority_liveness=LIVE/STALE` |
| `GET /v1/tasks?state=active\|recent&offset=` | `TaskPage`，每页 100 |
| `GET /v1/tasks/{ref}` | `ObservedTask` |
| `GET /v1/tasks/{ref}/events?after=` | 事件游标页；游标 `sha256(task_ref)[0..8] hex . seq` |
| `GET /v1/tasks/{ref}/activity` | 合法空页，`availability=UNAVAILABLE` |
| `GET /v2/observations` | 合法空页（MonitorApp 每次刷新都会读取） |

投影兼容点：`QUEUED` 在线上映射为 `DISPATCHING`（Active 视图可见），`stage` 保留真实状态；
`stage=WAITING_INPUT` 时 `current_activity.label="Waiting for input"`，任务仍是 RUNNING
（Active 视图），并携带 `pending_question`。`mutation_boundary` 恒为只读，`allowed_actions=[]`。

## 8. 测试

```sh
cargo test --locked --manifest-path kernel/Cargo.toml \
  --test engine_store --test engine_mcp --test engine_http --test engine_scheduler \
  --test engine_tmux
```

- `engine_store`：迁移、入队、父任务注入、原子认领、游标、`WAITING_INPUT`
  往返与状态计数。
- `engine_mcp`：9 个工具、参数校验、取消、父任务回读、阻塞等待终态与
  `WAITING_INPUT`、events `tail`/`compact`、`engine_status`。
- `engine_tmux`：`AskUserQuestion` 投影、`loop_send_input` 注入与审计、
  `loop_peek_pane` 脱敏抓取。
- `engine_http`：Bearer/方法限制、`/v1` 字段与游标形状、`/v2` 空页。
- `engine_scheduler`：跨 workspace 并行、同 workspace 串行、事件落库（fixture 驱动，无真实额度）。

Fixture：`loop_stream_fixture`（agy wire）与 `loop_claude_stream_fixture`（Claude wire），
支持 `eager/slow/hang/error` 模式，仅测试使用。

## 9. 实验账本与 Flywheel 闭环（`loop-exp` / Flywheel）

- **CLI 分层**：`~/.local/bin/loop-exp` 为指向 `loop-job` 的软链接，按 `argv[0]` 原生路由至 `run_exp`。
  - 策略回测、参数扫描与 OOS 必须使用 `loop-exp run [--tag <t>] [--hypothesis <h>] -- <cmd>`：自动设置 `params.kind = "experiment"`、捕获 Git 快照、分配 `/tmp/loop-jobs/<job_ref>.{progress,metrics}.json` 并向子进程导出 `LOOP_EXP_MODE=1`、`LOOP_EXP_PROGRESS_FILE`、`LOOP_EXP_METRICS_FILE`，前台与后台托管结束前均执行最终一次遥测落盘。
  - 普通构建、数据预处理与运维脚本使用 `loop-job run`；`experiments::is_experiment_command` 结合 `job_watcher.rs` / `store.rs` 过滤 `cargo`、`rustc`、`jq`、`pi` 等噪声作业，防止污染 `experiments` 表。
- **MonitorApp 双形态与 Flywheel 闭环**：
  - `ManagedJobsPanelView` 依据 `ManagedJob.isExperiment` 区分渲染：实验任务带 `EXP` 徽标并展示实验专卡（指纹/基线条、实时指标网格、权益与异常区、完成后常驻多臂泳道、折叠产物与日志尾）；普通 `loop-job` 保持极简卡片。
  - `FlywheelView` 提供 5 阶段闭环（`01 Live Sync → 02 DataPrep & HFTTAPE → 03 Strategy Dev → 04 Arena → 05 Verdict`），其中 Stage 03 直接接入跨策略 `loop-exp` 台账，支持标签筛选、双实验对比（`loop-exp compare`）与一键结论标注（`loop-exp note`）。
