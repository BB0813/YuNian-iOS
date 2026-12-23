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
                Text("左滑可删除。启用的服务会向模型提供工具（工具集 mcp，可在「系统连接 → 模型可见性」一键隐藏）。工具由 iOS 直接调用服务端，不经过引擎。")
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
                Text("当前只支持 Streamable HTTP（MCP 2025-03-26）。旧版 HTTP+SSE 与 OAuth 登录暂未支持；访问令牌保存在钥匙串，不写入数据库。")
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
        let badge: String
        if !server.enabled {
            badge = "已停用"
        } else if count > 0 {
            badge = "\(count) 个工具"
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
            return
        }
        servers = MCPServerStore.servers(from: repo)
        var counts: [String: Int] = [:]
        for server in servers {
            counts[server.id] = MCPServerStore.cachedTools(serverId: server.id, from: repo).count
        }
        toolCounts = counts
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
    @State private var token: String = ""
    @State private var enabled: Bool
    @State private var hasExistingToken = false
    @State private var didLoadToken = false
    @State private var probe: ProbeState = .idle
    @State private var probedTools: [MCPToolDescriptor] = []
    @State private var notice: String?
    @State private var noticeIsWarning = false

    init(server: MCPServerConfig?, onFinished: @escaping () -> Void = {}) {
        self.existing = server
        self.onFinished = onFinished
        _name = State(initialValue: server?.name ?? "")
        _url = State(initialValue: server?.url ?? "")
        _enabled = State(initialValue: server?.enabled ?? true)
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
                SecureField(hasExistingToken ? "已保存（留空保持不变）" : "访问令牌（可选）", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("认证")
            } footer: {
                Text("以 `Authorization: Bearer <令牌>` 发送。令牌保存在本机钥匙串，不写入数据库、不进备份。")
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
                                Text(tool.name)
                                    .font(.subheadline)
                                    .foregroundStyle(c.textPrimary)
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
        }
        .onChange(of: name) { _, _ in resetProbe() }
        .onChange(of: url) { _, _ in resetProbe() }
        .onChange(of: token) { _, _ in resetProbe() }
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

    private func effectiveToken() -> String {
        let typed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        if let existing { return MCPServerStore.token(for: existing.id) }
        return ""
    }

    private func candidate() -> MCPServerConfig? {
        if let error = MCPServerValidation.error(name: name, url: url) {
            notice = error
            noticeIsWarning = true
            return nil
        }
        return MCPServerConfig(
            id: existing?.id ?? UUID().uuidString,
            name: MCPServerValidation.cleanName(name),
            url: MCPServerValidation.cleanURL(url),
            transport: MCPServerConfig.httpTransport,
            enabled: enabled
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
            let result = try await MCPToolBridge.probe(server: config, token: effectiveToken())
            probedTools = result.tools
            probe = .success(result.tools.count)
        } catch {
            probe = .failed(MCPClient.describe(error))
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
        do {
            if !trimmedToken.isEmpty {
                try MCPServerStore.setToken(trimmedToken, for: id)
            }
        } catch {
            notice = "保存访问令牌失败（钥匙串不可用）：\(error.localizedDescription)"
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
        environment.refreshMCPTools()
        onFinished()
        dismiss()
    }
}
