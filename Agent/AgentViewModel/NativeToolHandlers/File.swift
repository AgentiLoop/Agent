
@preconcurrency import Foundation
import AgentTools
import AgentMCP
import AgentD1F
import AgentSwift
import AgentAccess
import Cocoa
import CryptoKit

// MARK: - Native Tool Handler — File Operations

/// `detail:"more"` timestamps for `file(action:"read_dir")` — `ls -la` style.
extension DateFormatter {
    static let readDirStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM dd HH:mm"
        return f
    }()
}

/// Tracks the last edit attempt per tab to detect and reject consecutive duplicate edits.
/// Prevents the LLM from retrying the exact same old_string on the exact same file — a sign
/// it's stuck in a loop. The guard fires at the dispatch layer (code-level, not prompt-only).
struct LastEditAttempt: @unchecked Sendable {
    let filePath: String
    let oldString: String
}

/// Snapshot of the last successful read_file emission for a (tab, path, offset, limit).
/// Stores mtime+size as a fast pre-filter and a sha256 of the file's raw bytes as
/// the authoritative "data is exactly the same" check. If all three match on a
/// repeat request for the same range, the read is BLOCKED — the model has already
/// seen this exact data in this conversation.
struct LastReadEmission: @unchecked Sendable {
    let mtime: Date
    let size: Int64
    let fileHash: String
}

extension AgentViewModel {

    /// State for duplicate edit detection — keyed by tab UUID string.
    private static var _lastEditAttempts: [String: LastEditAttempt] = [:]
    private static let _lastEditLock = NSLock()

    private static func checkDuplicateEdit(tabID: UUID, filePath: String, oldString: String) -> Bool {
        _lastEditLock.lock()
        defer { _lastEditLock.unlock() }
        let key = tabID.uuidString
        let last = _lastEditAttempts[key]
        _lastEditAttempts[key] = LastEditAttempt(filePath: filePath, oldString: oldString)
        guard let last else { return false }
        return last.filePath == filePath && last.oldString == oldString
    }

    /// Single lock guarding the read-dedup cache below.
    private nonisolated static let _readCountLock = NSLock()

    /// Called by every successful write/edit/apply_diff/diff_and_apply/apply_patch
    /// path in FileTools.swift. Drops all dedup slots for this file — content has
    /// changed, so the model is allowed exactly one fresh read of each range again.
    static func recordFileEdit(tabID: UUID, filePath: String) {
        _readCountLock.lock()
        defer { _readCountLock.unlock() }
        let dedupPrefix = "\(tabID.uuidString):\(filePath):"
        _lastReadEmissions = _lastReadEmissions.filter { !$0.key.hasPrefix(dedupPrefix) }
        // Our own edit is the newest content the model has seen — refresh the
        // edit-gate hash so the next edit isn't refused as "modified since read".
        rememberSeenContent(tabID: tabID, path: filePath)
    }

    /// Tier 8 edit gate: sha256 of the file as the model last saw it (read or
    /// its own edit), keyed "tab:path". Separate from the dedup records so a
    /// post-edit verification read stays allowed.
    nonisolated(unsafe) static var _lastSeenHash: [String: String] = [:]

    /// Tier 8.3: text of the file as the model last saw it, keyed like
    /// `_lastSeenHash`, so an external change can be reported as a diff
    /// snippet. Files over `maxSeenContentBytes` or non-UTF-8 keep only the hash.
    nonisolated(unsafe) static var _lastSeenContent: [String: String] = [:]
    nonisolated static let maxSeenContentBytes = 512 * 1024

    /// Caller must hold `_readCountLock`. Records hash + text of `path` as the
    /// model's last-seen state. Returns the hash, nil if the file is unreadable.
    @discardableResult
    private nonisolated static func rememberSeenContent(tabID: UUID, path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let key = "\(tabID.uuidString):\(path)"
        _lastSeenHash[key] = hash
        if data.count <= maxSeenContentBytes, let text = String(data: data, encoding: .utf8) {
            _lastSeenContent[key] = text
        } else {
            _lastSeenContent[key] = nil
        }
        return hash
    }

