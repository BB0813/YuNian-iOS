import SwiftUI

// 三个一级页面。
//
// ⚠️ **当前是骨架（占位），不是成品。**
// 视觉层已整体废弃，这些页面将按 `APPLE-DESIGN-CONSTRAINTS.md`
// 与 Android 端的功能对照**逐屏实现**。
//
// 现阶段刻意保持最小：保证工程可编译、可真机运行，
// 以便每完成一屏就能立刻装机验收（而不是攒一大坨再上机）。

/// 予念 —— 会话列表。
///
/// 使用系统 `List` / `NavigationLink`，不把每行包成圆角卡片，也不使用 Liquid Glass。
struct ConversationsView: View {
    /// 抽屉里的「新建对话 → 通讯录」与「设置 → 我」需要切底栏 tab。
    /// 由 `RootView` 注入 —— 视图自己不该知道 tab 有几项。
    var onSwitchToContacts: () -> Void = {}
    var onSwitchToMe: () -> Void = {}

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var rows: [ConversationRepository.ConvRow] = []
    @State private var loadError: String?
    @State private var query = ""
    /// 待**删除会话**的那一行（连角色一起删，比清空记录更重）。
    ///
    /// 与「清空记录」的区别：
    /// - 清空记录：只删消息，角色保留（人设/记忆/世界书都在）
    /// - 删除会话：连角色一起删 —— 通讯录里也不再有这个人
    @State private var deleteTarget: ConversationRepository.ConvRow?
    /// 待清空记录的那个会话（危险操作要二次确认，并显示会删掉多少条）。
    @State private var clearTarget: ConversationRepository.ConvRow?
    @State private var notice: String?
    /// 首屏入场动画是否已触发（只跑一次，滚动回来不再重放）。
    @State private var appeared = false
    /// 左侧抽屉「走廊」（第 272 轮，借 Aru 的主入口结构）。
    @State private var drawerOpen = false
    /// 抽屉里点某一行之后要推的页面。
    ///
    /// 为什么是**一个**枚举而不是两个状态：
    /// `navigationDestination` 在同一个节点上只能有一个生效（见调用点），
    /// 而抽屉里有两个去向（会话 / 群列表）。
    ///
    /// 用 `navigationDestination(item:)` 而不是 `NavigationLink`：
    /// 抽屉活在导航栈外层的 ZStack 里，包一层 Link 会得到一个"点了没反应"的链接。
    @State private var drawerRoute: DrawerRoute?

    /// 抽屉的去向。
    enum DrawerRoute: Hashable {
        case chat(Int64)
        case groups
    }

    /// 置顶 / 免打扰的会话 id，存 `app_meta`（读写集中在 `ConversationFlagsStore`）。
    /// 置顶数组**最新的排最前** —— 列表的置顶区就按这个顺序排。
    @State private var pinnedIds: [Int64] = []
    @State private var mutedIds: [Int64] = []
    /// 两个列表是否已**成功**读入（键不存在算成功；读库失败 / 值损坏算失败）。
    ///
    /// 写入是「整包替换」：未成功读取时以 `[]` 为基准算新数组，
    /// 会把用户已有的置顶 / 免打扰全部清掉。所以分别记录、分别锁写。
    @State private var pinnedLoaded = false
    @State private var mutedLoaded = false

    /// 页头副标题：会话数 + 未读。空列表时这一页显示的是空态，用不到它。
    private var rowsSubtitle: String {
        let unread = rows.filter(\.hasUnread).count
        return unread > 0 ? "\(rows.count) 个会话 · \(unread) 条未读" : "\(rows.count) 个会话"
    }

    /// 抽屉宽度：留一条缝，能看出"后面还有一页"，又不会露出半截大标题。
    /// 0.80 而不是 0.78 —— 左边那条缝只该是"提示还有一页"，不该是一段正文。
    private var drawerWidth: CGFloat {
        UIScreen.main.bounds.width * 0.80
    }

    private func closeDrawer() {
        withAnimation(reduceMotion ? nil : .easeIn(duration: 0.18)) {
            drawerOpen = false
        }
    }

