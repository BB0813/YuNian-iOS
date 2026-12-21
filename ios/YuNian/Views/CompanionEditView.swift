import SwiftUI
import UniformTypeIdentifiers

/// 角色卡 JSON 的文件容器（走系统 `.fileExporter`，与 `BackupDocument` 同一套做法：
/// 让用户自己决定存到"文件"App 的哪里，而不是我们替他决定路径）。
struct CharacterCardDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .png] }

    /// 实际字节。JSON 导出时是 UTF-8 文本，PNG 导出时是整张图片
    /// —— 两者走**同一个** `.fileExporter`（这个视图已经有一个导出器，
    /// 再挂第二个会踩「一个视图只能有可靠呈现锚点」的老坑）。
    var data: Data

    init(text: String) { self.data = Data(text.utf8) }
    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// 角色编辑（新建 / 修改人设）。
///
/// ## 为什么必须有
/// `CompanionRepository` 早就有 `create` / `update` / `delete`，
/// 但 iOS **没有任何界面调用它们** —— 通讯录是只读的，
/// 用户既不能建角色、也不能改人设（连内置角色的性格都动不了）。
/// 这与技能页 / 世界书页是同一种病：**存储层在、入口没有**。
///
/// ## 这个表单只做"引擎真的会读"的字段
/// Rust 侧 `native_gateway.rs::to_profile` 逐字段读这 7 列：
/// `name / age / personality / speakingStyle / backstory / rawPrompt / systemPrompt`。
/// 界面把它们按**引擎拼提示词的顺序**摆出来，并在页脚写清每条会变成什么 ——
/// 否则用户改了一个引擎不读的字段，会以为"改了没用"。
/// （`tags` / `avatarUrl` 引擎不读：前者只用于识别"默认角色"，后者只影响显示。）
///
/// ## 保存**不动** `updatedAt`
/// 与 Android 的 `@Update` 一致：编辑人设不该让列表顺序跳变
/// （需要刷新时间戳的路径是对话流程里的 `touch(id:)`）。
struct CompanionEditView: View {

    /// nil = 新建。
    let companion: CompanionRepository.Companion?
    /// 保存成功后回调（列表刷新）。
    var onSaved: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var avatarUrl = ""
    @State private var ageText = ""
    @State private var personality = ""
    @State private var speakingStyle = ""
    @State private var backstory = ""
    @State private var rawPrompt = ""
    @State private var systemPrompt = ""
    @State private var tags = ""
    @State private var notice: String?

    // 导出（第 214 轮）：与备份导出同一条系统路径
    @State private var exportDocument: CharacterCardDocument?
    @State private var showExporter = false
    @State private var exportNotice: String?
    /// 当前导出的是 PNG（第 258 轮）。同一个 fileExporter 按格式切换
    /// contentType 与文件名 —— 不挂第二个导出器。
    @State private var exportIsPNG = false

    private var isNew: Bool { companion == nil }

