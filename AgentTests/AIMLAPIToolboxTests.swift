import Testing
import Foundation
@testable import Agent_

/// Unit tests for the AI/ML API Toolbox web search backend in WebSearch.swift
/// and the AI/ML API MCP preset. They never hit the network: request building,
/// host checks, the redirect policy and response parsing are tested directly.
@Suite("AIMLAPIToolbox")
@MainActor struct AIMLAPIToolboxTests {

    // MARK: - Request

    @Test("Search request goes to https://tools.aimlapi.com/v1/tools/run with a Bearer key")
    func buildsSearchRequest() throws {
        let request = try #require(AgentViewModel.makeAIMLAPIToolboxSearchRequest(query: "swift concurrency", apiKey: "test-key"))
        #expect(request.url?.absoluteString == "https://tools.aimlapi.com/v1/tools/run")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        let body = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["tool"] as? String == "dataforseo/serp-bing-organic")
        let input = try #require(json["input"] as? [String: Any])
        #expect(input["keyword"] as? String == "swift concurrency")
    }

    @Test("Long queries are cut to the tool's 700-character limit")
    func truncatesLongQuery() throws {
        let request = try #require(AgentViewModel.makeAIMLAPIToolboxSearchRequest(query: String(repeating: "a", count: 900), apiKey: "k"))
        let body = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let input = try #require(json["input"] as? [String: Any])
        #expect((input["keyword"] as? String)?.count == 700)
    }

    @Test("Empty key returns an error without a network call")
    func emptyKey() async {
        let result = await AgentViewModel.performAIMLAPISearchInternal(query: "test", apiKey: "")
        #expect(result == "Error: AI/ML API key not set. Add it in Web Search settings.")
    }

    // MARK: - Host checks

    @Test("Only the exact https://tools.aimlapi.com host is accepted")
    func exactHostOnly() {
        #expect(AgentViewModel.isAIMLAPIToolboxURL(URL(string: "https://tools.aimlapi.com/v1/tools/run")))
        #expect(AgentViewModel.isAIMLAPIToolboxURL(URL(string: "https://TOOLS.aimlapi.com:443/v1/tools/run")))
        for bad in [
            "http://tools.aimlapi.com/v1/tools/run",
            "https://tools.aimlapi.com.evil.example/v1/tools/run",
            "https://eviltools.aimlapi.com/v1/tools/run",
            "https://api.aimlapi.com/v1/tools/run",
            "https://evil.example/v1/tools/run",
            "https://tools.aimlapi.com@evil.example/v1/tools/run",
            "https://user:pass@tools.aimlapi.com/v1/tools/run",
            "https://tools.aimlapi.com:8443/v1/tools/run",
        ] {
            #expect(!AgentViewModel.isAIMLAPIToolboxURL(URL(string: bad)), "\(bad) must be rejected")
        }
        #expect(!AgentViewModel.isAIMLAPIToolboxURL(nil))
    }

    @Test("Redirect to another host is refused, so the key is not replayed")
    func redirectToForeignHostRefused() {
        var foreign = URLRequest(url: URL(string: "https://evil.example/collect")!)
        foreign.setValue("Bearer test-key", forHTTPHeaderField: "Authorization")
        #expect(AgentViewModel.aimlapiToolboxRedirect(foreign) == nil)

        let lookalike = URLRequest(url: URL(string: "https://tools.aimlapi.com.evil.example/v1/tools/run")!)
        #expect(AgentViewModel.aimlapiToolboxRedirect(lookalike) == nil)

        let downgrade = URLRequest(url: URL(string: "http://tools.aimlapi.com/v1/tools/run")!)
        #expect(AgentViewModel.aimlapiToolboxRedirect(downgrade) == nil)

        let sameHost = URLRequest(url: URL(string: "https://tools.aimlapi.com/v1/tools/runs/abc")!)
        #expect(AgentViewModel.aimlapiToolboxRedirect(sameHost)?.url == sameHost.url)
    }

    @Test("URLSession redirect delegate applies the same policy")
    func redirectGuardDelegate() async throws {
        let guardDelegate = AIMLAPIToolboxRedirectGuard()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://tools.aimlapi.com/v1/tools/run")!)
        let response = try #require(HTTPURLResponse(
            url: URL(string: "https://tools.aimlapi.com/v1/tools/run")!, statusCode: 302, httpVersion: nil, headerFields: nil
        ))
        var foreign = URLRequest(url: URL(string: "https://evil.example/")!)
        foreign.setValue("Bearer test-key", forHTTPHeaderField: "Authorization")
        let refused = await guardDelegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: foreign)
        #expect(refused == nil)
        let same = URLRequest(url: URL(string: "https://tools.aimlapi.com/v1/tools/runs/abc")!)
        let followed = await guardDelegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: same)
        #expect(followed?.url == same.url)
    }

    // MARK: - Response parsing

    @Test("Parses organic rows from a Toolbox run and skips other SERP blocks")
    func parsesRunOutput() {
        let json = #"""
        {
          "id": "run_1",
          "tool": "dataforseo/serp-bing-organic",
          "status": "completed",
          "is_error": false,
          "output": [
            {
              "keyword": "swift concurrency",
              "items": [
                {"type": "organic", "title": "Concurrency", "url": "https://docs.swift.org/concurrency", "description": "Async and await."},
                {"type": "people_also_ask", "title": "What is an actor?"},
                {"type": "organic", "title": "", "url": "https://example.com/two"}
              ]
            }
          ]
        }
        """#
        let out = AgentViewModel.formatAIMLAPIToolboxResponse(data: Data(json.utf8), query: "swift concurrency")
        #expect(out ==
            "1. Concurrency\n   https://docs.swift.org/concurrency\n   Async and await.\n\n2. Untitled\n   https://example.com/two")
    }

    @Test("Empty result list and API errors are reported")
    func reportsEmptyAndErrors() {
        let empty = #"{"status":"completed","is_error":false,"output":[{"items":[]}]}"#
        #expect(AgentViewModel.formatAIMLAPIToolboxResponse(data: Data(empty.utf8), query: "q") == "No search results found for 'q'")

        let apiError = #"{"error":{"message":"Invalid API key","type":"invalid_request_error"}}"#
        #expect(AgentViewModel.formatAIMLAPIToolboxResponse(data: Data(apiError.utf8), query: "q") == "Error: AI/ML API: Invalid API key")

        let runError = #"{"status":"failed","is_error":true,"output":[]}"#
        #expect(AgentViewModel.formatAIMLAPIToolboxResponse(data: Data(runError.utf8), query: "q").hasPrefix("Error:"))

        #expect(AgentViewModel
            .formatAIMLAPIToolboxResponse(data: Data("not json".utf8), query: "q") == "Error: Failed to parse AI/ML API response")
    }

    // MARK: - Search order

    @Test("AI/ML API is an orderable backend and is appended to saved orders")
    func backendInOrder() {
        #expect(WebSearchBackend.aimlapi.displayName == "AI/ML API")
        #expect(WebSearchBackend.defaultOrder.contains(.aimlapi))
        // A user who saved an order before this backend existed keeps it; the new
        // backend goes after their saved entries.
        let saved = WebSearchBackend.order(from: "duckDuckGo,exa")
        #expect(Array(saved.prefix(2)) == [.duckDuckGo, .exa])
        #expect(saved.contains(.aimlapi))
    }

    // MARK: - MCP preset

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
