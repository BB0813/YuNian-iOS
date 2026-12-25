import SwiftUI

// 一级页面。
//
// v7 的结构：**消息**（`MessagesListView.swift`）/ **通讯录**（本页）/ **我**
// （`MeView.swift`）。消息列表把单聊与群聊合并成一张表，
// 自绘抽屉「走廊」已删（理由见 `MessagesListView.swift` 的文件头注释）。

struct ConversationRow: View {
    let row: ConversationRepository.ConvRow
    /// 置顶 / 免打扰由列表层算好传进来（行内不查库 —— 渲染保持纯函数）。
    let isPinned: Bool
    let isMuted: Bool

    /// 这一行要不要画未读标记。免打扰**不改数据只改显示**：
    /// 未读本身还在（角标、"已读"滑动都不受影响），只是这一行不提示。
    private var showsUnread: Bool { row.hasUnread && !isMuted }

    var body: some View {
        // v6：行语言收进 `YNRow`（头像 44 + 标题 + 预览 + 右上时间 + 右下未读点）。
        // 之前这一行是会话列表单独写的一份 HStack/VStack，
        // 与通讯录、群列表并排时三张脸 —— `DESIGN.md` §7.1 硬约定 3 就是为它立的。
        YNRow(
            leading: .avatar(url: row.avatarUrl, name: row.name, size: YNTheme.Size.avatarRow),
            title: row.name,
            subtitle: row.lastMessageFromUser ? "我：\(row.preview)" : row.preview,
            // 未读 = 名字 semibold + 圆点，**两者同时出现**（T6：不只靠颜色）
            titleWeight: showsUnread ? .semibold : .regular,
            titleSymbols: [isPinned ? "pin.fill" : nil, isMuted ? "bell.slash" : nil]
                .compactMap { $0 },
            subtitleLineLimit: 1,
            topTrailing: row.lastMessageAt.map { ListTimeFormat.string(milliseconds: $0) },
            trailing: showsUnread ? .unread : .none
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.accessibilityLabel(row, isPinned: isPinned, isMuted: isMuted))
    }

    /// 读屏文案：把"置顶/免打扰/未读/条数"说清楚（视觉上它们是颜色与位置，读屏读不到）。
    private static func accessibilityLabel(_ row: ConversationRepository.ConvRow,
                                           isPinned: Bool, isMuted: Bool) -> String {
        var parts = [row.name]
        if isPinned { parts.append("已置顶") }
        if isMuted { parts.append("免打扰") }
        if row.hasUnread && !isMuted { parts.append("有未读") }
        parts.append(row.lastMessageFromUser ? "我：\(row.preview)" : row.preview)
        if row.messageCount > 0 { parts.append("共 \(row.messageCount) 条") }
        return parts.joined(separator: "，")
    }
}

/// 会话置顶 / 免打扰的存取 —— 集中键名与解析，UI 层不碰原始字符串。
///
/// ## 为什么存 `app_meta` 而不是 companions 表
/// 那张表与 Android Room **共用 schema 且有闸门逐字比对**，不能加列；
/// 这类纯界面偏好只能挂 KV。先例：`tool_gate.*` 也是 JSON 数组进 `app_meta`。
///
/// ## 值的格式
/// JSON 数组字符串，元素为 conversationId（iOS 侧 == companionId，
/// `ConvRow.companionId`）：
///   · `conversation.pinned.ids` —— **有序**，最新的排最前，列表的置顶区按它排；
///   · `conversation.muted.ids` —— 顺序无意义，只用来做 contains 判断。
/// 空 = 没有任何置顶/免打扰，此时**直接删键**（`setMetaValue(nil)` 的语义），
/// 不写 `"[]"` —— 库里不留"配过又全删"的痕迹。
///
/// ## 读取为什么返回可选值
/// 键不存在 = 没配置过 → `[]` 是正确值；读库失败 / 值解析失败 → `nil`。
/// 这两种情况**不能都当空数组**：写入是整包替换，把坏数据当 `[]` 再保存，
/// 用户原有的置顶/免打扰就被静默清空了（BACKLOG E7）。
enum ConversationFlagsStore {

    static let pinnedKey = "conversation.pinned.ids"
    static let mutedKey = "conversation.muted.ids"
    /// 群聊的置顶 / 免打扰**单独存**。
    ///
    /// ⚠️ 必须分开：群 id 与角色 id 来自不同的表、都从 1 开始 ——
    /// 放同一个键里就会出现"置顶了 A 群，B 角色也莫名其妙置顶了"。
    static let pinnedGroupKey = "conversation.pinned.group.ids"
    static let mutedGroupKey = "conversation.muted.group.ids"

