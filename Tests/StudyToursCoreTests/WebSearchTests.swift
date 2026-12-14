import XCTest
@testable import StudyToursCore

final class WebSearchTests: XCTestCase {

    func testClaudeRequestUsesTheServerSideSearchTool() {
        let b = ClaudeClient.webSearchBody(model: "claude-opus-5-5", effort: "medium", question: "Who?", history: [], container: nil)
        let tool = (b["tools"] as? [[String: Any]])?.first
        XCTAssertEqual(tool?["type"] as? String, "web_search_20260318")
        XCTAssertEqual(tool?["name"] as? String, "web_search")
        XCTAssertEqual(b["fallbacks"] as? String, "default")
        XCTAssertNil(b["container"])
        XCTAssertEqual(ClaudeClient.webSearchToolType("claude-haiku-4-5"), "web_search_20250305")
        // a paused search continues with the paused reply and the same container
        let resumed = ClaudeClient.webSearchBody(model: "claude-opus-5-5", effort: "medium", question: "Who?",
                                                 history: [["role": "assistant", "content": []]], container: "c1")
        XCTAssertEqual((resumed["messages"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(resumed["container"] as? String, "c1")
    }

    func testClaudeAnswerWithCitations() {
        let blocks: [[String: Any]] = [
            ["type": "server_tool_use", "id": "s1", "name": "web_search", "input": ["query": "German ambassador Luxembourg"]],
            ["type": "web_search_tool_result", "tool_use_id": "s1", "content": [
                ["type": "web_search_result", "url": "https://example.org/embassy", "title": "Embassy"],
                ["type": "web_search_result", "url": "https://example.com/news", "title": "News"]]],
            ["type": "text", "text": "The ambassador is Jane Doe", "citations": [
                ["type": "web_search_result_location", "url": "https://example.com/news", "title": "News", "cited_text": "…"]]],
            ["type": "text", "text": " (since 2026)."],
        ]
        let r = ClaudeClient.webSearchResult(from: blocks)
        XCTAssertEqual(r.answer, "The ambassador is Jane Doe (since 2026).")
        XCTAssertEqual(r.sources.map(\.url), ["https://example.com/news", "https://example.org/embassy"])   // cited first
        XCTAssertEqual(r.queries, ["German ambassador Luxembourg"])
        // a search error is an object, not a list
        let failed = ClaudeClient.webSearchResult(from: [["type": "web_search_tool_result", "content": ["type": "web_search_tool_result_error", "error_code": "max_uses_exceeded"]]])
        XCTAssertEqual(failed.sources, [])
    }

    func testGeminiAnswerWithGrounding() {
        let r = GeminiClient.webSearchResult(from: [
            "candidates": [["content": ["parts": [["text": "Jane Doe."]]],
                            "groundingMetadata": ["webSearchQueries": ["ambassador"],
                                                  "groundingChunks": [["web": ["uri": "https://example.org/a", "title": "example.org"]],
                                                                      ["web": ["uri": "https://example.org/a", "title": "example.org"]]]]]]])
        XCTAssertEqual(r.answer, "Jane Doe.")
        XCTAssertEqual(r.sources, [ToolLink(title: "example.org", url: "https://example.org/a")])
        XCTAssertEqual(r.queries, ["ambassador"])
        let b = GeminiClient.webSearchBody(question: "Who?")
        XCTAssertNotNil((b["tools"] as? [[String: Any]])?.first?["google_search"])
    }

    func testTheToolReturnsAnswerAndSources() async throws {
        let i = WebSearchIntegration(search: { q in
            XCTAssertEqual(q, "Who is the German ambassador to Luxembourg?")
            return WebSearchResult(answer: "Jane Doe", sources: [ToolLink(title: "Embassy", url: "https://example.org")])
        }, isConnected: { true }, providerName: { "Claude" })
        let t = try XCTUnwrap(i.tools.first)
        XCTAssertEqual(t.spec.kind, .read)
        let out = try await t.perform(["question": "Who is the German ambassador to Luxembourg?"], nil, nil)
        XCTAssertEqual(out.content["answer"]?.string, "Jane Doe")
        XCTAssertEqual(out.links.first?.url, "https://example.org")
        XCTAssertTrue(out.summary.hasPrefix("Searched the web"))
        XCTAssertTrue(ToolRegistry([i]).validationErrors().isEmpty)
        XCTAssertTrue(BillPersona.systemPrompt(integrations: [i]).contains("web_search"))
    }
}