    /// Tier 8.3: walk every file the model has seen this task (tab) and report
    /// the ones whose bytes changed on disk since — user edit, formatter, build
    /// step, another tab. Each entry is one `text` block with a unified-diff
    /// snippet capped at `maxDiffLines`. The seen-state is refreshed so the same
    /// change is reported once and the edit gate accepts the new content.
    /// Deleted files are evicted silently. Zero cost when nothing changed.
    static nonisolated func externalChangeBlocks(tabID: UUID, maxDiffLines: Int = 40) -> [String] {
        _readCountLock.lock()
        defer { _readCountLock.unlock() }
        let prefix = tabID.uuidString + ":"
        var blocks: [String] = []
        for (key, seenHash) in _lastSeenHash where key.hasPrefix(prefix) {
            let path = String(key.dropFirst(prefix.count))
            guard FileManager.default.fileExists(atPath: path) else {
                _lastSeenHash[key] = nil
                _lastSeenContent[key] = nil
                continue
            }
            let oldText = _lastSeenContent[key]
            guard let newHash = rememberSeenContent(tabID: tabID, path: path), newHash != seenHash else { continue }
            var block = "📝 \(path) was modified on disk outside this conversation since you last read it. "
            if let oldText, let newText = _lastSeenContent[key] {
                block += "Diff (old → current):\n" + diffSnippet(old: oldText, new: newText, maxLines: maxDiffLines)
            } else {
                block += "Re-read it before editing."
            }
            blocks.append(block)
        }
        return blocks.sorted()
    }

    /// Minimal unified-diff snippet: strips the common head/tail lines and emits
    /// the changed middle as `-`/`+` lines under a `@@` header, truncated to
    /// `maxLines` with a "… N more" marker.
    static nonisolated func diffSnippet(old: String, new: String, maxLines: Int) -> String {
        let a = old.components(separatedBy: "\n")
        let b = new.components(separatedBy: "\n")
        var head = 0
        while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, tail < b.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        let removed = a[head..<(a.count - tail)]
        let added = b[head..<(b.count - tail)]
        var lines = ["@@ -\(head + 1),\(removed.count) +\(head + 1),\(added.count) @@"]
        lines += removed.map { "-" + $0 }
        lines += added.map { "+" + $0 }
        if lines.count > maxLines + 1 {
            let dropped = lines.count - (maxLines + 1)
            lines = Array(lines.prefix(maxLines + 1)) + ["… \(dropped) more changed line(s) — read the file for the full content"]
        }
        return lines.joined(separator: "\n")
    }

    /// Why an edit was refused by the read-before-edit gate.
    /// `.unread`: the model never read the file this task. The gate has ALREADY
    /// recorded the file as seen, so the caller should return the file content
    /// inline and the model's next call can be the edit itself — no separate
    /// read round-trip.
    /// `.modified`: the file changed on disk since the model last saw it.
    enum EditGateRefusal {
        case unread
        case modified(String)
    }

    /// Refuse an edit when the model never read the file this task, or when
    /// the file changed on disk since it last saw it (user edit, formatter,
    /// another tab). Returns nil when the edit may proceed.
    /// New files (nothing on disk) are always allowed. `requireRead` is false
    /// for write_file so whole-file overwrites of unread files still work.
    static nonisolated func editGateRefusal(tabID: UUID, expandedPath: String, requireRead: Bool) -> EditGateRefusal? {
        guard FileManager.default.fileExists(atPath: expandedPath) else { return nil }
        _readCountLock.lock()
        defer { _readCountLock.unlock() }
        guard let seen = _lastSeenHash["\(tabID.uuidString):\(expandedPath)"] else {
            guard requireRead else { return nil }
            // Auto-read: mark the file as seen now so the retry passes the gate.
            rememberSeenContent(tabID: tabID, path: expandedPath)
            return .unread
        }
        guard let current = computeFileHash(path: expandedPath), current != seen else { return nil }
        return .modified(
            "Error: File has been modified since you last read it (by the user, a formatter, a build step, or another tab). "
            + "Read it again before editing: file(action:\"read\", file_path:\"\(expandedPath)\"). "
            + "Do not retry the same edit blindly — the line numbers and old_string you have are stale.")
    }

    /// Clear all read-dedup state for a tab (called when the tab's conversation resets).
    static func clearReadCountsForTab(tabID: UUID) {
        _readCountLock.lock()
        defer { _readCountLock.unlock() }
        let prefix = tabID.uuidString + ":"
        _lastReadEmissions = _lastReadEmissions.filter { !$0.key.hasPrefix(prefix) }
        // Keep _lastSeenHash: after compaction the model may still hold the
        // file content in its summary/tail, and an edit against unchanged
        // bytes is safe. Only a new task start should drop it (see
        // clearEditGateForTab).
    }

