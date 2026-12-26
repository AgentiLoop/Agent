import AgentAudit
@preconcurrency import Foundation

// MARK: - Muse Code Service
//
// Routes Agent!'s requests through the local Muse Code CLI (`muse serve`),
// never to api.meta.ai directly. The Muse Code subscription key is attested:
// "Muse Code subscriptions cover requests from the Muse Code client only"
// (403 client_attestation_denied), so the only supported path is to let the
// real client own every request. MSP (Muse Session Protocol) is
// newline-delimited JSON-RPC 2.0 over stdio:
//
//   spawn  `muse serve --no-session-log`
//   →      initialize {clientInfo:{name:"agent",version}}  →  initialized (notification)
//   →      session/start {commandId UUIDv7, workspaceRoot, modelId, config:{developerPrompt}}
//   →      turn/start    {commandId, sessionId, input:[{type:"text",text}]}
//   ←      item/completed (agentMessage), session/tokenUsage, turn/completed
//
// One long-lived `muse serve` process per service. Each send() starts a fresh
// ephemeral session (sessionDurability "ephemeral"), so history is carried
// entirely by Agent!'s message array, like every other provider.
//
// Tools: Agent!'s tool schemas are not forwarded as native Muse tools — Muse
// would run them itself. The model is told (developerPrompt) to emit tool
// calls as JSON lines in Agent!'s Anthropic shape (`{"type":"tool_use",…}`),
// which are parsed back into real tool_use blocks so the tool loop stays in
// Agent!, same as text-embedded tool calls on other providers.

// MARK: Errors

enum MuseError: LocalizedError {
    case notSignedIn
    case hostStartFailed(String)
    case protocolError(String)
    case turnFailed(String)
    case turnTimedOut
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "Muse Code is not signed in. Run `muse login` in Terminal, then retry."
        case .hostStartFailed(let why):
            return "Muse Code host failed to start: \(why)"
        case .protocolError(let why):
            return "Muse Code protocol error: \(why)"
        case .turnFailed(let why):
            return "Muse Code request failed: \(why)"
        case .turnTimedOut:
            return "Muse Code request timed out."
        case .cancelled:
            return "Muse Code request was cancelled."
        }
    }
}

// MARK: Connection

/// One `muse serve` child process plus the JSON-RPC router for its stdio.
/// Lock-based (not an actor) so the stdout readability handler can route
/// each line synchronously, in arrival order, from an arbitrary queue.
/// `NSLock.lock()` is `noasync`, so every lock touch lives in the sync helper
/// `sync { … }` — the async callers only call those helpers.
final class MuseHostConnection: @unchecked Sendable {
    private let lock = NSLock()
    private let process = Process()
    private let stdinHandle: FileHandle
    /// Held for the connection's lifetime: a released Pipe closes its fds,
    /// and `muse serve` exits when its stdout reader goes away.
    private let pipes: [Pipe]
    private let stderrTail = LockedTail(limit: 4096)

    private var nextID = 1
    private var lineBuffer = Data()
    private var pending: [Int: CheckedContinuation<Any, Error>] = [:]
    private var turns: [String: TurnRecord] = [:]
    private var exitError: Error?

    /// Per-turn accumulation: raw notification events plus the resumed result.
    private final class TurnRecord {
        var events: [[String: Any]] = []
        var done = false
        var completion: ((Result<[[String: Any]], Error>) -> Void)?
    }

    private init(stdin: Pipe, stdout: Pipe, stderr: Pipe) {
        self.stdinHandle = stdin.fileHandleForWriting
        self.pipes = [stdin, stdout, stderr]
    }

    /// Run `body` under the lock. Sync only — the only place lock()/unlock() is called.
    private func sync<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Spawn `muse serve`, complete the MSP handshake, return the live connection.
    static func start(museBinary: String) async throws -> MuseHostConnection {
        guard await MuseCodeAuth.isSignedIn else { throw MuseError.notSignedIn }

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let conn = MuseHostConnection(stdin: stdinPipe, stdout: stdoutPipe, stderr: stderrPipe)
        conn.process.executableURL = URL(fileURLWithPath: museBinary)
        conn.process.arguments = ["serve", "--no-session-log"]
        conn.process.standardInput = stdinPipe.fileHandleForReading
        conn.process.standardOutput = stdoutPipe.fileHandleForWriting
        conn.process.standardError = stderrPipe.fileHandleForWriting
        conn.process.terminationHandler = { [weak conn] _ in
            conn?.handleExit()
        }
        let tail = conn.stderrTail
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { tail.append(data) } else { handle.readabilityHandler = nil }
        }

