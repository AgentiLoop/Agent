import Testing
import Foundation
@testable import Agent_

// Eval suite for the agentic harness guards: failure classification,
// broken-record fingerprinting, stop_reason routing, typed tool errors,
// goal-state evidence gating, and plan surfacing. These are the mechanisms
// that keep the autonomous loop honest — regressions here silently degrade
// every task, so each guard gets deterministic coverage.

@Suite("HarnessGuards")
@MainActor
struct HarnessGuardTests {

    // MARK: - Task history growth

    @Test("Condensing task history over and over stays bounded and keeps the newest task")
    func taskHistoryStaysBounded() {
        var records: [TaskRecord] = []
        for round in 0..<50 {
            records += (0..<10).map {
                TaskRecord(prompt: "task \(round)-\($0)", summary: String(repeating: "x", count: 500), commandsRun: [])
            }
            records = [TaskHistory.condensed(records)]
            #expect(records[0].summary.count <= TaskHistory.maxSummaryChars)
        }
        #expect(records[0].isSummary)
        #expect(records[0].summary.contains("- task 49-9: "))
    }

    @Test("An already bloated history record is shrunk, a normal one is untouched")
    func bloatedTaskRecordIsShrunk() {
        let big = TaskRecord(prompt: "p", summary: String(repeating: "a", count: 1_000_000) + "END", commandsRun: [], isSummary: true)
        let fixed = TaskHistory.bounded(big)
        #expect(fixed.id == big.id)
        #expect(fixed.summary.count == TaskHistory.maxSummaryChars)
        #expect(fixed.summary.hasSuffix("END"))
        #expect(TaskHistory.bounded(TaskRecord(prompt: "p", summary: "short", commandsRun: [])).summary == "short")
    }

    // MARK: - isToolFailure (status-line-only classification)

    @Test("Error status line is a failure")
    func errorPrefixIsFailure() {
        #expect(AgentViewModel.isToolFailure(output: "Error: old_string not found in file"))
        #expect(AgentViewModel.isToolFailure(output: "❌ build failed"))
        #expect(AgentViewModel.isToolFailure(output: "warning: something went sideways"))
        #expect(AgentViewModel.isToolFailure(output: "edit rejected by user"))
        #expect(AgentViewModel.isToolFailure(output: "no changes made"))
    }

    @Test("Success output mentioning 'error:' later is NOT a failure")
    func errorInBodyIsNotFailure() {
        // A successful edit echoes file content — if that content contains
        // "error:" the guard must not trip (the original false-positive bug).
        let output = "Replaced 1 occurrence in XcodeService.swift\nif result.contains(\"error:\") { return }"
        #expect(!AgentViewModel.isToolFailure(output: output))
    }

    @Test("Plain success output is not a failure")
    func successIsNotFailure() {
        #expect(!AgentViewModel.isToolFailure(output: "Wrote 42 lines to /tmp/x.swift"))
        #expect(!AgentViewModel.isToolFailure(output: "Build succeeded"))
    }

    // MARK: - toolCallFingerprint (broken-record guard)

