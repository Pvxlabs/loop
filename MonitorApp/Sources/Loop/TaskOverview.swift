import Foundation

extension ObservedTask {
    /// Supplementary facts only: status, workspace and host live in the header.
    var overviewRows: [MetadataGrid.Row] {
        var rows: [MetadataGrid.Row] = [
            .init(label: "TASK ID", value: taskRef, mono: true, copyable: true),
            .init(label: "THREAD ID", value: nativeConversation?.threadId ?? "UNKNOWN",
                  mono: true, copyable: nativeConversation?.threadId.isEmpty == false),
            .init(label: "MODEL", value: modelText, mono: false),
            .init(label: "PROVIDER", value: providerDisplayName, mono: false),
            .init(label: "STARTED", value: startedDetailText, mono: false),
        ]
        if let session = tmuxSession?.trimmingCharacters(in: .whitespacesAndNewlines),
           !session.isEmpty {
            rows.insert(.init(label: "TMUX SESSION", value: "tmux new -As \(session)", mono: true, copyable: true), at: 4)
        }
        if let isolation = workspaceIsolation {
            let isolationLabel: String
            if isolation.isolated {
                isolationLabel = "Git Worktree 隔离"
            } else if isolation.mode == "read_only" || readOnly == true {
                isolationLabel = "只读免锁（未隔离）"
            } else {
                isolationLabel = "共享主工作区（未隔离）"
            }
            rows.append(.init(label: "ISOLATION", value: isolationLabel, mono: false))
            if isolation.isolated {
                if let branch = isolation.worktreeBranch, !branch.isEmpty {
                    rows.append(.init(label: "WORKTREE BRANCH", value: branch, mono: true, copyable: true))
                }
                if let wtPath = isolation.worktreePath, !wtPath.isEmpty {
                    rows.append(.init(label: "WORKTREE PATH", value: wtPath, mono: true, copyable: true))
                }
            }
        } else if readOnly == true {
            rows.append(.init(label: "ISOLATION", value: "只读免锁（未隔离）", mono: false))
        }
        if let result = exactResult {
            rows.append(.init(label: "RESULT", value: result.status, mono: false))
        } else if hasCanonicalTerminalState || completedDate != nil {
            rows.append(.init(label: "RESULT", value: "NOT REPORTED", mono: false))
        }
        return rows
    }
}
