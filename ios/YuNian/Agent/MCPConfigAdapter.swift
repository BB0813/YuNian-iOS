import Foundation

/// MCP 配置格式适配层（第 291 轮，B10 第二期）。
///
/// ## 为什么需要
/// 目前没有 Android 侧的 MCP 配置源码（见 `ENGINE-ANALYSIS.md`），
/// 但用户很可能从别的客户端 / 备份里拿到一份「标准形状」的 MCP 配置 JSON。
/// 这里做**宽容解码**：认得常见的几种形状就收下，认不得的（stdio 本地子进程）明确跳过。
///
/// ## 支持的形状（按优先级）
/// 1. 自有数组：`[{"id","name","url","transport","enabled"}]`
/// 2. `{"mcpServers": {"<名字>": {"url": "...", "transport": "sse"}}}`（Claude Desktop 风格）
/// 3. `{"mcp_servers": ...}`（数组或字典，同上）
/// 4. 顶层就是 `{"<名字>": {"url": "..."}}` 的字典
///
/// 字段别名：`url` / `serverUrl` / `endpoint`；`transport` / `type`（`sse` → 旧版 SSE，
/// 其余 → Streamable HTTP）；`disabled: true` 或不含 `enabled` 的默认为启用。
/// 需要 `command` 的 stdio 条目在 iOS 上无法运行（没有子进程环境），**跳过并计数**。
enum MCPConfigAdapter {

    struct Result: Equatable {
        var servers: [MCPServerConfig]
        /// 从 `headers.Authorization: Bearer xxx` 提取的令牌（serverId → token），由调用方存钥匙串。
        var tokens: [String: String]
        /// 没能导入的条目（名字 + 原因）。
        var skipped: [String]
    }

    static func decode(_ data: Data) -> Result? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }

        // 1) 自有数组
        if let array = obj as? [[String: Any]] {
            return decodeArray(array)
        }
        guard let dict = obj as? [String: Any] else { return nil }

        // 2) 标准包装
        if let nested = dict["mcpServers"] {
            return decodeContainer(nested)
        }
        if let nested = dict["mcp_servers"] {
            return decodeContainer(nested)
        }
        // 4) 顶层 map（每个值都是一个服务对象）
        if dict.values.contains(where: { $0 is [String: Any] }) {
            return decodeContainer(dict)
        }
        return nil
    }

    private static func decodeContainer(_ value: Any) -> Result? {
        if let dict = value as? [String: [String: Any]] {
            var result = Result(servers: [], tokens: [:], skipped: [])
            for (name, raw) in dict.sorted(by: { $0.key < $1.key }) {
                var copy = raw
                if copy["name"] == nil { copy["name"] = name }
                if let entry = decodeEntry(copy) {
                    if let token = entry.token { result.tokens[entry.server.id] = token }
                    result.servers.append(entry.server)
                } else {
                    result.skipped.append(name)
                }
            }
            return result
        }
        if let array = value as? [[String: Any]] {
            return decodeArray(array)
        }
        return nil
    }

    private static func decodeArray(_ array: [[String: Any]]) -> Result {
        var result = Result(servers: [], tokens: [:], skipped: [])
        for raw in array {
            if let entry = decodeEntry(raw) {
                if let token = entry.token { result.tokens[entry.server.id] = token }
                result.servers.append(entry.server)
            } else if let name = (raw["name"] as? String) ?? (raw["id"] as? String) {
                result.skipped.append(name)
            }
        }
        return result
    }

    private static func decodeEntry(_ raw: [String: Any]) -> (server: MCPServerConfig, token: String?)? {
        // stdio（command）条目在 iOS 上跑不了
        if let command = raw["command"] as? String, !command.isEmpty { return nil }
        if let args = raw["args"] as? [Any], !args.isEmpty, raw["url"] == nil { return nil }

        let urlString = firstString(raw, keys: ["url", "serverUrl", "server_url", "endpoint", "httpUrl"])
        guard let rawURL = urlString,
              let cleaned = MCPServerValidation.cleanURL(rawURL) as String?,
              MCPServerValidation.error(name: "x", url: cleaned) == nil
        else { return nil }

        let name = MCPServerValidation.cleanName(
            (raw["name"] as? String) ?? (raw["id"] as? String) ?? ""
        )
        guard !name.isEmpty else { return nil }

        let transport = normalizeTransport(firstString(raw, keys: ["transport", "type"]))
        let enabled: Bool = {
            if let value = raw["enabled"] as? Bool { return value }
            if let value = raw["disabled"] as? Bool { return !value }
            return true
        }()
        let id: String = {
            if let value = raw["id"] as? String, !value.isEmpty { return value }
            return UUID().uuidString
        }()
        let server = MCPServerConfig(id: id, name: name, url: cleaned,
                                     transport: transport, enabled: enabled)

        var token: String?
        if let headers = raw["headers"] as? [String: Any] {
            for (key, value) in headers where key.lowercased() == "authorization" {
                if let text = value as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespaces)
                    if trimmed.lowercased().hasPrefix("bearer ") {
                        let value = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                        if !value.isEmpty { token = value }
                    }
                }
            }
        }
        return (server, token)
    }

    private static func firstString(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private static func normalizeTransport(_ raw: String?) -> String {
        let value = (raw ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        switch value {
        case "sse", "http+sse", "http_sse", "legacy-sse":
            return MCPServerConfig.sseTransport
        default:
            // "http" / "streamable-http" / "streamable_http" / "" / 未知 → Streamable HTTP
            return MCPServerConfig.httpTransport
        }
    }
}
