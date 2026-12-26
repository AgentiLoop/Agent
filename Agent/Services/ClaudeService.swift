import AgentLLM
import AgentAudit
@preconcurrency import Foundation
import AgentTools
import ImageIO

@MainActor
final class ClaudeService {
    let apiKey: String
    let model: String
    let endpointURL: URL

    private static let defaultBaseURL = URL(string: "https://api.anthropic.com/v1/messages") ?? URL(filePath: "/")
    private static let apiVersion = "2023-06-01"
    private let isLocalEndpoint: Bool
    /// True only when the endpoint host is localhost — gates the compact-prompt fallback.
    /// Why: LM Studio runs on tiny context windows so we shrink the system prompt;
    /// remote Anthropic-compat proxies (OpenRouter) have full Claude context, so they should get the full prompt.
    private let isLocalhostEndpoint: Bool

    // MARK: - Rate Limit Tracking
    // Delegated to LLMRateLimiter actor — see Services/LLMRateLimiter.swift.

    nonisolated private static func enforceRateLimit() async {
        await LLMRateLimiter.shared.enforce(provider: APIProvider.claude.rawValue)
    }


    let historyContext: String
    let userHome: String
    let userName: String
    let projectFolder: String
    /// Max output tokens. 0 = use default (16384). Claude API requires this field.
    let maxTokens: Int

    init(
        apiKey: String,
        model: String,
        historyContext: String = "",
        projectFolder: String = "",
        baseURL: String? = nil,
        maxTokens: Int = 0
    ) {
        self.apiKey = apiKey
        self.model = model
        self.endpointURL = baseURL.flatMap { URL(string: $0) } ?? Self.defaultBaseURL
        self.isLocalEndpoint = baseURL != nil
        let host = self.endpointURL.host ?? ""
        self.isLocalhostEndpoint = baseURL != nil
            && (host == "localhost" || host == "127.0.0.1" || host == "::1")
        self.maxTokens = maxTokens
        self.historyContext = historyContext
        self.userHome = FileManager.default.homeDirectoryForCurrentUser.path
        self.userName = NSUserName()
        self.projectFolder = projectFolder
    }

    /// When set, overrides the full system prompt (used for coding mode iterations 2+)
    var overrideSystemPrompt: String?

    /// Snapshot of the dynamic state blocks (memory / goal / tool outcomes /
    /// plan), taken on first use and frozen for this service's lifetime —
    /// services are rebuilt at task start and on provider fallback. Reading
    /// the live stores per request changed the system-prompt bytes mid-task
    /// (every goal tick, plan update, or memory append), invalidating the
    /// provider's prompt cache; mid-task changes still reach the model
    /// through those tools' own results.
    private lazy var stateBlocks: String = MemoryStore.shared.contextBlock
        + GoalStateStore.shared.promptBlock
        + ToolOutcomeStore.shared.promptBlock
        + PlanStateStore.promptBlock(projectFolder: projectFolder)

    var systemPrompt: String {
        if let override = overrideSystemPrompt { return override }
        if isLocalhostEndpoint {
            // Local Claude-protocol endpoints (LM Studio) bypass SystemPromptService — wrap with anti-hallucination rules to match other providers.
            return SystemPromptService.wrapWithCompactRules(
                AgentTools.compactSystemPrompt(userName: userName, userHome: userHome, projectFolder: projectFolder)
            )
        }
        return stableSystemPrompt + dynamicSystemSuffix
    }

    /// Static prefix of the system prompt — byte-identical across tasks for a
    /// given project folder, so it can carry its own cache breakpoint. Keeping
    /// it in a separate system block means the (large) base prompt stays cached
    /// even though historyContext/stateBlocks change on every new task.
    private var stableSystemPrompt: String {
        // The base prompt already carries the project folder ("Project: …") and
        // states that shells start there — no separate folder header needed.
        SystemPromptService.shared.prompt(for: .claude, userName: userName, userHome: userHome, projectFolder: projectFolder)
    }

    /// Per-task suffix: tab history context + frozen state snapshots. Changes
    /// between tasks — cached in its own block so a change here only re-prefills
    /// this suffix, not the whole system prompt.
    private var dynamicSystemSuffix: String { historyContext + stateBlocks }

    func tools(activeGroups: Set<String>? = nil, compact: Bool = false) -> [[String: Any]] {
        // No mode-based narrowing — every user-enabled tool flows through.
        // Local endpoints with tight context windows can disable groups via the UI.
        var t = AgentTools.claudeFormat(activeGroups: activeGroups, compact: compact, projectFolder: projectFolder)
        // Keep the spill cache pointed at the current project so restore_tool_result
        // reads back from the same .agent/toolcache the compactor wrote to.
        ToolResultCache.setProjectFolder(projectFolder)
        // Recovery for content compaction truncated. Defined here because AgentTools
        // is a remote package — this is the local seam for app-specific tools.
        t.append([
            "name": "restore_tool_result",
            "description":
                "Recover the FULL text of an earlier tool result that context compaction "
                + "truncated to a 3-line preview or '[cleared]'. Pass the tool_use_id shown "
                + "in the truncated block. Use this INSTEAD of re-reading a file you already "
                + "read earlier in this task.",
            "input_schema": [
                "type": "object",
                "properties": [
                    "tool_use_id": [
                        "type": "string",
                        "description": "The tool_use_id of the truncated tool result to restore."
                    ]
                ],
                "required": ["tool_use_id"]
            ]
        ])
        // Real Anthropic API: Claude's native web_search is the ONLY web search.
        // Remove the app's own search tool (sent as "search", or "web_search" on
        // some paths) so Claude can't pick it, and steer Safari away from plain searches.
        if !isLocalEndpoint {
            t.removeAll { ["web_search", "search"].contains($0["name"] as? String) }
            t = WebSearchBackend.steeringSafari(t, searchTool: "web_search")
            t.append([
                "type": "web_search_20250305",
                "name": "web_search"
            ])
        } else {
            t = WebSearchBackend.describingSearchTool(t)
            t = WebSearchBackend.steeringSafari(t, searchTool: "search")
        }
        // Persistent goal state + self-verification (app-local tool).
        t.append(contentsOf: AgentTools.localToolSchemas())
        return t
    }

