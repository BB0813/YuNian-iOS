import Foundation

/// MCP（Model Context Protocol）服务配置与本地存储（第 289 轮，BACKLOG B10）。
///
/// ## 存哪
/// - **配置**：`app_meta` 的 `mcp.servers`（JSON 数组）。不新增表、不改 schema、
///   也不往 `settings_json` 里塞键 —— 引擎不认识 MCP，工具由宿主（iOS）直接提供，
///   Rust 只拿到 `ToolDefinition` 并在需要时回调 `AgentToolHost`。
/// - **访问令牌**：钥匙串 `mcp_token_<serverId>`，与 API Key 同一套存取路径。
///   明文 Token 绝不落 `app_meta`，也不进备份。
/// - **工具清单缓存**：`app_meta` 的 `mcp.tools.<serverId>`。没有缓存时该服务
///   等价于「还没连过」，启动时只按缓存装配，后台再刷新。
///
/// ## 为什么先只有 `http`
/// MCP 现行规范（2025-03-26）的「Streamable HTTP」是唯一要求的传输；
/// 旧版 HTTP+SSE 留作第二期，配置里保留 `transport` 字段，将来新增取值不用换结构。
struct MCPServerConfig: Codable, Equatable, Identifiable, Sendable {

    var id: String
    var name: String
    var url: String
    /// 目前只有 `"http"`（Streamable HTTP）或 `"sse"`（旧版 HTTP+SSE）。
    var transport: String
    var enabled: Bool
    /// OAuth 预注册客户端 ID（第 292 轮）。留空 = 走动态客户端注册；填了则跳过 DCR。
    var oauthClientId: String? = nil
    /// OAuth scope 覆盖（空格分隔）。留空 = 用受保护资源元数据里的 `scopes_supported`。
    var oauthScope: String? = nil
    /// OAuth 授权方式（第 293 轮）：nil / `"authorization_code"`（默认）或 `"client_credentials"`。
    var oauthGrant: String? = nil
    /// 手填授权端点（跳过元数据发现；第 293 轮）。
    var oauthAuthorizationEndpoint: String? = nil
    /// 手填令牌端点（跳过元数据发现；第 293 轮）。
    var oauthTokenEndpoint: String? = nil

    static let oauthGrantCode = "authorization_code"
    static let oauthGrantClientCredentials = "client_credentials"

    static func normalizeGrant(_ raw: String?) -> String {
        let value = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value == oauthGrantClientCredentials ? oauthGrantClientCredentials : oauthGrantCode
    }

    static let httpTransport = "http"
    /// 旧版 HTTP+SSE（协议 2024-11-05）。
    static let sseTransport = "sse"

    static let knownTransports = [httpTransport, sseTransport]

    static func transportTitle(_ raw: String) -> String {
        raw == sseTransport ? "旧版 SSE" : "Streamable HTTP"
    }

    static func normalizeTransport(_ raw: String) -> String {
        raw == sseTransport ? sseTransport : httpTransport
    }

    init(id: String = UUID().uuidString,
         name: String,
         url: String,
         transport: String = MCPServerConfig.httpTransport,
         enabled: Bool = true,
         oauthClientId: String? = nil,
         oauthScope: String? = nil,
         oauthGrant: String? = nil,
         oauthAuthorizationEndpoint: String? = nil,
         oauthTokenEndpoint: String? = nil) {
        self.id = id
        self.name = name
        self.url = url
        self.transport = transport
        self.enabled = enabled
        self.oauthClientId = oauthClientId
        self.oauthScope = oauthScope
        self.oauthGrant = oauthGrant
        self.oauthAuthorizationEndpoint = oauthAuthorizationEndpoint
        self.oauthTokenEndpoint = oauthTokenEndpoint
    }
}

