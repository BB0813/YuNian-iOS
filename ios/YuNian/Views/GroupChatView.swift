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
            if groupMissing {
                missingGroupBar(c)
            } else {
                composer(c)
            }
        }
        .background(YNCanvas())
        // 顶栏照 Aru 聊天页的解剖：**主标题 + 一行副标题**（单聊同一套），
        // 右上只有一个 `…` 菜单，不再把「群设置」摆成一个常驻图标 ——
        // 低频入口藏在菜单里，聊天页顶栏留给"这一群是谁"。
        .navigationBarTitleDisplayMode(.inline)
        // 第 284 轮：进群聊也收起底栏 —— 单聊页（ChatView）早就这么做了，
        // 群聊页漏了。浮动底栏叠在输入栏下面，既白占 80pt，
        // 又让"现在在哪一层"变得含糊。
        .toolbar(.hidden, for: .tabBar)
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
        .onAppear(perform: reload)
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
                        YNEmptyState(
                            icon: "person.3",
                            title: "群里有 \(members.count) 位",
                            message: members.map(\.name).joined(separator: "、")
                        )
                        .padding(.top, 48)
                    }

                    ForEach(history, id: \.messageId) { row in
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
                if let focusNotice {
                    // v6：与单聊同一份提示条（原来这里是自绘胶囊）
                    YNToast(text: focusNotice)
                        .padding(.bottom, 10)
                        .transition(.opacity)
                        .id(focusNotice)
                        .task(id: focusNotice) {
                            try? await Task.sleep(nanoseconds: 3_500_000_000)
                            guard self.focusNotice == focusNotice else { return }
                            withAnimation(.easeIn(duration: 0.3)) {
                                self.focusNotice = nil
                            }
                        }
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
                                size: 28)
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
        .padding(.horizontal, 16)
    }

    /// 一个气泡。形态判定在 `GroupBubble.classify`（纯函数），这里只管画。
    ///
    /// 表情与图片**不套气泡底色**：它们是"东西"而不是"话"，
    /// 框在气泡里会显得像一段待读的文字。与单聊的处理一致。
    @ViewBuilder
    private func bubble(_ row: MessageRepository.HistoryRow,
                        isUser: Bool,
                        c: YNTheme.Palette) -> some View {
        switch GroupBubble.classify(row) {
        case .text(let text):
            Text(text)
                .font(.body)
                .foregroundStyle(isUser ? c.onAccent : c.textPrimary)
                .lineSpacing(2)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                // v6：圆角与单聊同一个 token（原来群里是 16、单聊是 18，
                // 同一个 App 的两种气泡形状）。
                .background(isUser ? c.userBubble : c.surface,
                            in: RoundedRectangle(cornerRadius: YNTheme.Radius.bubble,
                                                 style: .continuous))
                .ynElevation(isUser ? YNTheme.Elevation.card : YNTheme.Elevation.bubble)
                .frame(maxWidth: UIScreen.main.bounds.width * 0.72,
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
        }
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
            if let notice {
                Text(notice)
                    .font(.caption2)
                    .foregroundStyle(c.textTertiary)
                    .padding(.top, 6)
            }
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
                        .contentShape(Circle())
                }
                .disabled(!mediaEnabled)
                .accessibilityLabel("附件")

                TextField("说点什么…", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.plain)
                    .padding(.vertical, 9)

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

    private var canSend: Bool {
        !running && !groupMissing
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 表情/相册能不能点。
    ///
    /// 与发送共用同一组前提，但**不要求草稿非空** —— 发表情和发图本来
    /// 就不需要先打字。`running` 期间禁用是同一个理由：这一轮还在轮转，
    /// 插进去的消息会在成员回复的中间出现，看起来像谁打断了谁。
    private var mediaEnabled: Bool {
        !running && !groupMissing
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

    // MARK: - 数据

    private func reload() {
        guard let database = environment.database else { return }
        let repository = ConversationRepository(database: database)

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

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // 成员不足就别发：`speakingOrder` 拿 0 个人会连一轮回应都没有，
        // 用户看到"发出去了但没人理"，以为群坏了。这条底线与
        // `GroupMembership` 共用同一个数字。
        guard !text.isEmpty, !running, !groupMissing,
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

    /// 依次让群成员回应。
    ///
    /// 串行是硬要求（见类型注释）。`insertUserMessage: false` ——
    /// 用户那条已经落库了，每个成员再插一次会变成 N 条重复。
    private func speakAll(text: String, attachment: MessageAttachment?) async {
        // 名册**不再**手算往下传：改由 `ChatSession` 装配请求时按
        // `conversationType == .group` 查库现编（见 `groupNameMapJson`）。
        // 在这儿算一份传下去的话，加人/移人之后它就成了旧名单，
        // 而页面不会报错、只会越聊越偏。
        let order = GroupChatOrchestrator.speakingOrder(members, turnIndex: turnIndex)

        // 第一个失败原因（"谁 + 为什么"）。
        //
        // 群聊最难受的失败形态是「发出去了，没人理」—— 屏幕上一切正常，
        // 用户只能猜是自己说错话还是 App 坏了。成员回合失败时
        // `ChatSession` 只把原因写在自己的 `lastError` 上，而这份 session
        // 用完就丢，不在这里接一手就永远没人看得见。
        // 只报第一个：三个成员同时失败（比如没配 API）报三遍是噪音。
        var firstFailure: String?
        guard let messageRepo = environment.messages else {
            notice = "群聊历史读不到（数据库未就绪），本次未生成回复"
            return
        }

        for member in order {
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
                // 群聊没有写入确认卡（单聊的确认卡在 ChatComposer 里）：
                // 不能放行，也不能静默把这份 session 丢掉 —— 那样模型那一轮永远停在
                // confirm_pending，用户只看到"没人理"。登记拒绝并如实说明。
                session.abandonConfirmation(in: environment)
                if firstFailure == nil {
                    firstFailure = "\(member.name)：想调用工具「\(pending.toolName)」需要确认，群聊暂不支持确认，已跳过这一步"
                }
                reload()
                break
            }
            if firstFailure == nil, let failure = session.lastError, !failure.isEmpty {
                firstFailure = "\(member.name)：\(failure)"
            }
            reload()
        }

        if let firstFailure { notice = firstFailure }
        turnIndex += 1
    }
}
