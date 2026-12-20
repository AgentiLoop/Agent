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
    /// A line that opens a new visual block: an LLM turn receipt or a new task banner.
    nonisolated static func startsLogGroup(_ line: String) -> Bool {
        guard line.hasPrefix("["), line.count > 11 else { return false }
        let body = line.dropFirst(11)
        return body.hasPrefix("🧾 LLM ") || body.hasPrefix("--- New Task ---")
    }

    nonisolated func renderTraceLine(_ line: String) -> NSAttributedString? {
        let ns = line as NSString
        guard let m = Self.traceRx?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let time = ns.substring(with: m.range(at: 1))
        let marker = ns.substring(with: m.range(at: 2))
        let body = ns.substring(with: m.range(at: 4))

        let bold = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .bold)
        let sep = NSColor.tertiaryLabelColor
        let muted = NSColor.secondaryLabelColor
        let out = NSMutableAttributedString()
        func add(_ s: String, _ color: NSColor, _ f: NSFont? = nil) {
            out.append(NSAttributedString(string: s, attributes: [.font: f ?? font, .foregroundColor: color]))
        }
        func tag(_ name: String, _ color: NSColor) { add(name + " ", color, bold) }
        func command(_ cmd: String) {
            out.append(CodeBlockHighlighter.highlight(code: cmd, language: "bash", font: font))
        }

        add("[\(time)] ", muted)

        // Restrained palette: neutral grays for structure, one blue accent for "what happens next",
        // colour only for things that need attention (unusual stop, refusal, high risk).
        let accent = NSColor.systemBlue
        switch marker {
        case "🧾 LLM ":
            tag("LLM", .labelColor)
            let b = body as NSString
            if let r = Self.receiptRx?.firstMatch(in: body, range: NSRange(location: 0, length: b.length)) {
                let stop = b.substring(with: r.range(at: 4))
                add("#\(b.substring(with: r.range(at: 2)))", .labelColor, bold)
                add("  ", sep)
                add(b.substring(with: r.range(at: 1)), muted)
                add(" · ", sep)
                add(b.substring(with: r.range(at: 3)), muted)
                let normalStop = ["tool_use", "end_turn", "stop", "tool_calls"].contains(stop)
                if !normalStop {
                    add(" · ", sep)
                    add(stop, .systemRed, bold)
                }
                add("  → ", sep)
                add(b.substring(with: r.range(at: 5)), accent, bold)
            } else {
                add(body, muted)
            }
        case "🔧 ":
            if body.hasPrefix("$ ") {
                tag("$", sep)
                command(String(body.dropFirst(2)))
            } else {
                tag("TOOL", sep)
                let name = body.prefix { !"( :".contains($0) }
                add(String(name), accent, bold)
                add(String(body.dropFirst(name.count)), muted)
            }
        case "🔒 Jev: ":
            let b = body as NSString
            guard let r = Self.jevRx?.firstMatch(in: body, range: NSRange(location: 0, length: b.length)) else {
                tag("JEV", sep)
                add(body, muted)
                break
            }
            let pct = b.substring(with: r.range(at: 1))
            let meter = r.range(at: 4).location != NSNotFound ? b.substring(with: r.range(at: 4)) : ""
            if b.substring(with: r.range(at: 2)) == "REFUSED" {
                tag("JEV", .systemRed)
                add("\(pct)% REFUSED ", .systemRed, bold)
                add(b.substring(with: r.range(at: 3)), .labelColor)
            } else {
                // The command is already on the line above — only the verdict is news.
                tag("JEV", sep)
                add("✓ \(pct)%", (Int(pct) ?? 0) >= 25 ? .systemOrange : muted)
            }
            add(meter, sep)
        case "🕐 ":
            tag("TIME", sep)
            add(body, muted)
        default: // "├ [n/m] "
            tag(ns.substring(with: m.range(at: 3)), sep)
            command(body)
        }
        return out
    }
}