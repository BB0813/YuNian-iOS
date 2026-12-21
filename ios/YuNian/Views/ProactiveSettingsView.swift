import SwiftUI

/// 角色主动留言设置（第 277 轮，BACKLOG B11；第 281 轮按 Aru 层级重做）。
///
/// ## 这一页必须先讲清边界（产品诚信，不是免责声明）
///
/// App 关着的时候**不会**有角色在后台给你发消息 —— iOS 不让 App 常驻，
/// 也没有服务端替你跑模型。这里设的是"角色想对你说的话"：
/// 到点 App 开着就当场说；没开就等下次打开时补上，并明确标注那是补发的。
/// 文案绝不能写成"每天 9 点叫你起床"那种暗示后台推送的说法。
///
/// ## 第 281 轮为什么重做
///
/// 原来每个角色一个 `Section`，里面直接摊着 Toggle + DatePicker + TextField
/// 三样控件 —— 一个角色占半屏，配到第三个就找不到北了，而且**列表里看不出
/// "现在是什么状态"**。
///
/// 改成 Aru 的做法：一行一个角色（头像 + 名字 + **副标题写当前规则**），
/// 点进去才是编辑页。列表因此能一眼扫完"谁开了、几点、聊什么"。
struct ProactiveSettingsView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var companions: [CompanionRepository.Companion] = []
    @State private var rules: [Int64: ProactiveAutomation.Rule] = [:]
    @State private var didLoad = false
    @State private var loadError: String?

    var body: some View {
        let c = YNTheme.palette(scheme)
        List {
            YNPageHeaderRow(
                kicker: "我",
                title: "角色主动留言",
                subtitle: "到点没打开 App，就在你下次打开时补上，并标注原本想说的时间。")

            if let loadError {
                Section { Text(loadError).font(.caption).foregroundStyle(c.warning) }
            }
            if didLoad && companions.isEmpty {
                Section {
                    Text("还没有角色。先在通讯录添加一个，再回来设置留言。")
                        .font(.subheadline).foregroundStyle(c.textSecondary)
                }
            }

            Section {
                ForEach(companions) { companion in
                    NavigationLink {
                        ProactiveRuleEditorView(companion: companion,
                                                rule: rules[companion.id]
                                                    ?? ProactiveAutomation.Rule(companionId: companion.id),
                                                onChange: { updated in
                                                    rules[companion.id] = updated
                                                })
                    } label: {
                        YNAvatarRow(avatarURL: companion.avatarUrl,
                                    name: companion.name,
                                    subtitle: subtitle(for: companion.id),
                                    badge: rules[companion.id]?.enabled == true ? "已开启" : nil)
                    }
                }
            } header: {
                Text("角色")
            } footer: {
                Text("""
                App 关着的时候**不会**有角色在后台给你发消息 —— iOS 不允许常驻，
                也没有服务端替你跑模型。到点 App 开着就当场说；没开就等下次打开时补上。
                """)
            }
        }
        .ynPage(anchor: "角色主动留言")
        .task { load() }
    }

    /// 副标题把"现在是什么状态"写出来 —— Aru 的设置行就是这样，
    /// 不点进去就知道配了什么，包括"没开"。
    private func subtitle(for id: Int64) -> String {
        guard let rule = rules[id], rule.enabled else { return "未开启" }
        let time = String(format: "%02d:%02d", rule.hour, rule.minute)
        let topic = rule.topic.trimmingCharacters(in: .whitespacesAndNewlines)
        return topic.isEmpty ? "每天 \(time) · 想到什么说什么" : "每天 \(time) · 聊「\(topic)」"
    }

    private func load() {
        guard !didLoad else { return }
        guard let repo = environment.apiConfigs else {
            loadError = "设置暂不可读（数据库未就绪），先不改动，避免覆盖已有配置。"
            return
        }
        let all = (try? environment.companions?.fetchAll()) ?? []
        var loaded: [Int64: ProactiveAutomation.Rule] = [:]
        for companion in all {
            loaded[companion.id] = ProactiveAutomation.loadRule(
                companionId: companion.id, from: repo)
        }
        companions = all
        rules = loaded
        didLoad = true
    }
}

/// 单个角色的留言规则编辑页（角色详情页也用它）。
///
/// 改动即存（不设"保存"按钮，少一步漏保存）—— 与重做前一致，
/// 只是把控件从列表搬到了这一页。
struct ProactiveRuleEditorView: View {

    let companion: CompanionRepository.Companion
    /// 每次改动都回传（父页据此刷新副标题）。
    var onChange: (ProactiveAutomation.Rule) -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var rule: ProactiveAutomation.Rule

    init(companion: CompanionRepository.Companion,
         rule: ProactiveAutomation.Rule,
         onChange: @escaping (ProactiveAutomation.Rule) -> Void) {
        self.companion = companion
        self.onChange = onChange
        _rule = State(initialValue: rule)
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        List {
            YNPageHeaderRow(
                kicker: companion.name,
                title: "主动留言",
                subtitle: "到点没打开 App，就在你下次打开时补上这一句。")

            Section {
                Toggle("让「\(companion.name)」主动留言", isOn: $rule.enabled)
                    .onChange(of: rule.enabled) { _, _ in commit() }
            } footer: {
                Text("关掉之后已经设好的时间与话题会留着，下次打开时不会再补。")
            }

            if rule.enabled {
                Section {
                    DatePicker("希望的时间",
                               selection: timeBinding,
                               displayedComponents: .hourAndMinute)
                } header: {
                    Text("时间")
                } footer: {
                    Text("到点 App 没开就跳过；下次打开时补上，并标注原本想说的时间。")
                }

                Section {
                    TextField("想聊的话题（可留空）", text: $rule.topic)
                        .textInputAutocapitalization(.never)
                        .onChange(of: rule.topic) { _, _ in commit() }
                } header: {
                    Text("话题")
                } footer: {
                    Text("留空就让它想到什么说什么；写了就围绕这个话题开口。")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(YNCanvas())
        .navigationBarTitleDisplayMode(.inline)
        .tint(c.accent)
    }

    /// `hh:mm` ↔ `rule.hour/minute`。越界时分交给 `normalizedTime` 夹取 ——
    /// `DateComponents` 会**静默忽略**越界值，那样这条规则就永远不触发了。
    private var timeBinding: Binding<Date> {
        Binding(
            get: {
                var comps = DateComponents()
                comps.hour = rule.hour
                comps.minute = rule.minute
                return Calendar.current.date(from: comps) ?? Date()
            },
            set: { date in
                let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
                let time = ProactiveAutomation.normalizedTime(
                    hour: comps.hour ?? 9, minute: comps.minute ?? 0)
                rule.hour = time.hour
                rule.minute = time.minute
                commit()
            }
        )
    }

    private func commit() {
        rule.companionId = companion.id
        try? ProactiveAutomation.saveRule(rule, to: environment.apiConfigs)
        onChange(rule)
    }
}