    @Test("Fingerprint is deterministic regardless of key insertion order")
    func fingerprintDeterministic() {
        let a: [String: Any] = ["path": "/tmp/x", "limit": 10]
        let b: [String: Any] = ["limit": 10, "path": "/tmp/x"]
        #expect(AgentViewModel.toolCallFingerprint(name: "read_file", input: a)
             == AgentViewModel.toolCallFingerprint(name: "read_file", input: b))
    }

    @Test("Fingerprint differs on different input or tool name")
    func fingerprintDiffers() {
        let a: [String: Any] = ["path": "/tmp/x"]
        let b: [String: Any] = ["path": "/tmp/y"]
        #expect(AgentViewModel.toolCallFingerprint(name: "read_file", input: a)
             != AgentViewModel.toolCallFingerprint(name: "read_file", input: b))
        #expect(AgentViewModel.toolCallFingerprint(name: "read_file", input: a)
             != AgentViewModel.toolCallFingerprint(name: "list_files", input: a))
    }

    @Test("Polling/wait tools are exempt from the repeat guard")
    func repeatExemptions() {
        #expect(AgentViewModel.repeatExemptTools.contains("wait_for_element"))
        #expect(AgentViewModel.repeatExemptTools.contains("task_complete"))
        #expect(AgentViewModel.repeatExemptTools.contains("ask_user"))
        #expect(!AgentViewModel.repeatExemptTools.contains("edit_file"))
    }

    // MARK: - routeStopReason (loop control)

    @Test("tool_use stop with no parsable tool call → retry")
    func malformedToolCallRetries() {
        let route = AgentViewModel.routeStopReason(
            stopReason: "tool_use", hasToolUse: false, hasPendingTools: false,
            responseText: "", openCriteria: [], retriesUsed: 0)
        guard case .retry(let correction, _) = route else {
            Issue.record("Expected .retry, got .proceed"); return
        }
        #expect(correction.contains("malformed") || correction.contains("Re-issue"))
    }

    @Test("max_tokens truncation without tool use → retry to continue")
    func maxTokensRetries() {
        let route = AgentViewModel.routeStopReason(
            stopReason: "max_tokens", hasToolUse: false, hasPendingTools: false,
            responseText: "half a thought", openCriteria: [], retriesUsed: 0)
        guard case .retry(let correction, _) = route else {
            Issue.record("Expected .retry, got .proceed"); return
        }
        #expect(correction.contains("Output token limit hit"))
        #expect(correction.contains("smaller pieces"))
    }

    @Test("10.1: max_tokens continuations use their own counter and cap")
    func maxTokensOwnCounter() {
        // Shared counter exhausted (3 malformed bounces) — truncation still continues
        let route = AgentViewModel.routeStopReason(
            stopReason: "max_tokens", hasToolUse: false, hasPendingTools: false,
            responseText: "", openCriteria: [], retriesUsed: 3, maxTokensRetriesUsed: 0)
        guard case .retry = route else { Issue.record("Expected .retry"); return }
        // Own cap reached → proceed even with the shared counter fresh
        let capped = AgentViewModel.routeStopReason(
            stopReason: "max_tokens", hasToolUse: false, hasPendingTools: false,
            responseText: "", openCriteria: [], retriesUsed: 0, maxTokensRetriesUsed: 3)
        #expect(capped == .proceed)
    }

    @Test("10.1: escalation doubles but never past the context window; tiny windows get none")
    func maxTokensEscalationBounds() {
        // 1M window: plain doubling, no fixed cap
        #expect(AgentViewModel.escalatedMaxTokens(current: 16_384, contextWindow: 1_000_000, lastInputTokens: 50_000) == 32_768)
        #expect(AgentViewModel.escalatedMaxTokens(current: 48_000, contextWindow: 1_000_000, lastInputTokens: 50_000) == 96_000)
        // 32K window with 10K input: room = 21K → 16384 fits
        #expect(AgentViewModel.escalatedMaxTokens(current: 8_192, contextWindow: 32_000, lastInputTokens: 10_000) == 16_384)
        // 16K window with 6K input: room 9K < 16384 → bumped only to what fits
        #expect(AgentViewModel.escalatedMaxTokens(current: 8_192, contextWindow: 16_000, lastInputTokens: 6_000) == 9_000)
        // 16K window with 8K input: room 7K < current → nothing to gain
        #expect(AgentViewModel.escalatedMaxTokens(current: 8_192, contextWindow: 16_000, lastInputTokens: 8_000) == nil)
        // 4K window: never
        #expect(AgentViewModel.escalatedMaxTokens(current: 8_192, contextWindow: 4_096, lastInputTokens: 0) == nil)
        #expect(AgentViewModel.escalatedMaxTokens(current: 0, contextWindow: 200_000, lastInputTokens: 0) == nil)
    }

    @Test("10.1: escalation never doubles past the model's learned output cap (Fable: 128K on a 1M window)")
    func maxTokensEscalationRespectsModelCap() {
        // Already at the cap → nothing to gain, no 400-bait retry
        #expect(AgentViewModel.escalatedMaxTokens(current: 128_000, contextWindow: 1_000_000, lastInputTokens: 50_000, modelCap: 128_000) == nil)
        // Below the cap → doubles, but clamps to the cap
        #expect(AgentViewModel.escalatedMaxTokens(current: 100_000, contextWindow: 1_000_000, lastInputTokens: 50_000, modelCap: 128_000) == 128_000)
        #expect(AgentViewModel.escalatedMaxTokens(current: 32_000, contextWindow: 1_000_000, lastInputTokens: 50_000, modelCap: 128_000) == 64_000)
        // Unknown cap (nil / 0) → unchanged behaviour
        #expect(AgentViewModel.escalatedMaxTokens(current: 128_000, contextWindow: 1_000_000, lastInputTokens: 50_000, modelCap: nil) == 256_000)
        #expect(AgentViewModel.escalatedMaxTokens(current: 128_000, contextWindow: 1_000_000, lastInputTokens: 50_000, modelCap: 0) == 256_000)
    }

    @Test("Default Claude max_tokens is a percentage of the window, clamped to the model's learned cap")
    func defaultClaudeMaxTokensScalesWithWindow() {
        #expect(AgentViewModel.outputBudgetFraction == 0.5)
        #expect(AgentViewModel.defaultClaudeMaxTokens(contextWindow: 200_000) == 100_000)
        #expect(AgentViewModel.defaultClaudeMaxTokens(contextWindow: 1_000_000) == 500_000)
        #expect(AgentViewModel.defaultClaudeMaxTokens(contextWindow: 1_000_000, modelCap: 128_000) == 128_000)
        #expect(AgentViewModel.defaultClaudeMaxTokens(contextWindow: 200_000, modelCap: 64_000) == 64_000)
        #expect(AgentViewModel.defaultClaudeMaxTokens(contextWindow: 0) == 4_096)
    }

    @Test("Anthropic max_tokens ceiling rejection is parsed into (requested, limit, model)")
    func parseMaxOutputCap() {
        let msg = "Anthropic 400 (invalid_request_error): max_tokens: 500000 > 128000, which is the maximum allowed number of output tokens for claude-fable-5-1"
        let p = AgentViewModel.parseMaxOutputCap(msg)
        #expect(p?.requested == 500_000)
        #expect(p?.limit == 128_000)
        #expect(p?.model == "claude-fable-5-1")
        #expect(AgentViewModel.parseMaxOutputCap("input length and max_tokens exceed context limit: 900000 + 200000 > 1000000") == nil)
        #expect(AgentViewModel.parseMaxOutputCap("max_tokens must be a positive integer") == nil)
    }

    @Test("end_turn with open goal criteria → retry listing the criteria")
    func openCriteriaRetries() {
        let route = AgentViewModel.routeStopReason(
            stopReason: "end_turn", hasToolUse: false, hasPendingTools: false,
            responseText: "all done!", openCriteria: ["build passes"], retriesUsed: 0)
        guard case .retry(let correction, _) = route else {
            Issue.record("Expected .retry, got .proceed"); return
        }
        #expect(correction.contains("build passes"))
    }

    @Test("end_turn claiming an action without a tool call → retry")
    func actionClaimRetries() {
        let route = AgentViewModel.routeStopReason(
            stopReason: "end_turn", hasToolUse: false, hasPendingTools: false,
            responseText: "I searched the repo and found nothing.",
            openCriteria: [], retriesUsed: 0)
        guard case .retry(let correction, _) = route else {
            Issue.record("Expected .retry, got .proceed"); return
        }
        #expect(correction.contains("action not performed"))
    }

    @Test("Retry cap: 3 retries used → always proceed")
    func retryCapProceeds() {
        let route = AgentViewModel.routeStopReason(
            stopReason: "tool_use", hasToolUse: false, hasPendingTools: false,
            responseText: "", openCriteria: ["x"], retriesUsed: 3)
        #expect(route == .proceed)
    }

    @Test("Normal tool_use turn → proceed")
    func normalTurnProceeds() {
        let route = AgentViewModel.routeStopReason(
            stopReason: "tool_use", hasToolUse: true, hasPendingTools: true,
            responseText: "", openCriteria: [], retriesUsed: 0)
        #expect(route == .proceed)
    }

    // MARK: - GoalStateStore (evidence-gated completion)

    private func freshGoalStore() -> GoalStateStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HarnessGuardTests-\(UUID().uuidString)", isDirectory: true)
        return GoalStateStore(directory: dir)
    }

    @Test("New goal starts with all criteria open")
    func goalStartsOpen() {
        let store = freshGoalStore()
        let state = store.set(goal: "Ship feature", criteria: ["builds", "tests pass"])
        #expect(state.openCriteria.count == 2)
        #expect(!state.allCriteriaDone)
        #expect(!store.isVerified)
    }

    @Test("Criterion marked done WITHOUT evidence is flagged unevidenced")
    func unevidencedFlagged() {
        let store = freshGoalStore()
        store.set(goal: "g", criteria: ["builds"])
        _ = store.setCriterion(text: "builds", done: true, evidence: nil)
        #expect(store.unevidencedCriteria.count == 1)
    }

    @Test("Criterion marked done WITH evidence verifies the goal")
    func evidencedVerifies() {
        let store = freshGoalStore()
        store.set(goal: "g", criteria: ["builds"])
        _ = store.setCriterion(text: "builds", done: true, evidence: "xcode build succeeded")
        #expect(store.unevidencedCriteria.isEmpty)
        #expect(store.isVerified)
    }

    @Test("Prompt block lists open criteria and blocks task_complete")
    func goalPromptBlock() {
        let store = freshGoalStore()
        store.set(goal: "Ship it", criteria: ["builds"])
        let block = store.promptBlock
        #expect(block.contains("Ship it"))
        #expect(block.contains("[ ] builds"))
        #expect(block.contains("may NOT call task_complete"))
    }

    @Test("Clear removes the goal entirely")
    func goalClear() {
        let store = freshGoalStore()
        store.set(goal: "g", criteria: ["c"])
        store.clear()
        #expect(store.current == nil)
        #expect(store.isVerified) // no goal = nothing to verify
    }

    // MARK: - PlanStateStore (plan surfacing)

    /// Create a temp "git repo" with a plan file; returns the repo root.
    private func makePlanRepo(planMarkdown: String?) throws -> String {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlanRepo-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        if let md = planMarkdown {
            let plans = root.appendingPathComponent(".agent/plans", isDirectory: true)
            try fm.createDirectory(at: plans, withIntermediateDirectories: true)
            try md.write(to: plans.appendingPathComponent("plan_main.md"), atomically: true, encoding: .utf8)
        }
        return root.path
    }

    @Test("Active plan with open steps is surfaced in the prompt block")
    func planSurfaced() throws {
        let md = """
        # My Plan

        - [✅] 1. Done step
        - [ ] 2. Open step

        ---
        *Status: 1 done*
        """
        let root = try makePlanRepo(planMarkdown: md)
        let block = PlanStateStore.promptBlock(projectFolder: root)
        #expect(block.contains("ACTIVE PLAN — My Plan (1/2 done)"))
        #expect(block.contains("Open step"))
        #expect(block.contains("plan_mode"))
    }

    @Test("Fully completed plan produces no prompt block")
    func completedPlanSilent() throws {
        let md = "# Done Plan\n\n- [✅] 1. a\n- [✅] 2. b\n"
        let root = try makePlanRepo(planMarkdown: md)
        #expect(PlanStateStore.promptBlock(projectFolder: root).isEmpty)
    }

    @Test("No plan file produces no prompt block")
    func noPlanSilent() throws {
        let root = try makePlanRepo(planMarkdown: nil)
        #expect(PlanStateStore.promptBlock(projectFolder: root).isEmpty)
    }

    @Test("Folder outside a git repo produces no prompt block")
    func noGitRepoSilent() {
        #expect(PlanStateStore.promptBlock(projectFolder: "/tmp").isEmpty)
    }

    // MARK: - Tier 10.4: periodic goal-state reminder

    @Test("10.4: open criteria are re-listed every 10 turns unless goal_state was touched")
    func goalReminderCadence() {
        let open = ["build passes", "tests green"]
        // Not yet 10 turns since last activity
        #expect(AgentViewModel.goalReminderBlock(openCriteria: open, iteration: 9, lastGoalActivity: 0) == nil)
        // 10 turns → reminder listing every open criterion
        let block = AgentViewModel.goalReminderBlock(openCriteria: open, iteration: 10, lastGoalActivity: 0)
        #expect(block?.contains("- build passes") == true)
        #expect(block?.contains("- tests green") == true)
        #expect(block?.contains("goal_state") == true)
        // goal_state call at iteration 8 resets the clock
        #expect(AgentViewModel.goalReminderBlock(openCriteria: open, iteration: 15, lastGoalActivity: 8) == nil)
        #expect(AgentViewModel.goalReminderBlock(openCriteria: open, iteration: 18, lastGoalActivity: 8) != nil)
        // Nothing open → never
        #expect(AgentViewModel.goalReminderBlock(openCriteria: [], iteration: 50, lastGoalActivity: 0) == nil)
    }

    // MARK: - Tier 10.5: cache-warmth reminder for ≥1M windows

    @Test("10.5: cache-warmth note fires once past 25% of a ≥1M window, never on small windows")
    func cacheWarmthReminder() {
        // 200K window → never, even at 90%
        #expect(AgentViewModel.cacheWarmthReminderBlock(contextWindow: 200_000, inputTokens: 180_000, alreadySent: false) == nil)
        // 1M window under 25% → nil
        #expect(AgentViewModel.cacheWarmthReminderBlock(contextWindow: 1_000_000, inputTokens: 249_000, alreadySent: false) == nil)
        // 1M window at 26% → note with usage and the restore_tool_result hint
        let note = AgentViewModel.cacheWarmthReminderBlock(contextWindow: 1_000_000, inputTokens: 260_000, alreadySent: false)
        #expect(note?.contains("260K of the 1M-token window (26%)") == true)
        #expect(note?.contains("restore_tool_result") == true)
        // Already sent → nil
        #expect(AgentViewModel.cacheWarmthReminderBlock(contextWindow: 1_000_000, inputTokens: 600_000, alreadySent: true) == nil)
        // No reported usage (estimate-only providers) → nil
        #expect(AgentViewModel.cacheWarmthReminderBlock(contextWindow: 1_000_000, inputTokens: 0, alreadySent: false) == nil)
    }

    // MARK: - Tier 10.3: input + max_tokens overflow

    @Test("10.3: 'A + B > C' overflow parses and lowers max_tokens instead of pruning")
    func inputPlusMaxTokensOverflow() {
        let msg = "invalid_request_error: input length and `max_tokens` exceed context limit: 28500 + 8192 > 32768"
        let parsed = AgentViewModel.parseInputPlusMaxTokensOverflow(msg)
        #expect(parsed?.input == 28_500)
        #expect(parsed?.maxTokens == 8_192)
        #expect(parsed?.limit == 32_768)
        // 32768 - 28500 - 1000 = 3268 → still above the 3000 floor
        #expect(AgentViewModel.loweredMaxTokens(limit: 32_768, input: 28_500) == 3_268)
        // Floor at 3000 even when nothing really fits
        #expect(AgentViewModel.loweredMaxTokens(limit: 16_000, input: 15_500) == 3_000)
        // Other overflow messages don't match → compaction path
        #expect(AgentViewModel.parseInputPlusMaxTokensOverflow("prompt is too long: 210000 tokens > 200000 maximum") == nil)
        #expect(AgentViewModel.parseInputPlusMaxTokensOverflow("max_tokens must be a positive integer") == nil)
    }

    // MARK: - Tier 10.2: retry delay

    @Test("10.2: retry delay is exponential with 25% jitter, capped at 32s; Retry-After wins")
    func retryDelayLadder() {
        #expect(LLMRateLimiter.retryDelay(attempt: 1, jitter: 0) == 0.5)
        #expect(LLMRateLimiter.retryDelay(attempt: 2, jitter: 0) == 1.0)
        #expect(LLMRateLimiter.retryDelay(attempt: 5, jitter: 0) == 8.0)
        #expect(LLMRateLimiter.retryDelay(attempt: 10, jitter: 0) == 32.0)
        #expect(LLMRateLimiter.retryDelay(attempt: 3, jitter: 0.25) == 2.5)
        // Random jitter stays within [base, base*1.25]
        let d = LLMRateLimiter.retryDelay(attempt: 4)
        #expect(d >= 4.0 && d <= 5.0)
        // Server-supplied Retry-After overrides the ladder
        #expect(LLMRateLimiter.retryDelay(attempt: 1, retryAfter: 17) == 17)
        #expect(LLMRateLimiter.parseRetryAfter("17") == 17)
    }

    // MARK: - Tier 9.1: oversized tool results persisted at emission

    @Test("Oversized shell output → preview + restore hint; small/read_file/restore pass through")
    func persistOversizedResult() {
        let big = (0..<3_000).map { "line \($0)" }.joined(separator: "\n") // > 20K chars
        let id = "toolu_persist_\(UUID().uuidString.prefix(8))"
        let preview = AgentViewModel.persistOversizedResult(tool: "user_shell", toolUseID: id, content: big)
        #expect(preview?.hasPrefix("<persisted-output>") == true)
        #expect(preview?.contains("restore_tool_result(tool_use_id:\"\(id)\")") == true)
        #expect((preview?.count ?? 0) < 3_000)
        #expect(ToolResultCache.restore(toolUseID: id) == big)
        // Already-persisted preview never persists again
        #expect(AgentViewModel.persistOversizedResult(tool: "user_shell", toolUseID: id, content: preview!) == nil)
        // Under threshold → verbatim
        #expect(AgentViewModel.persistOversizedResult(tool: "user_shell", toolUseID: id + "s", content: "short") == nil)
        // Exempt tools → verbatim even when huge
        #expect(AgentViewModel.persistOversizedResult(tool: "read_file", toolUseID: id + "r", content: big) == nil)
        #expect(AgentViewModel.persistOversizedResult(tool: "restore_tool_result", toolUseID: id + "x", content: big) == nil)
    }

    // MARK: - Critic gate plumbing

    @Test("uncommittedDiff returns empty for a non-repo folder")
    func criticDiffEmptyOutsideRepo() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotARepo-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #expect(AgentViewModel.uncommittedDiff(folder: dir.path).isEmpty)
    }
}

