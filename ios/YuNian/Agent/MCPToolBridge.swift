import Foundation
import os

/// MCP 会话缓存 + 客户端（`@unchecked Sendable`：锁保护，可被 Rust 回合线程的同步回调与主线程共用）。
///
/// 两种传输的会话分开存：
/// - Streamable HTTP：`MCPClient.Session`（Mcp-Session-Id + 协商版本），无状态，不占连接；
/// - 旧版 HTTP+SSE：`MCPLegacyConnection`（一条长连接），替换 / 清除时必须 `close()`。
final class MCPRuntime: @unchecked Sendable {
    let client: MCPClient
    private let lock = NSLock()
    private var sessions: [String: MCPClient.Session] = [:]
    private var legacyConnections: [String: MCPLegacyConnection] = [:]

    init(client: MCPClient = MCPClient()) {
        self.client = client
    }

    func session(for serverId: String) -> MCPClient.Session? {
        lock.lock(); defer { lock.unlock() }
        return sessions[serverId]
    }

    func setSession(_ session: MCPClient.Session?, for serverId: String) {
        lock.lock(); defer { lock.unlock() }
        if let session {
            sessions[serverId] = session
        } else {
            sessions.removeValue(forKey: serverId)
        }
    }

    func legacyConnection(for serverId: String) -> MCPLegacyConnection? {
        lock.lock(); defer { lock.unlock() }
        return legacyConnections[serverId]
    }

    /// 存一条旧版连接；若替换了旧的，把旧的关掉（避免长连接泄漏）。
    func setLegacyConnection(_ connection: MCPLegacyConnection?, for serverId: String) {
        lock.lock()
        let old = legacyConnections[serverId]
        if let connection {
            legacyConnections[serverId] = connection
        } else {
            legacyConnections.removeValue(forKey: serverId)
        }
        lock.unlock()
        if let old, old !== connection { old.close() }
    }

    /// 清掉某个服务的两种会话（刷新 / 失败重连 / 删除时调用）。
    func clear(serverId: String) {
        lock.lock()
        sessions.removeValue(forKey: serverId)
        let old = legacyConnections.removeValue(forKey: serverId)
        lock.unlock()
        old?.close()
    }
}

