import SwiftUI
import AppKit
import WebKit

struct ContentView: View {
    @State private var viewModel = AgentViewModel()
    @State private var showSettings = false
    @State private var showHistory = false
    @State private var dependencyStatus: DependencyStatus?
    @State private var showDependencyOverlay = true
    @State private var showSearch = false
    @State private var searchText = ""
    @State private var caseSensitive = false
    @FocusState private var isSearchFieldFocused: Bool
    @FocusState private var isTaskFieldFocused: Bool
    @State private var currentMatchIndex = 0
    @State private var totalMatches = 0
    @State private var showMCPServers = false
    @State private var showTools = false
    @State private var showOptions = false
    @ObservedObject private var aiMediator = AppleIntelligenceMediator.shared
    @State private var showAIPopover = false
    @State private var showMessages = false
    @State private var showAccessibility = false
    @State private var showQuitConfirm = false
    @State private var showClearConfirm = false
    @State private var showNewTabSheet = false
    @State private var showSwitchModelSheet = false
    @State private var showServices = false
    @State private var showAppleAIBanner = false
    @State private var showUserQuestion = false
    @State private var userQuestionText = ""
    @State private var userAnswerText = ""
    @State private var keyMonitor: Any?
    @State private var menuObservers: [NSObjectProtocol] = []

