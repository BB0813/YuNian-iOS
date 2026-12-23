import Foundation
import os

/// MCP 会话缓存 + 客户端（`@unchecked Sendable`：锁保护，可被 Rust 回合线程的同步回调与主线程共用）。
final class MCPRuntime: @unchecked Sendable {
    let client: MCPClient
    private let lock = NSLock()
    private var sessions: [String: MCPClient.Session] = [:]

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

/// 把 MCP 工具桥接进 `AgentToolHost` 与 `AgentToolCatalog`（第 289 轮，BACKLOG B10）。
///
/// ## 数据流
/// 1. `sync(host:repository:)`（主线程）：读配置 + 工具缓存 → 生成 `ToolDefinition` →
///    `AgentToolCatalog.setExtraDefinitions(...)`，并把每个工具的处理器注册进 `AgentToolHostImpl`。
/// 2. `refreshAll(host:repository:)`（异步）：对每个启用的服务 `initialize` → `tools/list`，
///    写回缓存后重新 `sync`。失败保留旧缓存，只记日志。
/// 3. 回合里模型调用 `mcp__<server>__<tool>` → `AgentToolHostImpl.execute` →
///    同步处理器 → 后台 Task 调 `tools/call` → 信号量等结果 → 返回文本。
///
/// ## ⚠️ 为什么要硬超时
/// Rust 在**回合执行线程**上同步回调宿主；如果 MCP 服务端卡死而这里无限等，
/// 整个回合（包括「停止」按钮想收尾的那条路径）都会挂住。所以调用有
/// `callTimeout`（请求级）+ 一层信号量兜底。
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

    static func makeEntries(servers: [MCPServerConfig],
                            toolsByServer: [String: [MCPToolDescriptor]]) -> [Entry] {
        var pairs: [(server: MCPServerConfig, tool: MCPToolDescriptor)] = []
        for server in servers where server.enabled {
            for tool in toolsByServer[server.id] ?? [] {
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
                category: .custom,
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
        for server in servers where server.enabled {
            toolsByServer[server.id] = MCPServerStore.cachedTools(serverId: server.id, from: repository)
        }
        install(host: host, servers: servers, toolsByServer: toolsByServer)
    }

    /// 联网刷新所有启用服务的工具清单，写回缓存后重新装配。
    /// 任一服务失败不影响其他服务，也不清掉它的旧缓存。
    @MainActor
    static func refreshAll(host: AgentToolHostImpl, repository: ApiConfigRepository) async {
        let servers = MCPServerStore.servers(from: repository)
        let client = mcpRuntime.client
        for server in servers where server.enabled {
            guard let url = URL(string: server.url) else { continue }
            let endpoint = MCPClient.Endpoint(url: url, token: MCPServerStore.token(for: server.id))
            do {
                let session = try await client.initialize(endpoint: endpoint)
                let tools = try await client.listTools(endpoint: endpoint, session: session)
                try? MCPServerStore.saveCachedTools(tools, serverId: server.id, to: repository)
                mcpRuntime.setSession(session, for: server.id)
                log.info("MCP 服务 \(server.name, privacy: .public) 刷新成功：\(tools.count) 个工具")
            } catch {
                mcpRuntime.setSession(nil, for: server.id)
                log.warning("刷新 MCP 服务 \(server.name, privacy: .public) 失败：\(MCPClient.describe(error), privacy: .public)")
            }
        }
        sync(host: host, repository: repository)
    }

    /// 「测试连接」（编辑页）：只握手 + 列工具，不写缓存、不注册工具。
    static func probe(server: MCPServerConfig,
                      token: String,
                      client: MCPClient? = nil) async throws -> (session: MCPClient.Session, tools: [MCPToolDescriptor]) {
        guard let url = URL(string: server.url) else { throw MCPError.invalidURL }
        let endpoint = MCPClient.Endpoint(url: url, token: token)
        let active = client ?? mcpRuntime.client
        let session = try await active.initialize(endpoint: endpoint)
        let tools = try await active.listTools(endpoint: endpoint, session: session)
        return (session, tools)
    }

    @MainActor
    private static func install(host: AgentToolHostImpl,
                                servers: [MCPServerConfig],
                                toolsByServer: [String: [MCPToolDescriptor]]) {
        let entries = makeEntries(servers: servers, toolsByServer: toolsByServer)
        for name in registeredNames {
            host.unregister(name)
        }
        for entry in entries {
            let token = MCPServerStore.token(for: entry.server.id)
            let server = entry.server
            let originalName = entry.tool.name
            host.register(entry.fullName) { argsJson, _ in
                execute(server: server, token: token, toolName: originalName, argumentsJson: argsJson)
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
                                token: String,
                                toolName: String,
                                argumentsJson: String) -> String {
        guard let url = URL(string: server.url) else {
            return MCPClient.errorJSON("服务地址无效")
        }
        let endpoint = MCPClient.Endpoint(url: url, token: token)
        let mcpRuntime = self.mcpRuntime
        let semaphore = DispatchSemaphore(value: 0)
        let box = MCPResultBox()

        Task.detached(priority: .userInitiated) {
            do {
                var session = mcpRuntime.session(for: server.id)
                if session == nil {
                    let fresh = try await mcpRuntime.client.initialize(endpoint: endpoint)
                    mcpRuntime.setSession(fresh, for: server.id)
                    session = fresh
                }
                do {
                    let text = try await mcpRuntime.client.callTool(
                        endpoint: endpoint, session: session!,
                        name: toolName, argumentsJson: argumentsJson
                    )
                    box.set(.success(text))
                } catch let error as MCPError {
                    // 规范：会话过期时服务端回 404；重新握手一次再试。
                    if case .httpStatus(404, _) = error {
                        mcpRuntime.setSession(nil, for: server.id)
                        let fresh = try await mcpRuntime.client.initialize(endpoint: endpoint)
                        mcpRuntime.setSession(fresh, for: server.id)
                        let text = try await mcpRuntime.client.callTool(
                            endpoint: endpoint, session: fresh,
                            name: toolName, argumentsJson: argumentsJson
                        )
                        box.set(.success(text))
                    } else {
                        throw error
                    }
                }
            } catch {
                box.set(.failure(error))
            }
            semaphore.signal()
        }

        // 请求级超时（30s）之外再兜一层：重连 + 重试最多跨两次请求。
        if semaphore.wait(timeout: .now() + MCPClient.callTimeout + 20) == .timedOut {
            mcpRuntime.setSession(nil, for: server.id)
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

    /// 供测试/自检用：清掉已注册的状态（生产代码不调用）。
    @MainActor
    static func resetForTesting() {
        registeredNames = []
        AgentToolCatalog.setExtraDefinitions([])
    }
}
