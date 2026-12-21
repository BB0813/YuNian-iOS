import SwiftUI

/// 群聊列表 + 建群（第 276 轮）。
///
/// # 为什么单独一页而不是塞进会话列表
///
/// 会话列表的行结构是「一个角色 → 一条会话」，群聊的数据形态不同
/// （一个群 → 多个成员 → 一条共享会话）。混在一起列表逻辑会打结：
/// 未读数、置顶、免打扰都要分两套语义。
///
/// Aru 也是分开的：`polaris.group` 是独立模块，走廊里「群聊」是一个单独入口。
///
/// # 入口
///
/// 抽屉「走廊」里加一项「群聊」——与 Aru 的走廊结构一致。
struct GroupListView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var groups: [ConversationRepository.GroupRow] = []
    /// 每个群最近说了什么（最后一条 + 条数）。
    ///
    /// 第 281 轮：行改成与会话列表一致的两层层级（上排 群名 + 时间、
    /// 下排 预览 + 成员数）。`groupRows()` 只给静态资料，预览要单独查。
    @State private var summaries: [Int64: ConversationRepository.GroupSummary] = [:]
    @State private var companions: [CompanionRepository.Companion] = []
    @State private var showCreator = false
    @State private var notice: String?
    @State private var deleteTarget: ConversationRepository.GroupRow?

    var body: some View {
        let c = YNTheme.palette(scheme)
        return List {
            // 第 284 轮：kicker 统一成"予念"（另外两页都是品牌名，
            // 只有这里写的是分类名），计数从"没人知道在数什么"的空处
            // 移到副标题。
            YNPageHeaderRow(kicker: "予念",
                         title: "群聊",
                         subtitle: groups.isEmpty ? "还没有群" : "\(groups.count) 个群")

            if groups.isEmpty {
                Section {
                    Button {
                        showCreator = true
                    } label: {
                        Label("建一个群", systemImage: "person.3")
                    }
                    .disabled(companions.count < GroupMembership.minimum)
                } footer: {
                    Text(companions.count < GroupMembership.minimum
                         ? "群聊至少需要 \(GroupMembership.minimum) 位角色。先去通讯录建几位。"
                         : "群聊里每个角色会依次回应，彼此能看见对方的发言。")
                }
            } else {
                Section {
                    ForEach(groups) { group in
                        NavigationLink {
                            GroupChatView(groupId: group.groupId)
                        } label: {
                            groupRow(group, c)
                        }
                        .listRowBackground(Color.clear)
                        .alignmentGuide(.listRowSeparatorLeading) { _ in
                            YNTheme.Space.lg + 44 + YNTheme.Space.md
                        }
                        .listRowInsets(EdgeInsets(top: YNTheme.Space.sm,
                                                  leading: YNTheme.Space.lg,
                                                  bottom: YNTheme.Space.sm,
                                                  trailing: YNTheme.Space.lg))
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                deleteTarget = group
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }

            YNNoticeSection(text: notice)
        }
        .ynPage(anchor: "群聊")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showCreator = true
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(companions.count < GroupMembership.minimum)
                .accessibilityLabel("建群")
            }
        }
        .sheet(isPresented: $showCreator) {
            NavigationStack {
                GroupCreatorView(companions: companions) {
                    reload()
                }
                .environmentObject(environment)
            }
        }
        .confirmationDialog("删除「\(deleteTarget?.name ?? "")」？",
                            isPresented: Binding(get: { deleteTarget != nil },
                                                 set: { if !$0 { deleteTarget = nil } }),
                            titleVisibility: .visible) {
            Button("删除群聊与全部消息", role: .destructive) {
                if let target = deleteTarget { deleteGroup(target) }
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("群和里面的消息都会消失，成员角色本身不受影响。")
        }
        .onAppear(perform: reload)
    }

    // MARK: - 行

    /// 群行：照 Aru / 会话列表的**两层层级** —— 上排「群名 + 时间」、
    /// 下排「预览 + 成员数」。头像保留（那是身份，不是层级）。
    ///
    /// 下排右侧放的是**成员数**而不是消息条数：群的身份是"几个人"，
    /// 会话列表那种"共 N 条"在群里会被成员数挤掉，两边都写反而都读不清。
    private func groupRow(_ group: ConversationRepository.GroupRow,
                          _ c: YNTheme.Palette) -> some View {
        let summary = summaries[group.groupId]
        return HStack(alignment: .top, spacing: YNTheme.Space.md) {
            // 群头像：与角色头像同一套渲染（首字兜底）。
            YNAvatarHalo(avatarURL: group.avatarUrl, name: group.name, size: 44)

            VStack(alignment: .leading, spacing: 4) {
                // ── 上排：群名 ······ 时间 ──
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(group.name)
                        .font(.body)
                        .foregroundStyle(c.textPrimary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    if let timestamp = summary?.lastMessageAt {
                        Text(ListTimeFormat.string(milliseconds: timestamp))
                            .font(.caption)
                            .foregroundStyle(c.textTertiary)
                            .monospacedDigit()
                            // 时间不能被群名挤没：让群名先截断
                            .layoutPriority(1)
                    }
                }

                // ── 下排：预览 ······ 成员数 ──
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(previewLine(group, summary))
                        .font(.subheadline)
                        .foregroundStyle(c.textSecondary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Text(group.memberLine)
                        .font(.caption2)
                        .foregroundStyle(c.textTertiary)
                        .monospacedDigit()
                        .layoutPriority(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(group.name)，\(group.memberLine)，\(previewLine(group, summary))")
    }

    /// 预览前面带"谁说的"—— 群里不写名字就分不出这句是谁的。
    private func previewLine(_ group: ConversationRepository.GroupRow,
                             _ summary: ConversationRepository.GroupSummary?) -> String {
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

    // MARK: - 动作

    private func reload() {
        companions = (try? environment.companions?.fetchAll()) ?? []
        guard let database = environment.database else {
            // 数据库没就绪时 `groups` 保持原值 —— 不要清空。
            // 清空会让已经存在的群"消失"，看起来像数据丢了。
            notice = "数据库还没准备好"
            return
        }
        do {
            let repository = ConversationRepository(database: database)
            groups = try repository.groupRows()
            // 摘要读失败不影响列表本身：群还在，只是这一行暂时没有预览。
            summaries = (try? repository.groupSummaries()) ?? [:]
        } catch {
            notice = "读取群聊失败：\(error.localizedDescription)"
        }
    }

    private func createGroup(name: String, ids: [Int64]) {
        // ⚠️ 不能 `guard ... else { return }` —— 那样失败是**静默**的：
        // 界面停在原地，用户以为按钮没响应，实际上数据库还没就绪。
        // 真机上就撞过一次「点了创建什么也没发生」。
        guard let database = environment.database else {
            notice = "数据库还没准备好，请稍后再试"
            return
        }
        do {
            let groupId = try ConversationRepository(database: database)
                .createGroup(name: name, companionIds: ids)
            // 复核：写完后**真的读一遍**。
            //
            // 不读的话，"写成功但读不到"这种状态会一直藏着 ——
            // 真机上出现过：界面显示创建成功，重开 App 群没了。
            let saved = try ConversationRepository(database: database).groupRows()
            guard saved.contains(where: { $0.groupId == groupId }) else {
                notice = "创建后没读到这个群（可能被其它操作回滚了），请重试"
                return
            }
            showCreator = false
            reload()
            notice = "已创建「\(saved.first { $0.groupId == groupId }?.name ?? name)」，进去说第一句吧"
        } catch {
            notice = "创建失败：\(error.localizedDescription)"
        }
    }

    private func deleteGroup(_ group: ConversationRepository.GroupRow) {
        guard let database = environment.database else {
            notice = "数据库还没准备好，请稍后再试"
            return
        }
        let repository = ConversationRepository(database: database)
        do {
            // 连消息一起删 —— `messages` 对 `chat_groups` 没有外键，
            // 不清的话会留下一堆没人认领的群消息，永远删不掉。
            _ = try repository.deleteGroup(groupId: group.groupId,
                                           messages: environment.messages)
            deleteTarget = nil
            reload()
        } catch {
            notice = "删除失败：\(error.localizedDescription)"
        }
    }
}

/// 建群：选名字 + 勾成员。
struct GroupCreatorView: View {

    let companions: [CompanionRepository.Companion]
    /// 创建成功后的回调（父视图重新读列表）。
    var onCreated: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var selected: Set<Int64> = []
    @State private var errorText: String?

    var body: some View {
        let c = YNTheme.palette(scheme)
        return List {
            Section {
                TextField("群名（可留空）", text: $name)
            } footer: {
                Text("留空会自动叫「未命名群聊」。")
            }

            // ⚠️ 第 280 轮修：这里原来用 `List(selection:)` 的原生多选，
            // 而它在**非编辑模式**下只有单选语义 —— 点第二行替换第一行，
            // `Set` 永远只有 1 个，于是「已选 1」、`创建` 恒灰、**建不了群**。
            // 现在改成自己维护 `Set` + 逐行点击（见 `GroupMemberSelectRow`）。
            Section {
                ForEach(companions) { companion in
                    GroupMemberSelectRow(
                        companion: companion,
                        isSelected: selected.contains(companion.id),
                        onToggle: { toggle(companion.id) }
                    )
                }
            } header: {
                HStack {
                    Text("成员")
                    Spacer()
                    Text("已选 \(selected.count)")
                        .font(.caption)
                        .foregroundStyle(c.textSecondary)
                }
            } footer: {
                Text("至少选 \(GroupMembership.minimum) 位。发言顺序每轮会轮转 —— 不是固定谁先开口。")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(YNCanvas())
        .navigationTitle("建群")
        .navigationBarTitleDisplayMode(.inline)
        .tint(c.accent)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("创建") { create() }
                    .disabled(selected.count < GroupMembership.minimum)
            }
        }
    }

    /// 切换选中。**只在这里改 `Set`** —— 建群与加成员共用同一套语义。
    private func toggle(_ id: Int64) {
        if selected.contains(id) {
            selected.remove(id)
        } else {
            selected.insert(id)
        }
    }

    /// 在 sheet **内部**落库。
    ///
    /// ⚠️ 之前是 `onConfirm` 闭包回调父视图去写 —— 结果点「创建」什么也没发生：
    /// sheet 里的 toolbar 按钮触发的闭包不总能可靠跨层执行。
    /// 写在自己这一层就没有跨层问题，父视图只负责在 `onCreated` 里重读列表。
    private func create() {
        guard let database = environment.database else {
            errorText = "数据库还没准备好，请稍后再试"
            return
        }
        // 按 companions 的顺序（不是 Set 的顺序）——
        // Set 的顺序不稳定，那会让"谁先发言"每次都不一样。
        let ids = companions.map(\.id).filter { selected.contains($0) }
        guard ids.count >= GroupMembership.minimum else {
            errorText = "至少选 \(GroupMembership.minimum) 位角色"
            return
        }
        do {
            let repository = ConversationRepository(database: database)
            let groupId = try repository.createGroup(name: name, companionIds: ids)
            // 写后复核：真读一遍，确认它在那儿。
            let saved = try repository.groupRows()
            guard saved.contains(where: { $0.groupId == groupId }) else {
                errorText = "创建后没读到这个群，请重试"
                return
            }
            onCreated()
            dismiss()
        } catch {
            errorText = "创建失败：\(error.localizedDescription)"
        }
    }
}