    /// Forget what the model has seen for a tab — called at task start so an
    /// edit in a new task must be preceded by a read in that task.
    static func clearEditGateForTab(tabID: UUID) {
        _readCountLock.lock()
        defer { _readCountLock.unlock() }
        let prefix = tabID.uuidString + ":"
        _lastSeenHash = _lastSeenHash.filter { !$0.key.hasPrefix(prefix) }
        _lastSeenContent = _lastSeenContent.filter { !$0.key.hasPrefix(prefix) }
    }

    /// Dedup cache keyed by "\(tabUUID):\(expandedPath):\(offset):\(limit)". Each
    /// distinct range gets its own slot — partial reads of DIFFERENT line ranges
    /// are allowed (lines 1–10 then lines 2–20 is fine, each can be read once),
    /// but the SAME range repeated on an unchanged file is blocked. The rule:
    /// ONE read per (file, range) while the data is unchanged.
    /// nonisolated(unsafe): guarded by _readCountLock, callable off-actor from
    /// ToolBatch's parallel read group.
    nonisolated(unsafe) static var _lastReadEmissions: [String: LastReadEmission] = [:]

    nonisolated static func dedupKey(tabID: UUID, expandedPath: String, offset: Int?, limit: Int?) -> String {
        "\(tabID.uuidString):\(expandedPath):\(offset ?? -1):\(limit ?? -1)"
    }

