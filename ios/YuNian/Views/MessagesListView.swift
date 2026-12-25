import SwiftUI

/// 消息列表 —— 单聊与群聊**合并**成一张列表（v7）。
///
/// # 为什么合并
///
/// v6 的结构是「会话列表」与「群列表」两页，群聊藏在自绘抽屉「走廊」里。
/// 那条路径有三重问题：
///
/// 1. **入口深**：群聊要先进抽屉、再点「群聊」，三步才到；
/// 2. **两套列表语言**：会话行是 `YNRow`（头像 44 + 两层层级），
///    群行是另一份手写 HStack —— 并排时两张脸；
/// 3. **抽屉本身就该删**：HIG sidebars Q1「Consider using a tab bar first.」，
///    popovers Q1「Avoid displaying popovers in compact views.」
///    —— iPhone 上它是紧凑视图里的浮层。
///
/// 合并后：**一张列表、一套行语言、一次排序**。
/// 顶部分段控件（全部 / 单聊 / 群聊）负责"想只看哪一类"。
///
/// # 一处如实处理
///
/// **群行不显示未读点。** `conversation_summary` 的已读游标只对
/// `sessionType='chat'` 有效（`ConversationRepository.readCursor` 的 SQL
/// 就是这么写的），群没有未读游标 —— 画一个点等于编一个不存在的事实。
///
/// # 路由
///
/// 单一 `navigationDestination(item:)` + 一个路由枚举。
/// 同一个节点挂两个 destination 时 SwiftUI 只认一个（第 284 轮踩过：
/// 「点群聊」点了没反应）；而且 `NavigationLink` 与 destination 混用时
/// 展开动画会打架。这里全走 destination。

/// 消息列表里的一项：单聊或群聊。
///
/// 刻意做成枚举而不是"两套行数组"：排序、筛选、分段控件都要同时处理两类，
/// 用两个数组就得在每个环节都写两遍 —— 那正是 v6 群行与会话行分叉的原因。
enum MessagesListItem: Identifiable {
    case chat(ConversationRepository.ConvRow)
    case group(ConversationRepository.GroupRow, ConversationRepository.GroupSummary?)

    var id: String {
        switch self {
        case .chat(let row): return "chat-\(row.companionId)"
        case .group(let group, _): return "group-\(group.groupId)"
        }
    }

    /// 最后一条消息的时间戳（毫秒）。`nil` = 从未聊过 → 排在最后。
    var lastMessageAt: Int64? {
        switch self {
        case .chat(let row): return row.lastMessageAt
        case .group(_, let summary): return summary?.lastMessageAt
        }
    }

    /// 显示名（会话名 / 群名）。
    var name: String {
        switch self {
        case .chat(let row): return row.name
        case .group(let group, _): return group.name
        }
    }

    /// 预览文本（最后一条消息的可读形式）。搜索匹配它。
    var preview: String {
        switch self {
        case .chat(let row): return row.preview
        case .group(_, let summary): return summary?.preview ?? ""
        }
    }

    /// 合并两类、按分段筛选、按关键词过滤、按最后消息时间排序。
    ///
    /// ## 排序口径
    ///
    /// **有消息的按时间倒序，没消息的排最后。**
    /// 一个从没聊过的群不该因为"建群时间新"就压在一条刚聊过的会话上面 ——
    /// 用户打开列表找的永远是"最近说过话的那个"。
    /// 两条都没消息时按名字排，让顺序**稳定**（否则每次刷新顺序会跳）。
    ///
    /// ## 搜索口径
    ///
    /// 匹配**显示名**与**最后一条正文**，大小写与变音不敏感
    /// （`localizedStandardContains`）。群的预览同样参与匹配 ——
    /// 用户记得的是"群里说过的那句话"，不是"群名叫什么"。
    static func merge(
        chats: [ConversationRepository.ConvRow],
        groups: [ConversationRepository.GroupRow],
        summaries: [Int64: ConversationRepository.GroupSummary],
        filter: MessagesFilter,
        query: String
    ) -> [MessagesListItem] {
        var items: [MessagesListItem] = []
        switch filter {
        case .all, .chats:
            items += chats.map { .chat($0) }
        case .groups:
            break
        }
        switch filter {
        case .all, .groups:
            items += groups.map { .group($0, summaries[$0.groupId]) }
        case .chats:
            break
        }

        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty {
            items = items.filter { item in
                item.name.localizedStandardContains(needle)
                    || item.preview.localizedStandardContains(needle)
            }
        }

        return items.sorted { lhs, rhs in
            switch (lhs.lastMessageAt, rhs.lastMessageAt) {
            case let (l?, r?): return l > r
            case (nil, _?): return false
            case (_?, nil): return true
            // 同为"没消息"时按名字排，让顺序**稳定**（否则每次刷新列表都在跳）。
            default: return Self.nameOrder(lhs, rhs)
            }
        }
    }