    /// `save` 发现原值不可解释时抛出：宁可不写，也不要把坏值当默认态删掉。
    private enum FlagsStoreError: Error {
        case unreadableExistingValue
    }

    // MARK: - 读

    /// 置顶 id，**最近置顶的排最前**（写入时维护这个顺序）。
    /// 返回 `nil` = 读取/解析失败（不能当作空列表写回）。
    static func loadPinned(from repo: ApiConfigRepository) -> [Int64]? {
        load(repo, key: pinnedKey)
    }

    /// 免打扰 id（顺序无意义）。`nil` 语义同上。
    static func loadMuted(from repo: ApiConfigRepository) -> [Int64]? {
        load(repo, key: mutedKey)
    }

    /// 群聊置顶 id。`nil` 语义同上。
    static func loadPinnedGroup(from repo: ApiConfigRepository) -> [Int64]? {
        load(repo, key: pinnedGroupKey)
    }

    /// 群聊免打扰 id。`nil` 语义同上。
    static func loadMutedGroup(from repo: ApiConfigRepository) -> [Int64]? {
        load(repo, key: mutedGroupKey)
    }

    // MARK: - 写

    static func setPinned(_ ids: [Int64], in repo: ApiConfigRepository) throws {
        try save(ids, key: pinnedKey, repo: repo)
    }

    static func setMuted(_ ids: [Int64], in repo: ApiConfigRepository) throws {
        try save(ids, key: mutedKey, repo: repo)
    }

    /// 群聊置顶写入。
    static func setPinnedGroup(_ ids: [Int64], in repo: ApiConfigRepository) throws {
        try save(ids, key: pinnedGroupKey, repo: repo)
    }

    /// 群聊免打扰写入。
    static func setMutedGroup(_ ids: [Int64], in repo: ApiConfigRepository) throws {
        try save(ids, key: mutedGroupKey, repo: repo)
    }

    // MARK: - 实现

    private static func load(_ repo: ApiConfigRepository, key: String) -> [Int64]? {
        do {
            // 键不存在 = 没配置过，空列表是**正确值**（不是失败）。
            guard let raw = try repo.metaValue(forKey: key) else { return [] }
            guard let data = raw.data(using: .utf8) else { return nil }
            return try JSONDecoder().decode([Int64].self, from: data)
        } catch {
            // 读库失败 / 值不是合法的 [Int64]：返回 nil，让调用方锁住写入。
            return nil
        }
    }

    private static func save(_ ids: [Int64], key: String, repo: ApiConfigRepository) throws {
        guard !ids.isEmpty else {
            // 空集合 = 回到默认态 → 删键（`setMetaValue(nil)` 就是删）。
            // ⚠️ 只有原值能安全解释（键不存在 / 可解码）时才允许删；
            // 原值损坏时报错跳过，别把「读不出来」当成「没有」清掉。
            guard load(repo, key: key) != nil else {
                throw FlagsStoreError.unreadableExistingValue
            }
            try repo.setMetaValue(nil, forKey: key)
            return
        }
        let data = try JSONEncoder().encode(ids)
        try repo.setMetaValue(String(data: data, encoding: .utf8), forKey: key)
    }
}

