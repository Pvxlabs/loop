import AppKit
import Foundation

/// One-click handoff from a Loop Cruise proposal into Gemini Desktop for second-opinion review.
///
/// Strategy (Option 1 + Option 2):
/// 1. Copies a structured, source-verifiable Markdown review prompt to `NSPasteboard.general`.
/// 2. If the user configured a macOS Shortcut name (e.g. routing by `capsule_id` into Gemini's
///    `OpenConversationIntent` or `AskGeminiIntent`), writes a temporary JSON payload and runs
///    `/usr/bin/shortcuts run <name> -i <tmp.json>` asynchronously (falling back to activating
///    `Gemini.app` if the shortcut fails).
/// 3. Holding Option (`⌥`) while clicking sets `auto_send: false` in the JSON payload so the
///    Shortcut can paste without pressing Return.
/// 4. Otherwise activates `com.google.GeminiMacOS` directly via `NSWorkspace` (zero OS permissions).
enum GeminiReviewHandoff {
    static let shortcutNameKey = "monitor.gemini.reviewShortcutName.v1"
    static let defaultShortcutName = "打开 Gemini 审查对话"
    static let geminiBundleID = "com.google.GeminiMacOS"
    static let fallbackAppPath = "/Applications/Gemini.app"
    static let latestPayloadPath = "/tmp/loop-gemini-handoff.json"

    enum Outcome: Equatable {
        case activatedGemini
        case triggeredShortcut(String)
        case copiedOnly
    }

