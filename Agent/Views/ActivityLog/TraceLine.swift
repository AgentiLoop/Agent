import AppKit
import AgentColorSyntax

// MARK: - Trace Lines

/// Agent's own per-turn trace (LLM receipt, tool call, batch step, Jev verdict, timing)
/// renders as a fixed-width tag column instead of emoji, with a hanging indent so long
/// commands wrap under the command text rather than under the timestamp.
/// The stored log text is untouched — this is display only, so older logs restyle too.
extension ActivityLogView.Coordinator {
    nonisolated static let traceRx = try? NSRegularExpression(
        pattern: #"^\[(\d{2}:\d{2}:\d{2})\] (🧾 LLM |🔧 |├ \[(\d+/\d+)\] |🔒 Jev: |🕐 )(.*)$"#
    )
    nonisolated static let receiptRx = try? NSRegularExpression(
        pattern: #"^([\d.]+s) · iter (\d+) · (.+?) · stop: (\S+) · → (.*)$"#
    )
    nonisolated static let jevRx = try? NSRegularExpression(
        pattern: #"^(\d+)% destructive — (allowed|REFUSED): (.*?)( \([^()]*\d+ in / \d+ out\))?$"#
    )
    nonisolated static let tagWidth = 7

    nonisolated func renderTraceLine(_ line: String) -> NSAttributedString? {
        let ns = line as NSString
        guard let m = Self.traceRx?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let time = ns.substring(with: m.range(at: 1))
        let marker = ns.substring(with: m.range(at: 2))
        let body = ns.substring(with: m.range(at: 4))

        let bold = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .semibold)
        let dim = NSColor.tertiaryLabelColor
        let muted = NSColor.secondaryLabelColor
        let out = NSMutableAttributedString()
        func add(_ s: String, _ color: NSColor, _ f: NSFont? = nil) {
            out.append(NSAttributedString(string: s, attributes: [.font: f ?? font, .foregroundColor: color]))
        }
        func tag(_ name: String, _ color: NSColor) {
            add(name.padding(toLength: Self.tagWidth, withPad: " ", startingAt: 0), color, bold)
        }
        func command(_ cmd: String) {
            out.append(CodeBlockHighlighter.highlight(code: cmd, language: "bash", font: font))
        }

        let isHeader = marker.hasPrefix("🧾")
        add("[\(time)] ", isHeader ? muted : dim)

        switch marker {
        case "🧾 LLM ":
            tag("LLM", .labelColor)
            let b = body as NSString
            if let r = Self.receiptRx?.firstMatch(in: body, range: NSRange(location: 0, length: b.length)) {
                let stop = b.substring(with: r.range(at: 4))
                add("#\(b.substring(with: r.range(at: 2)))", .labelColor, bold)
                add(" · \(b.substring(with: r.range(at: 1))) · \(b.substring(with: r.range(at: 3))) · ", muted)
                let normalStop = ["tool_use", "end_turn", "stop", "tool_calls"].contains(stop)
                add(stop, normalStop ? muted : .systemOrange, normalStop ? nil : bold)
                add(" → ", dim)
                add(b.substring(with: r.range(at: 5)), .systemGreen, bold)
            } else {
                add(body, muted)
            }
        case "🔧 ":
            if body.hasPrefix("$ ") {
                tag("SHELL", .systemTeal)
                command(String(body.dropFirst(2)))
            } else {
                tag("TOOL", .systemTeal)
                let name = body.prefix { !"( :".contains($0) }
                add(String(name), .labelColor, bold)
                add(String(body.dropFirst(name.count)), muted)
            }
        case "🔒 Jev: ":
            let b = body as NSString
            guard let r = Self.jevRx?.firstMatch(in: body, range: NSRange(location: 0, length: b.length)) else {
                tag("JEV", dim)
                add(body, dim)
                break
            }
            let pct = b.substring(with: r.range(at: 1))
            let meter = r.range(at: 4).location != NSNotFound ? b.substring(with: r.range(at: 4)) : ""
            if b.substring(with: r.range(at: 2)) == "REFUSED" {
                tag("JEV", .systemRed)
                add("\(pct)% risk · REFUSED: ", .systemRed, bold)
                add(b.substring(with: r.range(at: 3)), .labelColor)
            } else {
                // The command is already on the line above — only the verdict is news.
                tag("JEV", dim)
                add("\(pct)% risk · allowed", dim)
            }
            add(meter, dim)
        case "🕐 ":
            tag("TIME", dim)
            add(body, dim)
        default: // "├ [n/m] "
            tag("  " + ns.substring(with: m.range(at: 3)), dim)
            command(body)
        }

        // Hanging indent: wrapped text lines up after the timestamp + tag column.
        let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
        let para = NSMutableParagraphStyle()
        para.headIndent = advance * CGFloat("[00:00:00] ".count + Self.tagWidth)
        out.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: out.length))
        return out
    }
}
