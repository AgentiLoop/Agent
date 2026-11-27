import AgentTools
import CryptoKit
import Foundation
import FoundationModels

/// Tracks compaction state across iterations to avoid redundant or runaway compaction attempts.
struct CompactionState {
    /// Estimated tokens at which compaction should trigger (leave buffer for response).
    var compactThreshold: Int
    /// Consecutive compaction failures — stops retrying after 3.
    var consecutiveFailures: Int = 0
    /// Whether the last compaction attempt succeeded.
    var lastCompactSucceeded: Bool = true
    /// Total tokens estimated before the last compaction attempt.
    var tokensBeforeLastCompact: Int = 0

    /// Max consecutive failures before circuit breaker trips.
    static let maxFailures = 3

    /// Configured max output tokens (0 = provider default). Reserved off the
    /// top of the window so the response — and the compaction summary — fit.
    var maxTokens: Int = 0
    /// input_tokens from the provider's last usage report. Authoritative
    /// when present: it counts the system prompt and tool schemas the
    /// chars/4 estimate can't see. 0 = no report yet (or just compacted).
    var lastReportedInputTokens: Int = 0
    /// messages.count at the time of that report — only messages appended
    /// after it need estimating.
    var messageCountAtReport: Int = 0

    init(contextWindow: Int = 200_000, maxTokens: Int = 0) {
        self.maxTokens = maxTokens
        self.compactThreshold = Self.threshold(for: contextWindow, maxTokens: maxTokens)
    }

    /// Share of the context window the transcript may fill before compaction,
    /// on a window capped at `compactionWindowCap`: 1M and 2M windows both
    /// compact at 128K, 200K at 100K. The rest of the window is the output
    /// budget (`outputBudgetFraction`), so input + output always fit.
    /// On huge advertised windows an uncapped percentage threshold delays
    /// compaction so long that any provider-side discrepancy (a router serving
    /// a shorter window than it reports, a mis-counted system prompt) turns
    /// into a hard context-overflow instead of a compaction.
    static let compactionFraction = 0.5

    /// Largest window honored for threshold sizing — windows advertised above
    /// this (Claude 1M, MiniMax 1M, Gemini/Grok 2M) all compact at 128K.
    static let compactionWindowCap = 256_000

    /// Compact at `compactionFraction` of the window — a percentage, not a
    /// fixed token count — but never above the cap, and never so late that
    /// the reserved output no longer fits (only matters for tiny local
    /// windows). No extra buffer: when max_tokens is the other half of the
    /// window, the 50% line already leaves exactly that much room, and a
    /// buffer would pull the threshold below it (200K/100K → 87K instead of
    /// 100K).
    static func threshold(for contextWindow: Int, maxTokens: Int = 0) -> Int {
        let byFraction = Int(Double(min(contextWindow, compactionWindowCap)) * compactionFraction)
        // Output-fit still uses the TRUE window: with the cap, Claude's 500K
        // default budget on 1M would turn `window - maxTokens` negative and
        // floor the threshold at 2K. Only the percentage is capped.
        // A user Max Output Tokens near the window size (256K on Codex's 272K)
        // must not collapse the threshold to 16K — reserve at most half.
        let reservedOutput = maxTokens > 0 ? min(maxTokens, contextWindow / 2) : 8_192
        return max(2_000, min(byFraction, contextWindow - reservedOutput))
    }

    /// Re-derive the threshold from the provider's current context window.
    /// The async local-server context fetch (LM Studio /api/v0/models,
    /// Ollama /api/show, vLLM /v1/models) can land AFTER a task starts —
    /// without this, the first task after launch runs on the 32K fallback.
    mutating func refreshThreshold(contextWindow: Int) {
        compactThreshold = Self.threshold(for: contextWindow, maxTokens: maxTokens)
    }

    /// Record the provider's reported input token count for the request that
    /// covered the first `messageCount` messages. Ignored when the provider
    /// reports nothing (0).
    mutating func recordUsage(inputTokens: Int, messageCount: Int) {
        guard inputTokens > 0 else { return }
        lastReportedInputTokens = inputTokens
        messageCountAtReport = messageCount
    }

    /// Best available token count for `messages`: the last real usage figure
    /// plus a chars/4 estimate of only what was appended since, or a pure
    /// estimate when no usage has been reported yet.
    @MainActor
    func measuredTokens(for messages: [[String: Any]]) -> Int {
        guard lastReportedInputTokens > 0, messageCountAtReport <= messages.count else {
            let cheap = AgentViewModel.estimateTokens(messages: messages)
            // chars/4 under-counts dense code (~3.3 chars/token) — inflate 25%.
            return cheap + cheap / 4
        }
        let appended = Array(messages[messageCountAtReport...])
        guard !appended.isEmpty else { return lastReportedInputTokens }
        return lastReportedInputTokens + AgentViewModel.estimateTokens(messages: appended)
    }