    nonisolated static func fileStat(_ path: String) -> (mtime: Date, size: Int64)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? NSNumber
        else { return nil }
        return (mtime, size.int64Value)
    }

    /// SHA-256 of the file's raw bytes. Returns nil if the file can't be read.
    /// This is the authoritative "data is exactly the same" check — mtime can
    /// be touched without content changing, but a hash match means the bytes
    /// are byte-for-byte identical.
    nonisolated static func computeFileHash(path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// If we've already emitted bytes for this exact (path, offset, limit) AND
    /// the file's mtime+size+sha256 all match the prior emission, return a
    /// short duplicate-read NOTE. Callers still perform the read and prepend
    /// the note — a duplicate read is never refused (after compaction the
    /// model may legitimately need the bytes again). Returns nil on first read
    /// of this range or if the file has changed.
    static nonisolated func dedupRead(tabID: UUID, expandedPath: String, offset: Int?, limit: Int?) -> String? {
        _readCountLock.lock()
        defer { _readCountLock.unlock() }
        let key = dedupKey(tabID: tabID, expandedPath: expandedPath, offset: offset, limit: limit)
        guard let last = _lastReadEmissions[key],
              let stat = fileStat(expandedPath),
              stat.mtime == last.mtime,
              stat.size == last.size
        else { return nil }
        // Stat matched — confirm with content hash before noting.
        guard let currentHash = computeFileHash(path: expandedPath),
              currentHash == last.fileHash
        else { return nil }
        let rangeDesc: String
        if offset != nil || limit != nil {
            rangeDesc = "lines offset=\(offset.map(String.init) ?? "nil") limit=\(limit.map(String.init) ?? "nil")"
        } else {
            rangeDesc = "the entire file"
        }
        let hashPrefix = String(currentHash.prefix(12))
        return "ℹ️ Duplicate read: you already read \(expandedPath) for this range (\(rangeDesc)) "
            + "and it is byte-for-byte identical (sha256 \(hashPrefix)…). Content re-sent below — "
            + "next time prefer restore_tool_result or the copy already in context."
    }


    /// Record a successful read so the next read of the same (path, range) on an
    /// unchanged file is blocked. Captures mtime, size, and the sha256 of the
    /// raw file bytes at read time.
    static nonisolated func recordReadEmission(tabID: UUID, expandedPath: String, offset: Int?, limit: Int?) {
        _readCountLock.lock()
        defer { _readCountLock.unlock() }
        guard let stat = fileStat(expandedPath),
              let hash = computeFileHash(path: expandedPath)
        else { return }
        let key = dedupKey(tabID: tabID, expandedPath: expandedPath, offset: offset, limit: limit)
        _lastReadEmissions[key] = LastReadEmission(mtime: stat.mtime, size: stat.size, fileHash: hash)
        rememberSeenContent(tabID: tabID, path: expandedPath)
    }

    /// / Handles file CRUD, diff, list/search, backup/restore, symbol search, / and refactor_rename tool calls. Returns
    /// `nil` if the name is not a / file-group tool so the main dispatcher can fall through.
    func handleFileNativeTool(name: String, input: [String: Any]) async -> String? {
        let pf = taskProjectFolder
        switch name {
        // read_file lives in FileTools.swift (handleFileTool) — runs BEFORE this
        // fallback in ToolDispatch.dispatchTool. Read guards (dedup + sha256,
        // cross-file loop counter, per-file counter) are helpers on this
        // extension, called from FileTools.swift. ONE handler — do not add a
        // case "read_file" here.
        // copy_image — copy a PNG/JPEG between any of {file path, clipboard, chat attachment}.
        //   source: absolute path | "clipboard" | "chat" | "chat:<index>" (0-based)
        //   dest:   absolute path | "clipboard" (default if omitted)
        case "copy_image":
            let src = (input["source"] as? String ?? input["file_path"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let destRaw = (input["dest"] as? String ?? input["destination"] as? String ?? "clipboard").trimmingCharacters(in: .whitespaces)
            return await handleCopyImage(source: src, destination: destRaw)
        case "write_file":
            var path = input["file_path"] as? String ?? ""
            guard !path.isEmpty else { return "Error: file_path is required for write_file. Recovery: pass file_path:\"/path/to/file\"." }
            if !path.hasPrefix("/") && !path.hasPrefix("~") && !pf.isEmpty {
                path = (pf as NSString).appendingPathComponent(path)
            }
            let content = input["content"] as? String ?? ""
            guard !content.isEmpty else { return "Error: content is required for write_file (empty content would truncate the file). Recovery: pass content:\"...\"." }
            let tabID = selectedTabId ?? Self.mainTabID
            FileBackupService.shared.snapshot(filePath: (path as NSString).expandingTildeInPath, tabID: tabID)
            let url = URL(fileURLWithPath: path)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try content.write(to: url, atomically: true, encoding: .utf8)
                // After the write — the gate hash must describe the new bytes.
                Self.recordFileEdit(tabID: tabID, filePath: (path as NSString).expandingTildeInPath)
                return "Wrote \(path)"
            }
            catch { return "Error writing \(path): \(error.localizedDescription). Recovery: check path is writable or use file(action:\"list\") to verify the directory." }
        // MARK: edit_file — delegate to CodingService.editFile (d1f-powered with line-ending normalization, fuzzy
        // whitespace match, context disambiguation, and round-trip verification). The duplicate edit_file logic that lived here had none of those safeguards and was the source of most "old_string not found" errors when the LLM had a slightly-stale snapshot of the file.
        case "edit_file":
            var path = input["file_path"] as? String ?? ""
            guard !path.isEmpty else { return "Error: file_path is required for edit_file" }
            // Resolve relative paths against project folder
            if !path.hasPrefix("/") && !path.hasPrefix("~") && !pf.isEmpty {
                path = (pf as NSString).appendingPathComponent(path)
            }
            let expanded = (path as NSString).expandingTildeInPath
            // Basename search if file not found — same as read_file
            if !FileManager.default.fileExists(atPath: expanded) {
                let candidates = CodingService.findFilesByBasename(originalPath: expanded, maxResults: 5)
                if !candidates.isEmpty {
                    let list = candidates.map { "  \($0)" }.joined(separator: "\n")
                    return "Error: file not found: \(path)\nFound:\n\(list)\nRecovery: re-call with the correct path."
                }
                return "Error: file not found: \(path). Recovery: use file(action:\"list\") to find the file."
            }
            let old = input["old_string"] as? String ?? ""
            guard !old.isEmpty else { return "Error: old_string is required for edit_file. Recovery: read the file first, copy the exact text to replace." }
            let new = input["new_string"] as? String ?? ""
            let replaceAll = input["replace_all"] as? Bool ?? false
            let context = input["context"] as? String
            let tabID = selectedTabId ?? Self.mainTabID
            // Duplicate edit rejection — if the exact same (file, old_string) pair was attempted
            // on the previous turn, the LLM is stuck in a loop. Reject at the code level.
            if Self.checkDuplicateEdit(tabID: tabID, filePath: expanded, oldString: old) {
                return "Error: Duplicate edit rejected — you just tried the exact same old_string on this file and it failed. Recovery: re-read the file to get fresh content, then use a different old_string or try diff_and_apply with start_line/end_line instead."
            }
            FileBackupService.shared.backup(filePath: expanded, tabID: tabID)
            let editResult = await Self.offMain {
                CodingService.editFile(path: expanded, oldString: old, newString: new, replaceAll: replaceAll, context: context)
            }
            // After the edit — the gate hash must describe the new bytes.
            if !editResult.hasPrefix("Error") { Self.recordFileEdit(tabID: tabID, filePath: expanded) }
            return editResult
        // MARK: create_diff
        case "create_diff":
            var source = input["source"] as? String ?? ""
            let destination = input["destination"] as? String ?? ""
            if let fp = input["file_path"] as? String, !fp.isEmpty {
                let expanded = (fp as NSString).expandingTildeInPath
                if let data = FileManager.default.contents(atPath: expanded),
                   let text = String(data: data, encoding: .utf8) {
                    source = text
                }
            }
            let diff = MultiLineDiff.createDiff(source: source, destination: destination, includeMetadata: true)
            let d1f = MultiLineDiff.displayDiff(diff: diff, source: source, format: .ai)
            let diffId = DiffStore.shared.store(diff: diff, source: source)
            return "diff_id: \(diffId.uuidString)\n\n\(d1f)"
        // MARK: apply_diff
        case "apply_diff":
            let path = input["file_path"] as? String ?? ""
            let diffIdStr = input["diff_id"] as? String ?? ""
            let asciiDiff = input["diff"] as? String ?? ""
            let expanded = (path as NSString).expandingTildeInPath
            guard let data = FileManager.default.contents(atPath: expanded),
                  let source = String(data: data, encoding: .utf8) else { return "Error: cannot read \(path). Recovery: use file(action:\"list\") to verify the file exists." }
            do {
                let patched: String
                if let uuid = UUID(uuidString: diffIdStr),
                   let stored = DiffStore.shared.retrieve(uuid) {
                    patched = try MultiLineDiff.applyDiff(to: source, diff: stored.diff)
                } else if !asciiDiff.isEmpty {
                    patched = try MultiLineDiff.applyASCIIDiff(to: source, asciiDiff: asciiDiff)
                } else {
                    throw DiffError.invalidDiff
                }
                try patched.write(to: URL(fileURLWithPath: expanded), atomically: true, encoding: .utf8)
                Self.recordFileEdit(tabID: selectedTabId ?? Self.mainTabID, filePath: expanded)
                let verifyDiff = MultiLineDiff.createAndDisplayDiff(source: source, destination: patched, format: .ai)
                return "Applied diff to \(path)\n\n\(verifyDiff)"
            } catch {
                return "Error applying diff: \(error.localizedDescription). Recovery: re-read the file and create a new diff."
            }
        // List/search files (via User LaunchAgent - no TCC required)
        case "list_files":
            let rawPat = input["pattern"] as? String ?? "*.swift"
            // Reject wildcard-only patterns — too broad, suggest specific extension
            if rawPat == "*" || rawPat == "*.*" || rawPat.isEmpty {
                return "Error: pattern too broad. Recovery: use an extension like pattern:\"*.swift\" or pattern:\"*.xcodeproj\". For directories use read_dir."
            }
            let pat = CodingService.shellEscape(rawPat)
            let rawDir = input["path"] as? String ?? pf
            let displayDir = CodingService.trimHome(rawDir)
            let findCmd =
                "find . -maxdepth 8 \\( -type f -o -type d \\) -name \(pat)"
                + " ! -path '*/.*' ! -path '*/.build/*'"
                + " ! -path '*/.git/*' ! -path '*/.swiftpm/*'"
                + " ! -name '.DS_Store' ! -name '*.xcuserstate'"
                + " 2>/dev/null | sed 's|^\\./||' | sort | head -100"
            let result = await executeViaUserAgent(
                command: findCmd,
                workingDirectory: rawDir, silent: true)
            let raw = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty {
                return "No files found"
            }
            return """
                [project folder: \(displayDir)] \
                paths are relative to project folder
                \(CodingService.formatFileTree(raw))
                """
        case "search_files":
            let pat = CodingService.shellEscape(input["pattern"] as? String ?? "")
            let rawDir = input["path"] as? String ?? pf
            let displayDir = CodingService.trimHome(rawDir)
            let escapedDir = CodingService.shellEscape(rawDir)
            let result = await executeViaUserAgent(command: "grep -rn \(pat) \(escapedDir) 2>/dev/null | head -50")
            if result.output.isEmpty {
                return "No matches"
            }
            return """
                [project folder: \(displayDir)] \
                paths are relative to project folder
                \(result.output)
                """
        case "read_dir":
            let rawDir = input["path"] as? String ?? pf
            let displayDir = CodingService.trimHome(rawDir)
            let detail = (input["detail"] as? String ?? "slim") == "more"
            let expanded = (rawDir as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
                return "Error: path does not exist or is not a directory: \(displayDir)"
            }
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: expanded)) ?? [])
                .filter { !$0.hasPrefix(".") }
                .sorted()
            if names.isEmpty { return "Directory is empty: \(displayDir)" }
            if !detail { return "[project folder: \(displayDir)]\n" + names.joined(separator: "\n") }
            let rows = names.map { name -> String in
                let full = (expanded as NSString).appendingPathComponent(name)
                let attrs = try? FileManager.default.attributesOfItem(atPath: full)
                let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                let date = (attrs?[.modificationDate] as? Date)
                    .map { DateFormatter.readDirStamp.string(from: $0) } ?? "-"
                return "\(size)\t\(date)\t\(name)"
            }
            return "[project folder: \(displayDir)]\n" + rows.joined(separator: "\n")
        case "mkdir":
            let rawPath = input["path"] as? String ?? ""
            guard !rawPath.isEmpty else { return "Error: path is required for mkdir. Recovery: pass path:\"/dir/to/create\"." }
            let stripped = rawPath.hasPrefix("./") ? String(rawPath.dropFirst(2)) : rawPath
            let resolved = stripped.hasPrefix("/") || stripped.hasPrefix("~")
                ? (stripped as NSString).expandingTildeInPath
                : (pf as NSString).appendingPathComponent(stripped)
            let escaped = CodingService.shellEscape(resolved)
            let result = await executeViaUserAgent(command: "mkdir -p \(escaped) && echo 'Created: \(resolved)'")
            let out = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if out.hasPrefix("Created:") {
                // Never switch the tab's project folder into a hidden tree
                // (e.g. `.agent/subagents`) — that strips the Xcode tools.
                let hidden = URL(fileURLWithPath: resolved).pathComponents.contains { $0.hasPrefix(".") }
                if hidden { return out }
                if let tab = TabLogRouter.current { tab.projectFolder = resolved } else { projectFolder = resolved }
                return "\(out)\nProject folder set to: \(resolved)"
            }
            return out.isEmpty ? "Error creating directory" : out
        case "if_to_switch":
            let filePath = input["file_path"] as? String ?? ""
            return await Self.offMain { CodingService.convertIfToSwitch(path: filePath) }
        case "extract_function":
            let filePath = input["file_path"] as? String ?? ""
            let funcName = input["function_name"] as? String ?? ""
            let newFile = input["new_file"] as? String ?? ""
            return await Self.offMain {
                CodingService.extractFunctionToFile(
                    sourcePath: filePath,
                    functionName: funcName,
                    newFileName: newFile)
            }
        case "symbol_search":
            let query = input["query"] as? String ?? ""
            let path = input["path"] as? String ?? pf
            let exact = input["exact"] as? Bool ?? false
            guard !query.isEmpty else { return "Error: query is required" }
            let results = SymbolSearchService.search(query: query, in: path, exactMatch: exact)
            if results.isEmpty { return "No symbols found matching '\(query)'" }
            return results.prefix(50).map { r in
                "\(r.kind) \(r.name) — \(r.filePath):\(r.line)\n  \(r.signature)"
            }.joined(separator: "\n")
        // AST-based multi-file rename using Swift-Syntax
        case "refactor_rename":
            let oldName = input["old_name"] as? String ?? ""
            let newName = input["new_name"] as? String ?? ""
            let path = input["path"] as? String ?? pf
            guard !oldName.isEmpty && !newName.isEmpty else { return "Error: old_name and new_name required." }
            // Find all occurrences using symbol search
            let occurrences = SymbolSearchService.search(query: oldName, in: path, exactMatch: true)
            if occurrences.isEmpty { return "No symbols found matching '\(oldName)'" }
            // Perform rename across all files
            var renamedFiles: Set<String> = []
            var errors: [String] = []
            for occ in occurrences {
                let filePath = occ.filePath
                guard let data = FileManager.default.contents(atPath: filePath),
                      var content = String(data: data, encoding: .utf8) else { continue }
                let before = content
                // Word-boundary replacement to avoid partial matches
                let pattern = "\\b\(NSRegularExpression.escapedPattern(for: oldName))\\b"
                if let regex = try? NSRegularExpression(pattern: pattern) {
                    content = regex.stringByReplacingMatches(
                        in: content,
                        range: NSRange(content.startIndex..., in: content),
                        withTemplate: newName)
                }
                if content != before {
                    FileBackupService.shared.backup(filePath: filePath, tabID: selectedTabId ?? Self.mainTabID)
                    do {
                        try content.write(toFile: filePath, atomically: true, encoding: .utf8)
                        renamedFiles.insert((filePath as NSString).lastPathComponent)
                    } catch {
                        errors.append("\(filePath): \(error.localizedDescription)")
                    }
                }
            }
            if renamedFiles.isEmpty && errors.isEmpty { return "No changes needed — '\(oldName)' not found in source files." }
            var result = "Renamed '\(oldName)' → '\(newName)' in \(renamedFiles.count) file(s):\n"
            result += renamedFiles.sorted().joined(separator: "\n")
            if !errors.isEmpty { result += "\n\nErrors:\n" + errors.joined(separator: "\n") }
            return result
        // undo_edit
        case "undo_edit":
            let fp = input["file_path"] as? String ?? ""
            let expanded = (fp as NSString).expandingTildeInPath
            guard let original = DiffStore.shared.lastEdit(for: expanded) else {
                return "Error: no edit history for \(fp). Recovery: call file(action:\"restore\", file_path:\"\(fp)\") to recover the most recent FileBackupService snapshot, or git checkout if the file is in a repo."
            }
            let result = CodingService.undoEdit(path: fp, originalContent: original)
            if !result.hasPrefix("Error") { DiffStore.shared.clearEditHistory(for: expanded) }
            return result
        // restore_file — recover the most recent FileBackupService snapshot for a file
        case "restore_file":
            let fp = input["file_path"] as? String ?? ""
            let backupName = input["backup"] as? String
            let expanded = (fp as NSString).expandingTildeInPath
            let fileName = (expanded as NSString).lastPathComponent
            let tabID = selectedTabId ?? Self.mainTabID
            let backups = FileBackupService.shared.listBackups(tabID: tabID)
                .filter { $0.original == fileName }
            if let explicit = backupName {
                guard let match = backups.first(where: { ($0.backup as NSString).lastPathComponent == explicit }) else {
                    return "Error: backup '\(explicit)' not found for \(fileName). Recovery: call file(action:\"list_backups\", file_path:\"\(fp)\") to see available backups."
                }
                if FileBackupService.shared.restore(backupPath: match.backup, to: expanded) {
                    return "Restored \(fileName) from \(explicit)."
                }
                return "Error: failed to restore from \(explicit). Recovery: try a different backup via file(action:\"list_backups\", file_path:\"\(fp)\")."
            }
            guard let latest = backups.first else {
                return "Error: no backups found for \(fileName). Recovery: file backups are tab-scoped and 1-week TTL — try undo_edit if the change was very recent, or git checkout if the file is in a repo."
            }
            if FileBackupService.shared.restore(backupPath: latest.backup, to: expanded) {
                return "Restored \(fileName) from latest backup (\(latest.date))."
            }
            return "Error: failed to restore latest backup of \(fileName). Recovery: call file(action:\"list_backups\", file_path:\"\(fp)\") to see other backups, or use undo_edit if recent."
        // list_file_backups — show what's in the FileBackupService TTL store for this tab
        case "list_file_backups":
            let fp = input["file_path"] as? String ?? ""
            let expanded = (fp as NSString).expandingTildeInPath
            let fileName = (expanded as NSString).lastPathComponent
            let tabID = selectedTabId ?? Self.mainTabID
            let backups = FileBackupService.shared.listBackups(tabID: tabID)
                .filter { fileName.isEmpty || $0.original == fileName }
            if backups.isEmpty {
                return fileName.isEmpty
                    ? "No file backups in this tab."
                    : "No backups found for \(fileName)."
            }
            return backups.map { "\(($0.backup as NSString).lastPathComponent)  (\($0.date))" }.joined(separator: "\n")
        // rewind_task — undo EVERY file this task touched, as a unit
        case "rewind_task":
            let (restored, failed) = FileBackupService.shared.rewindTask()
            if restored.isEmpty && failed.isEmpty {
                return "No files were edited in this task — nothing to rewind."
            }
            var out = "Rewound \(restored.count) file(s) to their pre-task state:\n"
            out += restored.map { "  ✓ \($0)" }.joined(separator: "\n")
            if !failed.isEmpty {
                out += "\n\nFailed to rewind \(failed.count):\n"
                out += failed.map { "  ✗ \($0)" }.joined(separator: "\n")
                out += "\nRecovery: call file(action:\"list_file_backups\") and restore individually."
            }
            return out
        // task_edits — which files this task has mutated, with version counts
        case "task_edits":
            return FileBackupService.shared.taskEditSummary()
        // diff_and_apply
        case "diff_and_apply":
            let fp = input["file_path"] as? String ?? ""
            // Back up before diff_and_apply
            FileBackupService.shared.backup(filePath: fp, tabID: selectedTabId ?? Self.mainTabID)
            let dest = input["destination"] as? String ?? ""
            let source = input["source"] as? String
            let startLine = input["start_line"] as? Int
            let endLine = input["end_line"] as? Int
            let result = CodingService.diffAndApply(path: fp, source: source, destination: dest, startLine: startLine, endLine: endLine)
            if !result.output.hasPrefix("Error") && !result.output.hasPrefix("❌") {
                Self.recordFileEdit(tabID: selectedTabId ?? Self.mainTabID, filePath: (fp as NSString).expandingTildeInPath)
            }
            return result.output
        default:
            return nil
        }
    }

    /// Resolve `source` to an NSImage. Accepts "clipboard", "chat[:index]", or a file path.
    private func resolveImageSource(_ source: String) -> (image: NSImage?, label: String) {
        let s = source.lowercased()
        if s == "clipboard" || s == "pasteboard" {
            let img = NSPasteboard.general.readObjects(forClasses: [NSImage.self])?.first as? NSImage
            return (img, "clipboard")
        }
        if s == "chat" || s.hasPrefix("chat:") {
            var idx = 0
            if let colon = s.firstIndex(of: ":") {
                let tail = String(s[s.index(after: colon)...])
                idx = Int(tail) ?? 0
            }
            let imgs = selectedTabId.flatMap { tab(for: $0) }?.taskScopeImages ?? taskScopeImages
            guard imgs.indices.contains(idx) else {
                return (nil, "chat[\(idx)] (have \(imgs.count))")
            }
            return (imgs[idx], "chat[\(idx)]")
        }
        // Treat as a file path
        var path = (source as NSString).expandingTildeInPath
        if !path.hasPrefix("/"), !taskProjectFolder.isEmpty {
            path = (taskProjectFolder as NSString).appendingPathComponent(path)
        }
        guard FileManager.default.fileExists(atPath: path) else { return (nil, path) }
        return (NSImage(contentsOfFile: path), path)
    }

    /// Write an NSImage out to destination: clipboard or a file path (PNG/JPEG by extension).
    private func writeImage(_ image: NSImage, to destination: String) -> String {
        let d = destination.lowercased()
        if d == "clipboard" || d == "pasteboard" {
            NSPasteboard.general.clearContents()
            let ok = NSPasteboard.general.writeObjects([image])
            if ok { return "" }
            return "Error: clipboard write failed. Recovery: retry, or write to a file path instead of 'clipboard'."
        }
        var destPath = (destination as NSString).expandingTildeInPath
        // "chat" / "chat:N" isn't a real path — keep it out of the project folder (and git).
        if d == "chat" || d.hasPrefix("chat:") {
            destPath = "/tmp/chat.png"
        } else if !destPath.hasPrefix("/"), !taskProjectFolder.isEmpty {
            destPath = (taskProjectFolder as NSString).appendingPathComponent(destPath)
        }
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else {
            return "Error: could not encode source image. Recovery: try a different source or destination."
        }
        let ext = (destPath as NSString).pathExtension.lowercased()
        let fileType: NSBitmapImageRep.FileType = (ext == "jpg" || ext == "jpeg") ? .jpeg : .png
        guard let data = rep.representation(using: fileType, properties: [:]) else {
            return "Error: encoding as \(fileType == .jpeg ? "JPEG" : "PNG") failed. Recovery: use a .png or .jpg extension on dest."
        }
        let url = URL(fileURLWithPath: destPath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try data.write(to: url)
            return ""
        } catch {
            return "Error writing to \(destPath): \(error.localizedDescription). Recovery: check the directory is writable."
        }
    }

    /// copy_image dispatch body — used by the native-tool handler above. Returns a human-readable status string.
    func handleCopyImage(source: String, destination: String) async -> String {
        guard !source.isEmpty else {
            return "Error: source is required for copy_image. Pass source:\"clipboard\" | \"chat\" | \"chat:0\" | \"/abs/path.png\"."
        }
        let (img, srcLabel) = resolveImageSource(source)
        guard let image = img else {
            return "Error: no image available at \(srcLabel). Recovery: for source=\"clipboard\" copy an image first; for source=\"chat\" attach a screenshot; for a file path verify it exists and is PNG/JPEG."
        }
        let writeErr = writeImage(image, to: destination)
        if !writeErr.isEmpty { return writeErr }
        let destLabel = (destination.lowercased() == "clipboard" || destination.lowercased() == "pasteboard") ? "clipboard" : destination
        return "Copied image from \(srcLabel) to \(destLabel)."
    }
}
