import SwiftUI
import AVKit
import os
import UIKit

/// iOS 原生单聊页（V1 文本闭环）。
///
/// 规格：`ios/CHAT-SPEC.md`
/// Apple 约束：`ios/APPLE-DESIGN-CONSTRAINTS.md`
struct ChatView: View {
    let companionId: Int64
    /// 从全局搜索结果进来时要**定位**的那条消息（库行 id）。
    ///
    /// ⚠️ 第 285 轮：原先搜索结果只带 `companionId`，点进去落在会话**底部**
    /// （最新一条）—— 用户搜"上周那句话"，落地后还得自己往上翻到那一条，
    /// 相当于搜索把他送回了起点。这里带上命中行，进页后滚到它并短暂标一下。
    var focusMessageId: Int64? = nil

    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        ChatViewContent(
            companionId: companionId,
            environment: environment,
            focusMessageId: focusMessageId
        )
    }
}

/// 单独一层承载 `StateObject`，防止 `AppEnvironment` 发布更新时重建会话状态。
private struct ChatViewContent: View {
    @StateObject private var model: ChatViewModel
    /// sheet 里的子视图（如 StickerPickerView）需要它。
    @EnvironmentObject private var environment: AppEnvironment

    /// 从搜索结果进来时要定位的那条消息（库行 id），nil 表示正常落到底部。
    let focusMessageId: Int64?
    /// 定位成功后的短暂高亮 —— 让用户看清"就是这一条"，而不是面对一屏消息自己找。
    @State private var highlightedMessageId: UUID?
    /// 命中消息不在已加载窗口里时的诚实说明（只出现一次，几秒后自己走）。
    @State private var focusNotice: String?

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var isNearBottom = true
    @State private var unseenCount = 0
    /// 待删除的那一条（第 221 轮）：先确认再删。
    @State private var deleteTarget: ChatSession.Message?
    /// **唯一的弹层锚点**（第 235 轮）。
    ///
    /// ⚠️ 这一层原先挂了**三个** `.sheet`（收据 / 角色页 / 输入栏两个按钮）。
    /// 用户第二次反馈"还是点不开"后确认：同一视图链上的多个 sheet 在真机上
    /// 只有**其中一个**可靠呈现 —— 我 229 轮加第二个（账本）时就已经埋了这个坑，
    /// 234 轮只是把第三个换了个位置，并没有减少数量。
    ///
    /// 现在全部合并成**一个** `.sheet(item:)`，按枚举分支渲染。
    /// 这不是风格问题：**一个视图只能有一个可靠的呈现锚点**。
    @State private var activeSheet: ActiveSheet?

    // MARK: 消息多选（第 257 轮）
    @State private var selectionMode = false
    @State private var selectedIds: Set<UUID> = []
    @State private var confirmBatchDelete = false

    /// 语音消息播放器（第 253 轮）。放在这一层：一次只播一条，
    /// 状态必须由**一个**地方持有，否则两条会同时响。
    @StateObject private var voicePlayer = VoiceMessagePlayer()
    /// 历史是否已完成首次灌入。用于把「首次加载」与「新消息到达」区分开 ——
    /// 二者都会让消息数增加，但只有后者才应该计数/滚动。
    @State private var didInitialScroll = false
    @State private var reasoningExpanded = false
    /// 已落地思考过程的展开状态（按消息 id 记 ——
    /// 用一个 Bool 会让"展开一条"把所有条都撑开）。
    @State private var expandedReasoning: Set<UUID> = []

    /// 聊天页里所有弹层（第 235 轮合并，见 `activeSheet` 的注释）。
    enum ActiveSheet: Identifiable {
        case receipt(ChatSession.Message)
        case companionHub
        case image
        case ledger
        /// 顶栏「发送照片」入口（A9，第 254 轮补）。
        case photo
        /// 表情选择器（第 262 轮补：sendSticker 一直没入口）。
        case sticker

        var id: String {
            switch self {
            case .receipt(let m): return "receipt-\(m.id)"
            case .companionHub: return "hub"
            case .image: return "image"
            case .ledger: return "ledger"
            case .photo: return "photo"
            case .sticker: return "sticker"
            }
        }
    }

    init(companionId: Int64, environment: AppEnvironment, focusMessageId: Int64? = nil) {
        self.focusMessageId = focusMessageId
        _model = StateObject(wrappedValue: ChatViewModel(
            companionId: companionId,
            environment: environment
        ))
    }