    /// True if we should attempt compaction for the given estimated token count.
    func shouldCompact(estimatedTokens: Int) -> Bool {
        if consecutiveFailures >= Self.maxFailures {
            // Circuit breaker tripped — but recover once the transcript has
            // grown another ~25% past the last failed attempt, instead of
            // never compacting again for the rest of the task.
            return tokensBeforeLastCompact > 0
                && estimatedTokens > tokensBeforeLastCompact + tokensBeforeLastCompact / 4
        }
        return estimatedTokens > compactThreshold
    }

    /// Record a compaction attempt result. Returns true if compaction actually reduced tokens.
    mutating func recordAttempt(tokensBefore: Int, tokensAfter: Int) -> Bool {
        tokensBeforeLastCompact = tokensBefore
        let reduced = tokensAfter < tokensBefore
        if reduced {
            consecutiveFailures = 0
            lastCompactSucceeded = true
        } else {
            consecutiveFailures += 1
            lastCompactSucceeded = false
        }
        return reduced
    }
}

extension AgentViewModel {
    // MARK: - Context Window

    /// Approximate context window for a provider/model. Single source of truth for
    /// both the token meter in ThinkingIndicatorView and the compaction threshold
    /// in CompactionState. The static per-provider size lives in the registry
    /// (`LLMProviderSetup.config(for:)`); providers that report a real per-model
    /// window at fetch time override it here.
    /// `model` is the model actually in use (tab override, fallback-chain model);
    /// nil = the provider's global selection. Looking up the global model for a
    /// fallback/tab model missed its real window and dropped to the 32K static size.
    func contextWindow(for provider: APIProvider, model: String? = nil) -> Int {
        // Explicit Ollama user setting wins — it's also what gets sent as num_ctx.
        if (provider == .ollama || provider == .localOllama) && localOllamaContextSize > 0 {
            return localOllamaContextSize
        }
        // Real per-model window reported at fetch time, else the registry's static size.
        if let ctx = modelContextWindows[provider][model ?? models[provider]], ctx > 0 { return ctx }
        return provider.config.contextSize
    }


    // MARK: - Message History Compression

    // NOTE: the old per-turn compressMessages sliding window is gone on purpose.
    // Rewriting the conversation middle on every request changed the serialized
    // prefix every turn, so provider prompt caches (Anthropic cache_control and
    // the automatic prefix caches on OpenAI-compatible providers) missed on the
    // whole conversation body each iteration. All truncation now happens inside
    // tieredCompact, which only fires past the token threshold — messages are
    // append-only between compaction events.

    /// Cache summaries so we don't re-summarize the same content.
    /// Keyed by SHA-256 of the content — `hashValue` is per-process seeded and
    /// collision-prone, and a collision would serve another tool result's summary.
    nonisolated(unsafe) private static var _summaryCache: [String: String] = [:]

    /// Stable content-addressed cache key.
    private static func cacheKey(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Async version: summarize old messages using Apple AI before sending.
    /// Call this before compressMessages for best results.
    static func summarizeOldMessages(_ messages: inout [[String: Any]], keepRecent: Int = 4) async {
        guard AppleIntelligenceMediator.shared.tokenCompressionEnabled else { return }
        guard #available(macOS 26.0, *), messages.count > keepRecent + 1, FoundationModelService.isAvailable else {
            return
        }
        // Bound the in-memory summary cache — long sessions previously grew it
        // without limit. Dropping it all is safe: entries are re-summarized on
        // demand and keyed by content hash.
        if _summaryCache.count > 512 { _summaryCache.removeAll() }

        let middleEnd = messages.count - keepRecent
        let session = LanguageModelSession(
            model: .default,
            instructions: Instructions("Summarize in 1-2 concise sentences. Keep file paths, function names, errors, and key results.")
        )

        for i in 1..<middleEnd {
            let role = messages[i]["role"] as? String ?? ""

            if role == "user" {
                if var blocks = messages[i]["content"] as? [[String: Any]] {
                    var changed = false
                    for j in 0..<blocks.count {
                        if let content = blocks[j]["content"] as? String, content.count > 300 {
                            let key = cacheKey(content)
                            if _summaryCache[key] == nil {
                                let input = LogLimits.trim(content, cap: LogLimits.summaryChars)
                                if let resp = try? await session.respond(to: input) {
                                    _summaryCache[key] = "[summary] " + resp.content
                                }
                            }
                            if let cached = _summaryCache[key] {
                                blocks[j]["content"] = cached
                                changed = true
                            }
                        }
                    }
                    if changed { messages[i]["content"] = blocks }
                } else if let text = messages[i]["content"] as? String, text.count > 300 {
                    let key = cacheKey(text)
                    if _summaryCache[key] == nil {
                        let input = LogLimits.trim(text, cap: LogLimits.summaryChars)
                        if let resp = try? await session.respond(to: input) {
                            _summaryCache[key] = "[summary] " + resp.content
                        }
                    }
                    if let cached = _summaryCache[key] { messages[i]["content"] = cached }
                }
            }
        }
    }

