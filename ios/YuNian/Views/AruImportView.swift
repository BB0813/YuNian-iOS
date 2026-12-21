import SwiftUI
import UniformTypeIdentifiers

/// 导入 Aru 备份（`.polarisarchive`）。
///
/// ## 为什么要做
///
/// 迁移成本决定用户会不会走。Aru 的备份里是**完整的协作者 + 全部对话 + 记忆 + 世界书** ——
/// 能读它，用户换过来就只是点一下；不能读，就得全部重来。
///
/// ## 这一页的取舍
///
/// - **先解包再预览**：选完文件立刻列出「有哪些协作者、各多少条」，
///   用户看清了再决定导谁。解包在临时目录，退出即删。
/// - **世界书是全局的**：它在 Aru 里不属于任何协作者，
///   所以单独一个开关，且**同名整本覆盖**（与「角色卡导入」同一语义）。
/// - **不覆盖任何已有角色**：每次导入都新建一个角色。
///   想合并到已有角色应该走「聊天记录导入」，不是这里。
struct AruImportView: View {

    /// 导入成功后的回调（通讯录 / 会话列表刷新）。
    var onImported: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    @State private var backup: AruBackup?
    @State private var collaborators: [AruBackup.CollaboratorPreview] = []
    @State private var selected: Set<String> = []
    @State private var fileName: String?
    @State private var notice: String?

    @State private var includeMemories = true
    @State private var includeWorldbooks = true
    @State private var worldbookCount = 0

    @State private var showFilePicker = false
    @State private var importing = false