    var body: some View {
        VStack(spacing: 0) {
            // Project folder section (main tab or selected script tab)
            ProjectFolderSectionView(
                viewModel: viewModel,
                selectedTab: viewModel.selectedTabId.flatMap { id in
                    viewModel.tab(for: id)
                }
            )

            Divider()

            // Search bar
            if showSearch {
                SearchBarView(
                    searchText: $searchText,
                    caseSensitive: $caseSensitive,
                    totalMatches: totalMatches,
                    currentMatchIndex: currentMatchIndex,
                    previousMatch: previousMatch,
                    nextMatch: nextMatch,
                    onClose: { showSearch = false; searchText = "" }
                )
                .focused($isSearchFieldFocused)
            }

            // Tab bar (only when script tabs exist)
            if !viewModel.scriptTabs.isEmpty {
                TabBarView(viewModel: viewModel)
                Divider()
            }

            // Current task banner with cancel button
            if let prompt = activeTaskPrompt, !prompt.isEmpty {
                TaskBannerView(
                    prompt: prompt,
                    appleAIPrompt: activeAppleAIPrompt,
                    showAppleAIBanner: $showAppleAIBanner,
                    onCancel: {
                        if let selId = viewModel.selectedTabId,
                           let tab = viewModel.tab(for: selId)
                        {
                            if tab.isLLMRunning {
                                viewModel.stopTabTask(tab: tab)
                            } else if tab.isRunning {
                                viewModel.cancelScriptTab(id: tab.id)
                            }
                        } else {
                            viewModel.stop()
                        }
                    },
                    onStopAll: viewModel.autoPilotSession(
                        viewModel.selectedTabId.flatMap { viewModel.tab(for: $0) }
                    ) != nil ? { viewModel.stopAutoPilotTab(viewModel.selectedTabId.flatMap { viewModel.tab(for: $0) }) } : nil,
                    autoPilotGoal: viewModel.autoPilotSession(
                        viewModel.selectedTabId.flatMap { viewModel.tab(for: $0) }
                    )?.goal
                )
            }

            // Activity Log with LLM Output overlaid on top — overlay doesn't push log down.
            // When "Activity Log Below HUD" is on, the HUD sits above the log instead.
            if viewModel.hudLogBelow {
                VStack(spacing: 0) {
                    thinkingIndicator
                    activityLog
                }
            } else {
                ZStack(alignment: .top) {
                    activityLog
                    thinkingIndicator
                }
            }

            Divider()

            // Screenshot previews (per-tab or main)
            if let tab = viewModel.selectedTabId.flatMap({ viewModel.tab(for: $0) }) {
                if !tab.attachedImages.isEmpty {
                    ScreenshotPreviewView(
                        images: tab.attachedImages,
                        onRemove: { index in
                            guard tab.attachedImages.indices.contains(index) else { return }
                            tab.attachedImages.remove(at: index)
                            tab.attachedImagesBase64.remove(at: index)
                        },
                        onRemoveAll: {
                            tab.attachedImages.removeAll()
                            tab.attachedImagesBase64.removeAll()
                        }
                    )
                }
            } else if !viewModel.attachedImages.isEmpty {
                ScreenshotPreviewView(
                    images: viewModel.attachedImages,
                    onRemove: { index in viewModel.removeAttachment(at: index) },
                    onRemoveAll: { viewModel.removeAllAttachments() }
                )
            }

            // Input — switches between main and tab input
            InputSectionView(
                viewModel: viewModel,
                isTaskFieldFocused: $isTaskFieldFocused,
                selectedTab: viewModel.selectedTabId.flatMap { id in
                    viewModel.tab(for: id)
                }
            )
        }
        .frame(minWidth: 600, minHeight: 500)
        // Avatar tabs: talking-face pane on the right
        .safeAreaInset(edge: .trailing, spacing: 0) {
            if let tab = viewModel.selectedTab, tab.isAvatarTab {
                HStack(spacing: 0) {
                    Divider()
                    AvatarPaneView(viewModel: viewModel, tab: tab)
                }
            }
        }
        .onTapGesture {
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        // NOTE: no .toolbarBackground(Color…) here — a ShapeStyle toolbar background
        // installs a full-width hit-testable hosting view over the titlebar, which
        // swallows the drag events that move the window.
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                HeaderStatusView(viewModel: viewModel)
            }
            // Flexible space pushes the action buttons to the trailing edge and
            // stays draggable (native flexible-space item).
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.flexible, placement: .automatic)
            } else {
                ToolbarItem(placement: .automatic) { Spacer() }
            }
            ToolbarItemGroup(placement: .primaryAction) {

                HeaderToolbarButtons(
                    viewModel: viewModel,
                    showServices: $showServices,
                    showMessages: $showMessages,
                    showAccessibility: $showAccessibility,
                    showMCPServers: $showMCPServers,
                    showTools: $showTools,
                    showSettings: $showSettings,
                    showAIPopover: $showAIPopover,
                    showOptions: $showOptions,
                    showHistory: $showHistory,
                    showClearConfirm: $showClearConfirm
                )
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                isTaskFieldFocused = true
            }
        }
        .overlay {
            DependencyOverlay(status: dependencyStatus, isVisible: $showDependencyOverlay)
        }
        .alert("Quit Agent?", isPresented: $showQuitConfirm) {
            Button("Quit", role: .destructive) { NSApplication.shared.terminate(nil) }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Are you sure you want to close the window and quit?")
        }
        .sheet(isPresented: $showSwitchModelSheet) {
            NewMainTabSheet(viewModel: viewModel, switching: true)
        }
        .sheet(isPresented: $showNewTabSheet) {
            NewMainTabSheet(viewModel: viewModel)
        }
        .alert("Agent Failed", isPresented: $viewModel.showFailedAgentAlert) {
            Button("Remove", role: .destructive) { if let id = viewModel.failedAgentId { RecentAgentsService.shared.removeById(id) } }
            Button("Keep", role: .cancel) { }
        } message: {
            Text("'\(viewModel.failedAgentName)' failed. Remove from 🦾 Agents menu?")
        }
        // Auto-expand of HUD on run-start happens in AgentViewModel.executeTask now,
        // so we don't fire it from a generic onChange (which would also trigger on tab swaps).
        .onChange(of: viewModel.selectedTabId) { _, _ in
            // Reset search state when switching tabs
            if showSearch {
                showSearch = false
                searchText = ""
                currentMatchIndex = 0
                totalMatches = 0
            }
            // Focus task input when switching/creating tabs
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                isTaskFieldFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .appWillQuit)) { _ in
            viewModel.autoPilotAppQuitting = true
            viewModel.stopAll()
            viewModel.stopMessagesMonitor()
            Task { await MCPService.shared.disconnectAll() }
        }
        .onChange(of: viewModel.pendingQuestion) { _, question in
            if !question.isEmpty {
                showAskUserDialog(question: question)
            }
        }
        .onAppear {
            setupMenuObservers()
            AgentsMenuDelegate.shared.viewModel = viewModel
            DispatchQueue.global(qos: .userInitiated).async {
                let status = DependencyChecker.check()
                DispatchQueue.main.async {
                    dependencyStatus = status
                    // Don't dismiss here — the overlay animates its own
                    // 2.5-second auto-dismiss when allGood is true.
                }
            }
            // Install the key monitor once per ContentView and tear it down in
            // onDisappear. A leaked monitor from a previous ContentView (window
            // closed + reopened) captures a stale viewModel: it swallows Cmd+V,
            // shows the "Attach image" dialog, and attaches the image to an
            // instance the visible UI is no longer bound to.
            guard keyMonitor == nil else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                // Cmd+W to close current tab or quit
                if event.modifierFlags.contains(.command),
                   event.charactersIgnoringModifiers == "w"
                {
                    if let selId = viewModel.selectedTabId {
                        viewModel.closeScriptTab(id: selId)
                    } else if viewModel.scriptTabs.isEmpty {
                        showQuitConfirm = true
                    } else {
                        // Tabs exist but Main is selected — do nothing
                    }
                    return nil
                }

                // Cmd+T to create a new main LLM tab
                if event.modifierFlags.contains(.command),
                   event.charactersIgnoringModifiers == "t"
                {
                    showNewTabSheet = true
                    return nil
                }

                // Cmd+F to toggle search bar
                if event.modifierFlags.contains(.command),
                   event.charactersIgnoringModifiers == "f"
                {
                    showSearch.toggle()
                    if showSearch {
                        isSearchFieldFocused = true
                    } else {
                        searchText = ""
                    }
                    return nil
                }

                // Escape to close search bar
                if event.keyCode == 53, showSearch {
                    showSearch = false
                    searchText = ""
                    return nil
                }

                // Intercept Cmd+V for image paste or long-text attachment
                if event.modifierFlags.contains(.command),
                   event.charactersIgnoringModifiers == "v"
                {
                    if viewModel.pasteImageFromClipboard() {
                        return nil
                    }
                    if viewModel.pasteLongTextAsAttachment() {
                        return nil
                    }
                }

                // Keyboard shortcuts for common actions
                // Cmd+N: New task (focus input)
                if event.modifierFlags.contains(.command),
                   event.charactersIgnoringModifiers == "n"
                {
                    // Focus is already on text field, this is just a quick way to clear and start new
                    return nil
                }

                // Cmd+B: Toggle LLM Overlay
                if event.modifierFlags.contains(.command),
                   event.charactersIgnoringModifiers == "b"
                {
                    withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        if let selId = viewModel.selectedTabId, let tab = viewModel.tab(for: selId) {
                            tab.thinkingDismissed.toggle()
                            announceForAccessibility(tab.thinkingDismissed ? "LLM Output hidden" : "LLM Output shown")
                        } else {
                            viewModel.thinkingDismissed.toggle()
                            announceForAccessibility(viewModel.thinkingDismissed ? "LLM Output hidden" : "LLM Output shown")
                        }
                    }
                    return nil
                }

                // Cmd+Return: Run current task
                if event.modifierFlags.contains(.command),
                   event.keyCode == 36
                {
                    if let selId = viewModel.selectedTabId,
                       let tab = viewModel.tab(for: selId)
                    {
                        if !tab.taskInput.isEmpty && !tab.isLLMRunning {
                            viewModel.runTabTask(tab: tab)
                        }
                    } else if !viewModel.taskInput.isEmpty && !viewModel.isRunning {
                        viewModel.run()
                    }
                    return nil
                }

                // Cmd+.: Cancel current task
                if event.modifierFlags.contains(.command),
                   event.charactersIgnoringModifiers == "."
                {
                    if let selId = viewModel.selectedTabId,
                       let tab = viewModel.tab(for: selId),
                       tab.isBusy
                    {
                        if tab.isLLMRunning {
                            viewModel.stopTabTask(tab: tab)
                        } else if tab.isRunning {
                            viewModel.cancelScriptTab(id: tab.id)
                        }
                    } else if viewModel.isRunning || viewModel.isThinking {
                        viewModel.stop()
                    }
                    return nil
                }

                // Cmd+Shift+P: Open System Prompts
                if event.modifierFlags.contains([.command, .shift]),
                   event.charactersIgnoringModifiers?.lowercased() == "p"
                {
                    SystemPromptWindow.shared.show()
                    return nil
                }

                // Cmd+Shift+M: Toggle Messages Monitor
                if event.modifierFlags.contains([.command, .shift]),
                   event.charactersIgnoringModifiers?.lowercased() == "m"
                {
                    viewModel.messagesMonitorEnabled.toggle()
                    announceForAccessibility(viewModel.messagesMonitorEnabled ? "Messages Monitor on" : "Messages Monitor off")
                    return nil
                }

                // Cmd+B: Toggle entire LLM Output overlay visibility
                if event.modifierFlags.contains(.command),
                   !event.modifierFlags.contains(.shift),
                   event.charactersIgnoringModifiers == "b"
                {
                    withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        if let selId = viewModel.selectedTabId,
                           let tab = viewModel.tab(for: selId)
                        {
                            tab.thinkingDismissed.toggle()
                            announceForAccessibility(tab.thinkingDismissed ? "LLM Output hidden" : "LLM Output shown")
                        } else {
                            viewModel.thinkingDismissed.toggle()
                            announceForAccessibility(viewModel.thinkingDismissed ? "LLM Output hidden" : "LLM Output shown")
                        }
                    }
                    return nil
                }

                // Cmd+D: Toggle both LLM chevrons on current tab
                if event.modifierFlags.contains(.command),
                   !event.modifierFlags.contains(.shift),
                   event.charactersIgnoringModifiers == "d"
                {
                    withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeInOut(duration: 0.25)) {
                        if let selId = viewModel.selectedTabId,
                           let tab = viewModel.tab(for: selId)
                        {
                            let expand = !tab.thinkingExpanded
                            tab.thinkingExpanded = expand
                            tab.thinkingOutputExpanded = expand
                        } else {
                            let expand = !viewModel.thinkingExpanded
                            viewModel.thinkingExpanded = expand
                            viewModel.thinkingOutputExpanded = expand
                        }
                    }
                    return nil
                }

                // Cmd+L: Clear log
                if event.modifierFlags.contains(.command),
                   !event.modifierFlags.contains(.shift),
                   !event.modifierFlags.contains(.option), // Cmd+Option+L = Go to Activity Log
                   event.charactersIgnoringModifiers == "l"
                {
                    viewModel.clearSelectedLog()
                    return nil
                }

                // Cmd+Shift+K: Clear all
                if event.modifierFlags.contains([.command, .shift]),
                   event.charactersIgnoringModifiers == "k"
                {
                    viewModel.clearAll()
                    return nil
                }

                // Cmd+Shift+L: Clear LLM output
                if event.modifierFlags.contains([.command, .shift]),
                   event.charactersIgnoringModifiers == "l"
                {
                    viewModel.rawLLMOutput = ""
                    if let selId = viewModel.selectedTabId, let tab = viewModel.tab(for: selId) {
                        tab.rawLLMOutput = ""
                    }
                    announceForAccessibility("LLM output cleared")
                    return nil
                }

                // Cmd+Shift+H: Clear prompt history
                if event.modifierFlags.contains([.command, .shift]),
                   event.charactersIgnoringModifiers == "h"
                {
                    viewModel.promptHistory.removeAll()
                    UserDefaults.standard.removeObject(forKey: "agentPromptHistory")
                    if let selId = viewModel.selectedTabId, let tab = viewModel.tab(for: selId) {
                        tab.promptHistory.removeAll()
                    }
                    announceForAccessibility("Prompt history cleared")
                    return nil
                }

                // Cmd+Shift+J: Clear task history
                if event.modifierFlags.contains([.command, .shift]),
                   event.charactersIgnoringModifiers == "j"
                {
                    viewModel.history.clearAll()
                    announceForAccessibility("Task history cleared")
                    return nil
                }

                // Cmd+Shift+U: Clear tokens
                if event.modifierFlags.contains([.command, .shift]),
                   event.charactersIgnoringModifiers == "u"
                {
                    viewModel.taskInputTokens = 0; viewModel.taskOutputTokens = 0
                    viewModel.sessionInputTokens = 0; viewModel.sessionOutputTokens = 0
                    announceForAccessibility("Token counts cleared")
                    return nil
                }

                // Cmd+1-9: Switch between tabs
                if event.modifierFlags.contains(.command),
                   let char = event.charactersIgnoringModifiers,
                   let number = Int(char),
                   number >= 1, number <= 9
                {
                    selectTab(viewModel: viewModel, number: number)
                    return nil
                }

                // Cmd+Shift+]: Next tab
                if event.modifierFlags.contains(.command),
                   event.keyCode == 124
                { // Right arrow
                    nextTab(viewModel: viewModel)
                    return nil
                }

                // Cmd+Shift+[: Previous tab
                if event.modifierFlags.contains(.command),
                   event.keyCode == 123
                { // Left arrow
                    previousTab(viewModel: viewModel)
                    return nil
                }

                // Escape key to cancel active context (tab or main)
                if event.keyCode == 53 {
                    if let selId = viewModel.selectedTabId,
                       let tab = viewModel.tab(for: selId),
                       tab.isBusy
                    {
                        if tab.isLLMRunning {
                            viewModel.stopTabTask(tab: tab)
                        } else if tab.isRunning {
                            viewModel.cancelScriptTab(id: tab.id)
                        }
                        return nil
                    } else if viewModel.isRunning || viewModel.isThinking {
                        viewModel.stop()
                        return nil
                    }
                }

                // Up/Down arrow for prompt history (per-tab or main) Only navigate history for short, single-line
                // input; let arrows move the cursor in longer/multi-line text. Always allow history navigation when already browsing history.
                // Skip while the activity log has focus so arrows move its caret (VoiceOver / keyboard reading).
                if event.keyCode == 126 || event.keyCode == 125,
                   !(NSApp.keyWindow?.firstResponder is ArrowCursorTextView)
                {
                    let text: String
                    let browsingHistory: Bool
                    if let tabId = viewModel.selectedTabId,
                       let tab = viewModel.tab(for: tabId)
                    {
                        text = tab.taskInput
                        browsingHistory = tab.historyIndex != -1
                    } else {
                        text = viewModel.taskInput
                        browsingHistory = viewModel.historyIndex != -1
                    }
                    let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
                    let textWidth = (text as NSString).size(withAttributes: [.font: font]).width
                    let isSingleLine = !text.contains("\n") && textWidth <= viewModel.inputFieldWidth
                    if isSingleLine || browsingHistory {
                        let direction = event.keyCode == 126 ? -1 : 1
                        if let tabId = viewModel.selectedTabId,
                           let tab = viewModel.tab(for: tabId)
                        {
                            tab.navigateHistory(direction: direction)
                        } else {
                            viewModel.navigatePromptHistory(direction: direction)
                        }
                        return nil
                    }
                    return event // Let TextField handle cursor movement
                }

                return event
            }
        }
        .onDisappear {
            if let monitor = keyMonitor {
                NSEvent.removeMonitor(monitor)
                keyMonitor = nil
            }
            menuObservers.forEach(NotificationCenter.default.removeObserver)
            menuObservers = []
        }
    }

    // MARK: - Menu Command Observers

    private static let menuNotifications: [Notification.Name] = [
        .menuToggleChevrons, .menuToggleOverlay, .menuRunTask, .menuCancelTask,
        .menuFind, .menuNewTab, .menuCloseTab, .menuNextTab, .menuPrevTab,
        .menuClearAll, .menuClearLog, .menuClearLLM, .menuClearHistory,
        .menuClearTasks, .menuClearTokens, .menuToggleMessagesMonitor,
        .menuFocusLog, .menuFocusTaskField, .menuSwitchModel
    ]

    func setupMenuObservers() {
        guard menuObservers.isEmpty else { return }
        menuObservers = Self.menuNotifications.map { name in
            let menuName = name
            return NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { [self] in handleMenuCommand(menuName) }
            }
        }
    }

    /// Show the ask_user NSAlert and pass the result back through the view model's
    /// continuation. Driven by `.onChange(of: viewModel.pendingQuestion)` — no
    /// NotificationCenter, no polling.
    func showAskUserDialog(question: String) {
        guard !question.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Agent Question"
        alert.informativeText = question
        alert.alertStyle = .informational
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        input.placeholderString = "Your answer"
        input.setAccessibilityLabel("Your answer")
        alert.accessoryView = input
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Skip")
        // Start keyboard/VoiceOver focus in the answer field, not the Send button
        alert.window.initialFirstResponder = input
        let response = alert.runModal()
        let answer: String = response == .alertFirstButtonReturn
            ? (input.stringValue.isEmpty ? "(no answer)" : input.stringValue)
            : "(skipped)"
        viewModel.provideAnswer(answer)
    }

    func handleMenuCommand(_ name: Notification.Name) {
        switch name {
        case .menuToggleChevrons:
            withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeInOut(duration: 0.25)) {
                if let selId = viewModel.selectedTabId, let tab = viewModel.tab(for: selId) {
                    let expand = !tab.thinkingExpanded
                    tab.thinkingExpanded = expand; tab.thinkingOutputExpanded = expand
                } else {
                    let expand = !viewModel.thinkingExpanded
                    viewModel.thinkingExpanded = expand; viewModel.thinkingOutputExpanded = expand
                }
            }
        case .menuToggleOverlay:
            withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeInOut(duration: 0.2)) {
                if let selId = viewModel.selectedTabId, let tab = viewModel.tab(for: selId) {
                    tab.thinkingDismissed.toggle()
                    announceForAccessibility(tab.thinkingDismissed ? "LLM Output hidden" : "LLM Output shown")
                } else {
                    viewModel.thinkingDismissed.toggle()
                    announceForAccessibility(viewModel.thinkingDismissed ? "LLM Output hidden" : "LLM Output shown")
                }
            }
        case .menuRunTask:
            if let selId = viewModel.selectedTabId, let tab = viewModel.tab(for: selId) {
                if !tab.taskInput.isEmpty && !tab.isLLMRunning { viewModel.runTabTask(tab: tab) }
            } else if !viewModel.taskInput.isEmpty && !viewModel.isRunning { viewModel.run() }
        case .menuCancelTask:
            if let selId = viewModel.selectedTabId, let tab = viewModel.tab(for: selId), tab.isBusy {
                if tab.isLLMRunning { viewModel.stopTabTask(tab: tab) }
                else if tab.isRunning { viewModel.cancelScriptTab(id: tab.id) }
            } else if viewModel.isRunning { viewModel.stop() }
        case .menuFind:
            showSearch.toggle()
            if showSearch { isSearchFieldFocused = true } else { searchText = "" }
        case .menuNewTab: showNewTabSheet = true
        case .menuSwitchModel: showSwitchModelSheet = true
        case .menuCloseTab:
            if let selId = viewModel.selectedTabId { viewModel.closeScriptTab(id: selId) }
        case .menuNextTab: nextTab(viewModel: viewModel)
        case .menuPrevTab: previousTab(viewModel: viewModel)
        case .menuClearAll: viewModel.clearAll()
        case .menuClearLog: viewModel.clearSelectedLog()
        case .menuClearLLM:
            viewModel.rawLLMOutput = ""
            if let selId = viewModel.selectedTabId, let tab = viewModel.tab(for: selId) { tab.rawLLMOutput = "" }
            announceForAccessibility("LLM output cleared")
        case .menuClearHistory:
            viewModel.promptHistory.removeAll()
            UserDefaults.standard.removeObject(forKey: "agentPromptHistory")
            if let selId = viewModel.selectedTabId, let tab = viewModel.tab(for: selId) { tab.promptHistory.removeAll() }
            announceForAccessibility("Prompt history cleared")
        case .menuClearTasks:
            viewModel.history.clearAll()
            announceForAccessibility("Task history cleared")
        case .menuClearTokens:
            viewModel.taskInputTokens = 0; viewModel.taskOutputTokens = 0
            viewModel.sessionInputTokens = 0; viewModel.sessionOutputTokens = 0
            announceForAccessibility("Token counts cleared")
        case .menuToggleMessagesMonitor:
            viewModel.messagesMonitorEnabled.toggle()
            announceForAccessibility(viewModel.messagesMonitorEnabled ? "Messages Monitor on" : "Messages Monitor off")
        case .menuFocusLog: focusActivityLog()
        case .menuFocusTaskField: isTaskFieldFocused = true
        default: break
        }
    }

    /// Move keyboard / VoiceOver focus into the visible activity log, caret at the end
    /// so VoiceOver can read the newest output line by line from there.
    private func focusActivityLog() {
        // No key/main window when the app isn't active (e.g. menu pressed via VoiceOver or
        // another assistive app) — fall back to the visible window that holds the log.
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow
                ?? NSApp.windows.first(where: { $0.isVisible && $0.contentView.flatMap(Self.visibleActivityLog) != nil }),
              let root = window.contentView,
              let log = Self.visibleActivityLog(in: root) else { return }
        window.makeFirstResponder(log)
        log.setSelectedRange(NSRange(location: (log.string as NSString).length, length: 0))
        log.scrollToEndOfDocument(nil)
    }

    private static func visibleActivityLog(in view: NSView) -> ArrowCursorTextView? {
        if let log = view as? ArrowCursorTextView, !log.isHiddenOrHasHiddenAncestor, log.window != nil {
            return log
        }
        for sub in view.subviews {
            if let found = visibleActivityLog(in: sub) { return found }
        }
        return nil
    }

    private func nextMatch() {
        guard totalMatches > 0 else { return }
        currentMatchIndex = (currentMatchIndex + 1) % totalMatches
    }

    private func previousMatch() {
        guard totalMatches > 0 else { return }
        currentMatchIndex = (currentMatchIndex - 1 + totalMatches) % totalMatches
    }

    private static let tabColors: [Color] = [
        .orange, .purple, .pink, .cyan, .mint, .indigo, .teal, .yellow
    ]

    /// Assign a consistent color per tab based on its index. Main tab uses .red.
    static func tabColor(for tabId: UUID, in tabs: [ScriptTab]) -> Color {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }) else { return .orange }
        return tabColors[idx % tabColors.count]
    }

    private var activityLog: some View {
        ActivityLogView(
            text: viewModel.selectedTab?.activityLog ?? viewModel.activityLog,
            tabID: viewModel.selectedTabId,
            isActive: viewModel.selectedTab?.isBusy ?? viewModel.isRunning,
            textProvider: { [weak viewModel] in
                guard let vm = viewModel else { return "" }
                return vm.selectedTab?.activityLog ?? vm.activityLog
            },
            searchText: searchText,
            caseSensitive: caseSensitive,
            currentMatchIndex: currentMatchIndex,
            onMatchCount: { count in
                DispatchQueue.main.async {
                    totalMatches = count
                    if currentMatchIndex >= count { currentMatchIndex = max(0, count - 1) }
                }
            }
        )
    }

    @ViewBuilder
    private var thinkingIndicator: some View {
        if let selId = viewModel.selectedTabId,
           let tab = viewModel.tab(for: selId)
        {
            if !tab.thinkingDismissed {
                ThinkingIndicatorView(viewModel: viewModel, tab: tab)
            }
        } else if viewModel.showThinkingIndicator && !isActiveDismissed {
            ThinkingIndicatorView(viewModel: viewModel)
        }
    }

    /// Whether the active context's thinking indicator has been dismissed.
    private var isActiveDismissed: Bool {
        if let selId = viewModel.selectedTabId,
           let tab = viewModel.tab(for: selId)
        {
            return tab.thinkingDismissed
        }
        return viewModel.thinkingDismissed
    }

    /// Whether the active context (selected tab or main) is in thinking state.
    private var isActiveThinking: Bool {
        if let selId = viewModel.selectedTabId,
           let tab = viewModel.tab(for: selId)
        {
            return tab.isLLMThinking
        }
        return viewModel.isThinking
    }

    /// Whether the active context is doing anything — thinking, running, or executing.
    private var isActiveRunning: Bool {
        if let selId = viewModel.selectedTabId,
           let tab = viewModel.tab(for: selId)
        {
            return tab.isLLMRunning || tab.isLLMThinking || tab.isRunning
        }
        return viewModel.isRunning || viewModel.isThinking
    }

    /// The prompt of the currently running task (main or selected tab).
    private var activeTaskPrompt: String? {
        Self.bannerPrompt(selectedTab: viewModel.selectedTabId.flatMap { viewModel.tab(for: $0) },
                          mainIsRunning: viewModel.isRunning, mainPrompt: viewModel.currentTaskPrompt)
    }

    /// The Apple AI annotation for the currently running task.
    private var activeAppleAIPrompt: String? {
        Self.bannerAppleAIPrompt(selectedTab: viewModel.selectedTabId.flatMap { viewModel.tab(for: $0) },
                                 mainPrompt: viewModel.currentAppleAIPrompt)
    }

    /// Banner prompt for the visible tab. A selected tab shows ONLY its own task —
    /// never another tab's; `selectedTab == nil` means the main tab is selected.
    static func bannerPrompt(selectedTab tab: ScriptTab?, mainIsRunning: Bool, mainPrompt: String) -> String? {
        if let tab {
            if tab.isLLMRunning { return tab.currentTaskPrompt }
            if tab.isRunning { return "Running: \(tab.scriptName)" }
            return nil
        }
        return mainIsRunning ? mainPrompt : nil
    }

    /// Apple AI annotation for the visible tab — never another tab's.
    static func bannerAppleAIPrompt(selectedTab tab: ScriptTab?, mainPrompt: String) -> String? {
        let p = tab?.currentAppleAIPrompt ?? mainPrompt
        return p.isEmpty ? nil : p
    }

    /// Color for the currently selected tab.
    private var currentTabColor: Color {
        guard let selectedId = viewModel.selectedTabId else { return .red }
        if let tab = viewModel.tab(for: selectedId) {
            return tab.isMainTab ? .blue : Self.tabColor(for: selectedId, in: viewModel.scriptTabs)
        }
        return .red
    }
}