    // MARK: - Tiered Compaction (token-budget-aware)

    /// Produces the compaction summary for a request transcript (the live
    /// messages, images stripped, plus one summary-request user message).
    /// Returns nil on any failure so the caller falls back to pruning.
    typealias CompactSummarizer = @MainActor ([[String: Any]]) async -> String?

    /// The summary request carries prior summaries forward with newer turns.
    static let compactSummaryPrompt = """
        Create a concise continuation summary that will REPLACE the conversation history.
        Do NOT call tools. Reply in plain text, aiming for at most 1,200 words.
        Merge prior summaries with newer messages without repeating boilerplate.
        Preserve every distinct user request, correction and constraint, pending work,
        decisions, exact file paths, important errors, verification results and tool-result
        recovery IDs. Tool-output excerpts are incomplete: never invent omitted content.
        Use these sections, keeping code snippets only when essential to the next step:
        1. Primary Request and Intent
        2. Key Technical Concepts and Constraints
        3. Files and Changes
        4. Errors and Fixes
        5. Problem Solving
        6. User Requirements and Corrections
        7. Pending Tasks
        8. Current Work and Verification Status
        9. Next Step: one action aligned with the latest request, or say the task is finished.
        """

    /// Trailing messages every compaction tier keeps verbatim: `keepRecent`,
    /// shrunk (never below 1) until they fit in `maxTokens`. Without the token
    /// bound, a short transcript of a few huge tool results sits entirely
    /// inside the kept tail and no tier can shrink it.
    static func recentTailCount(_ messages: [[String: Any]], keepRecent: Int, maxTokens: Int?) -> Int {
        guard let maxTokens else { return keepRecent }
        var used = 0
        for (n, msg) in messages.suffix(keepRecent).reversed().enumerated() {
            used += estimateTokens(messages: [msg])
            if n > 0, used > maxTokens { return n }
        }
        return keepRecent
    }

