import SwiftUI
import UniformTypeIdentifiers

/// 导入角色卡（Tavern V1/V2/V3 JSON，或 PNG 内嵌 `chara`）。
///
/// ## 为什么值得做
/// 这是这个品类里**拿到角色最常见的路径**：别人的角色卡是 PNG 或 JSON，
/// 而引擎早就能解析它们（`card_import.rs`）—— 只是**两端都没有界面**。
///
/// ## 这一页的取舍
/// - **先预览再创建**：卡片字段与落位逐条摊开，用户看清了再决定。
/// - **开场白如实处理**：`companions` 表没有开场白列 → 不假装能存，
///   显示出来 + 一键复制（用户可自己贴成第一条消息）。
/// - **内嵌世界书是可选开关**：导入后**绑定到这个角色**
///   （按伴侣合成才会算上它），并说明绑定语义。
struct CharacterCardImportView: View {

    /// 创建成功后的回调（通讯录刷新）。
    var onImported: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    enum Source: String, CaseIterable, Identifiable {
        case paste, file
        var id: String { rawValue }
        var title: String { self == .paste ? "粘贴文本" : "选择文件" }
    }

    @State private var source: Source = .paste
    @State private var draft = ""
    @State private var preview: CharacterCardImporter.Preview?
    @State private var importWorld = true
    @State private var showFilePicker = false
    @State private var notice: String?
    @State private var copied = false
    /// 保存时发现同名世界书：先挂起等待确认。挂起期间**不写库**（角色也不创建）。
    @State private var pendingOverwrite: OverwriteRequest?

