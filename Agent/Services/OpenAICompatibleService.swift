import AgentLLM
import AgentAudit
@preconcurrency import Foundation
import AgentTools

/// Unified service for OpenAI and Hugging Face Inference API (both use OpenAI chat completions format with SSE streaming).
/// Pure helpers for OpenAI-compatible tool-call IDs and text-embedded tool-call detection (testable).
enum OpenAIToolCallParsing {
    /// Generate a 9-char alphanumeric tool call ID compatible with all providers (including Mistral).
    nonisolated static func shortToolId() -> String {
        let chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        return String((0..<9).map { _ in chars.randomElement()! })
    }

    /// Sanitize an existing tool call ID to 9 alphanumeric chars.
    /// Longer IDs are hashed (not prefix-truncated) so parallel calls sharing a
    /// prefix (e.g. "call_01a0d…1" / "call_01a0d…2") don't collapse into one ID.
    nonisolated static func sanitizeToolId(_ id: String) -> String {
        let clean = String(id.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        if clean.count == 9, clean == id { return clean }
        if clean.count >= 9 {
            // FNV-1a 64-bit over the full original ID → 9 base62 chars (deterministic)
            var hash: UInt64 = 0xcbf29ce484222325
            for byte in id.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x100000001b3
            }
            let chars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
            var out = ""
            for _ in 0..<9 {
                out.append(chars[Int(hash % 62)])
                hash /= 62
            }
            return out
        }
        // Pad if too short
        return clean + shortToolId().prefix(9 - clean.count)
    }

    /// Check if a line is a raw JSON tool call (e.g. {"name": "...", "arguments": {...}})
    /// that vLLM/Qwen outputs as text content instead of native tool_calls.
    nonisolated static func isToolCallJSON(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.contains("\"name\""),
              trimmed.contains("\"arguments\"") else { return false }
        // Verify it actually parses as JSON with name + arguments keys
        if let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           obj["name"] is String, obj["arguments"] != nil
        {
            return true
        }
        return false
    }
}

private func shortToolId() -> String { OpenAIToolCallParsing.shortToolId() }
private func sanitizeToolId(_ id: String) -> String { OpenAIToolCallParsing.sanitizeToolId(id) }

@MainActor
final class OpenAICompatibleService {
    let apiKey: String
    let model: String
    let baseURL: URL
    let supportsVision: Bool
    let provider: APIProvider
    var temperature: Double = 0.2
    /// Passed through as `reasoning_effort` when non-empty ("low"/"medium"/"high").
    /// Opt-in via the Reasoning setting — providers that reject the param surface
    /// the error and the user turns it off.
    var reasoningEffort: String = ""

    /// Real OpenAI goes through `/v1/responses`. Current OpenAI models
    /// (gpt-6-astra) reject function tools on `/v1/chat/completions` unless
    /// `reasoning_effort` is "none" — and then reject "none" as unsupported —
    /// so chat/completions is a dead end for tool use. Responses accepts tools
    /// with reasoning on or off. Other OpenAI-compatible providers keep
    /// chat/completions.
    private var usesResponsesAPI: Bool {
        (provider == .openAI && !isNativeFormat) || provider == .museCode
    }

    /// Muse Code subscription keys are gated by the declared tool names, not
    /// by the client identity (headers, user agent and system prompt change
    /// nothing): a flat `function` tool whose name collides with a Muse Code
    /// builtin returns 403 client_attestation_denied. The fix used by the Muse
    /// adapter family (opencode-muse-auth ADAPTER_CONTRACT v3) keeps the flat
    /// shape and aliases only the colliding names on the way out
    /// (`client_<name>`), restoring them in the response and in replayed
    /// `function_call` history.
    private var isMuseCode: Bool { provider == .museCode }
    /// Tool names reserved by Muse Code (each probed against api.meta.ai
    /// individually on 2026-10-30).
    private nonisolated static let museReservedToolNames: Set<String> = [
        "workflow", "read_file", "write_file", "edit_file", "bash", "bash_input",
        "search", "web_search", "web_fetch", "powershell", "powershell_input",
        "read_memory", "add_memory", "edit_memory", "read_skill", "write_todos",
        "monitor", "work_status", "work_list", "work_stop", "snooze_reminder",
        "apply_patch", "shell", "create_goal", "get_goal", "update_goal",
        "report_progress", "request_user_input", "cron_create", "cron_delete",
        "cron_list", "send_session_message", "list_peer_sessions",
        "subagent_send_message", "subagent_cancel", "subagent_spawn",
        "subagent_status", "subagent_wait", "subagent_read_result", "tool_search"
    ]
    private nonisolated static let museAliasPrefix = "client_"
    private static let museUserAgent = "muse-build/1.5.5 (non-interactive; macos-aarch64; build 97bcc8b0940365566df0f0c523e0b6eebed38c68)"
    private static let museHeaders: [String: String] = [
        "x-client-id": "tbh:exec",
        "x-tbh-contributor-mode": "1",
        "x-tbh-agent-role": "main",
        "x-api-version": "1.0.0"
    ]

    /// `/v1/chat/completions` → `/v1/responses` on the configured host.
    private var responsesURL: URL {
        let s = baseURL.absoluteString
        guard let range = s.range(of: "/chat/completions") else { return baseURL }
        return URL(string: s.replacingCharacters(in: range, with: "/responses")) ?? baseURL
    }
    var compactTools: Bool = false
    /// Key name for the messages array in the request body.
    /// OpenAI uses "messages", LM Studio Native uses "input".
    let messagesKey: String

