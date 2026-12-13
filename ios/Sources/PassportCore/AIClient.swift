import Foundation

public enum AIProvider: String, CaseIterable, Codable, Identifiable, Sendable {
    case deepSeek, qwen, miniMax, glm, openAI, anthropic, gemini, custom

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .deepSeek: return "DeepSeek"
        case .qwen: return "通义千问"
        case .miniMax: return "MiniMax"
        case .glm: return "智谱 GLM"
        case .openAI: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .gemini: return "Google Gemini"
        case .custom: return "自定义网关"
        }
    }

    public var endpoint: String {
        switch self {
        case .deepSeek: return "https://api.deepseek.com"
        case .qwen: return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .miniMax: return "https://api.minimax.cn/v1"
        case .glm: return "https://open.bigmodel.cn/api/paas/v4"
        case .openAI: return "https://api.openai.com/v1"
        case .anthropic: return "https://api.anthropic.com"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        case .custom: return ""
        }
    }

    public var defaultModel: String {
        switch self {
        case .deepSeek: return "deepseek-chat"
        case .qwen: return "qwen-plus"
        case .miniMax: return "MiniMax-Text-01"
        case .glm: return "glm-4-plus"
        case .openAI: return "gpt-4o-mini"
        case .anthropic: return "claude-sonnet-4-20250514"
        case .gemini: return "gemini-2.5-flash"
        case .custom: return ""
        }
    }
}

public struct AIMessage: Codable, Equatable, Sendable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

public struct AIConnection: Codable, Equatable, Sendable {
    public var provider: AIProvider
    public var baseURL: String
    public var model: String

    public init(provider: AIProvider, baseURL: String, model: String) {
        self.provider = provider
        self.baseURL = baseURL
        self.model = model
    }

    public var isLocalHTTP: Bool {
        guard provider == .custom,
              let parts = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "http",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil else { return false }
        return Self.isLocalHost(host)
    }

    public var authority: String? {
        guard let parts = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil else { return nil }
        let defaultPort: Int
        switch scheme {
        case "https":
            defaultPort = 443
        case "http":
            guard provider == .custom, Self.isLocalHost(host) else { return nil }
            defaultPort = 80
        default:
            return nil
        }
        return host.lowercased() + ":" + String(parts.port ?? defaultPort)
    }

    private static func isLocalHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        if host == "localhost" || host == "::1" || host == "127.0.0.1" { return true }
        if host.hasSuffix(".local"), host.count > 6 { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
                  let value = Int(part), (0...255).contains(value) else { return nil }
            return value
        }
        guard octets.count == 4 else { return false }
        let (a, b) = (octets[0], octets[1])
        if a == 127 || a == 10 { return true }
        if a == 192 && b == 168 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        return false
    }
}

