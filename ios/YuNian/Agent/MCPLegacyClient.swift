import Foundation

/// 旧版 MCP HTTP+SSE 传输（协议 2024-11-05，第 291 轮，B10 第二期）。
///
/// ## 与 Streamable HTTP 的区别（为什么需要单独一套）
/// ```text
/// Streamable HTTP：POST JSON-RPC → 响应直接在同一次 HTTP 响应里（JSON 或 SSE 流）
/// 旧版 HTTP+SSE  ：GET 打开一条长 SSE 流 → 服务端先发 `event: endpoint`（消息投递 URI）
///                  → 之后每个 JSON-RPC 请求都 POST 到该 URI（返回 202）
///                  → 真正的响应从那条长 SSE 流里以 `event: message` 回来
/// ```
/// 因此它需要**长连接 + 按 id 配对**，不能沿用 `MCPClient` 的一问一答结构。
///
/// ## 可测性
/// 长连接的行来源（`LineStreamFactory`）与 POST（`post`）都可注入；
/// 单测用脚本化的行流 + 合成的 `HTTPURLResponse` 走完整握手，不碰真实网络。
enum MCPLegacySSE {

    /// 长连接的行来源：收到的每一行（不含换行）。
    typealias LineStreamFactory = @Sendable (URLRequest) async throws -> AsyncThrowingStream<String, Error>

