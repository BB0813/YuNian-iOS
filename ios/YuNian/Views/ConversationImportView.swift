import SwiftUI
import UniformTypeIdentifiers

/// 导入聊天记录（ChatGPT / Claude 导出，或 Markdown 纯文本）。
///
/// ## 为什么值得做
///
/// 换 App 最痛的不是"重新开始"，是**舍不得那几百条对话**。
/// 没有导入，迁移成本高到直接劝退 —— 这是唯一一件「不做就永久损失用户」的功能，
/// 其余（账本、诊断、用量）都是体验优化。
///
/// ## 这一页的取舍
///
/// - **先解析再预览**：文件选完立刻摊开会话列表，用户看清了再决定导哪些。
/// - **一个角色只有一条 chat 会话**（`conversationId == companionId`），
///   所以多选时按时间**合并**进同一条；文本格式没有真实时间，
///   多选会把顺序搞乱 —— 那种情况下只允许选一个。
/// - **追加而不是覆盖**：导入不删除任何已有消息。
///   目标角色已有记录时在页脚明确说"会追加到已有 N 条之后"。
struct ConversationImportView: View {

    /// 导入成功后的回调（会话列表刷新）。
    var onImported: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    @State private var conversations: [ConversationImporter.ImportedConversation] = []
    @State private var selected: Set<String> = []
    @State private var source: ConversationImporter.Source?
    @State private var fileName: String?
    @State private var notice: String?

    @State private var companions: [CompanionRepository.Companion] = []
    @State private var targetCompanionId: Int64?
    @State private var existingCount: Int?

    @State private var showFilePicker = false
    @State private var importing = false

