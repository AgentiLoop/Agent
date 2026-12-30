import Foundation
import AgentTools
import AgentLLM

extension AgentViewModel {
    // MARK: - Script Tabs

    /// Folder a new tab inherits from the selected tab (or main). While that
    /// tab's Auto-Pilot works in an isolated worktree the new tab gets the tab's
    /// original checkout — inheriting the worktree made the new tab edit the
    /// other session's branch and nest its own worktree inside it.
    func inheritedProjectFolder() -> String {
        let parent = selectedTabId.flatMap { self.tab(for: $0) }
        let sourceFolder = parent.map { $0.autoPilot?.originalFolder ?? $0.projectFolder }
            ?? (autoPilot?.originalFolder ?? projectFolder)
        return Self.resolvedWorkingDirectory(sourceFolder)
    }

    func openScriptTab(scriptName: String, selectTab: Bool = true) -> ScriptTab {
        let tab = ScriptTab(scriptName: scriptName)
        // Inherit LLM config from the currently selected main tab
        if let selId = selectedTabId,
           let parent = self.tab(for: selId), parent.isMainTab
        {
            tab.parentTabId = parent.id
        }
        // Inherit project folder from the currently selected tab (parent), falling back to global
        tab.projectFolder = inheritedProjectFolder()
        scriptTabs.append(tab)
        if selectTab { selectedTabId = tab.id }
        persistScriptTabs()
        return tab
    }

    /// Create a new main tab with its own LLM provider/model.
    @discardableResult
    func createMainTab(config: LLMConfig, avatar: Bool = false, autoPilot: Bool = false) -> ScriptTab {
        // Number duplicate model names: glm-5, glm-5 2, glm-5 3, etc.
        // The primary Main tab isn't in `scriptTabs` — count it too when it shows the same name.
        var numberedConfig = config
        let baseName = config.displayName
        let mainModel = globalModelForProvider(mainTabProvider)
        let mainTitle = mainModel.isEmpty ? mainTabProvider.displayName : mainModel
        let existingCount = scriptTabs.filter { $0.scriptName.hasPrefix(baseName) && $0.isMainTab }.count
            + (mainTitle == baseName ? 1 : 0)
        if existingCount > 0 {
            numberedConfig.displayName = "\(baseName) \(existingCount + 1)"
        }
        let tab = ScriptTab(llmConfig: numberedConfig)
        tab.isAvatarTab = avatar
        tab.defaultsToAutoPilot = autoPilot
        // Inherit project folder from the currently selected tab, falling back to global
        tab.projectFolder = inheritedProjectFolder()
        scriptTabs.append(tab)
        selectedTabId = tab.id
        persistScriptTabs()
        // A new tab starts fresh — forget any rate-limit backoff from earlier requests.
        Task { await LLMRateLimiter.shared.clearAllRetryAfter() }
        // A new avatar tab greets the user so it's clear it talks and listens.
        // Open the LLM Output HUD (tabs start with it dismissed + collapsed) and type
        // each word into it as the avatar says it.
        if avatar {
            tab.thinkingDismissed = false
            tab.thinkingExpanded = true
            tab.thinkingOutputExpanded = true
            tab.rawLLMOutput = ""
            tab.displayedLLMOutput = ""
            tab.dripDisplayIndex = 0
            AvatarController.shared.onWord = { [weak tab] word in
                tab?.rawLLMOutput += word
                tab?.displayedLLMOutput += word
            }
            AvatarController.shared.say(AvatarController.greeting)
        }
        return tab
    }

    /// Resolve the LLM provider and model for a given tab.
    /// Main tabs use their own config; script tabs inherit from parent; fallback to global.
    func resolvedLLMConfig(for tab: ScriptTab) -> (provider: APIProvider, model: String) {
        if let config = tab.llmConfig {
            return (config.provider, config.model)
        }
        if let parentId = tab.parentTabId,
           let parent = self.tab(for: parentId),
           let config = parent.llmConfig
        {
            return (config.provider, config.model)
        }
        return (mainTabProvider, globalModelForProvider(mainTabProvider))
    }

    /// Switch the selected tab's LLM provider/model. Running tasks pick the change up on their next turn.
    /// A tab with its own LLMConfig (or a script tab inheriting from one) switches that config;
    /// otherwise Main's provider/model changes.
    func switchModel(provider: APIProvider, model: String) {
        var owner = selectedTab
        if let tab = owner, tab.llmConfig == nil {
            owner = tab.parentTabId.flatMap { self.tab(for: $0) }.flatMap { $0.llmConfig != nil ? $0 : nil }
        }
        if let tab = owner {
            tab.llmConfig = LLMConfig(provider: provider, model: model, displayName: model)
            tab.scriptName = model
            if selectedProvider != provider { selectedProvider = provider }
            persistScriptTabs()
        } else {
            models[provider] = model
            mainTabProvider = provider
            if selectedTabId == nil, selectedProvider != provider { selectedProvider = provider }
        }
    }