    var body: some View {
        let c = YNTheme.palette(scheme)

        // ⚠️ 输入栏放在普通 VStack 里，不用 `safeAreaBar`（第 249 轮）：
        // 那个容器里裸按钮的命中区不可靠 —— "点不开"三次的根源。
        VStack(spacing: 0) {
            GeometryReader { viewport in
                ScrollViewReader { reader in
                messageScroll(colors: c, viewportHeight: viewport.size.height)
                    .onChange(of: model.displayMessages.count) { old, new in
                        handleMessageCountChange(old: old, new: new, reader: reader)
                    }
                    .onChange(of: model.displayStreaming) { _, _ in
                        if isNearBottom { scrollToBottom(reader) }
                    }
                    .onChange(of: model.displayPhase) { _, phase in
                        if phase == .typing { scrollToBottom(reader) }
                    }
                    .onAppear {
                        // 历史可能在页面出现前就已经灌好（复用了快捷指令创建并已装载历史的会话）——
                        // 这时消息数不会再从 0 变到 N，`onChange` 不会触发，必须在这里补一次首次落位。
                        if !didInitialScroll, !model.displayMessages.isEmpty {
                            handleMessageCountChange(old: 0,
                                                     new: model.displayMessages.count,
                                                     reader: reader)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        VStack(spacing: 8) {
                            if let focusNotice {
                                Text(focusNotice)
                                    .font(.footnote)
                                    .foregroundStyle(c.textPrimary)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .background(.regularMaterial, in: Capsule())
                                    .task {
                                        try? await Task.sleep(nanoseconds: 3_500_000_000)
                                        withAnimation(.easeIn(duration: 0.3)) {
                                            self.focusNotice = nil
                                        }
                                    }
                                    .transition(.opacity)
                            }
                            if unseenCount > 0 && !isNearBottom {
                                newMessagesButton(reader: reader, colors: c)
                            }
                        }
                        .padding(.bottom, 10)
                    }
            }
        }
            // 多选操作条（第 257 轮）：多选是"整理模式"，替换输入栏而非叠加。
            if selectionMode {
                HStack(spacing: YNTheme.Space.md) {
                    Button {
                        selectionMode = false
                        selectedIds = []
                    } label: {
                        Text("取消")
                            .font(.subheadline)
                            .foregroundStyle(c.textSecondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Text("已选 \(selectedIds.count) 条")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(c.textPrimary)

                    Spacer()

                    Button(role: .destructive) {
                        confirmBatchDelete = true
                    } label: {
                        Label("删除", systemImage: "trash")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(c.danger)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedIds.isEmpty)
                }
                .padding(.horizontal, YNTheme.Space.lg)
                .padding(.vertical, YNTheme.Space.sm)
                .background(c.surface)
                .confirmationDialog(
                    "删除选中的 \(selectedIds.count) 条消息？",
                    isPresented: $confirmBatchDelete, titleVisibility: .visible) {
                    Button("删除 \(selectedIds.count) 条", role: .destructive) {
                        let targets = model.displayMessages.filter { selectedIds.contains($0.id) }
                        for message in targets where model.canDelete(message) {
                            _ = model.deleteMessage(message)
                        }
                        selectionMode = false
                        selectedIds = []
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("删除不可撤销。")
                }
            }

            ChatComposer(model: model, colors: c, reduceTransparency: reduceTransparency)
                // 普通 VStack 不会自动让开 Home 指示条（safeAreaBar 会），
                // 不补这一行输入框底部会被压住一截。
                .safeAreaPadding(.bottom)
        }
        .navigationBarTitleDisplayMode(.inline)
        // 聊天内搜索（第 258 轮接线）。
        //
        // ⚠️ 这套逻辑此前**一直存在但没人用**：`ChatViewModel` 里的
        // `searchText` / `isSearchFiltering` / `searchFilteredMessages` 是完整的，
        // 但全仓库没有任何视图读它们 —— 用户点不到，等于没做。
        // `find_dead_swift.py` 早就把它列进「完全未引用」，只是那个检查
        // 是 report-only，没有关卡拦它。
        //
        // 为什么用系统 `.searchable` 而不是自绘搜索框（`DESIGN.md` §2.2 第 1 条）：
        // 原生优先。系统搜索自带下拉手势、取消按钮、动态字体与无障碍，
        // 且与列表页的搜索（`MainPages`）观感一致。
        //
        // `placement: .navigationBarDrawer(displayMode: .always)`：
        // 聊天页最缺纵向空间，默认的 `.automatic` 会先把搜索框藏起来，
        // 用户得下拉才看得见 —— 这里让它常驻在导航栏下方。
        // 搜索框**下拉才出现**（系统「信息」的做法）。
        //
        // 之前用 `.always` 让它常驻导航栏下方，占掉 44pt ——
        // 聊天页本来就缺纵向空间，而搜索是低频操作。
        .searchable(
            text: $model.searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: "搜索聊天记录"
        )
        // 进到聊天页就**收起底部标签栏**：已经在这一层了，
        // 底栏继续戳在那儿既是多余的视觉噪音，也白占一截纵向空间
        // （聊天页最缺的就是纵向空间）。
        // `toolbar(_:for:)` 是 iOS 16+ 的系统做法，返回上一层会自动恢复。
        .toolbar(.hidden, for: .tabBar)
        .toolbar { toolbarContent(colors: c) }

        // ⚠️ **本页唯一的弹层锚点**（第 235 轮）。
        //
        // 原先这里有三个独立 `.sheet`（收据 / 角色页 / 输入栏），
        // 用户两次反馈"点不开"后确认：同一视图链上的多个 sheet，
        // 真机上只有其中一个可靠呈现。
        // 现在只有一个，按枚举分支渲染 —— 无论将来加多少入口，
        // 都只是往枚举里加一个 case，不会再出现"点了没反应"。
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .receipt(let message):
                NavigationStack {
                    if let receipt = model.receipt(for: message) {
                        ContextLedgerView(
                            ledger: .best(receipt: receipt),
                            providerInputTokens: receipt.usage?.promptTokens,
                            turnStatus: ContextLedgerView.status(of: receipt)
                        )
                    } else {
                        ContentUnavailableView(
                            "这一轮没有账本",
                            systemImage: "doc.text.magnifyingglass",
                            description: Text("只有真正发出过请求的回合才有装箱清单。")
                        )
                    }
                }
            case .companionHub:
                CompanionHubView(companionId: model.companionId, embeddedInSheet: true)
            case .image:
                ImageRequestSheet(model: model)
            case .sticker:
                stickerPickerSheet
            case .photo:
                // A9 顶栏备用发图入口：与输入栏 `+ → 从相册选择` 走同一个
                // 自绘相册和同一套压缩路径，只是入口位置不同。
                PhotoLibraryPicker(mediaKind: .photo) { media in
                    activeSheet = nil
                    switch media {
                    case .image(let data):
                        if let attachment = MessageAttachment.fromImageData(data) {
                            model.pendingAttachment = attachment
                        } else {
                            model.reportError("这张图格式不支持")
                        }
                    case .video(let url):
                        if let attachment = MessageAttachment.fromVideoURL(url) {
                            model.pendingAttachment = attachment
                        } else {
                            model.reportError("这个视频读不出来")
                        }
                    }
                } onCancel: {
                    activeSheet = nil
                }
            case .ledger:
                NavigationStack {
                    // 取**最近一条助手消息**那一轮：点"账本"想看的就是"刚刚这一轮"。
                    if let last = model.messages.last(where: { $0.role != .user }),
                       let receipt = model.receipt(for: last) {
                        ContextLedgerView(
                            ledger: .best(receipt: receipt),
                            providerInputTokens: receipt.usage?.promptTokens,
                            turnStatus: ContextLedgerView.status(of: receipt)
                        )
                    } else {
                        ContentUnavailableView(
                            "还没有可查的账本",
                            systemImage: "doc.text.magnifyingglass",
                            description: Text("先发一条消息，这一轮的装箱清单就会记在这里。")
                        )
                    }
                }
            }
        }
        // 输入栏按钮只写 `model.composerSheet`（它在 safeAreaInset 里，
        // 不能自己呈现），这里把它转成统一锚点的状态。
        .onChange(of: model.composerSheet) { _, new in
            // 证据：若"点了没反应"，先看这行有没有打出来 ——
            // 打出来 = 按钮触发了、问题在呈现；没打出来 = 按钮没触发。
            Logger(subsystem: "com.yunian.ai", category: "chat.sheet")
                .notice("composerSheet=\(String(describing: new), privacy: .public)")
            guard let new else { return }
            activeSheet = (new == .ledger) ? .ledger : .image
            model.composerSheet = nil
        }
        // 「上下文账本」：从消息菜单打开**那一轮**的账本。
        //
        // ⚠️ 第 234 轮：菜单项已经改名「上下文账本」，但这里原先还开着旧的
        // `TurnReceiptView` —— **名实不符**。用户看到"账本"却得到一个不同形状的页面，
        // 会以为"账本没做"。现在统一指到新账本；旧的「上下文选项」仍在
        // `我 → AI 能力 → 上下文与收据` 里，功能没丢。
        // ⚠️ 用 `model.companionId` 而不是 `companionId`：这一层是 `ChatViewContent`，
        // 它不存 `companionId`（那个属性在 `ChatView` 上），companionId 由 ViewModel 持有。
        // 输入栏上的两个弹层（画一张 / 上下文账本）—— **统一在这里呈现**。
        //
        // ⚠️ 第 234 轮修：这两块原先是挂在 `ChatComposer` 上的两个独立 `.sheet`，
        // 用户反馈「根本点不开」。两个原因叠加：
        //   1. 同一视图挂两个 `.sheet` → SwiftUI 只可靠呈现一个；
        //   2. `ChatComposer` 活在 `safeAreaInset` 里，从 inset 内容呈现 sheet 不可靠。
        // 现在改成**一个**枚举驱动的 sheet，且放在顶层（与角色页同一层，那条路验证可用）。
        // 删除单条消息（第 221 轮）：破坏性且不可逆 → 先确认。
        // 直接把要删的那句话开头放进标题里，避免删错（长按菜单很容易点错行）。
        .confirmationDialog("删除这一条消息？",
                            isPresented: Binding(get: { deleteTarget != nil },
                                                 set: { if !$0 { deleteTarget = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let target = deleteTarget { _ = model.deleteMessage(target) }
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: {
            Text(deletePreview)
        }
        // 一行会自己消失的提示（删除结果 / 被中断的角色）。
        .overlay(alignment: .top) {
            if let notice = model.notice ?? model.interruptedCompanionName.map({ "\($0) 的回复已中断（同时只支持一位角色生成）" }) {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(c.textPrimary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.top, YNTheme.Space.sm)
                    .transition(.opacity)
                    .id(notice)
                    .task {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        model.notice = nil
                    }
            }
        }
        .task { await model.appear() }
        .onDisappear { model.disappear() }
    }

    /// 确认框里回显要删的那句话（截断，够辨认就行）。
    private var deletePreview: String {
        guard let target = deleteTarget else { return "" }
        let text = target.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let who = target.role == .user ? "你" : (model.companion?.name ?? "对方")
        guard !text.isEmpty else { return "这条是\(who)发的（内容为空）。删除后不可恢复。" }
        let head = text.count > 24 ? String(text.prefix(24)) + "…" : text
        return "\(who)：\(head)\n删除后不可恢复。它会同时从发给模型的历史里移除。"
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private func toolbarContent(colors c: YNTheme.Palette) -> some ToolbarContent {
        // 标题栏只放**名字 + 状态**（系统「信息」的做法）。
        //
        // ⚠️ 原来这里是「头像 + 名字 + chevron」三件套，和下方的
        // `.searchable` 搜索框挤在一起 —— 头像与 chevron 在 34pt 高度里
        // 已经占了 50pt 宽度，搜索框被压窄、标题也显得局促。
        // 系统 App 的聊天标题栏是纯文字：名字一行、状态一行。
        ToolbarItem(placement: .principal) {
            Button {
                activeSheet = .companionHub
            } label: {
                VStack(spacing: 0) {
                    Text(model.companion?.name ?? "对话")
                        .font(.headline)
                        .foregroundStyle(c.textPrimary)
                        .lineLimit(1)

                    if let subtitle = model.subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(c.textSecondary)
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(toolbarAccessibilityLabel + "，打开角色页")
        }

        // ⚠️ 第 236 轮：账本与生图的入口放在**顶栏**，不再放在输入栏。
        //
        // 证据：设备日志 15 分钟里**一条 `chat.sheet` 都没有**（用户明确点了好几次）——
        // 说明输入栏里按钮的 action **根本没执行**。输入栏活在 iOS 26 的
        // `safeAreaBar(edge: .bottom)` 里，那里的按钮命中区不可靠。
        // 而顶栏这个 Button（点标题进角色页）是**验证过能用**的，走的是同一个 sheet。
        // 所以入口搬到顶栏 —— 不是猜，是照日志换机制。
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button {
                    activeSheet = .photo
                } label: {
                    Label("发送照片", systemImage: "photo.on.rectangle")
                }
                // 第 262 轮：表情入口。`sendSticker` 早就实现了，
                // 但一直没有 UI 调用 —— AI 能发表情、用户不能。
                Button {
                    activeSheet = .sticker
                } label: {
                    Label("发表情", systemImage: "face.smiling")
                }
                Button {
                    model.composerSheet = .ledger
                } label: {
                    Label("上下文账本", systemImage: "doc.text.magnifyingglass")
                }
                Button {
                    model.composerSheet = .image
                } label: {
                    Label("画一张", systemImage: "photo.badge.plus")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("更多：发送照片、发表情、上下文账本、画一张")
        }
    }

    /// 表情选择 sheet。
    ///
    /// ⚠️ 抽成独立方法而不是内联：内联会让 `sheet(item:)` 的
    /// switch 表达式类型推断超时（"unable to type-check in reasonable time"）。
    /// 这个坑在 MessageBubble 那里踩过一次（见第 247 轮注释）。
    @ViewBuilder
    private var stickerPickerSheet: some View {
        StickerPickerView { entry in
            model.sendSticker(entryId: entry.id)
        }
        .environmentObject(environment)
    }

    private var toolbarAccessibilityLabel: String {
        let name = model.companion?.name ?? "对话"
        if let subtitle = model.subtitle { return "\(name)，\(subtitle)" }
        return name
    }

    // MARK: - Messages

    /// 新对话的开场状态（第 220 轮）。
    ///
    /// ## 为什么从"刻意留白"改掉
    /// 旧实现是 `Color.clear.frame(minHeight: ...)`，注释写着"不放大插画或 CTA，
    /// 让对话自然开始"。但实测观感反馈正是**「没有使用欲望」** ——
    /// 而第一屏（刚进聊天、什么都没有）就是决定使用欲望的地方：
    /// 一片空白 + 一个输入框，用户不知道该说什么。
    ///
    /// ## 现在的形状
    /// 头像光晕（这是"人"）+ 一句邀请 + **三个可点的开场语**。
    /// 开场语点了**直接发出去**（不是填进输入框让用户再点一次发送）。
    ///
    /// ⚠️ 开场语是**通用**的，不带任何角色专属设定：
    /// 我们不知道这个角色的世界观，编造"符合人设"的开场语只会出戏。
    @ViewBuilder
    private func openingState(colors c: YNTheme.Palette) -> some View {
        VStack(spacing: YNTheme.Space.xl) {
            // 圆形头像（系统「信息」的做法，无光晕）
            YNAvatarHalo(avatarURL: model.companion?.avatarUrl,
                         name: model.companion?.name ?? "对话",
                         size: 72)

            VStack(spacing: 6) {
                Text(model.companion?.name ?? "对方")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(c.textPrimary)
                Text("还没聊过。说点什么开始吧。")
                    .font(.subheadline)
                    .foregroundStyle(c.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }

            // 开场语用系统分组列表的卡片样式（不是自造胶囊）。
            VStack(spacing: 0) {
                ForEach(Array(Self.openingPrompts.enumerated()), id: \.offset) { index, prompt in
                    Button {
                        // 直接发送：点了还要再点一次发送键，等于把两步做成一步半
                        model.draft = prompt
                        model.sendText()
                    } label: {
                        HStack(spacing: YNTheme.Space.md) {
                            Image(systemName: "bubble.left")
                                .font(.body)
                                .foregroundStyle(c.accent)
                            Text(prompt)
                                .font(.body)
                                .foregroundStyle(c.textPrimary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(c.textTertiary)
                        }
                        .padding(.horizontal, YNTheme.Space.lg)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < Self.openingPrompts.count - 1 {
                        Divider()
                            .padding(.leading, YNTheme.Space.lg + 28)
                    }
                }
            }
            .background(
                c.surface,
                in: RoundedRectangle(cornerRadius: YNTheme.Radius.container, style: .continuous)
            )
            .frame(maxWidth: 340)
        }
        .padding(.horizontal, YNTheme.Space.xl)
        .frame(maxWidth: .infinity)
    }

    /// 开场语：**通用**、口语、不预设角色设定（见 `openingState` 的说明）。
    private static let openingPrompts = [
        "在吗？",
        "今天过得怎么样？",
        "给我讲件你今天遇到的小事",
    ]

    private func messageScroll(colors c: YNTheme.Palette, viewportHeight: CGFloat) -> some View {
        // 搜索态换数据源（第 258 轮）。
        //
        // ⚠️ 只在这一处换，**不动 `model.displayMessages` 的语义** ——
        // 那个属性被 19 处引用，含义是"完整展示列表"。搜索时用
        // `searchFilteredMessages`（ViewModel 里已有的计算属性）。
        let visibleMessages = model.searchFilteredMessages

        return ScrollView {
            LazyVStack(spacing: 0) {
                if model.displayPhase == .booting && model.displayMessages.isEmpty {
                    loadingRows(colors: c)
                } else if model.displayMessages.isEmpty && model.displayStreaming.isEmpty {
                    // 第 220 轮：从"一片空白"换成**开场状态**。
                    //
                    // 旧实现刻意留白（注释说 Android 没有欢迎空态）——
                    // 但实测观感反馈正是「没有使用欲望」，而第一屏就是它。
                    // 现在给：角色头像光晕 + 一句人话 + 三个可点的开场语
                    //（点了直接发出去，用户不用想第一句说什么）。
                    // 系统空态垂直居中（如「信息」无对话）。
                    // 用 `containerRelativeFrame` 让内容在滚动容器里占满可用高度，
                    // 内部再用 Spacer 居中 —— 不改变外层 ScrollView 结构。
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        openingState(colors: c)
                        Spacer(minLength: 0)
                    }
                    .containerRelativeFrame(.vertical) { h, _ in
                        max(h - 110, 380)
                    }
                } else if model.isSearchFiltering && visibleMessages.isEmpty {
                    // 搜了但没有命中 —— 必须给**明确反馈**，否则用户会以为搜索没工作。
                    // 用系统 `ContentUnavailableView.search`：与其它列表页同款，
                    // 自带放大镜图标与"无结果"文案，且随动态字体缩放。
                    ContentUnavailableView.search(text: model.searchText)
                        .padding(.top, max(viewportHeight * 0.18, 80))
                }

                ForEach(Array(visibleMessages.enumerated()), id: \.element.id) { index, message in
                    let previous = index > 0 ? visibleMessages[index - 1] : nil
                    let next = index + 1 < visibleMessages.count ? visibleMessages[index + 1] : nil
                    let divider = showsDivider(previous: previous, current: message)

                    if divider {
                        timeDivider(message.timestamp, colors: c)
                    }

                    // 已落地的思考过程：回复完成后仍可展开回看（Android 语义）
                    if let reasoning = message.reasoning, !reasoning.isEmpty {
                        persistedReasoning(reasoning, messageID: message.id, colors: c)
                            .padding(.top, YNTheme.Space.md)
                    }

                    // ⚠️ 第 205 轮：**正文为空但有思考过程**的消息不画气泡。
                    //
                    // 这种情况真实存在：思考型模型把 max_tokens 预算全花在推理上
                    // （Rust 会以 `finish_reason=length` 明确报 error）。此前那种回合
                    // 连思考过程都不留；现在会留一条"只有思考过程"的消息，
                    // 而它的正文是空串 —— 画出来就是一个空气泡。
                    // 上面那段已经把思考过程显示了，所以这里直接跳过气泡。
                    // 第 247 轮：先算成局部量再传 —— 内联表达式会把
                    // SwiftUI 类型推断爆掉（"unable to type-check"）。
                    //
                    // ⚠️ 第 258 轮：这里必须用 **`displayMessages`（完整列表）**，
                    // 不能用搜索过滤后的 `visibleMessages`。
                    // 它决定「是不是最后一条助手消息」，而那个菜单里有「重新生成」——
                    // 搜索态下若用过滤列表，会把一条**中间**的助手消息误判为最后一条，
                    // 用户点「重新生成」就会重跑一条早已过时的回复。
                    let isLastAssistant = message.role != .user
                        && model.displayMessages.last(where: { $0.role != .user })?.id == message.id
                    if !(message.text.isEmpty && message.reasoning?.isEmpty == false) {
                        MessageBubble(
                            message: message,
                        voicePlayer: voicePlayer,
                            companionName: model.companion?.name ?? "对方",
                            colors: c,
                            // 第 220 轮：助手一组的第一条显示**头像 + 名字**（借 Aru 的做法）。
                            // 之前整屏只有气泡，没有任何"说话人"的视觉身份 ——
                            // 这是聊天页观感单薄的主要原因之一。
                            showsIdentity: previous?.role != .assistant && message.role == .assistant,
                            turnMeta: message.turnId.flatMap { model.turnMeta[$0] },
                            appearance: model.appearance,
                            isFirstOfGroup: previous?.role != message.role,
                            stickerImage: model.stickerImages[message.id],
                            // 诊断必须是**完备**的：有图 / 三种失败 / 未解析，五选一。
                            // 真机上曾出现"气泡在、图不在、且一行原因都没有" ——
                            // 那说明解析根本没跑到这条消息，而当时我的诊断
                            // 只有三种"解析过但失败"，漏掉了这一种。
                            stickerFailure: model.stickerImages[message.id] == nil
                                ? (model.stickerFailures[message.id] ?? "未解析")
                                : nil,
                            // 同角色连续消息收紧间距；只有一组的**最后一条**才带小尾巴，
                            // 否则连续气泡会各自带尾，像一串互不相干的方块。
                            isLastOfGroup: next?.role != message.role,
                            onSpeak: { target in model.speak(target) },
                            // 「本轮收据」：只有助手消息、且那一轮真的留了 turnId
                            // 才有得看（`nil` = 菜单里不出现，而不是弹一个空页面）。
                            onReceipt: { target in activeSheet = .receipt(target) },
                            // 「删除这一条」（第 221 轮）：只有已落库的消息才给入口。
                            // 先弹确认再删 —— 这是聊天页里唯一不可逆的操作。
                            onDelete: model.canDelete(message)
                                ? { target in deleteTarget = target } : nil,
                            // 第 247 轮：引用 / 重新生成。
                            onQuote: { target in model.quoteIntoDraft(target) },
                            onRegenerate: isLastAssistant ? { model.regenerateLastReply() } : nil,
                            isLastAssistantMessage: isLastAssistant,
                            // 第 257 轮：多选。
                            selectionMode: selectionMode,
                            isSelected: selectedIds.contains(message.id),
                            onToggleSelect: {
                                if selectedIds.contains(message.id) {
                                    selectedIds.remove(message.id)
                                } else {
                                    selectedIds.insert(message.id)
                                }
                            },
                            onStartSelection: {
                                selectionMode = true
                                selectedIds = []
                            }
                        )
                        .padding(.top, divider ? YNTheme.Space.xs : groupSpacing(index: index, previous: previous, current: message))
                        // 搜索定位后的短暂高亮（第 285 轮）。
                        // 用底色而不是描边：气泡本身已有圆角与描边语义，
                        // 再叠一层边框会和"选中"混淆；底色只是背景，不改变气泡形状。
                        .background {
                            if highlightedMessageId == message.id {
                                RoundedRectangle(cornerRadius: YNTheme.Radius.notice)
                                    .fill(c.accentSoft)
                                    .padding(.horizontal, -10)
                                    .padding(.vertical, -4)
                                    .transition(.opacity)
                            }
                        }
                        .id(message.id)
                    }

                    // 朗读状态只挂在该条消息下方（合成中 / 朗读中 / 失败原因）。
                    // 与表情失败原因同一条原则：拿不到设备日志时，界面就是取证面。
                    if let tts = model.ttsStates[message.id] {
                        ttsNotice(tts, colors: c)
                            .padding(.top, YNTheme.Space.xs)
                    }
                    // 补发标注（第 277 轮）：诚实说明这条是打开 App 时补上的，
                    // 以及原本想说的时刻 —— 不冒充"刚刚实时说的"。
                    if let makeup = model.makeupLabels[message.id] {
                        Label(makeup, systemImage: "clock.arrow.circlepath")
                            .font(.caption2)
                            .foregroundStyle(c.textTertiary)
                            .padding(.top, YNTheme.Space.xs)
                            .accessibilityLabel(makeup)
                    }
                }

                if !model.displayReasoning.isEmpty {
                    // ⚠️ 这些"非消息行"原先没有任何间距：为做消息分组把
                    // LazyVStack 改成 spacing 0 之后，只有 ForEach 里的消息
                    // 自己带上边距，思考过程/typing/流式/错误条被漏掉了，
                    // 于是"思考过程"和回复正文几乎贴在一起（真机截图确认）。
                    reasoningItem(colors: c)
                        .padding(.top, YNTheme.Space.md)
                        .id("reasoning")
                }

                if model.displayPhase == .typing {
                    typingItem(colors: c)
                        .padding(.top, YNTheme.Space.md)
                        .id("typing")
                }

                if !model.displayStreaming.isEmpty {
                    streamingBubble(colors: c)
                        .padding(.top, YNTheme.Space.md)
                        .id("streaming")
                }

                if let message = model.errorMessage {
                    errorNotice(message, colors: c)
                        .padding(.top, YNTheme.Space.md)
                        .id("error")
                }

                Color.clear
                    .frame(height: 1)
                    .id("bottom")
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: ChatBottomPositionKey.self,
                                value: proxy.frame(in: .named("chat-scroll")).maxY
                            )
                        }
                    }
            }
            .padding(.horizontal, YNTheme.Space.lg)
            .padding(.vertical, YNTheme.Space.md)
        }
        .coordinateSpace(name: "chat-scroll")
        // iOS 17+ 原生「聊天式初始锚点」：首次布局即停在底部。
        //
        // 不能靠手写 scrollTo 解决：历史是**一次性灌入**的（0 → N），
        // 那一刻测量到的「是否在底部」必然是 false，于是既不滚动、
        // 还会把 N 条历史误记成「N 条新消息」。
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .background(Color.clear)
        .onTapGesture { dismissKeyboard() }
        .onPreferenceChange(ChatBottomPositionKey.self) { bottomY in
            let wasNearBottom = isNearBottom
            isNearBottom = bottomY <= viewportHeight + 100
            if isNearBottom && !wasNearBottom { unseenCount = 0 }
        }
        .accessibilityLabel("与\(model.companion?.name ?? "对方")的聊天记录")
    }

    /// 是否在这一条之前插入时间分隔线。
    ///
    /// 依据 Android 规格 §5：`TimeDivider（UI 派生）| 相邻可见消息间隔 >=5 分钟时插入`。
    /// 首条消息之前始终显示（与 Apple Messages 一致）。
    /// 注意这与**分组间距**是两件事：时间分隔线管"跨时段"，分组管"同一段里换人"。
    private func showsDivider(previous: ChatSession.Message?, current: ChatSession.Message) -> Bool {
        guard let previous else { return true }
        return current.timestamp.timeIntervalSince(previous.timestamp) >= 5 * 60
    }

    private func timeDivider(_ date: Date, colors c: YNTheme.Palette) -> some View {
        Text(Self.dividerLabel(for: date))
            .font(.caption2)
            .foregroundStyle(c.textTertiary)
            .frame(maxWidth: .infinity)
            .padding(.top, YNTheme.Space.md)
            .accessibilityLabel("时间：\(Self.dividerLabel(for: date))")
    }

    /// 时间分隔线的文案。
    ///
    /// ⚠️ 第 284 轮：不再一律带年份。
    ///
    /// 原来用 `dateStyle = .medium`，中文下整屏都是「2026年12月3日 06:29」——
    /// 一列日期比消息本身还长，而且年份在 99% 的对话里是噪音。
    /// 现在按系统「信息」的口径：今天 / 昨天 / 今年只写月日 / 跨年才带年。
    ///
    /// ⚠️ 第 285 轮：规则搬进 `MessageTimeFormat`。全局搜索结果行原先自己写了一份
    /// `.formatted(date: .abbreviated, …)`，同一条消息在搜索页是
    /// 「2026年12月12日 14:16」、在聊天页是「12月3日 06:29」—— 同一个 App 两套口径。
    /// 现在两处共用同一个实现，这里只留一个转发以保持调用点不变。
    static func dividerLabel(for date: Date, now: Date = Date()) -> String {
        MessageTimeFormat.label(for: date, now: now)
    }

    /// 一屏内 LazyVStack 用 0 间距，改由每条自己带上边距 ——
    /// 这样才能按「是否同一组」给出不同的呼吸感。
    private func groupSpacing(
        index: Int,
        previous: ChatSession.Message?,
        current: ChatSession.Message
    ) -> CGFloat {
        guard let previous else { return 0 }
        if previous.role == current.role { return 3 }   // 同组：紧凑
        return 12                                        // 换人：明显断开
    }

    /// 内联错误提示。
    ///
    /// 刻意**不用 modal alert**：iMessage 的发送失败也是内联的（"Not Delivered"），
    /// 弹窗会打断整个对话，而这条错误往往只是一句「还没配 API」。
    /// 设计规范明确把「首选用模态」列为反模式，要求先考虑内联方案。
    ///
    /// 因此这里：不遮内容、不抢焦点、可关闭、位置就在对话末尾
    /// —— 用户看到"卡在哪一步"，而不是被拦在一个对话框前。
    /// 朗读状态提示（合成中 / 朗读中 / 失败原因）。
    ///
    /// 贴在对应气泡下方、靠助手一侧；与表情的失败原因同样是"界面自报原因"，
    /// 因为拿不到设备日志时这是唯一的取证面。
    private func ttsNotice(_ state: ChatViewModel.TtsState, colors c: YNTheme.Palette) -> some View {
        HStack(spacing: 6) {
            Image(systemName: state.symbol)
                .accessibilityHidden(true)
            Text(state.label)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.caption2)
        .foregroundStyle(state.isFailure ? c.warning : c.textSecondary)
        .padding(.leading, YNTheme.Space.lg)
        .accessibilityElement(children: .combine)
    }

    private func errorNotice(_ text: String, colors c: YNTheme.Palette) -> some View {
        HStack(alignment: .top, spacing: YNTheme.Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(c.warning)
                .accessibilityHidden(true)

            Text(text)
                .font(.footnote)
                .foregroundStyle(c.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            // 第 246 轮：失败时给「重试」—— 原样重发刚才那条，
            // 不读当前草稿（用户此刻可能已经改了输入框）。
            if model.failedTurn != nil {
                Button {
                    model.retryFailedTurn()
                } label: {
                    Text("重试")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(c.accent)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("重新发送")
            }

            Button {
                model.clearError()
                model.discardFailedTurn()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(c.textSecondary)
                    .frame(width: 44, height: 44)   // 命中区下限，见约束文档 C4
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.leading, YNTheme.Space.md)
        .padding(.vertical, YNTheme.Space.xs)
        .background(c.surfaceElevated, in: RoundedRectangle(cornerRadius: YNTheme.Radius.notice, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("提示：\(text)")
    }

    private func loadingRows(colors c: YNTheme.Palette) -> some View {
        VStack(spacing: YNTheme.Space.sm) {
            ForEach(0..<3, id: \.self) { index in
                HStack {
                    if index == 1 { Spacer(minLength: 72) }
                    // ⚠️ 第 284 轮：骨架条原来用 `c.surfaceElevated`（#F2F2F7），
                    // 而画布是 #ECE8F7 起 —— 两者差 1~2 级，浅色下**完全看不见**，
                    // "首次进页面正在读历史"于是表现成一片空白，比不画骨架更糟。
                    // 骨架属于"占位内容"，用主色的低透明度，深浅色都成立。
                    RoundedRectangle(cornerRadius: YNTheme.Radius.bubbleImage, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                        .frame(width: index == 0 ? 210 : 150, height: index == 2 ? 64 : 48)
                    if index != 1 { Spacer(minLength: 72) }
                }
            }
        }
        .padding(.top, YNTheme.Space.md)
        .padding(.horizontal, YNTheme.Space.lg)
        .accessibilityHidden(true)
    }

    private func typingItem(colors c: YNTheme.Palette) -> some View {
        HStack {
            HStack(spacing: YNTheme.Space.sm) {
                ProgressView()
                    .controlSize(.small)
                Text("正在输入…")
                    .font(.subheadline)
            }
            .foregroundStyle(c.textSecondary)
            .padding(.horizontal, YNTheme.Space.md)
            .padding(.vertical, 10)
            .background(c.surface, in: RoundedRectangle(cornerRadius: YNTheme.Radius.container, style: .continuous))

            Spacer(minLength: 72)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(model.companion?.name ?? "对方")正在输入")
    }

    private func streamingBubble(colors c: YNTheme.Palette) -> some View {
        HStack(alignment: .bottom) {
            Text(model.displayStreaming)
                .font(.body)
                .foregroundStyle(c.textPrimary)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(c.surface, in: assistantBubbleShape)
                .accessibilityLabel("\(model.companion?.name ?? "对方")：\(model.displayStreaming)")

            Spacer(minLength: 72)
        }
    }

    /// 思考过程（过程态）。
    ///
    /// ## 层级原则：过程必须比内容**安静**
    /// 上一版用 `surfaceElevated` —— 而它比助手气泡的 `surface` **更亮**，
    /// 于是"过程"成了整屏最响的元素（真机截图确认）。层级是反的。
    ///
    /// 现在：底色改用 `surface` 的 **40% 半透明**（向画布方向退半步，
    /// 比任何气泡都弱），字号降到 `.caption`，图标与箭头统一 tertiary。
    /// 目标是让它读起来像**附注**，而不是一条消息。
    private func reasoningItem(colors c: YNTheme.Palette) -> some View {
        DisclosureGroup(isExpanded: $reasoningExpanded) {
            Text(model.displayReasoning)
                .font(.caption)
                .foregroundStyle(c.textTertiary)
                .textSelection(.enabled)
                .padding(.top, YNTheme.Space.sm)
        } label: {
            Label("思考过程", systemImage: "brain")
                .font(.caption.weight(.medium))
                .foregroundStyle(c.textTertiary)
        }
        .tint(c.textTertiary)
        .padding(.horizontal, YNTheme.Space.md)
        .padding(.vertical, YNTheme.Space.sm)
        .background(
            // 系统做法：次要块用 `tertiarySystemFill`（不是把卡片色降透明度 ——
            // 半透明叠在系统分组底色上会混出脏色）。
            RoundedRectangle(cornerRadius: YNTheme.Radius.notice, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemFill))
        )
        .accessibilityLabel(reasoningExpanded ? "收起思考过程" : "展开思考过程")
    }

    /// 已落地的思考过程。
    ///
    /// Android 规格 §5：`REASONING` 是**与该轮助手消息关联的正式消息**
    /// （含 duration），只有负 ID 那条是临时流态 —— 即**持久保留**。
    /// 因此这里不再"回复一完就消失"，而是跟着那轮消息一起回看。
    private func persistedReasoning(_ text: String, messageID: UUID, colors c: YNTheme.Palette) -> some View {
        let isExpanded = expandedReasoning.contains(messageID)
        return DisclosureGroup(
            isExpanded: Binding(
                get: { expandedReasoning.contains(messageID) },
                set: { expanded in
                    if expanded { expandedReasoning.insert(messageID) }
                    else { expandedReasoning.remove(messageID) }
                }
            )
        ) {
            Text(text)
                .font(.caption)
                .foregroundStyle(c.textTertiary)
                .textSelection(.enabled)
                .padding(.top, YNTheme.Space.sm)
        } label: {
            Label("思考过程", systemImage: "brain")
                .font(.caption.weight(.medium))
                .foregroundStyle(c.textTertiary)
        }
        .tint(c.textTertiary)
        .padding(.horizontal, YNTheme.Space.md)
        .padding(.vertical, YNTheme.Space.sm)
        .background(
            // 系统做法：次要块用 `tertiarySystemFill`（不是把卡片色降透明度 ——
            // 半透明叠在系统分组底色上会混出脏色）。
            RoundedRectangle(cornerRadius: YNTheme.Radius.notice, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemFill))
        )
        .accessibilityLabel(isExpanded ? "收起思考过程" : "展开思考过程")
    }

    private var assistantBubbleShape: some Shape {
        UnevenRoundedRectangle(
            topLeadingRadius: YNTheme.Radius.bubble,
            bottomLeadingRadius: YNTheme.Radius.bubbleTail,
            bottomTrailingRadius: YNTheme.Radius.bubble,
            topTrailingRadius: YNTheme.Radius.bubble,
            style: .continuous
        )
    }

    // MARK: - Scroll behavior

    private func handleMessageCountChange(
        old: Int,
        new: Int,
        reader: ScrollViewProxy
    ) {
        guard new > old else { return }

        // 首次灌入历史：不是「新消息」，不计数、不动画。
        // ⚠️ 但**必须显式滚到底**（第 284 轮，真机截图驱动）。
        //
        // 这里原先写的是「位置已由 `.defaultScrollAnchor(.bottom)` 保证」——
        // 实测不成立：`LazyVStack` 的锚点是按**当前已布局**的内容算的，
        // 而历史是异步灌进来的，那一刻内容高度还只是"按首条估算"的值。
        // 首条恰好是张长图/视频时，估算值远大于真实高度，锚点就落到
        // 真实内容**下方**一整屏的位置 —— 表现就是"进聊天页一片空白"，
        // 手指往上拖才把消息拖回来。显式滚到哨兵 `bottom` 才是确定的。
        if !didInitialScroll {
            didInitialScroll = true
            unseenCount = 0

            // ⚠️ 第 285 轮：从全局搜索进来时，落点不是底部，是**命中的那一条**。
            // 用户搜"上周那句话"，把他扔到最新消息等于让他重新找一遍。
            if let target = resolvedFocusMessage() {
                isNearBottom = false
                // 同一次布局里直接落位（不加动画）：这是"落位"，不是"滚动"，
                // 动画会让人看见页面先跌到底再弹上来。
                reader.scrollTo(target.id, anchor: .center)
                highlight(target.id)
                return
            }
            if focusMessageId != nil {
                // 命中行不在已载入的最近 100 条里 —— 如实说，不要假装定位成功。
                focusNotice = "这条消息在更早的记录里，已停在最新位置。"
            }

            // 不加动画：这是"落位"，不是"滚动"。动画反而会让人看见页面先跌一下。
            reader.scrollTo("bottom", anchor: .bottom)
            return
        }

        let newestIsUser = model.displayMessages.last?.role == .user
        if isNearBottom || newestIsUser {
            scrollToBottom(reader)
            unseenCount = 0
        } else {
            unseenCount += new - old
        }
    }

    /// 找到命中消息（按库行 id 比，不是按内容或时间 —— 同文同秒的消息真的存在）。
    ///
    /// 只查 `displayMessages`（完整列表）：搜索态下 `visibleMessages` 是过滤后的，
    /// 拿它定位会"因为过滤了别条而找不到本来存在的命中行"。
    private func resolvedFocusMessage() -> ChatSession.Message? {
        guard let focusMessageId else { return nil }
        return model.displayMessages.first { $0.storedId == focusMessageId }
    }

    /// 把命中那条标 2 秒 —— 定位之后用户还得确认"是这一条"。
    /// 不做常驻标记：会和多选态、错误条抢同一块视觉语言。
    private func highlight(_ id: UUID) {
        withAnimation(.easeOut(duration: 0.18)) { highlightedMessageId = id }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard highlightedMessageId == id else { return }
            withAnimation(.easeIn(duration: 0.45)) { highlightedMessageId = nil }
        }
    }

    private func scrollToBottom(_ reader: ScrollViewProxy) {
        if reduceMotion {
            reader.scrollTo("bottom", anchor: .bottom)
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                reader.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    private func newMessagesButton(reader: ScrollViewProxy, colors c: YNTheme.Palette) -> some View {
        Button {
            scrollToBottom(reader)
            unseenCount = 0
        } label: {
            Label("\(unseenCount) 条新消息", systemImage: "arrow.down")
                .font(.footnote.weight(.semibold))
        }
        .buttonStyle(.borderedProminent)
        .tint(c.accent)
        .controlSize(.small)
        .accessibilityHint("回到最新消息")
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
}

// MARK: - Bubble

/// 全屏查看的目标（`Identifiable` 是为了用 `.fullScreenCover(item:)`）。
///
/// 为什么用 item 形式而不是 `Bool + UIImage`：两步状态会在中间留一帧
/// "图还没设好但已经要弹"的空档，表现为闪一下黑屏。`item` 保证有值才弹。
/// 全屏播放的目标视频（`item` 形式保证有值才弹）。
struct VideoTarget: Identifiable {
    let id = UUID()
    let url: URL
}

struct ViewingImage: Identifiable {
    let id = UUID()
    let image: UIImage
    let data: Data?

    init(data: Data) {
        self.data = data
        self.image = UIImage(data: data) ?? UIImage()
    }
}

private struct MessageBubble: View {
    let message: ChatSession.Message
    /// 语音播放器（第 253 轮）：由 `ChatViewContent` 传入。
    @ObservedObject var voicePlayer: VoiceMessagePlayer
    let companionName: String
    let colors: YNTheme.Palette
    /// 是否在这一条上显示**说话人身份**（助手一组的第一条：头像 + 名字）。
    var showsIdentity: Bool = false
    /// 这一轮是谁答的（`模型 · N 轮`）。`nil` = 没有调度记录（例如旧消息）→ 不显示。
    ///
    /// 第 269 轮，借 Aru 的层级：名字下面再加一行元信息，
    /// 换模型、跑多轮工具调用时能一眼看出来，不用去翻「本轮收据」。
    var turnMeta: String?
    /// 用户调的气泡外观（第 270 轮）。默认值与第 260 轮定稿一致，
    /// 所以**没调过的人看到的和以前一模一样**。
    var appearance: ChatAppearance = .default
    /// 是否是这一组的第一条（决定头像/名字的间距）。
    var isFirstOfGroup: Bool = false
    /// 已在 ViewModel 解析好的表情图（查不到为 nil → 退化为占位）。
    let stickerImage: UIImage?
    /// 解析失败的原因（显示在占位符下方）。
    /// 界面上如实说明原因，比一个沉默的占位符有用得多 —— 见 ChatViewModel 的注释。
    let stickerFailure: String?
    /// 是否是一组同角色消息的最后一条 —— 只有它带「小尾巴」。
    let isLastOfGroup: Bool
    /// 长按菜单里的「朗读」（走 `feature_route.tts` 的语音渠道）。
    /// `nil` = 不提供入口（例如预览模式或将来把朗读收进别处）。
    var onSpeak: ((ChatSession.Message) -> Void)?

    /// 要全屏查看的图（第 243 轮，BACKLOG D2）。
    /// 聊天里的图片原先**点了没有任何反应** —— 既不能放大也不能保存。
    @State private var viewingImage: ViewingImage?
    /// 全屏播放的视频（第 257 轮）。
    @State private var videoTarget: VideoTarget?

    /// 长按菜单里的「本轮收据」（P1）。
    ///
    /// 与朗读同理：`nil` 或该轮没有 `turnId` 时**不出现这一项**。
    /// 菜单里出现一个点了没内容的入口，比没有入口更糟。
    var onReceipt: ((ChatSession.Message) -> Void)?

    /// 长按菜单里的「删除」（第 221 轮，用户反馈）。
    ///
    /// `nil` = 不提供（还没有库行的流式草稿）—— 见 `ChatViewModel.canDelete(_:)`。
    var onDelete: ((ChatSession.Message) -> Void)?

    /// 长按菜单里的「引用」（第 247 轮）。
    var onQuote: ((ChatSession.Message) -> Void)?
    /// 长按菜单里的「重新生成」—— 只给**最后一条**助手消息
    /// （调用方算好传入；重生成中间那条会让后面的对话全对不上）。
    var onRegenerate: (() -> Void)?
    /// 这条是否是最后一条助手消息。
    var isLastAssistantMessage: Bool = false

    // MARK: 消息多选（第 257 轮）
    var selectionMode: Bool = false
    var isSelected: Bool = false
    var onToggleSelect: (() -> Void)? = nil
    var onStartSelection: (() -> Void)? = nil

    private var isUser: Bool { message.role == .user }

    /// 气泡内容是图片（含表情图）时收紧内边距 —— 图文混排时
    /// 14pt 的文本内边距会让图片四周出现一圈多余的白边。
    private var hasVisualContent: Bool {
        message.imageData != nil || stickerImage != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            // 说话人身份：助手一组的第一条显示头像 + 名字。
            // 借 Aru 的做法 —— 整屏只有气泡时，聊天页读起来"没有人在说话"。
            if showsIdentity, !isUser {
                // 第 282 轮：名字与"谁答的"并成**一行**。
                // 原来占两行，每个助手回合都多出一行小灰字，一屏里它们比正文还多。
                HStack(spacing: YNTheme.Space.sm) {
                    // 第 284 轮：圆角方块改圆形 —— 通讯录/会话列表都是圆头像，
                    // 聊天页忽然方一下，同一个人在三个地方长三种样子。
                    CompanionAvatar(avatarURL: nil, name: companionName, size: 26)
                        .clipShape(Circle())
                    Text(companionName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(colors.textSecondary)
                    if let turnMeta, !turnMeta.isEmpty {
                        Text(turnMeta)
                            .font(.caption2)
                            .foregroundStyle(colors.textTertiary)
                            .lineLimit(1)
                    }
                }
                .padding(.leading, 2)
                .accessibilityHidden(true)
            }

            HStack(alignment: .bottom) {
                if isUser { Spacer(minLength: 72) }

                bubbleContent
                    .padding(.horizontal, hasVisualContent ? 4 : 14 * appearance.paddingScale)
                    .padding(.vertical, hasVisualContent ? 4 : 10 * appearance.paddingScale)
                    // ⚠️ 第 284 轮：**底色必须先画，再套 `maxWidth` 的框**。
                    //
                    // 原来是「frame(maxWidth:) → background」，而 `maxWidth` 的
                    // frame 在拿到父容器的宽度提议时会**取满**（它只封顶、不收缩），
                    // 于是背景把整个框都涂上色 —— 每条气泡都是一条顶到 75% 宽的黑板，
                    // 「err 2」这种五个字的短句也不例外，气泡里靠右对齐的文字
                    // 让左边空出半屏。改成先 `background` 再 `frame`：
                    // 底色贴着内容走，外层那个 frame 只负责左右对齐。
                    .background(bubbleColor, in: bubbleShape)
                    // 宽度上限：只**封顶**，不强制撑满 —— 短句仍然是一条短气泡。
                    // 用屏幕宽度折算，与预览页同一个口径。
                    .frame(maxWidth: bubbleMaxWidth,
                           alignment: hasVisualContent ? .center : (isUser ? .trailing : .leading))
                    // 用户气泡带一层**品牌色淡光**：它是"我"说的话，
                    // 在深色画布上需要比助手气泡更"跳"一点（tinted shadow，
                    // 不是黑色阴影 —— 见 DESIGN.md §6.4 Elevation.glow）。
                    // 浮起感：0 = 完全平的，1 = 现在的观感偏强。
                    // 只给用户气泡 —— 助手气泡再加阴影会让整屏"浮起来"，
                    // 长对话里非常吵（Aru 也是只让一侧有）。
                    // 第 282 轮：用户气泡改深色后，品牌色光晕配上去很怪 ——
                    // 浮起感改用气泡自己的深色做投影，「浮起感」那个开关仍然有效。
                    //
                    // 助手气泡补一层**极淡的中性投影**：画布现在是带色度的浅紫，
                    // 白色气泡与它几乎同亮度，没有投影就看不出边界（Aru 靠暖底衬白气泡，
                    // 我们不照搬配色，就用这一层投影把"面"分出来）。
                    // 图片/表情不套气泡底，也就不给投影。
                    .ynElevation(
                        isUser
                            ? (appearance.lift > 0.01
                                ? YNTheme.Elevation.glow(colors.userBubble,
                                                         radius: 4 + 12 * appearance.lift)
                                : YNTheme.Elevation.Spec(color: .clear, radius: 0, y: 0))
                            : (hasVisualContent
                                ? YNTheme.Elevation.Spec(color: .clear, radius: 0, y: 0)
                                : YNTheme.Elevation.Spec(color: Color.black.opacity(0.05),
                                                         radius: 6, y: 1))
                    )
                    .contextMenu {
                    if !message.text.isEmpty, message.imageData == nil, !message.isSticker {
                        Button {
                            UIPasteboard.general.string = message.text
                        } label: {
                            Label("复制", systemImage: "doc.on.doc")
                        }
                        // 朗读只给**助手**的文本消息：用户自己的消息没有朗读的意义，
                        // 表情与图片也没有可念的文字（菜单里那两项本就不该出现）。
                        if !isUser, let onSpeak {
                            Button {
                                onSpeak(message)
                            } label: {
                                Label("朗读", systemImage: "speaker.wave.2")
                            }
                        }
                    }
                    // 第 257 轮：「多选」。
                    if let onStartSelection {
                        Button {
                            onStartSelection()
                        } label: {
                            Label("多选", systemImage: "checkmark.circle")
                        }
                    }
                    // 第 247 轮：「引用」—— 话题跳来跳去时"我在回哪句"是真实需求。
                    if let onQuote {
                        Button {
                            onQuote(message)
                        } label: {
                            Label("引用", systemImage: "quote.opening")
                        }
                    }
                    // 「重新生成」：只给最后一条助手消息。
                    if !isUser, isLastAssistantMessage, let onRegenerate {
                        Button {
                            onRegenerate()
                        } label: {
                            Label("重新生成", systemImage: "arrow.clockwise")
                        }
                    }
                    // 收据不看正文是否为空：正文为空的"只有思考过程"那种回合
                    // 恰恰最需要看收据（模型把预算花在推理上了）。
                    if !isUser, message.turnId != nil, let onReceipt {
                        Button {
                            onReceipt(message)
                        } label: {
                            Label("上下文账本", systemImage: "list.bullet.rectangle")
                        }
                    }
                    // 「删除」（第 221 轮）：只给**已落库**的消息（`onDelete` 为 nil
                    // 就整项不出现）—— 流式草稿还没有库行，删它没有意义。
                    // 放在菜单**最后**并以 destructive 呈现：它是这里唯一不可逆的操作。
                    if let onDelete {
                        Divider()
                        Button(role: .destructive) {
                            onDelete(message)
                        } label: {
                            Label("删除这一条", systemImage: "trash")
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(accessibilityLabel)

                if !isUser { Spacer(minLength: 72) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    // 全屏看图（第 243 轮）。挂在每个气泡内部而不是上层：
    // 各自持有自己那张图的查看态，互不干扰，也不用把状态往上抬。
        // 多选模式：徽章叠在气泡上，点气泡切换选中（第 257 轮）。
        .overlay { selectionBadge }
        .modifier(SelectionTapModifier(
            active: selectionMode,
            onTap: onToggleSelect ?? {}
        ))
    .fullScreenCover(item: $viewingImage) { target in
        ImageViewer(image: target.image, originalData: target.data, suggestedName: nil)
    }
    }

    /// 语音消息气泡（第 253 轮）。
    ///
    /// ## 宽度按时长走，不按内容走
    ///
    /// 微信的做法：宽度随秒数增长（约 62pt~200pt）。
    /// 这不是装饰 —— 它让「这条 3 秒、那条 30 秒」**一眼可辨**，不用读数字。
    ///
    /// ## 播放状态
    ///
    /// 播放时图标变暂停、进度用一条细线表示。同一时刻只播一条
    /// （见 `VoiceMessagePlayer` 的注释）。
    /// 多选模式的选中圆圈（气泡左上角，第 257 轮）。
    @ViewBuilder
    private var selectionBadge: some View {
        if selectionMode {
            VStack {
                HStack {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.body)
                        .foregroundStyle(isSelected ? colors.accent : colors.textTertiary)
                        .padding(4)
                        .background(.white.opacity(0.9), in: Circle())
                        .accessibilityHidden(true)
                    Spacer()
                }
                Spacer()
            }
            .padding(4)
        }
    }

    /// 视频消息气泡（第 257 轮）。
    ///
    /// 不做内嵌播放器：LazyVStack 里每个视频常驻一个 AVPlayer 会内存爆炸。
    /// 点开全屏播 —— 与图片查看器同一交互。
    private func videoBubble(url: URL) -> some View {
        let tint = isUser ? colors.onAccent : colors.accent
        return Button {
            videoTarget = VideoTarget(url: url)
        } label: {
            HStack(spacing: YNTheme.Space.sm) {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("视频")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(isUser ? colors.onAccent : colors.textPrimary)
                    Text("点按播放")
                        .font(.caption2)
                        .foregroundStyle(isUser ? colors.onAccent.opacity(0.8) : colors.textTertiary)
                }
            }
            .padding(12)
            .frame(minWidth: 150, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("视频消息")
        .fullScreenCover(item: Binding(
            get: { videoTarget },
            set: { videoTarget = $0 }
        )) { target in
            // ⚠️ 必须自己给关闭入口：`fullScreenCover` 默认不能用下滑退出，
            // 而 AVKit 的 VideoPlayer 控制层里也没有「关闭」——
            // 之前点开视频后只能杀 App 才能退出去（第 254 轮实测）。
            ZStack(alignment: .topLeading) {
                Color.black.ignoresSafeArea()
                VideoPlayer(player: AVPlayer(url: target.url))
                    .ignoresSafeArea()
                Button {
                    videoTarget = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.black.opacity(0.45), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.leading, 16)
                .padding(.top, 8)
                .accessibilityLabel("关闭视频")
            }
        }
    }

    private func audioBubble(url: URL, duration: TimeInterval?) -> some View {
        let seconds = max(1, Int((duration ?? 0).rounded()))
        let isPlaying = voicePlayer.playingId == message.id
        let width = min(200, 62 + CGFloat(min(seconds, 60)) * 2.3)
        let tint = isUser ? colors.onAccent : colors.accent

        return Button {
            voicePlayer.toggle(messageId: message.id, url: url)
        } label: {
            HStack(spacing: YNTheme.Space.sm) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(tint)

                ZStack(alignment: .leading) {
                    Capsule().fill(tint.opacity(0.22)).frame(height: 3)
                    if isPlaying {
                        GeometryReader { geo in
                            Capsule()
                                .fill(tint)
                                .frame(width: geo.size.width * voicePlayer.progress, height: 3)
                        }
                        .frame(height: 3)
                    }
                }
                .frame(maxWidth: .infinity)

                Text("\(seconds)\u{2033}")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(tint.opacity(0.85))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(width: width)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("语音消息 \(seconds) 秒")
    }

    @ViewBuilder
    private var bubbleContent: some View {
        // 第 253 轮：语音消息。**必须排在图片之前** ——
        // 音频消息的 `imageData` 是 nil，但将来加波形图时会撞上。
        // 第 257 轮：视频消息（与音频互斥，一条消息只有一种媒体）。
        if let videoURL = message.videoURL {
            videoBubble(url: videoURL)
        } else if let audioURL = message.audioURL {
            audioBubble(url: audioURL, duration: message.audioDuration)
        } else if let data = message.imageData, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 320)
                .clipShape(RoundedRectangle(cornerRadius: YNTheme.Radius.bubbleImage, style: .continuous))
                // 第 243 轮（BACKLOG D2）：点开全屏。此前图片**点了没有任何反应**，
                // 想保存只能截图。
                .onTapGesture { viewingImage = ViewingImage(data: data) }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("点按全屏查看")
        } else if message.isSticker {
            // 🔴 第 202 轮：**这里此前一直是原始占位符**。
            //
            // `stickerImage` / `stickerFailure` 在结构体里声明了、调用点也传了，
            // 但这个分支**从来没读过它们** —— 所以表情**永远**渲染成占位符，
            // 与 id 空间、文件名、文件是否读得到**全都无关**。
            //
            // 前几轮我在 id 映射、`file_name` 兜底、异步解析上绕了三圈，
            // 每次都是"改完就装机"，却始终没先确认这个分支到底读了什么。
            // 这是本会话最贵的一次绕路。
            if let data = message.stickerImageData, let image = UIImage(data: data) {
                stickerImageView(image)
            } else if let stickerImage {
                stickerImageView(stickerImage)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Label("表情", systemImage: "face.smiling")
                        .font(.body)
                        .foregroundStyle(isUser ? colors.onAccent : colors.textPrimary)
                    // 把**具体原因**写出来：一个沉默的占位符会把
                    // "没导入 / 文件丢了 / id 对不上"三种情况混成一件事。
                    if let stickerFailure {
                        Text(stickerFailure)
                            .font(.caption2)
                            .foregroundStyle(colors.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } else {
            messageBody(message.text)
                .font(.body)
                .foregroundStyle(isUser ? colors.onAccent : colors.textPrimary)
                // 行距 2：中文正文挤在一起读起来费劲；多行回复尤其明显。
                .lineSpacing(2)
                .textSelection(.enabled)
        }
    }

    /// 消息正文：渲染**行内** Markdown（粗体 / 斜体 / 行内代码 / 链接）。
    ///
    /// 具体规则与取舍见 `ChatMarkdown.attributed`。
    private func messageBody(_ raw: String) -> Text {
        if let attributed = ChatMarkdown.attributed(raw) {
            return Text(attributed)
        }
        return Text(raw)
    }

    /// 表情图的统一渲染。表情**不套气泡底** ——
    /// 贴纸自带背景与轮廓，再包一层圆角矩形就成了"卡片套卡片"。
    private func stickerImageView(_ image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: 132, maxHeight: 132)
            .accessibilityHidden(true)
    }

    /// 气泡宽度上限（按屏幕宽度折算）。`short` 70% / `wide` 86% / `segmented` 94%。
    ///
    /// 用屏幕宽度而不是容器宽度：聊天气泡永远在整宽列表里，
    /// 容器宽度就是屏幕宽度减去左右内边距，两者差 32pt —— 折算进去更准确。
    private var bubbleMaxWidth: CGFloat {
        (UIScreen.main.bounds.width - 32) * appearance.width.fraction
    }

    private var bubbleColor: Color {
        // 用户气泡恒定不透明：它是品牌色，"我说的"那一边淡下去会显得没底气。
        // 助手气泡按材质档位调不透明度（柔和 1.0 / 半磨砂 0.82 / 轻玻璃 0.62）。
        // 第 282 轮：用户气泡从品牌紫改成深色中性（`userBubble`）。
        // 满屏紫气泡太吵；"用户=深、助手=浅"一眼能读懂，品牌紫退回可点元素。
        isUser ? colors.userBubble : colors.surface.opacity(appearance.material.assistantOpacity)
    }

    private var bubbleShape: some Shape {
        let normal = CGFloat(appearance.cornerRadius)
        // 尾巴角跟着圆角走，但有上限：圆角调到 24 时尾巴仍是 8 左右，
        // 否则"收窄"这个视觉线索会消失（四角一样圆就看不出朝向）。
        let tail = min(YNTheme.Radius.bubbleTail, normal / 3)
        // 同组中间的气泡四角统一；只有最后一条朝说话人一侧收出尾巴。
        let bottomLeading = isUser ? normal : (isLastOfGroup ? tail : normal)
        let bottomTrailing = isUser ? (isLastOfGroup ? tail : normal) : normal
        return UnevenRoundedRectangle(
            topLeadingRadius: normal,
            bottomLeadingRadius: bottomLeading,
            bottomTrailingRadius: bottomTrailing,
            topTrailingRadius: normal,
            style: .continuous
        )
    }

    private var accessibilityLabel: String {
        let sender = isUser ? "我" : companionName
        if message.imageData != nil { return "\(sender)发送了一张图片" }
        if message.isSticker { return "\(sender)发送了一个表情" }
        return "\(sender)：\(message.text)"
    }
}

// MARK: - Avatar

struct CompanionAvatar: View {
    let avatarURL: String?
    let name: String
    var size: CGFloat = 40

    var body: some View {
        // ⚠️ 顺序很重要：先 `frame` 定尺寸，再 `scaledToFill`，
        // 最后 `clipShape`。若把 `scaledToFill` 写在 `frame` 之前，
        // 图片会按原始尺寸（这里是 1080×1033）撑开，再被 `frame` 裁掉——
        // 在列表行里表现为"头像区域是空的"，而 `UIImage(named:)` 明明返回了图片。
        Group {
            if let asset = AvatarResolver.assetName(for: avatarURL) {
                Image(asset)
                    .resizable()
                    .scaledToFill()
            } else if let remote = AvatarResolver.remoteURL(for: avatarURL) {
                AsyncImage(url: remote) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .contentShape(Circle())
        .accessibilityHidden(true)
    }

    private var placeholder: some View {
        // 第 282 轮：占位从"灰圆 + 灰字"改成品牌浅底 + 品牌字。
        // 灰圆在一屏里出现三四次时，整屏就像未加载完的骨架屏。
        Circle()
            .fill(YNTheme.brandAccent.opacity(0.14))
            .overlay {
                Text(String(name.prefix(1)))
                    .font(.headline)
                    .foregroundStyle(YNTheme.brandAccent)
            }
    }
}

// MARK: - Composer


private struct ChatComposer: View {
    @ObservedObject var model: ChatViewModel
    let colors: YNTheme.Palette
    let reduceTransparency: Bool

    @FocusState private var focused: Bool

    // MARK: 附件 / 语音（第 245-252 轮，第 276 轮改为语音对话）
    /// 语音输入（点一下说话转文字，填进草稿）。
    @StateObject private var transcriber = SpeechTranscriber()
    @State private var showVoiceStrip = false
    /// 语音对话（按住说话 → 转文字 → 松手即发 → 朗读回复）。
    ///
    /// 与上面的 `transcriber` **刻意分成两个实例**：
    /// 点按语音输入是"说一句填草稿"，可以停留在 listening 让用户反复听写；
    /// 语音对话是"按住一段、松手立刻发"，生命周期由手势的按下/松手严格界定。
    /// 共用一个实例会让两种交互的状态互相踩（例如松手发送时误触发输入条的 onChange）。
    @StateObject private var talkTranscriber = SpeechTranscriber()
    @State private var voiceMode = false

    // ⚠️ 第 234 轮：这里原来有两个 `@State` + 两个 `.sheet`（画一张 / 上下文账本），
    // 用户反馈「根本点不开」。根因有两条，都在这层：
    //   1. **同一个视图挂两个 `.sheet`** —— SwiftUI 只会可靠呈现其中一个；
    //   2. 这层是 `ChatComposer`，被装在 `safeAreaInset`/`safeAreaBar` 里，
    //      从 inset 内容里呈现 sheet 不可靠。
    // 现在改成：按钮只**写状态**（`model.composerSheet`），呈现交给
    // `ChatViewContent`（顶层、已有工作正常的 sheet）—— 那里只挂**一个**
    // 枚举驱动的 sheet，不可能互相顶掉。

    /// 写入确认卡（P0 ③）。
    ///
    /// ## 这条链路的完整语义（照 Rust 的实现写，不要想当然）
    /// Rust 对需要确认的工具**停下回合**（`finished_reason = "confirm_pending"`），
    /// 并交出一个 `confirm_request` 事件；宿主 `approveTool` / `rejectTool`
    /// 之后必须**重跑同一个回合** —— 审批是"名称+参数"完全匹配的**一次性**授权，
    /// 重跑时匹配的调用才执行（拒绝则把「用户拒绝」回灌给模型）。
    ///
    /// 所以这张卡的两个按钮都不是"关掉弹窗"：它们会真的重跑那一轮。
    private func confirmationCard(_ pending: ChatSession.ToolConfirmation) -> some View {
        VStack(alignment: .leading, spacing: YNTheme.Space.sm) {
            Label("需要你确认", systemImage: "hand.raised.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(colors.textPrimary)
            Text(pending.summary)
                .font(.caption)
                .foregroundStyle(colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: YNTheme.Space.sm) {
                Button("拒绝") { model.resolveConfirmation(approve: false) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("允许一次") { model.resolveConfirmation(approve: true) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            colors.surface,
            in: RoundedRectangle(cornerRadius: YNTheme.Radius.composer, style: .continuous)
        )
        .accessibilityElement(children: .contain)
    }

    /// 待发附件的小预览条（第 244 轮）。
    private func pendingAttachmentStrip(_ attachment: MessageAttachment) -> some View {
        HStack(spacing: YNTheme.Space.sm) {
            if let data = attachment.data, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Image(systemName: attachment.kind == .audio ? "waveform" : "video")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .background(colors.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.kind == .image ? "图片"
                     : attachment.kind == .video ? "视频" : "语音")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(colors.textPrimary)
                Text(Self.byteText(attachment.byteCount))
                    .font(.caption2)
                    .foregroundStyle(colors.textTertiary)
            }

            Spacer()

            Button {
                model.pendingAttachment = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(colors.textTertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消这个附件")
        }
        .padding(8)
        .background(
            colors.surface.opacity(0.6),
            in: RoundedRectangle(cornerRadius: YNTheme.Radius.composer, style: .continuous)
        )
    }

    private static func byteText(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.0f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / 1024 / 1024)
    }

    var body: some View {
        VStack(spacing: YNTheme.Space.xs) {
            // ⚠️ 写入确认卡（P0 ③）摆在输入框**上方**：它属于"这一轮还没结束"，
            // 不是一个可以忽略的提示。有待确认时输入框同时被禁用（见下）。
            if let pending = model.pendingConfirmation {
                confirmationCard(pending)
            }
            // 待发附件预览（第 244 轮）：选好图/视频后还能补一句文字再发，
            // **必须能撤掉** —— 选错了没法取消是最糟的体验。
            if let attachment = model.pendingAttachment {
                pendingAttachmentStrip(attachment)
            }
            // 语音输入实时条（第 245 轮）：说话时要能看到"它听到了什么"。
            if showVoiceStrip {
                VoiceInputStrip(
                    colors: colors,
                    transcriber: transcriber,
                    onConfirm: { text in
                        model.draft = model.draft.isEmpty ? text : model.draft + text
                    },
                    onCancel: { showVoiceStrip = false }
                )
            }
            if voiceMode {
                // 语音对话（第 276 轮）：按住说 → 转文字 → 松手即发 → 朗读这次回复。
                //
                // ⚠️ 这里刻意用 `SpeechTranscriber`（本地转文字）而不是旧的
                // `VoiceRecorder`（录音频）。引擎没有 ASR，发一段 AUDIO 附件模型根本
                // 听不懂 —— 那条"语音消息"路径对用户是伪功能。语音对话要走的是
                // 转文字 → run_turn → TTS 朗读，全程不碰引擎。
                VoiceConversationBar(
                    colors: colors,
                    transcriber: talkTranscriber,
                    onFinish: { text in
                        voiceMode = false
                        model.sendVoiceConversation(text)
                    },
                    onCancel: { voiceMode = false }
                )
            } else {
            HStack(alignment: .bottom, spacing: YNTheme.Space.sm) {
                // 第 244 轮：附件入口。此前输入栏只有文本框和发送按钮。
                ComposerAttachButton(
                    colors: colors,
                    onPicked: { model.pendingAttachment = $0 },
                    onError: { model.reportError($0) }
                )

                // 第 245 轮：语音输入（点）；第 252 轮：长按切录音模式。
                ComposerVoiceButton(colors: colors, transcriber: transcriber) { text in
                    model.draft = model.draft.isEmpty ? text : model.draft + text
                    showVoiceStrip = false
                }
                .onChange(of: transcriber.state) { _, new in
                    if new == .listening || new == .requesting { showVoiceStrip = true }
                }
                // 长按麦克风进入语音对话（第 276 轮）。取消的是**点按**语音输入，
                // 因为它可能正停在 listening；对话模式用的是另一个 transcriber。
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                        transcriber.cancel()
                        showVoiceStrip = false
                        voiceMode = true
                    }
                )

                // 第 282 轮：文本框**不再自带底** —— 底整条胶囊给（见外层
                // `.background(…Capsule())`）。原来"图标 + 带底输入框 + 发送"
                // 是三个零件，读起来像工具栏而不是输入条。
                TextField("发消息", text: $model.draft, axis: .vertical)
                    .font(.body)
                    .lineLimit(1...5)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 11)
                    .focused($focused)
                    .submitLabel(.send)
                    .onSubmit {
                        if model.canSend { model.sendText() }
                    }
                    // 有待确认的工具调用时先处理那张卡：批准要**重跑同一个请求**，
                    // 而请求只保存了最后一份 —— 此时再发新消息会把它覆盖掉。
                    .disabled(model.pendingConfirmation != nil)
                    .accessibilityLabel("消息")

                if model.isGenerating {
                    stopButton
                } else {
                    sendButton
                }
            }
            }   // voiceMode 的 else 分支结束

            // 第 282 轮：去掉输入栏下方那行模型名。
            //
            // "正在用哪个模型"不是输入时要想的事，而它恰好横在输入条与底栏之间，
            // 把聊天页最下面那截塞成了三段。Aru 没有这一行；模型名在助手消息头上
            // 已经有（「谁答的」），设置里也能看。
        }
        // 第 282 轮：整条输入栏是一条胶囊（+ / 语音 / 占位 / 发送都在里面）。
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(colors.surface, in: Capsule())
        .padding(.horizontal, YNTheme.Space.lg)
        .padding(.vertical, YNTheme.Space.sm)
        // 系统输入栏的做法：材质底 + 顶部分隔线（与「信息」App 一致）。
        // 用 `bar` 材质而不是自绘半透明色 —— 它会随滚动内容做模糊，
        // 且自动响应 Reduce Transparency。
        .background {
            Rectangle()
                .fill(.bar)
                .ignoresSafeArea(edges: .bottom)
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(colors.separator)
                .frame(height: 0.5)
        }
    }



    @ViewBuilder
    /// 发送按钮。
    ///
    /// 第 282 轮：从 `.glassProminent`（一个实心大圆）改成纯图标 ——
    /// 输入栏整体已经是一条胶囊，再套一个实心圆就是"胶囊里放了个按钮"，
    /// 禁用态还会在浅色胶囊上留下一块灰饼。群聊输入栏是同一套。
    private var sendButton: some View {
        Button(action: model.sendText) {
            Image(systemName: "arrow.up.circle.fill")
                .font(.title2)
                .foregroundStyle(model.canSend ? colors.accent : colors.textTertiary)
                .frame(minWidth: 36, minHeight: 36)
        }
        .buttonStyle(.plain)
        .disabled(!model.canSend)
        .accessibilityLabel("发送")
    }

    @ViewBuilder
    private var stopButton: some View {
        if #available(iOS 26.0, *) {
            Button(action: model.stopGenerating) {
                Image(systemName: "stop.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.glass)
            .tint(colors.danger)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityLabel("停止生成")
        } else {
            Button(action: model.stopGenerating) {
                Image(systemName: "stop.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.bordered)
            .tint(colors.danger)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityLabel("停止生成")
        }
    }
}

private struct ChatBottomPositionKey: PreferenceKey {
    static var defaultValue: CGFloat = .greatestFiniteMagnitude
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// 多选模式的点按切换。
///
/// 用 modifier 而不是直接 `.onTapGesture`：多选关闭时**完全不挂手势**，
/// 避免空手势改变气泡的命中行为（历史教训：输入栏按钮的命中区）。
private struct SelectionTapModifier: ViewModifier {
    let active: Bool
    let onTap: () -> Void

    func body(content: Content) -> some View {
        if active {
            content.contentShape(Rectangle()).onTapGesture { onTap() }
        } else {
            content
        }
    }
}

/// 聊天正文的行内 Markdown 渲染（第 269 轮）。
///
/// ## 为什么需要
///
/// 两处证据：
/// 1. 模型本来就会输出 `**重点**` —— 这个仓库的提示词里没有任何"不要用 Markdown"的约束；
/// 2. Aru 导入的聊天记录里大量使用粗体（真机数据里 `**15:00 开会**`、
///    `**17:00 上课**` 都是原样的 Markdown）。
///
/// 原样显示的结果是用户看到一堆星号 —— 这是「看起来像坏了」的那类问题。
///
/// ## 为什么是 `.inlineOnlyPreservingWhitespace`
///
/// - `inlineOnly`：**不解析块级语法**。否则 `- 列表` / `# 标题` 会把聊天气泡
///   排成一篇文档，行高突变、间距诡异。
/// - `preservingWhitespace`：**保住换行**。不加这个选项，Markdown 会把 `\n`
///   折叠成空格，多段回复会被挤成一整段。
///
/// ## 解析失败就用原文
///
/// `AttributedString(markdown:)` 会抛错（例如未闭合的 `[`）。
/// 一条消息不该因为半个 Markdown 标记就消失 —— 退回纯文本，
/// 用户至少能读到内容。返回 `nil` 表示"用原文"。
enum ChatMarkdown {
    static func attributed(_ raw: String) -> AttributedString? {
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        return try? AttributedString(markdown: raw, options: options)
    }
}