    /// Compact by asking the active model for a structured summary and
    /// rebuilding the transcript as `[first user prompt] + summary + tail`.
    /// The summary sees the WHOLE transcript (up to the model's own window), so
    /// bigger models produce richer summaries automatically — unlike the
    /// on-device path, which is boxed into a 4K window. Returns false without
    /// touching `messages` on any failure.
    @MainActor
    static func compactWithLLM(
        _ messages: inout [[String: Any]],
        keepRecent: Int,
        tailTokenBudget: Int? = nil,
        requestTokenBudget: Int? = nil,
        summarizer: CompactSummarizer,
        log: ((String) -> Void)? = nil
    ) async -> Bool {
        let tailCount = recentTailCount(messages, keepRecent: keepRecent, maxTokens: tailTokenBudget)
        let middleCount = messages.count - 1 - tailCount
        // A tail shrunk to fit the budget means the middle is heavy even when short.
        guard middleCount >= (tailCount < keepRecent ? 1 : 4) else { return false }

        // Preserve user instructions, previous summaries and tool-call inputs.
        // Reduce only bulky tool output, on a copy, before considering a request.
        var request = messages
        stripOldImages(&request, keepRecentCount: 0)
        request.append(["role": "user", "content": compactSummaryPrompt])
        let fullRequestTokens = estimateTokens(messages: request)
        let budget = requestTokenBudget.map { min($0, 32_000) }
        if let budget {
            let toolUses = toolUseIndex(messages)
            for limit in [8_000, 2_000, 512] {
                let tokens = estimateTokens(messages: request)
                if tokens + tokens / 4 <= budget { break }
                for i in request.indices {
                    guard var blocks = request[i]["content"] as? [[String: Any]] else { continue }
                    for j in blocks.indices where blocks[j]["type"] as? String == "tool_result" {
                        if blocks[j]["is_error"] as? Bool == true { continue }
                        let id = blocks[j]["tool_use_id"] as? String
                        if let id, let name = toolUses[id]?["name"] as? String,
                           microcompactProtectedTools.contains(name) { continue }
                        // Match by ID: stripping images can shift block positions.
                        guard let id, !id.isEmpty,
                              let original = messages[i]["content"] as? [[String: Any]],
                              let result = original.first(where: { $0["tool_use_id"] as? String == id }) else { continue }
                        let text: String
                        if let value = result["content"] as? String {
                            text = value
                        } else if let nested = result["content"] as? [[String: Any]] {
                            text = nested.compactMap { $0["text"] as? String }.joined(separator: "\n")
                        } else { continue }
                        guard text.count > limit else { continue }
                        ToolResultCache.spill(toolUseID: id, content: text, toolUse: toolUses[id])
                        let recovery = " Full output: restore_tool_result(tool_use_id:\"\(id)\")."
                        blocks[j]["content"] = String(text.prefix(limit / 2))
                            + "\n[… tool output excerpted for summarization; \(text.count) original chars.\(recovery)]\n"
                            + String(text.suffix(limit / 2))
                    }
                    request[i]["content"] = blocks
                }
            }
            let tokens = estimateTokens(messages: request)
            guard tokens + tokens / 4 <= budget else {
                log?("⚠️ Summary input exceeds \(budget) tokens after tool-output reduction — falling back to prune without dropping instructions from the summary request")
                return false
            }
        }

        guard !Task.isCancelled else { return false }
        let requestTokens = estimateTokens(messages: request)
        log?("🗜️ Requesting LLM summary of \(messages.count) messages (~\(requestTokens) input tokens, reduced from ~\(fullRequestTokens))...")
        let started = Date()
        let result = await summarizer(request)
        log?("🗜️ Summary request finished in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        guard !Task.isCancelled else {
            log?("⚠️ LLM compaction summary cancelled")
            return false
        }
        guard let summary = result?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty else {
            // Nil can mean auth, timeout or transport failure, not just overflow.
            // Do not repeat an expensive request while discarding more history.
            log?("⚠️ LLM compaction summary failed — falling back to prune")
            return false
        }

        let firstMsg = messages[0]
        var tail = Array(messages.suffix(tailCount))
        let middle = Array(messages.dropFirst(1).dropLast(tailCount))

        // The dropped middle may hold tool results the model will want back —
        // spill them so restore_tool_result still works after compaction.
        // Block-array results (screenshots) are flattened to their text: this
        // tier runs BEFORE microcompact, so nothing else would spill them.
        let toolUses = toolUseIndex(messages)
        for msg in middle {
            guard let blocks = msg["content"] as? [[String: Any]] else { continue }
            for block in blocks where block["type"] as? String == "tool_result" {
                let id = block["tool_use_id"] as? String
                let content: String
                if let s = block["content"] as? String {
                    content = s
                } else if let nested = block["content"] as? [[String: Any]] {
                    content = nested.compactMap { $0["text"] as? String }.joined(separator: "\n")
                } else {
                    continue
                }
                ToolResultCache.spill(toolUseID: id, content: content, toolUse: id.flatMap { toolUses[$0] })
            }
        }
        demoteOrphanToolResults(&tail)

        let continuation = """
            This session is being continued from a previous conversation that ran out of context. \
            The conversation is summarized below:

            \(summary)

            Continue the task from exactly where it left off without asking the user any further questions. \
            Recent messages after this summary are preserved verbatim. \
            Older tool output was cleared — call restore_tool_result(tool_use_id:) to recover any of it \
            instead of re-reading files.
            """

        messages = [firstMsg]
        messages.append(["role": "user", "content": continuation])
        messages.append(["role": "assistant", "content": "Understood, continuing."])
        messages.append(contentsOf: tail)
        log?("🗜️ LLM compaction: summarized \(middle.count) messages (\(summary.count) chars), kept last \(tail.count)")
        return true
    }