    struct ShortcutPayload: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let kind: String
        let id: String
        let capsuleId: String
        let capsuleName: String
        let proposalType: String
        let title: String
        let impact: String
        let sourceUrl: String
        let sourceLabel: String
        let actionPrompt: String
        let targetMode: String
        let targetChat: String
        let autoSend: Bool
        let prompt: String

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case kind
            case id
            case capsuleId = "capsule_id"
            case capsuleName = "capsule_name"
            case proposalType = "proposal_type"
            case title
            case impact
            case sourceUrl = "source_url"
            case sourceLabel = "source_label"
            case actionPrompt = "action_prompt"
            case targetMode = "target_mode"
            case targetChat = "target_chat"
            case autoSend = "auto_send"
            case prompt
        }
    }

    static func resolveShortcutName(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let lower = trimmed.lowercased()
        if lower == "none" || lower == "off" || lower == "disabled" {
            return nil
        }
        return trimmed
    }

    static func configuredShortcutName(defaults: UserDefaults = .standard) -> String? {
        guard defaults.object(forKey: shortcutNameKey) != nil else {
            return defaultShortcutName
        }
        return resolveShortcutName(defaults.string(forKey: shortcutNameKey))
    }

    static func formatReviewPrompt(for proposal: CruiseProposal) -> String {
        var lines: [String] = [
            "请帮我审查这条 Loop 巡航提案，核实对应仓库源码与现场状态后给出明确结论（GO / NO-GO / 修改建议）：",
            "",
            "- **标题**: \(proposal.title)",
            "- **类型**: \(proposal.displayType) | **记忆体**: `\(proposal.capsuleId)`（\(proposal.capsuleName)）",
            "- **提案 ID**: `\(proposal.id)`",
            "- **影响说明**: \(proposal.displayImpact)",
        ]

        if let url = proposal.validSourceURL {
            lines.append("- **外部来源**: [\(proposal.displaySourceLabel)](\(url.absoluteString))")
        }

        let promptBody = proposal.actionPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !promptBody.isEmpty {
            lines.append("")
            lines.append("### 待核实执行指令 (`actionPrompt`)")
            lines.append("```")
            lines.append(promptBody)
            lines.append("```")
        }

        lines.append("")
        lines.append("请优先通过 `@Loop` 只读核查事实依据、风险边界及是否与现有架构冲突。")
        return lines.joined(separator: "\n")
    }

    static func makeShortcutPayload(
        for proposal: CruiseProposal,
        autoSend: Bool = true
    ) -> ShortcutPayload {
        ShortcutPayload(
            schemaVersion: 1,
            kind: "cruise_proposal",
            id: proposal.id,
            capsuleId: proposal.capsuleId,
            capsuleName: proposal.capsuleName,
            proposalType: proposal.displayType,
            title: proposal.title,
            impact: proposal.displayImpact,
            sourceUrl: proposal.validSourceURL?.absoluteString ?? "",
            sourceLabel: proposal.validSourceURL != nil ? proposal.displaySourceLabel : "",
            actionPrompt: proposal.actionPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
            targetMode: "task",
            targetChat: "",
            autoSend: autoSend,
            prompt: formatReviewPrompt(for: proposal)
        )
    }

    static func formatBatchReviewPrompt(for proposals: [CruiseProposal]) -> String {
        guard !proposals.isEmpty else { return "" }
        if proposals.count == 1 {
            return formatReviewPrompt(for: proposals[0])
        }

        var lines: [String] = [
            "请一次性帮我审查并闭环处理以下 \(proposals.count) 条待决 Loop 巡航提案（按编号逐条核实对应仓库源码与现场状态，给出明确裁决并直接推进）：",
        ]

        for (index, proposal) in proposals.enumerated() {
            let modeLabel = proposal.readOnly ? "只读核查" : "代码变更"
            lines.append("")
            lines.append("### \(index + 1). \(proposal.title)")
            lines.append("- **提案 ID**: `\(proposal.id)` | **记忆体**: `\(proposal.capsuleId)`（\(proposal.capsuleName)） | **类型**: \(proposal.displayType) | **模式**: \(modeLabel)")
            lines.append("- **影响说明**: \(proposal.displayImpact)")

            if let url = proposal.validSourceURL {
                lines.append("- **外部来源**: [\(proposal.displaySourceLabel)](\(url.absoluteString))")
            }

            let promptBody = proposal.actionPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !promptBody.isEmpty {
                lines.append("- **待核实执行指令 (`actionPrompt`)**:")
                lines.append("```")
                lines.append(promptBody)
                lines.append("```")
            }
        }

        lines.append("")
        lines.append("处理要求：")
        lines.append("1. 优先通过 `@Loop` / `@LR` 只读核查每条提案对应的最新源码与事实依据，识别已过时、已证伪或低价值的提案。")
        lines.append("2. 对确认不成立或已过时的提案，给出清晰的忽略原因；对值得沉淀为长期规约的发现，提炼写入对应记忆胶囊。")
        lines.append("3. 对确认成立（GO）的高价值提案，直接按仓库归属派发或执行最小收敛任务，并汇总每条提案的裁决与执行状态。")
        return lines.joined(separator: "\n")
    }

    static func makeBatchShortcutPayload(
        for proposals: [CruiseProposal],
        autoSend: Bool = true
    ) -> ShortcutPayload {
        if proposals.count == 1 {
            return makeShortcutPayload(for: proposals[0], autoSend: autoSend)
        }
        let nonEmptyCapsules = proposals
            .map { $0.capsuleId.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let uniqueCapsules = Set(nonEmptyCapsules)
        let sharedCapsuleID = uniqueCapsules.count == 1 ? (nonEmptyCapsules.first ?? "") : ""
        let sharedCapsuleName: String = {
            if !sharedCapsuleID.isEmpty,
               let match = proposals.first(where: { $0.capsuleId == sharedCapsuleID }) {
                return match.capsuleName
            }
            return "全部待审提案"
        }()
        let combinedIDs = proposals.map(\.id).joined(separator: ",")

        return ShortcutPayload(
            schemaVersion: 1,
            kind: "cruise_proposal",
            id: combinedIDs.isEmpty ? "crp_batch_0" : combinedIDs,
            capsuleId: sharedCapsuleID,
            capsuleName: sharedCapsuleName,
            proposalType: "批量提案处理",
            title: "批量处理 \(proposals.count) 条巡航提案",
            impact: proposals.map(\.title).joined(separator: " · "),
            sourceUrl: "",
            sourceLabel: "",
            actionPrompt: "",
            targetMode: "task",
            targetChat: "",
            autoSend: autoSend,
            prompt: formatBatchReviewPrompt(for: proposals)
        )
    }

    static func makeTaskCallbackPayload(
        taskRef: String,
        title: String,
        capsuleId: String,
        capsuleName: String,
        targetChat: String?,
        prompt: String,
        autoSend: Bool = true
    ) -> ShortcutPayload {
        let trimmedTarget = targetChat?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Task callbacks route strictly by `target_chat` when bound, or fall through
        // to the currently open Gemini chat (`AskGeminiIntent`) when unbound — never
        // hijacking Cruise Proposal review chats via `capsule_id` fallback.
        return ShortcutPayload(
            schemaVersion: 1,
            kind: "task_callback",
            id: taskRef,
            capsuleId: "",
            capsuleName: capsuleName.trimmingCharacters(in: .whitespacesAndNewlines),
            proposalType: "task_callback",
            title: title,
            impact: "",
            sourceUrl: "",
            sourceLabel: "",
            actionPrompt: "",
            targetMode: "task",
            targetChat: trimmedTarget,
            autoSend: autoSend,
            prompt: prompt
        )
    }

    static func encodeShortcutPayload(_ payload: ShortcutPayload) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(payload)
    }

    @discardableResult
    @MainActor
    static func sendToGemini(
        _ proposal: CruiseProposal,
        defaults: UserDefaults = .standard,
        autoSend: Bool? = nil
    ) -> Outcome {
        let resolvedAutoSend = autoSend ?? !NSEvent.modifierFlags.contains(.option)
        let payload = makeShortcutPayload(for: proposal, autoSend: resolvedAutoSend)

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(payload.prompt, forType: .string)

        yieldFocusToGeminiIfRunning()

        if let shortcutName = configuredShortcutName(defaults: defaults) {
            runShortcutWithFallback(named: shortcutName, payload: payload)
            return .triggeredShortcut(shortcutName)
        }

        return activateGeminiApp() ? .activatedGemini : .copiedOnly
    }

    @discardableResult
    @MainActor
    static func sendBatchToGemini(
        _ proposals: [CruiseProposal],
        defaults: UserDefaults = .standard,
        autoSend: Bool? = nil
    ) -> Outcome {
        guard !proposals.isEmpty else { return .copiedOnly }
        let resolvedAutoSend = autoSend ?? !NSEvent.modifierFlags.contains(.option)
        let payload = makeBatchShortcutPayload(for: proposals, autoSend: resolvedAutoSend)

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(payload.prompt, forType: .string)

        yieldFocusToGeminiIfRunning()

        if let shortcutName = configuredShortcutName(defaults: defaults) {
            runShortcutWithFallback(named: shortcutName, payload: payload)
            return .triggeredShortcut(shortcutName)
        }

        return activateGeminiApp() ? .activatedGemini : .copiedOnly
    }

    @discardableResult
    @MainActor
    static func sendTaskCallback(
        taskRef: String,
        title: String,
        capsuleId: String,
        capsuleName: String,
        targetChat: String?,
        prompt: String,
        defaults: UserDefaults = .standard,
        autoSend: Bool? = nil
    ) -> Outcome {
        let resolvedAutoSend = autoSend ?? !NSEvent.modifierFlags.contains(.option)
        let payload = makeTaskCallbackPayload(
            taskRef: taskRef,
            title: title,
            capsuleId: capsuleId,
            capsuleName: capsuleName,
            targetChat: targetChat,
            prompt: prompt,
            autoSend: resolvedAutoSend
        )

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(payload.prompt, forType: .string)

        yieldFocusToGeminiIfRunning()

        if let shortcutName = configuredShortcutName(defaults: defaults) {
            runShortcutWithFallback(named: shortcutName, payload: payload)
            return .triggeredShortcut(shortcutName)
        }

        return activateGeminiApp() ? .activatedGemini : .copiedOnly
    }

    @MainActor
    private static func findRunningGeminiApp() -> NSRunningApplication? {
        if let exact = NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID).first {
            return exact
        }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.first { app in
            guard app.processIdentifier != selfPID,
                  app.activationPolicy == .regular else { return false }
            let name = app.localizedName?.lowercased() ?? ""
            let bundle = app.bundleIdentifier?.lowercased() ?? ""
            return name == "gemini" || bundle.contains("geminimacos")
        }
    }

    @MainActor
    private static func yieldFocusToGeminiIfRunning() {
        guard let running = findRunningGeminiApp() else { return }
        if #available(macOS 14.0, *) {
            NSApp?.yieldActivation(to: running)
        }
    }

    @discardableResult
    @MainActor
    private static func activateGeminiApp() -> Bool {
        if let running = findRunningGeminiApp() {
            if #available(macOS 14.0, *) {
                NSApp?.yieldActivation(to: running)
                _ = running.activate()
            } else {
                _ = running.activate(options: [.activateIgnoringOtherApps])
            }
        }

        let workspace = NSWorkspace.shared
        let appURL: URL? = workspace.urlForApplication(withBundleIdentifier: geminiBundleID)
            ?? (FileManager.default.fileExists(atPath: fallbackAppPath)
                ? URL(fileURLWithPath: fallbackAppPath)
                : nil)
        guard let appURL else { return findRunningGeminiApp() != nil }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        workspace.openApplication(at: appURL, configuration: config) { _, _ in }
        return true
    }

    private static func runShortcutWithFallback(
        named shortcutName: String,
        payload: ShortcutPayload
    ) {
        Task.detached(priority: .userInitiated) {
            let payloadURL = URL(fileURLWithPath: latestPayloadPath)
            var wrotePayload = false
            if let data = try? encodeShortcutPayload(payload) {
                if (try? data.write(to: payloadURL, options: .atomic)) != nil {
                    wrotePayload = true
                } else {
                    try? FileManager.default.removeItem(at: payloadURL)
                    if (try? data.write(to: payloadURL)) != nil {
                        wrotePayload = true
                    }
                }
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            if wrotePayload {
                process.arguments = ["run", shortcutName, "-i", payloadURL.path]
            } else {
                process.arguments = ["run", shortcutName]
            }
            var env = ProcessInfo.processInfo.environment
            if (env["LANG"] ?? "").isEmpty {
                env["LANG"] = "en_US.UTF-8"
            }
            if (env["LC_CTYPE"] ?? "").isEmpty {
                env["LC_CTYPE"] = "UTF-8"
            }
            process.environment = env
            process.standardOutput = Pipe()
            process.standardError = Pipe()

            var succeeded = false
            do {
                try process.run()
                process.waitUntilExit()
                succeeded = (process.terminationStatus == 0)
            } catch {
                succeeded = false
            }

            if !succeeded {
                await MainActor.run {
                    _ = activateGeminiApp()
                }
            }
        }
    }
}