// Tier 9.3: read-only tools start while the Claude response is still
// streaming. `readPrefetchPayload` decides what may run off the main actor,
// `StreamPrefetch` launches it at content_block_stop, and
// `executePendingToolBatches(prefetched:)` awaits those tasks instead of
// re-running the tool — and cancels any prefetch whose tool was dropped.

@Suite("StreamPrefetch")
@MainActor
struct StreamPrefetchTests {

    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "prefetch-\(UUID().uuidString)"
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("9.3: payload classification — read_file, shell reads and list tools only")
    func payloadClassification() {
        let rf = AgentViewModel.readPrefetchPayload(
            toolId: "t1", name: "read_file", input: ["file_path": "~/x.swift", "offset": 5, "limit": 20], projectFolder: "/tmp")
        #expect(rf?.readFile?.filePath == "~/x.swift")
        #expect(rf?.readFile?.expanded == NSHomeDirectory() + "/x.swift")
        #expect(rf?.readFile?.offset == 5)
        #expect(rf?.readFile?.limit == 20)
        #expect(rf?.shellCmd == nil)

        let sh = AgentViewModel.readPrefetchPayload(
            toolId: "t2", name: "execute_agent_command", input: ["command": "ls -la /tmp"], projectFolder: "/tmp")
        #expect(sh?.shellCmd == "ls -la /tmp")
        #expect(sh?.readFile == nil)

        let ls = AgentViewModel.readPrefetchPayload(
            toolId: "t3", name: "list_files", input: ["path": "/tmp", "pattern": "*.swift"], projectFolder: "/tmp")
        #expect(ls?.shellCmd?.hasPrefix("find '/tmp'") == true)

        // Writes, root shell and non-prefetchable tools stay serial.
        #expect(AgentViewModel.readPrefetchPayload(
            toolId: "t4", name: "execute_agent_command", input: ["command": "rm -rf build"], projectFolder: "/tmp") == nil)
        #expect(AgentViewModel.readPrefetchPayload(
            toolId: "t5", name: "execute_daemon_command", input: ["command": "ls"], projectFolder: "/tmp") == nil)
        #expect(AgentViewModel.readPrefetchPayload(
            toolId: "t6", name: "edit_file", input: ["file_path": "/tmp/a"], projectFolder: "/tmp") == nil)
    }

    @Test("9.3: StreamPrefetch starts eligible tool_use blocks and drains them once")
    func startAndDrain() async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/hello.txt"
        try! "hello prefetch\n".write(toFile: path, atomically: true, encoding: .utf8)
        let tab = UUID()

        let prefetch = AgentViewModel.StreamPrefetch()
        prefetch.start(toolId: "r1", name: "read_file",
                       inputJSON: "{\"file_path\":\"\(path)\"}", projectFolder: dir, tabID: tab)
        prefetch.start(toolId: "s1", name: "execute_agent_command",
                       inputJSON: "{\"command\":\"echo streamed-shell\"}", projectFolder: dir, tabID: tab)
        // Not eligible: write tool, malformed JSON
        prefetch.start(toolId: "w1", name: "write_file",
                       inputJSON: "{\"file_path\":\"\(path)\",\"content\":\"x\"}", projectFolder: dir, tabID: tab)
        prefetch.start(toolId: "bad", name: "read_file", inputJSON: "{not json", projectFolder: dir, tabID: tab)
        #expect(prefetch.started == 2)

        let tasks = prefetch.drain()
        #expect(Set(tasks.keys) == ["r1", "s1"])
        #expect(prefetch.drain().isEmpty)

        let readOut = await tasks["r1"]!.value
        #expect(readOut.contains("hello prefetch"))
        let shellOut = await tasks["s1"]!.value
        #expect(shellOut.trimmingCharacters(in: .whitespacesAndNewlines) == "streamed-shell")
        // The stream-time read recorded its emission, so an identical re-read is deduped.
        #expect(AgentViewModel.dedupRead(tabID: tab, expandedPath: path, offset: nil, limit: nil) != nil)
        AgentViewModel.clearReadCountsForTab(tabID: tab)
    }

    @Test("9.3: executePendingToolBatches consumes prefetched results and cancels orphans")
    func batchConsumesPrefetched() async {
        let vm = AgentViewModel()
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/on-disk.txt"
        try! "on disk\n".write(toFile: path, atomically: true, encoding: .utf8)

        let pending: [(toolId: String, name: String, input: [String: Any])] = [
            ("p1", "read_file", ["file_path": path]),
            ("p2", "execute_agent_command", ["command": "echo second"]),
        ]
        let prefetchedRead = Task<String, Never> { "PREFETCHED-READ" }
        let prefetchedShell = Task<String, Never> { "PREFETCHED-SHELL" }
        let orphan = Task<String, Never> {
            try? await Task.sleep(for: .seconds(30))
            return "orphan"
        }
        var results: [[String: Any]] = []
        await vm.executePendingToolBatches(
            pendingTools: pending, toolResults: &results,
            prefetched: ["p1": prefetchedRead, "p2": prefetchedShell, "dropped": orphan])

        let byId = Dictionary(uniqueKeysWithValues: results.compactMap { r -> (String, String)? in
            guard r["type"] as? String == "tool_result",
                  let id = r["tool_use_id"] as? String, let c = r["content"] as? String else { return nil }
            return (id, c)
        })
        // Awaited, not re-run: the on-disk content never appears.
        #expect(byId["p1"] == "PREFETCHED-READ")
        #expect(byId["p2"] == "PREFETCHED-SHELL")
        #expect(byId.count == 2)
        #expect(orphan.isCancelled)
    }

    // MARK: - Recoverable compaction: restore provenance + stale detection

    @Test("Restoring a spilled read after the file changed is flagged STALE")
    func restoreAfterEditIsStale() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        ToolResultCache.setProjectFolder(dir)
        defer { ToolResultCache.clear(); ToolResultCache.setProjectFolder(nil) }

        let path = dir + "/source.swift"
        let original = String(repeating: "let x = 1\n", count: 40)
        try! original.write(toFile: path, atomically: true, encoding: .utf8)

        // 1. Spill the read (what compaction does before truncating).
        let id = "toolu_stale_\(UUID().uuidString.prefix(8))"
        ToolResultCache.spill(toolUseID: id, content: original,
                              toolUse: ["name": "read_file", "input": ["file_path": path]])

        // Fresh: restore returns bytes + provenance, no STALE flag.
        #expect(ToolResultCache.restore(toolUseID: id) == original)
        let fresh = ToolResultCache.provenanceHeader(toolUseID: id) ?? ""
        #expect(fresh.contains("produced by read_file"))
        #expect(fresh.contains(path))
        #expect(!fresh.contains("STALE"))

        // 2. Modify the file after the capture (push mtime clearly past the spill time).
        try! (original + "let y = 2\n").write(toFile: path, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                                               ofItemAtPath: path)

        // 3. Restore still yields the OLD bytes, but the header warns it's stale.
        #expect(ToolResultCache.restore(toolUseID: id) == original)
        let stale = ToolResultCache.provenanceHeader(toolUseID: id) ?? ""
        #expect(stale.contains("STALE"))
        #expect(stale.contains("re-read the file"))
    }

    @Test("Restore of a never-spilled id is a cache miss")
    func restoreUnknownIDIsNil() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        ToolResultCache.setProjectFolder(dir)
        defer { ToolResultCache.setProjectFolder(nil) }
        #expect(ToolResultCache.restore(toolUseID: "toolu_never_spilled") == nil)
    }
}

