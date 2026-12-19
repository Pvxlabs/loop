# Loop 独立评审契约（REVIEW.md）

用途：定义 Loop 仓库独立只读代码评审的高危故障清单、审查纪律与结论格式。
适用范围：`loop` 仓库全部受控源码与脚本（`kernel/` Rust 内核、`MonitorApp/` SwiftUI 客户端、`scripts/` 胶水脚本）。
状态：CURRENT。
验证：`./scripts/check.sh` 与 `loop-source-audit --check-project` 覆盖基础门禁，独立审查会话以 `read_only=true` 执行，不自写自审。

## 1. 最高危故障清单（必须逐项排查）
1. **ADR-007 语言与架构红线**：禁止在后端引入 Python 运行时、后台守护或第二套状态机；新增源码/脚本必须登记在 `architecture/source-policy.json`。
2. **Rust 安全与错误处理**：严禁绕过 `#![forbid(unsafe_code)]`；严禁静默吞错（空 `let _ =` / 吞掉 SQLite 或进程错误导致假成功状态）。
3. **状态机与并发一致**：SQLite（`engine.sqlite3`）写入竞争、任务状态泄漏（`RUNNING` 僵死 / `WAITING_INPUT` 卡死）、worktree 清理误删未提交改动或跨任务串写。
4. **凭据与安全边界**：严禁在日志、事件表、终端输出或进程参数中泄露 Token / PIN / OAuth 密钥；`LOOP_READONLY=1` 双锁路径不得被旁路。
5. **UI/UX 契约（`MonitorApp/`）**：遵循 Linear 极简高密度风格，禁止堆砌冗余副标题或破坏现有窗口/弹层交互契约。

## 2. 审查纪律与输出约束
- **证据驱动**：每条缺陷必须附精确 `file:line` 与复现/触发路径，禁止泛泛而谈。
- **跳过已自动覆盖项**：`rustfmt`、编译检查、`loop-source-audit` 与 `--lib` 单测由 `scripts/check.sh` 覆盖，审查聚焦逻辑、并发与边界风险。
- **Nit 硬上限**：命名、注释、微调类 `Nit` 全文最多报 **5 条**，避免陷入无效修补循环。
- **结论格式**：首行给出明确判定（`APPROVE` / `REQUEST_CHANGES`），按 `P0 Blocker` → `P1 High` → `Nit (≤5)` 分级列出。