    /// 组装一个 SSE 事件（`event:` 缺省时按规范是 `message`）。
    static func parseEvent(event: String?, dataLines: [String]) -> (event: String, data: String)? {
        guard !dataLines.isEmpty else { return nil }
        let name = (event?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        return (name.isEmpty ? "message" : name, dataLines.joined(separator: "\n"))
    }

    /// 服务端 `endpoint` 事件里的 URI 可能是相对的（`/messages?sessionId=x`）→ 相对 GET 的 URL 解析。
    static func resolveEndpoint(_ data: String, relativeTo base: URL) -> URL? {
        let trimmed = data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme != nil, url.host != nil { return url }
        return URL(string: trimmed, relativeTo: base)?.absoluteURL
    }

    /// 生产用：用 `URLSession` 读一条 SSE 长连接。
    ///
    /// `URLSession.bytes(for:)` 在收到响应头后返回；之后逐行产出。
    /// 非 2xx 状态码在这里就抛 `MCPError.httpStatus`（读一小段正文做错误提示）。
    static func defaultLineStream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw MCPError.invalidResponse("服务器没有返回 HTTP 响应")
                    }
                    guard (200...299).contains(http.statusCode) else {
                        var body = Data()
                        for try await byte in bytes {
                            body.append(byte)
                            if body.count >= 600 { break }
                        }
                        throw MCPError.httpStatus(http.statusCode, MCPClient.errorText(from: body))
                    }
                    // ⚠️ 不能用 `bytes.lines`：`AsyncLineSequence` **不产出空行**，
                    // 而 SSE 靠空行分隔事件 —— 少了空行，`endpoint` 事件永远等不到派发
                    // （真机实测卡在「正在连接…」直到超时）。这里按字节自己切行，保留空行。
                    var buffer = Data()
                    for try await byte in bytes {
                        if byte == 0x0A {
                            if buffer.last == 0x0D { buffer.removeLast() }
                            continuation.yield(String(decoding: buffer, as: UTF8.self))
                            buffer.removeAll(keepingCapacity: true)
                        } else {
                            buffer.append(byte)
                        }
                    }
                    if !buffer.isEmpty {
                        continuation.yield(String(decoding: buffer, as: UTF8.self))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// 一条已建立的旧版 HTTP+SSE 连接。
///
/// 线程模型：
/// - `consume` 在后台 Task 里读长连接，把响应按 `id` 交给等待中的 continuation；
/// - `request` 从任意线程调用（MCP 工具处理器在回合线程上同步等待），锁只在读写状态时持有；
/// - 所有 continuation 都必须**恰好 resume 一次**：先 `removeValue` 再 resume，
///   关闭 / 超时 / 投递三条路径互相竞争时只有第一条生效。
final class MCPLegacyConnection: @unchecked Sendable {

    /// 旧版协议版本（2024-11-05 是 HTTP+SSE 传输定稿的版本）。
    static let protocolVersion = "2024-11-05"

    private let serverURL: URL
    private let token: String
    private let post: MCPClient.Transport
    private let lock = NSLock()

    private var endpointURL: URL?
    private var endpointWaiter: CheckedContinuation<URL, Error>?
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var nextId = 1
    private var closedError: Error?
    private var readerTask: Task<Void, Never>?

    private init(serverURL: URL, token: String, post: @escaping MCPClient.Transport) {
        self.serverURL = serverURL
        self.token = token
        self.post = post
    }

    /// 打开长连接并完成 `initialize` + `notifications/initialized`。
    static func connectAndInitialize(
        serverURL: URL,
        token: String,
        post: @escaping MCPClient.Transport = { try await URLSession.shared.data(for: $0) },
        lines: @escaping MCPLegacySSE.LineStreamFactory = MCPLegacySSE.defaultLineStream
    ) async throws -> MCPLegacyConnection {
        var request = URLRequest(url: serverURL, timeoutInterval: 60)
        request.httpMethod = "GET"
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let stream = try await lines(request)

        let connection = MCPLegacyConnection(serverURL: serverURL, token: token, post: post)
        connection.readerTask = Task { await connection.consume(stream) }

        let endpoint = try await connection.waitForEndpoint(timeout: MCPClient.initializeTimeout)
        connection.lock.lock()
        connection.endpointURL = endpoint
        connection.lock.unlock()

        let params: [String: Any] = [
            "protocolVersion": protocolVersion,
            "capabilities": [:] as [String: Any],
            "clientInfo": ["name": "YuNian iOS", "version": "1.0.0"],
        ]
        do {
            _ = try await connection.request(method: "initialize", params: params,
                                             timeout: MCPClient.initializeTimeout)
            try await connection.notify(method: "notifications/initialized")
            return connection
        } catch {
            // 握手失败要把长连接关掉 —— 否则阅读任务与 socket 会一直挂着，
            // 调用方拿到的只是一个 error，没有任何句柄可用来清理。
            connection.close()
            throw error
        }
    }

    // MARK: - 对外操作

    /// 拉取工具列表（支持 `nextCursor` 翻页，最多 5 页）。
    func listTools() async throws -> [MCPToolDescriptor] {
        var tools: [MCPToolDescriptor] = []
        var cursor: String?
        var page = 0
        repeat {
            var params: [String: Any] = [:]
            if let cursor { params["cursor"] = cursor }
            let result = try await request(method: "tools/list", params: params,
                                           timeout: MCPClient.listTimeout)
            let rawTools = result["tools"] as? [[String: Any]] ?? []
            tools.append(contentsOf: rawTools.compactMap(MCPClient.descriptor(from:)))
            cursor = (result["nextCursor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            page += 1
        } while cursor != nil && page < 5
        return tools
    }

    /// 调用工具，返回拼好的可读文本（失败时是 `{"ok":false,...}`）。
    func callTool(name: String, argumentsJson: String) async throws -> String {
        let arguments = MCPClient.argumentsObject(from: argumentsJson)
        let result = try await request(method: "tools/call",
                                       params: ["name": name, "arguments": arguments],
                                       timeout: MCPClient.callTimeout)
        return MCPClient.flattenToolResult(result)
    }

    /// 关闭长连接并让所有等待者立刻失败（不要让人等满超时）。
    func close() {
        let error = MCPError.network("SSE 连接已关闭")
        lock.lock()
        if closedError == nil { closedError = error }
        let waiter = endpointWaiter
        endpointWaiter = nil
        let waiters = pending
        pending.removeAll()
        lock.unlock()
        waiter?.resume(throwing: error)
        for (_, continuation) in waiters {
            continuation.resume(throwing: error)
        }
        readerTask?.cancel()
        readerTask = nil
    }

    // MARK: - JSON-RPC

    /// 当前连接是否还活着（测试/诊断用）。
    var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closedError != nil
    }

    private func request(method: String, params: Any?, timeout: TimeInterval) async throws -> [String: Any] {
        let id: Int = {
            lock.lock(); defer { lock.unlock() }
            let value = nextId
            nextId += 1
            return value
        }()
        let body = MCPClient.requestBody(id: id, method: method, params: params)

        let result: [String: Any] = try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let closedError {
                lock.unlock()
                continuation.resume(throwing: closedError)
                return
            }
            guard let endpointURL else {
                lock.unlock()
                continuation.resume(throwing: MCPError.invalidResponse("尚未收到服务端的 endpoint 事件"))
                return
            }
            pending[id] = continuation
            lock.unlock()

            // 超时兜底：到点还没回包就让这个 id 失败（已 resume 过的不会重复）。
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.failPending(id: id, error: MCPError.timeout)
            }

            Task { [weak self] in
                guard let self else { return }
                do {
                    let (data, response) = try await self.post(
                        self.makePostRequest(url: endpointURL, body: body)
                    )
                    guard let http = response as? HTTPURLResponse else {
                        throw MCPError.invalidResponse("服务器没有返回 HTTP 响应")
                    }
                    guard (200...299).contains(http.statusCode) else {
                        throw MCPError.httpStatus(http.statusCode, MCPClient.errorText(from: data))
                    }
                    // 2xx = 已受理，真正的 JSON-RPC 响应从 SSE 流回来。
                } catch {
                    let mapped: Error = (error as? MCPError) ?? MCPError.network(error.localizedDescription)
                    self.failPending(id: id, error: mapped)
                }
            }
        }
        return result
    }

    private func notify(method: String) async throws {
        let body = MCPClient.requestBody(id: nil, method: method, params: nil)
        lock.lock()
        let endpoint = endpointURL
        lock.unlock()
        guard let endpoint else {
            throw MCPError.invalidResponse("尚未收到服务端的 endpoint 事件")
        }
        let (data, response) = try await post(makePostRequest(url: endpoint, body: body))
        guard let http = response as? HTTPURLResponse else {
            throw MCPError.invalidResponse("服务器没有返回 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw MCPError.httpStatus(http.statusCode, MCPClient.errorText(from: data))
        }
    }

    private func makePostRequest(url: URL, body: Data) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: MCPClient.listTimeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    // MARK: - 长连接读取

    private func waitForEndpoint(timeout: TimeInterval) async throws -> URL {
        let url: URL = try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let endpointURL {
                lock.unlock()
                continuation.resume(returning: endpointURL)
                return
            }
            if let closedError {
                lock.unlock()
                continuation.resume(throwing: closedError)
                return
            }
            endpointWaiter = continuation
            lock.unlock()

            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.failEndpoint(error: MCPError.timeout)
            }
        }
        return url
    }

