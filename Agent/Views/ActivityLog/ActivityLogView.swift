import SwiftUI
import AppKit
import Combine
import AgentColorSyntax
import AgentTerminalNeo

/// NSTextView with arrow cursor instead of I-beam. Selection still works.
final class ArrowCursorTextView: NSTextView {
    private var arrowTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.options.contains(.cursorUpdate) {
            removeTrackingArea(area)
        }
        if let existing = arrowTrackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        arrowTrackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(visibleRect, cursor: .arrow)
    }

    /// Light/dark switch — the coordinator re-renders with the new palette. Without this the
    /// log keeps its old colors until the next text change happens to trigger a render.
    var onAppearanceChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

/// Scroll view that keeps the bottom pinned
/// Output HUD above it grows while streaming with "Activity Log Below HUD" on). AppKit keeps
/// the clip origin fixed on resize, so without this the last lines drop out of view until
/// the next throttled snap pulls them back — the up/down jump.
final class BottomPinnedScrollView: NSScrollView {
    /// True when the log is following the bottom (the coordinator's `userIsAtBottom`).
    var shouldPinBottom: (() -> Bool)?
    /// True while a resize is being applied — the coordinator's scroll observer ignores the
    /// resulting bounds changes so a shrinking pane can't flip `userIsAtBottom` to false.
    private(set) var isResizingSubviews = false

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        let pin = frame.height != oldSize.height && (shouldPinBottom?() ?? false)
        isResizingSubviews = true
        defer { isResizingSubviews = false }
        super.resizeSubviews(withOldSize: oldSize)
        guard pin, let doc = documentView else { return }
        let bottomY = max(0, (doc.frame.height - contentView.bounds.height).rounded(.up))
        contentView.scroll(to: NSPoint(x: contentView.bounds.origin.x, y: bottomY))
        reflectScrolledClipView(contentView)
    }
}

/// Activity log text size for low-vision users — View > Bigger Text / Smaller Text / Actual Size Text.
enum ActivityLogTextSize {
    static let key = "activityLogTextSize"
    static let range: ClosedRange<CGFloat> = 9...36
    static let step: CGFloat = 2

    /// Stored size clamped to `range`; the system font size when never set.
    nonisolated static var current: CGFloat {
        let v = UserDefaults.standard.double(forKey: key)
        return v > 0 ? min(max(CGFloat(v), range.lowerBound), range.upperBound) : NSFont.systemFontSize
    }

    /// Store the new size, re-render every open log, and speak it for VoiceOver.
    @MainActor static func set(_ size: CGFloat) {
        let clamped = min(max(size, range.lowerBound), range.upperBound)
        UserDefaults.standard.set(Double(clamped), forKey: key)
        NotificationCenter.default.post(name: .activityLogTextSizeDidChange, object: nil)
        announceForAccessibility("Text size \(Int(clamped)) points")
    }
}

extension Notification.Name {
    static let activityLogTextSizeDidChange = Notification.Name("activityLogTextSizeDidChange")
}