    /// Compaction ladder: LLM summary on the active provider (when a summarizer
    /// is supplied) → Apple AI per-message summaries → structural prune.
    /// Returns true if tokens were meaningfully reduced.
    @MainActor
    static func tieredCompact(
        _ messages: inout [[String: Any]],
        state: inout CompactionState,
        summarizer: CompactSummarizer? = nil,
        force: Bool = false,
        log: ((String) -> Void)? = nil
    ) async -> Bool
    {
        // Structural compaction (microcompact / image strip / Tier 2 prune) is a
        // safety mechanism, not a feature: without it the conversation grows until
        // the provider rejects it. It runs regardless of the Token Compression
        // toggle. Only Tier 1 — Apple Intelligence summarization — respects it.
        //
        // Cheap check first so an under-threshold turn costs nothing. When the
        // provider has reported input_tokens for the previous request that
        // figure is authoritative (it includes system prompt + tool schemas);
        // otherwise fall back to an inflated chars/4 estimate. `force` skips
        // the check — the provider already rejected the transcript as too long.
        let measured = state.measuredTokens(for: messages)
        guard force || state.shouldCompact(estimatedTokens: measured) else { return false }

        // Without a usage report, confirm with the on-device counter before
        // paying for a compaction — chars/4 alone is too noisy to act on.
        let tokensBefore: Int
        if force || state.lastReportedInputTokens > 0 {
            tokensBefore = measured
        } else {
            tokensBefore = await preciseTokenCount(messages: messages)
            guard state.shouldCompact(estimatedTokens: tokensBefore) else { return false }
        }
        // Whatever happens below rewrites the transcript, so the last usage
        // report no longer describes it. Estimate until the next response.
        state.lastReportedInputTokens = 0
        state.messageCountAtReport = 0

        log?("🗜️ Compacting context (\(tokensBefore) est. tokens, threshold \(state.compactThreshold))...")

        // How many recent messages / tool results survive scales with the
        // model's context budget — a 131K local model keeps far more reads
        // intact than a 4K one, so big models stop losing files they just read.
        let keepRecent = max(6, min(24, state.compactThreshold / 6_000))
        // ...but never more than half the budget: a short transcript of a few
        // huge tool results must still shrink.
        let tailBudget = state.compactThreshold / 2

        // A single block bigger than the whole budget (a multi-MB tool result)
        // survives every tier below — they all keep recent messages verbatim —
        // and makes even the summary request overflow. Cap those first.
        capOversizedBlocks(&messages, maxChars: state.compactThreshold)

        // Tier 0: structured summary from the active model over the FULL
        // transcript. Runs before microcompact so the summarizer still sees
        // the tool output it is summarizing.
        if let summarizer {
            if await compactWithLLM(
                &messages, keepRecent: keepRecent, tailTokenBudget: tailBudget,
                requestTokenBudget: state.compactThreshold, summarizer: summarizer, log: log
            ) {
                let tokensAfterT0 = await preciseTokenCount(messages: messages)
                if state.recordAttempt(tokensBefore: tokensBefore, tokensAfter: tokensAfterT0) {
                    log?("🗜️ LLM compaction: \(tokensBefore) → \(tokensAfterT0) tokens")
                    return true
                }
            }
            // Task was stopped mid-summary — don't burn Apple AI + prune on a
            // transcript nobody will send.
            if Task.isCancelled { return false }
        }

        // Microcompact: clear old tool results to recoverable stubs.
        microcompact(&messages, keepRecent: max(3, keepRecent), maxKeptTokens: tailBudget)

        // Strip images — they're huge and won't summarize well
        stripOldImages(&messages)

        // Tier 1: Apple AI summarization (fast, on-device).
        if FoundationModelService.isAvailable, AppleIntelligenceMediator.shared.tokenCompressionEnabled {
            await summarizeOldMessages(&messages)
            let tokensAfterT1 = await preciseTokenCount(messages: messages)
            if state.recordAttempt(tokensBefore: tokensBefore, tokensAfter: tokensAfterT1) {
                log?("🗜️ Apple AI compaction: \(tokensBefore) → \(tokensAfterT1) tokens")
                if tokensAfterT1 <= state.compactThreshold { return true }
            }
        }

        // Tier 2: Aggressive prune (drops middle messages into summary).
        pruneMessages(&messages, keepRecent: keepRecent, maxTailTokens: tailBudget)
        let tokensAfterT2 = await preciseTokenCount(messages: messages)
        let reduced = state.recordAttempt(tokensBefore: tokensBefore, tokensAfter: tokensAfterT2)
        if reduced {
            log?("🗜️ Pruned context: \(tokensBefore) → \(tokensAfterT2) tokens")
        } else {
            log?("⚠️ Compaction had no effect (\(state.consecutiveFailures)/\(CompactionState.maxFailures) failures)")
        }
        return reduced
    }


    // MARK: - Post-compaction re-attachment (Tier 7.4)