    /// 名字之间的先后。
    ///
    /// ## 为什么不能直接用 `<`
    ///
    /// `<` 比的是 Unicode 码点，"乙"(U+4E59) 会排在 "甲"(U+7532) 前面 ——
    /// 汉字的码点顺序与读音顺序无关，用户看到的是"甲乙丙丁"被排成"乙丙丁甲"。
    ///
    /// ## 为什么不能直接用 `localizedStandardCompare`
    ///
    /// 它用的是**当前设备的语言环境** —— 同一份列表在中文系统的设备上按拼音排，
    /// 在英文系统的设备上退回码点序。同一屏内容在不同用户手机上顺序不同，
    /// 而且**测试在两种环境下结果不同**（第 295 轮 CI 上就踩到了：
    /// 本机中文环境通过，CI 的英文环境失败）。
    ///
    /// 这里把 locale **钉死**为简体中文：App 的内容全是中文名，
    /// 排序口径就该是固定的，不该跟着设备设置漂。
    /// 名字先后（供测试直接断言）。
    static func nameOrderForTest(_ lhs: String, _ rhs: String) -> Bool {
        let compared = lhs.compare(rhs, options: [.caseInsensitive], range: nil,
                                  locale: Locale(identifier: "zh-Hans"))
        if compared != .orderedSame { return compared == .orderedAscending }
        return lhs < rhs
    }

    private static func nameOrder(_ lhs: MessagesListItem, _ rhs: MessagesListItem) -> Bool {
        let compared = lhs.name.compare(rhs.name,
                                       options: [.caseInsensitive],
                                       range: nil,
                                       locale: Locale(identifier: "zh-Hans"))
        if compared != .orderedSame { return compared == .orderedAscending }
        // 同名（比较器说"无差别"）：再按 id 兜底 ——
        // `sorted` 不保证稳定，不给兜底键的话同名项的相对顺序会随运行时变化。
        return lhs.id < rhs.id
    }
}

/// 消息列表顶部的分段筛选。
enum MessagesFilter: String, CaseIterable, Identifiable {
    case all, chats, groups

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .chats: return "单聊"
        case .groups: return "群聊"
        }
    }
}

struct MessagesListView: View {

    /// 「新建对话」要切到通讯录 tab —— tab 有几项是 `RootView` 的知识，
    /// 视图自己不该知道。
    var onSwitchToContacts: () -> Void = {}

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var chats: [ConversationRepository.ConvRow] = []
    @State private var groups: [ConversationRepository.GroupRow] = []
    /// 群聊摘要（预览 / 时间 / 条数）。读失败不影响列表本身。
    @State private var groupSummaries: [Int64: ConversationRepository.GroupSummary] = [:]
    /// 群成员（用于预览行显示"谁说的"）。
    @State private var companions: [CompanionRepository.Companion] = []

    @State private var loadError: String?
    @State private var query = ""
    @State private var filter: MessagesFilter = .all