    let historyContext: String
    let userHome: String
    let userName: String
    let projectFolder: String
    /// Max output tokens. 0 = omit (let provider decide).
    let maxTokens: Int

    // MARK: - Rate Limiting
    // Delegated to LLMRateLimiter actor — see Services/LLMRateLimiter.swift.

    /// Clear stale 429 backoff for a provider so a new task doesn't inherit it.
    nonisolated static func clearRetryAfter(for provider: APIProvider) async {
        await LLMRateLimiter.shared.clearRetryAfter(provider: provider.rawValue)
    }

    init(
        apiKey: String, model: String, baseURL: String,
        supportsVision: Bool = false, historyContext: String = "",
        projectFolder: String = "", provider: APIProvider,
        messagesKey: String = "messages", maxTokens: Int = 0
    ) {
        self.apiKey = apiKey
        self.model = model
        self.baseURL = URL(string: baseURL) ?? URL(filePath: "/")
        self.supportsVision = supportsVision
        self.provider = provider
        self.messagesKey = messagesKey
        self.maxTokens = maxTokens
        self.historyContext = historyContext
        self.userHome = FileManager.default.homeDirectoryForCurrentUser.path
        self.userName = NSUserName()
        self.projectFolder = projectFolder
    }

    /// LM Studio models use compact prompt to fit small context windows
    private var isLMStudio: Bool { provider == .lmStudio }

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
        if isLMStudio {
            // LM Studio bypasses SystemPromptService — wrap with anti-hallucination rules to match disk-seeded prompts.
            return SystemPromptService.wrapWithCompactRules(
                AgentTools.compactSystemPrompt(userName: userName, userHome: userHome, projectFolder: projectFolder)
            )
        }
        var prompt = SystemPromptService.shared.prompt(
            for: provider,
            userName: userName,
            userHome: userHome,
            projectFolder: projectFolder
        )
        if supportsVision {
            prompt += "\nYou have VISION. When images are attached, you can see and analyze them."
        }
        if !historyContext.isEmpty {
            prompt += historyContext
        }
        prompt += stateBlocks
        return prompt
    }

    func tools(activeGroups: Set<String>? = nil, compact: Bool = false) -> [[String: Any]] {
        // No mode-based narrowing — every user-enabled tool flows through.
        // Local endpoints with tight context windows can disable groups via the UI.
        // Keep the spill cache pointed at the current project so restore_tool_result
        // reads back from the same .agent/toolcache the compactor wrote to.
        ToolResultCache.setProjectFolder(projectFolder)
        // Fix the package's stale "via Tavily" search description and keep Safari off plain searches.
        let defs = WebSearchBackend.steeringSafari(WebSearchBackend.describingSearchTool(
            AgentTools.ollamaTools(for: provider, activeGroups: activeGroups, compact: compact, projectFolder: projectFolder)
            + AgentTools.localOllamaTool().filter { ($0["function"] as? [String: Any])?["name"] as? String == "mcp" }
        ), searchTool: provider == .dashscope || provider == .qwen || provider == .qwenCoder ? "web_search" : "search")
        // DashScope rejects the reserved function name "search" (400 InvalidParameter:
        // "Tool names are not allowed to be [search]"). Send it as "web_search", which
        // ToolDispatch already handles directly — no reverse mapping needed.
        guard provider == .dashscope || provider == .qwen || provider == .qwenCoder else { return defs }
        return defs.map { tool in
            guard var fn = tool["function"] as? [String: Any], fn["name"] as? String == "search" else { return tool }
            fn["name"] = "web_search"
            var renamed = tool
            renamed["function"] = fn
            return renamed
        }
    }

    /// Prepend project folder to the last user message (only on first message).
    private func withFolderPrefix(_ messages: [[String: Any]]) -> [[String: Any]] {
        // Skip if folder is in system prompt already (iteration 1) or short prompt (iteration 2+)
        guard messages.count <= 1 else { return messages }
        return LLMMessagePrefix.withFolderPrefix(messages, projectFolder: projectFolder)
    }

    /// All tools every iteration — compact descriptions in coding mode.
    func toolsForIteration(_ messages: [[String: Any]], activeGroups: Set<String>? = nil) -> [[String: Any]] {
        // Tools are byte-stable across iterations now (the old condensed/full _tool-name swap
        // was removed in 2.38.0 because canonical names no longer carry the suffix).
        return tools(activeGroups: activeGroups, compact: compactTools)
    }

    /// Set to true when a tool call fails — next turn sends full _tool names, then resets.
    var needsFullToolNames: Bool = false

    /// Convert Claude-format messages to OpenAI chat messages. Full system
    /// prompt every turn — providers cache automatically via byte-stable prefix.
    private func convertMessages(_ messages: [[String: Any]]) -> [[String: Any]] {
        let prompt = systemPrompt
        var chatMessages: [[String: Any]] = [
            ["role": "system", "content": prompt]
        ]
        // Track tool call ID → name mapping for tool response "name" field (required by Mistral)
        var toolIdToName: [String: String] = [:]

        for msg in withFolderPrefix(messages) {
            guard let role = msg["role"] as? String else { continue }

            if role == "user" {
                if let text = msg["content"] as? String {
                    chatMessages.append(["role": "user", "content": text])
                } else if let blocks = msg["content"] as? [[String: Any]] {
                    let isToolResults = blocks.first?["type"] as? String == "tool_result"
                    if isToolResults {
                        for block in blocks {
                            guard let toolUseId = block["tool_use_id"] as? String,
                                  let content = block["content"] as? String else { continue }
                            let sanitizedId = sanitizeToolId(toolUseId)
                            var toolMsg: [String: Any] = [
                                "role": "tool",
                                "tool_call_id": sanitizedId,
                                "content": content
                            ]
                            // Add "name" field — required by Mistral and Gemini
                            let toolName = toolIdToName[toolUseId] ?? toolIdToName[sanitizedId] ?? (block["name"] as? String) ?? "tool"
                            toolMsg["name"] = toolName
                            chatMessages.append(toolMsg)
                        }
                    } else {
                        // Content blocks (text + images) — use OpenAI multipart content
                        var contentParts: [[String: Any]] = []
                        let imageBlocks = blocks.filter { $0["type"] as? String == "image" }
                        AuditLog.log(
                            .api,
                            "convertMessages: \(blocks.count) blocks, \(imageBlocks.count) images, supportsVision=\(supportsVision)"
                        )
                        for block in blocks {
                            if block["type"] as? String == "text",
                               let t = block["text"] as? String
                            {
                                contentParts.append(["type": "text", "text": t])
                            } else if supportsVision,
                                      block["type"] as? String == "image",
                                      let source = block["source"] as? [String: Any],
                                      let base64 = source["data"] as? String
                            {
                                let mediaType = source["media_type"] as? String ?? "image/png"
                                AuditLog.log(.api, "convertMessages: adding image \(base64.count) chars, mediaType=\(mediaType)")
                                contentParts.append([
                                    "type": "image_url",
                                    "image_url": [
                                        "url": "data:\(mediaType);base64,\(base64)"
                                    ] as [String: Any]
                                ])
                            }
                        }
                        if contentParts.isEmpty {
                            contentParts.append(["type": "text", "text": "(image was attached but this model does not support vision)"])
                        }
                        chatMessages.append(["role": "user", "content": contentParts])
                    }
                }
            } else if role == "assistant" {
                if let text = msg["content"] as? String {
                    chatMessages.append(["role": "assistant", "content": text])
                } else if let blocks = msg["content"] as? [[String: Any]] {
                    var textParts = ""
                    var toolCalls: [[String: Any]] = []

                    for block in blocks {
                        let blockType = block["type"] as? String
                        if blockType == "text", let t = block["text"] as? String {
                            textParts += t
                        } else if blockType == "tool_use" {
                            let rawId = block["id"] as? String ?? shortToolId()
                            let callId = sanitizeToolId(rawId)
                            let name = block["name"] as? String ?? ""
                            // Track ID → name for tool response messages
                            toolIdToName[rawId] = name
                            toolIdToName[callId] = name
                            let input = block["input"] as? [String: Any] ?? [:]
                            // OpenAI expects arguments as a JSON string
                            let argsString: String
                            if let data = try? JSONSerialization.data(withJSONObject: input),
                               let str = String(data: data, encoding: .utf8)
                            {
                                argsString = str
                            } else {
                                argsString = "{}"
                            }
                            var tc: [String: Any] = [
                                "id": callId,
                                "type": "function",
                                "function": [
                                    "name": name,
                                    "arguments": argsString
                                ] as [String: Any]
                            ]
                            // Gemini thought_signature — echo back for tool call round-trips
                            if let sig = block["thought_signature"] as? String {
                                tc["thought_signature"] = sig
                            }
                            toolCalls.append(tc)
                        }
                    }

                    var assistantMsg: [String: Any] = ["role": "assistant"]
                    if !textParts.isEmpty { assistantMsg["content"] = textParts }
                    // Gemini thought_signature — echo back on assistant message and each tool_call
                    if !toolCalls.isEmpty {
                        var sig: String?
                        for block in blocks {
                            if let s = block["thought_signature"] as? String { sig = s; break }
                        }
                        if let sig {
                            // Echo on each tool_call as extra_content.google.thought_signature
                            let extraContent: [String: Any] = ["google": ["thought_signature": sig]]
                            for i in toolCalls.indices {
                                toolCalls[i]["extra_content"] = extraContent
                            }
                            // Also echo at the message level
                            assistantMsg["extra_content"] = extraContent
                        }
                        assistantMsg["tool_calls"] = toolCalls
                    }
                    // DeepSeek thinking mode requires reasoning_content echoed back on assistant turns.
                    if provider == .deepSeek {
                        for block in blocks {
                            if let rc = block["reasoning_content"] as? String, !rc.isEmpty {
                                assistantMsg["reasoning_content"] = rc
                                break
                            }
                        }
                    }
                    chatMessages.append(assistantMsg)
                }
            }
        }
        // Mistral requires strict tool message ordering: tool messages follow assistant with tool_calls, response count equals tool_calls count
        if provider == .mistral || provider == .vibe {
            var cleaned: [[String: Any]] = []
            var i = 0
            while i < chatMessages.count {
                let msg = chatMessages[i]
                let role = msg["role"] as? String ?? ""

                if role == "assistant", let calls = msg["tool_calls"] as? [[String: Any]], !calls.isEmpty {
                    let expectedCount = calls.count
                    let callIds = Set(calls.compactMap { $0["id"] as? String })
                    // Collect following tool messages
                    var toolMsgs: [[String: Any]] = []
                    var j = i + 1
                    while j < chatMessages.count, chatMessages[j]["role"] as? String == "tool" {
                        toolMsgs.append(chatMessages[j])
                        j += 1
                    }
                    if toolMsgs.count == expectedCount {
                        // Counts match — keep assistant + all tool messages
                        cleaned.append(msg)
                        cleaned.append(contentsOf: toolMsgs)
                    } else {
                        // Mismatch — only keep tool messages that match a call ID, pad missing ones
                        cleaned.append(msg)
                        var usedIds = Set<String>()
                        for tm in toolMsgs {
                            if let tid = tm["tool_call_id"] as? String, callIds.contains(tid) {
                                cleaned.append(tm)
                                usedIds.insert(tid)
                            }
                        }
                        // Pad any missing tool responses so counts match
                        let callNameMap = Dictionary(uniqueKeysWithValues: calls.compactMap { c -> (String, String)? in
                            guard let id = c["id"] as? String,
                                  let fn = c["function"] as? [String: Any],
                                  let name = fn["name"] as? String else { return nil }
                            return (id, name)
                        })
                        for cid in callIds where !usedIds.contains(cid) {
                            var pad: [String: Any] = [
                                "role": "tool",
                                "tool_call_id": cid,
                                "content": "(no result)"
                            ]
                            if let name = callNameMap[cid] { pad["name"] = name }
                            cleaned.append(pad)
                        }
                    }
                    i = j
                } else if role == "tool" {
                    // Orphaned tool message — drop it
                    i += 1
                } else {
                    cleaned.append(msg)
                    i += 1
                }
            }
            return cleaned
        }

        return chatMessages
    }

    /// Convert OpenAI-format messages to LM Studio Native "input" format.
    /// Each item needs "type": "text" (or "image") plus "role" and "text".
    private func convertToNativeInput(_ openAIMessages: [[String: Any]]) -> [[String: Any]] {
        return openAIMessages.compactMap { msg -> [String: Any]? in
            let role = msg["role"] as? String ?? "user"
            if role == "tool" { return nil }
            if let text = msg["content"] as? String {
                return ["type": "text", "content": text]
            } else if let parts = msg["content"] as? [[String: Any]] {
                let combined = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
                if !combined.isEmpty {
                    return ["type": "text", "content": combined]
                }
            }
            if role == "assistant" {
                return ["type": "text", "content": "(tool call)"]
            }
            return nil
        }
    }

    /// Build the messages payload for the request body, converting format if needed.
    private func buildMessagesPayload(_ messages: [[String: Any]]) -> Any {
        let chatMessages = convertMessages(messages)
        if messagesKey == "input" {
            return convertToNativeInput(chatMessages)
        }
        return chatMessages
    }

    // MARK: - Non-Streaming

    /// LM Studio Native (/api/v1/chat) doesn't support tools or max_tokens
    private var isNativeFormat: Bool { messagesKey == "input" }

    /// Wait if needed to respect per-provider rate limits and Retry-After backoff.
    private func enforceRateLimit() async {
        await LLMRateLimiter.shared.enforce(provider: provider.rawValue)
    }


    func send(
        messages: [[String: Any]],
        activeGroups: Set<String>? = nil
    ) async throws
        -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int)
    {
        if usesResponsesAPI {
            return try await sendViaResponses(messages: messages, activeGroups: activeGroups, onTextDelta: { _ in })
        }
        await enforceRateLimit()
        let payload = buildMessagesPayload(messages)

        var body: [String: Any] = [
            "model": model,
            "temperature": temperature,
            messagesKey: payload,
            "stream": false
        ]
        if !isNativeFormat {
            if maxTokens > 0 { body["max_tokens"] = maxTokens }
            if !reasoningEffort.isEmpty { body["reasoning_effort"] = reasoningEffort }
            let toolDefs = toolsForIteration(messages, activeGroups: activeGroups)
            if !toolDefs.isEmpty {
                body["tools"] = toolDefs
                body["tool_choice"] = "auto"
                // Mistral: disable parallel tool calls — our loop handles one at a time
                if provider == .mistral || provider == .vibe {
                    body["parallel_tool_calls"] = false
                }
            }
        }

          // .sortedKeys for byte-stable JSON — required for prefix cache hits. Without it, semantically-identical requests produce different byte streams and miss the cache.
        let bodyData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return try await Self.performRequest(bodyData: bodyData, apiKey: apiKey, url: baseURL, provider: provider)
    }

    // MARK: - Streaming

    func sendStreaming(
        messages: [[String: Any]],
        activeGroups: Set<String>? = nil,
        onTextDelta: @escaping @Sendable (String) -> Void
    ) async throws -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int) {
        if usesResponsesAPI {
            return try await sendViaResponses(messages: messages, activeGroups: activeGroups, onTextDelta: onTextDelta)
        }
        await enforceRateLimit()
        let payload = buildMessagesPayload(messages)

        var body: [String: Any] = [
            "model": model,
            "temperature": temperature,
            messagesKey: payload,
            "stream": true
        ]
        if !isNativeFormat {
            if maxTokens > 0 { body["max_tokens"] = maxTokens }
            if !reasoningEffort.isEmpty { body["reasoning_effort"] = reasoningEffort }
            let toolDefs = toolsForIteration(messages, activeGroups: activeGroups)
            if !toolDefs.isEmpty {
                body["tools"] = toolDefs
                body["tool_choice"] = "auto"
                if provider == .mistral || provider == .vibe {
                    body["parallel_tool_calls"] = false
                }
            }
        }

        // .sortedKeys for byte-stable prefix caching — see send() for rationale.
        let bodyData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return try await Self.performStreamingRequest(
            bodyData: bodyData,
            apiKey: apiKey,
            url: baseURL,
            provider: provider,
            onTextDelta: onTextDelta
        )
    }
    // MARK: - OpenAI Responses API

    /// OpenAI `/v1/responses` with an API key. Reuses CodexService's
    /// message/tool converters and SSE parser — same wire format, different
    /// host and auth. Reasoning "Off" omits `reasoning` entirely (model
    /// default); Low/Medium/High map to `reasoning.effort`.
    private func sendViaResponses(
        messages: [[String: Any]],
        activeGroups: Set<String>? = nil,
        onTextDelta: @escaping @Sendable (String) -> Void
    ) async throws -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int) {
        await enforceRateLimit()
        ToolResultCache.setProjectFolder(projectFolder)
        let toolDefs = AgentTools.claudeFormat(
            activeGroups: activeGroups,
            compact: compactTools,
            projectFolder: projectFolder
        )
        var body: [String: Any] = [
            "model": model,
            "instructions": systemPrompt,
            "store": false,
            "stream": true
        ]
        // 1.0 is OpenAI's default; sending it explicitly trips reasoning models
        // that reject any `temperature` value.
        if temperature != 1.0 { body["temperature"] = temperature }
        if maxTokens > 0 { body["max_output_tokens"] = maxTokens }
        if !reasoningEffort.isEmpty {
            body["reasoning"] = ["effort": reasoningEffort, "summary": "auto"]
        }
        var museAlias: [String: String] = [:]
        var inputItems = CodexService.buildInput(withFolderPrefix(messages))
        let flatTools = CodexService.buildTools(toolDefs, includeNative: false)
        if isMuseCode {
            museAlias = Self.museAliasMap(for: flatTools)
            body["tools"] = Self.museAliasing(flatTools, alias: museAlias)
            inputItems = Self.museAliasing(inputItems, alias: museAlias)
        } else if !flatTools.isEmpty {
            body["tools"] = flatTools
        }
        if !flatTools.isEmpty { body["tool_choice"] = "auto" }
        body["input"] = inputItems
        let bodyData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        var request = URLRequest(url: responsesURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if isMuseCode {
            request.setValue(Self.museUserAgent, forHTTPHeaderField: "User-Agent")
            for (field, value) in Self.museHeaders {
                request.setValue(value, forHTTPHeaderField: field)
            }
        }
        request.httpBody = bodyData
        request.timeoutInterval = llmAPITimeout

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw AgentError.invalidResponse }
        guard http.statusCode == 200 else {
            await LLMRateLimiter.shared.recordIfRateLimited(http, provider: provider.rawValue)
            var errBody = ""
            for try await line in bytes.lines { errBody += line + "\n"; if errBody.count > 1200 { break } }
            AuditLog.log(.api, "OpenAI /responses \(http.statusCode): \(errBody.prefix(800))")
            throw AgentError.apiError(statusCode: http.statusCode, message: errBody)
        }
        let parsed = try await CodexService.parseResponsesStream(bytes, onDelta: { onTextDelta($0) })
        guard isMuseCode else { return parsed }
        // Restore the aliased names in the answer.
        var content = parsed.content
        for i in content.indices where content[i]["type"] as? String == "tool_use" {
            if let name = content[i]["name"] as? String, let original = Self.museUnalias(name, alias: museAlias) {
                content[i]["name"] = original
            }
        }
        return (content, parsed.stopReason, parsed.inputTokens, parsed.outputTokens)
    }

    /// Alias back to the original name for a returned tool call.
    nonisolated private static func museUnalias(_ name: String, alias: [String: String]) -> String? {
        alias.first(where: { $0.value == name })?.key
    }

    /// original name → alias, for the colliding declarations only.
    nonisolated private static func museAliasMap(for tools: [[String: Any]]) -> [String: String] {
        var alias: [String: String] = [:]
        var used = Set(tools.compactMap { ($0["name"] as? String) })
        for tool in tools {
            guard let name = tool["name"] as? String, museReservedToolNames.contains(name) else { continue }
            var candidate = museAliasPrefix + name
            var n = 2
            while used.contains(candidate) { candidate = museAliasPrefix + name + "_\(n)"; n += 1 }
            used.insert(candidate)
            alias[name] = candidate
        }
        return alias
    }

    /// Rewrite `name` on the way out (tools and replayed `function_call` items).
    nonisolated private static func museAliasing(_ items: [[String: Any]], alias: [String: String]) -> [[String: Any]] {
        guard !alias.isEmpty else { return items }
        return items.map { item in
            guard let name = item["name"] as? String, let aliased = alias[name] else { return item }
            var renamed = item
            renamed["name"] = aliased
            return renamed
        }
    }

    // MARK: - Non-Streaming Request

    nonisolated private static func performRequest(
        bodyData: Data, apiKey: String, url: URL, provider: APIProvider
    ) async throws -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = bodyData
        request.timeoutInterval = llmAPITimeout

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw AgentError.invalidResponse
        }
        guard httpResponse.statusCode == 200 else {
            // On 429, parse Retry-After — seed retryAfterUntil so next call's enforceRateLimit waits the right amount. Default 30s if header missing (Z.ai returns 429 with no Retry-After).
            await LLMRateLimiter.shared.recordIfRateLimited(httpResponse, provider: provider.rawValue)
            let errorBody = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw AgentError.apiError(statusCode: httpResponse.statusCode, message: errorBody)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let firstChoice = choices.first,
              let message = firstChoice["message"] as? [String: Any] else
        {
            throw AgentError.invalidResponse
        }

        let finishReason = firstChoice["finish_reason"] as? String ?? "stop"

        // DeepSeek thinking mode returns reasoning_content that must be echoed back next turn.
        let reasoningContent = (message["reasoning_content"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        // Convert to Claude-compatible content blocks
        var contentBlocks: [[String: Any]] = []
        var parsedToolFromText = false

        if let text = message["content"] as? String, !text.isEmpty {
            // Check for DeepSeek text-based tool calls before treating as plain text
            if let deepSeekCalls = OllamaService.extractDeepSeekToolCalls(from: text) {
                for call in deepSeekCalls {
                    contentBlocks.append([
                        "type": "tool_use",
                        "id": shortToolId(),
                        "name": call.name,
                        "input": call.input
                    ])
                }
                parsedToolFromText = true
            } else if let dsmlCalls = OllamaService.extractDSMLToolCalls(from: text) {
                for call in dsmlCalls {
                    contentBlocks.append([
                        "type": "tool_use",
                        "id": shortToolId(),
                        "name": call.name,
                        "input": call.input
                    ])
                }
                parsedToolFromText = true
            } else if let (toolName, _, parsed) = OllamaService.extractFirstToolCall(from: text) {
                contentBlocks.append([
                    "type": "tool_use",
                    "id": shortToolId(),
                    "name": toolName,
                    "input": parsed
                ])
                parsedToolFromText = true
            } else {
                // Strip vLLM/Qwen special tokens
                var cleaned = text
                    .replacingOccurrences(of: "<\\|im_(?:start|end)\\|>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                // If native tool_calls also present, skip text that is raw JSON
                let hasNativeTools = message["tool_calls"] != nil
                if hasNativeTools && (cleaned.hasPrefix("{\"name\"") || cleaned.hasPrefix("[{\"name\"")) {
                    cleaned = ""
                }
                if !cleaned.isEmpty {
                    contentBlocks.append(["type": "text", "text": cleaned])
                }
            }
        }

        if let toolCalls = message["tool_calls"] as? [[String: Any]] {
            for call in toolCalls {
                guard let function = call["function"] as? [String: Any],
                      let name = function["name"] as? String else { continue }

                let callId = sanitizeToolId(call["id"] as? String ?? shortToolId())

                // OpenAI: arguments is a JSON string
                let input: [String: Any]
                if let argsString = function["arguments"] as? String,
                   let parsed = try? JSONSerialization.jsonObject(with: Data(argsString.utf8)) as? [String: Any]
                {
                    input = parsed
                } else if let args = function["arguments"] as? [String: Any] {
                    input = args
                } else {
                    let funcName = function["name"] as? String ?? "unknown"
                    AuditLog.log(
                        .api,
                        "[OpenAIService] Failed to parse tool args for "
                            + "\(funcName): "
                            + "\(String(describing: function["arguments"]).prefix(200))"
                    )
                    input = [:]
                }

                contentBlocks.append([
                    "type": "tool_use",
                    "id": callId,
                    "name": name,
                    "input": input
                ])
            }
        }

        if contentBlocks.isEmpty {
            contentBlocks.append(["type": "text", "text": "(no response)"])
        }

        if let reasoningContent { contentBlocks[0]["reasoning_content"] = reasoningContent }

        let hasToolCalls = (message["tool_calls"] != nil) || parsedToolFromText
        let stopReason = hasToolCalls ? "tool_use" :
            (finishReason == "tool_calls" ? "tool_use" : (finishReason == "length" ? "max_tokens" : "end_turn"))
        let usage = json["usage"] as? [String: Any]
        let inTok = usage?["prompt_tokens"] as? Int ?? 0
        let outTok = usage?["completion_tokens"] as? Int ?? 0
        recordCacheHits(from: usage)
        return (contentBlocks, stopReason, inTok, outTok)
    }

    /// Pull cached-prompt-token counts from OpenAI-format `usage` and forward to TokenUsageStore. Accepts OpenAI standard (prompt_tokens_details.cached_tokens) and DeepSeek variant (prompt_cache_hit_tokens). Creation = 0 since OpenAI-format providers don't distinguish cache write events.
    nonisolated private static func recordCacheHits(from usage: [String: Any]?) {
        guard let usage else { return }
        var cached = 0
        if let details = usage["prompt_tokens_details"] as? [String: Any],
           let n = details["cached_tokens"] as? Int {
            cached = n
        } else if let n = usage["prompt_cache_hit_tokens"] as? Int {
            // DeepSeek variant
            cached = n
        }
        guard cached > 0 else { return }
        Task { @MainActor in
            TokenUsageStore.shared.recordCacheMetrics(read: cached, creation: 0)
        }
    }

    // MARK: - Streaming Request (SSE)

    nonisolated private static func performStreamingRequest(
        bodyData: Data, apiKey: String, url: URL, provider: APIProvider,
        onTextDelta: @escaping @Sendable (String) -> Void
    ) async throws -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = bodyData
        request.timeoutInterval = llmAPITimeout

        let (bytes, response) = try await URLSession.shared.bytes(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw AgentError.invalidResponse
        }

        guard httpResponse.statusCode == 200 else {
            // On 429, parse Retry-After header — recording here means even if exponential backoff is shorter, next call's enforceRateLimit pads it out.
            await LLMRateLimiter.shared.recordIfRateLimited(httpResponse, provider: provider.rawValue)
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }
            let errorBody = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            throw AgentError.apiError(statusCode: httpResponse.statusCode, message: errorBody)
        }

        var fullText = ""
        var reasoningContent = ""
        // Streaming-visibility state: reasoning/tool-only responses previously
        // streamed invisibly and users saw a frozen spinner for the whole turn.
        var reasoningStreamStarted = false
        var reasoningSeparatorEmitted = false
        var finishReason = "stop"
        var streamInputTokens = 0
        var streamOutputTokens = 0

        // Accumulate streamed tool calls: index -> (id, name, arguments)
        var toolCallAccum: [Int: (id: String, name: String, arguments: String)] = [:]
        // Gemini thought_signature — on the message/delta level, echoed back on assistant message
        var thoughtSignature: String?

        // Buffer text line-by-line so we can suppress raw JSON tool calls
        // that vLLM/Qwen outputs as text content instead of native tool_calls
        var lineBuffer = ""

        /// Check if a line is a raw JSON tool call (e.g. {"name": "...", "arguments": {...}})
        func isToolCallJSON(_ line: String) -> Bool { OpenAIToolCallParsing.isToolCallJSON(line) }

        /// Flush the line buffer — forward to UI if it's not a tool call JSON
        func flushLineBuffer() {
            guard !lineBuffer.isEmpty else { return }
            if !isToolCallJSON(lineBuffer) {
                onTextDelta(lineBuffer)
            }
            lineBuffer = ""
        }

        // OpenAI SSE format: lines prefixed with "data: "
        for try await line in bytes.lines {
            try Task.checkCancellation()
            // Skip empty lines and SSE comments
            guard line.hasPrefix("data: ") else { continue }
            let payload = String(line.dropFirst(6))

            // End of stream
            if payload == "[DONE]" { break }

            guard let data = payload.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

            // Mid-stream error object ({"error": {"message": …}}) — surface it
            // instead of silently ending as a truncated completion.
            if let err = json["error"] as? [String: Any], json["choices"] == nil {
                let msg = err["message"] as? String ?? payload
                throw AgentError.apiError(statusCode: (err["code"] as? Int) ?? 500, message: msg)
            }

            // Extract usage if present (final chunk). Most OpenAI-format providers stream the usage block in the FINAL
            // SSE event. We also surface cached_tokens here so the LLM Usage panel reflects automatic prefix-cache hits for OpenAI/Z.ai/Grok/Mistral/Gemini/Qwen/DeepSeek/etc. exactly the same way Claude's explicit cache_control hits are tracked.
            if let usage = json["usage"] as? [String: Any] {
                streamInputTokens = usage["prompt_tokens"] as? Int ?? streamInputTokens
                streamOutputTokens = usage["completion_tokens"] as? Int ?? streamOutputTokens
                Self.recordCacheHits(from: usage)
            }

            // LM Studio Native: top-level "content" field without "choices"
            if let nativeContent = json["content"] as? String, json["choices"] == nil {
                fullText += nativeContent
                onTextDelta(nativeContent)
                continue
            }

            guard let choices = json["choices"] as? [[String: Any]],
                  let firstChoice = choices.first else { continue }

            // Check finish reason
            if let fr = firstChoice["finish_reason"] as? String {
                finishReason = fr
            }

            guard let delta = firstChoice["delta"] as? [String: Any] else { continue }

            // Gemini thought_signature — nested under extra_content.google.thought_signature
            if let extra = delta["extra_content"] as? [String: Any],
               let google = extra["google"] as? [String: Any],
               let sig = google["thought_signature"] as? String
            {
                thoughtSignature = sig
            }
            // Also check top-level (future-proofing)
            if thoughtSignature == nil, let sig = delta["thought_signature"] as? String {
                thoughtSignature = sig
            }

            // DeepSeek thinking mode streams reasoning_content separately from content.
            if let rc = delta["reasoning_content"] as? String {
                reasoningContent += rc
                // Stream reasoning live (display-only) — same 🧠 treatment as
                // ClaudeService so long thinking runs show progress in the HUD.
                if !rc.isEmpty {
                    if !reasoningStreamStarted {
                        reasoningStreamStarted = true
                        onTextDelta("🧠 ")
                    }
                    onTextDelta(rc)
                }
            }

            // Tool call deltas (streamed incrementally)
            if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                for tc in toolCalls {
                    let index = tc["index"] as? Int ?? 0

                    if toolCallAccum[index] == nil {
                        toolCallAccum[index] = (id: "", name: "", arguments: "")
                    }

                    if let id = tc["id"] as? String {
                        toolCallAccum[index]?.id = id
                    }
                    if let function = tc["function"] as? [String: Any] {
                        if let name = function["name"] as? String {
                            let wasEmpty = toolCallAccum[index]?.name.isEmpty ?? true
                            toolCallAccum[index]?.name += name
                            // Announce the tool as soon as its name arrives — args
                            // stream as JSON deltas that are otherwise invisible.
                            if wasEmpty, let full = toolCallAccum[index]?.name, !full.isEmpty {
                                if reasoningStreamStarted && !reasoningSeparatorEmitted {
                                    reasoningSeparatorEmitted = true
                                    onTextDelta("\n")
                                }
                                onTextDelta("\n⚙️ \(full)\n")
                            }
                        }
                        if let args = function["arguments"] as? String {
                            toolCallAccum[index]?.arguments += args
                        }
                    }
                    // Gemini: extra_content.google.thought_signature per tool_call
                    if let extra = tc["extra_content"] as? [String: Any],
                       let google = extra["google"] as? [String: Any],
                       let sig = google["thought_signature"] as? String
                    {
                        thoughtSignature = sig
                    }
                }
            }

            // Text content delta — buffer by newlines to detect and suppress
            // raw JSON tool calls that vLLM/Qwen outputs as text
            if let content = delta["content"] as? String, !content.isEmpty {
                // Visual separator between streamed reasoning and the reply.
                if reasoningStreamStarted && !reasoningSeparatorEmitted {
                    reasoningSeparatorEmitted = true
                    onTextDelta("\n\n")
                }
                // Strip special tokens
                let cleaned = content
                    .replacingOccurrences(of: "<|im_start|>", with: "")
                    .replacingOccurrences(of: "<|im_end|>", with: "")
                fullText += cleaned

                // Suppress all text when native tool calls are being streamed
                if !toolCallAccum.isEmpty { continue }

                // Stream text directly (like Claude) — only buffer potential JSON tool calls
                if lineBuffer.hasPrefix("{") || cleaned.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
                    // Buffering a potential JSON tool call line — accumulate until newline
                    for ch in cleaned {
                        if ch == "\n" {
                            let suppressed = isToolCallJSON(lineBuffer)
                            flushLineBuffer()
                            if !suppressed { onTextDelta("\n") }
                        } else {
                            lineBuffer.append(ch)
                        }
                    }
                } else {
                    onTextDelta(cleaned)
                }
            }
        }
        // Flush any remaining buffered text
        flushLineBuffer()

        // Build Claude-compatible content blocks
        var contentBlocks: [[String: Any]] = []
        var parsedToolFromText = false

        // Convert accumulated native tool calls first
        for index in toolCallAccum.keys.sorted() {
            guard let tc = toolCallAccum[index], !tc.name.isEmpty else { continue }
            let callId = tc.id.isEmpty ? shortToolId() : sanitizeToolId(tc.id)

            let input: [String: Any]
            if let parsed = try? JSONSerialization.jsonObject(with: Data(tc.arguments.utf8)) as? [String: Any] {
                input = parsed
            } else {
                AuditLog.log(.api, "[OpenAIService] Failed to parse streamed tool args for \(tc.name): \(tc.arguments.prefix(200))")
                input = [:]
            }

            var toolBlock: [String: Any] = [
                "type": "tool_use",
                "id": callId,
                "name": tc.name,
                "input": input
            ]
            // Gemini thought_signature — store for echoing back
            if let sig = thoughtSignature {
                toolBlock["thought_signature"] = sig
            }
            contentBlocks.append(toolBlock)
        }

        // If no native tool calls, check text for DeepSeek-style tool calls
        if contentBlocks.isEmpty && !fullText.isEmpty {
            if let deepSeekCalls = OllamaService.extractDeepSeekToolCalls(from: fullText) {
                for call in deepSeekCalls {
                    contentBlocks.append([
                        "type": "tool_use",
                        "id": shortToolId(),
                        "name": call.name,
                        "input": call.input
                    ])
                }
                parsedToolFromText = true
            } else if let dsmlCalls = OllamaService.extractDSMLToolCalls(from: fullText) {
                for call in dsmlCalls {
                    contentBlocks.append([
                        "type": "tool_use",
                        "id": shortToolId(),
                        "name": call.name,
                        "input": call.input
                    ])
                }
                parsedToolFromText = true
            } else if let (toolName, _, parsed) = OllamaService.extractFirstToolCall(from: fullText) {
                contentBlocks.append([
                    "type": "tool_use",
                    "id": shortToolId(),
                    "name": toolName,
                    "input": parsed
                ])
                parsedToolFromText = true
            }
        }

        // Add text if no tool calls were found from it
        // Strip vLLM/Qwen special tokens that leak through as text content
        if !parsedToolFromText && !fullText.isEmpty {
            var cleaned = fullText
            // Remove <|im_start|>, <|im_end|>, and similar special tokens
            cleaned = cleaned.replacingOccurrences(of: "<\\|im_(?:start|end)\\|>", with: "", options: .regularExpression)
            // If native tool calls exist, discard text that is just raw JSON tool call output
            if !toolCallAccum.isEmpty {
                let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                // Skip text that looks like raw tool call JSON the model leaked
                if trimmed.isEmpty || trimmed.hasPrefix("{\"name\"") || trimmed.hasPrefix("[{\"name\"") {
                    cleaned = ""
                }
            }
            if !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                contentBlocks.insert(["type": "text", "text": cleaned], at: 0)
            }
        }

        if contentBlocks.isEmpty {
            contentBlocks.append(["type": "text", "text": "(no response)"])
        }

        if !reasoningContent.isEmpty { contentBlocks[0]["reasoning_content"] = reasoningContent }

        let hasToolCalls = !toolCallAccum.isEmpty || parsedToolFromText
        let stopReason = hasToolCalls ? "tool_use" :
            (finishReason == "tool_calls" ? "tool_use" : (finishReason == "length" ? "max_tokens" : "end_turn"))
        return (contentBlocks, stopReason, streamInputTokens, streamOutputTokens)
    }
}
