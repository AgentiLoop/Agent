import Testing
import Foundation
@testable import Agent_

/// Regression tests for tab isolation: shared tool handlers work on the folder
/// of the tab whose task issued the call (never the main tab's, never the tab
/// the user is viewing), new tabs don't inherit an Auto-Pilot worktree, and a
/// shell command's streamed output reaches only its own caller.
@Suite("Tab project-folder isolation", .serialized)
@MainActor
struct TabFolderIsolationTests {

    private static let mainFolder = NSTemporaryDirectory() + "agent-isolation-main"
    private static let folderA = NSTemporaryDirectory() + "agent-isolation-a"
    private static let folderB = NSTemporaryDirectory() + "agent-isolation-b"

    /// Script tab (no LLM config, so selecting it never touches the provider).
    private func tab(folder: String) -> ScriptTab {
        let tab = ScriptTab(scriptName: "isolation")
        tab.isRunning = false
        tab.projectFolder = folder
        return tab
    }

    /// A view model whose main folder is `mainFolder`. `projectFolder` persists
    /// to UserDefaults, so the saved value is put back by `restore`.
    private func viewModel() -> (vm: AgentViewModel, restore: () -> Void) {
        let vm = AgentViewModel()
        let saved = vm.projectFolder
        vm.projectFolder = Self.mainFolder
        return (vm, { vm.projectFolder = saved })
    }

    // MARK: - taskProjectFolder

    @Test("main task resolves the main folder")
    func mainTaskUsesMainFolder() {
        let (vm, restore) = viewModel()
        defer { restore() }
        #expect(vm.taskProjectFolder == Self.mainFolder)
    }

    @Test("tab task resolves its own folder, not the main one")
    func tabTaskUsesOwnFolder() {
        let (vm, restore) = viewModel()
        defer { restore() }
        let a = tab(folder: Self.folderA)
        let resolved = TabLogRouter.$current.withValue(a) { vm.taskProjectFolder }
        #expect(resolved == Self.folderA)
    }

    @Test("tab without a folder stays unset and executes from home")
    func folderlessTabStaysIndependent() {
        let (vm, restore) = viewModel()
        defer { restore() }
        let a = tab(folder: "")
        let resolved = TabLogRouter.$current.withValue(a) { vm.taskProjectFolder }
        #expect(resolved.isEmpty)
        #expect(AgentViewModel.resolvedWorkingDirectory(resolved) == NSHomeDirectory())
        vm.projectFolder = Self.folderB
        #expect(TabLogRouter.$current.withValue(a) { vm.taskProjectFolder }.isEmpty)
        #expect(vm.handleProjectFolder(tab: a, input: ["action": "get"]) == "No project folder set.")
    }

    @Test("clearing and changing one tab leaves the other tab and main unchanged")
    func folderChangesStayWithTheirTab() {
        let (vm, restore) = viewModel()
        defer { restore() }
        let a = tab(folder: Self.folderA)
        let b = tab(folder: Self.folderB)
        _ = vm.handleProjectFolder(tab: a, input: ["action": "none"])
        #expect(a.projectFolder.isEmpty)
        #expect(b.projectFolder == Self.folderB)
        #expect(vm.projectFolder == Self.mainFolder)
        #expect(vm.handleProjectFolder(tab: a, input: ["action": "cd", "path": "."]) == "Project folder: ~")
        _ = vm.handleProjectFolder(tab: a, input: ["action": "set", "path": "."])
        #expect(URL(fileURLWithPath: a.projectFolder).standardizedFileURL.path == NSHomeDirectory())
        #expect(b.projectFolder == Self.folderB)
        #expect(vm.projectFolder == Self.mainFolder)
    }

    @Test("a new tab from an unset parent uses home, not the main project")
    func newTabFromFolderlessParent() {
        let (vm, restore) = viewModel()
        let b = tab(folder: "")
        let savedSelection = vm.selectedTabId
        vm.scriptTabs.append(b)
        vm.selectedTabId = b.id
        defer {
            vm.selectedTabId = savedSelection
            vm.scriptTabs.removeAll { $0.id == b.id }
            restore()
        }
        #expect(vm.inheritedProjectFolder() == NSHomeDirectory())
    }

    // MARK: - project_folder tool routing

