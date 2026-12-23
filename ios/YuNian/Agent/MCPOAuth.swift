import Foundation
import CryptoKit
import AuthenticationServices
import UIKit

/// MCP 的 OAuth 2.1 登录（第 291 轮，B10 第二期）。
///
/// ## 流程（MCP 规范要求的发现链）
/// ```text
/// 1. 受保护资源元数据：GET {origin}/.well-known/oauth-protected-resource[/{path}]
///      → authorization_servers
/// 2. 授权服务器元数据：GET {issuer}/.well-known/oauth-authorization-server
///      → authorization_endpoint / token_endpoint / registration_endpoint
/// 3. 动态客户端注册（RFC 7591）：POST registration_endpoint → client_id
/// 4. 授权码 + PKCE（S256）：ASWebAuthenticationSession 打开 authorization_endpoint
/// 5. 回调拿 code → POST token_endpoint 换 access_token / refresh_token
/// ```
/// 令牌（含 client_id / token_endpoint 以便刷新）整包存钥匙串 `mcp_oauth_<serverId>`；
/// 用户手动填的静态令牌优先于 OAuth（`MCPServerStore.token` 非空时不走 OAuth）。
enum MCPOAuth {

    /// 回调 scheme，与 Info.plist 的 CFBundleURLSchemes 一致。
    static let callbackScheme = "yunian-mcp"
    static let redirectURI = "yunian-mcp://oauth/callback"

    // MARK: - 数据结构

    struct Tokens: Codable, Equatable, Sendable {
        var accessToken: String
        var refreshToken: String?
        var expiresAtMs: Int64?
        var tokenType: String
        var clientId: String?
        var tokenEndpoint: String?
        /// RFC 8707 的资源指示器（MCP 服务地址）；刷新令牌时一并回传。
        var resource: String?
        /// 本次授权使用的 scope（客户端凭据刷新时复用）。
        var scope: String?

        var hasRefresh: Bool {
            !(refreshToken ?? "").isEmpty && !(tokenEndpoint ?? "").isEmpty && !(clientId ?? "").isEmpty
        }
    }

    struct ProtectedResource: Equatable, Sendable {
        var resource: String?
        var authorizationServers: [URL]
        var scopesSupported: [String]?
    }

    struct ServerMetadata: Equatable, Sendable {
        var issuer: String?
        var authorizationEndpoint: URL
        var tokenEndpoint: URL
        var registrationEndpoint: URL?
    }

    // MARK: - 纯函数（可单测）

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// PKCE：`verifier` = 32 字节随机数的 base64url；`challenge` = SHA256(verifier) 的 base64url。
    static func makePKCE() -> (verifier: String, challenge: String) {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = base64URL(Data(bytes))
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        return (verifier, challenge)
    }