        do {
            try conn.process.run()
        } catch {
            throw MuseError.hostStartFailed("could not launch `muse serve`: \(error.localizedDescription)")
        }

        // Route stdout lines: responses → pending requests, notifications → turn records.
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak conn] handle in
            guard let conn else { return }
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            conn.receive(data)
        }

        // MSP handshake: initialize → initialized. clientInfo.name must match ^[a-z0-9_]+$.
        do {
            _ = try await conn.request("initialize", params: [
                "clientInfo": ["name": "agent", "version": MuseCodeService.hostVersion]
            ])
        } catch {
            conn.shutdown()
            let stderr = tail.string
            throw MuseError.hostStartFailed("no handshake. \(stderr.isEmpty ? "Is the Muse CLI signed in?" : stderr)")
        }
        conn.notify("initialized", params: [:])
        return conn
    }

    private func handleExit() {
        let err = MuseError.hostStartFailed(
            "`muse serve` exited (status \(process.terminationStatus))\(stderrTail.string.isEmpty ? "" : ": " + stderrTail.string)")
        let (pend, active) = sync { () -> ([Int: CheckedContinuation<Any, Error>], [String: TurnRecord]) in
            exitError = err
            let pend = pending
            pending.removeAll()
            let active = turns
            turns.removeAll()
            return (pend, active)
        }
        for (_, c) in pend { c.resume(throwing: err) }
        for (_, r) in active {
            r.done = true
            r.completion?(.failure(err))
        }
    }

    /// Close the host: stdin EOF first so `muse serve` can exit cleanly, then SIGTERM.
    func shutdown() {
        try? stdinHandle.close()
        process.terminate()
    }

    private func receive(_ data: Data) {
        let lines: [Data] = sync { () -> [Data] in
            lineBuffer.append(data)
            var out: [Data] = []
            while let idx = lineBuffer.firstIndex(of: 0x0A) {
                out.append(lineBuffer[..<idx])
                lineBuffer.removeSubrange(...idx)
            }
            return out
        }
        for line in lines where !line.isEmpty {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            route(obj)
        }
    }

    private func route(_ obj: [String: Any]) {
        // Response (has id) → resume the matching pending request.
        if let id = obj["id"] as? Int {
            let cont: CheckedContinuation<Any, Error>? = sync { pending.removeValue(forKey: id) }
            guard let cont else { return } // response to a fire-and-forget
            if let errObj = obj["error"] as? [String: Any] {
                let msg = (errObj["message"] as? String) ?? "unknown error"
                cont.resume(throwing: MuseError.protocolError("code \(errObj["code"] ?? "?"): \(msg)"))
            } else {
                // `Any` is not Sendable — hand the continuation a boxed value.
                let value = MSPResult(value: obj["result"] ?? [:] as [String: Any])
                cont.resume(returning: value.value)
            }
            return
        }
        guard let method = obj["method"] as? String,
              let params = obj["params"] as? [String: Any] else { return }
        let sid = (params["sessionId"] as? String) ?? onlyTurnSession()
        guard let sid else { return }
        let finished: Bool = sync { () -> Bool in
            guard let record = turns[sid] else { return false }
            record.events.append(["method": method, "params": params])
            if method == "turn/completed" {
                record.done = true
                return true
            }
            return false
        }
        if finished {
            // The turn record is finished, but we keep it until the waiter
            // detaches so its events can still be read.
            let completion: ((Result<[[String: Any]], Error>) -> Void)? = sync { turns[sid]?.completion }
            let events: [[String: Any]] = sync { turns[sid]?.events ?? [] }
            sync { turns.removeValue(forKey: sid) }
            completion?(.success(events))
        }
    }

    /// Sessions without an explicit sessionId attribute (rare) → the only active turn.
    private func onlyTurnSession() -> String? {
        sync { turns.count == 1 ? turns.keys.first : nil }
    }

    /// Send a JSON-RPC command and await its response.
    func request(_ method: String, params: [String: Any]) async throws -> Any {
        let id: Int
        do {
            let failed: Error? = sync { exitError }
            if let failed { throw failed }
            id = sync { () -> Int in
                let id = nextID
                nextID += 1
                return id
            }
        }
        let msg: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        let data = (try? JSONSerialization.data(withJSONObject: msg)) ?? Data()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Any, Error>) in
            sync {
                pending[id] = cont
                writeLineLocked(data)
            }
            // 120 s guard for non-turn commands (session/start, model/list).
            Task.detached { [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                self?.failRequest(id, error: MuseError.turnTimedOut)
            }
        }
    }

    /// Fail a pending request (timeout). No-op once it has been answered.
    private func failRequest(_ id: Int, error: Error) {
        let cont: CheckedContinuation<Any, Error>? = sync { pending.removeValue(forKey: id) }
        cont?.resume(throwing: error)
    }

    /// Fire-and-forget JSON-RPC notification.
    func notify(_ method: String, params: [String: Any]) {
        let msg: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        guard let data = try? JSONSerialization.data(withJSONObject: msg) else { return }
        sync { writeLineLocked(data) }
    }

    /// Write one line to the host's stdin. Caller holds the lock (via `sync`).
    private func writeLineLocked(_ data: Data) {
        var line = data
        line.append(0x0A)
        stdinHandle.write(line)
    }

    /// Start a turn and wait for `turn/completed`, returning every event it collected.
    func runTurn(
        commandId: String,
        sessionId: String,
        input: [[String: Any]],
        timeout: TimeInterval
    ) async throws -> [[String: Any]] {
        let record = TurnRecord()
        sync { turns[sessionId] = record }

        // Ack first (invalid params surfaces as a normal error), then wait.
        _ = try await request("turn/start", params: [
            "commandId": commandId,
            "sessionId": sessionId,
            "input": input
        ])

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<TurnEventBox, Error>) in
                let already: Bool = sync { () -> Bool in
                    record.completion = { result in
                        // `[[String: Any]]` is not Sendable — box it for the crossing.
                        switch result {
                        case .success(let ev): cont.resume(returning: TurnEventBox(events: ev))
                        case .failure(let err): cont.resume(throwing: err)
                        }
                    }
                    return record.done
                }
                if already {
                    cont.resume(returning: TurnEventBox(events: record.events))
                } else {
                    Task.detached { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        self?.finishStalledTurn(sessionId: sessionId, error: MuseError.turnTimedOut)
                    }
                }
            }
        } onCancel: {
            Task.detached { [weak self] in
                self?.cancelTurn(sessionId: sessionId)
            }
        }.events
    }

    /// Settle a turn that never delivered `turn/completed` (timeout).
    private func finishStalledTurn(sessionId: String, error: Error) {
        let completion: ((Result<[[String: Any]], Error>) -> Void)? = sync { () -> ((Result<[[String: Any]], Error>) -> Void)? in
            guard let record = turns[sessionId], !record.done else { return nil }
            record.done = true
            turns.removeValue(forKey: sessionId)
            return record.completion
        }
        completion?(.failure(error))
    }

    /// Send `turn/cancel` and fail the local waiter.
    private func cancelTurn(sessionId: String) {
        let completion: ((Result<[[String: Any]], Error>) -> Void)? = sync { () -> ((Result<[[String: Any]], Error>) -> Void)? in
            guard let record = turns[sessionId], !record.done else { return nil }
            record.done = true
            turns.removeValue(forKey: sessionId)
            return record.completion
        }
        guard completion != nil else { return }
        notify("turn/cancel", params: ["commandId": Self.uuidv7(), "sessionId": sessionId])
        completion?(.failure(MuseError.cancelled))
    }

    deinit {
        try? stdinHandle.close()
        process.terminate()
    }

    /// MSP requires UUIDv7 command ids (a v4 uuid is rejected: "expected UUIDv7").
    static func uuidv7() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let ms = UInt64(Date().timeIntervalSince1970 * 1000)
        // 48-bit big-endian timestamp
        bytes[0] = UInt8((ms >> 40) & 0xFF)
        bytes[1] = UInt8((ms >> 32) & 0xFF)
        bytes[2] = UInt8((ms >> 24) & 0xFF)
        bytes[3] = UInt8((ms >> 16) & 0xFF)
        bytes[4] = UInt8((ms >> 8) & 0xFF)
        bytes[5] = UInt8(ms & 0xFF)
        var random = [UInt8](repeating: 0, count: 10)
        _ = SecRandomCopyBytes(kSecRandomDefault, 10, &random)
        for i in 0..<10 { bytes[6 + i] = random[i] }
        bytes[6] = (bytes[6] & 0x0F) | 0x70 // version 7
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // variant
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        func part(_ from: Int, _ to: Int) -> String {
            let a = hex.index(hex.startIndex, offsetBy: from)
            let z = hex.index(hex.startIndex, offsetBy: to)
            return String(hex[a..<z])
        }
        return "\(part(0,8))-\(part(8,12))-\(part(12,16))-\(part(16,20))-\(part(20,32))"
    }
}

