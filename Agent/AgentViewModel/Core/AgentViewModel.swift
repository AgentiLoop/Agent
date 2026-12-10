@preconcurrency import Foundation
import AgentTools
import AgentColorSyntax
import AgentTerminalNeo
import AgentLLM
import AgentAccess
import TypeSafeKit
import AppKit
import SwiftUI
import SQLite3
import Speech
import AVFoundation
import FoundationModels

@MainActor @Observable
final class AgentViewModel {
    /// Stable UUID for the main tab — persisted across launches
    static let mainTabID: UUID = {
        let key = "agentMainTabUUID"
        if let str = UserDefaults.standard.string(forKey: key), let id = UUID(uuidString: str) {
            return id
        }
        let id = UUID()
        UserDefaults.standard.set(id.uuidString, forKey: key)
        return id
    }()

    var taskInput = ""
    /// Width of the task input field, updated by InputSectionView via GeometryReader
    var inputFieldWidth: CGFloat = 0

    /// Tool steps for the current task (main tab) — ToolStep type is declared in AgentViewModel+Types.swift
    /// Persisted to UserDefaults (like `rawLLMOutput`) so the Steps list survives relaunch.
    var toolSteps: [ToolStep] = {
        guard let data = UserDefaults.standard.data(forKey: "mainToolSteps"),
              let steps = try? JSONDecoder().decode([ToolStep].self, from: data) else { return [] }
        return steps
    }() {
        didSet {
            if toolSteps.isEmpty {
                UserDefaults.standard.removeObject(forKey: "mainToolSteps")
            } else if let data = try? JSONEncoder().encode(toolSteps) {
                UserDefaults.standard.set(data, forKey: "mainToolSteps")
            }
        }
    }

    /// Raw LLM `messages` array from the most recent main-tab task. Carried over
    /// into the next task so the model continues the conversation (same behavior
    /// as ScriptTab.llmMessages). Sanitized on reuse — see MessageSanitizer.
    @ObservationIgnored var lastTaskMessages: [[String: Any]] = []
    /// When `lastTaskMessages` was last written (task end). Drives the
    /// Tier 7.6 time-based microcompact on the next task start.
    @ObservationIgnored var lastTaskMessagesDate: Date?

    // Stored property drives live UI; ChatHistoryStore persists across launches via SwiftData
    var activityLog = ""
    var isRunning = false {
        didSet {
            guard oldValue && !isRunning else { return }
            announceForAccessibility(isCancelled || Task.isCancelled
                ? "Task cancelled"
                : spokenTaskFinished("Task", summary: lastTaskCompletionSummary, error: lastTaskError))
        }
    }
    var isThinking = false

    // MARK: - Coding Preferences (opt-in features)

