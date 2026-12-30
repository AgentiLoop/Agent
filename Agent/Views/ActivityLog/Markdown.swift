import SwiftUI
import AppKit

// MARK: - Coordinator: Markdown Build Pipeline Top-level attributed-string builders: detect image/HTML file paths,
// convert them to clickable links, and style the `ScriptTab.trimBanner` literal.

extension ActivityLogView.Coordinator {
    /// Fast render for incremental text updates - detects image/HTML paths and creates clickable links
    nonisolated func renderMarkdownOnly(_ text: String) -> NSAttributedString {
        // Check for image or HTML file paths in this chunk
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let imageMatches = MarkdownPatterns.imagePathPattern?.matches(in: text, range: fullRange) ?? []
        let htmlMatches = MarkdownPatterns.htmlPathPattern?.matches(in: text, range: fullRange) ?? []

        guard !imageMatches.isEmpty || !htmlMatches.isEmpty else {
            return Self.breakLongLines(renderMarkdown(text))
        }

        // Same logic as buildAttributedString for path-to-link conversion
        struct FileMatch {
            let range: NSRange
            let path: String
            let isHTML: Bool
        }
        let fm = FileManager.default
        var allMatches: [FileMatch] = []
        for m in imageMatches {
            let r = m.range(at: 1)
            let p = nsText.substring(with: r)
            if fm.fileExists(atPath: p) {
                allMatches.append(FileMatch(range: r, path: p, isHTML: false))
            }
        }
        for m in htmlMatches {
            let r = m.range(at: 1)
            let p = nsText.substring(with: r)
            if fm.fileExists(atPath: p) {
                allMatches.append(FileMatch(range: r, path: p, isHTML: true))
            }
        }
        allMatches.sort { $0.range.location < $1.range.location }

        guard !allMatches.isEmpty else { return Self.breakLongLines(renderMarkdown(text)) }

        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.labelColor
        ]
        let result = NSMutableAttributedString()
        var lastEnd = 0

