import SwiftUI
import AppKit

/// NSTextField subclass that notifies on focus and blocks system path autocomplete.
private class FocusAwareTextField: NSTextField {
    var onBlur: (() -> Void)?
    var onClick: (() -> Void)?
    /// Refuse focus until the user has clicked at least once
    private var hasBeenClicked = false

    override func becomeFirstResponder() -> Bool {
        // VoiceOver / Full Keyboard Access users can't click first — always allow focus for them.
        let assistive = NSWorkspace.shared.isVoiceOverEnabled
            || NSApp.isFullKeyboardAccessEnabled
        guard hasBeenClicked || assistive else { return false }
        return super.becomeFirstResponder()
    }

    override func mouseDown(with event: NSEvent) {
        if !hasBeenClicked { hasBeenClicked = true }
        super.mouseDown(with: event)
        onClick?()
    }

    override func complete(_ sender: Any?) {}

    override var isAutomaticTextCompletionEnabled: Bool {
        get { false }
        set { }
    }
}

/// NSTextField wrapper that disables macOS system file path autocomplete.
private struct PathTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var onSubmit: () -> Void
    var onFocusChange: (Bool) -> Void
    var onBeginEditing: () -> Void = {}

    func makeNSView(context: Context) -> FocusAwareTextField {
        // Kill system text completion app-wide (SwiftUI TextFields are unaffected)
        UserDefaults.standard.set(false, forKey: "NSUseSpellCheckerForCompletions")
        let tf = FocusAwareTextField()
        tf.placeholderString = placeholder
        tf.setAccessibilityLabel("Project folder")
        tf.isAutomaticTextCompletionEnabled = false
        tf.contentType = .none
        tf.isBordered = false
        tf.drawsBackground = false
        tf.font = .systemFont(ofSize: NSFont.systemFontSize)
        tf.focusRingType = .none
        tf.lineBreakMode = .byTruncatingTail
        tf.cell?.isScrollable = true
        tf.delegate = context.coordinator
        tf.onClick = { onFocusChange(true) }
        tf.onBlur = { onFocusChange(false) }
        return tf
    }

    func updateNSView(_ tf: FocusAwareTextField, context: Context) {
        context.coordinator.parent = self
        tf.onClick = { onFocusChange(true) }
        tf.onBlur = { onFocusChange(false) }
        if tf.stringValue != text {
            tf.stringValue = text
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PathTextField
        init(_ parent: PathTextField) { self.parent = parent }

        func controlTextDidBeginEditing(_ obj: Notification) {
            parent.onBeginEditing()
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let tf = obj.object as? NSTextField else { return }
            parent.text = tf.stringValue
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onSubmit()
            parent.onFocusChange(false)
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            completions words: [String],
            forPartialWordRange charRange: NSRange,
            indexOfSelectedItem index: UnsafeMutablePointer<Int>
        ) -> [String]
        {
            index.pointee = -1
            return []
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                // Resign first responder to dismiss
                control.window?.makeFirstResponder(nil)
                return true
            }
            // Block system completion (F5, Escape completion)
            if commandSelector == #selector(NSResponder.complete(_:)) {
                return true
            }
            return false
        }
    }
}

