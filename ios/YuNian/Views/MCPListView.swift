import SwiftUI

/// MCP 服务列表（第 289 轮，BACKLOG B10）。
///
/// ## 这一页回答什么
/// 「我接入了哪些外部工具服务、现在连没连上、模型能看到几个工具」。
/// 点进一行是编辑页；左滑删除。
struct MCPListView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var servers: [MCPServerConfig] = []
    @State private var toolCounts: [String: Int] = [:]
    /// 每个服务里被用户逐个关闭的工具数（C：工具粒度开关）。
    @State private var disabledCounts: [String: Int] = [:]
    @State private var isRefreshing = false
    @State private var notice: String?
    @State private var noticeIsWarning = false

    var body: some View {
        let c = YNTheme.palette(scheme)
        List {
            YNPageHeaderRow(
                kicker: "AI 能力",
                title: "MCP 服务",
                subtitle: "接入外部 MCP Server，让角色在对话里调用它们提供的工具。"
            )

            YNNoticeSection(text: notice, tint: noticeIsWarning ? c.warning : nil)

            Section {
                if servers.isEmpty {
                    Text("还没有添加 MCP 服务")
                        .foregroundStyle(c.textTertiary)
                } else {
                    ForEach(servers) { server in
                        NavigationLink {
                            MCPServerEditView(server: server, onFinished: {
                                reload()
                                Task { await refresh() }
                            })
                        } label: {
                            row(server, colors: c)
                        }
                    }
                    .onDelete(perform: delete)
                }
            } header: {
                Text("已配置服务")
            } footer: {
                Text("左滑可删除。启用的服务会向模型提供工具（工具集 mcp，可在「系统连接 → 模型可见性」一键隐藏）；进入服务可逐个启用/禁用工具。工具由 iOS 直接调用服务端，不经过引擎。未标注只读的工具调用前会先请你确认（依据服务端 readOnlyHint；未标注按需确认）。")
            }

            Section {
                NavigationLink {
                    MCPServerEditView(server: nil, onFinished: {
                        reload()
                        Task { await refresh() }
                    })
                } label: {
                    Label("添加 MCP 服务", systemImage: "plus")
                }
                NavigationLink {
                    MCPImportView {
                        reload()
                        Task { await refresh() }
                    }
                } label: {
                    Label("从 JSON 导入", systemImage: "square.and.arrow.down")
                }
                Button {
                    Task { await refresh() }
                } label: {
                    Label("刷新工具清单", systemImage: "arrow.clockwise")
                }
                .disabled(isRefreshing)
            }

            if isRefreshing {
                Section {
                    HStack(spacing: YNTheme.Space.sm) {
                        ProgressView().controlSize(.small)
                        Text("正在刷新工具清单…")
                            .font(.subheadline)
                            .foregroundStyle(c.textSecondary)
                    }
                }
            }

            Section {
                Text("支持 Streamable HTTP（MCP 2025-03-26）与旧版 HTTP+SSE（2024-11-05）。认证可用手填令牌或 OAuth 登录；令牌与授权信息只保存在钥匙串，不写入数据库。")
                    .font(.caption)
                    .foregroundStyle(c.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .ynPage(anchor: "MCP 服务")
        .onAppear { reload() }
        .task { await refresh() }
    }

    // MARK: - 行

    private func row(_ server: MCPServerConfig, colors c: YNTheme.Palette) -> some View {
        let count = toolCounts[server.id] ?? 0
        let disabled = disabledCounts[server.id] ?? 0
        let badge: String
        if !server.enabled {
            badge = "已停用"
        } else if count > 0 {
            // 有工具被逐个关闭时显示「启用数/总数」—— 只说总数会让用户
            // 以为关掉的工具还在给模型用。
            badge = disabled > 0 ? "\(count - disabled)/\(count) 个工具" : "\(count) 个工具"
        } else {
            badge = "未拉取"
        }
        return HStack(spacing: YNTheme.Space.md) {
            Image(systemName: server.enabled ? "puzzlepiece.extension.fill" : "puzzlepiece.extension")
                .foregroundStyle(server.enabled ? c.accent : c.textTertiary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(server.name)
                    .foregroundStyle(c.textPrimary)
                Text(server.url)
                    .font(.caption)
                    .foregroundStyle(c.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: YNTheme.Space.sm)

            Text(badge)
                .font(.caption)
                .foregroundStyle(c.textSecondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(server.name)，\(server.enabled ? "已启用" : "已停用")，\(badge)")
    }

    // MARK: - 数据

    private func reload() {
        guard let repo = environment.apiConfigs else {
            servers = []
            toolCounts = [:]
            disabledCounts = [:]
            return
        }
        servers = MCPServerStore.servers(from: repo)
        var counts: [String: Int] = [:]
        var disabled: [String: Int] = [:]
        for server in servers {
            let tools = MCPServerStore.cachedTools(serverId: server.id, from: repo)
            let off = MCPServerStore.disabledTools(serverId: server.id, from: repo)
            counts[server.id] = tools.count
            disabled[server.id] = tools.filter { off.contains($0.name) }.count
        }
        toolCounts = counts
        disabledCounts = disabled
    }

    @MainActor
    private func refresh() async {
        guard let repo = environment.apiConfigs else { return }
        isRefreshing = true
        await MCPToolBridge.refreshAll(host: environment.toolHost, repository: repo)
        isRefreshing = false
        reload()
    }

    private func delete(at offsets: IndexSet) {
        guard let repo = environment.apiConfigs else { return }
        var list = servers
        for index in offsets.sorted(by: >) {
            let server = list.remove(at: index)
            MCPServerStore.purge(serverId: server.id, from: repo)
        }
        do {
            try MCPServerStore.save(list, to: repo)
            notice = "已删除。"
            noticeIsWarning = false
        } catch {
            notice = "删除失败：\(error.localizedDescription)"
            noticeIsWarning = true
        }
        reload()
        environment.refreshMCPTools()
    }
}

/// MCP 服务编辑页（新增 / 修改共用）。
///
/// 令牌留空 = 新服务无令牌 / 已有服务保持原令牌不变（与渠道 Key 同一套语义）。
/// 「测试连接」只握手并列出工具，不写配置；「保存」才会落 `app_meta`。
struct MCPServerEditView: View {

    let existing: MCPServerConfig?
    var onFinished: () -> Void = {}

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    enum ProbeState: Equatable {
        case idle
        case testing
        case success(Int)
        case failed(String)
    }

    @State private var name: String
    @State private var url: String
    @State private var transport: String
    @State private var token: String = ""
    @State private var enabled: Bool
    @State private var hasExistingToken = false
    @State private var didLoadToken = false
    @State private var probe: ProbeState = .idle
    @State private var probedTools: [MCPToolDescriptor] = []
    /// 已缓存（或刚探测到）的工具清单，供逐个启用/禁用（C）。
    @State private var cachedTools: [MCPToolDescriptor] = []
    /// 被用户关闭的工具名（服务端原始名）。
    @State private var disabledToolNames: Set<String> = []
    @State private var notice: String?
    @State private var noticeIsWarning = false
    /// 新服务的 id 在打开编辑页时就定好 —— 「先 OAuth 登录、再保存」时令牌槽位与配置 id 一致。
    @State private var draftId: String
    @State private var hasOAuth = false
    @State private var oauthBusy = false
    @State private var oauthMessage: String?
    @State private var oauthClientId: String
    @State private var oauthScope: String
    @State private var oauthGrant: String
    @State private var oauthAuthEndpoint: String
    @State private var oauthTokenEndpoint: String
    @State private var oauthClientSecret: String = ""
    @State private var hasExistingSecret = false

    init(server: MCPServerConfig?, onFinished: @escaping () -> Void = {}) {
        self.existing = server
        self.onFinished = onFinished
        _name = State(initialValue: server?.name ?? "")
        _url = State(initialValue: server?.url ?? "")
        _transport = State(initialValue: MCPServerConfig.normalizeTransport(server?.transport ?? MCPServerConfig.httpTransport))
        _enabled = State(initialValue: server?.enabled ?? true)
        _draftId = State(initialValue: server?.id ?? UUID().uuidString)
        _oauthClientId = State(initialValue: server?.oauthClientId ?? "")
        _oauthScope = State(initialValue: server?.oauthScope ?? "")
        _oauthGrant = State(initialValue: MCPServerConfig.normalizeGrant(server?.oauthGrant))
        _oauthAuthEndpoint = State(initialValue: server?.oauthAuthorizationEndpoint ?? "")
        _oauthTokenEndpoint = State(initialValue: server?.oauthTokenEndpoint ?? "")
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        List {
            YNPageHeaderRow(
                kicker: existing == nil ? "MCP 服务" : "编辑",
                title: existing == nil ? "添加 MCP 服务" : (existing?.name.isEmpty == false ? existing!.name : "编辑服务"),
                subtitle: "填写服务端地址；保存后会在后台拉取它的工具清单。"
            )

            YNNoticeSection(text: notice, tint: noticeIsWarning ? c.warning : nil)

            Section {
                TextField("名称", text: $name)
                    .textInputAutocapitalization(.never)
                TextField("地址（https://…/mcp）", text: $url)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            } header: {
                Text("基本信息")
            } footer: {
                Text("名称用于工具名前缀（mcp__<名称>__<工具>）。地址需是 http:// 或 https:// 开头。")
            }

            Section {
                Picker("传输方式", selection: $transport) {
                    Text("Streamable HTTP").tag(MCPServerConfig.httpTransport)
                    Text("旧版 SSE（2024-11-05）").tag(MCPServerConfig.sseTransport)
                }
            } header: {
                Text("传输方式")
            } footer: {
                Text("优先选 Streamable HTTP（MCP 2025-03-26）。只有明确写了「HTTP+SSE / sse」的旧服务才选旧版 SSE —— 它会保持一条长连接。")
            }

            Section {
                SecureField(hasExistingToken ? "已保存（留空保持不变）" : "访问令牌（可选）", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("认证")
            } footer: {
                Text("以 `Authorization: Bearer <令牌>` 发送。令牌保存在本机钥匙串，不写入数据库、不进备份。手填令牌优先于 OAuth 登录。")
            }

            Section {
                Picker("授权方式", selection: $oauthGrant) {
                    Text("授权码 + PKCE").tag(MCPServerConfig.oauthGrantCode)
                    Text("客户端凭据").tag(MCPServerConfig.oauthGrantClientCredentials)
                }
                TextField("OAuth 客户端 ID（可选，预注册）", text: $oauthClientId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if oauthGrant == MCPServerConfig.oauthGrantClientCredentials {
                    SecureField(hasExistingSecret ? "客户端密钥已保存（留空保持不变）" : "OAuth 客户端密钥", text: $oauthClientSecret)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                TextField("Scope（可选，空格分隔）", text: $oauthScope)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if oauthGrant == MCPServerConfig.oauthGrantCode {
                    TextField("授权端点（可选，手填）", text: $oauthAuthEndpoint)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                TextField("令牌端点（可选，手填）", text: $oauthTokenEndpoint)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                Button {
                    Task { await runOAuthLogin() }
                } label: {
                    HStack(spacing: YNTheme.Space.sm) {
                        if oauthBusy {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "person.badge.key")
                        }
                        Text(oauthBusy ? "正在等待授权…"
                                        : (oauthGrant == MCPServerConfig.oauthGrantClientCredentials
                                            ? "获取令牌（客户端凭据）"
                                            : (hasOAuth ? "重新进行 OAuth 登录" : "OAuth 登录")))
                    }
                }
                .disabled(oauthBusy || probe == .testing)

                if hasOAuth {
                    Button {
                        Task { await runOAuthRefresh() }
                    } label: {
                        Label("刷新 OAuth 令牌", systemImage: "arrow.clockwise")
                    }
                    .disabled(oauthBusy)

                    Button(role: .destructive) {
                        MCPOAuthStore.clear(serverId: draftId)
                        hasOAuth = false
                        hasExistingSecret = false
                        oauthClientSecret = ""
                        oauthMessage = nil
                        if existing != nil { environment.refreshMCPTools() }
                    } label: {
                        Label("退出 OAuth 登录", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
            } header: {
                Text("OAuth 登录（可选）")
            } footer: {
                if let oauthMessage, !oauthMessage.isEmpty {
                    Text(oauthMessage)
                } else if hasOAuth {
                    Text(MCPOAuthStore.summary(serverId: draftId) ?? "已授权")
                        .foregroundStyle(c.success)
                } else {
                    Text("授权码模式：客户端 ID 留空则用动态客户端注册；服务端不支持动态注册时填预注册客户端 ID（回调地址 \(MCPOAuth.redirectURI)）。服务端没有规范的发现地址时可手填授权端点 / 令牌端点。客户端凭据模式需要填客户端 ID 与密钥（密钥只存钥匙串）。")
                }
            }

            Section {
                Toggle("启用这个服务", isOn: $enabled)
                    .tint(c.accent)
            } footer: {
                Text("关掉后它的工具不再提供给模型；配置与缓存的工具清单都保留。")
            }

            Section {
                Button {
                    Task { await runProbe() }
                } label: {
                    HStack(spacing: YNTheme.Space.sm) {
                        if probe == .testing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                        }
                        Text(probe == .testing ? "正在连接…" : "测试连接")
                    }
                }
                .disabled(probe == .testing)
            } header: {
                Text("连接测试")
            } footer: {
                probeFooter(c)
            }

            if case let .success(count) = probe {
                Section {
                    if probedTools.isEmpty {
                        Text("连接成功，但这个服务没有提供任何工具。")
                            .font(.subheadline)
                            .foregroundStyle(c.textSecondary)
                    } else {
                        ForEach(probedTools.prefix(30), id: \.name) { tool in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(tool.name)
                                        .font(.subheadline)
                                        .foregroundStyle(c.textPrimary)
                                    Text(MCPToolBridge.requiresConfirmation(tool) ? "调用前确认" : "只读")
                                        .font(.caption2)
                                        .foregroundStyle(c.textTertiary)
                                }
                                if !tool.description.isEmpty {
                                    Text(tool.description)
                                        .font(.caption)
                                        .foregroundStyle(c.textSecondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        if probedTools.count > 30 {
                            Text("还有 \(probedTools.count - 30) 个工具未列出…")
                                .font(.caption)
                                .foregroundStyle(c.textTertiary)
                        }
                    }
                } header: {
                    Text("发现的工具（\(count)）")
                }
            }

            // 工具粒度开关（C）：对单个工具启用/禁用。
            //
            // 优先用刚探测到的清单（最新）；还没探测过就用缓存清单 ——
            // 用户不必为了关掉一个工具先点一次「测试连接」。
            let toggleTools = probedTools.isEmpty ? cachedTools : probedTools
            if !toggleTools.isEmpty {
                Section {
                    ForEach(toggleTools, id: \.name) { tool in
                        Toggle(isOn: Binding(
                            get: { !disabledToolNames.contains(tool.name) },
                            set: { enabled in setToolEnabled(enabled, toolName: tool.name) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tool.name)
                                    .font(.subheadline)
                                    .foregroundStyle(c.textPrimary)
                                HStack(spacing: 6) {
                                    Text(MCPToolBridge.requiresConfirmation(tool) ? "调用前确认" : "只读")
                                        .font(.caption2)
                                        .foregroundStyle(c.textTertiary)
                                    if !tool.description.isEmpty {
                                        Text(tool.description)
                                            .font(.caption)
                                            .foregroundStyle(c.textSecondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        }
                        .tint(c.accent)
                        .accessibilityLabel("\(tool.name)，\(disabledToolNames.contains(tool.name) ? "已关闭" : "已启用")")
                    }
                } header: {
                    Text("工具开关（\(toggleTools.count - toggleTools.filter { disabledToolNames.contains($0.name) }.count)/\(toggleTools.count) 启用）")
                } footer: {
                    if existing != nil {
                        Text("关闭的工具不再提供给模型，重新打开后恢复。开关立即生效并保存，不需要点「保存」；刷新工具清单后仍会保留。")
                    } else {
                        Text("关闭的工具不会提供给模型；点「添加」保存后生效。")
                    }
                }
            }

            Section {
                Button {
                    save()
                } label: {
                    Text(existing == nil ? "添加" : "保存")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .disabled(probe == .testing)
            }
        }
        .ynPage(anchor: existing == nil ? "添加 MCP 服务" : "编辑服务")
        .task {
            guard !didLoadToken else { return }
            didLoadToken = true
            if let existing {
                hasExistingToken = !MCPServerStore.token(for: existing.id).isEmpty
            }
            if let repo = environment.apiConfigs {
                cachedTools = MCPServerStore.cachedTools(serverId: draftId, from: repo)
                disabledToolNames = MCPServerStore.disabledTools(serverId: draftId, from: repo)
            }
            hasOAuth = MCPOAuthStore.hasTokens(serverId: draftId)
            hasExistingSecret = !MCPOAuthStore.clientSecret(serverId: draftId).isEmpty
        }
        .onChange(of: name) { _, _ in resetProbe() }
        .onChange(of: url) { _, _ in resetProbe() }
        .onChange(of: token) { _, _ in resetProbe() }
        .onChange(of: transport) { _, _ in resetProbe() }
    }

    @ViewBuilder
    private func probeFooter(_ c: YNTheme.Palette) -> some View {
        switch probe {
        case .idle:
            Text("只做握手并拉取工具列表，不会保存任何配置。")
        case .testing:
            Text("正在连接服务端…")
        case let .success(count):
            Text("连接成功，发现 \(count) 个工具。保存后会写入缓存并让模型可用。")
                .foregroundStyle(c.success)
        case let .failed(message):
            Text(message)
                .foregroundStyle(c.warning)
        }
    }

    private func resetProbe() {
        if probe != .idle {
            probe = .idle
            probedTools = []
        }
    }

    private func effectiveToken() async -> String {
        let typed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        if let existing {
            let stored = MCPServerStore.token(for: existing.id)
            if !stored.isEmpty { return stored }
        }
        // 静态令牌为空时看 OAuth（draftId 就是已保存 / 刚登录的槽位）。
        return await MCPOAuth.accessToken(serverId: draftId)
    }

    private func candidate() -> MCPServerConfig? {
        if let error = MCPServerValidation.error(name: name, url: url) {
            notice = error
            noticeIsWarning = true
            return nil
        }
        let clientId = oauthClientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = oauthScope.trimmingCharacters(in: .whitespacesAndNewlines)
        let authEndpoint = oauthAuthEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokenEndpoint = oauthTokenEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        return MCPServerConfig(
            id: draftId,
            name: MCPServerValidation.cleanName(name),
            url: MCPServerValidation.cleanURL(url),
            transport: MCPServerConfig.normalizeTransport(transport),
            enabled: enabled,
            oauthClientId: clientId.isEmpty ? nil : clientId,
            oauthScope: scope.isEmpty ? nil : scope,
            oauthGrant: MCPServerConfig.normalizeGrant(oauthGrant),
            oauthAuthorizationEndpoint: authEndpoint.isEmpty ? nil : authEndpoint,
            oauthTokenEndpoint: tokenEndpoint.isEmpty ? nil : tokenEndpoint
        )
    }

    @MainActor
    private func runProbe() async {
        notice = nil
        noticeIsWarning = false
        guard var config = candidate() else {
            probe = .failed("请先修正上面的问题")
            return
        }
        // 测试时总是按启用去连（否则用户会以为"连接测试"被开关挡住）
        config.enabled = true
        probe = .testing
        probedTools = []
        do {
            let tools = try await MCPToolBridge.probe(server: config, token: await effectiveToken())
            probedTools = tools
            probe = .success(tools.count)
        } catch {
            probe = .failed(MCPClient.describe(error))
        }
    }

    @MainActor
    private func runOAuthLogin() async {
        notice = nil
        noticeIsWarning = false
        oauthMessage = nil
        guard var config = candidate() else {
            oauthMessage = notice
            return
        }
        config.enabled = true
        oauthBusy = true
        defer { oauthBusy = false }
        let typedSecret = oauthClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveSecret = typedSecret.isEmpty
            ? MCPOAuthStore.clientSecret(serverId: draftId) : typedSecret
        do {
            let tokens = try await MCPOAuth.login(
                server: config,
                clientSecret: effectiveSecret.isEmpty ? nil : effectiveSecret
            )
            hasOAuth = true
            var message = "登录成功。"
            if !typedSecret.isEmpty {
                do {
                    try MCPOAuthStore.saveClientSecret(typedSecret, serverId: draftId)
                    hasExistingSecret = true
                } catch {
                    message = "令牌已获取，但客户端密钥保存失败（钥匙串不可用）：\(error.localizedDescription)"
                }
            } else if !effectiveSecret.isEmpty {
                hasExistingSecret = true
            }
            oauthMessage = message
            // 登录后顺手测试连接，让用户立刻看到工具。
            let tools = try await MCPToolBridge.probe(server: config, token: tokens.accessToken)
            probedTools = tools
            probe = .success(tools.count)
        } catch let error as MCPError where error == .cancelled {
            oauthMessage = "已取消登录。"
        } catch {
            oauthMessage = "登录失败：\(MCPClient.describe(error))"
        }
    }

    @MainActor
    private func runOAuthRefresh() async {
        oauthMessage = nil
        oauthBusy = true
        defer { oauthBusy = false }
        if await MCPOAuth.forceRefresh(serverId: draftId) != nil {
            oauthMessage = "已刷新令牌。" + (MCPOAuthStore.summary(serverId: draftId).map { " \($0)" } ?? "")
            if existing != nil { environment.refreshMCPTools() }
        } else {
            oauthMessage = "刷新失败：没有可用的 refresh_token 或客户端密钥，请重新登录。"
        }
    }

    /// 单个工具的启用/禁用（C）。
    ///
    /// 已有服务：立刻落 `app_meta` 并**直接重装工具目录**（只走缓存的 `sync`，
    /// 不触发联网刷新 —— 关一个工具不该把全部服务重新握手一遍）。
    /// 新服务：先改本地状态，点「添加」保存时一起写入。
    private func setToolEnabled(_ enabled: Bool, toolName: String) {
        if enabled {
            disabledToolNames.remove(toolName)
        } else {
            disabledToolNames.insert(toolName)
        }
        guard existing != nil, let repo = environment.apiConfigs else { return }
        do {
            try MCPServerStore.saveDisabledTools(disabledToolNames, serverId: draftId, to: repo)
            MCPToolBridge.sync(host: environment.toolHost, repository: repo)
        } catch {
            notice = "保存工具开关失败：\(error.localizedDescription)"
            noticeIsWarning = true
        }
    }

    private func save() {
        guard let repo = environment.apiConfigs else {
            notice = "数据库未就绪，无法保存。"
            noticeIsWarning = true
            return
        }
        guard let config = candidate() else { return }
        let id = config.id
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = oauthClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if !trimmedToken.isEmpty {
                try MCPServerStore.setToken(trimmedToken, for: id)
            }
            if !trimmedSecret.isEmpty {
                try MCPOAuthStore.saveClientSecret(trimmedSecret, serverId: id)
            }
        } catch {
            notice = "保存密钥失败（钥匙串不可用）：\(error.localizedDescription)"
            noticeIsWarning = true
            return
        }
        var list = MCPServerStore.servers(from: repo)
        if let index = list.firstIndex(where: { $0.id == id }) {
            list[index] = config
        } else {
            list.append(config)
        }
        do {
            try MCPServerStore.save(list, to: repo)
        } catch {
            notice = "保存失败：\(error.localizedDescription)"
            noticeIsWarning = true
            return
        }
        // 刚测试成功过：把工具清单直接写进缓存，保存后立刻可用，不必等后台刷新。
        if case .success = probe {
            try? MCPServerStore.saveCachedTools(probedTools, serverId: id, to: repo)
        }
        // 新服务的工具开关（已有服务的开关已即时保存过，这里再写一次保证一致）。
        try? MCPServerStore.saveDisabledTools(disabledToolNames, serverId: id, to: repo)
        environment.refreshMCPTools()
        onFinished()
        dismiss()
    }
}

/// 从 JSON 导入 MCP 配置（第 291 轮，B10 第二期 · 格式适配层）。
///
/// 接受标准 `mcpServers` 字典（Claude Desktop 风格）、`mcp_servers`、或本 App 的数组格式；
/// 需要本地子进程（`command`）的 stdio 条目在 iOS 上无法运行，导入时会如实跳过。
struct MCPImportView: View {

    var onImported: () -> Void = {}

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var text = ""
    @State private var notice: String?
    @State private var noticeIsWarning = false

    var body: some View {
        let c = YNTheme.palette(scheme)
        List {
            YNPageHeaderRow(
                kicker: "MCP 服务",
                title: "从 JSON 导入",
                subtitle: "粘贴一份 MCP 配置 JSON；支持标准 mcpServers 形状与本 App 的数组格式。"
            )

            YNNoticeSection(text: notice, tint: noticeIsWarning ? c.warning : nil)

            Section {
                TextEditor(text: $text)
                    .font(.footnote)
                    .frame(minHeight: 200)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("配置 JSON")
            } footer: {
                Text("""
                例：{"mcpServers":{"github":{"url":"https://…/mcp","headers":{"Authorization":"Bearer …"}}}}
                需要本地命令（command）的 stdio 条目会被跳过；Bearer 令牌会存进钥匙串。同名服务按名字合并覆盖。
                """)
            }

            Section {
                Button {
                    importJSON()
                } label: {
                    Text("导入")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .ynPage(anchor: "从 JSON 导入")
    }

    private func importJSON() {
        guard let repo = environment.apiConfigs else {
            notice = "数据库未就绪，无法导入。"
            noticeIsWarning = true
            return
        }
        do {
            let result = try MCPServerStore.importJSON(text, into: repo)
            if result.servers.isEmpty {
                notice = result.skipped.isEmpty
                    ? "这段 JSON 里没有可导入的 MCP 服务。"
                    : "没有可导入的 HTTP/SSE 服务；跳过了：\(result.skipped.joined(separator: "、"))"
                noticeIsWarning = true
                return
            }
            var message = "已导入 \(result.servers.count) 个服务。"
            if !result.skipped.isEmpty {
                message += "跳过 \(result.skipped.count) 个不支持的条目（\(result.skipped.joined(separator: "、"))）。"
            }
            notice = message
            noticeIsWarning = false
            environment.refreshMCPTools()
            onImported()
        } catch {
            notice = "导入失败：\(MCPClient.describe(error))"
            noticeIsWarning = true
        }
    }
}