    var body: some View {
        let c = YNTheme.palette(scheme)
        return List {
            // 第 271 轮：Aru 的页面骨架（副标题 + 大标题）
            YNPageHeaderRow(kicker: "迁移", title: "导入聊天记录")

            fileSection(c)
            if !conversations.isEmpty {
                selectionSection(c)
                targetSection(c)
                summarySection(c)
            }
            YNNoticeSection(text: notice)
        }
        .ynPage(anchor: "导入聊天记录")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("导入") { performImport() }
                    .disabled(!canImport || importing)
            }
        }
        .fileImporter(isPresented: $showFilePicker,
                      allowedContentTypes: [.json, .plainText, .text],
                      allowsMultipleSelection: false) { result in
            handleFilePick(result)
        }
        .task { loadCompanions() }
        .onChange(of: targetCompanionId) { _, _ in refreshExistingCount() }
    }

    // MARK: - 文件

    private func fileSection(_ c: YNTheme.Palette) -> some View {
        Section {
            Button {
                showFilePicker = true
            } label: {
                Label(conversations.isEmpty ? "选择导出文件" : "换一个文件",
                      systemImage: "doc.badge.plus")
            }
            if let fileName {
                LabeledContent("已读取", value: fileName)
                if let source {
                    LabeledContent("识别为", value: source.rawValue)
                }
            }
        } header: {
            Text("来源")
        } footer: {
            Text("""
            支持 ChatGPT 的 `conversations.json`、Claude 的 `conversations.json`，
            以及 `**User:**` / `用户:` 这类说话人标记的 Markdown 或纯文本。
            文件只在本机解析，不会上传到任何地方。
            """)
        }
    }

    // MARK: - 会话选择

    private func selectionSection(_ c: YNTheme.Palette) -> some View {
        Section {
            ForEach(conversations) { conversation in
                Button {
                    toggle(conversation)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Image(systemName: selected.contains(conversation.id)
                              ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected.contains(conversation.id) ? c.accent : c.textTertiary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(conversation.title)
                                .font(.subheadline)
                                .foregroundStyle(c.textPrimary)
                                .lineLimit(1)
                            Text(detailLine(conversation))
                                .font(.caption)
                                .foregroundStyle(c.textSecondary)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .buttonStyle(.plain)
            }
        } header: {
            HStack {
                Text("要导入的会话")
                Spacer()
                Text("\(selected.count)/\(conversations.count)")
                    .font(.caption)
                    .foregroundStyle(c.textSecondary)
            }
        } footer: {
            if source == .markdown {
                Text("文本格式没有真实时间戳，所以这里**只能选一个** —— 多选会让消息顺序错乱。")
            } else if selected.count > 1 {
                Text("选中的 \(selected.count) 个会话会**按时间合并**成一条对话，导入到同一个角色。")
            }
        }
    }

    private func detailLine(_ conversation: ConversationImporter.ImportedConversation) -> String {
        var parts = ["\(conversation.messageCount) 条"]
        if conversation.userMessageCount > 0 || conversation.assistantMessageCount > 0 {
            parts.append("你 \(conversation.userMessageCount) · 角色 \(conversation.assistantMessageCount)")
        }
        if conversation.createdAtMs > 0 {
            let date = Date(timeIntervalSince1970: Double(conversation.createdAtMs) / 1000)
            parts.append(date.formatted(date: .abbreviated, time: .omitted))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 目标角色

    private func targetSection(_ c: YNTheme.Palette) -> some View {
        Section {
            if companions.isEmpty {
                Text("还没有角色。导入前请先在「通讯录」创建一个角色。")
                    .font(.caption)
                    .foregroundStyle(c.textSecondary)
            } else {
                Picker("导入到", selection: $targetCompanionId) {
                    Text("请选择").tag(Int64?.none)
                    ForEach(companions) { companion in
                        Text(companion.name).tag(Int64?.some(companion.id))
                    }
                }
                .pickerStyle(.menu)
            }
        } header: {
            Text("目标角色")
        } footer: {
            Text("消息会写进这个角色的对话里。导入**不会删除**任何已有记录。")
        }
    }

    // MARK: - 汇总

    private func summarySection(_ c: YNTheme.Palette) -> some View {
        Section {
            LabeledContent("将导入", value: "\(selectedMessageCount) 条消息")
            if let existingCount, existingCount > 0 {
                LabeledContent("该角色已有", value: "\(existingCount) 条")
            }
        } footer: {
            if let existingCount, existingCount > 0 {
                Text("""
                导入后会**追加**到已有记录之后（按时间排序）。
                如果时间范围重叠，新旧消息会交错显示 —— 这是预期行为，不是数据错乱。
                """)
            } else {
                Text("导入的消息可以正常搜索、删除，和原生对话没有区别。")
            }
        }
    }

    // MARK: - 状态

    private var selectedConversations: [ConversationImporter.ImportedConversation] {
        conversations.filter { selected.contains($0.id) }
    }

    private var selectedMessageCount: Int {
        selectedConversations.reduce(0) { $0 + $1.messageCount }
    }

    private var canImport: Bool {
        guard !selectedConversations.isEmpty else { return false }
        // 文本格式没有时间戳 —— 多选会错乱，只允许一个
        if source == .markdown, selectedConversations.count > 1 { return false }
        return targetCompanionId != nil
    }

    // MARK: - 动作

    private func loadCompanions() {
        guard let repo = environment.companions else { return }
        companions = (try? repo.fetchAll()) ?? []
        if targetCompanionId == nil, companions.count == 1 {
            targetCompanionId = companions[0].id
        }
    }

    private func refreshExistingCount() {
        guard let companionId = targetCompanionId,
              let repo = environment.messages else {
            existingCount = nil
            return
        }
        existingCount = try? repo.count(conversationId: companionId, conversationType: .chat)
    }

    private func toggle(_ conversation: ConversationImporter.ImportedConversation) {
        if selected.contains(conversation.id) {
            selected.remove(conversation.id)
            return
        }
        if source == .markdown {
            // 单选：文本格式没有时间，多选必然错乱
            selected = [conversation.id]
        } else {
            selected.insert(conversation.id)
        }
    }

    private func handleFilePick(_ result: Result<[URL], Error>) {
        switch result {
        case .failure:
            notice = "选择文件失败"
        case let .success(urls):
            guard let url = urls.first else { return }
            // 安全作用域：不加会读不到 iCloud / 其它 App 的文件
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            guard let data = try? Data(contentsOf: url) else {
                notice = "读不到这个文件（可能是 iCloud 未下载或权限不足）"
                return
            }

            let (detected, outcome) = ConversationImporter.import(bytes: data)
            switch outcome {
            case let .success(parsed) where !parsed.isEmpty:
                source = detected
                conversations = parsed
                // 默认全选（文本格式只选第一个）
                selected = detected == .markdown
                    ? Set([parsed[0].id])
                    : Set(parsed.map(\.id))
                fileName = url.lastPathComponent
                notice = "已解析 \(parsed.count) 个会话，共 \(parsed.reduce(0) { $0 + $1.messageCount }) 条消息"
                refreshExistingCount()
            case .success:
                notice = "这个文件里没有可导入的会话。"
            case let .unrecognized(hint):
                // 认不出格式时**必须给具体原因** —— 只说"格式错误"用户没法自救
                notice = "无法识别：\(hint)"
            }
        }
    }

    private func performImport() {
        guard canImport,
              let companionId = targetCompanionId,
              let repo = environment.messages else {
            notice = "运行环境未就绪"
            return
        }

        importing = true
        let messages = ConversationImporter.mergedMessages(selectedConversations)
        let items = messages.map {
            (isFromUser: $0.isFromUser, content: $0.text, timestampMs: $0.timestampMs)
        }

        do {
            // 整批一个事务：要么全进，要么一条都不进
            try repo.insertBatch(items, conversationId: companionId, conversationType: .chat)
            onImported()
            dismiss()
        } catch {
            importing = false
            notice = "导入失败：\(error.localizedDescription)。没有写入任何消息。"
        }
    }
}
