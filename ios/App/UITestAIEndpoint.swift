#if DEBUG
import Foundation

final class UITestAIEndpoint: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let json = try? JSONSerialization.jsonObject(with: body()),
              let object = json as? [String: Any], let messages = object["messages"] as? [[String: String]],
              let prompt = messages.last?["content"], let system = messages.first?["content"] else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let streaming = object["stream"] as? Bool ?? false
        let content: String
        if system.contains("段落编号从1开始") {
            if prompt.hasPrefix("写这一天的整体回顾") {
                content = prompt.contains("[原始段落 1 · ") && prompt.contains("个人记录：按时间整理了录音。")
                    ? #"{"headline":"模拟每日回顾已生成","summary":"今日回顾引用了小时总结。","highlights":[{"text":"当天的模拟重点","paragraph":1,"quote":"今天下午","kind":"event"}],"actionItems":[{"title":"下午3点去二楼会议室带电脑","dueHint":"今天 15:00","paragraph":1,"quote":"今天下午3点开会"}]}"#
                    : #"{"summary":"日总结缺少小时来源","highlights":[]}"#
            } else {
                content = #"{"headline":"模拟总结已生成并保存","summary":"按时间整理了录音。","personalSummary":"按时间整理了录音。","backgroundSummary":"","highlights":[{"text":"模拟重点","detail":"可定位到原始转录。","paragraph":1,"quote":"今天下午","kind":"event"}],"actionItems":[{"title":"明天10点出发别忘带充电器","dueHint":"明天 10:00","paragraph":2,"quote":"别忘了带充电器"}]}"#
            }
        } else {
            let userMessages = messages.filter { $0["role"] == "user" }
            let count: Int
            if userMessages.count > 1 {
                count = userMessages.count
            } else {
                let turns = prompt.components(separatedBy: "\n\n所选日期的转录资料：").first ?? ""
                let legacy = turns.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("用户：") }.count
                count = max(1, legacy)
            }
            content = "模拟回复，当前对话第 \(count) 问"
        }

        if streaming {
            let headers = ["Content-Type": "text/event-stream"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let mid = content.index(content.startIndex, offsetBy: content.count / 2)
            for chunk in [String(content[..<mid]), String(content[mid...])] where !chunk.isEmpty {
                let payload = try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": chunk]]]])
                var line = Data("data: ".utf8)
                line.append(payload)
                line.append(Data("\n\n".utf8))
                client?.urlProtocol(self, didLoad: line)
            }
            client?.urlProtocol(self, didLoad: Data("data: [DONE]\n\n".utf8))
            client?.urlProtocolDidFinishLoading(self)
        } else {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            let data = try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]])
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    private func body() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var output = Data()
        var bytes = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = stream.read(&bytes, maxLength: bytes.count)
            guard count > 0 else { break }
            output.append(contentsOf: bytes.prefix(count))
        }
        return output
    }
}
#endif
