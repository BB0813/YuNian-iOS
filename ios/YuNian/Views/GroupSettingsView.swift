import SwiftUI

/// 群设置（第 278 轮）：群名 + 成员。
///
/// # 为什么单独一页而不是在群聊页顶部开个小面板
///
/// 「改群名」和「增删成员」是**低频、破坏性**的操作，而群聊页是高频页。
/// 把编辑控件塞进聊天页会让每次发消息都在一个可编辑的表单旁边 ——
/// 误触改掉群名、误删成员都没有撤销。
///
/// 所以：聊天页只留一个入口，编辑全在这一页，且只写**既有列**
/// （`chat_groups.name` / `companionIds`），不新增任何 schema。
///
/// # 落库时机
///
/// - 群名：回车 / 点「完成」/ 离开这一页时才写。
///   逐字符写会把 `updatedAt` 刷成当前时间，群会在列表里被顶到最前。
/// - 成员：每次增删立即写。成员变动直接改变"这一轮谁会说话"，
///   拖到离开时才保存的话，返回群聊页看到的还是旧成员，用户会以为没生效。
///
/// # 成员下限
///
/// 判定统一走 `GroupMembership`。那一条规则建群、加成员、删成员三处共用，
/// 分散在各处写 `count >= 2` 一定会漏一处。
struct GroupSettingsView: View {

    let groupId: Int64
    /// 改动已落库后的回调（群聊页据此重读群名与成员）。
    var onChange: () -> Void = {}
    /// 群已解散的回调（群聊页要跟着退出这一页，否则会留在已不存在的群上）。
    var onDissolved: () -> Void = {}

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var memberIds: [Int64] = []
    @State private var companions: [CompanionRepository.Companion] = []
    /// 库里当前那个名字。用来判断"真的改了没" —— 没改就不写，
    /// 免得只进来看了眼成员列表也把群顶到列表最前。
    @State private var savedName = ""
    @State private var showPicker = false
    @State private var confirmDissolve = false
    @State private var notice: String?