/// A boxed non-Sendable JSON-RPC result. `Any` can't cross an isolation
/// boundary, so the route step stores the dictionary and the continuation
/// resumes with the unboxed value.
private struct MSPResult: @unchecked Sendable {
    let value: Any
}

/// Boxed turn-event array — `[[String: Any]]` is not Sendable.
private struct TurnEventBox: @unchecked Sendable {
    let events: [[String: Any]]
}

/// Boxed turn-input parts — `[[String: Any]]` is not Sendable.
private struct TurnInputBox: @unchecked Sendable {
    let parts: [[String: Any]]
}

/// Small thread-safe byte tail (stderr preview for host-start failures).
private final class LockedTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    func append(_ d: Data) {
        lock.lock()
        data.append(d)
        if data.count > limit { data.removeFirst(data.count - limit) }
        lock.unlock()
    }

    var string: String {
        lock.lock(); defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: Main service

@MainActor
final class MuseCodeService {
    let model: String
    let historyContext: String
    let userHome: String
    let userName: String
    let projectFolder: String
    let maxTokens: Int

    static let hostVersion = "1.1.113"

    var temperature: Double = 0.2

    /// Replaces the system prompt (CriticGate) — same field the other services expose.
    var overrideSystemPrompt: String?

    /// Advisory only — Muse picks its own thinking level.
    var reasoningEffort: String = ""

    /// Wall-clock cap on one turn (a turn can span several model calls).
    private static let turnTimeout: TimeInterval = 900

    private var host: MuseHostConnection?
    private var hostStartTask: Task<MuseHostConnection, Error>?

    init(
        model: String,
        historyContext: String = "",
        projectFolder: String = "",
        maxTokens: Int = 0
    ) {
        self.model = model
        self.historyContext = historyContext
        self.projectFolder = projectFolder
        self.maxTokens = maxTokens
        self.userHome = FileManager.default.homeDirectoryForCurrentUser.path
        self.userName = NSUserName()
    }

    /// Snapshot of the dynamic state blocks (memory / goal / tool outcomes /
    /// plan), frozen for this service's lifetime — services are rebuilt at task
    /// start and on provider fallback, and per-request reads invalidated the
    /// provider's prompt cache mid-task.
    private lazy var stateBlocks: String = MemoryStore.shared.contextBlock
        + GoalStateStore.shared.promptBlock
        + ToolOutcomeStore.shared.promptBlock
        + PlanStateStore.promptBlock(projectFolder: projectFolder)

    /// Agent!'s system prompt + the text-embedded tool-call contract.
    private var developerPrompt: String {
        var prompt = overrideSystemPrompt ?? SystemPromptService.shared.prompt(
            for: .museCode,
            userName: userName,
            userHome: userHome,
            projectFolder: projectFolder
        )
        if overrideSystemPrompt == nil {
            if !historyContext.isEmpty { prompt += historyContext }
            prompt += stateBlocks
        }
        prompt += "\n\n" + Self.toolCallContract
        return prompt
    }

    /// The model has no native tools here; it must emit Agent!'s tool calls as JSON lines.
    private static let toolCallContract = """
    You have no native tools in this environment. To use a tool, output a single JSON object on its own line:

    {"type":"tool_use","id":"call_1","name":"<tool name>","input":{…}}

    Use ONLY these tool names (never Muse's own tools such as muse.bash, muse.read, muse.edit):
    shell, file, xcode, search, fetch, applescript, accessibility, safari, done, spawn_agent, ask_user, plan, memory, index, agent_script, javascript, list_tools, skill, chat, git

    shell input: {"command":"..."}; file input: {"action":"read|write|edit|list","path":"..."}; search input: {"query":"..."}; fetch input: {"url":"..."}; done input: {"summary":"..."}.

    Emit one object per tool call, each on its own line, then stop and wait for the results. Never use any other tool mechanism.
    """

    private func ensureHost() async throws -> MuseHostConnection {
        if let host { return host }
        if let hostStartTask { return try await hostStartTask.value }
        guard let binary = MuseCodeAuth.museBinary() else {
            throw MuseError.hostStartFailed("Muse CLI not found. Install with: curl -fsSL https://dev.meta.ai/install.sh | bash")
        }
        let task = Task { try await MuseHostConnection.start(museBinary: binary) }
        hostStartTask = task
        do {
            let conn = try await task.value
            host = conn
            hostStartTask = nil
            return conn
        } catch {
            hostStartTask = nil
            throw error
        }
    }

    /// Drop a dead host so the next send respawns it.
    private func resetHost() {
        host = nil
        hostStartTask = nil
    }

    /// Flatten Agent!'s message array into one MSP turn input. Sessions are
    /// fresh per send, so the whole conversation rides in a single text part,
    /// role-labeled.
    private func buildTurnInput(_ messages: [[String: Any]]) -> [[String: Any]] {
        var transcript = ""
        for msg in LLMMessagePrefix.withFolderPrefix(messages, projectFolder: projectFolder) {
            guard let role = msg["role"] as? String else { continue }
            let body: String
            if let text = msg["content"] as? String {
                body = text
            } else if let blocks = msg["content"] as? [[String: Any]] {
                var parts: [String] = []
                for block in blocks {
                    switch block["type"] as? String {
                    case "text":
                        parts.append(block["text"] as? String ?? "")
                    case "tool_use":
                        if let data = try? JSONSerialization.data(withJSONObject: block),
                           let line = String(data: data, encoding: .utf8) {
                            parts.append("[assistant tool call] " + line)
                        }
                    case "tool_result":
                        let id = block["tool_use_id"] as? String ?? ""
                        let content = block["content"] as? String ?? ""
                        parts.append("[tool result for \(id)]\n\(content)")
                    default:
                        break
                    }
                }
                body = parts.joined(separator: "\n")
            } else {
                continue
            }
            if body.isEmpty { continue }
            transcript += "[\(role)] \(body)\n\n"
        }
        return [["type": "text", "text": transcript]]
    }

    /// Send a turn through the Muse host, converting the reply into Agent!'s
    /// Anthropic-shaped content array.
    func sendStreaming(
        messages: [[String: Any]],
        activeGroups: Set<String>? = nil,
        onDelta: @MainActor @Sendable @escaping (String) -> Void
    ) async throws
        -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int)
    {
        let workspaceRoot = projectFolder.isEmpty ? userHome : projectFolder
        do {
            let conn = try await ensureHost()
            var startParams: [String: Any] = [
                "commandId": MuseHostConnection.uuidv7(),
                "workspaceRoot": workspaceRoot,
                "approvalMode": "denyUnmatched",
                "config": ["developerPrompt": developerPrompt]
            ]
            if !model.isEmpty { startParams["modelId"] = model }
            let startResult = try await conn.request("session/start", params: startParams) as? [String: Any]
            guard let session = startResult?["session"] as? [String: Any],
                  let sessionId = session["sessionId"] as? String else {
                throw MuseError.protocolError("session/start returned no session")
            }
            let turnInput = TurnInputBox(parts: buildTurnInput(messages))
            let events = try await conn.runTurn(
                commandId: MuseHostConnection.uuidv7(),
                sessionId: sessionId,
                input: turnInput.parts,
                timeout: Self.turnTimeout
            )
            let parsed = Self.parseTurn(events)
            if !parsed.text.isEmpty { onDelta(parsed.text) }
            AuditLog.log(.api, "MuseCode: turn done stop=\(parsed.stopReason) in=\(parsed.inputTokens) out=\(parsed.outputTokens) tools=\(parsed.content.count)")
            return (parsed.content, parsed.stopReason, parsed.inputTokens, parsed.outputTokens)
        } catch {
            resetHost()
            throw error
        }
    }

    /// Compatibility `send` — same shape as ClaudeService.
    func send(
        messages: [[String: Any]],
        activeGroups: Set<String>? = nil
    ) async throws
        -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int)
    {
        try await sendStreaming(messages: messages, activeGroups: activeGroups, onDelta: { _ in })
    }

    /// Models the local Muse host will serve (for the Settings picker). Uses a
    /// one-shot host connection; empty when the host reports no catalog.
    static func fetchModelIDs() async throws -> [String] {
        guard let binary = MuseCodeAuth.museBinary() else { throw MuseError.hostStartFailed("Muse CLI not found") }
        let conn = try await MuseHostConnection.start(museBinary: binary)
        defer { conn.shutdown() }
        let result = try await conn.request("model/list", params: [:]) as? [String: Any]
        let groups = (result?["models"] as? [[String: Any]]) ?? []
        return groups.compactMap { $0["id"] as? String }
    }

    // MARK: Turn decoding

    /// Decode the collected MSP notifications into Agent!'s content shape.
    nonisolated static func parseTurn(_ events: [[String: Any]]) -> (
        content: [[String: Any]], stopReason: String, text: String,
        inputTokens: Int, outputTokens: Int
    ) {
        var text = ""
        var inputTokens = 0
        var outputTokens = 0
        var terminal = "completed"
        var failure: String?

        for event in events {
            let method = event["method"] as? String ?? ""
            let params = event["params"] as? [String: Any] ?? [:]
            switch method {
            case "item/completed":
                if let item = params["item"] as? [String: Any],
                   item["kind"] as? String == "agentMessage",
                   let t = item["text"] as? String {
                    text += t
                }
            case "session/tokenUsage":
                // `cumulative.promptTokens` is the server-derived counted-once
                // prompt total (cache convention already folded in).
                if let cum = params["cumulative"] as? [String: Any] {
                    inputTokens = (cum["promptTokens"] as? Int) ?? inputTokens
                    outputTokens = (cum["outputTokens"] as? Int) ?? outputTokens
                }
            case "turn/completed":
                terminal = (params["terminal"] as? String) ?? terminal
                if let err = params["error"] as? [String: Any] {
                    failure = (err["message"] as? String) ?? "unknown error"
                }
            default:
                break
            }
        }

        var content = Self.decodeContent(text)
        var stopReason = content.contains { ($0["type"] as? String) == "tool_use" } ? "tool_use" : "end_turn"
        if terminal != "completed" {
            stopReason = "error"
            if let failure {
                content.append(["type": "text", "text": "Muse Code turn \(terminal): \(failure)"])
            }
        }
        return (content, stopReason, text, inputTokens, outputTokens)
    }

    /// Split the reply text into text blocks and tool_use blocks (JSON lines).
    nonisolated static func decodeContent(_ text: String) -> [[String: Any]] {
        var content: [[String: Any]] = []
        var prose = ""
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("```") {
                prose += rawLine + "\n"
                continue
            }
            if let block = toolCall(from: line) {
                if !prose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    content.append(["type": "text", "text": prose])
                }
                prose = ""
                content.append(block)
            } else {
                prose += rawLine + "\n"
            }
        }
        if !prose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            content.append(["type": "text", "text": prose])
        }
        return content
    }

    /// Parse one `{"type":"tool_use",…}` line (also tolerating surrounding prose
    /// on the same line by scanning for the object).
    nonisolated static func toolCall(from line: String) -> [String: Any]? {
        guard let start = line.range(of: "{\"type\"")?.lowerBound else { return nil }
        guard let data = line[start...].data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["type"] as? String == "tool_use",
              let name = obj["name"] as? String, !name.isEmpty else { return nil }
        return [
            "type": "tool_use",
            "id": (obj["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? uuid(),
            "name": name.hasPrefix("muse.") ? String(name.dropFirst("muse.".count)) : name,
            "input": (obj["input"] as? [String: Any]) ?? [:]
        ]
    }

    private nonisolated static func uuid() -> String {
        "call_\(UUID().uuidString.lowercased().prefix(12))"
    }
}