/// 同步回调的结果盒（`AgentToolHostImpl.Handler` 是同步的，而 MCP 调用是异步的）。
private final class MCPResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<String, Error>?

    func set(_ result: Result<String, Error>) {
        lock.lock(); value = result; lock.unlock()
    }

    func get() -> Result<String, Error>? {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

/// 把 MCP 工具桥接进 `AgentToolHost` 与 `AgentToolCatalog`（第 289 轮；第 291 轮补旧版 SSE 与 OAuth）。
///
/// ## 数据流
/// 1. `sync(host:repository:)`（主线程）：读配置 + 工具缓存 → 生成 `ToolDefinition` →
///    `AgentToolCatalog.setExtraDefinitions(...)`，并把每个工具的处理器注册进 `AgentToolHostImpl`。
/// 2. `refreshAll(host:repository:)`（异步）：对每个启用的服务按 `transport` 握手并 `tools/list`，
///    写回缓存后重新 `sync`。失败保留旧缓存，只记日志。
/// 3. 回合里模型调用 `mcp__<server>__<tool>` → `AgentToolHostImpl.execute` →
///    同步处理器 → 后台 Task 调 `tools/call` → 信号量等结果 → 返回文本。
///
/// ## ⚠️ 为什么要硬超时
/// Rust 在**回合执行线程**上同步回调宿主；如果 MCP 服务端卡死而这里无限等，
/// 整个回合（包括「停止」按钮想收尾的那条路径）都会挂住。所以调用有
/// `callTimeout`（请求级）+ 一层信号量兜底。
///
/// ## 认证
/// 每次发起调用前经 `MCPOAuth.accessToken` 解析：手填的静态令牌优先，其次 OAuth 令牌
/// （快过期会先刷新）。Streamable HTTP 若收到 401 会强制刷新一次再试。
///
/// ## 工具名
/// `mcp__<server>__<tool>`，统一小写并把非 `[a-z0-9]` 的字符折成 `_`，限长 64；
/// 重名（清洗后撞名 / 同名服务）自动追加 `_2`、`_3`…… 原始工具名保留在闭包里，
/// 调 `tools/call` 时仍用服务端给的原名。
enum MCPToolBridge {

    private static let log = Logger(subsystem: "com.yunian.ai", category: "agent.mcp")

    /// 模型侧工具名上限（OpenAI 兼容接口要求 ≤64）。
    static let maxToolNameLength = 64
    /// 服务名在工具名里最多占多少字符（给工具名留出空间）。
    static let serverLabelMaxLength = 20

    private static let mcpRuntime = MCPRuntime()
    /// 上一次注册进宿主的工具名（换配置时先撤掉旧的）。
    private static var registeredNames: [String] = []

    // MARK: - 名称清洗（纯函数）

    static func slug(_ raw: String, fallback: String) -> String {
        var out = ""
        var lastUnderscore = false
        for ch in raw.lowercased() {
            if (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9") {
                out.append(ch)
                lastUnderscore = false
            } else if !out.isEmpty && !lastUnderscore {
                out.append("_")
                lastUnderscore = true
            }
        }
        while out.hasSuffix("_") { out.removeLast() }
        return out.isEmpty ? fallback : out
    }

    /// 单个工具的基础名（未处理重名）。
    static func baseToolName(serverName: String, toolName: String) -> String {
        let server = String(slug(serverName, fallback: "server").prefix(serverLabelMaxLength))
        let prefix = "mcp__\(server)__"
        let room = max(1, maxToolNameLength - prefix.count)
        let tool = String(slug(toolName, fallback: "tool").prefix(room))
        return prefix + tool
    }

    /// 给一组基础名去重（重名追加 `_2`、`_3`…），并保证不超过 64 字符。
    static func uniqueNames(_ bases: [String]) -> [String] {
        var used: Set<String> = []
        var out: [String] = []
        for base in bases {
            var candidate = base
            var n = 2
            while used.contains(candidate) {
                let suffix = "_\(n)"
                let room = max(1, maxToolNameLength - suffix.count)
                candidate = String(base.prefix(room)) + suffix
                n += 1
            }
            used.insert(candidate)
            out.append(candidate)
        }
        return out
    }

    // MARK: - 定义装配（纯函数）

    struct Entry {
        let server: MCPServerConfig
        let tool: MCPToolDescriptor
        let fullName: String
        let definition: ToolDefinition
    }

    /// 第 292 轮：根据 MCP `annotations` 决定调用前是否要用户确认。
    ///
    /// 只有服务端**明确声明** `readOnlyHint: true` 且没有 `destructiveHint: true` 才直接放行；
    /// 没有标注的工具按「需要确认」处理 —— 外部工具可能写文件/发消息/花钱，宁可不替用户做主。
    static func requiresConfirmation(_ tool: MCPToolDescriptor) -> Bool {
        if tool.destructiveHint == true { return true }
        return tool.readOnlyHint != true
    }

    /// 装配工具定义。
    ///
    /// `disabledToolsByServer` 是用户在服务页逐个关掉的工具（原始工具名）：
    /// 被关掉的工具**不生成定义、不注册处理器**，模型看不到也调不到；
    /// 而且过滤发生在命名之前，所以它不会占用重名后缀（`_2` 之类）的名额。
    static func makeEntries(servers: [MCPServerConfig],
                            toolsByServer: [String: [MCPToolDescriptor]],
                            disabledToolsByServer: [String: Set<String>] = [:]) -> [Entry] {
        var pairs: [(server: MCPServerConfig, tool: MCPToolDescriptor)] = []
        for server in servers where server.enabled {
            let disabled = disabledToolsByServer[server.id] ?? []
            for tool in toolsByServer[server.id] ?? [] where !disabled.contains(tool.name) {
                pairs.append((server, tool))
            }
        }
        let bases = pairs.map { baseToolName(serverName: $0.server.name, toolName: $0.tool.name) }
        let names = uniqueNames(bases)
        return zip(pairs, names).map { pair, name in
            let desc = pair.tool.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = desc.isEmpty ? "（无描述）" : String(desc.prefix(512))
            let definition = ToolDefinition(
                name: name,
                description: "[MCP · \(pair.server.name)] \(summary)",
                parametersJson: pair.tool.inputSchemaJson,
                category: requiresConfirmation(pair.tool) ? .commerce : .custom,
                toolsets: ["mcp"],
                available: true
            )
            return Entry(server: pair.server, tool: pair.tool, fullName: name, definition: definition)
        }
    }

    // MARK: - 装配 / 刷新

    /// 按**缓存**装配工具定义（同步、不联网）。启动时与每次配置变化后调用。
    @MainActor
    static func sync(host: AgentToolHostImpl, repository: ApiConfigRepository) {
        let servers = MCPServerStore.servers(from: repository)
        var toolsByServer: [String: [MCPToolDescriptor]] = [:]
        var disabledByServer: [String: Set<String>] = [:]
        for server in servers where server.enabled {
            toolsByServer[server.id] = MCPServerStore.cachedTools(serverId: server.id, from: repository)
            disabledByServer[server.id] = MCPServerStore.disabledTools(serverId: server.id, from: repository)
        }
        install(host: host, servers: servers, toolsByServer: toolsByServer,
                disabledToolsByServer: disabledByServer)
    }

    /// 联网刷新所有启用服务的工具清单，写回缓存后重新装配。
    /// 任一服务失败不影响其他服务，也不清掉它的旧缓存。
    @MainActor
    static func refreshAll(host: AgentToolHostImpl, repository: ApiConfigRepository) async {
        let servers = MCPServerStore.servers(from: repository)
        for server in servers where server.enabled {
            guard let url = URL(string: server.url) else { continue }
            mcpRuntime.clear(serverId: server.id)
            let token = await MCPOAuth.accessToken(serverId: server.id)
            do {
                let tools: [MCPToolDescriptor]
                if server.transport == MCPServerConfig.sseTransport {
                    let connection = try await MCPLegacyConnection.connectAndInitialize(
                        serverURL: url, token: token
                    )
                    tools = try await connection.listTools()
                    mcpRuntime.setLegacyConnection(connection, for: server.id)
                } else {
                    let endpoint = MCPClient.Endpoint(url: url, token: token)
                    let session = try await mcpRuntime.client.initialize(endpoint: endpoint)
                    tools = try await mcpRuntime.client.listTools(endpoint: endpoint, session: session)
                    mcpRuntime.setSession(session, for: server.id)
                }
                try? MCPServerStore.saveCachedTools(tools, serverId: server.id, to: repository)
                log.info("MCP 服务 \(server.name, privacy: .public) 刷新成功：\(tools.count) 个工具")
            } catch {
                mcpRuntime.clear(serverId: server.id)
                log.warning("刷新 MCP 服务 \(server.name, privacy: .public) 失败：\(MCPClient.describe(error), privacy: .public)")
            }
        }
        sync(host: host, repository: repository)
    }

    /// 「测试连接」（编辑页）：只握手 + 列工具，不写缓存、不注册工具。
    static func probe(server: MCPServerConfig,
                      token: String,
                      client: MCPClient? = nil,
                      legacyPost: @escaping MCPClient.Transport = { try await URLSession.shared.data(for: $0) },
                      legacyLines: @escaping MCPLegacySSE.LineStreamFactory = MCPLegacySSE.defaultLineStream) async throws -> [MCPToolDescriptor] {
        guard let url = URL(string: server.url) else { throw MCPError.invalidURL }
        if server.transport == MCPServerConfig.sseTransport {
            let connection = try await MCPLegacyConnection.connectAndInitialize(
                serverURL: url, token: token, post: legacyPost, lines: legacyLines
            )
            defer { connection.close() }
            return try await connection.listTools()
        }
        let endpoint = MCPClient.Endpoint(url: url, token: token)
        let active = client ?? mcpRuntime.client
        let session = try await active.initialize(endpoint: endpoint)
        return try await active.listTools(endpoint: endpoint, session: session)
    }

    @MainActor
    private static func install(host: AgentToolHostImpl,
                                servers: [MCPServerConfig],
                                toolsByServer: [String: [MCPToolDescriptor]],
                                disabledToolsByServer: [String: Set<String>]) {
        let entries = makeEntries(servers: servers, toolsByServer: toolsByServer,
                                  disabledToolsByServer: disabledToolsByServer)
        for name in registeredNames {
            host.unregister(name)
        }
        for entry in entries {
            let server = entry.server
            let originalName = entry.tool.name
            host.register(entry.fullName) { argsJson, _ in
                execute(server: server, toolName: originalName, argumentsJson: argsJson)
            }
        }
        registeredNames = entries.map(\.fullName)
        AgentToolCatalog.setExtraDefinitions(entries.map(\.definition))
        if !entries.isEmpty {
            log.info("MCP 工具已装配 \(entries.count) 个：\(registeredNames.joined(separator: ", "), privacy: .public)")
        }
    }

    // MARK: - 同步执行（Rust 回合线程回调）

    private static func execute(server: MCPServerConfig,
                                toolName: String,
                                argumentsJson: String) -> String {
        guard let url = URL(string: server.url) else {
            return MCPClient.errorJSON("服务地址无效")
        }
        let mcpRuntime = self.mcpRuntime
        let semaphore = DispatchSemaphore(value: 0)
        let box = MCPResultBox()

        Task.detached(priority: .userInitiated) {
            do {
                let text: String
                if server.transport == MCPServerConfig.sseTransport {
                    text = try await callLegacy(server: server, url: url, toolName: toolName,
                                                argumentsJson: argumentsJson, mcpRuntime: mcpRuntime)
                } else {
                    text = try await callStreamable(server: server, url: url, toolName: toolName,
                                                    argumentsJson: argumentsJson, mcpRuntime: mcpRuntime)
                }
                box.set(.success(text))
            } catch {
                box.set(.failure(error))
            }
            semaphore.signal()
        }

        // 请求级超时（30s）之外再兜一层：重连 + 重试最多跨两次请求。
        if semaphore.wait(timeout: .now() + MCPClient.callTimeout + 20) == .timedOut {
            mcpRuntime.clear(serverId: server.id)
            return MCPClient.errorJSON("MCP 工具调用超时")
        }
        switch box.get() {
        case let .success(text):
            return text
        case let .failure(error):
            return MCPClient.errorJSON(MCPClient.describe(error))
        case .none:
            return MCPClient.errorJSON("MCP 工具没有返回结果")
        }
    }

    /// Streamable HTTP 的一次工具调用（含 404 重握手、401 刷新令牌重试）。
    private static func callStreamable(server: MCPServerConfig, url: URL, toolName: String,
                                       argumentsJson: String,
                                       mcpRuntime: MCPRuntime) async throws -> String {
        let token = await MCPOAuth.accessToken(serverId: server.id)
        let endpoint = MCPClient.Endpoint(url: url, token: token)
        var session = mcpRuntime.session(for: server.id)
        if session == nil {
            let fresh = try await mcpRuntime.client.initialize(endpoint: endpoint)
            mcpRuntime.setSession(fresh, for: server.id)
            session = fresh
        }
        do {
            return try await mcpRuntime.client.callTool(
                endpoint: endpoint, session: session!, name: toolName, argumentsJson: argumentsJson
            )
        } catch let error as MCPError {
            switch error {
            case .httpStatus(404, _):
                // 会话过期：重新握手一次再试。
                mcpRuntime.setSession(nil, for: server.id)
                let fresh = try await mcpRuntime.client.initialize(endpoint: endpoint)
                mcpRuntime.setSession(fresh, for: server.id)
                return try await mcpRuntime.client.callTool(
                    endpoint: endpoint, session: fresh, name: toolName, argumentsJson: argumentsJson
                )
            case .httpStatus(401, _):
                // OAuth 令牌过期：强制刷新后重连重试一次。
                guard let refreshed = await MCPOAuth.forceRefresh(serverId: server.id) else { throw error }
                let retryEndpoint = MCPClient.Endpoint(url: url, token: refreshed)
                mcpRuntime.setSession(nil, for: server.id)
                let fresh = try await mcpRuntime.client.initialize(endpoint: retryEndpoint)
                mcpRuntime.setSession(fresh, for: server.id)
                return try await mcpRuntime.client.callTool(
                    endpoint: retryEndpoint, session: fresh, name: toolName, argumentsJson: argumentsJson
                )
            default:
                throw error
            }
        }
    }

    /// 旧版 HTTP+SSE 的一次工具调用：用缓存的长连接；失败 / 已关闭则重建一次再试。
    private static func callLegacy(server: MCPServerConfig, url: URL, toolName: String,
                                   argumentsJson: String,
                                   mcpRuntime: MCPRuntime) async throws -> String {
        func connect() async throws -> MCPLegacyConnection {
            let token = await MCPOAuth.accessToken(serverId: server.id)
            let connection = try await MCPLegacyConnection.connectAndInitialize(
                serverURL: url, token: token
            )
            mcpRuntime.setLegacyConnection(connection, for: server.id)
            return connection
        }
        let existing = mcpRuntime.legacyConnection(for: server.id)
        let connection: MCPLegacyConnection
        if let existing, !existing.isClosed {
            connection = existing
        } else {
            connection = try await connect()
        }
        do {
            return try await connection.callTool(name: toolName, argumentsJson: argumentsJson)
        } catch {
            // ⚠️ 不自动重试：旧版 SSE 里 POST 已返回 202 而响应丢失时，
            // 我们无法区分「没执行」和「执行了但回包没回来」——重试可能让写操作生效两次。
            // 只把坏掉的长连接清掉（下一次调用会重新握手），错误如实交回模型由它决定。
            mcpRuntime.setLegacyConnection(nil, for: server.id)
            throw error
        }
    }

    /// 供测试/自检用：清掉已注册的状态（生产代码不调用）。
    @MainActor
    static func resetForTesting() {
        registeredNames = []
        AgentToolCatalog.setExtraDefinitions([])
    }
}
