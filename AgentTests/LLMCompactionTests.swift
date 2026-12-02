import Testing
import Foundation
@testable import Agent_

// Tier 7 compaction: provider-side LLM summary replaces the transcript middle
// with a frozen `[first prompt] + summary + "Understood" + tail` shape, the
// threshold follows `window − reserved output − buffer`, and real
// input_tokens drive the trigger.

@MainActor
struct LLMCompactionTests {

    private func sample(rounds: Int) -> [[String: Any]] {
        var messages: [[String: Any]] = [["role": "user", "content": "do the task"]]
        for i in 0..<rounds {
            messages.append([
                "role": "assistant",
                "content": [["type": "tool_use", "id": "toolu_\(i)", "name": "read_file", "input": ["path": "/tmp/f\(i)"]]]
            ])
            messages.append([
                "role": "user",
                "content": [["type": "tool_result", "tool_use_id": "toolu_\(i)",
                             "content": String(repeating: "content \(i)\n", count: 40)]]
            ])
        }
        return messages
    }
    // Synthetic regression fixture, not a recording of the reported session.
    private func replayRound(cycle: Int) -> [[String: Any]] {
        var messages: [[String: Any]] = []
        for i in 0..<24 {
            let id = "replay_\(cycle)_\(i)"
            messages.append(["role": "assistant", "content": [
                ["type": "tool_use", "id": id, "name": "read_file", "input": ["path": "/tmp/\(id).swift"]]
            ]])
            messages.append(["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": id,
                 "content": String(repeating: "source line \(i)\n", count: 1_200)]
            ]])
        }
        messages.append(["role": "assistant", "content": "Waiting for the next instruction."])
        messages.append(["role": "user", "content": "Correction \(cycle): tests only; do not deploy. Pending: verify cycle \(cycle)."])
        return messages
    }

    private func expectPairedTools(_ messages: [[String: Any]]) {
        var pending = Set<String>()
        var seen = Set<String>()
        for message in messages {
            let blocks = message["content"] as? [[String: Any]] ?? []
            for block in blocks {
                if block["type"] as? String == "tool_use", let id = block["id"] as? String {
                    #expect(message["role"] as? String == "assistant")
                    #expect(seen.insert(id).inserted)
                    #expect(pending.insert(id).inserted)
                } else if block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String {
                    #expect(message["role"] as? String == "user")
                    #expect(pending.remove(id) != nil)
                }
            }
        }
        #expect(pending.isEmpty)
    }

    @Test("synthetic 128K replay survives three compaction cycles without falling back to prune")
    func repeatedCompactionReplay() async {
        var messages: [[String: Any]] = [["role": "user", "content": "Review compaction; change tests only."]]
        // Non-tool instructions alone exceed the former 32K summary ceiling.
        for _ in 0..<2 {
            messages.append(["role": "assistant", "content": "Constraints recorded."])
            messages.append(["role": "user", "content": String(repeating: "Preserve user constraints. ", count: 2_800)])
        }
        var state = CompactionState(contextWindow: 256_000)
        var priorSummary = ""
        for cycle in 0..<3 {
            messages.append(contentsOf: replayRound(cycle: cycle))
            let first = serialized([messages[0]])
            let tail = serialized(Array(messages.suffix(2)))
            let correction = "Correction \(cycle): tests only; do not deploy."
            let pending = "Pending: verify cycle \(cycle)."
            let summary = "Review compaction; change tests only. \(correction) \(pending) Recovery: replay_\(cycle)_0"
            var calls = 0
            var logs: [String] = []
            // Match the reported trigger without depending on an on-device tokenizer.
            state.recordUsage(inputTokens: 129_319, messageCount: messages.count)
            let ok = await AgentViewModel.tieredCompact(
                &messages, state: &state, summarizer: { request in
                    calls += 1
                    let text = String(decoding: serialized(request), as: UTF8.self)
                    #expect(text.contains(correction))
                    #expect(text.contains(pending))
                    if !priorSummary.isEmpty { #expect(text.contains(priorSummary)) }
                    let tokens = AgentViewModel.estimateTokens(messages: request)
                    #expect(tokens + tokens / 4 <= 128_000)
                    if cycle == 0 {
                        #expect(tokens > 32_000)
                        #expect(text.contains("excerpted for summarization"))
                        #expect(text.contains("restore_tool_result"))
                        #expect(text.contains("replay_0_0"))
                    }
                    expectPairedTools(request)
                    return summary
                }, log: { logs.append($0) })
            #expect(ok)
            #expect(calls == 1)
            #expect(serialized([messages[0]]) == first)
            #expect(serialized(Array(messages.suffix(2))) == tail)
            #expect((messages[1]["content"] as? String ?? "").contains(summary))
            #expect(!logs.contains { $0.contains("Pruned context") || $0.contains("falling back") })
            #expect(state.lastReportedInputTokens == 0)
            #expect(state.consecutiveFailures == 0)
            expectPairedTools(messages)
            priorSummary = summary
        }
    }

    @Test("synthetic replay logs fallback and preserves the latest correction when the summarizer fails")
    func replaySummaryFailure() async {
        await withAppleCompression(false) {
            var messages: [[String: Any]] = [["role": "user", "content": "Review compaction; change tests only."]]
            messages.append(contentsOf: replayRound(cycle: 0))
            let first = serialized([messages[0]])
            let tail = serialized(Array(messages.suffix(2)))
            var state = CompactionState(contextWindow: 256_000)
            state.recordUsage(inputTokens: 129_319, messageCount: messages.count)
            var calls = 0
            var logs: [String] = []
            let ok = await AgentViewModel.tieredCompact(
                &messages, state: &state, summarizer: { _ in calls += 1; return nil },
                log: { logs.append($0) })
            #expect(ok)
            #expect(calls == 1)
            #expect(logs.contains { $0.contains("LLM compaction summary failed") })
            #expect(logs.contains { $0.contains("Pruned context") })
            #expect(serialized([messages[0]]) == first)
            #expect(serialized(Array(messages.suffix(2))) == tail)
            expectPairedTools(messages)
        }
    }

    @Test("synthetic replay cancellation exits the ladder without pruning or replacing messages")
    func replayCancellation() async {
        let task = Task { @MainActor in
            var messages: [[String: Any]] = [["role": "user", "content": "Review compaction; change tests only."]]
            messages.append(contentsOf: replayRound(cycle: 0))
            let before = serialized(messages)
            var state = CompactionState(contextWindow: 256_000)
            state.recordUsage(inputTokens: 129_319, messageCount: messages.count)
            var calls = 0
            var logs: [String] = []
            let ok = await AgentViewModel.tieredCompact(
                &messages, state: &state, summarizer: { _ in
                    calls += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                    return "Discard this cancelled summary."
                }, log: { logs.append($0) })
            #expect(!ok)
            #expect(calls == 1)
            #expect(serialized(messages) == before)
            #expect(logs.contains { $0.contains("summary cancelled") })
            #expect(!logs.contains { $0.contains("Pruned context") || $0.contains("Apple AI compaction") })
        }
        await task.value
    }

    @Test("summary request budget boundary includes the summary prompt and estimate margin", arguments: [-1, 0, 1])
    func summaryBudgetBoundary(delta: Int) async {
        var messages = sample(rounds: 8)
        let before = serialized(messages)
        var request = messages
        request.append(["role": "user", "content": AgentViewModel.compactSummaryPrompt])
        let tokens = AgentViewModel.estimateTokens(messages: request)
        let budget = tokens + tokens / 4 + delta
        var calls = 0
        let ok = await AgentViewModel.compactWithLLM(
            &messages, keepRecent: 4, requestTokenBudget: budget, summarizer: { _ in
                calls += 1
                return "Boundary summary."
            })
        #expect(ok == (delta >= 0))
        #expect(calls == (delta >= 0 ? 1 : 0))
        if delta < 0 { #expect(serialized(messages) == before) }
    }



    @Test("threshold is a percentage of the window (compactionFraction), floored so output still fits")
    func thresholdFormula() {
        #expect(CompactionState.compactionFraction == 0.5)
        #expect(CompactionState.threshold(for: 128_000) == 64_000)
        #expect(CompactionState.threshold(for: 200_000, maxTokens: 100_000) == 100_000)
        #expect(CompactionState.threshold(for: 256_000, maxTokens: 128_000) == 128_000)
        // Windows at/above the 256K cap all compact at 128K, not 50% of the
        // advertised window — a router reporting 1M while serving far less
        // must not delay compaction into a hard context overflow.
        #expect(CompactionState.threshold(for: 1_000_000, maxTokens: 500_000) == 128_000)
        #expect(CompactionState.threshold(for: 1_000_000, maxTokens: 128_000) == 128_000)
        #expect(CompactionState.threshold(for: 2_000_000, maxTokens: 64_000) == 128_000)
        // Tiny window floors at 2K
        #expect(CompactionState.threshold(for: 4_096) == 2_000)
    }

    @Test("reported input_tokens override the chars/4 estimate")
    func usageDrivesMeasure() {
        var state = CompactionState(contextWindow: 200_000)
        let messages = sample(rounds: 3)
        let estimate = state.measuredTokens(for: messages)
        state.recordUsage(inputTokens: 150_000, messageCount: messages.count)
        #expect(state.measuredTokens(for: messages) == 150_000)
        #expect(estimate < 150_000)
        // Zero usage is ignored
        state.recordUsage(inputTokens: 0, messageCount: 1)
        #expect(state.lastReportedInputTokens == 150_000)
    }

    @Test("compactWithLLM rebuilds a frozen summary + tail and spills the middle")
    func llmCompactRebuild() async {
        var messages = sample(rounds: 10)
        var requestSeen = 0
        let ok = await AgentViewModel.compactWithLLM(&messages, keepRecent: 5, summarizer: { request in
            requestSeen = request.count
            // Summary request = full transcript + one user prompt
            #expect((request.last?["content"] as? String) == AgentViewModel.compactSummaryPrompt)
            return "1. Primary Request: do the task\n9. Next Step: keep going"
        })
        #expect(ok)
        #expect(requestSeen == 22)
        // [first] + [summary user] + [assistant ack] + 5 tail
        #expect(messages.count == 8)
        #expect((messages[0]["content"] as? String) == "do the task")
        let summaryText = messages[1]["content"] as? String ?? ""
        #expect(summaryText.contains("continued from a previous conversation"))
        #expect(summaryText.contains("9. Next Step: keep going"))
        #expect((messages[2]["content"] as? String) == "Understood, continuing.")
        // Tail starts with a user tool_result whose tool_use was dropped → demoted to text
        let tailFirst = messages[3]["content"] as? [[String: Any]] ?? []
        #expect(tailFirst.first?["type"] as? String == "text")
        // Second compaction on the same shape is idempotent in structure
        let again = await AgentViewModel.compactWithLLM(&messages, keepRecent: 5, summarizer: { _ in "x" })
        #expect(!again) // 8 messages ≤ keepRecent + 4 → untouched
        #expect(messages.count == 8)
    }

    @Test("compactWithLLM leaves messages untouched when the summarizer fails")
    func llmCompactFailureIsNoOp() async {
        var messages = sample(rounds: 10)
        let before = (try? JSONSerialization.data(withJSONObject: messages, options: [.sortedKeys])) ?? Data()
        var calls = 0
        let ok = await AgentViewModel.compactWithLLM(&messages, keepRecent: 4, summarizer: { _ in
            calls += 1
            return nil
        })
        #expect(!ok)
        // A failure may be auth, timeout or transport, not just an oversized request.
        #expect(calls == 1)
        let after = (try? JSONSerialization.data(withJSONObject: messages, options: [.sortedKeys])) ?? Data()
        #expect(before == after)
    }

    @Test("microcompact never clears protected tool results")
    func microcompactProtectsGoalState() {
        var messages: [[String: Any]] = [["role": "user", "content": "go"]]
        let big = String(repeating: "x", count: 500)
        for i in 0..<6 {
            let name = i == 0 ? "goal_state" : "read_file"
            messages.append(["role": "assistant", "content": [["type": "tool_use", "id": "t\(i)", "name": name, "input": [:]]]])
            messages.append(["role": "user", "content": [["type": "tool_result", "tool_use_id": "t\(i)", "content": big]]])
        }
        AgentViewModel.microcompact(&messages, keepRecent: 2)
        let goalResult = (messages[2]["content"] as? [[String: Any]])?.first?["content"] as? String ?? ""
        #expect(goalResult == big)
        let oldRead = (messages[4]["content"] as? [[String: Any]])?.first?["content"] as? String ?? ""
        #expect(oldRead.hasPrefix("[cleared"))
    }

    @Test("7.6: continuation idle >60 min clears all but the last 5 tool results; fresh one untouched")
    func timeBasedMicrocompact() {
        let now = Date()
        var fresh = sample(rounds: 8)
        #expect(AgentViewModel.microcompactIfStale(&fresh, lastActivity: now.addingTimeInterval(-30 * 60), now: now) == false)
        let freshFirst = (fresh[2]["content"] as? [[String: Any]])?.first?["content"] as? String ?? ""
        #expect(freshFirst.hasPrefix("content 0"))
        // No prior task → nothing to do
        #expect(AgentViewModel.microcompactIfStale(&fresh, lastActivity: nil, now: now) == false)

        var stale = sample(rounds: 8)
        #expect(AgentViewModel.microcompactIfStale(&stale, lastActivity: now.addingTimeInterval(-61 * 60), now: now))
        let cleared = (0..<8).filter { i in
            ((stale[2 + i * 2]["content"] as? [[String: Any]])?.first?["content"] as? String ?? "").hasPrefix("[cleared")
        }
        #expect(cleared == [0, 1, 2])
    }

    // MARK: - Tier 7.4: re-attachment after compaction

    @Test("7.4: appendUserText joins the trailing user message or opens a new one")
    func appendUserTextShape() {
        var messages: [[String: Any]] = [["role": "user", "content": "plain"]]
        AgentViewModel.appendUserText("restored", to: &messages)
        #expect(messages.count == 1)
        let blocks = messages[0]["content"] as? [[String: Any]] ?? []
        #expect(blocks.count == 2)
        #expect(blocks[0]["text"] as? String == "plain")
        #expect(blocks[1]["text"] as? String == "restored")

        messages.append(["role": "assistant", "content": "ok"])
        AgentViewModel.appendUserText("again", to: &messages)
        #expect(messages.count == 3)
        #expect(messages[2]["role"] as? String == "user")
        #expect(messages[2]["content"] as? String == "again")
    }

    @Test("7.4: postCompactReattachment carries open goal + edited file head and resets read-dedup")
    func reattachmentAfterCompaction() async {
        let vm = AgentViewModel()
        let savedFolder = vm.projectFolder
        let tmpDir = NSTemporaryDirectory() + "reattach-\(UUID().uuidString)"
        try! FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        vm.projectFolder = tmpDir
        let tab = UUID()
        let path = tmpDir + "/edited.swift"
        try! "let edited = true\n".write(toFile: path, atomically: true, encoding: .utf8)
        defer {
            vm.projectFolder = savedFolder
            GoalStateStore.shared.clear()
            FileBackupService.shared.clearTaskSnapshots()
            try? FileManager.default.removeItem(atPath: tmpDir)
        }

        // Nothing open, nothing edited → nothing to re-attach
        GoalStateStore.shared.clear()
        FileBackupService.shared.clearTaskSnapshots()
        #expect(vm.postCompactReattachment(tabID: tab) == nil)

        var replay = sample(rounds: 20)
        var state = CompactionState(contextWindow: 40_000)
        let compacted = await AgentViewModel.tieredCompact(
            &replay, state: &state, summarizer: { _ in "Pending: tests pass." }, force: true)
        #expect(compacted)

        _ = GoalStateStore.shared.set(goal: "ship it", criteria: ["tests pass", "commit made"])
        _ = GoalStateStore.shared.setCriterion(text: "commit made", done: true, evidence: "abc123")
        FileBackupService.shared.snapshot(filePath: path, tabID: tab)
        // A prior read of the edited file is blocked as a duplicate…
        AgentViewModel.recordReadEmission(tabID: tab, expandedPath: path, offset: nil, limit: nil)
        #expect(AgentViewModel.dedupRead(tabID: tab, expandedPath: path, offset: nil, limit: nil) != nil)

        let block = vm.postCompactReattachment(tabID: tab) ?? ""
        AgentViewModel.appendUserText(block, to: &replay)
        let restored = (replay.last?["content"] as? [[String: Any]])?.last?["text"] as? String
        #expect(restored == block)
        expectPairedTools(replay)
        #expect(block.hasPrefix("[Context restored after compaction]"))
        #expect(block.contains("OPEN GOAL — ship it"))
        #expect(block.contains("- tests pass"))
        #expect(!block.contains("- commit made"))
        #expect(block.contains("FILE \(path) (full file, current on disk)"))
        #expect(block.contains("let edited = true"))
        #expect(block.contains("Read-dedup was reset"))
        // …and is legitimate again once the content left the context.
        #expect(AgentViewModel.dedupRead(tabID: tab, expandedPath: path, offset: nil, limit: nil) == nil)
    }

    // MARK: - Tier 7.7: overflow routes through forced compaction

    private struct OverflowError: LocalizedError {
        var errorDescription: String? { "invalid_request_error: prompt is too long: 210000 tokens > 200000 maximum" }
    }

    @Test("7.7: overflow calls the compactor and continues without blind pruning")
    func overflowUsesCompactor() async {
        let vm = AgentViewModel()
        var messages = sample(rounds: 10)
        var retries = 0
        var compactorCalls = 0
        var logs: [String] = []
        let outcome = await vm.handleTaskLoopError(
            OverflowError(), provider: .claude,
            messages: &messages, timeoutRetryCount: &retries, maxTimeoutRetries: 3,
            appendLogFn: { logs.append($0) }, flushFn: {},
            overflowCompactor: { msgs in
                compactorCalls += 1
                msgs = [msgs[0], ["role": "user", "content": "summary"], ["role": "assistant", "content": "Understood, continuing."]]
                return true
            })
        guard case .continueLoop = outcome else { Issue.record("expected continueLoop, got \(outcome)"); return }
        #expect(compactorCalls == 1)
        #expect(retries == 1)
        // The compactor's shape is kept verbatim — pruneMessages did not run on top.
        #expect(messages.count == 3)
        #expect(messages[1]["content"] as? String == "summary")
        #expect(logs.contains { $0.contains("Context overflow — pruned 21 → 3") })
    }

    @Test("7.7: compactor failure falls back to the blind prune; no shrink → breakLoop")
    func overflowFallbackAndGiveUp() async {
        let vm = AgentViewModel()
        var messages = sample(rounds: 10)
        var retries = 0
        let outcome = await vm.handleTaskLoopError(
            OverflowError(), provider: .claude,
            messages: &messages, timeoutRetryCount: &retries, maxTimeoutRetries: 3,
            appendLogFn: { _ in }, flushFn: {},
            overflowCompactor: { _ in false })
        guard case .continueLoop = outcome else { Issue.record("expected continueLoop, got \(outcome)"); return }
        #expect(messages.count < 21)

        // A compactor that claims success but changes nothing is futile — stop.
        var frozen: [[String: Any]] = [["role": "user", "content": "x"]]
        var retries2 = 0
        let stop = await vm.handleTaskLoopError(
            OverflowError(), provider: .claude,
            messages: &frozen, timeoutRetryCount: &retries2, maxTimeoutRetries: 3,
            appendLogFn: { _ in }, flushFn: {},
            overflowCompactor: { _ in true })
        guard case .breakLoop = stop else { Issue.record("expected breakLoop, got \(stop)"); return }
    }

    // MARK: - Apple AI (Tier 1) vs non-Apple (Tier 0 / Tier 2) compaction ladder

    /// Flip the Apple Intelligence token-compression toggle for one test and restore it.
    private func withAppleCompression<T>(_ enabled: Bool, _ body: () async -> T) async -> T {
        let saved = AppleIntelligenceMediator.shared.tokenCompressionEnabled
        AppleIntelligenceMediator.shared.tokenCompressionEnabled = enabled
        defer { AppleIntelligenceMediator.shared.tokenCompressionEnabled = saved }
        return await body()
    }

    /// Plain-text transcript for the on-device summarizer: long user turns in
    /// the middle, a short one, and a `keepRecent` tail.
    private func proseSample(rounds: Int) -> [[String: Any]] {
        var messages: [[String: Any]] = [["role": "user", "content": "do the task"]]
        for i in 0..<rounds {
            messages.append(["role": "assistant", "content": "Reading file \(i)."])
            let long = (0..<8).map {
                "Line \($0) of /tmp/f\(i).swift: func compute\(i)() adds the totals and returns the sum as an Int."
            }.joined(separator: "\n")
            messages.append(["role": "user", "content": long])
        }
        return messages
    }

    private func serialized(_ messages: [[String: Any]]) -> Data {
        (try? JSONSerialization.data(withJSONObject: messages, options: [.sortedKeys])) ?? Data()
    }

    @Test("non-Apple: forced tieredCompact with a summarizer takes Tier 0 and never reaches Apple AI or prune")
    func nonAppleLadderUsesLLMSummary() async {
        await withAppleCompression(true) {
            var messages = sample(rounds: 20)
            // 40K window → keepRecent floors at 6
            var state = CompactionState(contextWindow: 40_000)
            var logs: [String] = []
            var summarizerCalls = 0
            let ok = await AgentViewModel.tieredCompact(
                &messages, state: &state,
                summarizer: { _ in summarizerCalls += 1; return "1. Primary Request: do the task" },
                force: true, log: { logs.append($0) })
            #expect(ok)
            #expect(summarizerCalls == 1)
            #expect(logs.contains { $0.hasPrefix("🗜️ LLM compaction:") })
            #expect(!logs.contains { $0.contains("Apple AI compaction") })
            #expect(!logs.contains { $0.hasPrefix("🗜️ Pruned context") })
            // [first] + [summary] + [ack] + 6 tail
            #expect(messages.count == 9)
            #expect((messages[1]["content"] as? String ?? "").contains("continued from a previous conversation"))
            #expect(state.lastReportedInputTokens == 0)
            #expect(state.lastCompactSucceeded)
        }
    }

    @Test("non-Apple: toggle off + no summarizer skips Tier 1 and lands on the Tier 2 prune")
    func nonAppleLadderFallsToPrune() async {
        await withAppleCompression(false) {
            var messages = sample(rounds: 20)
            var state = CompactionState(contextWindow: 40_000)
            var logs: [String] = []
            let ok = await AgentViewModel.tieredCompact(&messages, state: &state, force: true, log: { logs.append($0) })
            #expect(ok)
            #expect(logs.contains { $0.hasPrefix("🗜️ Pruned context") })
            #expect(!logs.contains { $0.contains("Apple AI compaction") })
            #expect(!logs.contains { $0.hasPrefix("🗜️ LLM compaction:") })
            #expect(messages.count == 9)
            #expect((messages[1]["content"] as? String ?? "").hasPrefix("Summary of previous 34 messages:"))
            #expect(serialized(messages).range(of: Data("[summary] ".utf8)) == nil)
        }
    }

    @Test("non-Apple: Tier 0 failure falls through the ladder instead of aborting")
    func nonAppleLadderTier0FailureFallsThrough() async {
        await withAppleCompression(false) {
            var messages = sample(rounds: 20)
            var state = CompactionState(contextWindow: 40_000)
            var logs: [String] = []
            let ok = await AgentViewModel.tieredCompact(
                &messages, state: &state, summarizer: { _ in nil }, force: true, log: { logs.append($0) })
            #expect(ok)
            #expect(logs.contains { $0.contains("LLM compaction summary failed") })
            #expect(logs.contains { $0.hasPrefix("🗜️ Pruned context") })
            #expect(messages.count == 9)
        }
    }

    /// Few messages, each tool result ~10K tokens: over a 131K window's 65K
    /// threshold while still inside `keepRecent` (10) — the transcript shape
    /// every tier used to leave untouched.
    private func heavySample(rounds: Int) -> [[String: Any]] {
        var messages: [[String: Any]] = [["role": "user", "content": "do the task"]]
        for i in 0..<rounds {
            messages.append([
                "role": "assistant",
                "content": [["type": "tool_use", "id": "heavy_\(i)", "name": "read_file", "input": ["path": "/tmp/h\(i)"]]]
            ])
            messages.append([
                "role": "user",
                "content": [["type": "tool_result", "tool_use_id": "heavy_\(i)",
                             "content": String(repeating: "x", count: 40_000)]]
            ])
        }
        return messages
    }

    @Test("short but heavy transcript: tail is bounded by tokens, so prune and LLM summary still shrink it")
    func shortHeavyTranscriptCompacts() async {
        await withAppleCompression(false) {
            var pruned = heavySample(rounds: 6)
            var state = CompactionState(contextWindow: 131_072)
            var logs: [String] = []
            #expect(await AgentViewModel.tieredCompact(&pruned, state: &state, force: true, log: { logs.append($0) }))
            #expect(logs.contains { $0.hasPrefix("🗜️ Pruned context") })
            // Microcompact keeps only the newest results that fit the 32K tail
            // budget (3 × ~10K) and clears the older 3; the rest then fits.
            #expect(pruned.count == 13)
            let cleared = (0..<6).map { i in
                ((pruned[2 + i * 2]["content"] as? [[String: Any]])?.first?["content"] as? String ?? "").hasPrefix("[cleared")
            }
            #expect(cleared == [true, true, true, false, false, false])

            var summarized = heavySample(rounds: 6)
            var state2 = CompactionState(contextWindow: 131_072)
            #expect(await AgentViewModel.tieredCompact(
                &summarized, state: &state2, summarizer: { _ in "1. Primary Request: do the task" }, force: true))
            #expect(summarized.count == 9)
            #expect((summarized[1]["content"] as? String ?? "").contains("continued from a previous conversation"))
        }
    }

    @Test("summary request reduces bulky output without dropping turns or mutating the kept tail")
    func summaryRequestIsCapped() async {
        var messages = heavySample(rounds: 8)
        messages.insert(["role": "user", "content": "Previous summary: preserve /tmp/important.swift and do not deploy."], at: 1)
        let original = messages
        var request: [[String: Any]] = []
        let ok = await AgentViewModel.compactWithLLM(
            &messages, keepRecent: 10, tailTokenBudget: 32_768, requestTokenBudget: 65_536,
            summarizer: { request = $0; return "summary" })
        #expect(ok)
        let est = AgentViewModel.estimateTokens(messages: request)
        #expect(est + est / 4 <= 65_536)
        #expect(request.count == original.count + 1)
        #expect(request[1]["content"] as? String == original[1]["content"] as? String)
        #expect((request.last?["content"] as? String) == AgentViewModel.compactSummaryPrompt)
        let excerpt = (request[3]["content"] as? [[String: Any]])?.first?["content"] as? String ?? ""
        #expect(excerpt.contains("excerpted for summarization"))
        #expect(excerpt.contains("heavy_0"))
        #expect(excerpt.count < 40_000)
        #expect(serialized(Array(messages.suffix(2))) == serialized(Array(original.suffix(2))))

        // Small requests are unchanged, retaining their cacheable prefix.
        var small = sample(rounds: 8)
        let smallOriginal = small
        _ = await AgentViewModel.compactWithLLM(
            &small, keepRecent: 4, requestTokenBudget: 32_000, summarizer: {
                #expect(serialized(Array($0.dropLast())) == serialized(smallOriginal))
                return "summary"
            })
    }

    @Test("summary requests above 32K use the supplied budget without dropping instructions or tool inputs", arguments: [65_536, 128_000])
    func summaryUsesSuppliedBudget(budget: Int) async {
        var messages = sample(rounds: 8)
        messages.insert(["role": "user", "content": String(repeating: "important constraint ", count: 6_000)], at: 1)
        var blocks = messages[2]["content"] as! [[String: Any]]
        blocks[0]["input"] = ["path": "/tmp/large.swift", "content": String(repeating: "let value = 1\n", count: 4_000)]
        messages[2]["content"] = blocks
        let original = messages
        var calls = 0
        let ok = await AgentViewModel.compactWithLLM(
            &messages, keepRecent: 4, requestTokenBudget: budget,
            summarizer: { request in
                calls += 1
                let tokens = AgentViewModel.estimateTokens(messages: request)
                #expect(tokens > 32_000)
                #expect(tokens + tokens / 4 <= budget)
                #expect(serialized(Array(request.dropLast())) == serialized(original))
                #expect(request.last?["content"] as? String == AgentViewModel.compactSummaryPrompt)
                return "summary preserving constraints and pending edits"
            })
        #expect(ok)
        #expect(calls == 1)
        #expect(serialized(Array(messages.suffix(2))) == serialized(Array(original.suffix(2))))
    }

    @Test("oversized instructions are not silently omitted to fit the summary request")
    func oversizedInstructionsSkipSummary() async {
        var messages = sample(rounds: 8)
        messages.insert(["role": "user", "content": String(repeating: "important constraint ", count: 10_000)], at: 1)
        let before = serialized(messages)
        var calls = 0
        let ok = await AgentViewModel.compactWithLLM(
            &messages, keepRecent: 4, requestTokenBudget: 32_000,
            summarizer: { _ in calls += 1; return "summary" })
        #expect(!ok)
        #expect(calls == 0)
        #expect(serialized(messages) == before)
    }

    @Test("summary reduction preserves protected results and error output")
    func summaryProtectsImportantResults() async {
        var messages = heavySample(rounds: 8)
        messages.insert(["role": "assistant", "content": [["type": "tool_use", "id": "protected", "name": "ask_user", "input": [:]]]], at: 1)
        let answer = String(repeating: "User constraint. ", count: 100)
        messages.insert(["role": "user", "content": [["type": "tool_result", "tool_use_id": "protected", "content": answer]]], at: 2)
        var errorBlocks = messages[4]["content"] as! [[String: Any]]
        errorBlocks[0]["is_error"] = true
        messages[4]["content"] = errorBlocks
        let expectedError = serialized([messages[4]])
        let ok = await AgentViewModel.compactWithLLM(
            &messages, keepRecent: 4, requestTokenBudget: 32_000,
            summarizer: { request in
                #expect((request[2]["content"] as? [[String: Any]])?.first?["content"] as? String == answer)
                #expect(serialized([request[4]]) == expectedError)
                return "summary"
            })
        #expect(ok)
    }

    @Test("whitespace-only summaries leave the transcript untouched")
    func blankSummaryIsNoOp() async {
        var messages = sample(rounds: 8)
        let before = serialized(messages)
        let ok = await AgentViewModel.compactWithLLM(
            &messages, keepRecent: 4, summarizer: { _ in " \n " })
        #expect(!ok)
        #expect(serialized(messages) == before)
    }

    @Test("cancelled summary is discarded even when the provider returns text")
    func cancelledSummaryIsNoOp() async {
        let task = Task { @MainActor in
            var messages = sample(rounds: 8)
            let before = serialized(messages)
            var calls = 0
            let ok = await AgentViewModel.compactWithLLM(
                &messages, keepRecent: 4, summarizer: { _ in
                    calls += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                    return "must not replace the transcript"
                })
            #expect(!ok)
            #expect(calls == 1)
            #expect(serialized(messages) == before)
        }
        await task.value
    }

    @Test("small summary budget forces multiple excerpt passes without dropping tool pairs")
    func smallSummaryBudget() async {
        var messages = heavySample(rounds: 8)
        var calls = 0
        let ok = await AgentViewModel.compactWithLLM(
            &messages, keepRecent: 4, requestTokenBudget: 2_000,
            summarizer: { request in
                calls += 1
                let tokens = AgentViewModel.estimateTokens(messages: request)
                #expect(tokens + tokens / 4 <= 2_000)
                #expect(request.count == 18)
                for i in 0..<8 {
                    let use = (request[1 + i * 2]["content"] as? [[String: Any]])?.first
                    let result = (request[2 + i * 2]["content"] as? [[String: Any]])?.first
                    #expect(use?["id"] as? String == "heavy_\(i)")
                    #expect(result?["tool_use_id"] as? String == "heavy_\(i)")
                    let text = result?["content"] as? String ?? ""
                    #expect(text.hasPrefix(String(repeating: "x", count: 256)))
                    #expect(text.hasSuffix(String(repeating: "x", count: 256)))
                    #expect(text.contains("40000 original chars"))
                }
                return "summary"
            })
        #expect(ok)
        #expect(calls == 1)
    }

    @Test("failed reduced request leaves even large tool results intact and does not retry")
    func reducedRequestFailureIsNoOp() async {
        var messages = heavySample(rounds: 8)
        let before = serialized(messages)
        var calls = 0
        let ok = await AgentViewModel.compactWithLLM(
            &messages, keepRecent: 4, requestTokenBudget: 32_000,
            summarizer: { _ in calls += 1; return nil })
        #expect(!ok)
        #expect(calls == 1)
        #expect(serialized(messages) == before)
    }

    @Test("microcompact with a token budget clears kept results that don't fit, newest first, keeping at least one")
    func microcompactTokenBudget() {
        var messages = heavySample(rounds: 4) // 4 results × ~10K tokens
        AgentViewModel.microcompact(&messages, keepRecent: 10, maxKeptTokens: 25_000)
        let cleared = (0..<4).map { i in
            ((messages[2 + i * 2]["content"] as? [[String: Any]])?.first?["content"] as? String ?? "").hasPrefix("[cleared")
        }
        #expect(cleared == [true, true, false, false])

        var tiny = heavySample(rounds: 2)
        AgentViewModel.microcompact(&tiny, keepRecent: 10, maxKeptTokens: 1)
        let newest = (tiny[4]["content"] as? [[String: Any]])?.first?["content"] as? String ?? ""
        #expect(!newest.hasPrefix("[cleared"))
    }

    @Test("Apple AI: summarizeOldMessages is a no-op when the toggle is off, even if the model is available")
    func appleSummarizeRespectsToggle() async {
        await withAppleCompression(false) {
            var messages = proseSample(rounds: 6)
            let before = serialized(messages)
            await AgentViewModel.summarizeOldMessages(&messages, keepRecent: 4)
            #expect(serialized(messages) == before)
        }
    }

    @Test("Apple AI: summarizeOldMessages rewrites only long middle user turns (no-op when the model is unavailable)")
    func appleSummarizeMiddleOnly() async {
        await withAppleCompression(true) {
            var messages = proseSample(rounds: 6)
            messages.insert(["role": "user", "content": "short note"], at: 3)
            messages.insert(["role": "assistant", "content": "noted"], at: 4)
            let before = serialized(messages)
            let originalMiddle = messages[2]["content"] as? String ?? ""
            await AgentViewModel.summarizeOldMessages(&messages, keepRecent: 4)

            guard FoundationModelService.isAvailable else {
                #expect(serialized(messages) == before)
                return
            }
            #expect(messages.count == 15)
            // First prompt, the short note, and the last 4 are untouched
            #expect(messages[0]["content"] as? String == "do the task")
            #expect(messages[3]["content"] as? String == "short note")
            for i in 11..<15 {
                #expect(!(messages[i]["content"] as? String ?? "").hasPrefix("[summary] "))
            }
            let rewritten = messages[2]["content"] as? String ?? ""
            #expect(rewritten.hasPrefix("[summary] "))
            #expect(rewritten != originalMiddle)
            #expect(rewritten.count < originalMiddle.count)
        }
    }

    @Test("Apple AI: forced tieredCompact without a summarizer takes Tier 1 when available, Tier 2 otherwise")
    func appleLadderTier1() async {
        await withAppleCompression(true) {
            var messages = sample(rounds: 8)
            var state = CompactionState(contextWindow: 40_000)
            var logs: [String] = []
            let ok = await AgentViewModel.tieredCompact(&messages, state: &state, force: true, log: { logs.append($0) })
            #expect(ok)
            #expect(!logs.contains { $0.hasPrefix("🗜️ LLM compaction:") })
            if FoundationModelService.isAvailable {
                #expect(logs.contains { $0.hasPrefix("🗜️ Apple AI compaction:") })
                #expect(!logs.contains { $0.hasPrefix("🗜️ Pruned context") })
                // Structure survives: 17 messages, oldest 2 tool results cleared by microcompact
                #expect(messages.count == 17)
                let oldest = (messages[2]["content"] as? [[String: Any]])?.first?["content"] as? String ?? ""
                #expect(oldest.hasPrefix("[cleared"))
                #expect(serialized(messages).range(of: Data("[summary] ".utf8)) != nil)
            } else {
                #expect(!logs.contains { $0.contains("Apple AI compaction") })
                #expect(logs.contains { $0.hasPrefix("🗜️ Pruned context") })
                #expect(messages.count == 9)
            }
        }
    }
}