    /// What the model loses at compaction and needs back immediately: open
    /// goal criteria, the active plan checklist, and the current content of
    /// files edited this task (up to 5, ~10K tokens total). Also resets the
    /// read-dedup cache for the tab — the file contents are no longer in
    /// context, so a re-read is legitimate again. Returns nil when there is
    /// nothing to re-attach.
    func postCompactReattachment(tabID: UUID) -> String? {
        Self.clearReadCountsForTab(tabID: tabID)
        var parts: [String] = []
        if let goal = GoalStateStore.shared.current, !goal.openCriteria.isEmpty {
            parts.append(
                "OPEN GOAL — \(goal.goal)\nRemaining criteria:\n- "
                    + goal.openCriteria.map(\.text).joined(separator: "\n- ")
            )
        }
        let plan = PlanStateStore.promptBlock(projectFolder: projectFolder)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !plan.isEmpty { parts.append(plan) }

        var budget = 40_000 // chars ≈ 10K tokens across all files
        for path in FileBackupService.shared.snapshottedFiles().suffix(5) {
            guard budget > 0, let content = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            let head = String(content.prefix(min(8_000, budget)))
            budget -= head.count
            let scope = head.count < content.count ? "first \(head.count) of \(content.count) chars" : "full file"
            parts.append("FILE \(path) (\(scope), current on disk):\n```\n\(head)\n```")
        }
        guard !parts.isEmpty else { return nil }
        return "[Context restored after compaction]\n\n"
            + parts.joined(separator: "\n\n")
            + "\n\nRead-dedup was reset: you may re-read any file whose content is no longer in context."
    }

    /// Append `text` to the transcript as part of the last user message (or a
    /// new one) so the re-attachment lives inside the frozen post-compaction
    /// prefix instead of breaking user/assistant alternation.
    static func appendUserText(_ text: String, to messages: inout [[String: Any]]) {
        if let last = messages.last, last["role"] as? String == "user" {
            var blocks: [[String: Any]]
            if let existing = last["content"] as? [[String: Any]] {
                blocks = existing
            } else {
                blocks = [["type": "text", "text": last["content"] as? String ?? ""]]
            }
            blocks.append(["type": "text", "text": text])
            messages[messages.count - 1]["content"] = blocks
        } else {
            messages.append(["role": "user", "content": text])
        }
    }

    // MARK: - Oversized block cap

    /// Truncate any single message text / tool_result longer than `maxChars`
    /// to a head + tail excerpt. Tool results are spilled first so
    /// restore_tool_result can still recover the full text.
    static func capOversizedBlocks(_ messages: inout [[String: Any]], maxChars: Int) {
        let limit = max(8_000, maxChars)
        let toolUses = toolUseIndex(messages)
        func cap(_ text: String, id: String?) -> String {
            let half = limit / 2
            var note = "\n\n[… \(text.count - limit) chars truncated to fit the context window"
            if let id, !id.isEmpty {
                ToolResultCache.spill(toolUseID: id, content: text, toolUse: toolUses[id])
                note += " — full content via restore_tool_result(tool_use_id:\"\(id)\")"
            }
            return String(text.prefix(half)) + note + " …]\n\n" + String(text.suffix(half))
        }
        for i in messages.indices {
            if let text = messages[i]["content"] as? String {
                if text.count > limit { messages[i]["content"] = cap(text, id: nil) }
                continue
            }
            guard var blocks = messages[i]["content"] as? [[String: Any]] else { continue }
            var changed = false
            for j in blocks.indices {
                let id = blocks[j]["tool_use_id"] as? String
                if let text = blocks[j]["text"] as? String, text.count > limit {
                    blocks[j]["text"] = cap(text, id: nil)
                    changed = true
                } else if let text = blocks[j]["content"] as? String, text.count > limit {
                    blocks[j]["content"] = cap(text, id: id)
                    changed = true
                } else if var nested = blocks[j]["content"] as? [[String: Any]] {
                    for k in nested.indices {
                        if let text = nested[k]["text"] as? String, text.count > limit {
                            nested[k]["text"] = cap(text, id: id)
                            changed = true
                        }
                    }
                    blocks[j]["content"] = nested
                }
            }
            if changed { messages[i]["content"] = blocks }
        }
    }

    // MARK: - Microcompaction (clear old tool results)

    /// Tier 7.6: gap after which a carried-over transcript is treated as cold.
    /// Provider prompt caches expire well inside an hour, so nothing is saved
    /// by keeping stale tool results verbatim — clear all but the last 5.
    static let staleContinuationGap: TimeInterval = 60 * 60

    /// Time-based microcompact at task start. `lastActivity` is when the
    /// previous task last touched `messages`; returns true when the gap
    /// exceeded `gap` and old tool results were cleared.
    @discardableResult
    static func microcompactIfStale(
        _ messages: inout [[String: Any]],
        lastActivity: Date?,
        now: Date = Date(),
        gap: TimeInterval = staleContinuationGap
    ) -> Bool {
        guard let lastActivity, !messages.isEmpty,
              now.timeIntervalSince(lastActivity) > gap else { return false }
        microcompact(&messages, keepRecent: 5)
        return true
    }