/// A text field with a dropdown of recent project folders
struct ProjectFolderField: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var captionStyle: HierarchicalShapeStyle { contrast == .increased ? .primary : .secondary }
    @Binding var projectFolder: String
    var onFolderSelected: (() -> Void)? = nil

    @State private var showTree = false
    @State private var showRecentFolders = false
    @State private var isFieldFocused = false
    @State private var canRestoreRecent = RecentFoldersService.shared.canRestore
    /// Folder value when the user started typing — set only after an actual edit, so Return/blur announces real changes once.
    @State private var folderBeforeEdit: String?

    private var recentFolders: [String] {
        RecentFoldersService.shared.recentFolders
    }

    private func selectFolder(_ path: String) {
        projectFolder = path
        RecentFoldersService.shared.addFolder(path)
        onFolderSelected?()
        announceFolder()
    }

    /// VoiceOver: the folder buttons change the project silently — speak the result.
    private func announceFolder() {
        announceForAccessibility(
            projectFolder.isEmpty
                ? "Project folder cleared"
                : "Project folder \((projectFolder as NSString).lastPathComponent)"
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { showTree.toggle() } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "folder")
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .frame(width: 36)
                }
                .buttonStyle(.bordered)
                .clipShape(Capsule())
                .controlSize(.small)
                .help("Pick project folder")
                .accessibilityLabel("Pick project folder")
                .popover(isPresented: $showTree) {
                    FolderTreePopover(
                        selectedFolder: projectFolder,
                        onSelect: selectFolder
                    )
                }

                Button {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = false
                    panel.message = "Select a project folder"
                    if !projectFolder.isEmpty {
                        panel.directoryURL = URL(fileURLWithPath: Self.resolveToFolder(projectFolder))
                    }
                    if panel.runModal() == .OK, let url = panel.url {
                        projectFolder = Self.resolveToFolder(url.path)
                        RecentFoldersService.shared.addFolder(projectFolder)
                        onFolderSelected?()
                        announceFolder()
                    }
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .frame(width: 36)
                }
                .buttonStyle(.bordered)
                .clipShape(Capsule())
                .controlSize(.small)
                .help("Browse for folder")
                .accessibilityLabel("Browse for folder")

                Button {
                    projectFolder = FileManager.default.homeDirectoryForCurrentUser.path
                    RecentFoldersService.shared.addFolder(projectFolder)
                    onFolderSelected?()
                    announceFolder()
                } label: {
                    Image(systemName: "house")
                        .frame(width: 18)
                }
                .buttonStyle(.bordered)
                .clipShape(Capsule())
                .controlSize(.small)
                .help("Home folder")
                .accessibilityLabel("Home folder")

                Button {
                    projectFolder = ""
                    onFolderSelected?()
                    announceFolder()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(captionStyle)
                        .frame(width: 18)
                }
                .buttonStyle(.bordered)
                .clipShape(Capsule())
                .controlSize(.small)
                .help("Clear project folder")
                .accessibilityLabel("Clear project folder")

                Button {
                    RecentFoldersService.shared.clearAll()
                    showRecentFolders = false
                    canRestoreRecent = RecentFoldersService.shared.canRestore
                    announceForAccessibility("Recent folders cleared")
                } label: {
                    Image(systemName: "clock.badge.xmark")
                        .frame(width: 18)
                }
                .buttonStyle(.bordered)
                .clipShape(Capsule())
                .controlSize(.small)
                .disabled(recentFolders.isEmpty)
                .help("Clear recent folders")
                .accessibilityLabel("Clear recent folders")

                Button {
                    RecentFoldersService.shared.restore()
                    canRestoreRecent = RecentFoldersService.shared.canRestore
                    announceForAccessibility("Recent folders restored")
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .frame(width: 18)
                }
                .buttonStyle(.bordered)
                .clipShape(Capsule())
                .controlSize(.small)
                .disabled(!canRestoreRecent)
                .help("Restore recent folders")
                .accessibilityLabel("Restore recent folders")

                PathTextField(
                    text: $projectFolder,
                    placeholder: "Project folder...",
                    onSubmit: {
                        if !projectFolder.isEmpty {
                            projectFolder = Self.resolveToFolder(projectFolder)
                            RecentFoldersService.shared.addFolder(projectFolder)
                        }
                        showRecentFolders = false
                        onFolderSelected?()
                        if let before = folderBeforeEdit {
                            folderBeforeEdit = nil
                            if projectFolder != before { announceFolder() }
                        }
                    },
                    onFocusChange: { clicked in
                        if clicked {
                            isFieldFocused = true
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                if recentFolders.isEmpty {
                                    showRecentFolders = false
                                } else {
                                    showRecentFolders.toggle()
                                }
                            }
                        } else {
                            isFieldFocused = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                if !isFieldFocused {
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { showRecentFolders = false }
                                }
                            }
                        }
                    },
                    onBeginEditing: { folderBeforeEdit = projectFolder }
                )
                .padding(.leading, 10)
                .padding(.trailing, 5)
                .padding(.vertical, 3)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.gray.opacity(0.4), lineWidth: 1))

            }

            // Recent folders dropdown (shows when text field is focused)
            if showRecentFolders && !recentFolders.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(recentFolders, id: \.self) { folder in
                            Button {
                                projectFolder = folder
                                RecentFoldersService.shared.addFolder(folder)
                                showRecentFolders = false
                                onFolderSelected?()
                                announceFolder()
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "folder.fill")
                                        .font(.caption)
                                        .foregroundStyle(.blue)
                                        .frame(width: 16)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text((folder as NSString).lastPathComponent)
                                            .font(.system(size: 11, weight: .medium))
                                            .lineLimit(1)

                                        Text(folder)
                                            .font(.system(size: 9))
                                            .foregroundStyle(captionStyle)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Recent folder \((folder as NSString).lastPathComponent)")
                            .accessibilityValue(folder)
                            .accessibilityAddTraits(folder == projectFolder ? [.isButton, .isSelected] : .isButton)
                            .background(folder == projectFolder ? Color.accentColor.opacity(0.15) : Color.clear)
                            .cornerRadius(4)
                        }
                    }
                    .padding(4)
                }
                .frame(maxHeight: min(CGFloat(recentFolders.count) * 44, 200))
                .background(Color(nsColor: .windowBackgroundColor))
                .cornerRadius(6)
                .shadow(radius: 2)
                .padding(.top, 4)
                .padding(.horizontal, 12)
            }

        } // VStack
        .onAppear {
            if !projectFolder.isEmpty {
                RecentFoldersService.shared.addFolder(projectFolder)
            }
        }
    }

    /// If the path points to a file (not a directory), return its parent folder.
    /// .app bundles are treated as files — returns their containing folder.
    static func resolveToFolder(_ path: String) -> String {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        if exists && !isDir.boolValue {
            return (path as NSString).deletingLastPathComponent
        }
        // .app bundles report as directories but are packages — use parent
        if path.hasSuffix(".app") {
            return (path as NSString).deletingLastPathComponent
        }
        return path
    }
}