        for match in allMatches {
            if match.range.location > lastEnd {
                let beforeRange = NSRange(location: lastEnd, length: match.range.location - lastEnd)
                let beforeText = nsText.substring(with: beforeRange)
                result.append(renderMarkdown(beforeText))
            }

            let path = match.path
            let linkText = match.isHTML ? "📄 \(path)" : "🖼️ \(path)"
            let linkAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.linkColor,
                .link: URL(fileURLWithPath: path).absoluteString,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ]
            result.append(NSAttributedString(string: linkText, attributes: linkAttrs))
            result.append(NSAttributedString(string: "\n", attributes: baseAttrs))
            lastEnd = match.range.location + match.range.length
        }

        if lastEnd < nsText.length {
            let remainingRange = NSRange(location: lastEnd, length: nsText.length - lastEnd)
            result.append(renderMarkdown(nsText.substring(with: remainingRange)))
        }

        return Self.breakLongLines(result)
    }

    /// / Build attributed string from text. Converts image/HTML paths to clickable links. / Source `activityLog` is
    /// bounded by `ScriptTab.logCap` via `ScriptTab.capActivityLog`, / so this view never trims — it just renders and styles the trim banner literal yellow.
    /// `progress`: optional 0…1 reporter (chars consumed / total) for the background full render.
    nonisolated func buildAttributedString(
        from text: String,
        progress: (@Sendable (Double) -> Void)? = nil
    ) -> NSAttributedString {
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.labelColor
        ]

        // Strip ANSI escape codes from the text (skip the whole-string regex when there are none)
        let cleanText: String
        if text.utf8.contains(0x1B), let rx = MarkdownPatterns.ansiEscapePattern {
            cleanText = rx.stringByReplacingMatches(
                in: text,
                range: NSRange(location: 0, length: (text as NSString).length),
                withTemplate: ""
            )
        } else {
            cleanText = text
        }

        let nsText = cleanText as NSString
        let total = nsText.length
        let reporter = progress.map { RenderProgress(total: total, base: 0, report: $0) }
        // The path scans are whole-string regex passes that report nothing on their own, and on a
        // multi-MB log they run for seconds — so run them in newline-aligned chunks and give them
        // the first slice of the bar. The markdown render owns the rest.
        let scan = reporter?.phase(0, 0.15)
        let render = reporter?.phase(0.15, 1)
        scan?.consumed(0)
        var imageMatches: [NSTextCheckingResult] = []
        var htmlMatches: [NSTextCheckingResult] = []
        let chunkSize = 65_536
        var chunkStart = 0
        while chunkStart < total {
            var chunkEnd = min(chunkStart + chunkSize, total)
            if chunkEnd < total {
                let nl = nsText.range(of: "\n", options: .backwards, range: NSRange(location: chunkStart, length: chunkEnd - chunkStart))
                if nl.location != NSNotFound, nl.location > chunkStart { chunkEnd = nl.location + 1 }
            }
            let chunk = NSRange(location: chunkStart, length: chunkEnd - chunkStart)
            if let rx = MarkdownPatterns.imagePathPattern { imageMatches += rx.matches(in: cleanText, range: chunk) }
            if let rx = MarkdownPatterns.htmlPathPattern { htmlMatches += rx.matches(in: cleanText, range: chunk) }
            chunkStart = chunkEnd
            scan?.consumed(chunkStart)
        }

        guard !imageMatches.isEmpty || !htmlMatches.isEmpty else {
            let rendered = renderMarkdown(cleanText, progress: render)
            return Self.styleTrimBanner(Self.breakLongLines(rendered), font: font)
        }

        // Merge all matches sorted by location
        struct FileMatch {
            let range: NSRange
            let path: String
            let isHTML: Bool
        }
        let fm = FileManager.default
        var allMatches: [FileMatch] = []
        for m in imageMatches {
            let r = m.range(at: 1)
            let p = nsText.substring(with: r)
            if fm.fileExists(atPath: p) {
                allMatches.append(FileMatch(range: r, path: p, isHTML: false))
            }
        }
        for m in htmlMatches {
            let r = m.range(at: 1)
            let p = nsText.substring(with: r)
            if fm.fileExists(atPath: p) {
                allMatches.append(FileMatch(range: r, path: p, isHTML: true))
            }
        }
        allMatches.sort { $0.range.location < $1.range.location }

        guard !allMatches.isEmpty else {
            let rendered = renderMarkdown(cleanText, progress: render)
            return Self.styleTrimBanner(Self.breakLongLines(rendered), font: font)
        }

        let result = NSMutableAttributedString()
        var lastEnd = 0

        for match in allMatches {
            // Add text before this match
            if match.range.location > lastEnd {
                let beforeRange = NSRange(location: lastEnd, length: match.range.location - lastEnd)
                let beforeText = nsText.substring(with: beforeRange)
                result.append(renderMarkdown(beforeText, progress: render?.offset(by: lastEnd)))
            }

            // Add the path as a clickable link
            let path = match.path
            let linkText = match.isHTML ? "📄 \(path)" : "🖼️ \(path)"
            let linkAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.linkColor,
                .link: URL(fileURLWithPath: path).absoluteString,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ]
            result.append(NSAttributedString(string: linkText, attributes: linkAttrs))
            result.append(NSAttributedString(string: "\n", attributes: baseAttrs))
            lastEnd = match.range.location + match.range.length
        }

        // Add remaining text after last match
        if lastEnd < nsText.length {
            let remainingRange = NSRange(location: lastEnd, length: nsText.length - lastEnd)
            result.append(renderMarkdown(nsText.substring(with: remainingRange), progress: render?.offset(by: lastEnd)))
        }

        return Self.styleTrimBanner(Self.breakLongLines(result), font: font)
    }

    /// Longest line (UTF-16) handed to TextKit.
    nonisolated static let maxLineLength = 10_000

    /// Insert a newline every `maxLineLength` units into longer lines. AppKit's shared typesetter
    /// grows its glyph buffer to fit the longest line ever laid out and never shrinks it.
    nonisolated static func breakLongLines(_ rendered: NSAttributedString) -> NSAttributedString {
        guard rendered.length > maxLineLength else { return rendered }
        let ns = rendered.string as NSString
        var breaks: [Int] = []
        var lineStart = 0
        while ns.length - lineStart > maxLineLength {
            let window = NSRange(location: lineStart, length: maxLineLength + 1)
            let newline = ns.range(of: "\n", options: .backwards, range: window)
            if newline.location != NSNotFound {
                lineStart = newline.location + 1
            } else {
                // Never split a surrogate pair or combined character.
                let cut = ns.rangeOfComposedCharacterSequence(at: lineStart + maxLineLength).location
                lineStart = cut > lineStart ? cut : lineStart + maxLineLength
                breaks.append(lineStart)
            }
        }
        guard !breaks.isEmpty else { return rendered }
        let result = NSMutableAttributedString()
        var from = 0
        for cut in breaks {
            result.append(rendered.attributedSubstring(from: NSRange(location: from, length: cut - from)))
            result.append(NSAttributedString(string: "\n", attributes: rendered.attributes(at: cut - 1, effectiveRange: nil)))
            from = cut
        }
        result.append(rendered.attributedSubstring(from: NSRange(location: from, length: rendered.length - from)))
        return result
    }

    /// Apply yellow background + medium-weight styling to the trim-banner literal
    /// (`ScriptTab.trimBanner`) wherever it appears in the rendered attributed string.
    nonisolated static func styleTrimBanner(_ rendered: NSAttributedString, font: NSFont) -> NSAttributedString {
        let bannerLiteral = ScriptTab.trimBanner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bannerLiteral.isEmpty else { return rendered }
        let nsString = rendered.string as NSString
        let searchRange = NSRange(location: 0, length: nsString.length)
        let found = nsString.range(of: bannerLiteral, options: [], range: searchRange)
        guard found.location != NSNotFound else { return rendered }
        let mutable = NSMutableAttributedString(attributedString: rendered)
        mutable.addAttributes([
            .font: NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
            .backgroundColor: NSColor.systemYellow.withAlphaComponent(0.15)
        ], range: found)
        return mutable
    }
}
