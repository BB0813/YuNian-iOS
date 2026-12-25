import SwiftUI

/// 群聊页（第 276 轮；第 278 轮补设置入口与发言人头像；
/// 第 280 轮补表情与图片）。
///
/// # 为什么不复用 `ChatView`
///
/// `ChatViewContent` 有 1600 行，深度绑定「一个角色 + 一个 `ChatViewModel`」：
/// 输入栏、工具确认、账本、多选、表情、语音播放全在里面。
/// 把它改成"单聊/群聊通用容器"会牵动每一个分支 —— 而群聊只需要
/// **发消息 + 看发言 + 区分说话人 + 管理成员 + 发表情/图片**。
///
/// 所以这里是一份轻量实现。代价是账本、语音、多选在群聊里暂时没有；
/// 好处是单聊那 1600 行一行没动，不会被群聊的需求带出回归。
///
/// # 三种消息形态
///
/// 群聊的 `history` 是库行，不是 `ChatSession.Message` ——
/// 形态判定全部交给 `GroupBubble.classify`（纯函数、可测），
/// 这里只负责把三种形态画出来。表情与单聊共用 `MessageProtocol` 的解析规则，
/// 图片与单聊共用 `AppPaths.attachmentURL(forLink:)` 与 `AttachmentStore` 的落盘规则。
///
/// # 轮转怎么发生
///
/// 用户发一句 → 写入群会话 → **依次**给每个成员调 `ChatSession.send`。
///
/// 串行是硬要求：并发时后一个角色拿到的历史快照不包含前一个的发言，
/// 群里看起来就是"各说各的"。见 `GroupChatOrchestrator` 的注释。
///
/// 发**表情**不触发轮转（与单聊一致：单聊发表情也不会让角色回应，
/// 表情本身就是一次表达）；发**图片**会 —— 图是模型能看见的东西，
/// 群里发张图没人反应才奇怪。
///
/// # 成员管理在哪
///
/// 不在这一页编辑 —— 低频破坏性操作（改名/增删人/解散）全在
/// `GroupSettingsView`，这页只留一个入口。聊天是高频页，
/// 手边挂着可编辑表单只会多出误触。
struct GroupChatView: View {

    let groupId: Int64
    /// 从全局搜索进来时要落到的那条消息（库行 id）。见 `messageList` 的注释。
    var focusMessageId: Int64? = nil

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    @State private var groupName = ""
    @State private var members: [GroupChatOrchestrator.Member] = []
    /// 全部角色，用来查历史消息的发言人名与头像。
    ///
    /// 只查当前成员是不够的：**被移出群的人，他之前说的话还在历史里**。
    /// 只看成员表的话那些气泡会集体退回「成员」，看着像数据丢了。
    @State private var allCompanions: [CompanionRepository.Companion] = []
    /// 群已经不存在了（被解散 / 备份覆盖）。这时不能再让用户发消息 ——
    /// 发出去的消息没有任何群能认领，会变成删不掉的孤儿。
    @State private var groupMissing = false
    @State private var showSettings = false
    @State private var showStickerPicker = false
    @State private var showPhotoPicker = false
    @State private var viewingImage: ViewingImage?
    @State private var history: [MessageRepository.HistoryRow] = []
    @State private var draft = ""
    @State private var running = false
    @State private var notice: String?
    /// 已经轮转过几轮 —— 决定这一轮从谁开始（见 `speakingOrder`）。
    @State private var turnIndex = 0
    /// 本轮停在写入确认门时的上下文（A）。
    ///
    /// 为什么要把整份 `ChatSession` 留着：`resolveConfirmation` 重跑的是
    /// 这份 session 的 `lastTurnRequest`，新建一个 session 就没有待批准的请求了。
    /// 同时要记住**还没发言的成员**与原始文本/附件，批准/拒绝后接着把这一轮走完，
    /// 否则一次确认就会让群里后半轮的人永远收不到话。
    @State private var pendingTurn: PendingTurn?

    /// 群聊里被写入确认卡住的那一轮。
    private struct PendingTurn {
        var member: GroupChatOrchestrator.Member
        var session: ChatSession
        var pending: ChatSession.ToolConfirmation
        var remaining: [GroupChatOrchestrator.Member]
        var text: String
        var attachment: MessageAttachment?
        /// 这一轮是「重新生成」而不是用户发的新消息。
        ///
        /// ## 为什么要有这个标记
        ///
        /// `turnIndex` 决定**下一轮从哪个成员开始说话**（轮转起点）。
        /// 用户发一条新消息 = 一整轮 → 跑完该 `turnIndex += 1`，
        /// 下一轮换个成员起头（免得永远是同一个人先说）。
        ///
        /// 但「重新生成」**不是新一轮** —— 用户没发新消息，
        /// 只是让刚才那个人重说一遍。轮转起点不该动，
        /// 否则用户会发现"我重新生成了一下，下一条消息的发言人顺序变了"。
        var isRegenerate: Bool = false
    }