    /// Auto-verify: after successful build, launch app and run accessibility checks
    var autoVerifyEnabled: Bool = UserDefaults.standard.bool(forKey: "codingAutoVerify") {
        didSet { UserDefaults.standard.set(autoVerifyEnabled, forKey: "codingAutoVerify") }
    }
    /// Critic review: one-shot LLM review of the task's diff before task_complete is accepted
    var criticReviewEnabled: Bool = UserDefaults.standard.bool(forKey: "codingCriticReview") {
        didSet { UserDefaults.standard.set(criticReviewEnabled, forKey: "codingCriticReview") }
    }
    /// Per-task flag — set once the first critic review has run. Reset at task start.
    var criticReviewDone: Bool = false
    /// Diff the critic blocked on this task (nil when it passed / didn't run).
    /// On the next task_complete an unchanged diff is refused again and a
    /// changed one is re-reviewed. Reset at task start.
    var criticBlockedDiff: String?
    /// Per-task count of task_complete refusals by the completion gates. Once
    /// it reaches `maxCompletionGateRefusals` the gates step aside so an
    /// unsatisfiable criterion can't loop the task to the iteration cap.
    /// Reset at task start.
    var completionGateRefusals: Int = 0
    static let maxCompletionGateRefusals = 3
    /// Visual test assertions: allow LLM to define click/verify UI tests
    var visualTestsEnabled: Bool = UserDefaults.standard.bool(forKey: "codingVisualTests") {
        didSet { UserDefaults.standard.set(visualTestsEnabled, forKey: "codingVisualTests") }
    }
    /// Auto PR: create branch, commit, push, open PR after task complete
    var autoPREnabled: Bool = UserDefaults.standard.bool(forKey: "codingAutoPR") {
        didSet { UserDefaults.standard.set(autoPREnabled, forKey: "codingAutoPR") }
    }
    /// Auto-scaffold: allow LLM to create new Xcode projects from templates
    var autoScaffoldEnabled: Bool = UserDefaults.standard.bool(forKey: "codingAutoScaffold") {
        didSet { UserDefaults.standard.set(autoScaffoldEnabled, forKey: "codingAutoScaffold") }
    }
    /// Auto-screenshot after UI actions (off by default — expensive, verbose).
    var visionAutoScreenshotEnabled: Bool = UserDefaults.standard.bool(forKey: "visionAutoScreenshot") {
        didSet { UserDefaults.standard.set(visionAutoScreenshotEnabled, forKey: "visionAutoScreenshot") }
    }
    var thinkingDismissed: Bool = UserDefaults.standard.object(forKey: "thinkingDismissed") as? Bool ?? true {
        didSet { UserDefaults.standard.set(thinkingDismissed, forKey: "thinkingDismissed") }
    }
    var showThinkingIndicator: Bool = UserDefaults.standard.object(forKey: "showThinkingIndicator") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showThinkingIndicator, forKey: "showThinkingIndicator") }
    }
    var thinkingExpanded: Bool = UserDefaults.standard.object(forKey: "thinkingExpanded") as? Bool ?? false {
        didSet { UserDefaults.standard.set(thinkingExpanded, forKey: "thinkingExpanded") }
    }
    var thinkingOutputExpanded: Bool = UserDefaults.standard.object(forKey: "thinkingOutputExpanded") as? Bool ?? false {
        didSet { UserDefaults.standard.set(thinkingOutputExpanded, forKey: "thinkingOutputExpanded") }
    }
    /// Expanded state of the Steps (tool calls) disclosure inside the LLM / Output HUD.
    /// Persisted across launches and Cmd+B hide/show so newly arriving steps don't collapse the list.
    var toolStepsExpanded: Bool = UserDefaults.standard.object(forKey: "toolStepsExpanded") as? Bool ?? false {
        didSet { UserDefaults.standard.set(toolStepsExpanded, forKey: "toolStepsExpanded") }
    }
    /// User's drag-resized height for the Steps list inside the LLM Output HUD. Persisted across launches.
    var toolStepsHeight: Double = UserDefaults.standard.object(forKey: "toolStepsHeight") as? Double ?? 200 {
        didSet { UserDefaults.standard.set(toolStepsHeight, forKey: "toolStepsHeight") }
    }
    /// Auto-scroll the Steps list to the newest step while the mouse is not hovering over it.
    var toolStepsAutoScroll: Bool = UserDefaults.standard.object(forKey: "toolStepsAutoScroll") as? Bool ?? true {
        didSet { UserDefaults.standard.set(toolStepsAutoScroll, forKey: "toolStepsAutoScroll") }
    }
    /// User's drag-resized height for the LLM Output HUD on the main tab. Persisted across launches.
    var llmOutputHeight: Double = UserDefaults.standard.object(forKey: "llmOutputHeight") as? Double ?? 80 {
        didSet { UserDefaults.standard.set(llmOutputHeight, forKey: "llmOutputHeight") }
    }
    var isListening = false
    var mainTaskStartDate: Date?
    var _mainTaskElapsedFrozen: TimeInterval = 0
    var mainTaskElapsed: TimeInterval {
        get {
            if let start = mainTaskStartDate, isRunning {
                return Date().timeIntervalSince(start)
            }
            return _mainTaskElapsedFrozen
        }
        set { _mainTaskElapsedFrozen = newValue }
    }

    // Failed agent alert
    var showFailedAgentAlert = false
    var failedAgentName = ""
    var failedAgentId: UUID?

    // Token tracking
    var taskInputTokens: Int = 0
    var taskOutputTokens: Int = 0
    /// Input tokens of the most recent request — what the model actually saw. Drives the context bar.
    var lastInputTokens: Int = 0
    var sessionInputTokens: Int = 0
    var sessionOutputTokens: Int = 0

    /// Live budget usage fraction for UI display (updated by task loop)
    var budgetUsedFraction: Double = 0

    /// Active sub-agents spawned by the current task
    var subAgents: [SubAgent] = []

    /// AskUserQuestion — pending question for mid-task dialog. ContentView observes
    /// `pendingQuestion` via @Observable and presents an NSAlert when it becomes non-empty.
    /// The alert's button handler then calls `provideAnswer(_:)`, which resumes the
    /// continuation stored when ask_user started waiting. No polling, no NotificationCenter.
    var pendingQuestion: String = ""
    @ObservationIgnored
    private var pendingAnswerContinuation: CheckedContinuation<String, Never>?

    /// Wait for the user to answer `question`, or for `timeout` seconds to elapse.
    /// Sets `pendingQuestion` so the UI can present the dialog; resumes when
    /// `provideAnswer(_:)` is called or the timeout fires.
    func awaitUserAnswer(_ question: String, timeout: TimeInterval = 300) async -> String {
        pendingQuestion = question
        let answer = await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            pendingAnswerContinuation = cont
            // Timeout fallback — only fires if provideAnswer wasn't called in time.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard let self else { return }
                if let pending = self.pendingAnswerContinuation {
                    self.pendingAnswerContinuation = nil
                    pending.resume(returning: "(no answer — timed out after \(Int(timeout / 60)) minutes)")
                }
            }
        }
        pendingQuestion = ""
        return answer
    }

    /// Called by the UI when the user submits or skips the ask_user dialog.
    func provideAnswer(_ answer: String) {
        guard let cont = pendingAnswerContinuation else { return }
        pendingAnswerContinuation = nil
        cont.resume(returning: answer)
    }
    var userServiceActive = false
    var rootServiceActive = false
    var userWasActive = false
    var rootWasActive = false
    var userPingOK = false
    var daemonPingOK = false
    var userEnabled: Bool = UserDefaults.standard.object(forKey: "agentUserEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(userEnabled, forKey: "agentUserEnabled")
            if !userEnabled {
                userService.shutdownAgent()
                userPingOK = false
                appendLog("⚙️ User Agent shut down. Re-enable: Connect → Register.")
            }
            syncServicesGroup()
        }
    }
    var rootEnabled: Bool = UserDefaults.standard.object(forKey: "agentRootEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(rootEnabled, forKey: "agentRootEnabled")
            if !rootEnabled {
                helperService.shutdownDaemon()
                daemonPingOK = false
                appendLog("⚙️ Launch Daemon shut down. Re-enable: Connect → Register.")
            }
            syncServicesGroup()
        }
    }

    var selectedProvider: APIProvider = {
        let rawValue = UserDefaults.standard.string(forKey: "mainTabProvider")
            ?? UserDefaults.standard.string(forKey: "agentProvider") ?? "ollama"
        let provider = APIProvider(rawValue: rawValue) ?? .ollama
        return APIProvider.selectableProviders.contains(provider) ? provider : .ollama
    }() {
        didSet {
            guard APIProvider.selectableProviders.contains(selectedProvider) else {
                selectedProvider = .ollama
                return
            }
            UserDefaults.standard.set(selectedProvider.rawValue, forKey: "agentProvider")
            if selectedTabId == nil { mainTabProvider = selectedProvider }
            fetchModelsForSelectedProviderIfNeeded()
        }
    }

    // MARK: - Per-provider settings (keyed by APIProvider — one store each, no per-provider properties)

    /// API keys, stored in the Keychain under `APIProvider.keychainAccount`.
    var apiKeys = ProviderKeyed<String>(
        load: { KeychainService.shared.get($0) ?? "" },
        persist: { KeychainService.shared.set($0, $1) }
    )

    /// Selected model id per provider, persisted under `APIProvider.modelDefaultsKey`;
    /// default comes from the provider's registry config.
    var models = ProviderKeyed<String>(
        load: { UserDefaults.standard.string(forKey: $0.modelDefaultsKey) ?? $0.config.model },
        persist: { UserDefaults.standard.set($1, forKey: $0.modelDefaultsKey) }
    ) {
        didSet {
            for p in [APIProvider.ollama, .localOllama] where !models[p].isEmpty && oldValue[p] != models[p] {
                let supportsVision = (p == .ollama ? ollamaModels : localOllamaModels)
                    .first(where: { $0.name == models[p] })?.supportsVision ?? false
                appendLog("🔄\(models[p])\(supportsVision ? " (vision)" : "")")
                flushLog()
            }
            for p in APIProvider.allCases where oldValue[p] != models[p] {
                probeVisionIfNeeded(provider: p)
            }
        }
    }

    /// Fetched model catalog per OpenAI-compatible provider. Claude and Ollama keep their own
    /// typed lists (`availableClaudeModels`, `ollamaModels`, `localOllamaModels`).
    var modelLists = ProviderKeyed<[OpenAIModelInfo]>(load: { _ in [] }) {
        // A fresh catalog (launch or refresh) — probe the already-selected model too.
        didSet {
            for p in APIProvider.allCases where !modelLists[p].isEmpty && oldValue[p].isEmpty {
                probeVisionIfNeeded(provider: p)
            }
        }
    }

    /// "provider|model" vision probes currently running (see `probeVisionIfNeeded`).
    var visionProbesInFlight: Set<String> = []

    /// Live vision-probe answers keyed "provider|model", persisted so each model is probed once.
    var visionProbeResults: [String: Bool] = UserDefaults.standard.dictionary(forKey: "visionProbeResults") as? [String: Bool] ?? [:] {
        didSet { UserDefaults.standard.set(visionProbeResults, forKey: "visionProbeResults") }
    }

    /// Providers whose model list is currently being fetched.
    var fetchingModels: Set<APIProvider> = []

    // Claude aliases — kept because `apiKey` / `selectedModel` are referenced throughout the app.
    var apiKey: String {
        get { apiKeys[.claude] }
        set { apiKeys[.claude] = newValue }
    }

    var selectedModel: String {
        get { models[.claude] }
        set { models[.claude] = newValue }
    }

    // Tavily web search API key (available for all providers)
    var tavilyAPIKey: String = KeychainService.shared.get(.tavily) ?? "" {
        didSet { KeychainService.shared.set(.tavily, tavilyAPIKey) }
    }

    // Exa web search API key (available for all providers)
    var exaAPIKey: String = KeychainService.shared.get(.exa) ?? "" {
        didSet { KeychainService.shared.set(.exa, exaAPIKey) }
    }

    // SpecStream web search API key (available for all providers)
    var specStreamAPIKey: String = KeychainService.shared.get(.specStream) ?? "" {
        didSet { KeychainService.shared.set(.specStream, specStreamAPIKey) }
    }

    // AI/ML API Toolbox web search key (available for all providers)
    var aimlapiAPIKey: String = KeychainService.shared.get(.aimlapi) ?? "" {
        didSet { KeychainService.shared.set(.aimlapi, aimlapiAPIKey) }
    }

    // MARK: - Jev (TypeSafe System One) decision layer
    // Not an APIProvider — Jev returns typed Choice/Score/Noul answers, not text,
    // so it advises the existing loop instead of driving it. The endpoint and key
    // live in JevConfiguration; the protocol lives in the TypeSafeKit package.

    var jevAPIKey: String = KeychainService.shared.get(.jev) ?? "" {
        didSet {
            guard jevAPIKey != oldValue else { return }
            KeychainService.shared.set(.jev, jevAPIKey)
            // The old account's catalog is meaningless for the new key.
            jevModels = []
            jevModelsError = nil
            autoFetchJevModels()
        }
    }

    var jevModel: String = UserDefaults.standard.string(forKey: JevConfiguration.modelDefaultsKey) ?? JevConfiguration.defaultModel {
        didSet { UserDefaults.standard.set(jevModel, forKey: JevConfiguration.modelDefaultsKey) }
    }

    /// Models fetched from `GET /v1/models`; loaded automatically once a key is set.
    var jevModels: [ModelCard] = []
    var fetchingJevModels = false
    var jevModelsError: String?

    /// Debounce handle for the key-driven auto fetch, so typing or pasting a key
    /// one character at a time fires a single request instead of one per keystroke.
    private var jevAutoFetchTask: Task<Void, Never>?

    /// Whether Jev is consulted for tool-gating decisions (off until a key is set).
    var jevAdvisoryEnabled: Bool = UserDefaults.standard.bool(forKey: JevConfiguration.advisoryDefaultsKey) {
        didSet { UserDefaults.standard.set(jevAdvisoryEnabled, forKey: JevConfiguration.advisoryDefaultsKey) }
    }

    /// How destructive Jev must rate a command before it blocks it, as a
    /// percentage. Bound to the Settings slider in 10% steps; stored as 0.0–1.0.
    var jevBlockPercent: Double = JevConfiguration.blockThreshold * 100 {
        didSet {
            UserDefaults.standard.set(jevBlockPercent / 100, forKey: JevConfiguration.blockThresholdDefaultsKey)
        }
    }


    /// Load the catalog as soon as a usable key exists — on settings appear and
    /// whenever the key changes — so the Model field is a picker, not a free-text
    /// box the user has to prime with the refresh button.
    func autoFetchJevModels() {
        jevAutoFetchTask?.cancel()
        guard !jevAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        jevAutoFetchTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            guard jevModels.isEmpty, !fetchingJevModels else { return }
            fetchJevModels()
        }
    }

    func fetchJevModels() {
        guard !fetchingJevModels else { return }
        fetchingJevModels = true
        jevModelsError = nil
        Task { @MainActor in
            defer { fetchingJevModels = false }
            do {
                jevModels = try await JevAdvisor.availableModels()
                // Versioned IDs remain valid even when the catalog lists only aliases.
                if jevModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    jevModel = JevConfiguration.defaultModel
                }
            } catch {
                jevModelsError = error.localizedDescription
            }
        }
    }



    let ollamaEndpoint = "https://ollama.com/api/chat"

    /// Real per-model context windows reported at fetch time, keyed by provider then model id
    /// (Codex /models, Ollama /api/show num_ctx/context_length, vLLM max_model_len, LM Studio
    /// /api/v0/models loaded/max context). `contextWindow(for:)` prefers these over the
    /// registry's static size so compaction doesn't fire far too early on local models.
    /// Persisted: the fetch is async and only runs for the global provider at launch, so an
    /// in-memory-only map left tabs/fallbacks on other providers at the 32K static size (16K compaction).
    var modelContextWindows = ProviderKeyed<[String: Int]>(
        load: { UserDefaults.standard.dictionary(forKey: "modelContextWindows.\($0.rawValue)") as? [String: Int] ?? [:] },
        persist: { UserDefaults.standard.set($1, forKey: "modelContextWindows.\($0.rawValue)") }
    )

    /// Kick off a model/context fetch when no real window is known for `model`,
    /// so the loop's per-iteration `refreshThreshold` can pick it up mid-task.
    func ensureContextWindowKnown(for provider: APIProvider, model: String?) {
        let id = model ?? models[provider]
        guard (modelContextWindows[provider][id] ?? 0) == 0, !fetchingModels.contains(provider) else { return }
        fetchModels(for: provider)
    }

    /// Real per-model output ceilings learned from Anthropic's rejection
    /// ("max_tokens: X > Y, which is the maximum allowed number of output tokens
    /// for MODEL"), keyed by model id and persisted. The default output budget is
    /// window × `outputBudgetFraction`, clamped to this once known.
    var modelMaxOutputTokens: [String: Int] =
        UserDefaults.standard.dictionary(forKey: "modelMaxOutputTokens") as? [String: Int] ?? [:]
    {
        didSet { UserDefaults.standard.set(modelMaxOutputTokens, forKey: "modelMaxOutputTokens") }
    }

    /// Per-model image-input support reported by the provider's /models catalog at fetch
    /// time (OpenRouter/OrcaRouter `architecture.input_modalities`, Requesty
    /// `supports_vision`), keyed by provider then model id. Zero extra calls — it rides
    /// the catalog fetch. `resolveVision` prefers this over the name-keyword heuristic so
    /// gateway models with opaque ids (e.g. z-ai/glm-5.3-flash) don't need Force Vision.
    var modelVisionSupport = ProviderKeyed<[String: Bool]>(load: { _ in [:] })

    // vLLM settings
    var vLLMEndpoint: String = UserDefaults.standard.string(forKey: "vLLMEndpoint") ?? "http://localhost:8000/v1/chat/completions" {
        didSet { UserDefaults.standard.set(vLLMEndpoint, forKey: "vLLMEndpoint") }
    }

    // LM Studio settings
    var lmStudioProtocol: LMStudioProtocol = {
        let raw = UserDefaults.standard.string(forKey: "lmStudioProtocol") ?? "openAI"
        return LMStudioProtocol(rawValue: raw) ?? .openAI
    }() {
        didSet {
            UserDefaults.standard.set(lmStudioProtocol.rawValue, forKey: "lmStudioProtocol")
            lmStudioEndpoint = lmStudioProtocol.defaultEndpoint
        }
    }

    var lmStudioEndpoint: String = UserDefaults.standard.string(forKey: "lmStudioEndpoint") ?? "http://localhost:1234/v1/chat/completions" {
        didSet { UserDefaults.standard.set(lmStudioEndpoint, forKey: "lmStudioEndpoint") }
    }

    var openRouterProtocol: LLMAPIProtocol = {
        let raw = UserDefaults.standard.string(forKey: "openRouterProtocol") ?? "openAI"
        return LLMAPIProtocol(rawValue: raw) ?? .openAI
    }() {
        didSet { UserDefaults.standard.set(openRouterProtocol.rawValue, forKey: "openRouterProtocol") }
    }

    /// Fluxion AI key groups: Anthropic-group keys use /v1/messages, OpenAI/Other groups use chat completions.
    var fluxionProtocol: LLMAPIProtocol = {
        let raw = UserDefaults.standard.string(forKey: "fluxionProtocol") ?? "openAI"
        return LLMAPIProtocol(rawValue: raw) ?? .openAI
    }() {
        didSet { UserDefaults.standard.set(fluxionProtocol.rawValue, forKey: "fluxionProtocol") }
    }


    var maxHistoryBeforeSummary: Int = UserDefaults.standard.object(forKey: "agentMaxHistory") as? Int ?? 10 {
        didSet { UserDefaults.standard.set(maxHistoryBeforeSummary, forKey: "agentMaxHistory") }
    }

    var visibleTaskCount: Int = UserDefaults.standard.object(forKey: "agentVisibleTasks") as? Int ?? 3 {
        didSet { UserDefaults.standard.set(visibleTaskCount, forKey: "agentVisibleTasks") }
    }

    var maxIterations: Int = UserDefaults.standard.object(forKey: "agentMaxIterations") as? Int ?? 50 {
        didSet { UserDefaults.standard.set(maxIterations, forKey: "agentMaxIterations") }
    }

    var maxRetries: Int = UserDefaults.standard.object(forKey: "agentMaxRetries") as? Int ?? 10 {
        didSet { UserDefaults.standard.set(maxRetries, forKey: "agentMaxRetries") }
    }
    var networkRetryDelay: Int = UserDefaults.standard.object(forKey: "agentNetworkRetryDelay") as? Int ?? 60 {
        didSet { UserDefaults.standard.set(networkRetryDelay, forKey: "agentNetworkRetryDelay") }
    }

    // MARK: - Temperature per provider

    /// Persisted under "<provider>Temperature"; default comes from the provider's registry config.
    var temperatures = ProviderKeyed<Double>(
        load: { UserDefaults.standard.object(forKey: $0.temperatureDefaultsKey) as? Double ?? $0.config.temperature },
        persist: { UserDefaults.standard.set($1, forKey: $0.temperatureDefaultsKey) }
    )

    /// Context window size for local Ollama. 0 = let model decide.
    var localOllamaContextSize: Int = UserDefaults.standard.object(forKey: "localOllamaContextSize") as? Int ?? 0 {
        didSet { UserDefaults.standard.set(localOllamaContextSize, forKey: "localOllamaContextSize") }
    }


    /// Max output tokens per provider. 0 = let provider decide (omit from request).
    /// Claude API requires max_tokens so 0 defaults to 16384 at the service level.
    var maxTokens: Int = UserDefaults.standard.object(forKey: "maxTokens") as? Int ?? 0 {
        didSet { UserDefaults.standard.set(maxTokens, forKey: "maxTokens") }
    }

    /// Reasoning effort: "off" (default), "low", "medium", "high".
    /// Claude providers get an extended-thinking budget scaled from this;
    /// OpenAI-compatible providers get reasoning_effort passed through.
    var reasoningEffort: String = UserDefaults.standard.string(forKey: "agentReasoningEffort") ?? "off" {
        didSet { UserDefaults.standard.set(reasoningEffort, forKey: "agentReasoningEffort") }
    }

    /// Per-task token budget ceiling (input+output). 0 = unlimited (default).
    /// When set, the task loop will nudge the LLM at 90% and auto-stop at 100% or on diminishing returns.
    var tokenBudgetCeiling: Int = UserDefaults.standard.object(forKey: "tokenBudgetCeiling") as? Int ?? 0 {
        didSet { UserDefaults.standard.set(tokenBudgetCeiling, forKey: "tokenBudgetCeiling") }
    }

    var availableClaudeModels: [ClaudeModelInfo] = []
    var ollamaModels: [OllamaModelInfo] = []
    var localOllamaModels: [OllamaModelInfo] = []

    // Local Ollama settings
    var localOllamaEndpoint: String = UserDefaults.standard.string(forKey: "localOllamaEndpoint") ?? "http://localhost:11434/api/chat" {
        didSet { UserDefaults.standard.set(localOllamaEndpoint, forKey: "localOllamaEndpoint") }
    }


    var projectFolder: String = UserDefaults.standard.string(forKey: "agentProjectFolder") ?? "" {
        didSet { UserDefaults.standard.set(projectFolder, forKey: "agentProjectFolder") }
    }

    var attachedImages: [NSImage] = []
    var attachedImagesBase64: [String] = []

    /// Last-used scale for the paste-image resolution popup. One of
    /// 1.0 (full), 0.75, 0.5, 0.25. Persists so the popup's default
    /// button matches whatever the user picked last time.
    var pasteImageScale: Double = UserDefaults.standard.object(forKey: "pasteImageScale") as? Double ?? 0.5 {
        didSet { UserDefaults.standard.set(pasteImageScale, forKey: "pasteImageScale") }
    }
    /// Snapshot of attachments at task-start time. The input-bar buffers are
    /// cleared before the LLM loop runs, but `copy_image(source:"chat")`
    /// still needs to reach the original images during the task. Tab tasks
    /// use `ScriptTab.taskScopeImages` for the same reason.
    var taskScopeImages: [NSImage] = []

    /// Long pasted text — captured as chips above the TextField instead of
    /// inlined into SwiftUI's TextField (which stalls on huge content).
    var pastedTexts: [PastedText] = []

    /// Force vision mode for all providers (for testing image sending)
    var forceVision: Bool = UserDefaults.standard.bool(forKey: "agentForceVision") {
        didSet { UserDefaults.standard.set(forceVision, forKey: "agentForceVision") }
    }

    var promptHistory: [String] = UserDefaults.standard.stringArray(forKey: "agentPromptHistory") ?? []
    var historyIndex = -1
    var savedInput = ""

    let helperService = HelperService()
    let userService = UserService()
    let scriptService = ScriptService()
    let history = TaskHistory.shared
    var isCancelled = false
    var runningTask: Task<Void, Never>?
    var mainTaskQueue: [String] = []
    /// Active `/auto` session — nil when auto-pilot is off. See Features/AutoPilot.swift.
    var autoPilot: AutoPilotSession?
    /// Set when the app is quitting so endAutoPilot keeps sessions persisted for the next launch.
    var autoPilotAppQuitting = false
    /// Extra project folders auto-pilot keeps in parity with the primary project folder. Persisted.
    var autoPilotParityFolders: [String] = UserDefaults.standard.stringArray(forKey: "autoPilotParityFolders") ?? [] {
        didSet { UserDefaults.standard.set(autoPilotParityFolders, forKey: "autoPilotParityFolders") }
    }
    /// Summary the last main task ended with ("" when it was cancelled/incomplete). Read by auto-pilot between cycles.
    var lastTaskCompletionSummary: String = ""
    /// Error that stopped the last main task ("" when none). Spoken by VoiceOver when the task ends.
    var lastTaskError: String = ""
    var currentTaskPrompt: String = ""
    var currentAppleAIPrompt: String = ""
    /// Commands run during current task — used by history, mediator, and tool handlers.
    var commandsRun: [String] = []
    @ObservationIgnored private var terminationObserver: Any?
    @ObservationIgnored private var jevObserver: Any?

    // MARK: - Messages Monitor
    var messagesMonitorEnabled: Bool = UserDefaults.standard.object(forKey: "agentMessagesMonitor") as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(messagesMonitorEnabled, forKey: "agentMessagesMonitor")
            if messagesMonitorEnabled {
                startMessagesMonitor()
            } else {
                stopMessagesMonitor()
            }
        }
    }
    var messagesMonitorTask: Task<Void, Never>?
    /// FSEventStream watcher on ~/Library/Messages/ — wakes pollMessages when chat.db-wal changes
    /// instead of running on a 5-second tick.
    @ObservationIgnored
    var messagesDBWatcher: ChatDBWatcher?
    /// ROWID of the last message we've already processed
    var lastSeenMessageROWID: Int = 0
    /// Briefly true during each poll cycle so the StatusDot pulses on the timer
    var messagesPolling = false
    /// Handle ID to reply to when an Agent! task completes (nil = no reply needed)
    var agentReplyHandle: String?
    /// Task for periodic progress updates during long-running tasks
    var progressUpdateTask: Task<Void, Never>?
    /// Counter for progress updates sent
    var progressUpdateCount: Int = 0
    /// Current task description for progress updates
    var currentTaskDescription: String = ""
    /// Timestamp when the current task started
    var taskStartTime: Date?

    var messageFilter: MessageFilter = {
        MessageFilter(rawValue: UserDefaults.standard.string(forKey: "agentMessageFilter") ?? "") ?? .fromOthers
    }() {
        didSet { UserDefaults.standard.set(messageFilter.rawValue, forKey: "agentMessageFilter") }
    }

    var messageRecipients: [MessageRecipient] = []
    /// Set of handle IDs (phone/email) the user has enabled for monitoring
    var enabledHandleIds: Set<String> = {
        let saved = UserDefaults.standard.stringArray(forKey: "agentEnabledHandleIds") ?? []
        return Set(saved)
    }() {
        didSet { UserDefaults.standard.set(Array(enabledHandleIds), forKey: "agentEnabledHandleIds") }
    }

    // MARK: - Script Tabs

    var scriptTabs: [ScriptTab] = [] {
        didSet { rebuildTabIndex() }
    }
    var selectedTabId: UUID? { // nil = Main tab
        didSet { restoreProviderFromActiveTab() }
    }

    /// Main tab's own provider (Main has no LLMConfig). Only changes when the provider is
    /// picked while Main is selected, so other tabs can never overwrite it. Persisted.
    var mainTabProvider: APIProvider = {
        let raw = UserDefaults.standard.string(forKey: "mainTabProvider")
            ?? UserDefaults.standard.string(forKey: "agentProvider") ?? "ollama"
        let provider = APIProvider(rawValue: raw) ?? .ollama
        return APIProvider.selectableProviders.contains(provider) ? provider : .ollama
    }() {
        didSet { UserDefaults.standard.set(mainTabProvider.rawValue, forKey: "mainTabProvider") }
    }

    /// O(1) tab lookup by UUID
    private var tabsByID: [UUID: ScriptTab] = [:]


    /// The currently selected ScriptTab, or nil for main — O(1)
    var selectedTab: ScriptTab? {
        guard let id = selectedTabId else { return nil }
        return tabsByID[id]
    }

    /// O(1) tab lookup
    func tab(for id: UUID) -> ScriptTab? { tabsByID[id] }

    private func rebuildTabIndex() {
        tabsByID = Dictionary(uniqueKeysWithValues: scriptTabs.map { ($0.id, $0) })
    }

    // MARK: - Logging State

    static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var logBuffer = ""
    var logFlushTask: Task<Void, Never>?
    var logPersistTask: Task<Void, Never>?
    var streamLineCount = 0
    var streamTruncated = false
    /// Output that executeViaUserAgent already streamed live into the log for the
    /// tool currently being dispatched. Handlers that log their return value check
    /// this so the same text isn't shown twice (streamed, then re-logged).
    var lastStreamedOutput = ""
    var maxOutputLines: Int = UserDefaults.standard.object(forKey: "agentMaxOutputLines") as? Int ?? 1000 {
        didSet { UserDefaults.standard.set(maxOutputLines, forKey: "agentMaxOutputLines") }
    }

    var readFilePreviewLines: Int = UserDefaults.standard.object(forKey: "agentReadFilePreviewLines") as? Int ?? 3 {
        didSet { UserDefaults.standard.set(readFilePreviewLines, forKey: "agentReadFilePreviewLines") }
    }

    var scriptCaptureStderr: Bool = UserDefaults.standard.object(forKey: "agentScriptCaptureStderr") as? Bool ?? false {
        didSet { UserDefaults.standard.set(scriptCaptureStderr, forKey: "agentScriptCaptureStderr") }
    }

    var taskAutoComplete: Bool = UserDefaults.standard.object(forKey: "agentTaskAutoComplete") as? Bool ?? true {
        didSet { UserDefaults.standard.set(taskAutoComplete, forKey: "agentTaskAutoComplete") }
    }

    var deletionLimit: Int = UserDefaults.standard.object(forKey: "agentDeletionLimit") as? Int ?? 10 {
        didSet { UserDefaults.standard.set(deletionLimit, forKey: "agentDeletionLimit") }
    }

    var terminalSpeed: TerminalSpeed = TerminalSpeed(rawValue: UserDefaults.standard.integer(forKey: "terminalSpeed")) ?? .current {
        didSet { UserDefaults.standard.set(terminalSpeed.rawValue, forKey: "terminalSpeed") }
    }

    var scanLinesEnabled: Bool = UserDefaults.standard.object(forKey: "scanLinesEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(scanLinesEnabled, forKey: "scanLinesEnabled") }
    }

    /// When on, the Activity Log starts below the LLM Output HUD instead of behind it.
    var hudLogBelow: Bool = UserDefaults.standard.object(forKey: "hudLogBelow") as? Bool ?? false {
        didSet { UserDefaults.standard.set(hudLogBelow, forKey: "hudLogBelow") }
    }

    /// Terminal drip-typing effect for LLM Output. When off, text appears instantly.
    var dripEnabled: Bool = UserDefaults.standard.object(forKey: "dripEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(dripEnabled, forKey: "dripEnabled") }
    }

    // LLM streaming state
    var streamBuffer = ""
    @ObservationIgnored var rawLLMOutput: String = UserDefaults.standard.string(forKey: "mainRawLLMOutput") ?? "" {
        didSet { UserDefaults.standard.set(rawLLMOutput, forKey: "mainRawLLMOutput") }
    }
    /// Earlier LLM responses from the current main-tab task (each prefixed with a `[HH:mm:ss]` stamp). The live/latest response is `rawLLMOutput`.
    var llmOutputPages: [String] = []
    /// Index into `llmOutputPages` the user paged back to; nil = show the live/latest response.
    var llmOutputPageIndex: Int? = nil
    /// Character-by-character dripped version of rawLLMOutput for terminal effect
    var displayedLLMOutput: String = UserDefaults.standard.string(forKey: "mainRawLLMOutput") ?? ""
    var dripDisplayIndex: Int = (UserDefaults.standard.string(forKey: "mainRawLLMOutput") ?? "").unicodeScalars.count
    var dripTask: Task<Void, Never>?
    var streamFlushTask: Task<Void, Never>?
    var streamingTextStarted = false
    var recentOutputHashes: Set<Int> = []

    // MARK: - Image snapshot cache

    static let logImageCacheDir: URL = {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask
        ).first else {
            return URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("Agent/log_images")
        }
        let dir = caches.appendingPathComponent("Agent/log_images")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Hi-res originals for images the user pastes / drops / screenshots.
    /// Separate from log_images (which caches copies of paths the LLM mentions)
    /// so we can keep the pristine original around for the full task. ASCII-only
    /// UUID filenames dodge the U+202F narrow-no-break-space macOS screenshot
    /// gotcha and every TCC-protected folder (Desktop, Documents, Downloads).
    static let attachmentsCacheDir: URL = {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask
        ).first else {
            return URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("Agent/attachments")
        }
        let dir = caches.appendingPathComponent("Agent/attachments")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static let imagePathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(/[^\s"'<>]+\.(?:jpg|jpeg|png|gif|tiff|bmp|webp|heic))"#,
        options: .caseInsensitive
    )

    // MARK: - Voice Input

    var speechAudioEngine: AVAudioEngine?
    var speechRecognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    var speechRecognitionTask: SFSpeechRecognitionTask?
    var preDictationText: String = ""
    /// Tracks which tab was selected when dictation started, so speech goes to the correct input field
    var preDictationTabId: UUID?

    // MARK: - Hotword ("Agent!") Listening
    /// When true, mic stays open waiting for "Agent!" wake word
    var isHotwordListening = false {
        didSet { UserDefaults.standard.set(isHotwordListening, forKey: "isHotwordListening") }
    }
    /// True while capturing a command after the wake word was detected
    var isHotwordCapturing = false
    /// Timer that fires after 5 seconds of silence to auto-submit
    var hotwordSilenceTimer: Timer?
    /// Transcription length at last change — used to detect silence
    var hotwordLastTranscriptionLength = 0

    // MARK: - Init

    /// Prevents duplicate startup work when @State evaluates AgentViewModel() multiple times
    private static var _started = false

    init() {
        guard !Self._started else { return }
        Self._started = true

        // Register all LLM providers with AgentLLM framework
        LLMProviderSetup.registerAllProviders()

        activityLog = ChatHistoryStore.shared.buildActivityLogText(maxTasks: 3)
        // Trim main tab log on relaunch
        activityLog = ScriptTab.capActivityLog(activityLog)
        CodeBlockTheme.updateAppearance()
        TerminalNeoTheme.updateAppearance()
        // Restore ~/Documents/AgentScript/ and bundled resources if missing (off main thread)
        Task.detached { [scriptService = self.scriptService] in
            scriptService.ensurePackage()
            scriptService.rebuildAllMetadata()
            // Refresh upstream-bundled scripts when Agent! has been upgraded since last sync.
            // User-authored scripts are never touched; modified bundled scripts are backed up to .Trash.
            await scriptService.syncBundledScriptsFromRemote()
            let names = Set(scriptService.listScripts().map { $0.name.lowercased() })
            await MainActor.run { AppleIntelligenceMediator.knownAgentNames = names }
        }
        SystemPromptService.shared.ensureDefaults()

        restoreScriptTabs()
        syncServicesGroup()

        // Register with Daemon and UserService
        registerDaemon()
        registerAgent()

        // Add observer for app termination
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            // Must run synchronously — the process exits as soon as this returns,
            // so a detached Task would never get to persist.
            MainActor.assumeIsolated {
                self?.persistScriptTabs()
            }
        }

        // Jev speaks from the nonisolated tool loop — relay its notifications
        // into the activity log so the user can see the advisor working.
        // Tab tasks never get here: JevConfiguration.report routes them via
        // TabLogRouter. What arrives is a main-task line, so it goes to the
        // main log — never to whatever tab happens to be selected.
        jevObserver = NotificationCenter.default.addObserver(
            forName: .jevActivity, object: nil, queue: .main
        ) { [weak self] note in
            guard let message = note.userInfo?["message"] as? String else { return }
            MainActor.assumeIsolated {
                self?.appendLog(message)
            }
        }


        // No auto-fetch on launch — avoids wasting API calls for inactive LLMs.
        // Xcode Command Line Tools check is handled by DependencyOverlay in ContentView.

        restoreMessagesMonitor()
        startupPingWarmup()

        // Resume /auto sessions that were active when the app last quit or crashed.
        // Short delay so the UI and services are up before the first cycle starts.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.resumeAutoPilotSessions()
        }
    }
}
