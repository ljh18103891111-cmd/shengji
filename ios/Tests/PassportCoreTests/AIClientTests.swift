import Foundation
@testable import PassportCore
import XCTest

final class AIClientTests: XCTestCase {
    func testAllProvidersUseExpectedProtocolsAgainstMock() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAPI.self]
        let client = AIClient(session: URLSession(configuration: config))
        for provider in AIProvider.allCases {
            let connection = AIConnection(provider: provider, baseURL: "https://mock.test/\(provider.rawValue)",
                                          model: provider == .miniMax ? "MiniMax-M3.1-Flash" : "mock-model")
            let response = try await client.verify(connection, key: "mock-key")
            XCTAssertEqual(response, "连接成功", provider.label)
        }
    }

    func testRejectsInsecureEndpointAndBadKey() async throws {
        let client = AIClient()
        do {
            _ = try await client.verify(AIConnection(provider: .custom, baseURL: "http://mock.test", model: "model"), key: "key")
            XCTFail("Insecure address should be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("HTTPS"))
        }
        XCTAssertThrowsError(try AIClient.key("key\ninvalid"))
        XCTAssertEqual(try AIClient.key("\"Bearer good-key\""), "good-key")
    }

    func testDefaultModelsMatchSpecification() {
        XCTAssertEqual(AIProvider.deepSeek.defaultModel, "deepseek-chat")
        XCTAssertEqual(AIProvider.qwen.defaultModel, "qwen-plus")
        XCTAssertEqual(AIProvider.miniMax.defaultModel, "MiniMax-Text-01")
        XCTAssertEqual(AIProvider.glm.defaultModel, "glm-4-plus")
        XCTAssertEqual(AIProvider.openAI.defaultModel, "gpt-4o-mini")
        XCTAssertEqual(AIProvider.anthropic.defaultModel, "claude-sonnet-4-20250514")
        XCTAssertEqual(AIProvider.gemini.defaultModel, "gemini-2.5-flash")
        XCTAssertEqual(AIProvider.custom.defaultModel, "")
    }

    func testCustomLocalHTTPAllowedWhilePublicHTTPAndOtherProvidersRejected() async throws {
        let localAllowed = [
            "http://127.0.0.1:11434/v1",
            "http://localhost:8080/v1",
            "http://[::1]:11434/v1",
            "http://10.0.0.5:8000/v1",
            "http://192.168.1.42:11434/v1",
            "http://172.16.0.1:8000/v1",
            "http://172.31.255.2:8000/v1",
            "http://macbook.local:11434/v1"
        ]
        for url in localAllowed {
            let customConn = AIConnection(provider: .custom, baseURL: url, model: "llama3")
            XCTAssertNotNil(customConn.authority, "Expected local custom HTTP allowed: \(url)")
            XCTAssertTrue(customConn.isLocalHTTP, "Expected isLocalHTTP true: \(url)")

            let openAIConn = AIConnection(provider: .openAI, baseURL: url, model: "gpt-4o-mini")
            XCTAssertNil(openAIConn.authority, "Expected non-custom HTTP rejected: \(url)")
        }

        let publicRejected = [
            "http://example.com/v1",
            "http://mock.test/v1",
            "http://172.15.0.1/v1",
            "http://172.32.0.1/v1",
            "http://192.169.1.1/v1",
            "http://.local/v1"
        ]
        for url in publicRejected {
            let conn = AIConnection(provider: .custom, baseURL: url, model: "model")
            XCTAssertNil(conn.authority, "Expected public HTTP rejected: \(url)")
        }

        // Verify local custom HTTP works end-to-end with optional empty key
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamingMockAPI.self]
        let client = AIClient(session: URLSession(configuration: config))
        let localConn = AIConnection(provider: .custom, baseURL: "http://127.0.0.1:11434/v1", model: "qwen2.5")
        let reply = try await client.complete(localConn, key: "", system: "系统",
                                              messages: [AIMessage(role: "user", content: "你好")])
        XCTAssertEqual(reply, "本地模型回复")

        // Verify public HTTPS still rejects empty key
        let remoteConn = AIConnection(provider: .custom, baseURL: "https://stream.test/openai", model: "gpt-4o-mini")
        do {
            _ = try await client.complete(remoteConn, key: "", system: "系统",
                                          messages: [AIMessage(role: "user", content: "你好")])
            XCTFail("Empty key on HTTPS endpoint should fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("API Key"))
        }
    }

    func testMultiTurnMessagesPayloadsAndNoVendorHacks() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamingMockAPI.self]
        let client = AIClient(session: URLSession(configuration: config))
        let turns = [
            AIMessage(role: "user", content: "我今天去了哪？"),
            AIMessage(role: "assistant", content: "你去了公园。"),
            AIMessage(role: "user", content: "几点去的？")
        ]

        // OpenAI-compatible (DeepSeek): verifies multi-turn & absence of hardcoded thinking hack
        let deepSeek = AIConnection(provider: .deepSeek, baseURL: "https://stream.test/multiturn-openai", model: "deepseek-chat")
        let dsAnswer = try await client.complete(deepSeek, key: "sk-test", system: "日记助手", messages: turns)
        XCTAssertEqual(dsAnswer, "三点半")

        // Anthropic: verifies top-level system & user/assistant messages
        let anthropic = AIConnection(provider: .anthropic, baseURL: "https://stream.test/multiturn-anthropic", model: "claude-sonnet-4-20250514")
        let claudeAnswer = try await client.complete(anthropic, key: "sk-ant", system: "日记助手", messages: turns)
        XCTAssertEqual(claudeAnswer, "三点半")

        // Gemini: verifies systemInstruction & user/model roles
        let gemini = AIConnection(provider: .gemini, baseURL: "https://stream.test/multiturn-gemini", model: "gemini-2.5-flash")
        let geminiAnswer = try await client.complete(gemini, key: "g-key", system: "日记助手", messages: turns)
        XCTAssertEqual(geminiAnswer, "三点半")
    }

    func testSSEStreamingAcrossOpenAIAnthropicGeminiAndNonSSEFallback() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamingMockAPI.self]
        let client = AIClient(session: URLSession(configuration: config))
        let turns = [AIMessage(role: "user", content: "总结今天")]

        // 1. OpenAI-compatible SSE
        let openAI = AIConnection(provider: .openAI, baseURL: "https://stream.test/sse-openai", model: "gpt-4o-mini")
        var openAIChunks: [String] = []
        for try await chunk in client.stream(openAI, key: "sk-1", system: "助手", messages: turns) {
            openAIChunks.append(chunk)
        }
        XCTAssertEqual(openAIChunks, ["今天", " ", "不错"])

        // 2. Anthropic SSE (ignores message_start & thinking_delta, yields content_block_delta)
        let anthropic = AIConnection(provider: .anthropic, baseURL: "https://stream.test/sse-anthropic", model: "claude-sonnet-4-20250514")
        var anthropicChunks: [String] = []
        for try await chunk in client.stream(anthropic, key: "sk-ant", system: "助手", messages: turns) {
            anthropicChunks.append(chunk)
        }
        XCTAssertEqual(anthropicChunks, ["早安", "世界"])

        // 3. Gemini SSE (:streamGenerateContent?alt=sse, ignores thought == true)
        let gemini = AIConnection(provider: .gemini, baseURL: "https://stream.test/sse-gemini", model: "gemini-2.5-flash")
        var geminiChunks: [String] = []
        for try await chunk in client.stream(gemini, key: "g-key", system: "助手", messages: turns) {
            geminiChunks.append(chunk)
        }
        XCTAssertEqual(geminiChunks, ["第一段", "第二段"])

        // 4. Fallback when proxy returns non-SSE single JSON body
        let fallback = AIConnection(provider: .custom, baseURL: "https://stream.test/sse-fallback", model: "proxy-model")
        var fallbackChunks: [String] = []
        for try await chunk in client.stream(fallback, key: "sk-proxy", system: "助手", messages: turns) {
            fallbackChunks.append(chunk)
        }
        XCTAssertEqual(fallbackChunks, ["单次响应正文"])
    }

    func testHTTPErrorSanitizesSecretKeyAndProvidesHint() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamingMockAPI.self]
        let client = AIClient(session: URLSession(configuration: config))
        let secret = "sk-super-secret-9999"
        let conn = AIConnection(provider: .openAI, baseURL: "https://stream.test/error-401", model: "gpt-4o-mini")

        do {
            _ = try await client.complete(conn, key: secret, system: "sys", prompt: "hi")
            XCTFail("Expected HTTP 401 error")
        } catch {
            let msg = error.localizedDescription
            XCTAssertTrue(msg.contains("HTTP 401"), msg)
            XCTAssertTrue(msg.contains("API Key"), msg)
            XCTAssertFalse(msg.contains(secret), "Secret key must be sanitized: \(msg)")
            XCTAssertTrue(msg.contains("[已隐藏密钥]"), msg)
        }

        do {
            for try await _ in client.stream(conn, key: secret, system: "sys",
                                             messages: [AIMessage(role: "user", content: "hi")]) {}
            XCTFail("Expected streaming HTTP 401 error")
        } catch {
            let msg = error.localizedDescription
            XCTAssertTrue(msg.contains("HTTP 401"), msg)
            XCTAssertFalse(msg.contains(secret), "Secret key must be sanitized in stream error: \(msg)")
        }
    }

    private final class MockAPI: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "mock.test" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url, let providerName = url.pathComponents.dropFirst().first,
                  let provider = AIProvider(rawValue: providerName) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            XCTAssertEqual(request.httpMethod, "POST")
            let payload = (try? JSONSerialization.jsonObject(with: body())) as? [String: Any]
            XCTAssertNotNil(payload)
            let response: String
            switch provider {
            case .anthropic:
                XCTAssertEqual(url.path, "/anthropic/v1/messages")
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "mock-key")
                XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
                response = #"{"content":[{"type":"text","text":"连接成功"}]}"#
            case .gemini:
                XCTAssertEqual(url.path, "/gemini/models/mock-model:generateContent")
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "mock-key")
                response = #"{"candidates":[{"content":{"parts":[{"text":"连接成功"}]}}]}"#
            default:
                XCTAssertEqual(url.path, "/\(provider.rawValue)/chat/completions")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer mock-key")
                if provider == .qwen {
                    XCTAssertEqual(payload?["stream"] as? Bool, true)
                    response = """
                    data: {"choices":[{"delta":{"content":"连接"}}]}

                    data: {"choices":[{"delta":{"content":"成功"}}]}

                    data: [DONE]
                    """
                } else {
                    if provider == .miniMax { XCTAssertEqual(payload?["max_completion_tokens"] as? Int, 1_024) }
                    response = #"{"choices":[{"message":{"content":"连接成功"}}]}"#
                }
            }
            let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(response.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        private func body() -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            return data
        }
    }

    private final class StreamingMockAPI: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == "stream.test" || request.url?.host == "127.0.0.1"
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let payload = (try? JSONSerialization.jsonObject(with: body())) as? [String: Any]
            var statusCode = 200
            var contentType = "application/json"
            let chunks: [String]

            if url.host == "127.0.0.1" {
                XCTAssertEqual(url.path, "/v1/chat/completions")
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                chunks = [#"{"choices":[{"message":{"content":"本地模型回复"}}]}"#]
            } else {
                let route = url.pathComponents.dropFirst().first ?? ""
                switch route {
                case "multiturn-openai":
                    XCTAssertNil(payload?["thinking"])
                    XCTAssertNil(payload?["reasoning_split"])
                    let msgs = payload?["messages"] as? [[String: String]]
                    XCTAssertEqual(msgs?.map { $0["role"] }, ["system", "user", "assistant", "user"])
                    XCTAssertEqual(msgs?.map { $0["content"] }, ["日记助手", "我今天去了哪？", "你去了公园。", "几点去的？"])
                    chunks = [#"{"choices":[{"message":{"content":"三点半"}}]}"#]

                case "multiturn-anthropic":
                    XCTAssertEqual(payload?["system"] as? String, "日记助手")
                    let msgs = payload?["messages"] as? [[String: String]]
                    XCTAssertEqual(msgs?.map { $0["role"] }, ["user", "assistant", "user"])
                    XCTAssertEqual(msgs?.map { $0["content"] }, ["我今天去了哪？", "你去了公园。", "几点去的？"])
                    chunks = [#"{"content":[{"type":"text","text":"三点半"}]}"#]

                case "multiturn-gemini":
                    let sys = payload?["systemInstruction"] as? [String: Any]
                    let sysParts = sys?["parts"] as? [[String: String]]
                    XCTAssertEqual(sysParts?.first?["text"], "日记助手")
                    let contents = payload?["contents"] as? [[String: Any]]
                    XCTAssertEqual(contents?.compactMap { $0["role"] as? String }, ["user", "model", "user"])
                    chunks = [#"{"candidates":[{"content":{"parts":[{"thought":true,"text":"思考中"},{"text":"三点半"}]}}]}"#]

                case "sse-openai":
                    XCTAssertEqual(payload?["stream"] as? Bool, true)
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
                    contentType = "text/event-stream"
                    chunks = [
                        "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}\n\n",
                        "data: {\"choices\":[{\"delta\":{\"content\":\"今天\"}}]}\n\n",
                        "data: {\"choices\":[{\"delta\":{\"content\":\" \"}}]}\n\n",
                        "data: {\"choices\":[{\"delta\":{\"content\":\"不错\"}}]}\n\n",
                        "data: [DONE]\n\n"
                    ]

                case "sse-anthropic":
                    XCTAssertEqual(payload?["stream"] as? Bool, true)
                    XCTAssertEqual(url.path, "/sse-anthropic/v1/messages")
                    contentType = "text/event-stream"
                    chunks = [
                        "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\"}}\n\n",
                        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"隐藏\"}}\n\n",
                        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"早安\"}}\n\n",
                        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"世界\"}}\n\n",
                        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
                    ]

                case "sse-gemini":
                    XCTAssertEqual(url.path, "/sse-gemini/models/gemini-2.5-flash:streamGenerateContent")
                    let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                    XCTAssertEqual(queryItems?.first(where: { $0.name == "alt" })?.value, "sse")
                    contentType = "text/event-stream"
                    chunks = [
                        "data: {\"candidates\":[{\"content\":{\"parts\":[{\"thought\":true,\"text\":\"内部思考\"},{\"text\":\"第一段\"}]}}]}\n\n",
                        "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"第二段\"}]}}]}\n\n"
                    ]

                case "sse-fallback":
                    chunks = [#"{"choices":[{"message":{"content":"单次响应正文"}}]}"#]

                case "error-401":
                    statusCode = 401
                    chunks = [#"{"error":{"message":"Incorrect API key provided: sk-super-secret-9999"}}"#]

                default:
                    statusCode = 404
                    chunks = [#"{"error":{"message":"not found"}}"#]
                }
            }

            let http = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": contentType])!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: Data(chunk.utf8))
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        private func body() -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            return data
        }
    }
}