    /// 群内语音消息（B）：录音器与播放器与单聊同一套类型，规则只有一份。
    @StateObject private var recorder = VoiceRecorder()
    @StateObject private var voicePlayer = VoiceMessagePlayer()
    /// 正在录音频消息（按住说话条）而不是打字。
    @State private var voiceMode = false
    /// 多选删除（B）：与单聊同一套「整理模式」——替换输入栏，不叠加。
    @State private var selectionMode = false
    @State private var selectedIds: Set<Int64> = []
    @State private var confirmBatchDelete = false
    /// 页面是否还在视图树里（离页时 fail-closed 放弃确认、停止播放与录音）。
    @State private var isActive = false
    /// 气泡外观（圆角 / 内边距 / 宽度 / 材质）—— 与单聊读**同一份**设置。
    @State private var appearance: ChatAppearance = .default
    /// 待**删除单条**群消息的那一行（破坏性且不可撤销 → 先确认）。
    @State private var deleteTarget: MessageRepository.HistoryRow?
    /// 聊天内搜索（与单聊同一套：`.searchable` + 输入即过滤）。
    @State private var searchText: String = ""
    /// 搜索是否生效（空字符串 = 不过滤）。
    private var isSearchFiltering: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    /// 搜索命中的群消息（口径与单聊一致：正文包含关键词，大小写与变音不敏感）。
    private var filteredHistory: [MessageRepository.HistoryRow] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return history }
        return history.filter { $0.content.localizedStandardContains(keyword) }
    }

    /// 首次灌入历史时已经落过位了吗（落底部 / 落到命中那条）。
    @State private var didInitialScroll = false
    /// 搜索定位后短暂标亮的那条。
    @State private var highlightedMessageId: Int64?
    /// 命中行不在已载入的 200 条里时的如实说明。
    @State private var focusNotice: String?

    var body: some View {
        let c = YNTheme.palette(scheme)
        return VStack(spacing: 0) {
            messageList(c)
            if selectionMode {
                selectionBar(c)
            } else if groupMissing {
                missingGroupBar(c)
            } else {
                composer(c)
            }
        }
        // 顶栏照 Aru 聊天页的解剖：**主标题 + 一行副标题**（单聊同一套），
        // 右上只有一个 `…` 菜单，不再把「群设置」摆成一个常驻图标 ——
        // 低频入口藏在菜单里，聊天页顶栏留给"这一群是谁"。
        .navigationBarTitleDisplayMode(.inline)
        // 第 284 轮：进群聊也收起底栏 —— 单聊页（ChatView）早就这么做了，
        // 群聊页漏了。浮动底栏叠在输入栏下面，既白占 80pt，
        // 又让"现在在哪一层"变得含糊。
        .toolbar(.hidden, for: .tabBar)
        // v7：聊天内搜索（与单聊同一套 `.searchable`）。
        // v6 群里搜不了 —— 想找"上周说过的那句话"只能退到全局搜索，
        // 而全局搜索的结果落回单聊，找不到群里的上下文。
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: "搜索群聊记录"
        )
        // 删除单条群消息：破坏性且不可撤销 → 先确认。
        .confirmationDialog(
            "删除这条消息？",
            isPresented: Binding(get: { deleteTarget != nil },
                                 set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let target = deleteTarget { deleteMessage(target) }
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("删除后不可恢复。")
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(groupName.isEmpty ? "群聊" : groupName)
                        .font(.headline)
                        .foregroundStyle(c.textPrimary)
                        .lineLimit(1)
                    Text(members.isEmpty ? "成员缺失" : "\(members.count) 位成员")
                        .font(.caption2)
                        .foregroundStyle(c.textSecondary)
                }
                .accessibilityElement(children: .combine)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        beginSelection()
                    } label: {
                        Label("多选", systemImage: "checkmark.circle")
                    }
                    .disabled(history.isEmpty || running || pendingTurn != nil)
                    Button {
                        showSettings = true
                    } label: {
                        Label("群设置", systemImage: "person.3")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .disabled(groupMissing)
                .accessibilityLabel("更多")
            }
        }
        .tint(c.accent)
        .navigationDestination(isPresented: $showSettings) {
            GroupSettingsView(groupId: groupId,
                              onChange: reload,
                              onDissolved: leaveDissolvedGroup)
                .environmentObject(environment)
        }
        .sheet(isPresented: $showStickerPicker) {
            StickerPickerView { entry in
                sendSticker(entry)
            }
            .environmentObject(environment)
        }
        .fullScreenCover(isPresented: $showPhotoPicker) {
            PhotoLibraryPicker(mediaKind: .photo) { media in
                showPhotoPicker = false
                switch media {
                case .image(let data):
                    sendImage(data)
                case .video:
                    // 群聊第一版不支持视频：视频需要播放器与首帧，
                    // 而群里连语音都还没有。明确说一句，别静默吞掉。
                    notice = "群聊暂不支持发视频"
                }
            } onCancel: {
                showPhotoPicker = false
            }
        }
        .fullScreenCover(item: $viewingImage) { target in
            ImageViewer(image: target.image, originalData: target.data, suggestedName: nil)
        }
        .onAppear {
            isActive = true
            reload()
        }
        // 离开这一页 = 放弃待确认（fail-closed）：没有确认界面就不能放行写操作，
        // 也不重跑（用户已经走了，重跑只是白烧一次请求）。
        // 同时停掉正在播的语音、丢弃未发出的录音 —— 声音不该跟着人走到别的页。
        .onDisappear {
            isActive = false
            abandonPendingTurn()
            voicePlayer.stop()
            if voiceMode {
                recorder.cancel()
                voiceMode = false
            }
        }
    }

    /// 放弃待确认的工具调用（离页 / 解散 / 群已不存在）。
    private func abandonPendingTurn() {
        guard let turn = pendingTurn else { return }
        turn.session.abandonConfirmation(in: environment)
        pendingTurn = nil
    }

    /// 群被解散后：退回到群列表。
    ///
    /// 不能让用户留在一个已经没了的群上 —— 输入框还在，
    /// 打一句话发出去就是孤儿消息（`messages` 对 `chat_groups` 没有外键）。
    private func leaveDissolvedGroup() {
        showSettings = false
        dismiss()
    }

    // MARK: - 消息列表

    private func messageList(_ c: YNTheme.Palette) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if history.isEmpty {
                        // 空态给**出路**：这一屏唯一要做的事就是开口。
                        // v6：改用系统 `ContentUnavailableView`（与单聊、列表页同款）。
                        ContentUnavailableView {
                            Label("群里有 \(members.count) 位", systemImage: "person.3")
                        } description: {
                            Text(members.map(\.name).joined(separator: "、"))
                        }
                        .padding(.top, 48)
                    } else if filteredHistory.isEmpty {
                        // 搜索没命中：**说清楚是"没搜到"**，而不是显示一个空列表 ——
                        // 用户分不清"群里没消息"和"筛选后没消息"。
                        ContentUnavailableView.search(text: searchText)
                            .padding(.top, 48)
                    }

                    ForEach(filteredHistory, id: \.messageId) { row in
                        messageRow(row, c)
                            // 搜索定位后的短暂标亮（与单聊同一套：底色 + 2 秒后淡出）。
                            .background {
                                if highlightedMessageId == row.messageId {
                                    RoundedRectangle(cornerRadius: YNTheme.Radius.notice)
                                        .fill(c.accentSoft)
                                        .padding(.horizontal, -8)
                                        .padding(.vertical, -4)
                                        .transition(.opacity)
                                }
                            }
                            // 多选（B）：选中圆圈叠在行首，点整行切换。
                            .overlay(alignment: .leading) {
                                if selectionMode {
                                    Image(systemName: selectedIds.contains(row.messageId)
                                          ? "checkmark.circle.fill" : "circle")
                                        .font(.body)
                                        .foregroundStyle(selectedIds.contains(row.messageId)
                                                         ? c.accent : c.textTertiary)
                                        .padding(.leading, 6)
                                        .accessibilityHidden(true)
                                }
                            }
                            .modifier(GroupSelectionTap(active: selectionMode) {
                                toggleSelection(row.messageId)
                            })
                            .contextMenu {
                                // v7：群聊与单聊**同一套长按动作**（复制 / 删除 / 引用 / 多选）。
                                // v6 群里只有"多选" —— 于是"复制一句话"在群里做不到，
                                // 用户得先多选再删，或者退出去找别的办法。
                                if !row.content.isEmpty, row.type.uppercased() == "TEXT" {
                                    Button {
                                        UIPasteboard.general.string = row.content
                                    } label: {
                                        Label("复制", systemImage: "doc.on.doc")
                                    }
                                }
                                Button {
                                    quote(row)
                                } label: {
                                    Label("引用", systemImage: "quote.opening")
                                }
                                .disabled(pendingTurn != nil)
                                // 「重新生成」：只给**最后一条**成员回复 ——
                                // 与单聊同一口径（重生成更早的回复会打乱群里的发言顺序）。
                                if let last = lastRegenerableRow, last.messageId == row.messageId {
                                    Button {
                                        regenerate(row)
                                    } label: {
                                        Label("重新生成", systemImage: "arrow.clockwise")
                                    }
                                    .disabled(running || pendingTurn != nil)
                                }
                                Button(role: .destructive) {
                                    deleteTarget = row
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                if !selectionMode {
                                    Button {
                                        beginSelection(selecting: row.messageId)
                                    } label: {
                                        Label("多选", systemImage: "checkmark.circle")
                                    }
                                    .disabled(running || pendingTurn != nil)
                                }
                            }
                            .id(row.messageId)
                    }

                    if running {
                        HStack(spacing: 6) {
                            ProgressView()
                            Text("正在回应…")
                                .font(.caption)
                                .foregroundStyle(c.textTertiary)
                        }
                        .padding(.horizontal, 16)
                    }

                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.vertical, 12)
            }
            .onChange(of: history.count) { _, _ in
                // ⚠️ 第 286 轮（D11）：从全局搜索进来时，落点不是群底部，
                // 是**命中的那一条** —— 搜到的那句话往往就是用户想要的上下文。
                //
                // 但群历史只载最近 200 条（`GroupChatView.reload`）：命中更早的行
                // 根本没在内存里，`scrollTo` 会静默无效。那种情况如实说，
                // 不能假装定位成功把人扔到群底部 —— 和单聊的 `ChatView` 同一口径。
                if !didInitialScroll {
                    didInitialScroll = true
                    if let target = focusMessageId,
                       history.contains(where: { $0.messageId == target }) {
                        // 不加动画：这是"落位"，不是"滚动"。
                        proxy.scrollTo(target, anchor: .center)
                        highlight(target)
                    } else {
                        if focusMessageId != nil {
                            focusNotice = "这条消息在更早的记录里，已停在最新位置。"
                        }
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                    return
                }
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: running) { _, _ in
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .overlay(alignment: .bottom) {
                // v7：**没有会自动消失的浮层提示** —— 定位说明改成内联行 + 显式关闭
                // （与单聊同一套，见 HIG accessibility Q1）。
                if let focusNotice {
                    YNInlineNotice(text: focusNotice,
                                   kind: .info,
                                   onDismiss: { self.focusNotice = nil })
                        .padding(.horizontal, YNTheme.Space.lg)
                        .padding(.bottom, 10)
                }
            }
        }
    }

    /// 一条群消息。**必须能一眼看出是谁说的** —— 群里只有气泡分不清人。
    ///
    /// 第 278 轮加了头像：原先只有一行小灰字名字，两三个角色连起来说话时
    /// 眼睛要一行行读名字才追得上谁在说。头像在左侧形成一条竖列，
    /// 连续同一个人发言时视觉上自然连成一段。
    private func messageRow(_ row: MessageRepository.HistoryRow,
                            _ c: YNTheme.Palette) -> some View {
        let isUser = row.isFromUser
        return HStack(alignment: .top, spacing: 8) {
            if isUser {
                Spacer(minLength: 44)
                bubble(row, isUser: true, c: c)
            } else {
                // 头像顶部对齐名字行（+2 让圆心落在名字中间而不是基线）。
                CompanionAvatar(avatarURL: senderCompanion(row.senderId)?.avatarUrl,
                                // 角色已被删掉时空白比假首字好：
                                // 传「成员」会让头像里出现一个"成"，看着像真有这人。
                                name: senderCompanion(row.senderId)?.name ?? "",
                                size: YNTheme.Size.avatarCompact)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name(for: row))
                        .font(.caption2)
                        .foregroundStyle(c.textTertiary)
                    bubble(row, isUser: false, c: c)
                }
                Spacer(minLength: 44)
            }
        }
        .padding(.leading, selectionMode ? 30 : 16)
        .padding(.trailing, 16)
    }

    /// 一个气泡。形态判定在 `GroupBubble.classify`（纯函数），这里只管画。
    ///
    /// 表情与图片**不套气泡底色**：它们是"东西"而不是"话"，
    /// 框在气泡里会显得像一段待读的文字。与单聊的处理一致。
    ///
    /// ## v7：几何与配色改用共用的 `ChatBubbleStyle`
    ///
    /// v6 群聊的气泡写死圆角 18、内边距 14×10、宽度 72%，
    /// 而单聊走 `ChatAppearance`（可调圆角 / 内边距 / 宽度）——
    /// 于是用户在「气泡外观」里调了圆角，**群里不变**，
    /// 而且同一个 App 里两种气泡形状不同、并排看得出是两套设计。
    /// 现在两边共用一份形状与配色，设置对两者同时生效。
    @ViewBuilder
    private func bubble(_ row: MessageRepository.HistoryRow,
                        isUser: Bool,
                        c: YNTheme.Palette) -> some View {
        let style = ChatBubbleStyle(appearance: appearance,
                                    isUser: isUser,
                                    isLastOfGroup: isLastOfGroup(row),
                                    pageBackground: YNTheme.pageBackgroundColor)
        switch GroupBubble.classify(row) {
        case .text(let text):
            Text(text)
                .font(.body)
                .foregroundStyle(style.textColor)
                .lineSpacing(2)
                .padding(style.contentPadding(hasVisualContent: false))
                .background(style.fill, in: style.shape)
                .frame(maxWidth: style.maxWidth(screenWidth: UIScreen.main.bounds.width),
                       alignment: isUser ? .trailing : .leading)

        case .sticker(let entryId):
            GroupStickerBubble(entryId: entryId,
                               database: environment.database,
                               colors: c,
                               isUser: isUser)

        case .image(let link, let caption):
            GroupImageBubble(link: link,
                             caption: caption,
                             colors: c,
                             isUser: isUser) { data in
                viewingImage = ViewingImage(data: data)
            }

        case .audio(let link):
            GroupAudioBubble(messageId: row.messageId,
                             link: link,
                             colors: c,
                             isUser: isUser,
                             voicePlayer: voicePlayer)
        }
    }

    /// 这一条是不是同组里的最后一条（决定气泡要不要画"尾巴"）。
    ///
    /// ⚠️ 群聊的"同组"是**同一个发言人**的连续发言 ——
    /// 群里 A 说一句、B 说一句、A 再说一句，是三组不是一个组。
    /// 判断依据：下一条如果是同一个人（或没有下一条），就是这组的最后一条。
    private func isLastOfGroup(_ row: MessageRepository.HistoryRow) -> Bool {
        guard let index = history.firstIndex(where: { $0.messageId == row.messageId }) else {
            return true
        }
        let next = history.indices.contains(index + 1) ? history[index + 1] : nil
        return next?.senderId != row.senderId
    }

    /// 从**全部角色**里找发言人，不只当前成员。
    ///
    /// 被移出群的成员，他之前的发言还在历史里 —— 只查成员表的话
    /// 那些气泡会集体退回「成员」，看起来像数据丢了。
    private func senderCompanion(_ id: Int64) -> CompanionRepository.Companion? {
        guard id != 0 else { return nil }
        return allCompanions.first { $0.id == id }
    }

    /// 群消息的发言者名字。
    ///
    /// `senderId` 由 `ChatSession` 在落库时写入（发言成员 id）。
    /// 老数据 / 备份恢复来的行可能是 0，角色也可能已经被删 ——
    /// 那种情况退回「成员」而不是瞎猜一个，也不能显示空白
    /// （一条没有名字的气泡比"成员"更让人困惑）。
    private func name(for row: MessageRepository.HistoryRow) -> String {
        senderCompanion(row.senderId)?.name ?? "成员"
    }

    /// 把命中那条标 2 秒 —— 定位之后用户还得确认"是这一条"。
    /// 不做常驻标记：会和多选态、错误条抢同一块视觉语言。
    private func highlight(_ id: Int64) {
        withAnimation(.easeOut(duration: 0.18)) { highlightedMessageId = id }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard highlightedMessageId == id else { return }
            withAnimation(.easeIn(duration: 0.45)) { highlightedMessageId = nil }
        }
    }

    // MARK: - 输入栏

    private func composer(_ c: YNTheme.Palette) -> some View {
        VStack(spacing: 0) {
            // 写入确认卡摆在输入栏**上方**（与单聊 `ChatComposer` 同一位置）：
            // 它属于"这一轮还没结束"，不是一个可以忽略的提示。
            if let turn = pendingTurn {
                confirmationCard(turn, c)
            }
            // v7：结果提示一律是**内联行 + 显式关闭**，不再是一行自动消失的小字。
            if let notice {
                YNInlineNotice(text: notice,
                               kind: .info,
                               onDismiss: { self.notice = nil })
                    .padding(.horizontal, YNTheme.Space.lg)
                    .padding(.top, YNTheme.Space.sm)
            }
            if voiceMode {
                // 群内语音消息（B）：复用 `VoiceRecordBar` + `VoiceRecorder`。
                // 与单聊「语音对话」（转文字后朗读）不同 —— 这里录的是一段
                // 真正落盘、可回放的 AUDIO 消息，群成员都看得见、点得响。
                HStack(spacing: 4) {
                    VoiceRecordBar(
                        colors: c,
                        recorder: recorder,
                        onFinish: { url, _ in
                            voiceMode = false
                            sendAudio(url)
                        },
                        onCancel: { voiceMode = false }
                    )
                    Button {
                        voiceMode = false
                    } label: {
                        Image(systemName: "keyboard")
                            .font(.body)
                            .foregroundStyle(c.textSecondary)
                            .frame(width: 36, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("切换到键盘")
                }
                .padding(.trailing, YNTheme.Space.md)
            } else {
            // 输入栏照 Aru：**一条通栏胶囊**，里面依次是 `+`（附件入口）、
            // 占位文字、发送。原来是「两个图标 + 一个带底的输入框 + 发送」，
            // 视觉上是四个零件；Aru 是"一根条"，附件与发送都长在条里。
            //
            // 表情与图片收进 `+` 的菜单而不是各占一个常驻图标：
            // 它们是低频入口，而这条的宽度在窄屏上要留给文字。
            HStack(spacing: 6) {
                Menu {
                    Button {
                        showStickerPicker = true
                    } label: {
                        Label("表情", systemImage: "face.smiling")
                    }
                    Button {
                        showPhotoPicker = true
                    } label: {
                        Label("图片", systemImage: "photo.on.rectangle")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.body.weight(.medium))
                        .foregroundStyle(mediaEnabled ? c.textSecondary : c.textTertiary)
                        .frame(width: 32, height: 32)
                        // 命中区撑到 44pt：图标只有 32pt，透明区域不接收点击
                        // （SwiftUI 只把**绘制内容**当命中区）。
                        .frame(minWidth: YNTheme.Size.hitTarget,
                               minHeight: YNTheme.Size.hitTarget)
                        .contentShape(Circle())
                }
                .disabled(!mediaEnabled)
                .accessibilityLabel("附件")

                TextField("说点什么…", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.plain)
                    .padding(.vertical, 9)

                // 语音消息入口（B）：点一下切到「按住说话」录音条。
                Button {
                    voiceMode = true
                } label: {
                    Image(systemName: "mic")
                        .font(.body.weight(.medium))
                        .foregroundStyle(mediaEnabled ? c.textSecondary : c.textTertiary)
                        .frame(width: 32, height: 32)
                        .frame(minWidth: YNTheme.Size.hitTarget,
                               minHeight: YNTheme.Size.hitTarget)
                        .contentShape(Circle())
                }
                .disabled(!mediaEnabled)
                .accessibilityLabel("语音消息")

                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(canSend ? c.accent : c.textTertiary)
                }
                .disabled(!canSend)
                .accessibilityLabel("发送")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(c.surface, in: Capsule())
            .padding(.horizontal, YNTheme.Space.lg)
            .padding(.vertical, YNTheme.Space.sm)
            }
        }
        // v6：输入栏材质与单聊统一 —— `.bar` + 顶部 0.5pt 分隔线。
        // `.bar` 会随下方内容做模糊，并自动响应 Reduce Transparency；
        // 之前这里用的是 `.regularMaterial`（不带分隔线），两条聊天页输入栏长得不一样。
        .background {
            Rectangle()
                .fill(.bar)
                .ignoresSafeArea(edges: .bottom)
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(c.separator)
                .frame(height: YNTheme.Space.hairline)
        }
    }

    /// 群聊的写入确认卡（A）。
    ///
    /// 语义与单聊 `ChatComposer.confirmationCard` 完全一致：两个按钮不是
    /// "关掉弹窗"，而是**批准/拒绝后重跑同一个回合**（Rust 的审批是一次性授权）。
    /// 多出来的信息是**是哪位成员**要调工具 —— 群里可能有三个角色，
    /// 不说清楚是谁，用户没法判断该不该放行。
    /// 写入确认卡（与单聊共用 `ChatConfirmationCard`）。
    private func confirmationCard(_ turn: PendingTurn, _ c: YNTheme.Palette) -> some View {
        ChatConfirmationCard(
            title: "\(turn.member.name) 需要你确认",
            summary: turn.pending.summary,
            onReject: { resolvePendingTurn(turn, approve: false) },
            onApprove: { resolvePendingTurn(turn, approve: true) }
        )
        .padding(.horizontal, YNTheme.Space.lg)
        .padding(.top, YNTheme.Space.sm)
    }

    private var canSend: Bool {
        !running && pendingTurn == nil && !groupMissing
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 表情/相册能不能点。
    ///
    /// 与发送共用同一组前提，但**不要求草稿非空** —— 发表情和发图本来
    /// 就不需要先打字。`running` 期间禁用是同一个理由：这一轮还在轮转，
    /// 插进去的消息会在成员回复的中间出现，看起来像谁打断了谁。
    /// 有待确认时同样禁用：确认卡只属于当前这一轮，先处理完再说话。
    private var mediaEnabled: Bool {
        !running && pendingTurn == nil && !groupMissing
            && members.count >= GroupMembership.minimum
            && environment.database != nil
    }

    /// 群没了才用的底栏。**必须给出口**：这一页这时唯一能做的是回去。
    private func missingGroupBar(_ c: YNTheme.Palette) -> some View {
        VStack(spacing: 8) {
            Divider().opacity(0.4)
            Text("这个群已经不在了（可能被解散，或备份覆盖了数据库）。")
                .font(.footnote)
                .foregroundStyle(c.textSecondary)
                .multilineTextAlignment(.center)
            Button("返回群聊列表") { dismiss() }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(c.accent)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial)
    }

    // MARK: - 多选删除（B）

    /// 多选操作条：与单聊同一套 —— 多选是"整理模式"，替换输入栏而非叠加。
    /// 多选条（与单聊共用 `ChatSelectionBar`）。
    private func selectionBar(_ c: YNTheme.Palette) -> some View {
        ChatSelectionBar(
            selectedCount: selectedIds.count,
            onCancel: {
                selectionMode = false
                selectedIds = []
            },
            onDelete: { confirmBatchDelete = true }
        )
        .confirmationDialog(
            ChatBatchDeleteConfirm.title(count: selectedIds.count),
            isPresented: $confirmBatchDelete, titleVisibility: .visible) {
            Button("删除 \(selectedIds.count) 条", role: .destructive) {
                deleteSelectedMessages()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(ChatBatchDeleteConfirm.message())
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(c.separator)
                .frame(height: YNTheme.Space.hairline)
        }
    }

    private func beginSelection(selecting messageId: Int64? = nil) {
        guard !running, pendingTurn == nil else { return }
        selectionMode = true
        selectedIds = messageId.map { [$0] } ?? []
    }

    private func toggleSelection(_ messageId: Int64) {
        if selectedIds.contains(messageId) {
            selectedIds.remove(messageId)
        } else {
            selectedIds.insert(messageId)
        }
    }

    /// 删除选中的群消息：库行 + FTS（由 `MessageRepository.delete` 负责）+
    /// 同回合 REASONING + 附件文件。
    ///
    /// 附件文件必须跟着删：只删库行会留下永远不会被引用的孤儿文件，
    /// 与单聊 `ChatViewModel.deleteMessage` 同一口径。
    private func deleteSelectedMessages() {
        guard let repo = environment.messages else { return }
        let targets = history.filter { selectedIds.contains($0.messageId) }
        var deleted = 0
        for row in targets {
            if GroupMessageDeletion.delete(row: row, repository: repo) {
                deleted += 1
            }
        }
        // 正在播的语音可能就在被删的这批里：统一停掉，别对着已删文件继续播。
        voicePlayer.stop()
        if let highlightedMessageId, selectedIds.contains(highlightedMessageId) {
            self.highlightedMessageId = nil
        }
        selectionMode = false
        selectedIds = []
        reload()
        notice = deleted > 0 ? "已删除 \(deleted) 条" : "删除失败，请稍后重试"
    }

    // MARK: - 数据

    private func reload() {
        guard let database = environment.database else { return }
        let repository = ConversationRepository(database: database)
        // 气泡外观与单聊读同一份设置（`chat.appearance`）——
        // 用户在「气泡外观」里调一次，两边一起变。
        if let repo = environment.apiConfigs {
            appearance = ChatAppearance.load(from: repo)
        }

        // 群名与成员。
        //
        // `groupMissing` 只在这里判定：群 id 读不到就是它真的不在了。
        // 之前读失败什么都不改，界面会停在一个"看起来还活着"的旧状态上。
        if let groups = try? repository.groupRows(),
           let group = groups.first(where: { $0.groupId == groupId }) {
            groupName = group.name
            groupMissing = false
        } else {
            groupMissing = true
        }
        if groupMissing { abandonPendingTurn() }

        allCompanions = (try? environment.companions?.fetchAll()) ?? []
        let ids = (try? repository.groupMemberIds(groupId: groupId)) ?? []
        // 名册统一由 `GroupMembership` 翻 —— 找不到的角色会被丢掉，
        // 名字列表与发言顺序才不会出现"无名氏"。
        members = GroupMembership.members(from: ids, companions: allCompanions)

        history = (try? environment.messages?.history(
            conversationId: groupId, type: .group, limit: 200
        )) ?? []
    }

    // MARK: - 发送与轮转

    /// 把某条群消息**引用**进草稿（与单聊 `quoteIntoDraft` 同一口径）。
    ///
    /// 群里话题跳来跳去，"我在回哪一句"是真实需求 ——
    /// v6 群里没有引用，用户只能把那句话复制到输入框里手动加前缀。
    private func quote(_ row: MessageRepository.HistoryRow) {
        let lines = row.content
            .split(separator: "\n", omittingEmptySubsequences: true)
            .prefix(3)
            .map { "> " + $0 }
        guard !lines.isEmpty else { return }
        let quoted = lines.joined(separator: "\n") + "\n\n"
        draft = quoted + draft
    }

    /// 最后一条可以重新生成的成员回复。
    ///
    /// 必须是**成员**的消息（用户自己说的没有"回复"可重生成），
    /// 而且是最后一条 —— 重生成更早的回复会让群里的发言顺序错乱
    /// （后面的成员已经基于那条回复说过话了）。
    private var lastRegenerableRow: MessageRepository.HistoryRow? {
        history.last(where: { !$0.isFromUser })
    }

    /// 重新生成最后一条成员回复。
    ///
    /// ## 为什么不能照抄单聊的 `regenerateLastReply`
    ///
    /// 单聊是"删掉最后那条助手回复 → 重发它前面那条用户消息"。
    /// 群里不一样：那条回复是**某一个成员**说的，而这个成员是按
    /// `GroupChatOrchestrator.speakingOrder` 的轮转顺序排出来的 ——
    /// 把整个群重跑一遍会让所有成员再说一次，而他们其实已经说过了。
    ///
    /// 这里的口径是：**只让最后说话的那个成员重说一遍**。
    /// 删掉他那条回复 → 用同一个成员、同一个 session 重新发一次原话。
    private func regenerate(_ row: MessageRepository.HistoryRow) {
        guard !running, pendingTurn == nil, !groupMissing else { return }
        guard let repo = environment.messages else {
            notice = "群聊历史读不到（数据库未就绪），本次未重新生成"
            return
        }
        // 找到他前面最近的一条用户消息 —— 那才是他要回应的内容。
        guard let index = history.firstIndex(where: { $0.messageId == row.messageId }),
              let lastUser = history[..<index].last(where: { $0.isFromUser }),
              !lastUser.content.isEmpty
        else {
            notice = "找不到可以重新生成的那句话"
            return
        }
        // 找到说这句话的成员。
        guard let member = members.first(where: { $0.id == row.senderId }) else {
            notice = "这位成员已经不在群里，无法重新生成"
            return
        }
        // 删掉那条旧回复（连带附件与同回合的思考过程行）。
        // 删失败就别发 —— 否则旧回复还在，又会多一条。
        guard GroupMessageDeletion.delete(row: row, repository: repo) else {
            notice = "上一轮回复删除失败，请重试"
            return
        }
        reload()

        running = true
        notice = nil
        let text = lastUser.content
        Task {
            let session = GroupChatOrchestrator.makeMemberSession(
                groupId: groupId, speaker: member, repository: repo
            )
            await session.send(text, attachment: nil, in: environment,
                               insertUserMessage: false,
                               appendUserMessage: false)
            // 停在确认门：与 `speak` 同一套处理（保留 session 等用户决定）。
            if let pending = session.pendingConfirmation {
                if !isActive {
                    session.abandonConfirmation(in: environment)
                    running = false
                    return
                }
                pendingTurn = PendingTurn(member: member, session: session,
                                         pending: pending, remaining: [],
                                         text: text, attachment: nil,
                                         isRegenerate: true)
                running = false
                reload()
                return
            }
            if let error = session.lastError, !error.isEmpty {
                notice = "\(member.name)：\(error)"
            }
            running = false
            reload()
        }
    }

    /// 删除一条群消息（含附件与同回合的思考过程行）。
    private func deleteMessage(_ row: MessageRepository.HistoryRow) {
        guard let repo = environment.messages else { return }
        if GroupMessageDeletion.delete(row: row, repository: repo) {
            notice = "已删除这一条"
        } else {
            notice = "删除失败，请稍后重试"
        }
        reload()
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // 成员不足就别发：`speakingOrder` 拿 0 个人会连一轮回应都没有，
        // 用户看到"发出去了但没人理"，以为群坏了。这条底线与
        // `GroupMembership` 共用同一个数字。
        guard !text.isEmpty, !running, pendingTurn == nil, !groupMissing,
              members.count >= GroupMembership.minimum,
              environment.database != nil else { return }

        draft = ""
        running = true
        notice = nil

        Task {
            // 1) 用户消息先落库 + 显示（不管后面谁回，这句都在）
            do {
                try environment.messages?.insert(
                    conversationId: groupId,
                    conversationType: .group,
                    isFromUser: true,
                    senderId: 0,
                    type: "TEXT",
                    content: text,
                    searchContent: text
                )
            } catch {
                notice = "写入失败：\(error.localizedDescription)"
                running = false
                return
            }
            reload()

            // 2) 依次让每个成员回应
            await speakAll(text: text, attachment: nil)
            running = false
        }
    }

    /// 发一张表情。
    ///
    /// **复用 `ChatSession.sendSticker`** 而不是在群里另写一遍：
    /// 它做两件这里也要做的事 —— 累加 `sticker_entries.userUsageCount`
    /// （"最近用过"排序靠它）、按协议把 `[id]` 落进 `messages`。
    /// 抄一份的后果是群里发的表情不进使用计数，表情库里"常用"永远是空的。
    ///
    /// `speakerId: 0` 是刻意传的：用户自己发的消息 `senderId` 记 0
    /// （与文本消息一致）。不传的话 `personaId` 会回落到 `companionId`（群 id），
    /// 于是同一条用户消息在库里有两种 senderId —— 现在不影响渲染，
    /// 但下一个按 senderId 统计"谁在群里说话多"的人会被坑。
    private func sendSticker(_ entry: StickerLibraryRepository.Entry) {
        guard mediaEnabled, environment.database != nil else { return }
        let session = ChatSession(companionId: groupId,
                                  conversationType: .group,
                                  speakerId: 0)
        session.sendSticker(entryId: entry.id, in: environment)
        // 失败要说话：`sendSticker` 只把原因写进 `lastError`，
        // 这份 session 用完就丢，不在这里接手就永远没人看见。
        notice = session.lastError
        reload()
    }

    /// 发一张图片。
    ///
    /// 与单聊的差别只有一处：单聊让 `ChatSession.send` 顺手落库，
    /// 群里不行 —— 那条路径会把用户消息的 `senderId` 记成**发言成员**的 id。
    /// 所以这里自己落库（`senderId: 0`、type `IMAGE`、`linkString` 是文件名），
    /// 再让每个成员"看这张图"。
    ///
    /// `appendUserMessage: false` 不能省：附件落盘挂在两个 append 标志上，
    /// 留着它会**每个成员各存一份同样的图**，三份里只有一份被引用。
    private func sendImage(_ data: Data) {
        guard mediaEnabled, environment.database != nil else { return }
        guard let attachment = MessageAttachment.fromImageData(data) else {
            notice = "这张图格式不支持"
            return
        }
        guard let saved = AttachmentStore.save(attachment) else {
            notice = "图片保存失败，换一张试试"
            return
        }

        running = true
        notice = nil
        Task {
            do {
                try environment.messages?.insert(
                    conversationId: groupId,
                    conversationType: .group,
                    isFromUser: true,
                    senderId: 0,
                    type: MessageProtocol.imageType,
                    // 正文留空：群聊输入栏没有"配文"这一步，
                    // 而空正文在 `GroupBubble.classify` 里会被补成 `[图片]`。
                    content: "",
                    // 与单聊一致：`[图片]` / 空串不进 FTS —— 搜不到任何有意义的东西。
                    searchContent: "",
                    attachmentFileName: saved.fileName
                )
            } catch {
                notice = "写入失败：\(error.localizedDescription)"
                running = false
                return
            }
            reload()

            await speakAll(text: "", attachment: attachment)
            running = false
        }
    }

    /// 发一段群内语音消息（B）。
    ///
    /// 与发图同一套落盘/落库规则：`AttachmentStore.save` 写进 attachments，
    /// 消息 `type` 记 `AUDIO`、`linkString` 记文件名、正文留空
    /// （列表预览靠 `MessageProtocol.previewText` 显示 `[语音]`）。
    ///
    /// **不触发成员轮转**：引擎没有 ASR，模型"听不见"这段音频；
    /// 硬触发只会让成员对一条空消息作答。与表情一样，语音本身就是一次表达。
    private func sendAudio(_ url: URL) {
        // 录音器还指着临时文件：读完后清掉临时文件并把状态复位到 idle。
        defer { recorder.cancel() }
        guard mediaEnabled, environment.database != nil else { return }
        guard let attachment = MessageAttachment.fromAudioURL(url) else {
            notice = "录音读取失败，请重试"
            return
        }
        guard let saved = AttachmentStore.save(attachment) else {
            notice = "语音保存失败，请重试"
            return
        }

        running = true
        notice = nil
        Task {
            do {
                try environment.messages?.insert(
                    conversationId: groupId,
                    conversationType: .group,
                    isFromUser: true,
                    senderId: 0,
                    type: MessageProtocol.audioType,
                    content: "",
                    // 与图片一致：`[语音]` / 空串不进 FTS —— 搜不到有意义的东西。
                    searchContent: "",
                    attachmentFileName: saved.fileName
                )
            } catch {
                notice = "写入失败：\(error.localizedDescription)"
                running = false
                return
            }
            reload()
            running = false
        }
    }

    /// 依次让群成员回应。
    ///
    /// 串行是硬要求（见类型注释）。`insertUserMessage: false` ——
    /// 用户那条已经落库了，每个成员再插一次会变成 N 条重复。
    ///
    /// 遇到需要确认的工具调用时**不放弃、不跳过**：挂起 `pendingTurn`
    /// 等用户在输入栏上方的确认卡里批准/拒绝，处理完再接着跑剩余成员。
    private func speakAll(text: String, attachment: MessageAttachment?) async {
        // 名册**不再**手算往下传：改由 `ChatSession` 装配请求时按
        // `conversationType == .group` 查库现编（见 `groupNameMapJson`）。
        // 在这儿算一份传下去的话，加人/移人之后它就成了旧名单，
        // 而页面不会报错、只会越聊越偏。
        let order = GroupChatOrchestrator.speakingOrder(members, turnIndex: turnIndex)

        guard let messageRepo = environment.messages else {
            notice = "群聊历史读不到（数据库未就绪），本次未生成回复"
            return
        }
        let failure = await speak(remaining: order, text: text, attachment: attachment,
                                  firstFailure: nil, messageRepo: messageRepo)
        if let failure { notice = failure }
    }

    /// 依次跑完 `remaining` 里的成员，返回第一个失败说明（无则 nil）。
    ///
    /// - 某个成员停在确认门：挂起 `pendingTurn` 并立刻返回（**不递增 turnIndex**，
    ///   这一轮还没结束，用户处理完会接着跑）；
    /// - 全部跑完：递增 `turnIndex`，这一轮才算结束。
    private func speak(remaining: [GroupChatOrchestrator.Member],
                       text: String,
                       attachment: MessageAttachment?,
                       firstFailure initial: String?,
                       messageRepo: MessageRepository) async -> String? {
        var queue = remaining
        var firstFailure = initial

        while !queue.isEmpty {
            let member = queue.removeFirst()
            // ⚠️ 三个 id 各司其职，不能混：
            //   companionId = 群 id（消息落进群会话）
            //   speakerId   = 当前成员（引擎按它加载人设）
            // 混用会让群消息写进某个人的私聊，或所有成员同一口吻。
            //
            // ⚠️ 每位成员每轮都是新会话，必须先灌入群历史：
            // 否则模型收到的 history_json 是空的（连用户这句话都送不到）。
            let session = GroupChatOrchestrator.makeMemberSession(
                groupId: groupId, speaker: member, repository: messageRepo
            )
            await session.send(text, attachment: attachment, in: environment,
                               insertUserMessage: false,
                               appendUserMessage: false)
            if let pending = session.pendingConfirmation {
                // 页面已经离开了：没有确认界面就不能放行，按 fail-closed 拒绝。
                if !isActive {
                    session.abandonConfirmation(in: environment)
                    break
                }
                // 停在确认门：保留这份 session（里面有 lastTurnRequest），
                // 连同剩余成员与原始输入一起挂起，等确认卡处理。
                notice = firstFailure
                pendingTurn = PendingTurn(member: member, session: session,
                                          pending: pending, remaining: queue,
                                          text: text, attachment: attachment)
                reload()
                return firstFailure
            }
            if firstFailure == nil, let failure = session.lastError, !failure.isEmpty {
                firstFailure = "\(member.name)：\(failure)"
            }
            reload()
        }

        turnIndex += 1
        return firstFailure
    }

    /// 用户批准 / 拒绝了一次群聊写入确认。
    ///
    /// 先把确认卡收起（避免重复点击），重跑同一成员回合；若模型又触发
    /// 需要确认的工具调用，就把新卡重新挂上，同一轮继续暂停。
    /// 否则继续跑这一轮剩下的成员。
    private func resolvePendingTurn(_ turn: PendingTurn, approve: Bool) {
        guard pendingTurn != nil, !running else { return }
        guard environment.runtime != nil else {
            // 没有运行时就没法重跑这一回合：按 fail-closed 放弃并如实说明。
            turn.session.abandonConfirmation(in: environment)
            pendingTurn = nil
            notice = "Agent 未就绪，已放弃这次工具调用"
            return
        }
        pendingTurn = nil
        running = true
        notice = nil

        Task {
            await turn.session.resolveConfirmation(approve: approve, in: environment)

            // 重跑期间用户离开了页面：新的待确认也不能悬着。
            guard isActive else {
                turn.session.abandonConfirmation(in: environment)
                running = false
                return
            }

            // 重跑后又停在确认门：换上新卡，同一成员回合继续等待。
            if let next = turn.session.pendingConfirmation {
                pendingTurn = PendingTurn(member: turn.member, session: turn.session,
                                          pending: next, remaining: turn.remaining,
                                          text: turn.text, attachment: turn.attachment)
                running = false
                reload()
                return
            }

            var firstFailure: String?
            if let failure = turn.session.lastError, !failure.isEmpty {
                firstFailure = "\(turn.member.name)：\(failure)"
            }
            reload()

            // 重新生成：**没有后续成员要跑**（就那一个人重说），
            // 而且轮转起点**不能动** —— 用户没发新消息。
            if turn.isRegenerate {
                if let firstFailure { notice = firstFailure }
                running = false
                reload()
                return
            }

            guard let messageRepo = environment.messages else {
                notice = "群聊历史读不到（数据库未就绪），本次未生成回复"
                running = false
                turnIndex += 1
                return
            }
            let failure = await speak(remaining: turn.remaining, text: turn.text,
                                      attachment: turn.attachment,
                                      firstFailure: firstFailure,
                                      messageRepo: messageRepo)
            if let failure { notice = failure }
            running = false
        }
    }
}

/// 多选态下点整行切换选中；普通态不拦截任何点击（图片气泡自己的点击仍生效）。
private struct GroupSelectionTap: ViewModifier {
    let active: Bool
    let onTap: () -> Void

    func body(content: Content) -> some View {
        if active {
            content.contentShape(Rectangle()).onTapGesture(perform: onTap)
        } else {
            content
        }
    }
}