/// 通讯录 —— 角色列表。
struct ContactsView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var companions: [CompanionRepository.Companion] = []
    @State private var loadError: String?
    /// 通讯录的唯一弹层锚点（v7：三个 sheet 合并成一个枚举）。
    enum ActiveSheet: Identifiable {
        case create
        case importCard
        case edit(CompanionRepository.Companion)

        var id: String {
            switch self {
            case .create: return "create"
            case .importCard: return "import-card"
            case .edit(let companion): return "edit-\(companion.id)"
            }
        }
    }
    @State private var activeSheet: ActiveSheet?
    /// 角色页（第 219 轮）：左滑「详情」用 Button 触发（见下方注释为什么不放 NavigationLink）。
    @State private var hubCompanionId: Int64?
    @State private var showHub = false
    /// 待删除的角色 + 是否连聊天记录一起删（两选项，见删除对话框）。
    @State private var deleteTarget: CompanionRepository.Companion?
    /// `companionId → 消息条数`（第 273 轮，借 Aru 协作者行的「N 个对话」）。
    ///
    /// 一次 `ConversationRepository.rows()` 全拿到，不在每行里查库 ——
    /// 行会在滚动时反复求值，逐行查库会掉帧。
    @State private var messageCounts: [Int64: Int] = [:]

    /// 人设摘要，去掉作者自带的省略号。
    private static func trimmedSummary(_ companion: CompanionRepository.Companion) -> String {
        let summary = CompanionHubStats.personaSummary(for: companion)
        return summary.hasSuffix("…") ? String(summary.dropLast()) : summary
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        NavigationStack {
            ZStack {
                if companions.isEmpty, loadError == nil {
                    // 空态给**出路**：直接新建（这是这一屏唯一要做的事）
                    ScrollView {
                        ContentUnavailableView {
                            Label("还没有联系人", systemImage: "person.2.fill")
                        } description: {
                            Text("创建一位角色，或导入一张别人做好的角色卡。")
                        } actions: {
                            VStack(spacing: YNTheme.Space.sm) {
                                Button {
                                    activeSheet = .create
                                } label: {
                                    Label("新建角色", systemImage: "person.badge.plus")
                                        .font(.subheadline.weight(.medium))
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(c.accent)

                                Button {
                                    activeSheet = .importCard
                                } label: {
                                    Label("导入角色卡", systemImage: "square.and.arrow.down")
                                        .font(.subheadline.weight(.medium))
                                }
                                .buttonStyle(.bordered)
                                .tint(c.accent)
                            }
                        }
                    }
                } else {
                    List {

                        Section {
                            ForEach(companions) { companion in
                                NavigationLink {
                                    ChatView(companionId: companion.id)
                                } label: {
                                    // v6：与会话行、群成员行同一个 `YNRow`。
                                    //
                                    // 之前这里是一份独立写的 HStack：
                                    // 头像 44、标题 `.body.weight(.medium)`、摘要 `.subheadline`、
                                    // 右侧「N 条」`.caption2`。
                                    // 摘要只取**用户真正填过的字段**（人设常写成整段提示词，
                                    // 列表里像一堵墙），并去掉自带的省略号 ——
                                    // 行宽不够时 SwiftUI 会再补一个，屏幕上就是"…体贴…"。
                                    YNRow(
                                        leading: .avatar(url: companion.avatarUrl,
                                                         name: companion.name,
                                                         size: YNTheme.Size.avatarRow),
                                        title: companion.name,
                                        subtitle: Self.trimmedSummary(companion),
                                        titleWeight: .medium,
                                        subtitleLineLimit: 1,
                                        // 右侧「N 条」：有内容的角色与空壳一眼能分开；
                                        // 没聊过的不显示（写「0 条」是噪音）。
                                        trailing: (messageCounts[companion.id] ?? 0) > 0
                                            ? .text("\(messageCounts[companion.id] ?? 0) 条")
                                            : .none
                                    )
                                }
                        // 第 212 轮：编辑与删除。第 219 轮加「详情」（角色页）——
                        // 点行仍然是**去聊天**（主操作不变），改人设/看状态走左滑。
                        //
                        // ⚠️ 这里必须是 Button + navigationDestination，**不能**直接在
                        // swipeActions 里放 NavigationLink —— 滑动菜单里它的转场行为不可靠
                        //（菜单会先收起，push 常被吞掉）。用 isPresented 形式还能避开
                        // `Companion` 是否 Hashable 的问题。
                        .swipeActions(edge: .leading) {
                            Button {
                                activeSheet = .edit(companion)
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }
                            .tint(c.accent)

                            Button {
                                hubCompanionId = companion.id
                                showHub = true
                            } label: {
                                Label("详情", systemImage: "info.circle")
                            }
                            .tint(c.textSecondary)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                deleteTarget = companion
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                        .listRowBackground(Color.clear)
                                .ynRowSeparator()
                                .ynRowInsets()

                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .refreshable { reload() }
                }
            }
            // 大标题交回系统（同会话列表）。
            //
            // 第 273 轮：与会话列表顶栏对齐 —— 计数只留数字（换「N 位」会把
            // 右边的按钮挤开），并且**合并进同一个 `.toolbar`**。
            // 之前拆成两个 `.toolbar` 块，同一个位置放了两次东西，
            // 谁生效取决于 SwiftUI 的合并顺序 —— 那是不该依赖的东西。
            // v7：自绘页头已删，标题交回**系统大标题**。
            .navigationTitle("通讯录")
            .navigationBarTitleDisplayMode(.large)
            // 点行 = 去聊天（主操作），改人设走左滑 —— 与记忆/技能页的手势语言一致
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    // 一个「+」菜单放两种建角色的方式：新建（自己写人设）/
                    // 导入角色卡（PNG 或 JSON —— 引擎早就能解析，之前两端都没有入口）
                    Menu {
                        Button { activeSheet = .create } label: {
                            Label("新建角色", systemImage: "person.badge.plus")
                        }
                        Button { activeSheet = .importCard } label: {
                            Label("导入角色卡", systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Label("添加", systemImage: "plus")
                    }
                }
            }
            // v7：**一个** sheet 锚点（枚举驱动）。
            //
            // 同一视图挂多个 `.sheet` 时 SwiftUI 只可靠呈现其中一个 ——
            // 这个坑本仓在聊天页踩过两次（第 234/235 轮：「根本点不开」）。
            // 三个入口（新建 / 导入 / 编辑）现在走同一个锚点，按枚举分支渲染。
            .sheet(item: $activeSheet) { sheet in
                NavigationStack {
                    switch sheet {
                    case .create:
                        CompanionEditView(companion: nil, onSaved: reload)
                    case .importCard:
                        CharacterCardImportView(onImported: reload)
                    case .edit(let target):
                        CompanionEditView(companion: target, onSaved: reload)
                    }
                }
            }
            .confirmationDialog("删除角色「\(deleteTarget?.name ?? "")」？",
                                isPresented: Binding(get: { deleteTarget != nil },
                                                     set: { if !$0 { deleteTarget = nil } }),
                                titleVisibility: .visible) {
                // 两个选项都是破坏性的，但后果差别很大 —— 必须让用户自己选，
                // 不能替他决定（删角色保留记录 / 连记录一起删）。
                Button("只删角色，保留聊天记录", role: .destructive) {
                    if let target = deleteTarget { performDelete(target, alsoMessages: false) }
                    deleteTarget = nil
                }
                Button("连聊天记录一起删", role: .destructive) {
                    if let target = deleteTarget { performDelete(target, alsoMessages: true) }
                    deleteTarget = nil
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: {
                Text(deleteHint)
            }
            .alert("无法载入通讯录", isPresented: errorPresented) {
                Button("重试") { reload() }
                Button("取消", role: .cancel) { loadError = nil }
            } message: {
                Text(loadError ?? "发生未知错误")
            }
            // 角色页（第 219 轮）：由左滑「详情」触发（Button → 这里 push）。
            .navigationDestination(isPresented: $showHub) {
                if let hubCompanionId {
                    CompanionHubView(companionId: hubCompanionId)
                }
            }
            .task { reload() }
            .onAppear { reload() }
        }
        .tint(c.accent)
    }

    /// 删除说明随"是不是内置默认角色"变化 —— 内置角色删掉后不会再自动重建。
    private var deleteHint: String {
        guard let target = deleteTarget else { return "" }
        var text = "「只删角色」会保留 ta 的聊天记录（记录仍可被备份带走）；「连聊天记录一起删」不可恢复。"
        if DefaultCompanionSeeder.isDefaultExperienceCompanion(target) {
            text += "\n\n⚠️ 这是内置的默认角色：删掉后不会再自动重建。"
        }
        return text
    }

    /// ⚠️ 顺序必须是**先清消息、再删角色**（`messages` 表对 companions 没有外键，
    /// 反过来做会留下孤儿会话）。
    private func performDelete(_ target: CompanionRepository.Companion, alsoMessages: Bool) {
        do {
            if alsoMessages, let messages = environment.messages {
                try messages.deleteForConversation(conversationId: target.id, type: .chat)
            }
            try environment.companions?.delete(id: target.id)
            reload()
        } catch {
            loadError = "删除失败，请稍后重试。"
        }
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { loadError != nil },
            set: { if !$0 { loadError = nil } }
        )
    }

    private func reload() {
        do {
            companions = try environment.companions?.fetchAll() ?? []
            // 条数与列表同一口径（`rows()` 里的 `messageCount` 已排除
            // REASONING / TOOL_ACTIVITY）—— 自己再写一份 SQL 迟早对不上。
            // 会话仓储没挂在 AppEnvironment 上（别处都是按需构造），跟同一用法走。
            let rows = environment.database
                .flatMap { try? ConversationRepository(database: $0).rows() } ?? []
            messageCounts = Dictionary(uniqueKeysWithValues: rows.map { ($0.companionId, $0.messageCount) })
            loadError = nil
        } catch {
            loadError = "通讯录暂时无法读取，请稍后重试。"
        }
    }
}

// 「我」页已移到 `MeView.swift`（第 202 轮：它不再是占位，
// 而是承载模型渠道配置 / 个人信息的真实设置页）。
