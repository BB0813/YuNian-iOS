import Foundation

/// MCP 客户端的错误。所有文案都面向用户可读（UI 直接显示 `errorDescription`）。
enum MCPError: Error, Equatable, LocalizedError {
    case invalidURL
    case httpStatus(Int, String)
    case jsonRPC(code: Int, message: String)
    case invalidResponse(String)
    case timeout
    case cancelled
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "服务地址无效"
        case let .httpStatus(code, detail):
            return detail.isEmpty ? "服务器返回 HTTP \(code)" : "服务器返回 HTTP \(code)：\(detail)"
        case let .jsonRPC(code, message):
            return "MCP 返回错误（\(code)）：\(message)"
        case let .invalidResponse(detail):
            return "服务器响应格式异常：\(detail)"
        case .timeout:
            return "请求超时"
        case .cancelled:
            return "请求已取消"
        case let .network(message):
            return "无法连接服务器：\(message)"
        }
    }
}

/// 极简 MCP 客户端（第 289 轮，BACKLOG B10）。
///
/// ## 协议面（只做 Streamable HTTP，MVP）
/// `initialize` → `notifications/initialized` → `tools/list`（支持 `nextCursor` 翻页）→ `tools/call`。
/// 响应既可能是 `application/json`，也可能是 `text/event-stream`（SSE），由
/// `responses(in:contentType:)` 统一解析。
///
/// ## 为什么不用第三方 SDK
/// 整个协议面只有四个 JSON-RPC 方法，用 `URLSession` + `JSONSerialization` 就够；
/// 仓里的约定是「能用系统 API 就不引库」。
/// `transport` 可注入 —— 单测用闭包喂合成的 `HTTPURLResponse`，不碰真实网络。
struct MCPClient: Sendable {

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    struct Endpoint: Sendable, Equatable {
        let url: URL
        let token: String

        init(url: URL, token: String = "") {
            self.url = url
            self.token = token
        }
    }

    /// 一次会话：服务器给的 `Mcp-Session-Id`（可能没有）+ 协商后的协议版本。
    struct Session: Sendable, Equatable {
        let sessionId: String?
        let protocolVersion: String
    }

    /// 客户端声明的协议版本（2025-03-26 是 Streamable HTTP 定稿的版本）。
    static let latestProtocolVersion = "2025-03-26"

    static let initializeTimeout: TimeInterval = 10
    static let listTimeout: TimeInterval = 10
    /// 工具调用可能触发服务端长操作；30 秒是给模型回合里的等待留的余量。
    static let callTimeout: TimeInterval = 30

    private let transport: Transport

    init(transport: @escaping Transport = { try await URLSession.shared.data(for: $0) }) {
        self.transport = transport
    }

    // MARK: - 协议流程

