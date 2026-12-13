import Foundation

// MARK: - Models

enum AgentInstructionScope: Equatable, Hashable, Sendable {
    case global
    case project(String)

    var label: String {
        switch self {
        case .global: return "全局"
        case .project(let name): return name
        }
    }
}

struct AgentInstructionDoc: Identifiable, Equatable, Sendable {
    var id: String { path }
    let name: String
    let subtitle: String
    let path: String
    let scope: AgentInstructionScope
    let exists: Bool
    let byteCount: Int
    let modifiedAt: Date?

    var sizeLabel: String {
        guard exists else { return "未创建" }
        return ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    }
}

// MARK: - Service (Local + SSH)

enum AgentInstructionsService {
    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    /// Discovers global (`~/AGENTS.md`, `~/.codex/AGENTS.md`, `~/.gemini/GEMINI.md`)
    /// and project-level (`AGENTS.md`) instruction documents on the chosen machine.
    static func discover(
        target: ExecutionTarget,
        workspaceRoot: String,
        recentProjects: [String]
    ) async -> Result<[AgentInstructionDoc], DispatchError> {
        let pyScript = """
        import json, os, sys

        ws_root = sys.argv[1].strip() if len(sys.argv) > 1 else ""
        extra_projects = [p.strip() for p in sys.argv[2:] if p.strip()]
        home = os.path.expanduser("~")

        docs = []
        seen = set()

        def add_doc(name, subtitle, path, scope_kind, scope_name):
            real = os.path.expanduser(path)
            if real in seen:
                return
            seen.add(real)
            exists = os.path.isfile(real)
            size = os.path.getsize(real) if exists else 0
            mtime = os.path.getmtime(real) if exists else None
            docs.append({
                "name": name,
                "subtitle": subtitle,
                "path": real,
                "scope_kind": scope_kind,
                "scope_name": scope_name,
                "exists": exists,
                "bytes": size,
                "mtime": mtime,
            })

        # Global instruction files (Claude Code / Codex / Agy / Pi all read AGENTS.md)
        add_doc("AGENTS.md", "主目录指令", os.path.join(home, "AGENTS.md"), "global", "")
        add_doc("AGENTS.md", "全局指令", os.path.join(home, ".codex", "AGENTS.md"), "global", "")
        if os.path.isfile(os.path.join(home, ".gemini", "GEMINI.md")):
            add_doc("GEMINI.md", "Gemini CLI 全局指令", os.path.join(home, ".gemini", "GEMINI.md"), "global", "")

        # Collect candidate project directories
        proj_dirs = []
        seen_dirs = set()
        def add_dir(d):
            if not d:
                return
            rd = os.path.expanduser(d)
            if os.path.isdir(rd) and rd not in seen_dirs:
                seen_dirs.add(rd)
                proj_dirs.append(rd)

        for p in extra_projects:
            add_dir(p)

        scan_roots = []
        if ws_root:
            scan_roots.append(os.path.expanduser(ws_root))
        for default_root in ("/work/dev", os.path.join(home, "github"), os.path.join(home, "Developer")):
            if os.path.isdir(default_root) and default_root not in scan_roots:
                scan_roots.append(default_root)

        for root in scan_roots:
            if not os.path.isdir(root):
                continue
            try:
                entries = sorted(os.listdir(root))
            except Exception:
                continue
            for entry in entries:
                if entry.startswith("."):
                    continue
                full = os.path.join(root, entry)
                if os.path.isdir(full):
                    add_dir(full)

        # Scan project dirs for AGENTS.md
        for d in proj_dirs[:50]:
            proj_name = os.path.basename(d.rstrip("/")) or d
            for fname in ("AGENTS.md",):
                fpath = os.path.join(d, fname)
                if os.path.isfile(fpath):
                    add_doc(fname, proj_name, fpath, "project", proj_name)

        print(json.dumps({"docs": docs}, ensure_ascii=False))
        """

        var argList = [shellQuote(workspaceRoot)]
        for proj in recentProjects.prefix(25) {
            argList.append(shellQuote(proj))
        }
        let cmd = "PATH=\"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH\" python3 - \(argList.joined(separator: " "))"
        let stdinData = Data(pyScript.utf8)

        return await Task.detached(priority: .userInitiated) {
            let output = runRemoteOrLocal(target: target, command: cmd, stdinData: stdinData)
            guard output.status == 0 else {
                let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failure(.processFailed(err.isEmpty ? "无法读取目标主机文档列表" : err))
            }
            for line in output.stdout.components(separatedBy: .newlines).reversed() {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawDocs = obj["docs"] as? [[String: Any]] else {
                    continue
                }
                let parsed: [AgentInstructionDoc] = rawDocs.compactMap { dict in
                    guard let name = dict["name"] as? String,
                          let path = dict["path"] as? String else { return nil }
                    let subtitle = (dict["subtitle"] as? String) ?? ""
                    let scopeKind = (dict["scope_kind"] as? String) ?? "global"
                    let scopeName = (dict["scope_name"] as? String) ?? ""
                    let scope: AgentInstructionScope = scopeKind == "project"
                        ? .project(scopeName.isEmpty ? (path as NSString).deletingLastPathComponent : scopeName)
                        : .global
                    let exists = (dict["exists"] as? Bool) ?? false
                    let bytes = (dict["bytes"] as? Int) ?? 0
                    let mtime = (dict["mtime"] as? Double).map { Date(timeIntervalSince1970: $0) }
                    return AgentInstructionDoc(
                        name: name,
                        subtitle: subtitle,
                        path: path,
                        scope: scope,
                        exists: exists,
                        byteCount: bytes,
                        modifiedAt: mtime
                    )
                }
                return .success(parsed)
            }
            return .failure(.processFailed("未能解析文档列表"))
        }.value
    }

