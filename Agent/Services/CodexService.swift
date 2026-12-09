import AgentLLM
import AgentAudit
@preconcurrency import Foundation
import AgentTools
import AppKit

// MARK: - Codex OAuth Service
//
// Uses ChatGPT-subscription OAuth tokens (from `codex login` → ~/.codex/auth.json)
// to talk to https://chatgpt.com/backend-api/codex/responses — the same endpoint
// the official OpenAI Codex CLI uses. This is the Responses API shape, NOT
// /v1/chat/completions. See docs/CODEX_OAUTH_RESEARCH.md for the full comparison
// against Agent!'s Claude OAuth path.
//
// Phase 1 (this file): auth plumbing + non-streaming text + tool_use end-to-end.
// Streaming is implemented by awaiting the full response and delivering it as
// one delta — real SSE parsing for `response.output_text.delta` events is a TODO.


// MARK: Main service

@MainActor
final class CodexService {
    let model: String
    let historyContext: String
    let userHome: String
    let userName: String
    let projectFolder: String
    let maxTokens: Int
    var temperature: Double = 0.2
    var compactTools: Bool = false

    /// Reasoning effort sent to gpt-5.x models. Valid values per the /models
    /// endpoint: "low" | "medium" | "high" | "xhigh". Default "high" because
    /// Agent! is a coding agent and coding quality benefits disproportionately
    /// from deeper reasoning. Server default is "medium" if omitted.
    var reasoningEffort: String = "high"

    private static let endpointURL = URL(
        string: "https://chatgpt.com/backend-api/codex/responses"
    ) ?? URL(filePath: "/")

    /// Client version string the Codex backend requires. Sent as both a
    /// `?client_version=` query parameter and in the `User-Agent` header —
    /// without these, /models returns 400 and /responses may reject the body.
    /// Bump to match the published Codex CLI version periodically.
    /// `nonisolated` so it's reachable from `performRequest` (off main actor).
    nonisolated static let clientVersion = "0.154.0"
    nonisolated static let userAgent = "codex_cli_rs/0.154.0"

    /// OpenAI's published identity instruction. Codex's OAuth gate rejects
    /// requests whose `instructions` don't start with this exact prefix —
    /// mirrors Anthropic's `claudeCodeIdentityPrompt` requirement.
    static let codexIdentityPrompt =
        "You are Codex, based on GPT-5. You are running as a coding agent in the Codex CLI on a user's computer."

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

    /// Full `instructions` string sent to /responses. Starts with the
    /// Codex identity line (required by the OAuth gate), then Agent!'s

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

    /// base system prompt, then optional project folder and history.
    var instructions: String {
        var s = Self.codexIdentityPrompt + "\n\n"
        s += SystemPromptService.shared.prompt(
            for: .openAI,
            userName: userName,
            userHome: userHome,
            projectFolder: projectFolder
        )
        // Project folder is already in the base prompt ("Project: …").
        if !historyContext.isEmpty { s += historyContext }
        s += stateBlocks
        return s
    }

    /// Build the `input` array for /responses. Converts Agent!'s
    /// `[{role, content}]` message stream into Responses items. Tool-use
    /// and tool-result blocks are converted to `function_call` /
    /// `function_call_output` items per the Responses schema.
    nonisolated static func buildInput(_ messages: [[String: Any]]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for msg in messages {
            guard let role = msg["role"] as? String else { continue }
            if let text = msg["content"] as? String {
                out.append([
                    "type": "message",
                    "role": role,
                    "content": [["type": role == "assistant" ? "output_text" : "input_text", "text": text]]
                ])
                continue
            }
            guard let blocks = msg["content"] as? [[String: Any]] else { continue }
            // Split blocks: text/image → message item; tool_use → function_call; tool_result → function_call_output
            var messageBlocks: [[String: Any]] = []
            for block in blocks {
                let type = block["type"] as? String ?? ""
                switch type {
                case "text":
                    messageBlocks.append([
                        "type": role == "assistant" ? "output_text" : "input_text",
                        "text": block["text"] as? String ?? ""
                    ])
                case "image":
                    if let src = block["source"] as? [String: Any],
                       let mime = src["media_type"] as? String,
                       let data = src["data"] as? String
                    {
                        messageBlocks.append([
                            "type": "input_image",
                            "image_url": "data:\(mime);base64,\(data)"
                        ])
                    }
                case "tool_use":
                    if let id = block["id"] as? String,
                       let name = block["name"] as? String
                    {
                        let input = block["input"] as? [String: Any] ?? [:]
                        let args = (try? JSONSerialization.data(withJSONObject: input))
                            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                        out.append([
                            "type": "function_call",
                            "call_id": id,
                            "name": name,
                            "arguments": args
                        ])
                    }
                case "tool_result":
                    let content: String
                    if let s = block["content"] as? String {
                        content = s
                    } else if let arr = block["content"] as? [[String: Any]] {
                        content = arr.compactMap { ($0["text"] as? String) }.joined(separator: "\n")
                    } else {
                        content = ""
                    }
                    out.append([
                        "type": "function_call_output",
                        "call_id": block["tool_use_id"] as? String ?? "",
                        "output": content
                    ])
                default:
                    continue
                }
            }
            if !messageBlocks.isEmpty {
                out.append([
                    "type": "message",
                    "role": role,
                    "content": messageBlocks
                ])
            }
        }
        return out
    }