    /// 待确认的同名覆盖请求。
    ///
    /// 保存的是待导入的预览与最终书名的**快照**：弹窗弹出后即使用户状态变化，
    /// 确认写入的也必须是弹窗里描述的那一份内容。
    private struct OverwriteRequest {
        let preview: CharacterCardImporter.Preview
        let worldbookName: String
        let existing: WorldbookRepository.Book
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        return List {
            // 第 271 轮：Aru 的页面骨架（副标题 + 大标题）
            YNPageHeaderRow(kicker: "迁移", title: "导入角色卡")

            inputSection(c)
            if let preview {
                previewSection(preview, colors: c)
                optionsSection(preview, colors: c)
            }
            YNNoticeSection(text: notice)
        }
        .ynPage(anchor: "导入角色卡")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("创建角色") { save() }
                    .disabled(preview == nil)
            }
        }
        .fileImporter(isPresented: $showFilePicker,
                      allowedContentTypes: [.json, .png, .image],
                      allowsMultipleSelection: false) { result in
            handleFilePick(result)
        }
        // B18：同名角色卡世界书要先确认再覆盖（取消则完全不写）。
        //
        // 用 `isPresented` 的显式 Binding 而不是 `item:`：挂起时同时驱动
        // 弹窗与「创建按钮无动作」，避免 isPresented 置 false 与动作执行
        // 谁先谁后（点「覆盖」必须真的写）。
        .confirmationDialog("将覆盖已有角色卡世界书？",
                            isPresented: Binding(
                                get: { pendingOverwrite != nil },
                                set: { if !$0 { pendingOverwrite = nil } }),
                            titleVisibility: .visible,
                            presenting: pendingOverwrite) { request in
            Button("覆盖并导入", role: .destructive) {
                confirmOverwrite(request)
            }
            Button("取消", role: .cancel) {
                // 取消 = 完全不写：不建角色、不动旧书。
                pendingOverwrite = nil
                notice = "已取消，未写入任何内容。"
            }
        } message: { request in
            Text("""
            将覆盖已有世界书《\(request.existing.name)》（归属：\(ownerText(request.existing.companionId))）。
            它的 JSON 与全部条目会被整本替换，归属改为本次新建的角色「\(request.preview.resolvedName)」；原内容与旧归属不会保留。
            确认后仍会创建一个新角色。
            """)
        }
    }

    // MARK: - 输入

    private func inputSection(_ c: YNTheme.Palette) -> some View {
        Section {
            Picker("来源", selection: $source) {
                ForEach(Source.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)

            if source == .paste {
                TextEditor(text: $draft)
                    .font(.caption.monospaced())
                    .frame(minHeight: 160)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    parsePasted()
                } label: {
                    Label("解析", systemImage: "wand.and.stars")
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Button {
                    showFilePicker = true
                } label: {
                    Label("选择 PNG / JSON 角色卡", systemImage: "doc.badge.plus")
                }
            }
        } header: {
            Text("角色卡")
        } footer: {
            Text("""
            支持 Tavern V1/V2/V3 的 JSON，以及 PNG 里内嵌 `tEXt/chara` 的角色卡（事实标准）。
            PNG 走的是引擎里已有的最小 chunk 解析，不是本机另写一套。
            """)
        }
    }

    // MARK: - 预览

    private func previewSection(_ preview: CharacterCardImporter.Preview,
                                colors c: YNTheme.Palette) -> some View {
        Section {
            LabeledContent("名字", value: preview.resolvedName)
            fieldRow("性格", preview.personality, c)
            fieldRow("描述", preview.description, c)
            fieldRow("系统提示词", preview.systemPrompt, c)
            if !preview.firstMes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("开场白").font(.subheadline)
                    Text(preview.firstMes)
                        .font(.caption)
                        .foregroundStyle(c.textSecondary)
                        .lineLimit(4)
                    Button {
                        UIPasteboard.general.string = preview.firstMes
                        copied = true
                    } label: {
                        Label(copied ? "已复制" : "复制开场白", systemImage: "doc.on.doc")
                            .font(.caption)
                    }
                }
                .padding(.vertical, 2)
            }
            if preview.hasWorld {
                LabeledContent("内嵌世界书", value: "\(preview.worldEntryCount) 条")
            } else if !preview.worldJSON.isEmpty {
                LabeledContent("内嵌世界书", value: "有数据但解析不出条目")
            }
        } header: {
            Text("预览（字段落位已写在各节页脚）")
        } footer: {
            Text("""
            落位：名字 → 名字；性格 → 人设；**描述 → 背景**（ST 的 description 是设定正文）；
            系统提示词 → 自定义角色指令。
            ⚠️ **开场白不会落库** —— `companions` 表没有这一列（两端都没有），
            所以这里只显示 + 复制，你要自己贴成第一条消息。
            """)
        }
    }

    private func fieldRow(_ title: String, _ value: String,
                          _ c: YNTheme.Palette) -> some View {
        Group {
            if !value.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.subheadline)
                    Text(value)
                        .font(.caption)
                        .foregroundStyle(c.textSecondary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - 选项

    private func optionsSection(_ preview: CharacterCardImporter.Preview,
                                colors c: YNTheme.Palette) -> some View {
        Section {
            Toggle("同时导入卡片自带的世界书", isOn: $importWorld)
                .tint(c.accent)
                .disabled(!preview.hasWorld)
        } header: {
            Text("选项")
        } footer: {
            Text(preview.hasWorld
                 ? "导入后它**归这个角色所有**（`worldbooks.companionId` = 该角色），只有 ta 的回合会带上（按伴侣合成）。想停用就去「世界书」页关掉那一本。"
                 : "这张卡没有可用的内嵌世界书，所以这一项不可用。")
        }
    }

    // MARK: - 解析 / 保存

    private func parsePasted() {
        copied = false
        preview = CharacterCardImporter.preview(json: draft)
        notice = preview == nil ? "解析失败：这不是一份可识别的角色卡 JSON（错误原因在绑定层丢失，见导入器注释）" : nil
        if preview != nil { importWorld = true }
    }

    private func handleFilePick(_ result: Result<[URL], Error>) {
        copied = false
        switch result {
        case .failure:
            notice = "选择文件失败"
        case .success(let urls):
            guard let url = urls.first else { return }
            // 安全作用域：不加会读不到 iCloud/其它 App 的文件
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                notice = "读不到这个文件（可能是 iCloud 未下载或权限不足）"
                return
            }
            preview = CharacterCardImporter.preview(bytes: data)
            notice = preview == nil
                ? "解析失败：不是可识别的角色卡（PNG 需内嵌 `tEXt/chara`，JSON 需 V1/V2/V3 结构）"
                : "已解析：\(url.lastPathComponent)"
            if preview != nil {
                importWorld = true
                draft = ""
            }
        }
    }

    /// 保存按钮：先**只读**查重，同名则挂起确认，确认前不写库。
    ///
    /// 查重放在界面（而不是 `save` / 仓储）是刻意的：仓储的按名覆盖语义
    /// 被幂等路径依赖，不能动；「要不要问用户」属于界面策略。
    private func save() {
        guard let preview else { return }
        // 只有真的会写世界书时才需要确认（没内嵌书 / 关了开关 / 没库）。
        var resolvedWorldbookName: String?
        if importWorld, preview.hasWorld, let database = environment.database {
            let plan: CharacterCardImporter.WorldbookPlan
            do {
                // 读失败必须中止：否则会把"查不到"当成"没有同名"直接覆盖。
                plan = try CharacterCardImporter.worldbookPlanChecked(
                    for: preview, database: database
                )
            } catch {
                notice = "无法确认是否同名，本次未导入。请稍后重试"
                return
            }
            if let existing = plan.existing {
                pendingOverwrite = OverwriteRequest(
                    preview: preview,
                    worldbookName: plan.name,
                    existing: existing
                )
                return
            }
            resolvedWorldbookName = plan.name
        }
        commit(preview, worldbookName: resolvedWorldbookName)
    }

    /// 用户在确认弹窗里选了「覆盖并导入」。
    private func confirmOverwrite(_ request: OverwriteRequest) {
        pendingOverwrite = nil
        guard let database = environment.database else {
            notice = "运行环境未就绪"
            return
        }
        // 写入前复核：弹窗描述的那一行必须仍然存在且 id 未变，
        // 否则可能覆盖到弹窗里没描述的内容。
        do {
            let plan = try CharacterCardImporter.worldbookPlanChecked(
                for: request.preview, database: database
            )
            guard let current = plan.existing,
                  current.id == request.existing.id else {
                notice = "目标世界书已被修改或删除，本次未导入"
                return
            }
        } catch {
            notice = "无法确认目标世界书状态，本次未导入"
            return
        }
        commit(request.preview, worldbookName: request.worldbookName)
    }

    /// 真正落库（新建角色 + 按最终书名写入 / 覆盖世界书）。
    private func commit(_ preview: CharacterCardImporter.Preview,
                        worldbookName: String?) {
        do {
            try CharacterCardImporter.save(
                preview,
                importWorld: importWorld,
                companions: environment.companions,
                database: environment.database,
                worldbookName: worldbookName
            )
            onImported()
            dismiss()
        } catch let error as CharacterCardImporter.ImportError {
            notice = error.message
        } catch {
            notice = "创建失败：写库出错（见 App 日志 card.import）"
        }
    }

    /// 归属文案（读不到角色名时退回 id）。
    private func ownerText(_ companionId: Int64?) -> String {
        guard let id = companionId else { return "全局" }
        guard let repo = environment.companions,
              let companion = try? repo.fetch(id: id) else {
            return "角色 #\(id)"
        }
        return "角色：\(companion.name)"
    }
}