public struct AIClient: Sendable {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 45
            config.timeoutIntervalForResource = 180
            self.session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        }
    }

    public static func key(_ input: String) throws -> String {
        var key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.count >= 2, key.first == key.last, key.first == "\"" || key.first == "'" {
            key = String(key.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if key.lowercased().hasPrefix("bearer ") {
            key = String(key.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) && $0 != 34 && $0 != 39 }) else {
            throw WireError.invalid("请粘贴 API Key 本身")
        }
        return key
    }

    public func verify(_ connection: AIConnection, key: String) async throws -> String {
        let larger = [AIProvider.qwen, .miniMax, .glm].contains(connection.provider)
        return try await complete(connection, key: key, system: "你是连接测试助手。",
                                  prompt: "只回复：连接成功", maxTokens: larger ? 1024 : 64, temperature: 0)
    }

    public func complete(_ conn: AIConnection, key: String, system: String, prompt: String,
                         maxTokens: Int = 1200, temperature: Double = 0.2, jsonObject: Bool = false) async throws -> String {
        try await complete(conn, key: key, system: system,
                           messages: [AIMessage(role: "user", content: prompt)],
                           maxTokens: maxTokens, temperature: temperature, jsonObject: jsonObject)
    }

    public func complete(_ conn: AIConnection, key: String, system: String, messages: [AIMessage],
                         maxTokens: Int = 1600, temperature: Double = 0.2, jsonObject: Bool = false) async throws -> String {
        let request = try makeRequest(conn, key: key, system: system, messages: messages,
                                      maxTokens: maxTokens, temperature: temperature,
                                      jsonObject: jsonObject, stream: false)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw WireError.invalid("服务没有返回 HTTP 响应") }
        guard (200..<300).contains(http.statusCode) else {
            throw httpError(statusCode: http.statusCode, data: data, secretKey: key)
        }
        return try parse(data, provider: conn.provider, secretKey: key)
    }

    public func stream(_ conn: AIConnection, key: String, system: String, messages: [AIMessage],
                       maxTokens: Int = 1600, temperature: Double = 0.2) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let request = try makeRequest(conn, key: key, system: system, messages: messages,
                                                  maxTokens: maxTokens, temperature: temperature,
                                                  jsonObject: false, stream: true)
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw WireError.invalid("服务没有返回 HTTP 响应")
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        var errorData = Data()
                        for try await byte in bytes {
                            if errorData.count < 16_384 { errorData.append(byte) }
                        }
                        throw httpError(statusCode: http.statusCode, data: errorData, secretKey: key)
                    }

                    var yieldedAny = false
                    var sawSSE = false
                    var fallbackBuffer = ""

                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty { continue }
                        if !sawSSE && fallbackBuffer.isEmpty &&
                            (trimmed.hasPrefix("data:") || trimmed.hasPrefix("event:") ||
                             trimmed.hasPrefix(":") || trimmed.hasPrefix("id:") || trimmed.hasPrefix("retry:")) {
                            sawSSE = true
                        }
                        if sawSSE {
                            guard trimmed.hasPrefix("data:") else { continue }
                            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            if payload.isEmpty || payload == "[DONE]" { continue }
                            let delta = try extractStreamDelta(Data(payload.utf8), provider: conn.provider, secretKey: key)
                            if !delta.isEmpty {
                                yieldedAny = true
                                continuation.yield(delta)
                            }
                        } else {
                            fallbackBuffer.append(line)
                            fallbackBuffer.append("\n")
                        }
                    }

                    if !sawSSE {
                        let raw = fallbackBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !raw.isEmpty {
                            let text = try extract(Data(raw.utf8), provider: conn.provider,
                                                   streaming: false, secretKey: key)
                            if !text.isEmpty {
                                yieldedAny = true
                                continuation.yield(text)
                            }
                        }
                    }

                    guard yieldedAny else {
                        throw WireError.invalid("模型没有返回正文，请检查模型 ID")
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func makeRequest(_ conn: AIConnection, key: String, system: String, messages: [AIMessage],
                             maxTokens: Int, temperature: Double, jsonObject: Bool, stream: Bool) throws -> URLRequest {
        guard conn.authority != nil,
              var url = URLComponents(string: conn.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw WireError.invalid("请输入有效的 HTTPS API 地址")
        }
        let model = conn.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw WireError.invalid("请填写模型 ID") }
        guard !messages.isEmpty else { throw WireError.invalid("消息列表不能为空") }

        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let auth: String?
        if conn.isLocalHTTP && trimmedKey.isEmpty {
            auth = nil
        } else {
            auth = try Self.key(key)
        }

        var base = url.path
        while base.hasSuffix("/") { base.removeLast() }
        let hasSystem = !system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        var fields: [String: Any]
        var headers: [String: String] = [:]
        switch conn.provider {
        case .anthropic:
            url.path = base.hasSuffix("/messages") ? base : base.hasSuffix("/v1") ? base + "/messages" : base + "/v1/messages"
            let anthropicMessages: [[String: String]] = messages.map { message in
                ["role": message.role == "assistant" ? "assistant" : "user", "content": message.content]
            }
            fields = [
                "model": model,
                "max_tokens": maxTokens,
                "temperature": temperature,
                "messages": anthropicMessages
            ]
            if hasSystem { fields["system"] = system }
            if stream { fields["stream"] = true }
            if let auth { headers["x-api-key"] = auth }
            headers["anthropic-version"] = "2023-06-01"

        case .gemini:
            let geminiModel = model.hasPrefix("models/") ? String(model.dropFirst(7)) : model
            guard !geminiModel.contains("/"), !geminiModel.isEmpty else { throw WireError.invalid("Gemini 模型 ID 无效") }
            if stream {
                if base.hasSuffix(":streamGenerateContent") {
                    url.path = base
                } else if base.hasSuffix(":generateContent") {
                    url.path = String(base.dropLast(":generateContent".count)) + ":streamGenerateContent"
                } else {
                    url.path = base + (base.hasSuffix("/models") ? "/" : "/models/") + geminiModel + ":streamGenerateContent"
                }
                var items = url.queryItems ?? []
                if !items.contains(where: { $0.name == "alt" }) {
                    items.append(URLQueryItem(name: "alt", value: "sse"))
                }
                url.queryItems = items
            } else {
                url.path = base.hasSuffix(":generateContent") ? base :
                    base + (base.hasSuffix("/models") ? "/" : "/models/") + geminiModel + ":generateContent"
            }
            let contents: [[String: Any]] = messages.map { message in
                let role = (message.role == "assistant" || message.role == "model") ? "model" : "user"
                return ["role": role, "parts": [["text": message.content]]]
            }
            fields = [
                "contents": contents,
                "generationConfig": ["temperature": temperature, "maxOutputTokens": maxTokens]
            ]
            if hasSystem {
                fields["systemInstruction"] = ["parts": [["text": system]]]
            }
            if let auth { headers["x-goog-api-key"] = auth }

        default:
            url.path = base.hasSuffix("/chat/completions") ? base : base + "/chat/completions"
            let useStream = stream || conn.provider == .qwen
            let miniMaxM3 = conn.provider == .miniMax && model.hasPrefix("MiniMax-M3")
            var payloadMessages: [[String: String]] = []
            if hasSystem {
                payloadMessages.append(["role": "system", "content": system])
            }
            for message in messages {
                let role: String
                switch message.role {
                case "assistant": role = "assistant"
                case "system": role = "system"
                default: role = "user"
                }
                payloadMessages.append(["role": role, "content": message.content])
            }
            fields = [
                "model": model,
                "stream": useStream,
                "messages": payloadMessages,
                "temperature": temperature
            ]
            fields[miniMaxM3 ? "max_completion_tokens" : "max_tokens"] = maxTokens
            if jsonObject && !useStream && (conn.provider == .deepSeek || conn.provider == .openAI) {
                fields["response_format"] = ["type": "json_object"]
            }
            if let auth { headers["Authorization"] = "Bearer " + auth }
        }

        guard let endpoint = url.url else { throw WireError.invalid("API 路径无效") }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(stream ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        return request
    }

    private func parse(_ data: Data, provider: AIProvider, secretKey: String) throws -> String {
        let raw = String(decoding: data, as: UTF8.self)
        let events = raw.split(whereSeparator: \.isNewline).filter {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("data:")
        }
        var answer = ""
        if !events.isEmpty {
            for event in events {
                let trimmed = event.trimmingCharacters(in: .whitespaces)
                let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload.isEmpty || payload == "[DONE]" { continue }
                answer += try extractStreamDelta(Data(payload.utf8), provider: provider, secretKey: secretKey)
            }
        } else {
            answer = try extract(data, provider: provider, streaming: false, secretKey: secretKey)
        }
        let result = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw WireError.invalid("模型没有返回正文，请检查模型 ID") }
        return result
    }

    private func extract(_ data: Data, provider: AIProvider, streaming: Bool, secretKey: String) throws -> String {
        if streaming {
            return try extractStreamDelta(data, provider: provider, secretKey: secretKey)
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WireError.invalid("模型返回格式无效")
        }
        if let error = apiError(from: obj, secretKey: secretKey) { throw error }
        switch provider {
        case .anthropic:
            return (obj["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
        case .gemini:
            return extractGeminiParts(obj)
        default:
            let choice = (obj["choices"] as? [[String: Any]])?.first
            let message = choice?["message"] as? [String: Any]
            if let text = message?["content"] as? String { return text }
            return (message?["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
        }
    }

    private func extractStreamDelta(_ data: Data, provider: AIProvider, secretKey: String) throws -> String {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WireError.invalid("模型返回格式无效")
        }
        if let error = apiError(from: obj, secretKey: secretKey) { throw error }
        switch provider {
        case .anthropic:
            if let type = obj["type"] as? String {
                guard type == "content_block_delta" else { return "" }
                let delta = obj["delta"] as? [String: Any]
                if delta?["type"] as? String == "thinking_delta" { return "" }
                return delta?["text"] as? String ?? ""
            }
            return (obj["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
        case .gemini:
            return extractGeminiParts(obj)
        default:
            let choice = (obj["choices"] as? [[String: Any]])?.first
            if let delta = choice?["delta"] as? [String: Any] {
                if let text = delta["content"] as? String { return text }
                return (delta["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
            }
            if let message = choice?["message"] as? [String: Any] {
                if let text = message["content"] as? String { return text }
                return (message["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
            }
            return ""
        }
    }

    private func extractGeminiParts(_ obj: [String: Any]) -> String {
        let choice = (obj["candidates"] as? [[String: Any]])?.first
        let content = choice?["content"] as? [String: Any]
        return (content?["parts"] as? [[String: Any]])?
            .filter { $0["thought"] as? Bool != true }
            .compactMap { $0["text"] as? String }
            .joined() ?? ""
    }

    private func apiError(from obj: [String: Any], secretKey: String) -> WireError? {
        let hasErrorObject = obj["error"] != nil || (obj["type"] as? String) == "error"
        let hasBaseRespError = ((obj["base_resp"] as? [String: Any])?["status_code"] as? Int ?? 0) != 0
        guard hasErrorObject || hasBaseRespError else { return nil }
        if let detail = extractErrorMessage(from: obj, secretKey: secretKey) {
            return .invalid("模型服务拒绝请求：\(detail)")
        }
        return .invalid("模型服务拒绝请求，请核对连接设置")
    }

    private func httpError(statusCode: Int, data: Data, secretKey: String) -> WireError {
        let hint: String
        switch statusCode {
        case 400: hint = "请求参数或模型 ID 有误"
        case 401: hint = "API Key 无效或未授权"
        case 403: hint = "没有该模型或接口的访问权限"
        case 404: hint = "接口路径或模型 ID 不存在"
        case 429: hint = "请求过于频繁或额度不足"
        case 500...599: hint = "模型服务端暂时不可用，请稍后重试"
        default: hint = "请检查地址、模型 ID 和密钥"
        }

        let parsedObj: [String: Any]?
        if let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            parsedObj = dict
        } else if let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            parsedObj = array.first
        } else {
            parsedObj = nil
        }
        if let obj = parsedObj, let detail = extractErrorMessage(from: obj, secretKey: secretKey) {
            return .invalid("连接返回 HTTP \(statusCode)（\(hint)）：\(detail)")
        }
        return .invalid("连接返回 HTTP \(statusCode)，\(hint)")
    }

    private func extractErrorMessage(from obj: [String: Any], secretKey: String) -> String? {
        let raw: String?
        if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
            raw = msg
        } else if let err = obj["error"] as? String {
            raw = err
        } else if let errList = obj["error"] as? [[String: Any]], let msg = errList.first?["message"] as? String {
            raw = msg
        } else if let msg = obj["message"] as? String {
            raw = msg
        } else if let baseResp = obj["base_resp"] as? [String: Any], let msg = baseResp["status_msg"] as? String {
            raw = msg
        } else {
            raw = nil
        }
        guard let raw else { return nil }
        let sanitized = sanitize(raw, secretKey: secretKey)
        return sanitized.isEmpty ? nil : sanitized
    }

    private func sanitize(_ message: String, secretKey: String) -> String {
        var cleaned = message
        let candidates = [
            secretKey.trimmingCharacters(in: .whitespacesAndNewlines),
            (try? Self.key(secretKey)) ?? ""
        ]
        for secret in candidates where !secret.isEmpty {
            cleaned = cleaned.replacingOccurrences(of: secret, with: "[已隐藏密钥]")
        }
        cleaned = cleaned
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if cleaned.count > 160 {
            cleaned = String(cleaned.prefix(160)) + "…"
        }
        return cleaned
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