// MARK: - Tree Popover

/// Popover with expandable directory tree from Home.
private struct FolderTreePopover: View {
    let selectedFolder: String
    let onSelect: (String) -> Void
    @State private var highlighted: String = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Select Folder")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "checkmark")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .clipShape(Capsule())
                .help("Done")
                .accessibilityLabel("Done")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    let home = FileManager.default.homeDirectoryForCurrentUser.path
                    FolderTreeRow(
                        path: home,
                        name: "Home",
                        depth: 0,
                        selectedFolder: highlighted.isEmpty ? selectedFolder : highlighted,
                        onSelect: { path in
                            highlighted = path
                            onSelect(path)
                        },
                        onDone: { dismiss() },
                        startExpanded: true
                    )
                }
                .padding(6)
            }
        }
        .frame(width: 420, height: 600)
        .onAppear { highlighted = selectedFolder }
    }
}

/// A single row in the folder tree. Loads children lazily on expand.
private struct FolderTreeRow: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var captionStyle: HierarchicalShapeStyle { contrast == .increased ? .primary : .secondary }
    let path: String
    let name: String
    let depth: Int
    let selectedFolder: String
    let onSelect: (String) -> Void
    var onDone: (() -> Void)?

    @State private var isExpanded: Bool
    @State private var children: [String]?

    init(
        path: String,
        name: String,
        depth: Int,
        selectedFolder: String,
        onSelect: @escaping (String) -> Void,
        onDone: (() -> Void)? = nil,
        startExpanded: Bool = false
    ) {
        self.path = path
        self.name = name
        self.depth = depth
        self.selectedFolder = selectedFolder
        self.onSelect = onSelect
        self.onDone = onDone
        // Auto-expand if this folder is an ancestor of the selected folder
        let shouldExpand = startExpanded || (!selectedFolder.isEmpty && selectedFolder.hasPrefix(path + "/"))
        self._isExpanded = State(initialValue: shouldExpand)
        if shouldExpand {
            self._children = State(initialValue: Self.loadChildrenStatic(path))
        }
    }

    private static func loadChildrenStatic(_ path: String) -> [String] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: path) else { return [] }
        return items
            .filter { !$0.hasPrefix(".") && !$0.hasSuffix(".app") }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .compactMap { name -> String? in
                let full = (path as NSString).appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else { return nil }
                return full
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                // Indent
                Spacer().frame(width: CGFloat(depth) * 16)

                // Disclosure arrow
                Button {
                    if children == nil {
                        children = loadChildren()
                    }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(captionStyle)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "Collapse \(name)" : "Expand \(name)")

                // Folder icon + name: single click selects, double click toggles expand
                HStack(spacing: 4) {
                    Image(systemName: path == selectedFolder ? "folder.fill" : "folder")
                        .foregroundStyle(path == selectedFolder ? .green : .blue)
                        .frame(width: 16)
                    Text(name)
                        .lineLimit(1)
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    onSelect(path)
                    onDone?()
                }
                .onTapGesture(count: 1) {
                    onSelect(path)
                }
                // Tap gestures are invisible to VoiceOver — expose the row as a button.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Folder \(name)")
                .accessibilityAddTraits(path == selectedFolder ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { onSelect(path) }
                .accessibilityAction(named: "Select and close") {
                    onSelect(path)
                    onDone?()
                }
                // Full Keyboard Access: Tab to the row, Space selects, Return selects and closes
                .focusable()
                .onKeyPress(.space) {
                    onSelect(path)
                    return .handled
                }
                .onKeyPress(.return) {
                    onSelect(path)
                    onDone?()
                    return .handled
                }
            }
            .padding(.vertical, 2)
            .padding(.horizontal, 4)
            .background(path == selectedFolder ? Color.accentColor.opacity(0.15) : Color.clear)
            .cornerRadius(4)

            // Children (only rendered when expanded)
            if isExpanded, let children {
                ForEach(children, id: \.self) { child in
                    FolderTreeRow(
                        path: child,
                        name: (child as NSString).lastPathComponent,
                        depth: depth + 1,
                        selectedFolder: selectedFolder,
                        onSelect: onSelect,
                        onDone: onDone
                    )
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
            }
        }
    }

    private func loadChildren() -> [String] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: path) else { return [] }
        return items
            .filter { !$0.hasPrefix(".") && !$0.hasSuffix(".app") }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .compactMap { name -> String? in
                let full = (path as NSString).appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else { return nil }
                return full
            }
    }
}