/// MCP 服务的一项工具（`tools/list` 的结果，也是缓存的最小单位）。
struct MCPToolDescriptor: Codable, Equatable, Sendable {
    var name: String
    var description: String
    /// 已归一化的 JSON Schema 字符串（保证是一个 JSON 对象）。
    var inputSchemaJson: String
    /// MCP tool annotations（2025-03-26）：服务端声明只读 / 破坏性提示。
    /// 旧缓存里没有这两个字段 → 解码为 nil → 按「非只读、需确认」处理（安全默认）。
    var readOnlyHint: Bool? = nil
    var destructiveHint: Bool? = nil
}

/// MCP 配置的校验与归一化（纯函数，便于单测）。
enum MCPServerValidation {

    static let maxNameLength = 40
    static let maxURLLength = 2000

    /// 名称去首尾空白；空名给一个可读的兜底（保存时仍要求非空，见 `error`）。
    static func cleanName(_ raw: String) -> String {
        String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxNameLength))
    }

    /// 地址去首尾空白与末尾多余的 `/`。
    static func cleanURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") && s.count > "https://".count { s.removeLast() }
        return String(s.prefix(maxURLLength))
    }

    /// 校验并返回**可读的错误文案**；通过返回 nil。
    ///
    /// 只接受 http / https —— 本地 `.localhost` 调试也走 http，所以不强制 https；
    /// 但 file:// / ftp:// 之类不是 MCP 传输，一律拒绝。
    static func error(name: String, url: String) -> String? {
        let n = cleanName(name)
        if n.isEmpty { return "请填写服务名称" }
        let u = cleanURL(url)
        if u.isEmpty { return "请填写服务地址" }
        guard let parsed = URL(string: u),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host, !host.isEmpty
        else {
            return "服务地址需要是 http:// 或 https:// 开头的完整地址"
        }
        if u.contains(where: { $0.isWhitespace }) {
            return "服务地址里不能有空格"
        }
        return nil
    }
}

/// MCP 配置 / 缓存 / 令牌的读写（`app_meta` + 钥匙串）。
enum MCPServerStore {

    static let serversKey = "mcp.servers"
    static let toolsCachePrefix = "mcp.tools."
    /// 单个工具的禁用名单（按服务存，值为 JSON 字符串数组，元素是服务端原始工具名）。
    ///
    /// 为什么按服务 id 存而不是塞进 `MCPServerConfig`：
    /// 配置会被「测试连接 → 保存」整条覆盖，也会被 JSON 导入重写；
    /// 禁用状态是用户对本机工具的独立选择，不该跟着配置字段一起被覆盖或丢失。
    /// 存的是**服务端原始工具名**，不是清洗后的 `mcp__…` 全名 ——
    /// 服务改名后全名会变，但工具本身还是同一个。
    static let disabledToolsPrefix = "mcp.disabled_tools."
    static let tokenKeyPrefix = "mcp_token_"

    // MARK: - 服务配置

    /// 读配置。优先按自有数组解；解不了再交给 `MCPConfigAdapter` 宽容解码
    /// （别的客户端 / 备份里导出来的标准形状），都认不得才当未配置。
    static func servers(from repo: ApiConfigRepository) -> [MCPServerConfig] {
        guard let raw = try? repo.metaValue(forKey: serversKey),
              let data = raw.data(using: .utf8)
        else { return [] }
        if let decoded = try? JSONDecoder().decode([MCPServerConfig].self, from: data) {
            return decoded
        }
        return MCPConfigAdapter.decode(data)?.servers ?? []
    }