    var body: some View {
        let c = YNTheme.palette(scheme)
        return List {
            // Aru 二级页的骨架：**副标题 + 大标题**。副标题说"这是哪儿的设置"，
            // 大标题是这一页的名字。原来只有导航栏里一个 inline 的「群设置」，
            // 页面上方没有层级，读起来像一张功能清单。
            // 这一页的导航栏本来就有常显的「群设置」（它同时是"保存并退出"
            // 这一动作的上下文），所以**不加** `.ynNavAnchor` ——
            // 否则滚动后导航栏会从「群设置」跳成群名，同一页里两套标题打架。
            YNPageHeaderRow(
                kicker: "群聊",
                title: savedName.isEmpty ? "未命名群聊" : savedName,
                subtitle: "\(memberIds.count) 位成员 · 发言顺序每轮轮转")

            Section {
                TextField("群名（可留空）", text: $name)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.done)
                    .onSubmit(saveNameIfNeeded)
            } header: {
                Text("群资料")
            } footer: {
                Text("留空会存成「未命名群聊」。回车或离开这一页时保存。")
            }

            Section {
                if memberIds.isEmpty {
                    Text("这个群没有成员了 —— 备份恢复来的旧数据可能是这样。补两位成员就能继续聊。")
                        .font(.subheadline)
                        .foregroundStyle(c.textSecondary)
                }
                ForEach(Array(memberIds.enumerated()), id: \.element) { index, id in
                    memberRow(id, position: index + 1)
                }
            } header: {
                HStack {
                    Text("成员")
                    Spacer()
                    Text("\(memberIds.count) 位")
                        .font(.caption)
                        .foregroundStyle(c.textSecondary)
                }
            } footer: {
                Text(GroupMembership.canRemove(from: memberIds)
                     ? "左滑可以移出成员。发言顺序每轮轮转 —— 不是固定谁先开口。"
                     : "群聊至少要 \(GroupMembership.minimum) 位成员。想只留一个人，就解散群改成单聊。")
            }

            Section {
                Button {
                    showPicker = true
                } label: {
                    YNSettingsRow(icon: "person.badge.plus",
                                  title: "添加成员",
                                  subtitle: availableCompanions.isEmpty
                                      ? "所有角色都已经在群里了"
                                      : "还有 \(availableCompanions.count) 位角色可以加进来",
                                  badge: availableCompanions.isEmpty
                                      ? nil : "\(availableCompanions.count)")
                }
                .disabled(availableCompanions.isEmpty)
            } header: {
                Text("更多")
            }

            Section {
                Button {
                    confirmDissolve = true
                } label: {
                    YNSettingsRow(icon: "trash",
                                  title: "解散群聊",
                                  subtitle: "群和里面的全部消息都会删除，成员角色本身不受影响",
                                  iconTint: c.danger)
                }
            } header: {
                Text("危险操作")
            }

            YNNoticeSection(text: notice, tint: c.warning)
        }
        .ynListCanvas()
        .navigationTitle("群设置")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    saveNameIfNeeded()
                    dismiss()
                }
            }
        }
        .sheet(isPresented: $showPicker) {
            NavigationStack {
                GroupMemberPickerView(candidates: availableCompanions) { picked in
                    addMembers(picked)
                    showPicker = false
                }
            }
        }
        .confirmationDialog("解散「\(savedName.isEmpty ? "这个群" : savedName)」？",
                            isPresented: $confirmDissolve,
                            titleVisibility: .visible) {
            Button("解散群聊并删除全部消息", role: .destructive) { dissolve() }
            Button("取消", role: .cancel) { }
        } message: {
            Text("这个操作没法撤销。")
        }
        .onAppear(perform: reload)
        // 侧滑返回也算"离开这一页" —— 不在这里补一次的话，
        // 改了群名再侧滑回去，改动就静默丢了。
        .onDisappear(perform: saveNameIfNeeded)
    }

    // MARK: - 行

    private func memberRow(_ id: Int64, position: Int) -> some View {
        let found = companion(id)
        return YNAvatarRow(avatarURL: found?.avatarUrl,
                           // 找不到角色时不装正常：显示「已删除的角色」而不是空白行。
                           name: found?.name ?? "已删除的角色",
                           // 副标题写"这一轮他排第几"—— 发言顺序是群聊里
                           // 用户真正会关心、却最难从别处看出来的信息。
                           subtitle: found == nil
                               ? "这个角色已经不在通讯录里了"
                               : "第 \(position) 位发言（每轮轮转）",
                           badge: found == nil ? nil : "\(position)",
                           isMissing: found == nil)
            .swipeActions(edge: .trailing) {
                // 到下限就**不出现**这个按钮，而不是出现一个灰的 ——
                // 灰按钮在手势里没有提示，看着像 bug。
                if GroupMembership.canRemove(from: memberIds) {
                    Button(role: .destructive) {
                        removeMember(id)
                    } label: {
                        Label("移出", systemImage: "person.badge.minus")
                    }
                }
            }
    }

    // MARK: - 数据

    private var availableCompanions: [CompanionRepository.Companion] {
        companions.filter { !memberIds.contains($0.id) }
    }

    private func companion(_ id: Int64) -> CompanionRepository.Companion? {
        companions.first { $0.id == id }
    }

    private func reload() {
        companions = (try? environment.companions?.fetchAll()) ?? []
        reloadGroupFromDatabase()
    }

    /// 写后复核：改完**真读一遍**。
    ///
    /// 不读的话，群名被仓储兜底成「未命名群聊」时界面还显示空串，
    /// 用户下次进来会以为名字没保存。
    private func reloadGroupFromDatabase() {
        guard let database = environment.database else {
            notice = "数据库还没准备好，改动没有保存"
            return
        }
        let repository = ConversationRepository(database: database)
        memberIds = (try? repository.groupMemberIds(groupId: groupId)) ?? []
        if let group = (try? repository.groupRows())?.first(where: { $0.groupId == groupId }) {
            name = group.name
            savedName = group.name
        }
    }

    // MARK: - 动作

    private func saveNameIfNeeded() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // 空名交给仓储兜底，所以这里比较的也是"会不会真的改变库里的值"。
        guard trimmed != savedName else { return }
        apply(name: trimmed, memberIds: memberIds)
    }

    private func addMembers(_ picked: [Int64]) {
        // 顺序：老成员不动，新成员按选择顺序追加 —— 见 `GroupMembership.merging`。
        let merged = GroupMembership.merging(picked, into: memberIds)
        guard merged != memberIds else { return }
        apply(name: name.trimmingCharacters(in: .whitespacesAndNewlines), memberIds: merged)
    }

    private func removeMember(_ id: Int64) {
        let next = GroupMembership.removing(id, from: memberIds)
        apply(name: name.trimmingCharacters(in: .whitespacesAndNewlines), memberIds: next)
    }

    /// 群名与成员**一起**写。
    ///
    /// `UPDATE` 一条语句改两列：分两次写的话，中间失败会留下
    /// "名字改了但成员没改"的半截状态，而界面已经显示成功。
    private func apply(name newName: String, memberIds newIds: [Int64]) {
        if let failure = GroupMembership.validationFailure(memberIds: newIds) {
            notice = failure
            return
        }
        guard let database = environment.database else {
            notice = "数据库还没准备好，改动没有保存"
            return
        }
        do {
            try ConversationRepository(database: database)
                .updateGroup(groupId: groupId, name: newName, companionIds: newIds)
            reloadGroupFromDatabase()
            notice = nil
            onChange()
        } catch {
            notice = "保存失败：\(error.localizedDescription)"
        }
    }

    private func dissolve() {
        guard let database = environment.database else {
            notice = "数据库还没准备好，请稍后再试"
            return
        }
        do {
            // 连消息一起删 —— `messages` 对 `chat_groups` 没有外键，
            // 不删会留下永远出现在全局搜索里的孤儿消息。
            _ = try ConversationRepository(database: database)
                .deleteGroup(groupId: groupId, messages: environment.messages)
            // 自己不 dismiss：群聊页要跟着退出去，交给它一次 pop 完成，
            // 两边各 pop 一次会互相抢导航栈。
            onDissolved()
        } catch {
            notice = "解散失败：\(error.localizedDescription)"
        }
    }
}

