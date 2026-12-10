import Testing
import Foundation
@testable import Agent_

/// Unit tests for the AI/ML API MCP preset in MCPPresets.swift. They never
/// hit the network: the preset entry and the config it builds are checked directly.
@Suite("AIMLAPIMCPPreset")
@MainActor struct AIMLAPIMCPPresetTests {

    @Test("AI/ML API MCP preset: remote URL, OAuth and Bearer key, exact host")
    func mcpPreset() throws {
        let preset = try #require(MCPPresets.all.first { $0.id == "aimlapi" })
        #expect(preset.keywords.contains("aimlapi"))
        #expect(preset.oauthURL == "https://mcp.aimlapi.com/mcp")
        let secret = try #require(preset.secrets.first)
        #expect(secret.key == "Authorization")
        if case .header(_, let prefix) = secret.target { #expect(prefix == "Bearer ") } else { Issue.record("expected a header secret") }
        let config = preset.makeConfig()
        let url = try #require(config.url.flatMap(URL.init(string:)))
        #expect(url.scheme == "https")
        #expect(url.host == "mcp.aimlapi.com")
        #expect(url.path == "/mcp")
        #expect(config.headers.isEmpty)
    }
}