    @Test("a tab task's project_folder call answers for that tab, not the selected tab")
    func projectFolderToolFollowsIssuingTab() async {
        let (vm, restore) = viewModel()
        let a = tab(folder: Self.folderA)
        let b = tab(folder: Self.folderB)
        vm.scriptTabs.append(b)
        vm.selectedTabId = b.id
        defer {
            vm.selectedTabId = nil
            vm.scriptTabs.removeAll { $0.id == b.id }
            restore()
        }
        let output = await TabLogRouter.$current.withValue(a) {
            await vm.handleConversationNativeTool(name: "project_folder", input: ["action": "get"]) ?? ""
        }
        #expect(output.contains("agent-isolation-a"))
        #expect(!output.contains("agent-isolation-b"))
    }

    @Test("the main task's project_folder call answers for main while another tab is selected")
    func projectFolderToolFollowsMainTask() async {
        let (vm, restore) = viewModel()
        let b = tab(folder: Self.folderB)
        vm.scriptTabs.append(b)
        vm.selectedTabId = b.id
        defer {
            vm.selectedTabId = nil
            vm.scriptTabs.removeAll { $0.id == b.id }
            restore()
        }
        let output = await vm.handleConversationNativeTool(name: "project_folder", input: ["action": "get"]) ?? ""
        #expect(output.contains("agent-isolation-main"))
        #expect(!output.contains("agent-isolation-b"))
    }

    // MARK: - New-tab folder inheritance

    @Test("a new tab inherits the selected tab's folder")
    func newTabInheritsSelectedTabFolder() {
        let (vm, restore) = viewModel()
        let b = tab(folder: Self.folderB)
        vm.scriptTabs.append(b)
        vm.selectedTabId = b.id
        defer {
            vm.selectedTabId = nil
            vm.scriptTabs.removeAll { $0.id == b.id }
            restore()
        }
        #expect(vm.inheritedProjectFolder() == Self.folderB)
    }

    @Test("a new tab never inherits the selected tab's Auto-Pilot worktree")
    func newTabSkipsTabWorktree() {
        let (vm, restore) = viewModel()
        let b = tab(folder: Self.folderB + "/.agent/worktrees/autopilot-b")
        var session = AutoPilotSession(goal: "goal")
        session.worktree = b.projectFolder
        session.originalFolder = Self.folderB
        b.autoPilot = session
        vm.scriptTabs.append(b)
        vm.selectedTabId = b.id
        defer {
            vm.selectedTabId = nil
            vm.scriptTabs.removeAll { $0.id == b.id }
            restore()
        }
        #expect(vm.inheritedProjectFolder() == Self.folderB)
    }

    @Test("a new tab never inherits the main tab's Auto-Pilot worktree")
    func newTabSkipsMainWorktree() {
        let (vm, restore) = viewModel()
        let savedSession = vm.autoPilot
        var session = AutoPilotSession(goal: "goal")
        session.worktree = Self.mainFolder + "/.agent/worktrees/autopilot-main"
        session.originalFolder = Self.mainFolder
        vm.projectFolder = session.worktree ?? ""
        vm.autoPilot = session
        defer {
            vm.autoPilot = savedSession
            restore()
        }
        #expect(vm.inheritedProjectFolder() == Self.mainFolder)
    }

    // MARK: - Shell output stream

    @MainActor
    private final class Chunks {
        var text = ""
    }

    /// Real run through the Launch Agent: two commands in flight at once each
    /// stream to their own handler. Skipped where the agent isn't registered (CI).
    @Test("concurrent shell commands stream only to their own caller")
    func shellOutputStaysWithItsCaller() async {
        let service = UserService()
        guard service.userReady else { return }
        let first = Chunks()
        let second = Chunks()
        async let a = service.execute(
            command: "echo first-only; sleep 0.4; echo first-only",
            workingDirectory: NSTemporaryDirectory(),
            onOutput: { first.text += $0 }
        )
        async let b = service.execute(
            command: "echo second-only; sleep 0.4; echo second-only",
            workingDirectory: NSTemporaryDirectory(),
            onOutput: { second.text += $0 }
        )
        let (ra, rb) = await (a, b)
        guard ra.status == 0, rb.status == 0 else { return }
        // Chunks hop to the main actor after the command returns.
        try? await Task.sleep(for: .milliseconds(300))
        #expect(first.text.contains("first-only"))
        #expect(!first.text.contains("second-only"))
        #expect(second.text.contains("second-only"))
        #expect(!second.text.contains("first-only"))
    }
}