/// 加成员：从**不在群里**的角色里多选。
///
/// 加成员的选择器。
///
/// 第 280 轮修：这里原来和建群页一样用 `List(selection:)` 的原生多选，
/// 而它在非编辑模式下只有单选语义（点第二行替换第一行）。
/// 现在改成自己维护 `Set` + `GroupMemberSelectRow` 逐行点击。
private struct GroupMemberPickerView: View {

    let candidates: [CompanionRepository.Companion]
    var onPicked: ([Int64]) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    @State private var selected: Set<Int64> = []

    var body: some View {
        let c = YNTheme.palette(scheme)
        return List {
            Section {
                ForEach(candidates) { companion in
                    GroupMemberSelectRow(
                        companion: companion,
                        isSelected: selected.contains(companion.id),
                        onToggle: { toggle(companion.id) }
                    )
                }
            } header: {
                HStack {
                    Text("可添加的角色")
                    Spacer()
                    Text("已选 \(selected.count)")
                        .font(.caption)
                        .foregroundStyle(c.textSecondary)
                }
            } footer: {
                Text("加进来的人从下一轮开始发言，之前的群历史它也能看到。")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(YNCanvas())
        .navigationTitle("添加成员")
        .navigationBarTitleDisplayMode(.inline)
        .tint(c.accent)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("添加") {
                    // 按 candidates 的顺序（不是 Set 的顺序）—— Set 顺序不稳定，
                    // 那会让新成员的发言位置每次都不一样。
                    let ids = candidates.map(\.id).filter { selected.contains($0) }
                    onPicked(ids)
                }
                .disabled(selected.isEmpty)
            }
        }
    }

    /// 切换选中。与建群页同一套语义（见 `GroupMemberSelectRow`）。
    private func toggle(_ id: Int64) {
        if selected.contains(id) {
            selected.remove(id)
        } else {
            selected.insert(id)
        }
    }
}