    var body: some View {
        let c = YNTheme.palette(scheme)
        return List {
            Section {
                LabeledContent("名字") {
                    TextField("必填", text: $name)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("头像 URL") {
                    TextField("可留空", text: $avatarUrl)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                LabeledContent("年龄") {
                    TextField("可留空", text: $ageText)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numberPad)
                }
            } header: {
                Text("基本信息")
            } footer: {
                Text("年龄留空就不注入「年龄：N岁」这一行；名字会进入提示词的「你是{名字}」一句。")
            }

            Section {
                field("人设", text: $personality,
                      hint: "会拼成「人设：…」。这是最主要的性格设定。")
                field("说话风格", text: $speakingStyle,
                      hint: "会拼成「说话风格：…」。留空则不注入这一行。")
                field("背景", text: $backstory,
                      hint: "会拼成「背景：…」。留空则不注入这一行。")
            } header: {
                Text("人设")
            } footer: {
                Text("这三项按上面顺序拼进【角色设定】，顺序与引擎一致（不要以为顺序无所谓 —— 它决定模型先看到什么）。")
            }

            Section {
                field("原始提示词", text: $rawPrompt,
                      hint: "ST 角色卡的 raw prompt。⚠️ 与「人设」重复（互相包含）时**会被引擎自动省略**，所以别把它抄一遍到人设里。")
                field("自定义角色指令", text: $systemPrompt,
                      hint: "会作为**单独一段**【自定义角色指令】追加在人设之后，优先级观感上最高。")
            } header: {
                Text("进阶")
            } footer: {
                Text("引擎实际读的是这 7 列：名字 / 年龄 / 人设 / 说话风格 / 背景 / 原始提示词 / 自定义角色指令。写在这里之外的内容不会进提示词。")
            }

            Section {
                LabeledContent("标签") {
                    TextField("逗号分隔", text: $tags)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
            } header: {
                Text("高级")
            } footer: {
                Text("""
                标签**不进提示词**。它只用于识别「默认角色」，而识别是**两条路**：
                先看标签，再看**名字兜底**（`isDefaultExperienceCompanion`）。
                也就是说**光清标签不够** —— 名字还匹配内置角色时它仍被当作默认角色，
                删掉后依然会记住「用户删过默认角色」。不确定就别改这一项。
                """)
            }

            YNNoticeSection(text: notice)

            // 导出只在"已存在的角色"上出现：新建还没落库，导出的是一份没保存的草稿，
            // 那种"点了会得到什么"说不清楚，不如不给。
            if !isNew {
                exportSection(c)
            }
        }
        .ynListCanvas()
        .navigationTitle(isNew ? "新建角色" : "编辑角色")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear(perform: load)
        // 导出到「文件」：与备份导出同一条路径（FileDocument + fileExporter）
        .fileExporter(
            isPresented: $showExporter,
            document: exportDocument,
            contentType: exportIsPNG ? .png : .json,
            defaultFilename: exportIsPNG ? exportFileName + ".png" : exportFileName
        ) { result in
            if case .failure = result {
                exportNotice = "导出失败（系统文件选择器返回错误）"
            } else if exportIsPNG {
                exportNotice = "已导出 \(exportFileName).png —— 角色卡 JSON 内嵌在 tEXt/chara，SillyTavern 可直接导入。"
            } else {
                exportNotice = "已导出 \(exportFileName).json —— 可直接导入 SillyTavern 或本 App 的「导入角色卡」。"
            }
        }
    }

    // MARK: - 导出（与「导入角色卡」对称）

    /// 导出这一份角色卡。
    ///
    /// ## 三处**已知损失**都写在页脚里
    /// 开场白（表里没有这一列）／只带第一本专属世界书／只出 JSON 不出 PNG
    /// （生成合法 PNG 要做 CRC32 + IDAT + zlib 包装，没把握产出"别人一定能导入"
    /// 的文件之前不放按钮）。宁可少一个按钮，也不生成坏文件。
    @ViewBuilder
    private func exportSection(_ c: YNTheme.Palette) -> some View {
        let result = exportResult
        Section {
            LabeledContent("将嵌入世界书",
                           value: result.embeddedBookName.map { "\($0)（\(result.embeddedEntryCount) 条）" }
                               ?? "无")
            Button {
                UIPasteboard.general.string = result.json
                exportNotice = "已复制角色卡 JSON 到剪贴板"
            } label: {
                Label("复制 JSON", systemImage: "doc.on.doc")
            }
            Button {
                exportIsPNG = false
                exportDocument = CharacterCardDocument(text: result.json)
                showExporter = true
            } label: {
                Label("导出 .json 文件", systemImage: "square.and.arrow.up")
            }
            Button {
                guard let companion, let database = environment.database else { return }
                guard let png = CharacterCardExporter.exportPNG(
                    companion: companion, database: database
                ) else {
                    exportNotice = "PNG 生成失败（图片渲染或压缩出错）"
                    return
                }
                exportIsPNG = true
                exportDocument = CharacterCardDocument(data: png.data)
                showExporter = true
            } label: {
                Label("导出 .png 角色卡", systemImage: "photo")
            }
            if let exportNotice {
                Text(exportNotice).font(.caption).foregroundStyle(c.textSecondary)
            }
        } header: {
            Text("导出角色卡")
        } footer: {
            Text("""
            导出的是 Tavern V2 —— 能被 SillyTavern 直接导入，也能被本 App 的
            「导入角色卡」原样吃回来（往返有测试）。
            .png 是社区常用形态：图片只是壳，角色卡 JSON 内嵌在 `tEXt` 的 `chara` 键里（base64）。
            ⚠️ 三处已知损失：① **开场白为空**（`companions` 表没有这一列，导入时就没存下来）；
            ② 只嵌入**第一本启用的专属世界书**\(result.ownedBookCount > 1 ? "（这个角色有 \(result.ownedBookCount) 本）" : "")；
            ③ 「说话风格」没有对应的卡片字段 → 会并入 description，**再导入时会落在「背景」里**
            （不会回到「说话风格」）。
            """)
        }
    }

    /// 导出内容（每次都按当前库里的人设重算 —— 页面上正在编辑但未保存的改动**不算**）。
    private var exportResult: CharacterCardExporter.ExportResult {
        guard let companion, let database = environment.database else {
            return CharacterCardExporter.ExportResult(json: "{}", fileName: "character-card",
                                                      embeddedBookName: nil,
                                                      embeddedEntryCount: 0, ownedBookCount: 0)
        }
        return CharacterCardExporter.export(companion: companion, database: database)
    }

    private var exportFileName: String { exportResult.fileName }

    // MARK: - 字段

    private func field(_ title: String, text: Binding<String>, hint: String) -> some View {
        let c = YNTheme.palette(scheme)
        return VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline)
            TextField("可留空", text: text, axis: .vertical)
                .lineLimit(2...6)
                .textFieldStyle(.plain)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(c.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            Text(hint)
                .font(.caption2)
                .foregroundStyle(c.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    // MARK: - 数据

    private func load() {
        guard let companion else { return }
        name = companion.name
        avatarUrl = companion.avatarUrl ?? ""
        ageText = companion.age.map(String.init) ?? ""
        personality = companion.personality
        speakingStyle = companion.speakingStyle ?? ""
        backstory = companion.backstory ?? ""
        rawPrompt = companion.rawPrompt ?? ""
        systemPrompt = companion.systemPrompt ?? ""
        tags = companion.tags ?? ""
    }

    private func save() {
        guard let repo = environment.companions else {
            notice = "运行环境未就绪"
            return
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        let age = Int(ageText.trimmingCharacters(in: .whitespaces))

        func optional(_ value: String) -> String? {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        do {
            if var existing = companion {
                // ⚠️ 保留原 `updatedAt`：编辑人设不该让列表顺序跳变（与 Android 的 @Update 一致）
                existing.name = trimmedName
                existing.avatarUrl = optional(avatarUrl)
                existing.age = age
                existing.personality = personality.trimmingCharacters(in: .whitespacesAndNewlines)
                existing.speakingStyle = optional(speakingStyle)
                existing.backstory = optional(backstory)
                existing.rawPrompt = optional(rawPrompt)
                existing.systemPrompt = optional(systemPrompt)
                existing.tags = optional(tags)
                try repo.update(existing)
            } else {
                _ = try repo.create(
                    name: trimmedName,
                    personality: personality.trimmingCharacters(in: .whitespacesAndNewlines),
                    age: age,
                    backstory: optional(backstory),
                    speakingStyle: optional(speakingStyle),
                    avatarUrl: optional(avatarUrl),
                    tags: optional(tags),
                    rawPrompt: optional(rawPrompt),
                    systemPrompt: optional(systemPrompt)
                )
            }
            onSaved()
            dismiss()
        } catch {
            notice = "保存失败：写库出错（见 App 日志 repo.companion）"
        }
    }
}