/// / NSTextView-backed activity log — avoids SwiftUI Text layout storms. / Detects image/HTML paths and shows clickable
/// links. Optimized for streaming. / Rendering, scroll, search, markdown, and cache live on `Coordinator`, split across: / ActivityLogView+Update.swift, +Scroll, +Search, +Markdown, +MarkdownBlock, / +MarkdownInline, +Cache, +Rendering.
struct ActivityLogView: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    var tabID: UUID? // nil = main tab
    var isActive: Bool = false // true when tab/task is running — skip truncation
    var textProvider: (@MainActor () -> String)? = nil // polled for live updates
    var searchText: String = ""
    var caseSensitive: Bool = false
    var currentMatchIndex: Int = 0
    var onMatchCount: ((Int) -> Void)? = nil

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = BottomPinnedScrollView()
        scrollView.shouldPinBottom = { [weak coord = context.coordinator] in coord?.userIsAtBottom ?? false }
        let contentSize = scrollView.contentSize
        let textContainer = NSTextContainer(
            containerSize: NSSize(width: contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        )
        textContainer.widthTracksTextView = true
        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(textContainer)
        let textStorage = NSTextStorage()
        textStorage.addLayoutManager(layoutManager)
        let textView = ArrowCursorTextView(
            frame: NSRect(x: 0, y: 0, width: contentSize.width, height: contentSize.height),
            textContainer: textContainer
        )
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        scrollView.documentView = textView
        textView.isEditable = false
        textView.isSelectable = true
        // Unnamed text views read as just "text" in VoiceOver — name the log
        textView.setAccessibilityLabel("Activity log")
        scrollView.setAccessibilityLabel("Activity log")
        textView.font = .monospacedSystemFont(ofSize: ActivityLogTextSize.current, weight: .regular)
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        // Improve text rendering performance
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.isRichText = true
        textView.allowsUndo = false
        // Enable link detection and clicking
        textView.isAutomaticLinkDetectionEnabled = false
        textView.delegate = context.coordinator
        textView.onAppearanceChange = { [weak coord = context.coordinator] in coord?.scheduleRender() }
        context.coordinator.startObservingScroll(scrollView)
        context.coordinator.latestTextView = textView
        context.coordinator.latestScrollView = scrollView
        context.coordinator.textProvider = textProvider
        context.coordinator.latestTabID = tabID
        context.coordinator.startObservingLogChanges()
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coord = context.coordinator
        coord.textProvider = textProvider
        // Notifications can render newer model text before SwiftUI delivers its snapshot.
        let currentText = textProvider?() ?? text
        let len = (currentText as NSString).length
        let tabChanged = tabID != coord.latestTabID
        let textChanged = len != coord.updateNSViewLastLength || currentText != coord.latestText
        let searchChanged = searchText != coord.latestSearchText || currentMatchIndex != coord.latestMatchIndex || caseSensitive != coord
            .latestCaseSensitive
        guard tabChanged || textChanged || searchChanged else { return }

        coord.latestText = currentText
        coord.updateNSViewLastLength = len
        coord.latestTabID = tabID
        if tabChanged {
            coord.forceTabSwitch = true
            // Hide, snap at 100ms, fade in
            coord.latestTextView?.alphaValue = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak coord] in
                guard let coord, let tv = coord.latestTextView else { return }
                coord.snapToEnd(tv)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.2
                    tv.animator().alphaValue = 1
                }
            }
        }
        coord.latestSearchText = searchText
        coord.latestCaseSensitive = caseSensitive
        coord.isActive = isActive
        coord.latestMatchIndex = currentMatchIndex
        coord.latestMatchCallback = onMatchCount
        coord.scheduleRender()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor class Coordinator: NSObject, NSTextViewDelegate, @unchecked Sendable {
        let renderSubject = PassthroughSubject<Void, Never>()
        var renderCancellable: AnyCancellable?
        var lastRenderTime: CFAbsoluteTime = 0
        var pendingRenderWork: DispatchWorkItem?
        var scheduledRenderWork: DispatchWorkItem?
        var lastLength = 0
        var showingPlaceholder = true
        var lastSearch = ""
        var lastMatchIndex = -1
        /// Base log font — replaced by performRender when the View > text size changes.
        nonisolated(unsafe) var font = NSFont.monospacedSystemFont(ofSize: ActivityLogTextSize.current, weight: .regular)
        /// Latest state from updateNSView
        var latestText = ""
        var latestSearchText = ""
        var latestCaseSensitive = false
        nonisolated(unsafe) var isActive = false
        var latestMatchIndex = 0
        var latestMatchCallback: ((Int) -> Void)?
        /// Weak reference to text view for debounced search callbacks
        weak var latestTextView: NSTextView?
        weak var latestScrollView: NSScrollView?
        var latestTabID: UUID?
        /// Track the last fully rendered text for incremental updates
        var lastRenderedText = ""
        /// Track which tab we last rendered — forces full rebuild on tab switch
        var lastTabID: UUID?
        /// Set by updateNSView when tab changes — consumed by performRender
        var forceTabSwitch = false
        /// Separate length tracker for updateNSView dedup (independent of performRender's lastLength)
        var updateNSViewLastLength = 0
        /// Start of the table block currently being streamed — text (UTF-16) offset and matching
        /// NSTextStorage offset. Lets a growing table be re-rendered from its first row instead of
        /// rebuilding the entire log. nil when the tail isn't a table.
        var tableAnchorText: Int?
        var tableAnchorStorage: Int?

        // MARK: - Async full-render state (consumed by Update.swift)

        /// Full rebuilds of logs longer than this (UTF-16 length) are parsed off the main thread
        /// behind a "Processing tab data…" overlay instead of beach-balling the UI.
        static let asyncRenderThreshold = 100_000
        /// True while a background full render is running — text-change renders are deferred until it lands.
        var asyncRenderInFlight = false
        /// Bumped on every async render start / tab switch so stale results are discarded.
        var asyncRenderGeneration = 0
        /// Centered progress overlay shown over the scroll view during an async render.
        weak var loadingOverlay: NSView?
        /// The overlay's bar — determinate (0…1) while the background parse reports
        /// progress, indeterminate again for the final main-thread layout.
        weak var loadingBar: NSProgressIndicator?
        /// Last progress value pushed to the bar; updates are dropped unless they move ≥1%.
        var lastReportedProgress: Double = 0

        /// True if `prefix` is a byte-exact UTF-8 prefix of `text`. memcmp-speed, no allocation
        /// (native Swift strings expose contiguous UTF-8).
        nonisolated static func utf8HasPrefix(_ text: String, _ prefix: String) -> Bool {
            var a = text, b = prefix
            return a.withUTF8 { ab in
                b.withUTF8 { bb in
                    guard ab.count >= bb.count, let ap = ab.baseAddress, let bp = bb.baseAddress else { return bb.isEmpty }
                    return memcmp(ap, bp, bb.count) == 0
                }
            }
        }
        /// Polls the text source directly — bypasses SwiftUI observation
        var textProvider: (@MainActor () -> String)?
        /// Notification observer for activityLog changes
        nonisolated(unsafe) var logObserver: NSObjectProtocol?

        // MARK: - Scroll-state props (consumed by ActivityLogView+Scroll.swift)

        /// Throttle scrollToEnd to avoid hyper-scrolling during fast streaming
        var lastScrollTime: CFAbsoluteTime = 0
        var pendingScrollWork: DispatchWorkItem?
        /// Minimum time between full renders during streaming (ms)
        private static let minRenderInterval: CFAbsoluteTime = 50

        /// Tracks whether user is at/near bottom — updated continuously via scroll notifications
        var userIsAtBottom = true
        /// Suppresses scroll tracking during programmatic scrolls
        var isProgrammaticScroll = false
        /// Bumped per smooth-scroll animation so only the latest completion clears isProgrammaticScroll
        var smoothScrollGeneration = 0
        /// Observation token for scroll notifications
        nonisolated(unsafe) var scrollObserver: NSObjectProtocol?
        /// Last known appearance name — used to detect light/dark mode changes
        var lastAppearanceName: NSAppearance.Name?

        // MARK: - Search-state props (consumed by ActivityLogView+Search.swift)

        /// Track previous search highlight ranges so we can remove only those
        var lastSearchRanges: [NSRange] = []
        /// Saved original foreground colors per highlighted range so we can restore them
        var savedForegroundColors: [(range: NSRange, color: NSColor?)] = []
        /// Debounce timer for search highlighting during streaming
        var pendingSearchWork: DispatchWorkItem?

        // MARK: - Per-Tab TextStorage Cache (consumed by ActivityLogView+Cache.swift)

        /// Cached NSTextStorage per tab — swapping avoids re-layout entirely.
        struct TabCache {
            let textStorage: NSTextStorage
            let textLength: Int
            /// Source text the storage was rendered from (CoW share, not a copy) — used for prefix matching.
            let text: String
            let scrollY: CGFloat
        }
        var tabCaches: [UUID?: TabCache] = [:]

        override init() {
            super.init()
            renderCancellable = renderSubject
                .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
                .sink { [weak self] in
                    self?.performRender()
                }
        }

        /// React to activityLog changes — no polling, instant response
        func startObservingLogChanges() {
            guard logObserver == nil else { return }
            logObserver = NotificationCenter.default.addObserver(
                forName: .activityLogDidChange,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let notifTabID = notification.object as? UUID
                MainActor.assumeIsolated {
                    guard let self, let provider = self.textProvider else { return }
                    guard notifTabID == self.latestTabID else { return }
                    self.latestText = provider()
                    self.performRender()
                }
            }
            // View > Bigger/Smaller/Actual Size Text — performRender picks up the new size
            textSizeObserver = NotificationCenter.default.addObserver(
                forName: .activityLogTextSizeDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.performRender() }
            }
        }
        nonisolated(unsafe) var textSizeObserver: NSObjectProtocol?

        /// Schedule rendering AFTER SwiftUI's layout pass completes.
        /// If already scheduled, marks dirty so a follow-up render fires.
        private var renderDirty = false
        func scheduleRender() {
            if scheduledRenderWork != nil {
                renderDirty = true
                return
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.scheduledRenderWork = nil
                self.performRender()
                // If new data arrived during render, schedule again
                if self.renderDirty {
                    self.renderDirty = false
                    self.scheduleRender()
                }
            }
            scheduledRenderWork = work
            DispatchQueue.main.async(execute: work)
        }

        /// Start observing scroll position changes and appearance changes
        private var scrollThrottled = false

        func startObservingScroll(_ scrollView: NSScrollView) {
            scrollView.contentView.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self, weak scrollView] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.scrollThrottled, let scrollView else { return }
                    guard !self.isProgrammaticScroll else { return }
                    if (scrollView as? BottomPinnedScrollView)?.isResizingSubviews == true { return }
                    guard let textView = scrollView.documentView as? NSTextView else { return }
                    self.userIsAtBottom = self.isNearBottom(textView)
                    self.scrollThrottled = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                        self?.scrollThrottled = false
                    }
                }
            }
            lastAppearanceName = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        }

        deinit {
            if let observer = scrollObserver {
                NotificationCenter.default.removeObserver(observer)
            }
            if let observer = logObserver {
                NotificationCenter.default.removeObserver(observer)
            }
            if let observer = textSizeObserver {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        // MARK: - Link Clicks

        /// Open image/HTML file links — images in default app (Preview), HTML in browser
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let urlString: String
            if let url = link as? URL {
                urlString = url.absoluteString
            } else if let str = link as? String {
                urlString = str
            } else {
                return false
            }
            // Handle xcode:// links — open file at line in Xcode
            if urlString.hasPrefix("xcode://open?") {
                if let comps = URLComponents(string: urlString),
                   let file = comps.queryItems?.first(where: { $0.name == "file" })?.value,
                   let line = comps.queryItems?.first(where: { $0.name == "line" })?.value
                {
                    let script = "tell application \"Xcode\" to open \"\(file)\""
                    // Open file in Xcode, then jump to line via xed
                    Task { @MainActor in
                        NSAppleScript(source: script)?.executeAndReturnError(nil)
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: "/usr/bin/xed")
                        p.arguments = ["--line", line, file]
                        try? p.run()
                        p.waitUntilExit()
                    }
                }
                return true
            }

            guard let url = URL(string: urlString), url.isFileURL else { return false }
            let ext = url.pathExtension.lowercased()
            let htmlExtensions: Set<String> = ["html", "htm"]
            if htmlExtensions.contains(ext) {
                // HTML → open in default browser
                if let probeURL = URL(string: "https://example.com"),
                   let browserURL = NSWorkspace.shared.urlForApplication(toOpen: probeURL) {
                    let config = NSWorkspace.OpenConfiguration()
                    NSWorkspace.shared.open([url], withApplicationAt: browserURL, configuration: config)
                } else {
                    NSWorkspace.shared.open(url)
                }
            } else {
                // Images → open in default app (Preview)
                NSWorkspace.shared.open(url)
            }
            return true
        }
    }
}