    /// 待**删除会话**的那一行（连角色一起删，比清空记录更重）。
    @State private var deleteTarget: ConversationRepository.ConvRow?
    /// 待清空记录的那个会话（危险操作要二次确认，并显示会删掉多少条）。
    @State private var clearTarget: ConversationRepository.ConvRow?
    @State private var notice: String?

    /// 置顶 / 免打扰。**单聊与群聊分开存** —— 两者的 id 会撞号
    /// （群 id 与角色 id 来自不同的表，都从 1 开始），放同一个键里
    /// 就会出现"置顶了 A 群，B 角色也置顶了"。
    @State private var pinnedChatIds: [Int64] = []
    @State private var mutedChatIds: [Int64] = []
    @State private var pinnedGroupIds: [Int64] = []
    @State private var mutedGroupIds: [Int64] = []
    /// 四份列表是否已**成功**读入（键不存在算成功；读库失败 / 值损坏算失败）。
    /// 写入是「整包替换」：未成功读取时以 `[]` 为基准算新数组，
    /// 会把用户已有的置顶 / 免打扰全部清掉。所以分别记录、分别锁写。
    @State private var flagsLoaded = false

    /// 跳转目标。单一 destination + 路由枚举（见文件头注释）。
    @State private var route: MessagesRoute?

    /// 去向：单聊 / 群聊 / 群聊管理。
    enum MessagesRoute: Hashable {
        case chat(Int64)
        case group(Int64)
        /// 群聊管理页（建群 / 解散 / 群设置）。
        case groups
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        let items = mergedItems()