    /// Convert Agent!'s Anthropic-shaped tool definitions into Responses API
    /// `function` tools. Responses expects `{type:"function", name, parameters}`
    /// at the top level — NOT nested under `function:` like chat/completions.
    /// Filters out cross-provider web_search variants in favor of Codex's
    /// native `{type:"web_search"}` (billed against the ChatGPT subscription,
    /// runs server-side with URL annotations).
    /// `includeNative: false` (OpenAI API-key /v1/responses) keeps Agent!'s own
    /// `web_search` function tool and skips the Codex-only hosted tools.
    nonisolated static func buildTools(_ anthropicTools: [[String: Any]], includeNative: Bool = true) -> [[String: Any]] {
        var tools: [[String: Any]] = anthropicTools.compactMap { t in
            guard let name = t["name"] as? String else { return nil }
            // Skip Claude's server-side web_search; with native tools, skip ours too — Codex's is added below.
            if (t["type"] as? String) == "web_search_20250305" { return nil }
            if includeNative && name == "web_search" { return nil }
            var out: [String: Any] = [
                "type": "function",
                "name": name,
                "description": t["description"] as? String ?? ""
            ]
            if let schema = t["input_schema"] as? [String: Any] {
                out["parameters"] = schema
            } else {
                out["parameters"] = ["type": "object", "properties": [:]]
            }
            return out
        }
        // Codex-native tools (apply_patch + web_search) appended last.
        if includeNative { tools.append(contentsOf: codexNativeTools()) }
        return tools
    }