    /// Old or cross-provider history can contain unsigned reasoning. It cannot
    /// be replayed as Claude thinking; preserve valid signed blocks unchanged.
    /// `dropSigned` removes signed and redacted thinking too.
    nonisolated static func removingUnsignedThinking(_ messages: [[String: Any]], dropSigned: Bool = false) -> [[String: Any]] {
        messages.compactMap { message in
            guard let blocks = message["content"] as? [[String: Any]] else { return message }
            let hasForeignKeys = blocks.contains { $0["reasoning_content"] != nil }
            let filtered = blocks.filter { block in
                if dropSigned, block["type"] as? String == "redacted_thinking" { return false }
                guard block["type"] as? String == "thinking" else { return true }
                guard !dropSigned, let signature = block["signature"] as? String else { return false }
                return !signature.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }.map { block in
                // DeepSeek stashes reasoning_content on blocks; Anthropic rejects extra keys.
                var b = block
                b.removeValue(forKey: "reasoning_content")
                return b
            }
            guard filtered.count != blocks.count || hasForeignKeys else { return message }
            guard !filtered.isEmpty else { return nil }
            var cleaned = message
            cleaned["content"] = filtered
            return cleaned
        }
    }

    /// A malformed model turn can record a garbage tool_use name (e.g. JSON or
    /// prose run together). Anthropic 400s on any history name over 200 chars,
    /// which bricks the whole conversation — replace such names so it replays.
    nonisolated static func sanitizingToolUseNames(_ messages: [[String: Any]]) -> [[String: Any]] {
        messages.map { message in
            guard let blocks = message["content"] as? [[String: Any]],
                  blocks.contains(where: { ($0["type"] as? String) == "tool_use" })
            else { return message }
            var changed = false
            let fixed = blocks.map { block -> [String: Any] in
                guard (block["type"] as? String) == "tool_use" else { return block }
                let name = block["name"] as? String ?? ""
                let valid = !name.isEmpty && name.count <= 200
                    && name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }
                guard !valid else { return block }
                changed = true
                var b = block
                b["name"] = "invalid_tool_name"
                return b
            }
            guard changed else { return message }
            var cleaned = message
            cleaned["content"] = fixed
            return cleaned
        }
    }

    /// A server-side tool call (`server_tool_use`, e.g. web_search) and its
    /// `*_tool_result` live in the SAME assistant message. A turn cut off between
    /// the two (pause_turn, max_tokens, dropped stream) records the call alone, and
    /// Anthropic then 400s on every later request ("`web_search` tool use … was
    /// found without a corresponding `web_search_tool_result` block"), which bricks
    /// the conversation. Drop the unpaired half so the history replays.
    nonisolated static func strippingUnpairedServerToolBlocks(_ messages: [[String: Any]]) -> [[String: Any]] {
        messages.compactMap { message in
            guard (message["role"] as? String) == "assistant",
                  let blocks = message["content"] as? [[String: Any]] else { return message }
            func isServerResult(_ block: [String: Any]) -> Bool {
                guard let type = block["type"] as? String else { return false }
                return type != "tool_result" && type.hasSuffix("_tool_result")
            }
            let useIds = Set(blocks.compactMap { $0["type"] as? String == "server_tool_use" ? $0["id"] as? String : nil })
            let resultIds = Set(blocks.compactMap { isServerResult($0) ? $0["tool_use_id"] as? String : nil })
            guard useIds != resultIds else { return message }
            let kept = blocks.filter { block in
                if block["type"] as? String == "server_tool_use" {
                    return (block["id"] as? String).map(resultIds.contains) ?? false
                }
                if isServerResult(block) {
                    return (block["tool_use_id"] as? String).map(useIds.contains) ?? false
                }
                return true
            }
            // Only thinking left → the turn carried nothing replayable; drop it.
            guard kept.contains(where: { !["thinking", "redacted_thinking"].contains($0["type"] as? String ?? "") }) else { return nil }
            var cleaned = message
            cleaned["content"] = kept
            return cleaned
        }
    }

    /// 

    /// Anthropic's per-image cap, measured on the base64 text (10 MB).
    nonisolated static let maxImageBase64Bytes = 10_485_760

    /// Scale a PNG down until its base64 form fits `limit`. Returns the data
    /// unchanged when it already fits, nil when it can't be decoded.
    nonisolated static func pngFittingImageLimit(_ data: Data, limit: Int = maxImageBase64Bytes) -> Data? {
        func base64Size(_ d: Data) -> Int { (d.count + 2) / 3 * 4 }
        guard base64Size(data) > limit else { return data }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        var edge = Double(max(width, height))
        var size = base64Size(data)
        while edge > 1 {
            edge = max(1, (edge * min(0.9, (Double(limit) / Double(size)).squareRoot() * 0.95)).rounded(.down))
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(edge),
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            let output = NSMutableData()
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }
            size = base64Size(output as Data)
            if size <= limit { return output as Data }
        }
        return nil
    }

    /// An image over the cap 400s every request that replays it ("image exceeds
    /// 10 MB maximum"), which bricks the conversation. Shrink such images, also
    /// inside tool results; one that can't be decoded becomes a text note.
    nonisolated static func shrinkingOversizedImages(_ messages: [[String: Any]], limit: Int = maxImageBase64Bytes) -> [[String: Any]] {
        func fit(_ blocks: [[String: Any]]) -> [[String: Any]] {
            blocks.map { block in
                var fixed = block
                if block["type"] as? String == "tool_result", let nested = block["content"] as? [[String: Any]] {
                    fixed["content"] = fit(nested)
                } else if block["type"] as? String == "image",
                          var source = block["source"] as? [String: Any],
                          let base64 = source["data"] as? String, base64.utf8.count > limit
                {
                    guard let data = Data(base64Encoded: base64), let png = pngFittingImageLimit(data, limit: limit) else {
                        return ["type": "text", "text": "[image omitted — too large to send]"]
                    }
                    source["data"] = png.base64EncodedString()
                    source["media_type"] = "image/png"
                    fixed["source"] = source
                }
                return fixed
            }
        }
        return messages.map { message in
            guard let blocks = message["content"] as? [[String: Any]] else { return message }
            var fixed = message
            fixed["content"] = fit(blocks)
            return fixed
        }
    }

    /// Strip orphan `tool_result` blocks (no matching `tool_use` in the prior
    /// assistant message). Anthropic returns 400 on these. Also drop user messages
    /// that become empty after stripping. Mirrors the logic in MessageSanitizer
    /// but runs at the request boundary so stale state can't reach the API.
    private func stripOrphanToolResults(_ messages: [[String: Any]]) -> [[String: Any]] {
        var result = messages
        var i = 0
        while i < result.count {
            guard (result[i]["role"] as? String) == "user",
                  var blocks = result[i]["content"] as? [[String: Any]]
            else { i += 1; continue }

            var validIds = Set<String>()
            if i > 0,
               (result[i - 1]["role"] as? String) == "assistant",
               let prev = result[i - 1]["content"] as? [[String: Any]]
            {
                for block in prev where (block["type"] as? String) == "tool_use" {
                    if let id = block["id"] as? String { validIds.insert(id) }
                }
            }

            var changed = false
            blocks.removeAll { block in
                guard (block["type"] as? String) == "tool_result",
                      let id = block["tool_use_id"] as? String
                else { return false }
                if validIds.contains(id) { return false }
                changed = true
                return true
            }
            if changed {
                if blocks.isEmpty {
                    result.remove(at: i)
                    continue
                }
                result[i]["content"] = blocks
            }
            i += 1
        }
        return result
    }

    /// Repair orphan `tool_use` blocks — an assistant message whose tool_use ids
    /// have no matching `tool_result` in the immediately-following user message.
    /// Anthropic 400s on these ("tool_use ids were found without tool_result
    /// blocks immediately after"). Rather than dropping the assistant turn,
    /// synthesize stub tool_results so the transcript stays legal. Runs at the
    /// request boundary, after stripOrphanToolResults (which can remove a user
    /// message entirely and thereby orphan the preceding tool_use).
    private func repairOrphanToolUse(_ messages: [[String: Any]]) -> [[String: Any]] {
        var result = messages
        var i = 0
        while i < result.count {
            guard (result[i]["role"] as? String) == "assistant",
                  let blocks = result[i]["content"] as? [[String: Any]]
            else { i += 1; continue }
            let toolUseIds: [String] = blocks.compactMap { block in
                guard (block["type"] as? String) == "tool_use" else { return nil }
                return block["id"] as? String
            }
            if toolUseIds.isEmpty { i += 1; continue }

            var paired = Set<String>()
            if i + 1 < result.count,
               (result[i + 1]["role"] as? String) == "user",
               let nextBlocks = result[i + 1]["content"] as? [[String: Any]]
            {
                for block in nextBlocks where (block["type"] as? String) == "tool_result" {
                    if let id = block["tool_use_id"] as? String { paired.insert(id) }
                }
            }
            let orphans = toolUseIds.filter { !paired.contains($0) }
            if orphans.isEmpty { i += 1; continue }

            let stubs: [[String: Any]] = orphans.map {
                [
                    "type": "tool_result",
                    "tool_use_id": $0,
                    "content": "[result unavailable — tool call was interrupted before a result was recorded]"
                ]
            }
            if i + 1 < result.count, (result[i + 1]["role"] as? String) == "user" {
                if var nextBlocks = result[i + 1]["content"] as? [[String: Any]] {
                    // tool_result blocks must lead the user message.
                    nextBlocks.insert(contentsOf: stubs, at: 0)
                    result[i + 1]["content"] = nextBlocks
                } else if let text = result[i + 1]["content"] as? String {
                    result[i + 1]["content"] = stubs + [["type": "text", "text": text]]
                } else {
                    result.insert(["role": "user", "content": stubs], at: i + 1)
                }
            } else {
                result.insert(["role": "user", "content": stubs], at: i + 1)
            }
            i += 1
        }
        return result
    }

    // The old withFolderPrefix mutated the newest user message per-request, which
    // changed already-sent message bytes on the next turn and defeated incremental
    // prompt caching. The folder is already in the system prompt and in the task's
    // first user message via newTaskPrefix, so no per-request mutation is needed.

    /// Mark the last content block of the newest user message with cache_control
    /// so the conversation body caches turn-over-turn (system prompt and tools
    /// carry their own breakpoints; Anthropic allows 4 total). Standard Anthropic
    /// multi-turn pattern — the marker moves forward each turn without
    /// invalidating prior-prefix cache hits.
    private func withMessageCacheBreakpoint(_ messages: [[String: Any]]) -> [[String: Any]] {
        guard !isLocalhostEndpoint else { return messages }
        var result = messages
        for i in stride(from: result.count - 1, through: 0, by: -1) {
            guard result[i]["role"] as? String == "user" else { continue }
            if let text = result[i]["content"] as? String {
                result[i]["content"] = [
                    ["type": "text", "text": text, "cache_control": ["type": "ephemeral"]]
                ]
            } else if var blocks = result[i]["content"] as? [[String: Any]], !blocks.isEmpty {
                let last = blocks.count - 1
                let type = blocks[last]["type"] as? String ?? ""
                if type == "text" || type == "tool_result" || type == "image" {
                    blocks[last]["cache_control"] = ["type": "ephemeral"]
                    result[i]["content"] = blocks
                }
            }
            break
        }
        return result
    }

    var temperature: Double = 0.2
    var compactTools: Bool = false
    /// Extended-thinking budget in tokens. 0 = disabled. When enabled the API
    /// requires temperature unset and max_tokens greater than the budget.
    var thinkingBudget: Int = 0

    /// Effort → budget mapping shared by every construction site.
    nonisolated static func thinkingBudget(forEffort effort: String) -> Int {
        switch effort {
        case "low": return 2048
        case "medium": return 8192
        case "high": return 16384
        default: return 0
        }
    }

    /// Apply thinking to a request body: budget, temperature removal, and a
    /// max_tokens floor above the budget.
    private func applyThinking(to body: inout [String: Any]) {
        guard thinkingBudget > 0, !isLocalhostEndpoint else { return }
        var thinking: [String: Any] = ["type": "enabled", "budget_tokens": thinkingBudget]
        if usesBindingControls {
            thinking["block_binding"] = ["prefix_mismatch_behavior": "drop_block"]
        }
        body["thinking"] = thinking
        body.removeValue(forKey: "temperature")
        let mt = body["max_tokens"] as? Int ?? 16384
        body["max_tokens"] = max(mt, thinkingBudget + 8192)
    }

    /// Models that returned the thinking prefix-check 400 ("The block is bound
    /// to a different conversation"). The system prompt's per-task suffix
    /// changes between tasks, so thinking blocks replayed from an earlier task
    /// no longer match it. Once a model reports that, the request is retried
    /// and mismatched blocks are dropped from then on instead of failing.
    private static var bindingMismatchModels: Set<String> = []

    private var dropsMismatchedThinking: Bool { Self.bindingMismatchModels.contains(model) }

    /// Server-side drop (`thinking.block_binding`) needs thinking on plus the
    /// beta header, which OpenRouter keys don't get; without it the thinking
    /// blocks are stripped client-side (see removingUnsignedThinking).
    private var usesBindingControls: Bool {
        dropsMismatchedThinking && thinkingBudget > 0 && !isLocalhostEndpoint
            && !Self.sanitizedCredential(apiKey).hasPrefix("sk-or-")
    }

    nonisolated static func isThinkingBindingError(_ error: Error) -> Bool {
        guard let agentError = error as? AgentError,
              case .apiError(let statusCode, let message) = agentError
        else { return false }
        return statusCode == 400 && message.contains("prefix_mismatch_behavior")
    }

    typealias Reply = (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int)

    /// Max times one turn is resumed after `pause_turn`.
    nonisolated static let maxPauseResumes = 5

    /// The paused assistant turn, sent back exactly as received. An unpaired
    /// trailing `server_tool_use` is legal here: the API runs it on resume.
    nonisolated static func pausedTurnMessages(_ paused: [[String: Any]]) -> [[String: Any]] {
        paused.isEmpty ? [] : [["role": "assistant", "content": paused]]
    }

    /// `pause_turn` means the API stopped a long server-tool turn part-way.
    /// Re-send with the partial turn until it finishes, and return one merged
    /// reply so a search call and its result land in the same assistant message.
    /// Input tokens are the last request's: callers use them as context size.
    static func resumingPausedTurns(_ request: @MainActor (_ paused: [[String: Any]]) async throws -> Reply) async throws -> Reply {
        var reply = try await request([])
        var resumes = 0
        while reply.stopReason == "pause_turn", resumes < maxPauseResumes, !reply.content.isEmpty,
              !reply.content.contains(where: { $0["type"] as? String == "tool_use" })
        {
            try Task.checkCancellation()
            resumes += 1
            AuditLog.log(.api, "[ClaudeService] pause_turn — resuming (\(resumes)/\(maxPauseResumes))")
            let next = try await request(reply.content)
            reply = (reply.content + next.content, next.stopReason, next.inputTokens, reply.outputTokens + next.outputTokens)
        }
        return reply
    }

    func send(
        messages: [[String: Any]],
        activeGroups: Set<String>? = nil
    ) async throws -> Reply {
        try await Self.resumingPausedTurns { paused in
            try await self.sendOnce(messages: messages, paused: paused, activeGroups: activeGroups)
        }
    }

    private func sendOnce(
        messages: [[String: Any]],
        paused: [[String: Any]],
        activeGroups: Set<String>?
    ) async throws -> Reply {
        guard isLocalEndpoint || !apiKey.isEmpty else { throw AgentError.noAPIKey }
        await Self.enforceRateLimit()

        let systemBlock: Any = isLocalEndpoint ? systemPrompt : Self.buildSystemBlock(
            stable: overrideSystemPrompt ?? stableSystemPrompt,
            dynamic: overrideSystemPrompt == nil ? dynamicSystemSuffix : "",
            credential: apiKey
        )

        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens > 0 ? maxTokens : 16384,
            // No "temperature" — newer Claude models reject it (400 "deprecated"),
            // and sendStreaming() already omits it.
            "system": systemBlock,
            "messages": withMessageCacheBreakpoint(repairOrphanToolUse(stripOrphanToolResults(Self.sanitizingToolUseNames(Self.strippingUnpairedServerToolBlocks(Self.removingUnsignedThinking(Self.shrinkingOversizedImages(messages), dropSigned: dropsMismatchedThinking && !usesBindingControls)))))) + Self.pausedTurnMessages(paused)
        ]
        // Skip tools only for actual localhost servers (LM Studio's Claude-compat
        // mode often mis-handles native Anthropic tool format). Remote
        // Anthropic-compat proxies like OpenRouter forward tools correctly.
        if !isLocalhostEndpoint {
            var toolDefs = tools(activeGroups: activeGroups, compact: compactTools)
            // Mark last tool with cache_control for prompt caching
            if !toolDefs.isEmpty {
                toolDefs[toolDefs.count - 1]["cache_control"] = isLocalEndpoint ? ["type": "ephemeral"] : Self.longCacheControl
            }
            body["tools"] = toolDefs
        }
        applyThinking(to: &body)

        // Serialize on main actor, then offload network I/O + parsing. .sortedKeys produces byte-stable JSON regardless of dict iteration order — required for prefix caching to hit.
        let bodyData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        do {
            return try await Self.performRequest(
                bodyData: bodyData,
                apiKey: apiKey,
                apiVersion: Self.apiVersion,
                url: endpointURL,
                thinkingEnabled: thinkingBudget > 0 && !isLocalhostEndpoint,
                bindingControls: usesBindingControls
            )
        } catch let error where Self.isThinkingBindingError(error) && !dropsMismatchedThinking {
            Self.bindingMismatchModels.insert(model)
            return try await sendOnce(messages: messages, paused: paused, activeGroups: activeGroups)
        }
    }

    /// Strip every whitespace / control character from a pasted credential.
    /// Terminals visually wrap long OAuth tokens across multiple lines; depending
    /// on the emulator and copy method, the paste can include `\n`, `\r`, spaces,
    /// or tabs. A bearer credential with any of those embedded breaks the
    /// `Authorization` header (Anthropic rejects with 401, and rapid rejections
    /// can cascade into 429 rate-limit responses per IP / account).
    nonisolated static func sanitizedCredential(_ raw: String) -> String {
        raw.unicodeScalars
            .filter { !CharacterSet.whitespacesAndNewlines.contains($0)
                    && !CharacterSet.controlCharacters.contains($0) }
            .map { String($0) }
            .joined()
    }

    /// True when `credential` is a Claude Code OAuth token (from
    /// `claude setup-token`) rather than a standard API key. OAuth tokens
    /// start with `sk-ant-oat01-`; API keys start with `sk-ant-api…`.
    nonisolated static func isOAuthToken(_ credential: String) -> Bool {
        sanitizedCredential(credential).hasPrefix("sk-ant-oat01-")
    }

    /// Claude Code's identity system prompt, retained after the experimental
    /// billing-context block for OAuth requests. API-key requests skip both.
    nonisolated static let claudeCodeIdentityPrompt =
        "You are Claude Code, Anthropic's official CLI for Claude."

    /// Build the `system` array. For OAuth credentials, prepend billing context
    /// and the Claude Code identity block for compatibility testing.
    /// The stable base and the per-task dynamic suffix are separate blocks,
    /// each with its own cache breakpoint — a new task only re-prefills the
    /// small dynamic suffix instead of the whole system prompt.
    /// Breakpoint budget: tools(1) + stable(1) + dynamic(1) + message(1) = 4 (Anthropic max).
    nonisolated static func buildSystemBlock(
        stable: String,
        dynamic: String,
        credential: String
    ) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        if isOAuthToken(credential) {
            // Captured client version/entrypoint only; cch was redacted in the capture.
            blocks.append([
                "type": "text",
                "text": "x-anthropic-billing-header: cc_version=2.1.999.391; cc_entrypoint=sdk-cli;"
            ])
            blocks.append(["type": "text", "text": claudeCodeIdentityPrompt])
        }
        blocks.append(["type": "text", "text": stable, "cache_control": longCacheControl])
        if !dynamic.isEmpty {
            blocks.append(["type": "text", "text": dynamic, "cache_control": ["type": "ephemeral"]])
        }
        return blocks
    }

    /// 1-hour cache breakpoint for the parts that are byte-identical across
    /// tasks (tools + stable system prompt), so a pause longer than the default
    /// 5-minute TTL doesn't re-write them. The per-task dynamic suffix and the
    /// per-turn message breakpoint stay at 5 min; Anthropic requires longer-TTL
    /// breakpoints to precede shorter ones, which tools → system → messages does.
    nonisolated static var longCacheControl: [String: Any] { ["type": "ephemeral", "ttl": "1h"] }

    /// Apply the correct auth headers for either an API key or an OAuth token.
    /// OAuth tokens use `Authorization: Bearer` + the `oauth-2025-04-20` beta
    /// header (alongside prompt-caching); API keys use `x-api-key`.
    nonisolated private static func applyAuthHeaders(
        on request: inout URLRequest,
        credential: String,
        apiVersion: String,
        thinkingEnabled: Bool = false, bindingControls: Bool = false
    ) {
        let clean = sanitizedCredential(credential)
        request.setValue(apiVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        // Interleaved thinking lets Claude 4+ models think between tool calls.
        let thinkingFlag = (thinkingEnabled ? ",interleaved-thinking-2025-05-14" : "")
            + (bindingControls ? ",thinking-binding-controls-2026-08-01" : "")
        if clean.hasPrefix("sk-ant-oat01-") {
            request.setValue("Bearer \(clean)", forHTTPHeaderField: "Authorization")
            // Fixed Claude Code client profile for OAuth compatibility testing.
            request.setValue("claude-cli/2.1.999 (external, cli)", forHTTPHeaderField: "User-Agent")
            request.setValue("cli", forHTTPHeaderField: "x-app")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("true", forHTTPHeaderField: "anthropic-dangerous-direct-browser-access")
            // All beta flags in a single comma-separated header value.
            request.setValue(
                "claude-code-20250219,oauth-2025-04-20,prompt-caching-2024-07-31,extended-cache-ttl-2025-04-11" + thinkingFlag,
                forHTTPHeaderField: "anthropic-beta"
            )
        } else if clean.hasPrefix("sk-or-") {
            // OpenRouter Anthropic-compat endpoint — wants Bearer auth, no Anthropic beta headers.
            request.setValue("Bearer \(clean)", forHTTPHeaderField: "Authorization")
        } else {
            request.setValue(clean, forHTTPHeaderField: "x-api-key")
            request.setValue("prompt-caching-2024-07-31,extended-cache-ttl-2025-04-11" + thinkingFlag, forHTTPHeaderField: "anthropic-beta")
        }
    }

    /// Network I/O and response parsing off the main thread
    nonisolated private static func performRequest(
        bodyData: Data, apiKey: String, apiVersion: String, url: URL, thinkingEnabled: Bool = false, bindingControls: Bool = false
    ) async throws -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyAuthHeaders(on: &request, credential: apiKey, apiVersion: apiVersion, thinkingEnabled: thinkingEnabled, bindingControls: bindingControls)
        request.httpBody = bodyData
        request.timeoutInterval = llmAPITimeout

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw AgentError.invalidResponse
        }

        guard httpResponse.statusCode == 200 else {
            // 429 = rate limit, 529 = Anthropic "Overloaded". Both include Retry-After header (integer seconds); record it so next call's enforceRateLimit pads the wait. Default 30s if header missing.
            await LLMRateLimiter.shared.recordIfRateLimited(httpResponse, provider: APIProvider.claude.rawValue, statusCodes: [429, 529])
            let errorBody = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw AgentError.apiError(statusCode: httpResponse.statusCode, message: errorBody)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              let stopReason = json["stop_reason"] as? String else
        {
            throw AgentError.invalidResponse
        }

        let usage = json["usage"] as? [String: Any]
        let inputTokens = usage?["input_tokens"] as? Int ?? 0
        let outputTokens = usage?["output_tokens"] as? Int ?? 0
        let cacheRead = usage?["cache_read_input_tokens"] as? Int ?? 0
        let cacheCreation = usage?["cache_creation_input_tokens"] as? Int ?? 0
        if cacheRead > 0 || cacheCreation > 0 {
            Task { @MainActor in
                TokenUsageStore.shared.recordCacheMetrics(read: cacheRead, creation: cacheCreation)
            }
        }

        return (content, stopReason, inputTokens, outputTokens)
    }

    // MARK: - Streaming

    /// Tier 9.3: fired the moment a `tool_use` block finishes streaming
    /// (id, name, raw input JSON) so the caller can start read-only tools
    /// before the rest of the response arrives. Server tools never fire it.
    typealias ToolUseHook = @Sendable (_ id: String, _ name: String, _ inputJSON: String) -> Void

    func sendStreaming(
        messages: [[String: Any]],
        activeGroups: Set<String>? = nil,
        onToolUse: ToolUseHook? = nil,
        onDoneSummary: (@Sendable (String, Bool) -> Void)? = nil,
        onTextDelta: @escaping @Sendable (String) -> Void
    ) async throws -> Reply {
        try await Self.resumingPausedTurns { paused in
            try await self.sendStreamingOnce(
                messages: messages,
                paused: paused,
                activeGroups: activeGroups,
                onToolUse: onToolUse,
                onDoneSummary: onDoneSummary,
                onTextDelta: onTextDelta
            )
        }
    }

    private func sendStreamingOnce(
        messages: [[String: Any]],
        paused: [[String: Any]],
        activeGroups: Set<String>?,
        onToolUse: ToolUseHook?,
        onDoneSummary: (@Sendable (String, Bool) -> Void)?,
        onTextDelta: @escaping @Sendable (String) -> Void
    ) async throws -> Reply {
        guard isLocalEndpoint || !apiKey.isEmpty else { throw AgentError.noAPIKey }
        await Self.enforceRateLimit()

        let systemBlock: Any = isLocalEndpoint ? systemPrompt : Self.buildSystemBlock(
            stable: overrideSystemPrompt ?? stableSystemPrompt,
            dynamic: overrideSystemPrompt == nil ? dynamicSystemSuffix : "",
            credential: apiKey
        )

        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens > 0 ? maxTokens : 16384,
            "system": systemBlock,
            "messages": withMessageCacheBreakpoint(repairOrphanToolUse(stripOrphanToolResults(Self.sanitizingToolUseNames(Self.strippingUnpairedServerToolBlocks(Self.removingUnsignedThinking(Self.shrinkingOversizedImages(messages), dropSigned: dropsMismatchedThinking && !usesBindingControls)))))) + Self.pausedTurnMessages(paused),
            "stream": true
        ]
        if !isLocalhostEndpoint {
            var toolDefs = tools(activeGroups: activeGroups, compact: compactTools)
            if !toolDefs.isEmpty {
                toolDefs[toolDefs.count - 1]["cache_control"] = isLocalEndpoint ? ["type": "ephemeral"] : Self.longCacheControl
            }
            body["tools"] = toolDefs
        }
        applyThinking(to: &body)

        // .sortedKeys for byte-stable prefix caching — see send() for rationale.
        let bodyData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        do {
            return try await Self.performStreamingRequest(
                bodyData: bodyData,
                apiKey: apiKey,
                apiVersion: Self.apiVersion,
                url: endpointURL,
                thinkingEnabled: thinkingBudget > 0 && !isLocalhostEndpoint,
                bindingControls: usesBindingControls,
                onToolUse: onToolUse,
                onDoneSummary: onDoneSummary,
                onTextDelta: onTextDelta
            )
        } catch let error where Self.isThinkingBindingError(error) && !dropsMismatchedThinking {
            // The 400 arrives before any stream event, so nothing was emitted yet.
            Self.bindingMismatchModels.insert(model)
            return try await sendStreamingOnce(
                messages: messages,
                paused: paused,
                activeGroups: activeGroups,
                onToolUse: onToolUse,
                onDoneSummary: onDoneSummary,
                onTextDelta: onTextDelta
            )
        }
    }

    /// The `summary` string so far in a still-streaming `done` input JSON, unescaped; nil before it starts.
    nonisolated static func partialSummary(_ json: String) -> String? {
        guard let key = json.range(of: "\"summary\""),
              let quote = json[key.upperBound...].firstIndex(of: "\"") else { return nil }
        var raw = Substring(json[json.index(after: quote)...])
        var escaped = false
        if let end = raw.firstIndex(where: { c in
            defer { escaped = !escaped && c == "\\" }
            return !escaped && c == "\""
        }) { raw = raw[..<end] }
        // A fragment can end mid-escape ("\" or "\u00"); trim until it decodes.
        for cut in 0...min(5, raw.count) {
            if let s = try? JSONDecoder().decode(String.self, from: Data("\"\(raw.dropLast(cut))\"".utf8)) { return s }
        }
        return nil
    }

    nonisolated private static func performStreamingRequest(
        bodyData: Data, apiKey: String, apiVersion: String, url: URL,
        thinkingEnabled: Bool = false, bindingControls: Bool = false,
        onToolUse: ToolUseHook? = nil,
        onDoneSummary: (@Sendable (String, Bool) -> Void)? = nil,
        onTextDelta: @escaping @Sendable (String) -> Void
    ) async throws -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyAuthHeaders(on: &request, credential: apiKey, apiVersion: apiVersion, thinkingEnabled: thinkingEnabled, bindingControls: bindingControls)
        request.httpBody = bodyData
        request.timeoutInterval = llmAPITimeout

        let (bytes, response) = try await URLSession.shared.bytes(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw AgentError.invalidResponse
        }

        guard httpResponse.statusCode == 200 else {
            // 429/529 Retry-After capture — see performRequest for rationale.
            await LLMRateLimiter.shared.recordIfRateLimited(httpResponse, provider: APIProvider.claude.rawValue, statusCodes: [429, 529])
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }
            let errorBody = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            throw AgentError.apiError(statusCode: httpResponse.statusCode, message: errorBody)
        }

        var contentBlocks: [[String: Any]] = []
        var currentTextBlock = ""
        var currentToolId = ""
        var currentToolName = ""
        var currentToolJson = ""
        var currentThinking = ""
        var currentThinkingSignature = ""
        var stopReason = ""
        var inToolUse = false
        var inServerToolUse = false
        var inThinking = false
        var pendingServerResult: [String: Any]?
        var inputTokens = 0
        var outputTokens = 0

        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data: ") else { continue }
            let jsonStr = String(line.dropFirst(6))
            guard let data = jsonStr.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { continue }

            switch type {
            case "error":
                // Mid-stream API error (overloaded_error, rate_limit_error, …).
                // Without this it fell into `default` and looked like a normal
                // truncated completion.
                let err = event["error"] as? [String: Any]
                let msg = err?["message"] as? String ?? jsonStr
                let kind = err?["type"] as? String ?? "error"
                throw AgentError.apiError(statusCode: kind == "overloaded_error" ? 529 : 500, message: "\(kind): \(msg)")

            case "message_start":
                if let message = event["message"] as? [String: Any],
                   let usage = message["usage"] as? [String: Any]
                {
                    inputTokens = usage["input_tokens"] as? Int ?? 0
                    // Track prompt cache metrics
                    let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
                    let cacheCreation = usage["cache_creation_input_tokens"] as? Int ?? 0
                    if cacheRead > 0 || cacheCreation > 0 {
                        Task { @MainActor in
                            TokenUsageStore.shared.recordCacheMetrics(read: cacheRead, creation: cacheCreation)
                        }
                    }
                }

            case "content_block_start":
                if let block = event["content_block"] as? [String: Any],
                   let blockType = block["type"] as? String
                {
                    if blockType == "text" {
                        currentTextBlock = ""
                        inToolUse = false
                        inServerToolUse = false
                        onDoneSummary?("", false) // avatar speaks reply text as it streams, too
                    } else if blockType == "thinking" {
                        currentThinking = ""
                        currentThinkingSignature = ""
                        inThinking = true
                        inToolUse = false
                        inServerToolUse = false
                        // Surface thinking in the LLM Output HUD so the user sees
                        // progress instead of a frozen spinner during long thinking runs.
                        onTextDelta("🧠 ")
                    } else if blockType == "redacted_thinking" {
                        // Arrives complete — must be passed back unmodified.
                        contentBlocks.append(block)
                    } else if blockType == "tool_use" {
                        currentToolId = block["id"] as? String ?? ""
                        currentToolName = block["name"] as? String ?? ""
                        currentToolJson = ""
                        inToolUse = true
                        inServerToolUse = false
                        // Tool-only responses previously streamed invisibly (args are
                        // input_json_delta) — announce the call so the UI shows life.
                        onTextDelta("⚙️ \(currentToolName)")
                        if currentToolName == "done" { onDoneSummary?("", true) }
                    } else if blockType == "server_tool_use" {
                        currentToolId = block["id"] as? String ?? ""
                        currentToolName = block["name"] as? String ?? ""
                        currentToolJson = ""
                        inToolUse = true
                        inServerToolUse = true
                        onTextDelta("⚙️ \(currentToolName)")
                    } else if blockType == "web_search_tool_result" {
                        pendingServerResult = block
                    }
                }

            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any],
                   let deltaType = delta["type"] as? String
                {
                    if deltaType == "text_delta", let text = delta["text"] as? String {
                        currentTextBlock += text
                        onTextDelta(text)
                        onDoneSummary?(currentTextBlock, false)
                    } else if deltaType == "input_json_delta", let json = delta["partial_json"] as? String {
                        currentToolJson += json
                        if currentToolName == "done", let onDoneSummary, let s = partialSummary(currentToolJson) { onDoneSummary(s, true) }
                    } else if deltaType == "thinking_delta", let text = delta["thinking"] as? String {
                        currentThinking += text
                        // Stream thinking live — display-only; the signed thinking
                        // block passed back to the API is built from currentThinking.
                        onTextDelta(text)
                    } else if deltaType == "signature_delta", let sig = delta["signature"] as? String {
                        currentThinkingSignature += sig
                    }
                }

            case "content_block_stop":
                if inThinking {
                    // Signature must ride along — the API verifies it when the
                    // block is passed back on the next turn.
                    contentBlocks.append([
                        "type": "thinking",
                        "thinking": currentThinking,
                        "signature": currentThinkingSignature
                    ])
                    currentThinking = ""
                    currentThinkingSignature = ""
                    inThinking = false
                } else if inToolUse {
                    let input: [String: Any]
                    if let parsed = try? JSONSerialization.jsonObject(with: Data(currentToolJson.utf8)) as? [String: Any] {
                        input = parsed
                    } else {
                        AuditLog.log(
                            .api,
                            "[ClaudeService] Failed to parse tool args for \(currentToolName): \(currentToolJson.prefix(200))"
                        )
                        input = [:]
                    }
                    let blockType = inServerToolUse ? "server_tool_use" : "tool_use"
                    contentBlocks.append([
                        "type": blockType,
                        "id": currentToolId,
                        "name": currentToolName,
                        "input": input
                    ])
                    // Tier 9.3: the block is complete — let the caller start it now.
                    if !inServerToolUse, !currentToolId.isEmpty {
                        onToolUse?(currentToolId, currentToolName, currentToolJson)
                    }
                    currentToolName = ""
                    currentToolId = ""
                    currentToolJson = ""
                    inToolUse = false
                    inServerToolUse = false
                } else if let result = pendingServerResult {
                    contentBlocks.append(result)
                    pendingServerResult = nil
                } else if !currentTextBlock.isEmpty {
                    contentBlocks.append(["type": "text", "text": currentTextBlock])
                    currentTextBlock = ""
                }

            case "message_delta":
                if let delta = event["delta"] as? [String: Any],
                   let reason = delta["stop_reason"] as? String
                {
                    stopReason = reason
                }
                if let usage = event["usage"] as? [String: Any] {
                    outputTokens = usage["output_tokens"] as? Int ?? outputTokens
                }

            default:
                break
            }
        }

        return (contentBlocks, stopReason, inputTokens, outputTokens)
    }
}