    static func randomState() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    static func percentEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func formBody(_ pairs: [(String, String)]) -> Data {
        Data(pairs.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }.joined(separator: "&").utf8)
    }

    static func parseQueryItems(_ url: URL) -> [String: String] {
        var out: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            if let value = item.value { out[item.name] = value }
        }
        return out
    }

    /// 解析回调 URL：校验 state，取出 code；服务端返回 error 时给出可读原因。
    static func authorizationCode(from callback: URL, expectedState: String) throws -> String {
        let items = parseQueryItems(callback)
        if let error = items["error"], !error.isEmpty {
            let desc = items["error_description"] ?? ""
            throw MCPError.network("授权被拒绝：\(error)\(desc.isEmpty ? "" : "（\(desc)）")")
        }
        guard let state = items["state"], state == expectedState else {
            throw MCPError.invalidResponse("OAuth 回调的 state 不匹配")
        }
        guard let code = items["code"], !code.isEmpty else {
            throw MCPError.invalidResponse("OAuth 回调里没有授权码")
        }
        return code
    }

    static func authorizationURL(base: URL,
                                 clientId: String,
                                 redirectURI: String,
                                 codeChallenge: String,
                                 state: String,
                                 scope: String?,
                                 resource: String? = nil) -> URL? {
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        var items = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        if let scope, !scope.isEmpty { items.append(URLQueryItem(name: "scope", value: scope)) }
        // RFC 8707 资源指示器：MCP 规范要求授权请求带上 resource，指明确实要访问的 MCP 服务。
        if let resource, !resource.isEmpty { items.append(URLQueryItem(name: "resource", value: resource)) }
        // 保留 authorization_endpoint 上已有的查询参数
        comps.queryItems = (comps.queryItems ?? []) + items
        return comps.url
    }

    static func protectedResource(from data: Data) -> ProtectedResource? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let servers = (obj["authorization_servers"] as? [String] ?? []).compactMap { URL(string: $0) }
        guard !servers.isEmpty else { return nil }
        return ProtectedResource(
            resource: obj["resource"] as? String,
            authorizationServers: servers,
            scopesSupported: obj["scopes_supported"] as? [String]
        )
    }

    static func serverMetadata(from data: Data) -> ServerMetadata? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = (obj["authorization_endpoint"] as? String).flatMap(URL.init(string:)),
              let token = (obj["token_endpoint"] as? String).flatMap(URL.init(string:))
        else { return nil }
        return ServerMetadata(
            issuer: obj["issuer"] as? String,
            authorizationEndpoint: auth,
            tokenEndpoint: token,
            registrationEndpoint: (obj["registration_endpoint"] as? String).flatMap(URL.init(string:))
        )
    }

    static func parseTokens(from data: Data, clientId: String?, tokenEndpoint: URL?, nowMs: Int64,
                            resource: String? = nil, scope: String? = nil) throws -> Tokens {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty
        else {
            let message = MCPClient.errorText(from: data)
            throw MCPError.invalidResponse(message.isEmpty ? "令牌响应里没有 access_token" : message)
        }
        let expiresIn = (obj["expires_in"] as? NSNumber)?.doubleValue
            ?? (obj["expires_in"] as? String).flatMap(Double.init)
        return Tokens(
            accessToken: access,
            refreshToken: obj["refresh_token"] as? String,
            expiresAtMs: expiresIn.map { nowMs + Int64($0 * 1000) },
            tokenType: (obj["token_type"] as? String) ?? "Bearer",
            clientId: clientId,
            tokenEndpoint: tokenEndpoint?.absoluteString,
            resource: resource,
            scope: scope
        )
    }

    static func wellKnownCandidates(serverURL: URL, name: String) -> [URL] {
        guard let scheme = serverURL.scheme, let host = serverURL.host else { return [] }
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = host
        comps.port = serverURL.port
        guard let origin = comps.url else { return [] }
        let path = serverURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var suffix = "/.well-known/\(name)"
        if !path.isEmpty { suffix += "/\(path)" }
        var out: [URL] = []
        if let withPath = URL(string: suffix, relativeTo: origin)?.absoluteURL { out.append(withPath) }
        if !path.isEmpty, let plain = URL(string: "/.well-known/\(name)", relativeTo: origin)?.absoluteURL {
            out.append(plain)
        }
        return out
    }

    // MARK: - 网络（可注入 transport）

    static let defaultTransport: MCPClient.Transport = { try await URLSession.shared.data(for: $0) }

    private static func http(_ url: URL, method: String = "GET", body: Data? = nil,
                             contentType: String? = nil, transport: @escaping MCPClient.Transport) async throws -> (Int, Data) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        do {
            let (data, response) = try await transport(request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            return (status, data)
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

    static func discoverProtectedResource(serverURL: URL,
                                          transport: @escaping MCPClient.Transport = defaultTransport) async -> ProtectedResource? {
        for url in wellKnownCandidates(serverURL: serverURL, name: "oauth-protected-resource") {
            guard let (status, data) = try? await http(url, transport: transport), status == 200,
                  let resource = protectedResource(from: data) else { continue }
            return resource
        }
        return nil
    }

    static func discoverServerMetadata(issuer: URL,
                                       transport: @escaping MCPClient.Transport = defaultTransport) async -> ServerMetadata? {
        var candidates = wellKnownCandidates(serverURL: issuer, name: "oauth-authorization-server")
        // OIDC 发现（RFC 8414 的常见回退）
        if let scheme = issuer.scheme, let host = issuer.host {
            var comps = URLComponents()
            comps.scheme = scheme; comps.host = host; comps.port = issuer.port
            let path = issuer.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let suffix = path.isEmpty ? "/.well-known/openid-configuration" : "/\(path)/.well-known/openid-configuration"
            if let url = URL(string: suffix, relativeTo: comps.url)?.absoluteURL { candidates.append(url) }
        }
        for url in candidates {
            guard let (status, data) = try? await http(url, transport: transport), status == 200,
                  let metadata = serverMetadata(from: data) else { continue }
            return metadata
        }
        return nil
    }

    private static func registerClient(registrationEndpoint: URL,
                                       transport: @escaping MCPClient.Transport) async throws -> String {
        let payload: [String: Any] = [
            "client_name": "YuNian iOS",
            "redirect_uris": [redirectURI],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            throw MCPError.invalidResponse("无法构造客户端注册请求")
        }
        let (status, data) = try await http(registrationEndpoint, method: "POST", body: body,
                                            contentType: "application/json", transport: transport)
        guard (200...299).contains(status) else {
            throw MCPError.httpStatus(status, MCPClient.errorText(from: data))
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clientId = obj["client_id"] as? String, !clientId.isEmpty
        else {
            throw MCPError.invalidResponse("客户端注册响应里没有 client_id")
        }
        return clientId
    }

    static func refresh(tokens: Tokens, transport: @escaping MCPClient.Transport = defaultTransport) async throws -> Tokens {
        guard let refreshToken = tokens.refreshToken, !refreshToken.isEmpty,
              let endpointString = tokens.tokenEndpoint, let endpoint = URL(string: endpointString),
              let clientId = tokens.clientId
        else {
            throw MCPError.invalidResponse("没有可用的刷新令牌")
        }
        var pairs: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", clientId),
        ]
        if let resource = tokens.resource, !resource.isEmpty {
            pairs.append(("resource", resource))
        }
        let body = formBody(pairs)
        let (status, data) = try await http(endpoint, method: "POST", body: body,
                                            contentType: "application/x-www-form-urlencoded", transport: transport)
        guard (200...299).contains(status) else {
            throw MCPError.httpStatus(status, MCPClient.errorText(from: data))
        }
        var updated = try parseTokens(from: data, clientId: clientId, tokenEndpoint: endpoint,
                                      nowMs: Int64(Date().timeIntervalSince1970 * 1000),
                                      resource: tokens.resource)
        if updated.refreshToken == nil { updated.refreshToken = tokens.refreshToken }
        if updated.scope == nil { updated.scope = tokens.scope }
        if updated.expiresAtMs == nil { updated.expiresAtMs = nil }
        return updated
    }

    /// 客户端凭据模式（第 293 轮）：不需要刷新令牌，过期后用保存的密钥重换。
    static func clientCredentialsGrant(clientId: String,
                                       clientSecret: String,
                                       tokenEndpoint: URL,
                                       scope: String?,
                                       resource: String?,
                                       transport: @escaping MCPClient.Transport = defaultTransport) async throws -> Tokens {
        var pairs: [(String, String)] = [
            ("grant_type", "client_credentials"),
            ("client_id", clientId),
            ("client_secret", clientSecret),
        ]
        if let scope, !scope.isEmpty { pairs.append(("scope", scope)) }
        if let resource, !resource.isEmpty { pairs.append(("resource", resource)) }
        let body = formBody(pairs)
        let (status, data) = try await http(tokenEndpoint, method: "POST", body: body,
                                            contentType: "application/x-www-form-urlencoded", transport: transport)
        guard (200...299).contains(status) else {
            throw MCPError.httpStatus(status, MCPClient.errorText(from: data))
        }
        return try parseTokens(from: data, clientId: clientId, tokenEndpoint: tokenEndpoint,
                               nowMs: Int64(Date().timeIntervalSince1970 * 1000),
                               resource: resource, scope: scope)
    }

    // MARK: - 登录（主线程：需要弹系统授权页）

    @MainActor
    static func login(server: MCPServerConfig,
                      clientSecret: String? = nil,
                      transport: @escaping MCPClient.Transport = defaultTransport,
                      browser: (any MCPOAuthBrowserPresenting)? = nil,
                      saveTokens: @escaping @MainActor (Tokens, String) throws -> Void = { tokens, serverId in
                          try MCPOAuthStore.save(tokens, serverId: serverId)
                      }) async throws -> Tokens {
        guard let serverURL = URL(string: server.url) else { throw MCPError.invalidURL }
        let grant = MCPServerConfig.normalizeGrant(server.oauthGrant)
        let configuredClientId = (server.oauthClientId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let configuredScope = (server.oauthScope ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let manualAuthText = (server.oauthAuthorizationEndpoint ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let manualTokenText = (server.oauthTokenEndpoint ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let manualAuth = manualAuthText.isEmpty ? nil : URL(string: manualAuthText)
        let manualToken = manualTokenText.isEmpty ? nil : URL(string: manualTokenText)

        var authorizationEndpoint: URL?
        var tokenEndpoint: URL?
        var registrationEndpoint: URL?
        var resourceIndicator = serverURL.absoluteString
        var scopeValue: String? = configuredScope.isEmpty ? nil : configuredScope

        // 端点解析（第 293 轮）：手填齐了就跳过发现；客户端凭据模式只需令牌端点。
        let clientCredentials = grant == MCPServerConfig.oauthGrantClientCredentials
        if (manualAuth != nil && manualToken != nil) || (clientCredentials && manualToken != nil) {
            authorizationEndpoint = manualAuth
            tokenEndpoint = manualToken
        } else {
            let resource = await discoverProtectedResource(serverURL: serverURL, transport: transport)
            if let res = resource?.resource, !res.isEmpty { resourceIndicator = res }
            if scopeValue == nil, let scopes = resource?.scopesSupported, !scopes.isEmpty {
                scopeValue = scopes.joined(separator: " ")
            }
            var issuer: URL?
            if let first = resource?.authorizationServers.first {
                issuer = first
            } else if let scheme = serverURL.scheme, let host = serverURL.host {
                var comps = URLComponents()
                comps.scheme = scheme; comps.host = host; comps.port = serverURL.port
                issuer = comps.url
            }
            guard let issuer else { throw MCPError.invalidURL }
            guard let metadata = await discoverServerMetadata(issuer: issuer, transport: transport) else {
                throw MCPError.invalidResponse("没有找到 OAuth 授权服务器元数据；可在编辑页手填授权端点与令牌端点")
            }
            authorizationEndpoint = manualAuth ?? metadata.authorizationEndpoint
            tokenEndpoint = manualToken ?? metadata.tokenEndpoint
            registrationEndpoint = metadata.registrationEndpoint
        }

        guard let tokenEndpoint else {
            throw MCPError.invalidResponse("缺少 OAuth 令牌端点：请在编辑页手填令牌端点")
        }

        if clientCredentials {
            let secret = (clientSecret ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !configuredClientId.isEmpty else {
                throw MCPError.invalidResponse("客户端凭据模式需要填写 OAuth 客户端 ID")
            }
            guard !secret.isEmpty else {
                throw MCPError.invalidResponse("客户端凭据模式需要填写 OAuth 客户端密钥")
            }
            try? MCPOAuthStore.saveClientSecret(secret, serverId: server.id)
            let tokens = try await clientCredentialsGrant(
                clientId: configuredClientId, clientSecret: secret,
                tokenEndpoint: tokenEndpoint, scope: scopeValue,
                resource: resourceIndicator, transport: transport
            )
            try saveTokens(tokens, server.id)
            return tokens
        }

        // 授权码 + PKCE
        guard let authorizationEndpoint else {
            throw MCPError.invalidResponse("缺少 OAuth 授权端点：请在编辑页手填授权端点")
        }
        let clientId: String
        if !configuredClientId.isEmpty {
            clientId = configuredClientId
        } else {
            guard let registrationEndpoint else {
                throw MCPError.invalidResponse("该授权服务器不支持动态客户端注册：请在编辑页填写预注册的 OAuth 客户端 ID，或手填授权端点与令牌端点")
            }
            clientId = try await registerClient(registrationEndpoint: registrationEndpoint, transport: transport)
        }
        let pkce = makePKCE()
        let state = randomState()
        guard let authorizeURL = authorizationURL(
            base: authorizationEndpoint,
            clientId: clientId,
            redirectURI: redirectURI,
            codeChallenge: pkce.challenge,
            state: state,
            scope: scopeValue,
            resource: resourceIndicator
        ) else {
            throw MCPError.invalidResponse("无法构造授权地址")
        }
        let presenter = browser ?? MCPOAuthBrowser()
        let callback = try await presenter.authenticate(url: authorizeURL, callbackScheme: callbackScheme)
        let code = try authorizationCode(from: callback, expectedState: state)

        // 换令牌（RFC 8707：token 请求同样带 resource）
        var tokenPairs: [(String, String)] = [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("client_id", clientId),
            ("code_verifier", pkce.verifier),
        ]
        if !resourceIndicator.isEmpty {
            tokenPairs.append(("resource", resourceIndicator))
        }
        let body = formBody(tokenPairs)
        let (status, data) = try await http(tokenEndpoint, method: "POST", body: body,
                                            contentType: "application/x-www-form-urlencoded", transport: transport)
        guard (200...299).contains(status) else {
            throw MCPError.httpStatus(status, MCPClient.errorText(from: data))
        }
        let tokens = try parseTokens(from: data, clientId: clientId, tokenEndpoint: tokenEndpoint,
                                     nowMs: Int64(Date().timeIntervalSince1970 * 1000),
                                     resource: resourceIndicator, scope: scopeValue)
        try saveTokens(tokens, server.id)
        return tokens
    }

    // MARK: - 令牌解析（给 MCP 请求用）

    /// 静态令牌优先（用户在编辑页手填的）；否则用 OAuth 令牌（快过期先刷新）。
    /// 拿不到任何令牌返回空串（与「未配置认证」等价）。
    static func accessToken(serverId: String,
                            transport: @escaping MCPClient.Transport = defaultTransport) async -> String {
        let staticToken = MCPServerStore.token(for: serverId)
        if !staticToken.isEmpty { return staticToken }
        guard var tokens = MCPOAuthStore.load(serverId: serverId) else { return "" }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if let exp = tokens.expiresAtMs, exp > nowMs + 60_000 {
            return tokens.accessToken
        }
        if tokens.expiresAtMs != nil {
            if tokens.hasRefresh {
                if let fresh = try? await refresh(tokens: tokens, transport: transport) {
                    try? MCPOAuthStore.save(fresh, serverId: serverId)
                    tokens = fresh
                    return tokens.accessToken
                }
                return ""
            }
            // 客户端凭据模式没有 refresh_token：用保存的密钥重换一次。
            if let fresh = await forceRefresh(serverId: serverId, transport: transport) { return fresh }
            return ""
        }
        // 服务端没给 expires_in：当作长期有效
        return tokens.accessToken
    }

    /// 401 / 过期后强制换一次令牌；失败返回 nil。
    /// refresh_token 优先，其次客户端凭据（用钥匙串里保存的 client_secret 重走 grant）。
    static func forceRefresh(serverId: String,
                             transport: @escaping MCPClient.Transport = defaultTransport) async -> String? {
        guard let tokens = MCPOAuthStore.load(serverId: serverId) else { return nil }
        if tokens.hasRefresh {
            guard let fresh = try? await refresh(tokens: tokens, transport: transport) else { return nil }
            try? MCPOAuthStore.save(fresh, serverId: serverId)
            return fresh.accessToken
        }
        guard let clientId = tokens.clientId, let endpointString = tokens.tokenEndpoint,
              let endpoint = URL(string: endpointString) else { return nil }
        let secret = MCPOAuthStore.clientSecret(serverId: serverId)
        guard !secret.isEmpty else { return nil }
        guard let fresh = try? await clientCredentialsGrant(
            clientId: clientId, clientSecret: secret, tokenEndpoint: endpoint,
            scope: tokens.scope, resource: tokens.resource, transport: transport
        ) else { return nil }
        try? MCPOAuthStore.save(fresh, serverId: serverId)
        return fresh.accessToken
    }
}

/// OAuth 令牌的钥匙串存取（`mcp_oauth_<serverId>` 一整个 JSON）。
enum MCPOAuthStore {
    static let keyPrefix = "mcp_oauth_"

    static func key(serverId: String) -> String { keyPrefix + serverId }

    static func load(serverId: String) -> MCPOAuth.Tokens? {
        guard let raw = KeychainStore.string(for: key(serverId: serverId)),
              let data = raw.data(using: .utf8),
              let tokens = try? JSONDecoder().decode(MCPOAuth.Tokens.self, from: data)
        else { return nil }
        return tokens
    }

    static func save(_ tokens: MCPOAuth.Tokens, serverId: String) throws {
        let data = try JSONEncoder().encode(tokens)
        guard let text = String(data: data, encoding: .utf8) else { return }
        try KeychainStore.set(text, for: key(serverId: serverId))
    }

    static func clear(serverId: String) {
        _ = KeychainStore.remove(key(serverId: serverId))
        _ = KeychainStore.remove(secretKey(serverId: serverId))
    }

    // MARK: - 客户端凭据的密钥（第 293 轮）

    static let secretPrefix = "mcp_oauth_secret_"

    static func secretKey(serverId: String) -> String { secretPrefix + serverId }

    static func saveClientSecret(_ secret: String?, serverId: String) throws {
        let trimmed = secret?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            _ = KeychainStore.remove(secretKey(serverId: serverId))
        } else {
            try KeychainStore.set(trimmed, for: secretKey(serverId: serverId))
        }
    }

    static func clientSecret(serverId: String) -> String {
        KeychainStore.string(for: secretKey(serverId: serverId)) ?? ""
    }

    static func hasTokens(serverId: String) -> Bool {
        load(serverId: serverId) != nil
    }

    /// 给测试/界面用的一句话状态（不泄露令牌内容）。
    static func summary(serverId: String) -> String? {
        guard let tokens = load(serverId: serverId) else { return nil }
        guard let exp = tokens.expiresAtMs else { return "已授权" }
        let date = Date(timeIntervalSince1970: TimeInterval(exp) / 1000)
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        return "已授权（有效期至 \(formatter.string(from: date))）"
    }
}

/// 弹出系统授权页的抽象（单测替换掉真实 `ASWebAuthenticationSession`）。
@MainActor
protocol MCPOAuthBrowserPresenting {
    func authenticate(url: URL, callbackScheme: String) async throws -> URL
}

/// 弹出系统 OAuth 授权页（`ASWebAuthenticationSession`）。
///
/// 回调地址用自定义 scheme `yunian-mcp`（Info.plist 已登记）。
/// 抽成独立对象是为了在单测里替换（不弹真实授权页）。
@MainActor
final class MCPOAuthBrowser: NSObject, ASWebAuthenticationPresentationContextProviding, MCPOAuthBrowserPresenting {

    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { callbackURL, error in
                if let callbackURL {
                    continuation.resume(returning: callbackURL)
                } else if let error {
                    if (error as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                        continuation.resume(throwing: MCPError.cancelled)
                    } else {
                        continuation.resume(throwing: MCPError.network(error.localizedDescription))
                    }
                } else {
                    continuation.resume(throwing: MCPError.network("授权页没有返回结果"))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            if !session.start() {
                continuation.resume(throwing: MCPError.network("无法打开授权页面"))
            }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.flatMap(\.windows).first
        return window ?? ASPresentationAnchor()
    }
}
