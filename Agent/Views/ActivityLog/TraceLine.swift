import AppKit
import AgentColorSyntax

// MARK: - Trace Lines

/// Agent's own per-turn trace (LLM receipt, tool call, batch step, Jev verdict, timing)
/// renders with tinted badge tags instead of emoji.
/// The stored log text is untouched — this is display only, so older logs restyle too.
extension ActivityLogView.Coordinator {
    nonisolated static let traceRx = try? NSRegularExpression(
        pattern: #"^\[(\d{2}:\d{2}:\d{2})\] (🧾 LLM |🔧 |├ \[(\d+/\d+)\] |🔒 Jev: |🕐 )(.*)$"#
    )
    nonisolated static let receiptRx = try? NSRegularExpression(
        pattern: #"^([\d.]+s) · iter (\d+) · ([\d,]+) in / ([\d,]+) out · stop: (\S+) · → (.*)$"#
    )
    nonisolated static let jevRx = try? NSRegularExpression(
        pattern: #"^(\d+)% destructive — (allowed|REFUSED): (.*?)( \([^()]*\d+ in / \d+ out\))?$"#
    )
    /// A line that opens a new visual block: an LLM turn receipt or a new task banner.
    nonisolated static func startsLogGroup(_ line: String) -> Bool {
        guard line.hasPrefix("["), line.count > 11 else { return false }
        let body = line.dropFirst(11)
        return body.hasPrefix("🧾 LLM ") || body.hasPrefix("--- New Task ---")
    }

    /// "22,938" → "22.9k"; small counts stay as-is.
    nonisolated static func compactCount(_ s: String) -> String {
        guard let n = Int(s.replacingOccurrences(of: ",", with: "")), n >= 1000 else { return s }
        return n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000) : String(format: "%.1fk", Double(n) / 1000)
    }

    nonisolated func renderTraceLine(_ line: String) -> NSAttributedString? {
        let ns = line as NSString
        guard let m = Self.traceRx?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let time = ns.substring(with: m.range(at: 1))
        let marker = ns.substring(with: m.range(at: 2))
        let body = ns.substring(with: m.range(at: 4))

        let bold = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .semibold)
        let sep = NSColor.tertiaryLabelColor
        let muted = NSColor.secondaryLabelColor
        // One accent (teal) for the turn badge and "what happens next"; red/orange only for problems.
        let accent = NSColor.systemTeal
        let neutralBg = NSColor.labelColor.withAlphaComponent(0.08)
        let out = NSMutableAttributedString()
        func add(_ s: String, _ color: NSColor, _ f: NSFont? = nil, bg: NSColor? = nil) {
            var attrs: [NSAttributedString.Key: Any] = [.font: f ?? font, .foregroundColor: color]
            if let bg { attrs[.backgroundColor] = bg }
            out.append(NSAttributedString(string: s, attributes: attrs))
        }
        /// Badge: padded label on a tinted background, then a gap.
        func tag(_ name: String, _ fg: NSColor, _ bg: NSColor) {
            add(" \(name) ", fg, bold, bg: bg)
            add(" ", sep)
        }
        func command(_ cmd: String) {
            out.append(CodeBlockHighlighter.highlight(code: cmd, language: "bash", font: font))
        }

        add("[\(time)] ", muted)

        switch marker {
        case "🧾 LLM ":
            let b = body as NSString
            guard let r = Self.receiptRx?.firstMatch(in: body, range: NSRange(location: 0, length: b.length)) else {
                tag("LLM", accent, accent.withAlphaComponent(0.16))
                add(body, muted)
                break
            }
            let stop = b.substring(with: r.range(at: 5))
            add("🎲 ", .labelColor)
            tag("TURN \(b.substring(with: r.range(at: 2)))", accent, accent.withAlphaComponent(0.16))
            add(b.substring(with: r.range(at: 1)), muted)
            add("  ·  ", sep)
            add(Self.compactCount(b.substring(with: r.range(at: 3))), muted)
            add(" in  ", sep)
            add(Self.compactCount(b.substring(with: r.range(at: 4))), muted)
            add(" out", sep)
            if !["tool_use", "end_turn", "stop", "tool_calls"].contains(stop) {
                add("  ·  ", sep)
                add(stop, .systemRed, bold)
            }
            add("   ▸ ", accent)
            add(b.substring(with: r.range(at: 6)), .labelColor, bold)
        case "🔧 ":
            if body.hasPrefix("$ ") {
                tag("$", muted, neutralBg)
                command(String(body.dropFirst(2)))
            } else {
                tag("TOOL", muted, neutralBg)
                let name = body.prefix { !"( :".contains($0) }
                add(String(name), .labelColor, bold)
                add(String(body.dropFirst(name.count)), muted)
            }
        case "🔒 Jev: ":
            let b = body as NSString
            guard let r = Self.jevRx?.firstMatch(in: body, range: NSRange(location: 0, length: b.length)) else {
                tag("JEV", muted, neutralBg)
                add(body, muted)
                break
            }
            let pct = b.substring(with: r.range(at: 1))
            let meter = r.range(at: 4).location != NSNotFound ? b.substring(with: r.range(at: 4)) : ""
            if b.substring(with: r.range(at: 2)) == "REFUSED" {
                tag("JEV", .systemRed, NSColor.systemRed.withAlphaComponent(0.16))
                add("\(pct)% risk · refused  ", .systemRed, bold)
                add(b.substring(with: r.range(at: 3)), .labelColor)
            } else {
                // The command is already on the line above — only the verdict is news.
                let risky = (Int(pct) ?? 0) >= 25
                tag("JEV", risky ? .systemOrange : muted, risky ? NSColor.systemOrange.withAlphaComponent(0.16) : neutralBg)
                add("\(pct)% risk", risky ? .systemOrange : muted)
            }
            add(meter, sep)
        case "🕐 ":
            tag("TIME", muted, neutralBg)
            add(body, muted)
        default: // "├ [n/m] "
            tag(ns.substring(with: m.range(at: 3)), muted, neutralBg)
            command(body)
        }
        return out
    }
}