    private func consume(_ stream: AsyncThrowingStream<String, Error>) async {
        var eventName: String?
        var dataLines: [String] = []

        func dispatch() {
            if let event = MCPLegacySSE.parseEvent(event: eventName, dataLines: dataLines) {
                handle(event: event.event, data: event.data)
            }
            eventName = nil
            dataLines = []
        }

        do {
            for try await line in stream {
                if line.isEmpty {
                    dispatch()
                } else if line.hasPrefix("event:") {
                    // 正常 SSE 用空行分隔事件；若行序列不产出空行（URLSession.bytes.lines
                    // 的行为在不同系统版本上不一致），就在下一个 event: 出现时把上一个派发掉。
                    if !dataLines.isEmpty { dispatch() }
                    eventName = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("data:") {
                    var value = line.dropFirst(5)
                    if value.hasPrefix(" ") { value = value.dropFirst() }
                    if !dataLines.isEmpty, eventName == nil {
                        // 没有 event: 也没有空行分隔时：若已有 data 已是完整 JSON，先派发。
                        let payload = dataLines.joined(separator: "\n")
                        if !MCPClient.jsonObjects(from: Data(payload.utf8)).isEmpty {
                            dispatch()
                        }
                    }
                    dataLines.append(String(value))
                }
                // 其它字段（id: / retry: / 注释）对 JSON-RPC 配对没有用，忽略。
            }
            dispatch()
            close()
        } catch {
            let mapped: Error = (error as? MCPError) ?? MCPError.network(error.localizedDescription)
            failAll(error: mapped)
        }
    }

    private func handle(event: String, data: String) {
        if event == "endpoint" {
            guard let url = MCPLegacySSE.resolveEndpoint(data, relativeTo: serverURL) else {
                failEndpoint(error: MCPError.invalidResponse("服务端给了无法解析的 endpoint：\(data)"))
                return
            }
            lock.lock()
            let waiter = endpointWaiter
            endpointWaiter = nil
            endpointURL = url
            lock.unlock()
            waiter?.resume(returning: url)
            return
        }
        // 其余事件（通常是 message）是 JSON-RPC 响应；按 id 投递。
        for obj in MCPClient.jsonObjects(from: Data(data.utf8)) {
            guard let id = (obj["id"] as? NSNumber)?.intValue else { continue }
            deliver(id: id, message: obj)
        }
    }

    private func deliver(id: Int, message: [String: Any]) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        lock.unlock()
        guard let continuation else { return }
        if let err = message["error"] as? [String: Any] {
            let code = (err["code"] as? NSNumber)?.intValue ?? -1
            let text = (err["message"] as? String) ?? "未知错误"
            continuation.resume(throwing: MCPError.jsonRPC(code: code, message: text))
        } else if let result = message["result"] as? [String: Any] {
            continuation.resume(returning: result)
        } else {
            continuation.resume(returning: [:])
        }
    }

    private func failPending(id: Int, error: Error) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: error)
    }

    private func failEndpoint(error: Error) {
        lock.lock()
        let waiter = endpointWaiter
        endpointWaiter = nil
        lock.unlock()
        waiter?.resume(throwing: error)
    }

    private func failAll(error: Error) {
        lock.lock()
        if closedError == nil { closedError = error }
        let waiter = endpointWaiter
        endpointWaiter = nil
        let waiters = pending
        pending.removeAll()
        lock.unlock()
        waiter?.resume(throwing: error)
        for (_, continuation) in waiters {
            continuation.resume(throwing: error)
        }
    }
}