    /// 建连：`initialize` + `notifications/initialized`。
    func initialize(endpoint: Endpoint) async throws -> Session {
        let params: [String: Any] = [
            "protocolVersion": Self.latestProtocolVersion,
            "capabilities": [:] as [String: Any],
            "clientInfo": ["name": "YuNian iOS", "version": "1.0.0"],
        ]
        let body = Self.requestBody(id: 1, method: "initialize", params: params)
        let (data, http) = try await post(endpoint: endpoint, body: body,
                                          sessionId: nil, protocolVersion: nil,
                                          timeout: Self.initializeTimeout)
        guard let http else { throw MCPError.invalidResponse("服务器没有返回 HTTP 响应") }
        guard (200...299).contains(http.statusCode) else {
            throw MCPError.httpStatus(http.statusCode, Self.errorText(from: data))
        }
        let result = try Self.result(from: data,
                                     contentType: http.value(forHTTPHeaderField: "Content-Type") ?? "",
                                     expectedId: 1)
        let negotiated = (result["protocolVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.latestProtocolVersion
        let sessionId = http.value(forHTTPHeaderField: "Mcp-Session-Id")
        let session = Session(sessionId: sessionId, protocolVersion: negotiated)

        // 规范要求 initialize 之后发一条 initialized 通知；不等响应体，只看状态码。
        let note = Self.requestBody(id: nil, method: "notifications/initialized", params: nil)
        let (noteData, noteHTTP) = try await post(endpoint: endpoint, body: note,
                                                  sessionId: sessionId,
                                                  protocolVersion: negotiated,
                                                  timeout: Self.initializeTimeout)
        if let noteHTTP, !(200...299).contains(noteHTTP.statusCode) {
            throw MCPError.httpStatus(noteHTTP.statusCode, Self.errorText(from: noteData))
        }
        return session
    }

    /// 拉取工具列表（最多翻 5 页，防止坏服务端给死循环 cursor）。
    func listTools(endpoint: Endpoint, session: Session) async throws -> [MCPToolDescriptor] {
        var tools: [MCPToolDescriptor] = []
        var cursor: String?
        var page = 0
        repeat {
            var params: [String: Any] = [:]
            if let cursor { params["cursor"] = cursor }
            let body = Self.requestBody(id: 1, method: "tools/list", params: params)
            let (data, http) = try await post(endpoint: endpoint, body: body,
                                              sessionId: session.sessionId,
                                              protocolVersion: session.protocolVersion,
                                              timeout: Self.listTimeout)
            guard let http else { throw MCPError.invalidResponse("服务器没有返回 HTTP 响应") }
            guard (200...299).contains(http.statusCode) else {
                throw MCPError.httpStatus(http.statusCode, Self.errorText(from: data))
            }
            let result = try Self.result(from: data,
                                         contentType: http.value(forHTTPHeaderField: "Content-Type") ?? "",
                                         expectedId: 1)
            let rawTools = result["tools"] as? [[String: Any]] ?? []
            tools.append(contentsOf: rawTools.compactMap(Self.descriptor(from:)))
            cursor = (result["nextCursor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            page += 1
        } while cursor != nil && page < 5
        return tools
    }

    /// 调用一个工具，返回已经拼好的可读文本（失败时返回约定 JSON `{"ok":false,...}`）。
    func callTool(endpoint: Endpoint,
                  session: Session,
                  name: String,
                  argumentsJson: String) async throws -> String {
        let arguments = Self.argumentsObject(from: argumentsJson)
        let body = Self.requestBody(id: 1, method: "tools/call",
                                    params: ["name": name, "arguments": arguments])
        let (data, http) = try await post(endpoint: endpoint, body: body,
                                          sessionId: session.sessionId,
                                          protocolVersion: session.protocolVersion,
                                          timeout: Self.callTimeout)
        guard let http else { throw MCPError.invalidResponse("服务器没有返回 HTTP 响应") }
        guard (200...299).contains(http.statusCode) else {
            throw MCPError.httpStatus(http.statusCode, Self.errorText(from: data))
        }
        let result = try Self.result(from: data,
                                     contentType: http.value(forHTTPHeaderField: "Content-Type") ?? "",
                                     expectedId: 1)
        return Self.flattenToolResult(result)
    }

    // MARK: - 请求构造

    static func requestBody(id: Int?, method: String, params: Any?) -> Data {
        var obj: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let id { obj["id"] = id }
        if let params { obj["params"] = params }
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
    }

    private func post(endpoint: Endpoint,
                      body: Data,
                      sessionId: String?,
                      protocolVersion: String?,
                      timeout: TimeInterval) async throws -> (Data, HTTPURLResponse?) {
        var request = URLRequest(url: endpoint.url,
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 规范：客户端必须同时接受 JSON 与 SSE 两种响应。
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if !endpoint.token.isEmpty {
            request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        }
        if let sessionId, !sessionId.isEmpty {
            request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
        }
        if let protocolVersion, !protocolVersion.isEmpty {
            request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        }
        do {
            let (data, response) = try await transport(request)
            return (data, response as? HTTPURLResponse)
        } catch let e as MCPError {
            throw e
        } catch let e as URLError where e.code == .timedOut {
            throw MCPError.timeout
        } catch is CancellationError {
            throw MCPError.cancelled
        } catch {
            throw MCPError.network(error.localizedDescription)
        }
    }

    // MARK: - 响应解析（纯函数，可单测）

    /// 把响应体解析成若干 JSON-RPC 消息对象（SSE 时逐个事件取 `data:`）。
    static func responses(in data: Data, contentType: String) -> [[String: Any]] {
        guard contentType.lowercased().contains("text/event-stream") else {
            return jsonObjects(from: data)
        }
        guard let rawText = String(data: data, encoding: .utf8) else { return [] }
        // ⚠️ Swift 里 "\r\n" 是**一个** Character；直接按 "\n" split 拆不开 CRLF。
        // 先归一化行尾（SSE 规范允许 CRLF / LF / CR 三种）。
        let text = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var out: [[String: Any]] = []
        var dataLines: [String] = []

        func flush() {
            guard !dataLines.isEmpty else { return }
            let payload = dataLines.joined(separator: "\n")
            dataLines.removeAll()
            if let payloadData = payload.data(using: .utf8) {
                out.append(contentsOf: jsonObjects(from: payloadData))
            }
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("data:") {
                var value = line.dropFirst(5)
                if value.hasPrefix(" ") { value = value.dropFirst() }
                dataLines.append(String(value))
            }
        }
        flush()
        return out
    }

    static func jsonObjects(from data: Data) -> [[String: Any]] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return [] }
        if let dict = obj as? [String: Any] { return [dict] }
        if let arr = obj as? [Any] { return arr.compactMap { $0 as? [String: Any] } }
        return []
    }

    /// 取 `id == expectedId` 的响应；`error` 转成 `MCPError.jsonRPC`。
    static func result(from data: Data, contentType: String, expectedId: Int) throws -> [String: Any] {
        let messages = responses(in: data, contentType: contentType)
        guard let msg = messages.first(where: { ($0["id"] as? NSNumber)?.intValue == expectedId }) else {
            throw MCPError.invalidResponse("响应里没有找到对应的请求结果")
        }
        if let err = msg["error"] as? [String: Any] {
            let code = (err["code"] as? NSNumber)?.intValue ?? -1
            let message = (err["message"] as? String) ?? "未知错误"
            throw MCPError.jsonRPC(code: code, message: message)
        }
        if let result = msg["result"] as? [String: Any] { return result }
        if msg.keys.contains("result") { return [:] }
        throw MCPError.invalidResponse("响应缺少 result")
    }

    /// 从 `tools/list` 的一项构造描述；缺名字的直接丢弃。
    static func descriptor(from raw: [String: Any]) -> MCPToolDescriptor? {
        guard let name = (raw["name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        let annotations = raw["annotations"] as? [String: Any]
        return MCPToolDescriptor(
            name: name,
            description: (raw["description"] as? String) ?? "",
            inputSchemaJson: normalizeInputSchema(raw["inputSchema"]),
            readOnlyHint: annotations?["readOnlyHint"] as? Bool,
            destructiveHint: annotations?["destructiveHint"] as? Bool
        )
    }

    /// 归一化 `inputSchema`：保证是 JSON 对象且带 `type: "object"`；
    /// 缺 / 非法时退回空对象 schema（宁可参数不可填，也别把非法 JSON 交给模型）。
    static func normalizeInputSchema(_ value: Any?) -> String {
        let defaultSchema = #"{"additionalProperties":false,"properties":{},"type":"object"}"#
        guard let raw = value as? [String: Any], JSONSerialization.isValidJSONObject(raw) else {
            return defaultSchema
        }
        var schema = raw
        if schema["type"] == nil { schema["type"] = "object" }
        guard let data = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return defaultSchema }
        return text
    }

    static func argumentsObject(from json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return obj
    }

    /// 把 `tools/call` 的 result 变成模型能读的一段文字。
    ///
    /// 非文本内容（图片/音频/资源）用方括号占位 —— 模型至少知道「这里有东西」，
    /// 不会因为返回空串而反复重试。
    static func flattenToolResult(_ result: [String: Any]) -> String {
        let items = result["content"] as? [[String: Any]] ?? []
        var parts: [String] = []
        for item in items {
            let type = (item["type"] as? String) ?? ""
            switch type {
            case "text":
                if let t = item["text"] as? String { parts.append(t) }
            case "image":
                parts.append("[图片]")
            case "audio":
                parts.append("[音频]")
            case "resource":
                if let res = item["resource"] as? [String: Any], let t = res["text"] as? String {
                    parts.append(t)
                } else {
                    parts.append("[资源]")
                }
            case "resource_link":
                let uri = (item["uri"] as? String) ?? ""
                let name = (item["name"] as? String) ?? ""
                let head = name.isEmpty ? "链接" : "链接 \(name)"
                parts.append(uri.isEmpty ? "[\(head)]" : "[\(head): \(uri)]")
            default:
                if let t = item["text"] as? String {
                    parts.append(t)
                } else if !type.isEmpty {
                    parts.append("[\(type)]")
                }
            }
        }
        let text = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let isError = result["isError"] as? Bool ?? false
        if isError {
            return Self.errorJSON(text.isEmpty ? "工具返回了错误" : text)
        }
        return text.isEmpty ? "(工具没有返回文本内容)" : text
    }

    /// 约定格式的失败结果（`AgentToolHostImpl` 靠 `"ok":false` 判定失败）。
    static func errorJSON(_ message: String) -> String {
        let obj: [String: Any] = ["ok": false, "error": message]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"\#(message)"}"#
        }
        return text
    }

    static func errorText(from data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
                return msg
            }
            if let msg = obj["message"] as? String { return msg }
        }
        let raw = String(data: data.prefix(240), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw
    }

    /// 统一的错误文案（UI 与日志共用）。
    static func describe(_ error: Error) -> String {
        if let e = error as? MCPError {
            return e.errorDescription ?? "未知错误"
        }
        return error.localizedDescription
    }
}