    /// Return the current global model ID for the given provider.
    func globalModelForProvider(_ provider: APIProvider) -> String {
        switch provider {
        case .zAI, .bigModel: return models[provider].replacingOccurrences(of: ":v", with: "")
        default: return models[provider]
        }
    }

    /// Return the API key for the given provider. Codex (OAuth file) and keyless local
    /// providers have no key. Trimmed: a key pasted with a trailing newline/space makes
    /// URLSession drop the whole `Authorization` header (CR/LF is illegal in a header
    /// value), which surfaces as a 401 "API key is required" from the gateway.
    func apiKeyForProvider(_ provider: APIProvider) -> String {
        switch provider {
        case .codex, .localOllama, .foundationModel: return ""
        case .museCode: return MuseCodeAuth.apiKey()
        default: return apiKeys[provider].trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Return the chat URL for the given provider from the LLM registry (single source of truth).
    /// Pick the right chat URL — code or vision — based on the model's :v suffix.
    func chatURLForProvider(_ provider: APIProvider) -> String {
        guard let endpoint = LLMRegistry.shared.provider(provider.rawValue)?.endpoint else { return "" }
        let raw = provider == .zAI ? models[.zAI] : (provider == .bigModel ? models[.bigModel] : "")
        let isVision = raw.hasSuffix(":v")
        return endpoint.resolvedChatURL(isVision: isVision)
    }

    /// Return a human-readable display name for a model ID given its provider.
    func modelDisplayName(provider: APIProvider, modelId: String) -> String {
        switch provider {
        case .claude:
            return availableClaudeModels.first(where: { $0.id == modelId })?.displayName ?? modelId
        case .ollama:
            return ollamaModels.first(where: { $0.id == modelId })?.name ?? modelId
        case .localOllama:
            return localOllamaModels.first(where: { $0.id == modelId })?.name ?? modelId
        case .foundationModel:
            return "Apple Intelligence"
        default:
            return modelLists[provider].first(where: { $0.id == modelId })?.name ?? modelId
        }
    }

    /// (id, name) pairs for a model picker. `id` is what gets stored/sent to the API,
    /// `name` is what the UI shows (e.g. Z.ai coding models carry a `-Code` suffix).
    func modelOptions(for provider: APIProvider) -> [(id: String, name: String)] {
        switch provider {
        case .claude: return availableClaudeModels.map { ($0.id, $0.formattedDisplayName) }
        case .ollama: return ollamaModels.map { ($0.name, $0.name) }
        case .localOllama: return localOllamaModels.map { ($0.name, $0.name) }
        case .foundationModel: return [("Apple Intelligence", "Apple Intelligence")]
        default: return modelLists[provider].map { ($0.id, $0.name) }
        }
    }


    func closeScriptTab(id: UUID) {
        if let tab = tab(for: id) {
            endAutoPilot(reason: "tab closed", tab: tab)
            // Stop LLM task and clear queue
            if tab.isLLMRunning || !tab.taskQueue.isEmpty {
                stopTabTask(tab: tab)
            }
            // Cancel running script
            if tab.isRunning {
                tab.isCancelled = true
                tab.cancelHandler?()
                tab.isRunning = false
            }
            // The avatar face is shared: don't keep talking / thinking for a closed tab.
            if tab.isAvatarTab {
                AvatarController.shared.stop()
                AvatarController.shared.setWorking(false)
            }
            tab.logFlushTask?.cancel()
            tab.flushStreamBuffer()
            tab.dripTask?.cancel() // the loop holds the tab strongly while it runs
            // Clear log before removal — prevents expensive NSAttributedString copy on tab switch
            tab.activityLog = ""
            tab.rawLLMOutput = ""
        }
        if selectedTabId == id {
            if let idx = scriptTabs.firstIndex(where: { $0.id == id }) {
                if idx > 0 {
                    selectedTabId = scriptTabs[idx - 1].id
                } else if scriptTabs.count > 1 {
                    selectedTabId = scriptTabs[1].id
                } else {
                    selectedTabId = nil
                }
            } else {
                selectedTabId = nil
            }
        }
        scriptTabs.removeAll { $0.id == id }
        TokenUsageStore.shared.pruneTabUsage(keeping: Set(scriptTabs.map(\.id)))
        persistScriptTabs()
    }

    func cancelScriptTab(id: UUID) {
        guard let tab = tab(for: id) else { return }
        tab.isCancelled = true
        tab.cancelHandler?()
        tab.isRunning = false
        // Also cancel any running LLM task
        if tab.isLLMRunning {
            stopTabTask(tab: tab)
        }
    }

    func selectMainTab() {
        selectedTabId = nil
        persistScriptTabs()
    }

    /// / Ensure an LLM tab is selected when a task comes in: / 1. If currently on a main LLM tab, stay there / 2. If on
    /// a script tab with a parent, switch to the parent LLM tab / 3. Otherwise, switch to main tab
    func ensureLLMTabSelected() {
        if selectedTabId == nil {
            // Already on main tab
            return
        }

        guard let currentTab = selectedTab else {
            // Tab not found, go to main
            selectMainTab()
            return
        }

        if currentTab.isMainTab {
            // Already on an LLM main tab, stay there
            return
        }

        // On a script tab - find its parent
        if let parentId = currentTab.parentTabId,
           let parentTab = self.tab(for: parentId), parentTab.isMainTab
        {
            // Switch to parent LLM tab
            selectedTabId = parentTab.id
            persistScriptTabs()
        } else {
            // No parent found or not a main tab, go to main
            selectMainTab()
        }
    }

    // MARK: - Script Tab Persistence

    /// Save open script tabs: order/selected to UserDefaults, log data to SwiftData.
    func persistScriptTabs() {
        for tab in scriptTabs { tab.flush() }

        let ids = scriptTabs.map { $0.id.uuidString }
        UserDefaults.standard.set(ids, forKey: "agentScriptTabIds")
        UserDefaults.standard.set(selectedTabId?.uuidString, forKey: "agentSelectedTabId")

        let tabData = scriptTabs.map { tab in
            let configJSON: String? = {
                guard let config = tab.llmConfig,
                      let data = try? JSONEncoder().encode(config) else { return nil }
                return String(data: data, encoding: .utf8)
            }()
            let historyJSON: String? = {
                guard !tab.promptHistory.isEmpty,
                      let data = try? JSONEncoder().encode(tab.promptHistory) else { return nil }
                return String(data: data, encoding: .utf8)
            }()
            let summariesJSON: String? = {
                guard !tab.tabTaskSummaries.isEmpty,
                      let data = try? JSONEncoder().encode(tab.tabTaskSummaries) else { return nil }
                return String(data: data, encoding: .utf8)
            }()
            let tabErrorsJSON: String? = {
                guard !tab.tabErrors.isEmpty,
                      let data = try? JSONEncoder().encode(tab.tabErrors) else { return nil }
                return String(data: data, encoding: .utf8)
            }()
            let stepsJSON: String? = {
                guard !tab.toolSteps.isEmpty,
                      let data = try? JSONEncoder().encode(tab.toolSteps) else { return nil }
                return String(data: data, encoding: .utf8)
            }()
            return (
                id: tab.id,
                scriptName: tab.scriptName,
                activityLog: tab.activityLog,
                exitCode: tab.exitCode,
                llmConfigJSON: configJSON,
                parentTabIdString: tab.parentTabId?.uuidString,
                isMessagesTab: tab.isMessagesTab,
                projectFolder: tab.projectFolder,
                promptHistoryJSON: historyJSON,
                taskSummariesJSON: summariesJSON,
                errorsJSON: tabErrorsJSON,
                rawLLMOutput: tab.rawLLMOutput,
                lastElapsed: tab.lastElapsed,
                thinkingExpanded: tab.thinkingExpanded,
                thinkingOutputExpanded: tab.thinkingOutputExpanded,
                thinkingDismissed: tab.thinkingDismissed,
                tabInputTokens: tab.tabInputTokens,
                tabOutputTokens: tab.tabOutputTokens,
                toolStepsJSON: stepsJSON
            )
        }
        ChatHistoryStore.shared.saveScriptTabs(tabData)
    }

    /// Restore script tabs from UserDefaults (order) + SwiftData (data).
    func restoreScriptTabs() {
        guard let ids = UserDefaults.standard.stringArray(forKey: "agentScriptTabIds"),
              !ids.isEmpty else {
            TokenUsageStore.shared.pruneTabUsage(keeping: [])
            return
        }

        let records = ChatHistoryStore.shared.fetchScriptTabs()
        let recordMap = Dictionary(records.compactMap { r in (r.tabId, r) }, uniquingKeysWith: { first, _ in first })

        for idStr in ids {
            guard let uuid = UUID(uuidString: idStr),
                  let record = recordMap[uuid] else { continue }
            let tab = ScriptTab(record: record)
            scriptTabs.append(tab)
        }

        // Clear usage left behind by tabs closed in earlier sessions
        TokenUsageStore.shared.pruneTabUsage(keeping: Set(scriptTabs.map(\.id)))

        // Always start on Main tab
        selectedTabId = nil
    }

}
