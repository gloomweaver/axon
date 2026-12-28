import Foundation
import Testing

@testable import AxonEngine

private final class FallbackSpy: Brain, @unchecked Sendable {
    var called = 0
    func chat(_: [Message], tools _: [Tool]) async throws -> Message {
        called += 1
        return Message(role: "assistant", content: "handled locally")
    }
    func look(_: String, _: String) async throws -> String { "" }
}

@Suite struct OpenRouterTests {
    @Test func privacyGuardScrubsPIIAndSecretsAndRestoresOnlyNonSecrets() {
        let g = PrivacyGuard(username: "alice", fullName: "Alice Smith", homeDir: "/Users/alice")
        var session = PrivacyGuard.Session()
        let raw = "Hi Alice Smith, email alice@example.com or call +1 555-234-5678 from 192.168.1.42 at /Users/alice/notes.txt with key sk-or-v1-abcdefghijklmnopqrstuvwxyz123456 and url https://x.test/cb?token=supersecret999"
        let scrubbed = g.scrub(raw, session: &session)

        #expect(!scrubbed.contains("Alice Smith"))
        #expect(!scrubbed.contains("/Users/alice"))
        #expect(!scrubbed.contains("alice@example.com"))
        #expect(!scrubbed.contains("555-234-5678"))
        #expect(!scrubbed.contains("192.168.1.42"))
        #expect(!scrubbed.contains("sk-or-v1-"))
        #expect(!scrubbed.contains("supersecret999"))
        #expect(scrubbed.contains("[EMAIL_1]"))
        #expect(scrubbed.contains("[PHONE_1]"))
        #expect(scrubbed.contains("[IP_1]"))
        #expect(scrubbed.contains("[SECRET_1]"))

        // Non-secret placeholders restore cleanly; secrets NEVER restore.
        let restored = session.restore("Reply to [EMAIL_1] with [SECRET_1]")
        #expect(restored.contains("alice@example.com"))
        #expect(restored.contains("[SECRET_1]"))
        #expect(!restored.contains("sk-or-v1-"))
    }

    @Test func openRouterEnforcesZDRStripsImagesAndMemoriesAndRestoresToolCalls() async throws {
        var sentBody: JSON?
        let mock = OpenRouter(
            model: "openrouter/anthropic/claude-sonnet-4.5",
            think: true,
            guarder: PrivacyGuard(username: "alice", fullName: "Alice Smith", homeDir: "/Users/alice"),
            keyProvider: { "test-key" },
            transport: { req in
                sentBody = try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? JSON
                let reply: JSON = [
                    "choices": [[
                        "message": [
                            "role": "assistant",
                            "content": "",
                            "reasoning": "checked target",
                            "tool_calls": [[
                                "id": "call_1",
                                "type": "function",
                                "function": [
                                    "name": "type",
                                    "arguments": #"{"text":"[EMAIL_1]"}"#,
                                ],
                            ]],
                        ] as JSON,
                    ]],
                    "usage": ["prompt_tokens": 100, "completion_tokens": 20],
                ]
                return (try JSONSerialization.data(withJSONObject: reply), 200)
            }
        )

        var msg = Message(role: "user", content: "Email bob@company.org about /Users/alice/report.pdf")
        msg.images = ["BASE64_SCREENSHOT_DATA"]
        msg.notes = "PERSONAL MEMORY: secret home address"
        let out = try await mock.chat([msg], tools: [Tool(name: "type", description: "type", schema: [:])])

        let body = try #require(sentBody)
        let provider = try #require(body["provider"] as? JSON)
        #expect(provider["zdr"] as? Bool == true)
        #expect(provider["data_collection"] as? String == "deny")

        let wire = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        #expect(!wire.contains("BASE64_SCREENSHOT_DATA"))
        #expect(!wire.contains("PERSONAL MEMORY"))
        #expect(!wire.contains("bob@company.org"))
        #expect(!wire.contains("/Users/alice"))

        #expect(out.calls.count == 1)
        #expect(out.calls[0].name == "type")
        #expect(out.calls[0].args["text"] as? String == "bob@company.org")
    }

    @Test func openRouterFallsBackLocallyForSensitiveContexts() async throws {
        let fallback = FallbackSpy()
        var cloudCalled = false
        let router = OpenRouter(
            model: "openrouter/openai/gpt-4.1",
            fallback: fallback,
            keyProvider: { "test-key" },
            transport: { _ in cloudCalled = true; return (Data(), 200) }
        )

        var secretMsg = Message(role: "tool", content: "Window 1Password")
        secretMsg.secret = true
        let r1 = try await router.chat([secretMsg], tools: [])
        #expect(r1.content == "handled locally" && fallback.called == 1 && !cloudCalled)

        let secureFieldMsg = Message(role: "tool", content: "#44 SecureTextField (secure)")
        let r2 = try await router.chat([secureFieldMsg], tools: [])
        #expect(r2.content == "handled locally" && fallback.called == 2 && !cloudCalled)
    }
}