    static func save(_ servers: [MCPServerConfig], to repo: ApiConfigRepository) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(servers)
        guard let text = String(data: data, encoding: .utf8) else { return }
        try repo.setMetaValue(text, forKey: serversKey)
    }

    // MARK: - 工具缓存

    static func cachedTools(serverId: String, from repo: ApiConfigRepository) -> [MCPToolDescriptor] {
        guard let raw = try? repo.metaValue(forKey: toolsCachePrefix + serverId),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([MCPToolDescriptor].self, from: data)
        else { return [] }
        return decoded
    }

    static func saveCachedTools(_ tools: [MCPToolDescriptor],
                                serverId: String,
                                to repo: ApiConfigRepository) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(tools)
        guard let text = String(data: data, encoding: .utf8) else { return }
        try repo.setMetaValue(text, forKey: toolsCachePrefix + serverId)
    }

    static func removeCachedTools(serverId: String, from repo: ApiConfigRepository) {
        try? repo.setMetaValue(nil, forKey: toolsCachePrefix + serverId)
    }

    // MARK: - 单个工具开关

    /// 某服务被用户关闭的工具名集合（原始工具名）。没配过 / 坏数据 = 空集合（全部启用）。
    static func disabledTools(serverId: String, from repo: ApiConfigRepository) -> Set<String> {
        guard let raw = try? repo.metaValue(forKey: disabledToolsPrefix + serverId),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(decoded)
    }

    /// 保存某服务的禁用名单；空集合 = 删除这个键（保持 `app_meta` 干净）。
    static func saveDisabledTools(_ names: Set<String>,
                                  serverId: String,
                                  to repo: ApiConfigRepository) throws {
        if names.isEmpty {
            try? repo.setMetaValue(nil, forKey: disabledToolsPrefix + serverId)
            return
        }
        let data = try JSONEncoder().encode(names.sorted())
        guard let text = String(data: data, encoding: .utf8) else { return }
        try repo.setMetaValue(text, forKey: disabledToolsPrefix + serverId)
    }

    /// 切换单个工具的启用状态。
    static func setTool(_ toolName: String,
                        enabled: Bool,
                        serverId: String,
                        to repo: ApiConfigRepository) throws {
        var names = disabledTools(serverId: serverId, from: repo)
        if enabled {
            names.remove(toolName)
        } else {
            names.insert(toolName)
        }
        try saveDisabledTools(names, serverId: serverId, to: repo)
    }

    // MARK: - 令牌

    static func tokenKey(serverId: String) -> String {
        tokenKeyPrefix + serverId
    }

    /// 读取令牌；钥匙串不可用（未签名模拟器 / 条目损坏）一律按空串处理。
    static func token(for serverId: String) -> String {
        KeychainStore.string(for: tokenKey(serverId: serverId)) ?? ""
    }

    /// 写令牌。空串 = 删除该服务的令牌（与 `app_meta` 的「空即删键」同语义）。
    static func setToken(_ token: String?, for serverId: String) throws {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let key = tokenKey(serverId: serverId)
        if trimmed.isEmpty {
            _ = KeychainStore.remove(key)
        } else {
            try KeychainStore.set(trimmed, for: key)
        }
    }

    /// 删除服务时的清理：静态令牌 + OAuth 令牌 + 工具缓存 + 单个工具开关。
    static func purge(serverId: String, from repo: ApiConfigRepository) {
        _ = KeychainStore.remove(tokenKey(serverId: serverId))
        MCPOAuthStore.clear(serverId: serverId)
        removeCachedTools(serverId: serverId, from: repo)
        try? repo.setMetaValue(nil, forKey: disabledToolsPrefix + serverId)
    }

    // MARK: - 外部配置导入（适配层）

    /// 导入一段外部 MCP 配置 JSON（标准 `mcpServers` 形状 / 自有数组），
    /// 按 id 或名字合并进现有配置；`headers.Authorization` 里的 Bearer 令牌进钥匙串。
    @discardableResult
    static func importJSON(_ raw: String, into repo: ApiConfigRepository) throws -> MCPConfigAdapter.Result {
        guard let data = raw.data(using: .utf8), let decoded = MCPConfigAdapter.decode(data) else {
            throw MCPError.invalidResponse("不是可识别的 MCP 配置 JSON")
        }
        var existing = servers(from: repo)
        for server in decoded.servers {
            if let index = existing.firstIndex(where: {
                $0.id == server.id
                    || $0.name.caseInsensitiveCompare(server.name) == .orderedSame
            }) {
                existing[index] = server
            } else {
                existing.append(server)
            }
            if let token = decoded.tokens[server.id] {
                try? setToken(token, for: server.id)
            }
        }
        try save(existing, to: repo)
        return decoded
    }
}