        return NavigationStack {
            Group {
                if loadError != nil {
                    ContentUnavailableView {
                        Label("消息列表读不到", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("请稍后重试。")
                    } actions: {
                        Button("重试") { reload() }
                    }
                } else if items.isEmpty {
                    emptyState(c)
                } else {
                    list(items, c)
                }
            }
            .navigationTitle("消息")
            .navigationBarTitleDisplayMode(.large)
            .navigationDestination(item: $route) { route in
                switch route {
                case .chat(let id): ChatView(companionId: id)
                case .group(let id): GroupChatView(groupId: id)
                case .groups: GroupListView()
                }
            }
            .searchable(text: $query, prompt: "搜索名字或消息")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    // 「新建」是一个菜单而不是两个按钮：
                    // HIG toolbars Q3「Minimize the number of groups」——
                    // 工具栏只留 2 个入口（新建 / 搜索）才不挤。
                    Menu {
                        Button {
                            onSwitchToContacts()
                        } label: {
                            Label("新建对话", systemImage: "person.badge.plus")
                        }
                        Button {
                            route = .groups
                        } label: {
                            Label("新建群聊", systemImage: "person.3")
                        }
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("新建")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    // 全局搜索：列表内的搜索只匹配角色名与最后一条，
                    // 聊天内搜索只在当前会话 —— 想找"上周说过的那句话"两边都做不到。
                    NavigationLink {
                        GlobalSearchView()
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("搜索所有聊天记录")
                }
            }
            .alert("无法载入消息", isPresented: errorPresented) {
                Button("重试") { reload() }
                Button("取消", role: .cancel) { loadError = nil }
            } message: {
                Text(loadError ?? "发生未知错误")
            }
            .confirmationDialog("删除与「\(deleteTarget?.name ?? "")」的会话？",
                                isPresented: Binding(get: { deleteTarget != nil },
                                                     set: { if !$0 { deleteTarget = nil } }),
                                titleVisibility: .visible) {
                Button("删除会话和角色", role: .destructive) {
                    if let target = deleteTarget { deleteConversation(target) }
                    deleteTarget = nil
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: {
                Text("会删除这段对话的全部消息，**并从通讯录里移除这个角色**（人设、记忆、世界书一并删除）。不可恢复。只想清聊天记录请用「清空记录」。")
            }
            .confirmationDialog("清空与「\(clearTarget?.name ?? "")」的聊天记录？",
                                isPresented: Binding(get: { clearTarget != nil },
                                                     set: { if !$0 { clearTarget = nil } }),
                                titleVisibility: .visible) {
                Button("清空 \(clearTarget?.messageCount ?? 0) 条消息", role: .destructive) {
                    if let target = clearTarget { clear(target) }
                    clearTarget = nil
                }
                Button("取消", role: .cancel) { clearTarget = nil }
            } message: {
                Text("只清空这一个会话的聊天记录，**角色本身保留**（人设、记忆、世界书都不动）。不可恢复。")
            }
            .task { reload() }
            .onAppear { reload() }
        }
        .tint(c.accent)
    }

    // MARK: - 列表

    private func list(_ items: [MessagesListItem], _ c: YNTheme.Palette) -> some View {
        List {
            Section {
                Picker("", selection: $filter) {
                    ForEach(MessagesFilter.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            Section {
                ForEach(items) { item in
                    row(item, c)
                }
            } footer: {
                if items.isEmpty {
                    Text(emptyHint)
                }
            }

            // v7：操作结果走**内联状态行**（带关闭按钮），不是自动消失的浮层。
            YNNoticeSection(text: $notice)
        }
        .listStyle(.insetGrouped)
        .refreshable { reload() }
    }

    /// 分段为空时的提示 —— 空态必须给出路（HIG writing Q3）。
    private var emptyHint: String {
        switch filter {
        case .all: return "还没有任何消息。"
        case .chats: return "没有单聊。去「通讯录」选一位角色就能开始。"
        case .groups: return "没有群聊。群里可以让几位角色一起聊。"
        }
    }

    @ViewBuilder
    private func row(_ item: MessagesListItem, _ c: YNTheme.Palette) -> some View {
        switch item {
        case .chat(let row):
            let isPinned = pinnedChatIds.contains(row.companionId)
            let isMuted = mutedChatIds.contains(row.companionId)
            Button {
                route = .chat(row.companionId)
            } label: {
                ConversationRow(row: row, isPinned: isPinned, isMuted: isMuted)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button {
                    togglePinned(.chat(row.companionId))
                } label: {
                    Label(isPinned ? "取消置顶" : "置顶",
                          systemImage: isPinned ? "pin.slash" : "pin.fill")
                }
                Button {
                    toggleMuted(.chat(row.companionId))
                } label: {
                    Label(isMuted ? "关闭免打扰" : "免打扰",
                          systemImage: isMuted ? "bell" : "bell.slash")
                }
            }
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) {
                    deleteTarget = row
                } label: {
                    Label("删除", systemImage: "trash")
                }
                if row.messageCount > 0 {
                    Button(role: .destructive) {
                        clearTarget = row
                    } label: {
                        Label("清空记录", systemImage: "eraser")
                    }
                }
            }
            .swipeActions(edge: .leading) {
                if row.hasUnread {
                    Button {
                        markRead(row)
                    } label: {
                        Label("已读", systemImage: "checkmark.circle")
                    }
                    .tint(c.accent)
                }
            }
            .ynRowSeparator()
            .ynRowInsets()

        case .group(let group, _):
            let isPinned = pinnedGroupIds.contains(group.groupId)
            let isMuted = mutedGroupIds.contains(group.groupId)
            Button {
                route = .group(group.groupId)
            } label: {
                GroupRowView(group: group,
                             summary: groupSummaries[group.groupId],
                             companions: companions,
                             isPinned: isPinned,
                             isMuted: isMuted)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button {
                    togglePinned(.group(group.groupId))
                } label: {
                    Label(isPinned ? "取消置顶" : "置顶",
                          systemImage: isPinned ? "pin.slash" : "pin.fill")
                }
                Button {
                    toggleMuted(.group(group.groupId))
                } label: {
                    Label(isMuted ? "关闭免打扰" : "免打扰",
                          systemImage: isMuted ? "bell" : "bell.slash")
                }
            }
            .ynRowSeparator()
            .ynRowInsets()
        }
    }

    // MARK: - 空态

    @ViewBuilder
    private func emptyState(_ c: YNTheme.Palette) -> some View {
        ScrollView {
            ContentUnavailableView {
                Label("还没有消息", systemImage: "bubble.left.and.bubble.right.fill")
            } description: {
                Text("去「通讯录」选一位角色就能开始。第一次用，先看使用指南里的三步配置。")
            } actions: {
                NavigationLink {
                    GuideView()
                } label: {
                    Label("打开使用指南", systemImage: "book")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.borderedProminent)
                .tint(c.accent)
            }
        }
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { loadError != nil },
            set: { if !$0 { loadError = nil } }
        )
    }

    // MARK: - 合并与筛选

    /// 合并两类、按最后消息时间排序、再按分段筛选。
    ///
    /// 排序口径：**有消息的按时间倒序，没消息的排最后**。
    /// 一个从没聊过的群不该因为"建群时间新"就压在一条刚聊过的会话上面 ——
    /// 用户打开列表找的永远是"最近说过话的那个"。
    /// 合并单聊与群聊 → 按分段筛选 → 按搜索词过滤 → 按最后消息时间排序。
    ///
    /// 抽成纯函数是为了能单测：这段逻辑决定"用户看到的第一条是什么"，
    /// 而它一旦写错，症状是"列表顺序不对" —— 极难从界面上看出来。
    private func mergedItems() -> [MessagesListItem] {
        MessagesListItem.merge(chats: chats,
                               groups: groups,
                               summaries: groupSummaries,
                               filter: filter,
                               query: query)
    }

    // MARK: - 置顶 / 免打扰

    /// 置顶 / 免打扰作用在哪一类。
    private enum FlagTarget {
        case chat(Int64)
        case group(Int64)
    }

    private func isPinned(_ target: FlagTarget) -> Bool {
        switch target {
        case .chat(let id): return pinnedChatIds.contains(id)
        case .group(let id): return pinnedGroupIds.contains(id)
        }
    }

    private func isMuted(_ target: FlagTarget) -> Bool {
        switch target {
        case .chat(let id): return mutedChatIds.contains(id)
        case .group(let id): return mutedGroupIds.contains(id)
        }
    }

    private func togglePinned(_ target: FlagTarget) {
        guard let repo = metaRepo else {
            notice = "置顶设置暂时不可用，请稍后重试"
            return
        }
        // ⚠️ 没成功读到当前列表就不写：以 `[]` 为基准算出的新表 = 覆盖原有置顶。
        guard flagsLoaded else {
            notice = "置顶列表未能读取，为避免覆盖原设置，本次操作未保存"
            return
        }
        do {
            switch target {
            case .chat(let id):
                var ids = pinnedChatIds
                if ids.contains(id) {
                    ids.removeAll { $0 == id }
                } else {
                    ids.insert(id, at: 0)   // 最新的排最前
                }
                try ConversationFlagsStore.setPinned(ids, in: repo)
                pinnedChatIds = ids
                notice = "置顶已更新"
            case .group(let id):
                var ids = pinnedGroupIds
                if ids.contains(id) {
                    ids.removeAll { $0 == id }
                } else {
                    ids.insert(id, at: 0)
                }
                try ConversationFlagsStore.setPinnedGroup(ids, in: repo)
                pinnedGroupIds = ids
                notice = "置顶已更新"
            }
        } catch {
            notice = "置顶设置保存失败，请稍后重试"
        }
    }

    private func toggleMuted(_ target: FlagTarget) {
        guard let repo = metaRepo else {
            notice = "免打扰设置暂时不可用，请稍后重试"
            return
        }
        guard flagsLoaded else {
            notice = "免打扰列表未能读取，为避免覆盖原设置，本次操作未保存"
            return
        }
        do {
            switch target {
            case .chat(let id):
                var ids = mutedChatIds
                if ids.contains(id) { ids.removeAll { $0 == id } } else { ids.append(id) }
                try ConversationFlagsStore.setMuted(ids, in: repo)
                mutedChatIds = ids
                notice = "免打扰已更新"
            case .group(let id):
                var ids = mutedGroupIds
                if ids.contains(id) { ids.removeAll { $0 == id } } else { ids.append(id) }
                try ConversationFlagsStore.setMutedGroup(ids, in: repo)
                mutedGroupIds = ids
                notice = "免打扰已更新"
            }
        } catch {
            notice = "免打扰设置保存失败，请稍后重试"
        }
    }

    // MARK: - 读写

    /// `app_meta` 的读写口（置顶 / 免打扰挂在那张 KV 表上 —— companions 表与
    /// Android Room 共用 schema 且有闸门逐字比对，不能加列）。
    private var metaRepo: ApiConfigRepository? {
        if let apiConfigs = environment.apiConfigs { return apiConfigs }
        // 兜底：apiConfigs 与 database 在 boot() 里同时赋值，正常不会走到这里，
        // 但设置操作不该被启动时序卡死。
        return environment.database.map { ApiConfigRepository(database: $0) }
    }

    private func reload() {
        guard let database = environment.database else { return }
        do {
            let repo = ConversationRepository(database: database)
            chats = try repo.rows().map { item in
                var copy = item
                copy.hasUnread = try repo.unreadCount(companionId: item.companionId) > 0
                return copy
            }
            groups = try repo.groupRows()
            // 摘要读失败不影响列表本身：群还在，只是这一行暂时没有预览。
            groupSummaries = (try? repo.groupSummaries()) ?? [:]
            companions = (try? environment.companions?.fetchAll()) ?? []

            // 置顶 / 免打扰跟消息数据一起刷：长按改完、从聊天页回来都要是最新状态。
            // ⚠️ 读失败 / 值损坏时 helper 返回 nil（键不存在才是 []）：此时**保留现有值**
            // 并锁住写入 —— 偏好坏了不该连累列表，但更不能拿空数组把原设置覆盖掉。
            if let metaRepo {
                let chatPins = ConversationFlagsStore.loadPinned(from: metaRepo)
                let chatMutes = ConversationFlagsStore.loadMuted(from: metaRepo)
                let groupPins = ConversationFlagsStore.loadPinnedGroup(from: metaRepo)
                let groupMutes = ConversationFlagsStore.loadMutedGroup(from: metaRepo)
                if let chatPins { pinnedChatIds = chatPins }
                if let chatMutes { mutedChatIds = chatMutes }
                if let groupPins { pinnedGroupIds = groupPins }
                if let groupMutes { mutedGroupIds = groupMutes }
                flagsLoaded = chatPins != nil && chatMutes != nil
                    && groupPins != nil && groupMutes != nil
            } else {
                flagsLoaded = false
            }
            loadError = nil
        } catch {
            // 不把 GRDB SQL / schema / 路径暴露到 UI。完整错误留给系统日志与诊断页。
            loadError = "消息列表暂时无法读取，请稍后重试。"
        }
    }

    /// 标为已读（把已读游标推到最新一条）。
    private func markRead(_ row: ConversationRepository.ConvRow) {
        guard let database = environment.database else { return }
        _ = try? ConversationRepository(database: database)
            .markReadThroughLatest(companionId: row.companionId)
        reload()
    }

    /// 清空这一个会话的聊天记录（**保留角色**）。
    ///
    /// ⚠️ 顺序由仓储保证：先删消息、再删 `conversation_summary` ——
    /// 否则记录清空了、未读标记还留在列表上。
    private func clear(_ row: ConversationRepository.ConvRow) {
        guard let database = environment.database else { return }
        do {
            let removed = try ConversationRepository(database: database)
                .clearConversation(companionId: row.companionId,
                                   messages: environment.messages)
            notice = "已清空 \(row.name) 的 \(removed) 条记录行（角色保留）"
            reload()
        } catch {
            notice = "清空失败，请稍后重试"
        }
    }

    /// 删除会话（**连角色一起删**）。
    private func deleteConversation(_ row: ConversationRepository.ConvRow) {
        guard let database = environment.database else { return }
        do {
            // 1) 清消息（含 FTS、正文、附件）
            _ = try ConversationRepository(database: database)
                .clearConversation(companionId: row.companionId,
                                   messages: environment.messages)
            // 2) 删角色本身（人设/记忆/世界书随角色走）
            try CompanionRepository(database: database).delete(id: row.companionId)
            // 3) 置顶/免打扰的 id 也一并清掉，否则下次同名角色会继承旧状态。
            //
            // ⚠️ v7 修了一个真 bug：这里原来直接
            // `setMetaValue(pinnedIds.map(String.init).joined(separator: ","))` ——
            // 逗号拼接的字符串，而 `ConversationFlagsStore` 读的是 **JSON 数组**。
            // 于是删完会话，置顶表**整个读不出来**（JSON 解析失败 → 返回 nil →
            // 列表锁写、用户再也不能置顶）。现在统一走 store 的写入口。
            if let repo = metaRepo {
                if pinnedChatIds.contains(row.companionId) {
                    pinnedChatIds.removeAll { $0 == row.companionId }
                    try? ConversationFlagsStore.setPinned(pinnedChatIds, in: repo)
                }
                if mutedChatIds.contains(row.companionId) {
                    mutedChatIds.removeAll { $0 == row.companionId }
                    try? ConversationFlagsStore.setMuted(mutedChatIds, in: repo)
                }
            }
            notice = "已删除与 \(row.name) 的会话"
            reload()
        } catch {
            notice = "删除失败，请稍后重试"
        }
    }
}

/// 群聊行 —— 与会话行**同一套行语言**（`YNRow`）。
///
/// v6 的群行是另一份手写 HStack，与会话行并排时两张脸
/// （`DESIGN.md` §7.1 第 3 条就是为这件事立的）。
///
/// 群行**没有未读点**：群没有已读游标（见 `ConversationRepository.readCursor`），
/// 画一个点等于编一个不存在的事实。
struct GroupRowView: View {
    let group: ConversationRepository.GroupRow
    let summary: ConversationRepository.GroupSummary?
    let companions: [CompanionRepository.Companion]
    let isPinned: Bool
    let isMuted: Bool

    var body: some View {
        YNRow(
            leading: .avatar(url: group.avatarUrl, name: group.name,
                             size: YNTheme.Size.avatarRow),
            title: group.name,
            subtitle: previewLine,
            titleSymbols: [isPinned ? "pin.fill" : nil, isMuted ? "bell.slash" : nil]
                .compactMap { $0 },
            subtitleLineLimit: 1,
            topTrailing: summary?.lastMessageAt.map { ListTimeFormat.string(milliseconds: $0) },
            // 成员数是群的**身份**（"这几个人一起聊"），不是消息条数 ——
            // 会话行的"共 N 条"在群里说的是另一件事。
            trailing: .text(group.memberLine)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    /// 预览前面带"谁说的" —— 群里不写名字就分不出这句是谁的。
    private var previewLine: String {
        guard let summary else { return "还没有聊天记录，开始聊天吧" }
        if summary.lastFromUser { return "我：\(summary.preview)" }
        guard summary.lastSenderId != 0,
              let sender = companions.first(where: { $0.id == summary.lastSenderId }) else {
            // 成员被删掉 / 老数据 senderId 是 0：宁可只显示内容，
            // 也不要凭空造一个名字。
            return summary.preview
        }
        return "\(sender.name)：\(summary.preview)"
    }

    /// 读屏文案：把"置顶/免打扰/成员数"说清楚（视觉上它们是颜色与位置，读屏读不到）。
    private var accessibilityLabel: String {
        var parts = [group.name]
        if isPinned { parts.append("已置顶") }
        if isMuted { parts.append("免打扰") }
        parts.append(group.memberLine)
        parts.append(previewLine)
        return parts.joined(separator: "，")
    }
}