    var body: some View {
        let c = YNTheme.palette(scheme)
        return List {
            // 第 271 轮：Aru 的页面骨架（副标题 + 大标题）
            YNPageHeaderRow(kicker: "迁移", title: "导入 Aru 备份")

            fileSection(c)
            if !collaborators.isEmpty {
                selectionSection(c)
                optionsSection(c)
                summarySection(c)
            }
            YNNoticeSection(text: notice)
        }
        .ynPage(anchor: "导入 Aru 备份")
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
                      allowedContentTypes: Self.allowedTypes,
                      allowsMultipleSelection: false) { result in
            handleFilePick(result)
        }
        .onDisappear { cleanup() }
    }

    /// `.polarisarchive` 不是系统注册的 UTType。
    ///
    /// ⚠️ **不能用 `UTType(filenameExtension:)`** —— 未注册的扩展名拿到的是
    /// **动态类型**（`dyn.*`），文件选择器不认为它符合任何常规类型，
    /// 结果是**文件被灰掉、根本选不中**（实测：文件就在「我的 iPhone」里，
    /// 选择器却一个都不显示）。看起来像 App 坏了。
    ///
    /// 用 `.item`（`public.item`，所有文件都符合）—— 宁可让用户多翻两下目录，
    /// 也不要让他选不中自己的备份。选错文件会在解析层报可读错误。
    private static var allowedTypes: [UTType] {
        [.item]
    }

    // MARK: - 文件

    private func fileSection(_ c: YNTheme.Palette) -> some View {
        Section {
            Button {
                showFilePicker = true
            } label: {
                Label(collaborators.isEmpty ? "选择 .polarisarchive" : "换一个备份",
                      systemImage: "shippingbox")
            }
            if let fileName {
                LabeledContent("已读取", value: fileName)
            }
        } header: {
            Text("备份包")
        } footer: {
            Text("""
            在 Aru 里走「设置 → 备份 → 保存一份备份」拿到的 `.polarisarchive` 文件。
            解包只在本机临时目录进行，退出这一页就删掉。
            """)
        }
    }

    // MARK: - 协作者选择

    private func selectionSection(_ c: YNTheme.Palette) -> some View {
        Section {
            ForEach(collaborators) { collaborator in
                Button {
                    toggle(collaborator)
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: selected.contains(collaborator.id)
                              ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected.contains(collaborator.id) ? c.accent : c.textTertiary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(collaborator.name.isEmpty ? "（未命名）" : collaborator.name)
                                .font(.subheadline)
                                .foregroundStyle(c.textPrimary)
                                .lineLimit(1)
                            Text(detailLine(collaborator))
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
                Text("要导入的协作者")
                Spacer()
                Text("\(selected.count)/\(collaborators.count)")
                    .font(.caption)
                    .foregroundStyle(c.textSecondary)
            }
        } footer: {
            Text("每个协作者会**新建一个予念角色**（不会合并进已有角色），对话按时间顺序还原。")
        }
    }

    private func detailLine(_ collaborator: AruBackup.CollaboratorPreview) -> String {
        var parts: [String] = []
        if collaborator.conversationCount > 0 {
            parts.append("\(collaborator.conversationCount) 段对话")
        }
        parts.append("\(collaborator.messageCount) 条消息")
        if collaborator.memoryCount > 0 {
            parts.append("\(collaborator.memoryCount) 条记忆")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 选项

    private func optionsSection(_ c: YNTheme.Palette) -> some View {
        Section {
            Toggle("同时导入条目记忆", isOn: $includeMemories)
                .tint(c.accent)
            Toggle("同时导入世界书", isOn: $includeWorldbooks)
                .tint(c.accent)
                .disabled(worldbookCount == 0)
        } header: {
            Text("选项")
        } footer: {
            if worldbookCount == 0 {
                Text("这个备份里没有世界书。")
            } else {
                Text("""
                世界书在 Aru 里是**全局**的，不属于任何协作者 —— 所以只导一次。
                当前备份有 \(worldbookCount) 本；**同名的会被整本覆盖**。
                """)
            }
        }
    }

    // MARK: - 汇总

    private func summarySection(_ c: YNTheme.Palette) -> some View {
        Section {
            LabeledContent("将新建角色", value: "\(selected.count) 个")
            LabeledContent("将导入消息", value: "\(selectedMessageCount) 条")
            if includeMemories {
                LabeledContent("将导入记忆", value: "\(selectedMemoryCount) 条")
            }
        } footer: {
            Text("导入完成后可以逐个角色编辑人设、删除不想要的记录。")
        }
    }

    // MARK: - 状态

    private var selectedCollaborators: [AruBackup.CollaboratorPreview] {
        collaborators.filter { selected.contains($0.id) }
    }

    private var selectedMessageCount: Int {
        selectedCollaborators.reduce(0) { $0 + $1.messageCount }
    }

    private var selectedMemoryCount: Int {
        selectedCollaborators.reduce(0) { $0 + $1.memoryCount }
    }

    private var canImport: Bool {
        !selectedCollaborators.isEmpty && environment.database != nil
    }

    // MARK: - 动作

    private func toggle(_ collaborator: AruBackup.CollaboratorPreview) {
        if selected.contains(collaborator.id) {
            selected.remove(collaborator.id)
        } else {
            selected.insert(collaborator.id)
        }
    }

    private func cleanup() {
        backup?.cleanup()
        backup = nil
    }

    private func handleFilePick(_ result: Result<[URL], Error>) {
        cleanup()
        collaborators = []
        selected = []
        worldbookCount = 0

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

            do {
                let opened = try AruBackup(archive: data)
                let list = try opened.collaborators()
                let books = try opened.worldbooks()

                backup = opened
                collaborators = list
                worldbookCount = books.count
                // 默认全选 —— 用户选备份就是为了全部搬过来
                selected = Set(list.map(\.id))
                fileName = url.lastPathComponent

                let total = list.reduce(0) { $0 + $1.messageCount }
                notice = "已解析 \(list.count) 个协作者、\(total) 条消息、\(books.count) 本世界书"
            } catch let failure as AruArchive.Failure {
                notice = failure.description
            } catch let failure as AruBackup.Failure {
                notice = failure.description
            } catch {
                notice = "打不开这个备份：\(error.localizedDescription)"
            }
        }
    }

    private func performImport() {
        guard let backup,
              let database = environment.database,
              let messages = environment.messages else {
            notice = "运行环境未就绪"
            return
        }
        // 世界书仓储没挂在 AppEnvironment 上（只有角色卡那几处按需构造），
        // 这里跟着同样的用法走，不为了一个页面去改全局环境。
        let worldbooks = WorldbookRepository(database: database)

        importing = true
        var imported = 0
        var failed: [String] = []

        for (index, collaborator) in selectedCollaborators.enumerated() {
            do {
                _ = try AruImportService.import(
                    backup: backup,
                    collaborator: collaborator,
                    includeMemories: includeMemories,
                    // 世界书是全局的 —— 只在第一个协作者那里导一次，
                    // 否则 N 个协作者会把同一本书覆盖 N 遍
                    includeWorldbooks: includeWorldbooks && index == 0,
                    database: database,
                    messageRepository: messages,
                    worldbookRepository: worldbooks
                )
                imported += 1
            } catch {
                failed.append(collaborator.name.isEmpty ? "（未命名）" : collaborator.name)
            }
        }

        importing = false

        if failed.isEmpty {
            onImported()
            dismiss()
        } else if imported == 0 {
            notice = "导入失败：\(failed.joined(separator: "、"))。没有写入任何数据。"
        } else {
            // 部分成功必须如实说 —— 只说"成功"会让用户以为全导进来了
            notice = "已导入 \(imported) 个；\(failed.joined(separator: "、")) 失败（可能名字为空或没有可导入的消息）。"
        }
    }
}