    static func read(target: ExecutionTarget, path: String) async -> Result<String, DispatchError> {
        let pyScript = """
        import os, sys
        p = os.path.expanduser(sys.argv[1])
        if not os.path.isfile(p):
            sys.stdout.write("")
            sys.exit(0)
        with open(p, "r", encoding="utf-8", errors="replace") as f:
            sys.stdout.write(f.read())
        """
        let cmd = "PATH=\"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH\" python3 - \(shellQuote(path))"
        let stdinData = Data(pyScript.utf8)

        return await Task.detached(priority: .userInitiated) {
            let out = runRemoteOrLocal(target: target, command: cmd, stdinData: stdinData)
            if out.status == 0 {
                return .success(out.stdout)
            }
            let err = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.processFailed(err.isEmpty ? "读取文件失败" : err))
        }.value
    }

    static func write(target: ExecutionTarget, path: String, content: String) async -> Result<Void, DispatchError> {
        // Send content via base64 inside stdin JSON so arbitrary Unicode / quotes / newlines stay exact.
        let payloadObj: [String: String] = ["path": path, "content": content]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payloadObj) else {
            return .failure(.invalidArgument("无法编码文件内容"))
        }
        let pyCode = """
        import json, os, sys, tempfile
        data = json.load(sys.stdin)
        path = os.path.expanduser(data["path"])
        parent = os.path.dirname(path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=parent or ".", prefix=".loop-doc-")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(data["content"])
            os.replace(tmp, path)
        except Exception:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise
        """
        let cmd = "PATH=\"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH\" python3 -c \(shellQuote(pyCode))"

        return await Task.detached(priority: .userInitiated) {
            let out = runRemoteOrLocal(target: target, command: cmd, stdinData: jsonData)
            if out.status == 0 {
                return .success(())
            }
            let err = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.processFailed(err.isEmpty ? "保存文件失败" : err))
        }.value
    }

    private static func runRemoteOrLocal(
        target: ExecutionTarget,
        command: String,
        stdinData: Data?
    ) -> (status: Int32, stdout: String, stderr: String) {
        switch target {
        case .local:
            return DispatchClient.runProcess(executable: "/bin/sh", arguments: ["-lc", command], stdinData: stdinData)
        case .ssh(let alias):
            return DispatchClient.runProcess(
                executable: "/usr/bin/ssh",
                arguments: ["-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-T", alias, command],
                stdinData: stdinData
            )
        }
    }
}