    /// Clear old tool_result content to save tokens while preserving message structure.
    /// Keeps only the last `keepRecent` tool results intact; older ones are replaced
    /// with a short self-describing stub (head preview + restore instructions) so the
    /// model knows WHAT was cleared and how to get it back — instead of re-reading
    /// the same file in a loop.
    /// Tool results that are never cleared by microcompact: small, and the
    /// model steers on them (goal/plan state, user answers, sub-agent
    /// findings, memory). Everything else — file reads, shell output,
    /// searches, web fetches, edits — is cheap to recover via
    /// restore_tool_result and is what actually fills the window.
    static let microcompactProtectedTools: Set<String> = [
        "goal_state", "plan", "plan_mode", "ask_user", "task_complete", "done",
        "memory", "restore_tool_result", "spawn_agent", "tell_agent", "skill"
    ]

    /// tool_use id → the originating `tool_use` block (name + input), so spills
    /// can record provenance and protected results can be skipped.
    static func toolUseIndex(_ messages: [[String: Any]]) -> [String: [String: Any]] {
        var index: [String: [String: Any]] = [:]
        for msg in messages where msg["role"] as? String == "assistant" {
            guard let blocks = msg["content"] as? [[String: Any]] else { continue }
            for block in blocks where block["type"] as? String == "tool_use" {
                if let id = block["id"] as? String { index[id] = block }
            }
        }
        return index
    }

    static func microcompact(_ messages: inout [[String: Any]], keepRecent: Int = 3, maxKeptTokens: Int? = nil) {
        // No toggle gate — clearing stale tool results (spilled to ToolResultCache
        // first, so nothing is lost) is structural recovery, not an Apple
        // Intelligence feature.
        let toolUses = toolUseIndex(messages)
        // Find all tool_result indices
        var toolResultIndices: [(msgIdx: Int, blockIdx: Int)] = []
        for (i, msg) in messages.enumerated() {
            if let blocks = msg["content"] as? [[String: Any]] {
                for (j, block) in blocks.enumerated() {
                    guard block["type"] as? String == "tool_result" else { continue }
                    if let id = block["tool_use_id"] as? String,
                       let name = toolUses[id]?["name"] as? String,
                       microcompactProtectedTools.contains(name)
                    {
                        continue
                    }
                    if let content = block["content"] as? String,
                       content.count > 100,
                       !content.hasPrefix("[cleared")
                    {
                        toolResultIndices.append((i, j))
                    } else if let nested = block["content"] as? [[String: Any]] {
                        // Block-array content (image/screenshot returns) — huge
                        // and previously never compacted.
                        let hasImage = nested.contains { $0["type"] as? String == "image" }
                        let textLen = nested.compactMap { $0["text"] as? String }.reduce(0) { $0 + $1.count }
                        if hasImage || textLen > 100 { toolResultIndices.append((i, j)) }
                    }
                }
            }
        }
        // Clear all but the last keepRecent — and, with a budget, all but the
        // newest ones that fit in `maxKeptTokens` (always at least one).
        var clearCount = max(0, toolResultIndices.count - keepRecent)
        if let maxKeptTokens {
            var used = 0
            for (n, idx) in toolResultIndices[clearCount...].reversed().enumerated() {
                let block = (messages[idx.msgIdx]["content"] as? [[String: Any]])?[idx.blockIdx] ?? [:]
                used += estimateTokens(messages: [["role": "user", "content": [block]]])
                if n > 0, used > maxKeptTokens {
                    clearCount = toolResultIndices.count - n
                    break
                }
            }
        }
        for k in 0..<clearCount {
            let (i, j) = toolResultIndices[k]
            if var blocks = messages[i]["content"] as? [[String: Any]] {
                // Spill before clearing — otherwise this content is unrecoverable.
                if let content = blocks[j]["content"] as? String {
                    let id = blocks[j]["tool_use_id"] as? String
                    ToolResultCache.spill(toolUseID: id, content: content, toolUse: id.flatMap { toolUses[$0] })
                    blocks[j]["content"] = clearedStub(content: content, toolUseID: id)
                } else if let nested = blocks[j]["content"] as? [[String: Any]] {
                    // Flatten block-array content: spill the text, drop images.
                    let text = nested.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    let imageCount = nested.filter { $0["type"] as? String == "image" }.count
                    let id = blocks[j]["tool_use_id"] as? String
                    ToolResultCache.spill(toolUseID: id, content: text, toolUse: id.flatMap { toolUses[$0] })
                    let header = imageCount > 0 ? "[\(imageCount) image(s) removed]\n" : ""
                    let recoverable = text.utf8.count >= ToolResultCache.minSpillBytes
                    blocks[j]["content"] = clearedStub(content: header + text, toolUseID: recoverable ? id : nil)
                }
                messages[i]["content"] = blocks
            }
        }
    }