    /// 首屏入场的延迟（错峰）。`reduceMotion` 时调用点会跳过动画。
    private func entryDelay(_ index: Int) -> Double {
        YNTheme.Motion.entryDelay(index)
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        let filtered = ConversationRepository.filter(rows, query: query)
        // 置顶区排最前（在搜索过滤之后排 —— 搜索结果里置顶的同样靠前）
        let ordered = sortedWithPinnedFirst(filtered, pinnedIds: pinnedIds)

        return NavigationStack {
            ZStack {
                YNCanvas()

                if rows.isEmpty, loadError == nil {
                    // 空态给**出路**（不是"去别处找"那种死胡同文案）：
                    // 一条通向使用指南（三步配置），一条说明去哪选角色。
                    ScrollView {
                        YNEmptyState(
                            icon: "bubble.left.and.bubble.right.fill",
                            title: "还没有对话",
                            message: "去「通讯录」选一位角色就能开始。第一次用，先看使用指南里的三步配置。"
                        ) {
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
                } else {
                    List {
                        // 页头（副标题 + 大标题）。v6：行修饰符收进 `YNPageHeaderRow`，
                        // 页面不再各写一遍那三个 listRow*。
                        YNPageHeaderRow(kicker: "予念",
                                        title: "对话",
                                        subtitle: rowsSubtitle)

                        Section {
                            ForEach(Array(ordered.enumerated()), id: \.element.id) { index, row in
                                let isPinned = pinnedIds.contains(row.companionId)
                                let isMuted = mutedIds.contains(row.companionId)
                                NavigationLink {
                                    ChatView(companionId: row.companionId)
                                } label: {
                                    ConversationRow(row: row, isPinned: isPinned, isMuted: isMuted)
                                }
                                // 置顶 / 免打扰走长按菜单：低频的「整理」操作不占滑动手势
                                //（滑动留给清空记录 / 已读这些高频动作）。
                                .contextMenu {
                                    Button {
                                        togglePinned(row)
                                    } label: {
                                        Label(isPinned ? "取消置顶" : "置顶",
                                              systemImage: isPinned ? "pin.slash" : "pin.fill")
                                    }
                                    Button {
                                        toggleMuted(row)
                                    } label: {
                                        Label(isMuted ? "关闭免打扰" : "免打扰",
                                              systemImage: isMuted ? "bell" : "bell.slash")
                                    }
                                }
                                // 首屏逐个入场（只给第一组、只跑一次；减弱动态效果时不播）
                                .opacity(appeared ? 1 : 0)
                                .offset(y: appeared ? 0 : 6)
                                .animation(reduceMotion ? nil
                                           : YNTheme.Motion.quick.delay(entryDelay(index)),
                                           value: appeared)
                                // 只清理**这个会话**的记录，不动角色 ——
                                // 与「通讯录」里删角色是两件事，菜单文案要分清。
                                .swipeActions(edge: .trailing) {
                                    // 删除会话（连角色）放最右 —— 破坏性最强。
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
                                .listRowBackground(Color.clear)
                                // v6：分隔线从文字列起笔、内边距统一 —— 两个数值都由
                                // `ynRowSeparator()` / `ynRowInsets()` 提供。
                                // 之前这一页写的是 `16 + 40 + 12`（头像 40），
                                // 通讯录写的是 `16 + 44 + 12`，两条线在并排时差 4pt。
                                .ynRowSeparator()
                                .ynRowInsets()

                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .refreshable { reload() }
                    // 入场动画触发点：整页出现后置 true（只跑一次）
                    .onAppear {
                        guard !appeared else { return }
                        withAnimation(reduceMotion ? nil : YNTheme.Motion.quick.delay(0.02)) {
                            appeared = true
                        }
                    }
                    // 搜索：名字或最后一条消息（纯函数过滤，有测试）
                    .searchable(text: $query, prompt: "搜索名字或消息")
                    .overlay {
                        if filtered.isEmpty, !query.isEmpty {
                            ContentUnavailableView.search(text: query)
                        }
                    }
                }

                // ── 左侧抽屉「走廊」──
                //
                // 用 ZStack 覆盖而不是 `.sheet`：抽屉要"滑出"而不是从底部弹起，
                // 而且打开时背景仍然可见（Aru 就是这样）。
                //
                // ⚠️ 第 283 轮修的两处几何（真机截图暴露的）：
                //   1. ZStack 默认**居中**对齐 —— 上一版的 0.78 宽面板就停在屏幕中间，
                //      左边漏出一条页面，看起来像"贴了一块到中间"而不是抽屉。
                //      → 这里给面板套一层满屏 frame 并显式 `.leading`。
                //   2. 面板没铺到状态栏：`.ignoresSafeArea` 写在面板内部
                //      （见 `CorridorDrawer` 的底），内容仍留在安全区里。
                if drawerOpen {
                    // 遮罩：全屏（含状态栏、底栏），点它关闭。
                    // 0.22 → 0.46：白面板与背后的画布原本几乎同亮度，
                    // 遮罩太浅时"谁在前面"读不出来；而且透出来的半截行文字
                    // （"…19 条"、右箭头）会和抽屉里的内容抢注意力。
                    // 0.46 刚好把背后压成"背景"，又不到黑掉的程度。
                    Color.black.opacity(0.46)
                        .ignoresSafeArea()
                        .transition(.opacity)
                        .onTapGesture { closeDrawer() }
                        // 遮罩是"点一下关掉"的懒办法，不是给读屏用户的按钮：
                        // 它铺满整屏，若暴露成一个 402×874 的「关闭走廊」按钮，
                        // 读屏用户会先撞上一个巨大的空按钮。面板右上角有真的 ×。
                        .accessibilityHidden(true)
                        .zIndex(1)

                    CorridorDrawer(
                        rows: ordered,
                        onOpenConversation: { id in drawerRoute = .chat(id) },
                        onNewConversation: { onSwitchToContacts() },
                        onOpenSettings: { onSwitchToMe() },
                        onOpenGroups: { drawerRoute = .groups },
                        onOpenContacts: { onSwitchToContacts() },
                        onClose: { closeDrawer() }
                    )
                    .frame(width: drawerWidth, alignment: .leading)
                    // 满屏 frame 只负责"贴着左边、从上到下"；面板自己定宽。
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    // `.move(edge: .leading)` 是按**修饰后**的视图走的，套了满屏 frame
                    // 就变成整屏平移；这里用 offset 才是刚好走面板宽度。
                    .transition(.offset(x: -drawerWidth))
                    // 底栏属于 TabView 的 chrome，会浮在抽屉上；抽屉在场时
                    // 由它自己声明隐藏 —— 抽屉一消失这条声明就跟着消失，
                    // 不会污染子页面（聊天页要收底栏）。
                    .toolbar(.hidden, for: .tabBar)
                    .zIndex(2)
                }
            }
            // ⚠️ 第 284 轮：**一个视图只能挂一个 `navigationDestination`**。
            //
            // 原来是两个并列：`.navigationDestination(item: $drawerChatTarget)`
            // 与 `.navigationDestination(isPresented: $drawerGroupTarget)`。
            // 同一节点上的两个目标，SwiftUI 只会认一个 —— 实测「点角色进会话」
            // 能用，而「点群聊」点了没任何反应（抽屉照常关上，导航不到）。
            // 合并成一个带路由枚举的目标。
            .navigationDestination(item: $drawerRoute) { route in
                switch route {
                case .chat(let id): ChatView(companionId: id)
                case .groups:       GroupListView()
                }
            }
            // 大标题交回系统（`.largeTitle` = 34pt 粗体，与设计要的量级一致）。
            //
            // ⚠️ 计数**不放在这里**：第 222 轮踩过 —— 自绘页头放进 `List` 页头后，
            // 真机上标题被切掉第一个字、右侧计数被切到屏幕外
            // （`Spacer + fixedSize` 让整行超宽后被居中裁掉）。
            // 现在计数在 `.topBarTrailing` 的胶囊旁边，那里由系统管几何。
            .navigationTitle("")
            // ⚠️ 第 282 轮实测：标题留空 + `.inline` 时，iOS 26 会让 `.searchable`
            // 的搜索框**接管整条导航栏**，汉堡与右上胶囊被挤掉（AX 树里都没有）。
            // 保持 `.large` 才两全：系统不画大标题（title 是空的），工具栏照常在。
            .navigationBarTitleDisplayMode(.large)
            // 抽屉打开时藏掉导航栏。
            // 不藏的话汉堡与搜索胶囊会**浮在抽屉上面**（工具栏属于导航栈的
            // chrome，永远画在内容之上，zIndex 管不到它）。
            //
            // ⚠️ 第 284 轮：这里**只能改参数值**，不能换成
            // `if hidden { … } else { … }` 这样的分支（我曾试过）——
            // 分支会改变视图身份，`.navigationDestination` 随之被重建，
            // 抽屉里「点角色 / 点群聊」就都变成"点了没反应"。
            .toolbar(drawerOpen ? .hidden : .visible, for: .navigationBar)
            // ⚠️ 底栏不在这里断言。
            //
            // 之前写成 `.toolbar(drawerOpen ? .hidden : .visible, for: .tabBar)`，
            // 那条 `.visible` 是**断言**，会把子页面（聊天页）自己声明的
            // `.toolbar(.hidden, for: .tabBar)` 覆盖掉 —— 真机截图里进会话后
            // 底栏还在，白占 80pt。现在底栏的隐藏挂在抽屉自己身上
            // （见下面的 `CorridorDrawer`）：抽屉不在场时什么都不说。
            .toolbar {
                // ── 左：汉堡单独一个 ──
                //
                // Aru 的走廊入口就是这样：左上一个按钮，不与别的挤在一起。
                // 之前它和搜索并列，两个圆钮贴边，看起来像"两个同级操作"，
                // 而实际上一个是导航、一个是查找 —— 语义不同，位置也该分开。
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                            drawerOpen = true
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal")
                    }
                    .accessibilityLabel("打开走廊")
                }

                // ── 右：新建 + 搜索（系统合并成一个胶囊）+ 计数 ──
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        onSwitchToContacts()
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("新建对话")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    // 全局搜索（第 262 轮）：会话列表的搜索只匹配角色名与最后一条，
                    // 聊天内搜索只在当前会话 —— 想找"上周说过的那句话"两边都做不到。
                    NavigationLink {
                        GlobalSearchView()
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("搜索所有聊天记录")
                }
            }
            .alert("无法载入会话", isPresented: errorPresented) {
                Button("重试") { reload() }
                Button("取消", role: .cancel) { loadError = nil }
            } message: {
                Text(loadError ?? "发生未知错误")
            }
            // 删除会话：比清空记录更重 —— 连角色一起删。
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
            // 操作结果（清空/已读）用一条会自己消失的提示条 ——
            // 不弹窗打断，也不静默（"点了没反应"与"点了但没生效"看起来是一样的）。
            // v6：形状与聊天页、群聊页统一（`YNToast`），自动清空也由修饰符负责。
            .ynToast($notice)
        }
        .tint(c.accent)
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { loadError != nil },
            set: { if !$0 { loadError = nil } }
        )
    }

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
            rows = try repo.rows()
            rows = try rows.map { item in
                var copy = item
                copy.hasUnread = try repo.unreadCount(companionId: item.companionId) > 0
                return copy
            }
            // 置顶 / 免打扰跟消息数据一起刷：长按改完、从聊天页回来都要是最新状态。
            // ⚠️ 读失败 / 值损坏时 helper 返回 nil（键不存在才是 []）：此时**保留现有值**
            // 并锁住写入 —— 偏好坏了不该连累列表，但更不能拿空数组把原设置覆盖掉。
            if let metaRepo {
                if let pins = ConversationFlagsStore.loadPinned(from: metaRepo) {
                    pinnedIds = pins
                    pinnedLoaded = true
                } else {
                    pinnedLoaded = false
                }
                if let muted = ConversationFlagsStore.loadMuted(from: metaRepo) {
                    mutedIds = muted
                    mutedLoaded = true
                } else {
                    mutedLoaded = false
                }
            } else {
                pinnedLoaded = false
                mutedLoaded = false
            }
            loadError = nil
        } catch {
            // 不把 GRDB SQL / schema / 路径暴露到 UI。完整错误留给系统日志与诊断页。
            loadError = "会话列表暂时无法读取，请稍后重试。"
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

    /// 删除整个会话：**先清消息，再删角色**。
    ///
    /// ## 为什么是这个顺序
    /// schema v45 只有 2 个外键（都在消息正文表上），`messages` 对
    /// `companions` **没有级联删除**。先删角色会留下孤儿消息行 ——
    /// 那些行永远查不到、却占着库。
    ///
    /// ## 为什么还要显式清消息
    /// 光删角色不够：消息行不跟着走。所以两步都要做，且顺序不能反。
    private func deleteConversation(_ row: ConversationRepository.ConvRow) {
        guard let database = environment.database else { return }
        do {
            // 1) 清消息（含 FTS、正文、附件）
            _ = try ConversationRepository(database: database)
                .clearConversation(companionId: row.companionId,
                                   messages: environment.messages)
            // 2) 删角色本身（人设/记忆/世界书随角色走）
            try CompanionRepository(database: database).delete(id: row.companionId)
            // 3) 置顶/免打扰的 id 也一并清掉，否则下次同名角色会继承旧状态
            if pinnedIds.contains(row.companionId) {
                pinnedIds.removeAll { $0 == row.companionId }
                try metaRepo?.setMetaValue(pinnedIds.map(String.init).joined(separator: ","),
                                           forKey: ConversationFlagsStore.pinnedKey)
            }
            if mutedIds.contains(row.companionId) {
                mutedIds.removeAll { $0 == row.companionId }
                try metaRepo?.setMetaValue(mutedIds.map(String.init).joined(separator: ","),
                                           forKey: ConversationFlagsStore.mutedKey)
            }
            notice = "已删除与 \(row.name) 的会话"
            reload()
        } catch {
            notice = "删除失败，请稍后重试"
        }
    }

    /// 置顶 / 取消置顶。置顶 id 数组**最新的插最前**，列表的置顶区按它排。
    private func togglePinned(_ row: ConversationRepository.ConvRow) {
        guard let metaRepo else {
            notice = "置顶设置暂时不可用，请稍后重试"
            return
        }
        // ⚠️ 没成功读到当前列表就不写：以 [] 为基准算出的新表 = 覆盖原有置顶。
        guard pinnedLoaded else {
            notice = "置顶列表未能读取，为避免覆盖原设置，本次操作未保存"
            return
        }
        var ids = pinnedIds
        let pinning = !ids.contains(row.companionId)
        do {
            if pinning {
                ids.insert(row.companionId, at: 0)
            } else {
                ids.removeAll { $0 == row.companionId }
            }
            try ConversationFlagsStore.setPinned(ids, in: metaRepo)
            pinnedIds = ids
            notice = pinning ? "已置顶「\(row.name)」" : "已取消置顶「\(row.name)」"
        } catch {
            notice = "置顶设置保存失败，请稍后重试"
        }
    }

    /// 免打扰 / 关闭免打扰。只改列表上的未读显示，不动通知设置（那是另一套）。
    private func toggleMuted(_ row: ConversationRepository.ConvRow) {
        guard let metaRepo else {
            notice = "免打扰设置暂时不可用，请稍后重试"
            return
        }
        // 同上：未成功读取时写入会清掉已有免打扰列表。
        guard mutedLoaded else {
            notice = "免打扰列表未能读取，为避免覆盖原设置，本次操作未保存"
            return
        }
        var ids = mutedIds
        let muting = !ids.contains(row.companionId)
        do {
            if muting {
                ids.append(row.companionId)   // 免打扰不参与排序，顺序无所谓
            } else {
                ids.removeAll { $0 == row.companionId }
            }
            try ConversationFlagsStore.setMuted(ids, in: metaRepo)
            mutedIds = ids
            notice = muting ? "已对「\(row.name)」开启免打扰" : "已关闭「\(row.name)」的免打扰"
        } catch {
            notice = "免打扰设置保存失败，请稍后重试"
        }
    }

    /// 置顶排序：置顶的排最前（按存储顺序 = 最近置顶在前），其余保持原顺序。
    ///
    /// 不用 `sorted(by:)` —— Swift 的排序不保证稳定，两次 filter 再拼接
    /// 才能保住未置顶行的相对顺序。空列表 / 单条 / 全部置顶在这个实现下
    /// 都自然退化（compactMap 跳过、rest 可为空），不存在死循环路径；
    /// 已删角色的残留置顶 id 由 compactMap 顺手丢弃。
    private func sortedWithPinnedFirst(_ rows: [ConversationRepository.ConvRow],
                                       pinnedIds: [Int64]) -> [ConversationRepository.ConvRow] {
        let pinned = pinnedIds.compactMap { id in rows.first { $0.companionId == id } }
        let rest = rows.filter { !pinnedIds.contains($0.companionId) }
        return pinned + rest
    }
}

private struct ConversationRow: View {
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
private enum ConversationFlagsStore {

    static let pinnedKey = "conversation.pinned.ids"
    static let mutedKey = "conversation.muted.ids"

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

    // MARK: - 写

    static func setPinned(_ ids: [Int64], in repo: ApiConfigRepository) throws {
        try save(ids, key: pinnedKey, repo: repo)
    }

    static func setMuted(_ ids: [Int64], in repo: ApiConfigRepository) throws {
        try save(ids, key: mutedKey, repo: repo)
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
    @State private var showCreator = false
    @State private var showCardImport = false
    @State private var editTarget: CompanionRepository.Companion?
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
                YNCanvas()

                if companions.isEmpty, loadError == nil {
                    // 空态给**出路**：直接新建（这是这一屏唯一要做的事）
                    ScrollView {
                        YNEmptyState(
                            icon: "person.2.fill",
                            title: "还没有联系人",
                            message: "创建一位角色，或导入一张别人做好的角色卡。"
                        ) {
                            VStack(spacing: YNTheme.Space.sm) {
                                Button {
                                    showCreator = true
                                } label: {
                                    Label("新建角色", systemImage: "person.badge.plus")
                                        .font(.subheadline.weight(.medium))
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(c.accent)

                                Button {
                                    showCardImport = true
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
                        // 与会话列表同一套页头（`YNPageHeaderRow`）。
                        YNPageHeaderRow(kicker: "予念",
                                        title: "通讯录",
                                        subtitle: "\(companions.count) 位角色")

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
                                editTarget = companion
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
                    .scrollContentBackground(.hidden)
                    .refreshable { reload() }
                }
            }
            // 大标题交回系统（同会话列表）。
            //
            // 第 273 轮：与会话列表顶栏对齐 —— 计数只留数字（换「N 位」会把
            // 右边的按钮挤开），并且**合并进同一个 `.toolbar`**。
            // 之前拆成两个 `.toolbar` 块，同一个位置放了两次东西，
            // 谁生效取决于 SwiftUI 的合并顺序 —— 那是不该依赖的东西。
            .navigationTitle("")
            // ⚠️ 第 282 轮实测：标题留空 + `.inline` 时，iOS 26 会让 `.searchable`
            // 的搜索框**接管整条导航栏**，汉堡与右上胶囊被挤掉（AX 树里都没有）。
            // 保持 `.large` 才两全：系统不画大标题（title 是空的），工具栏照常在。
            .navigationBarTitleDisplayMode(.large)
            // 点行 = 去聊天（主操作），改人设走左滑 —— 与记忆/技能页的手势语言一致
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    // 一个「+」菜单放两种建角色的方式：新建（自己写人设）/
                    // 导入角色卡（PNG 或 JSON —— 引擎早就能解析，之前两端都没有入口）
                    Menu {
                        Button { showCreator = true } label: {
                            Label("新建角色", systemImage: "person.badge.plus")
                        }
                        Button { showCardImport = true } label: {
                            Label("导入角色卡", systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Label("添加", systemImage: "plus")
                    }
                }
            }
            .sheet(isPresented: $showCreator) {
                NavigationStack {
                    CompanionEditView(companion: nil, onSaved: reload)
                }
            }
            .sheet(isPresented: $showCardImport) {
                NavigationStack {
                    CharacterCardImportView(onImported: reload)
                }
            }
            .sheet(item: $editTarget) { target in
                NavigationStack {
                    CompanionEditView(companion: target, onSaved: reload)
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