    /// Codex-native tools appended to every request.
    /// - `web_search` — server-side hosted tool (no params, no handler on our
    ///   side). Model emits `response.web_search_call.*` events; search
    ///   happens on ChatGPT's backend; results are woven into the streaming
    ///   text via URL annotations. Billed under the ChatGPT subscription.
    /// - `apply_patch` — freeform patch grammar; dispatched locally to
    ///   `CodexPatchApplier` via `handleFileTool`.
    nonisolated static func codexNativeTools() -> [[String: Any]] {
        [
            ["type": "web_search"],
            [
                "type": "function",
                "name": "apply_patch",
                "description": "Apply a patch in Codex's freeform grammar. Prefer this over edit_file for multi-file or multi-hunk changes. The `patch` field starts with '*** Begin Patch' and ends with '*** End Patch'; supports *** Add File, *** Update File, *** Delete File, and *** Move File directives with +/- prefixed lines.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "patch": [
                            "type": "string",
                            "description": "Complete patch document in the *** Begin Patch / *** End Patch grammar."
                        ]
                    ],
                    "required": ["patch"],
                    "additionalProperties": false
                ]
            ]
        ]
    }

    /// Parse a /responses reply back into Agent!'s Anthropic-shaped content
    /// array so the rest of TaskExecution can consume it unchanged.
    nonisolated static func parseResponse(_ obj: [String: Any]) -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int) {
        var content: [[String: Any]] = []
        if let outputs = obj["output"] as? [[String: Any]] {
            for item in outputs {
                let type = item["type"] as? String ?? ""
                if type == "message", let blocks = item["content"] as? [[String: Any]] {
                    for b in blocks {
                        if let t = b["text"] as? String, !t.isEmpty {
                            content.append(["type": "text", "text": t])
                        }
                    }
                } else if type == "function_call" {
                    let name = item["name"] as? String ?? ""
                    let id = item["call_id"] as? String ?? item["id"] as? String ?? ""
                    let argsStr = item["arguments"] as? String ?? "{}"
                    let argsData = argsStr.data(using: .utf8) ?? Data()
                    let input = (try? JSONSerialization.jsonObject(with: argsData)) as? [String: Any] ?? [:]
                    content.append([
                        "type": "tool_use",
                        "id": id,
                        "name": name,
                        "input": input
                    ])
                }
            }
        }
        let stop = (obj["status"] as? String) ?? "end_turn"
        let usage = obj["usage"] as? [String: Any]
        let inTok = (usage?["input_tokens"] as? Int) ?? 0
        let outTok = (usage?["output_tokens"] as? Int) ?? 0
        return (content, stop, inTok, outTok)
    }

    /// Stream a request to /responses. The Codex backend is streaming-only
    /// (`stream:false` → 400 "Stream must be set to true"), so this is the
    /// only entry point. Parses SSE events live and dispatches text deltas
    /// to `onDelta`; accumulates the full Anthropic-shaped content for
    /// return when the stream ends.
    func sendStreaming(
        messages: [[String: Any]],
        activeGroups: Set<String>? = nil,
        onDelta: @MainActor @Sendable @escaping (String) -> Void
    ) async throws
        -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int)
    {
        let auth = try await CodexAuthRefresher.validAuth()
        let toolDefs = AgentTools.claudeFormat(
            activeGroups: activeGroups,
            compact: compactTools,
            projectFolder: projectFolder
        )
        var body: [String: Any] = [
            "model": model.isEmpty ? "gpt-6.1-sol" : model,
            "instructions": instructions,
            "input": Self.buildInput(messages),
            "store": false,
            "stream": true,
            // `summary: "auto"` makes the backend emit
            // `response.reasoning_summary_text.delta` events; without it the
            // model reasons silently and nothing visible streams during the
            // thinking phase.
            "reasoning": ["effort": reasoningEffort, "summary": "auto"]
        ]
        if maxTokens > 0 { body["max_output_tokens"] = maxTokens }
        let tools = Self.buildTools(toolDefs)
        if !tools.isEmpty {
            body["tools"] = tools
            // Each hosted web_search_call then carries its own result URLs.
            body["include"] = ["web_search_call.action.sources"]
        }
        let bodyData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let urlWithVersion = URL(
            string: Self.endpointURL.absoluteString + "?client_version=\(Self.clientVersion)"
        ) ?? Self.endpointURL
        return try await Self.streamRequest(
            bodyData: bodyData,
            auth: auth,
            url: urlWithVersion,
            onDelta: onDelta
        )
    }

    /// Compatibility `send` — same shape as ClaudeService, internally streams
    /// with a no-op delta callback and returns the accumulated content.
    func send(
        messages: [[String: Any]],
        activeGroups: Set<String>? = nil
    ) async throws
        -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int)
    {
        try await sendStreaming(
            messages: messages,
            activeGroups: activeGroups,
            onDelta: { _ in }
        )
    }

    /// Fetch the live model list from the Codex OAuth endpoint. The set varies
    /// by ChatGPT subscription tier — Plus / Pro / Business / Edu / Enterprise
    /// each expose different models — so we never hardcode.
    /// Fetched model metadata. `contextWindow` comes from the `/models` response
    /// so `ThinkingIndicatorView` can show the correct token ceiling per model.
    struct ModelInfo: Sendable {
        public let id: String
        public let display: String
        public let contextWindow: Int
    }

    nonisolated static func fetchModels() async throws -> [ModelInfo] {
        let auth = try await CodexAuthRefresher.validAuth()
        let url = URL(string: "https://chatgpt.com/backend-api/codex/models?client_version=\(clientVersion)") ?? URL(filePath: "/")
        var request = URLRequest(url: url)
        request.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(auth.accountId, forHTTPHeaderField: "chatgpt-account-id")
        request.setValue("responses=v1", forHTTPHeaderField: "OpenAI-Beta")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let body = String(data: data, encoding: .utf8) ?? "<binary>"
            AuditLog.log(.api, "Codex /models \((response as? HTTPURLResponse)?.statusCode ?? -1): \(body.prefix(500))")
            throw AgentError.invalidResponse
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["models"] as? [[String: Any]]
        else { throw AgentError.invalidResponse }
        // Shape: { "models": [ { "slug": "gpt-5.2", "display_name": "gpt-5.2", "visibility": "list", "priority": 12, ... } ] }
        // Only `visibility == "list"` models are user-selectable; the server
        // marks internal ones (gpt-reserve, codex-auto-review) as "hide".
        // Sort by the server's `priority` so the newest model comes first.
        return items
            .filter { ($0["visibility"] as? String) == "list" }
            .sorted { (($0["priority"] as? Int) ?? Int.max) < (($1["priority"] as? Int) ?? Int.max) }
            .compactMap { item -> ModelInfo? in
                guard let slug = item["slug"] as? String else { return nil }
                let display = (item["display_name"] as? String) ?? slug
                let ctx = (item["context_window"] as? Int) ?? 0
                return ModelInfo(id: slug, display: display, contextWindow: ctx)
            }
    }

    /// Translate a raw Codex error body into a message the user can act on.
    /// Handles the common cases (free-tier usage limit, 5-hour window, 401
    /// revoked token). Falls back to the raw JSON `error.message`.
    nonisolated static func friendlyError(status: Int, body: String) -> String {
        let data = body.data(using: .utf8) ?? Data()
        let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let err = (parsed?["error"] as? [String: Any]) ?? parsed ?? [:]
        let type = (err["type"] as? String) ?? ""
        let raw = (err["message"] as? String) ?? (err["detail"] as? String) ?? body.prefix(200).description
        if type == "usage_limit_reached" {
            let plan = (err["plan_type"] as? String) ?? "current"
            let resets = (err["resets_in_seconds"] as? Int) ?? 0
            let resetsDays = Double(resets) / 86400.0
            let resetsHuman = resets > 0
                ? String(format: "~%.1f days", resetsDays)
                : "unknown"
            return "ChatGPT \(plan) plan usage limit reached. Resets in \(resetsHuman). Upgrade at https://chatgpt.com/explore/plus or wait."
        }
        if status == 401 { return "Unauthorized — sign in again (click Sign In in the Codex settings panel)." }
        if status == 429 { return "Rate limited by Codex. \(raw)" }
        // Keep the error code (e.g. context_length_exceeded) for the overflow classifier.
        if let code = err["code"] as? String, !code.isEmpty, !raw.contains(code) { return "\(raw) (\(code))" }
        return raw
    }

    /// Outer streamer that handles 401 auto-refresh. Only retries on 401
    /// (token revoked server-side) — 429 / 400 / 500 propagate as-is with the
    /// server's error message intact.
    nonisolated private static func streamRequest(
        bodyData: Data,
        auth: CodexAuthFile,
        url: URL,
        onDelta: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int) {
        do {
            return try await streamRequestAttempt(bodyData: bodyData, auth: auth, url: url, onDelta: onDelta)
        } catch let AgentError.apiError(status, _) where status == 401 {
            // 401 only — force-refresh access token and retry once.
            guard let current = CodexAuthFile.load() else { throw AgentError.noAPIKey }
            let fresh = try await CodexAuthRefresher.refresh(current)
            return try await streamRequestAttempt(bodyData: bodyData, auth: fresh, url: url, onDelta: onDelta)
        }
    }

    /// SSE event types emitted by the Codex /responses stream. We handle
    /// output_text deltas (assistant text), function_call argument deltas
    /// (tool use), and the final `response.completed` event (usage counts).
    nonisolated private static func streamRequestAttempt(
        bodyData: Data,
        auth: CodexAuthFile,
        url: URL,
        onDelta: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(auth.accountId, forHTTPHeaderField: "chatgpt-account-id")
        request.setValue("responses=v1", forHTTPHeaderField: "OpenAI-Beta")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = bodyData
        request.timeoutInterval = 300

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw AgentError.invalidResponse }
        guard http.statusCode == 200 else {
            var errBody = ""
            for try await line in bytes.lines { errBody += line + "\n"; if errBody.count > 1200 { break } }
            AuditLog.log(.api, "Codex API \(http.statusCode): \(errBody.prefix(800))")
            let friendly = Self.friendlyError(status: http.statusCode, body: errBody)
            throw AgentError.apiError(statusCode: http.statusCode, message: friendly)
        }
        return try await parseResponsesStream(bytes, onDelta: onDelta)
    }

    /// Parse a Responses API SSE stream into Anthropic-shaped content.
    /// Shared by the Codex OAuth path and OpenAI's API-key `/v1/responses`
    /// path (OpenAICompatibleService) — the wire format is identical.
    nonisolated static func parseResponsesStream(
        _ bytes: URLSession.AsyncBytes,
        onDelta: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> (content: [[String: Any]], stopReason: String, inputTokens: Int, outputTokens: Int) {

        // Assistant text accumulated per output item (keyed by item_id).
        var textByItem: [String: String] = [:]
        // Tool-use items: id → (name, accumulated arg JSON string).
        var toolByItem: [String: (name: String, args: String, callId: String)] = [:]
        // Preserves emission order so tool_use and text blocks come out the way the model produced them.
        var itemOrder: [String] = []
        var itemKind: [String: String] = [:] // "text" | "tool_use" | "thinking"
        // Reasoning / thinking summary (when model runs reasoning). Emitted first
        // so the UI can display it above the final text, matching Claude's block order.
        var thinking = ""
        // Last reasoning part streamed, and whether it still needs a trailing break.
        var reasoningKey = ""
        var reasoningOpen = false
        // Hosted web searches recorded during this response (their links
        // arrive later, as url_citation annotations on the reply).
        var openAISearchIDs: [UUID] = []
        var stopReason = "end_turn"
        var inputTokens = 0
        var outputTokens = 0

        for try await rawLine in bytes.lines {
            // SSE framing: `event: <name>` followed by `data: <json>`, blank line delimits.
            // URLSession.bytes.lines already splits on \n, so we only care about `data:` lines.
            guard rawLine.hasPrefix("data:") else { continue }
            let json = String(rawLine.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard !json.isEmpty, json != "[DONE]",
                  let data = json.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String
            else { continue }

            switch type {
            case "response.output_item.added":
                guard let item = obj["item"] as? [String: Any],
                      let id = item["id"] as? String else { continue }
                let kind = item["type"] as? String ?? ""
                if kind == "message" {
                    textByItem[id] = ""
                    if itemKind[id] == nil { itemOrder.append(id); itemKind[id] = "text" }
                } else if kind == "function_call" {
                    let name = item["name"] as? String ?? ""
                    let callId = (item["call_id"] as? String) ?? id
                    toolByItem[id] = (name, "", callId)
                    if itemKind[id] == nil { itemOrder.append(id); itemKind[id] = "tool_use" }
                    // Announce the tool — its argument JSON streams as
                    // function_call_arguments deltas that are otherwise invisible.
                    if !name.isEmpty {
                        let lead = reasoningOpen ? "\n" : ""
                        reasoningOpen = false
                        await MainActor.run { onDelta(lead + "\n⚙️ \(name)\n") }
                    }
                }

            case "response.output_text.delta":
                guard let itemId = obj["item_id"] as? String,
                      let delta = obj["delta"] as? String else { continue }
                textByItem[itemId, default: ""] += delta
                if itemKind[itemId] == nil { itemOrder.append(itemId); itemKind[itemId] = "text" }
                // Reply right after reasoning with no .done in between — break first.
                let lead = reasoningOpen ? "\n\n" : ""
                reasoningOpen = false
                await MainActor.run { onDelta(lead + delta) }

            case "response.function_call_arguments.delta":
                guard let itemId = obj["item_id"] as? String,
                      let delta = obj["delta"] as? String else { continue }
                toolByItem[itemId, default: ("", "", itemId)].args += delta

            case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
                // Reasoning summary streamed during thinking. Pipe through
                // onDelta so it shows live in LLM Output (the user wants to see
                // the model reasoning, not a blank screen for 30s), AND
                // accumulate into a final `thinking` content block so task
                // history retains it separately from the visible reply.
                if let delta = obj["delta"] as? String {
                    // `.done` isn't always sent between summary parts, so also
                    // break whenever the part (item + index) changes.
                    let index = (obj["summary_index"] as? Int) ?? (obj["content_index"] as? Int) ?? 0
                    let key = "\(obj["item_id"] as? String ?? "")#\(index)"
                    let lead = (reasoningOpen && key != reasoningKey) ? "\n\n" : ""
                    reasoningKey = key
                    reasoningOpen = true
                    thinking += lead + delta
                    await MainActor.run { onDelta(lead + delta) }
                }

            case "response.reasoning_summary_text.done", "response.reasoning_text.done":
                // Each summary part ("**Reviewing X**…") streams with no trailing
                // break, so consecutive parts and the reply ran together.
                guard reasoningOpen else { continue }
                reasoningOpen = false
                thinking += "\n\n"
                await MainActor.run { onDelta("\n\n") }

            case "response.web_search_call.in_progress":
                await MainActor.run { onDelta("\n🔍 web_search…") }

            case "response.web_search_call.completed":
                await MainActor.run { onDelta(" done\n") }

            case "response.output_item.done":
                // The finished web_search_call item carries the query — record
                // it so hosted searches show up in the Web Search stats.
                guard let item = obj["item"] as? [String: Any] else { continue }
                if item["type"] as? String == "message" {
                    // The reply's url_citation annotations are the search's
                    // links — attach them to this response's searches.
                    let citations = Self.urlCitations(in: item)
                    guard !citations.isEmpty, !openAISearchIDs.isEmpty else { continue }
                    let ids = openAISearchIDs
                    await MainActor.run {
                        WebSearchStatsStore.shared.attachOpenAICitations(citations, to: ids)
                    }
                    continue
                }
                guard item["type"] as? String == "web_search_call",
                      let itemData = try? JSONSerialization.data(withJSONObject: item) else { continue }
                let id = await MainActor.run { () -> UUID? in
                    guard let item = (try? JSONSerialization.jsonObject(with: itemData)) as? [String: Any] else { return nil }
                    return WebSearchStatsStore.shared.recordOpenAISearch(item: item)
                }
                if let id { openAISearchIDs.append(id) }

            case "response.completed":
                stopReason = "end_turn"
                if let resp = obj["response"] as? [String: Any],
                   let usage = resp["usage"] as? [String: Any]
                {
                    inputTokens = (usage["input_tokens"] as? Int) ?? 0
                    outputTokens = (usage["output_tokens"] as? Int) ?? 0
                }

            case "response.failed":
                // HTTP 200 + failed event (e.g. "You have no credits remaining").
                // Returning empty content here let the task loop treat it as a
                // tool-less turn ("No tool call" nudge → "Completed:") and the
                // real error never reached the user. Throw so it surfaces.
                let errObj = (obj["response"] as? [String: Any])?["error"] as? [String: Any]
                var msg = errObj?["message"] as? String ?? "response.failed"
                // Keep the error code (e.g. context_length_exceeded) so the
                // overflow classifier recognizes it and compacts instead of failing.
                if let code = errObj?["code"] as? String, !msg.contains(code) { msg += " (\(code))" }
                AuditLog.log(.api, "Codex stream response.failed: \(msg)")
                throw AgentError.apiError(statusCode: 200, message: msg)

            case "response.incomplete":
                let reason = ((obj["response"] as? [String: Any])?["incomplete_details"] as? [String: Any])?["reason"] as? String ?? ""
                AuditLog.log(.api, "Codex stream response.incomplete: \(reason)")
                stopReason = reason == "max_output_tokens" ? "max_tokens" : "error"

            default:
                continue
            }
        }

        var content: [[String: Any]] = []
        if !thinking.isEmpty {
            content.append(["type": "thinking", "thinking": thinking])
        }
        for id in itemOrder {
            if itemKind[id] == "text", let text = textByItem[id], !text.isEmpty {
                content.append(["type": "text", "text": text])
            } else if itemKind[id] == "tool_use", let tool = toolByItem[id] {
                let argData = tool.args.data(using: .utf8) ?? Data("{}".utf8)
                let input = (try? JSONSerialization.jsonObject(with: argData)) as? [String: Any] ?? [:]
                content.append([
                    "type": "tool_use",
                    "id": tool.callId,
                    "name": tool.name,
                    "input": input
                ])
            }
        }
        if content.contains(where: { ($0["type"] as? String) == "tool_use" }) {
            stopReason = "tool_use"
        }
        return (content, stopReason, inputTokens, outputTokens)
    }

    /// Unique `url_citation` annotations (title + url) on a finished
    /// Responses `message` item — the links behind a hosted web search.
    nonisolated static func urlCitations(in item: [String: Any]) -> [(title: String, url: String)] {
        var seen = Set<String>()
        var out: [(title: String, url: String)] = []
        for part in item["content"] as? [[String: Any]] ?? [] {
            for ann in part["annotations"] as? [[String: Any]] ?? [] {
                guard ann["type"] as? String == "url_citation",
                      let url = ann["url"] as? String, !url.isEmpty,
                      seen.insert(url).inserted else { continue }
                let title = (ann["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? url
                out.append((title, url))
            }
        }
        return out
    }
}