    /// Build the replacement text for a cleared tool result. Keeps a 2-line head
    /// preview (usually enough to identify which file/command it was) and tells
    /// the model exactly how to recover the full text — so it calls
    /// restore_tool_result instead of re-reading the file.
    private static func clearedStub(content: String, toolUseID: String?) -> String {
        let head = content
            .split(separator: "\n", omittingEmptySubsequences: true)
            .prefix(2)
            .map { String($0.prefix(120)) }
            .joined(separator: "\n")
        var stub = "[cleared to save context]\n\(head)\n"
        if let toolUseID, !toolUseID.isEmpty {
            stub += "Full content preserved — call restore_tool_result(tool_use_id:\"\(toolUseID)\") "
                + "to recover it. Do NOT re-read the file."
        } else {
            stub += "Re-run the tool only if this content is needed again."
        }
        return stub
    }

    // MARK: - Token Counting (precise via Apple AI on macOS 26.4+, fallback ~4 chars/token)

    /// Count tokens using Apple Intelligence's tokenCount(for:) when available (macOS 26.4+),
    /// falls back to ~4 chars per token estimate otherwise.
    @MainActor
    private static func countTokens(for text: String) async -> Int {
        if #available(macOS 26.4, *), FoundationModelService.isAvailable {
            do {
                return try await SystemLanguageModel.default.tokenCount(for: text)
            } catch {
                // Fall through to estimate
            }
        }
        return max(1, text.count / 4)
    }

    /// Synchronous ~4 chars per token estimate (used when async isn't available).
    private static func estimateTokensFallback(chars: Int) -> Int {
        max(1, chars / 4)
    }

    /// Flat token cost per attached image. Base64 length is NOT token length —
    /// the API bills a screenshot at roughly this much regardless of encoding.
    static let imageTokenEstimate = 1_600

    /// Walk a message array collecting countable text (including tool_use
    /// input JSON, which a write_file call can fill with an entire file) and
    /// the number of image blocks. Both counters previously skipped images
    /// and tool inputs, so vision-heavy and edit-heavy conversations
    /// undercounted badly and compaction/budget guards fired late or never.
    private static func countableContent(_ messages: [[String: Any]]) -> (text: String, imageTokens: Int) {
        var allText = ""
        var imageTokens = 0
        for msg in messages {
            if let text = msg["content"] as? String {
                allText += text
            } else if let blocks = msg["content"] as? [[String: Any]] {
                for block in blocks {
                    if let text = block["text"] as? String { allText += text }
                    else if let text = block["content"] as? String { allText += text }
                    else if let nested = block["content"] as? [[String: Any]] {
                        // tool_result with block-array content (image/screenshot
                        // returns) — previously invisible to both counters.
                        for n in nested {
                            if let t = n["text"] as? String { allText += t }
                            if n["type"] as? String == "image" { imageTokens += imageTokenEstimate }
                        }
                    }
                    if block["type"] as? String == "image" { imageTokens += imageTokenEstimate }
                    if let input = block["input"] as? [String: Any],
                       let data = try? JSONSerialization.data(withJSONObject: input)
                    {
                        allText += String(decoding: data, as: UTF8.self)
                    }
                }
            }
        }
        return (allText, imageTokens)
    }

    /// Count input tokens from message array.
    static func estimateTokens(messages: [[String: Any]]) -> Int {
        let (text, imageTokens) = countableContent(messages)
        return estimateTokensFallback(chars: text.count) + imageTokens
    }

    /// Precise async token count using Apple Intelligence when available.
    @MainActor
    static func preciseTokenCount(messages: [[String: Any]]) async -> Int {
        let (text, imageTokens) = countableContent(messages)
        return await countTokens(for: text) + imageTokens
    }

    /// Count output tokens from response content blocks.
    static func estimateTokens(content: [[String: Any]]) -> Int {
        var chars = 0
        for block in content {
            if let text = block["text"] as? String { chars += text.count }
            if let input = block["input"] as? [String: Any],
               let data = try? JSONSerialization.data(withJSONObject: input)
            {
                chars += data.count
            }
        }
        return estimateTokensFallback(chars: chars)
    }
}
