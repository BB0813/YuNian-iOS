import SwiftUI
import UIKit
import Security
import os

/// 我 —— 设置与个人信息。
///
/// ## 为什么它排在聊天页之后、却是第一个被填实的页面
/// 它本身观感不复杂，但它是**其余能力的宿主**：
/// 没有它，用户连 API Key 都配不了 —— 聊天页永远停在
/// 「没有可用的 API Key」，流式 / typing / 思考过程这些
/// **最该被验收的状态一个都看不到**。
///
/// ## 形态选择：系统 `List` + `Section`
/// 不自己搭卡片。iOS 设置类页面的**原生答案**就是 inset grouped List，
/// 它自带分组、分隔线、可点区域、动态字体与 VoiceOver 支持。
struct MeView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    // App 锁开关（第 284 轮从 RootView 的悬浮层搬进来）。
    //
    // 原来它是 `RootView` 挂在 TabView 上的一个 `.overlay`：一颗锁图标 +
    // `.ultraThinMaterial` 圆底，浮在导航栏下面 56pt 处。真机上看不出那是什么 ——
    // 没有文字、和页面标题并排、材质圆底在画布上像一块污渍。
    // 锁属于「我」这一页的设置，位置就该是这一页的导航栏右上角。
    //
    // 用参数而不是 `@EnvironmentObject`：`MeView` 会被测试/预览直接构造，
    // 缺环境对象会当场崩，而这些入口不该被一个可选功能拖死。
    var appLockEnabled = false
    var appLockBusy = false
    var onToggleAppLock: (() -> Void)?

    @State private var ownerName = ""
    /// 是否已**成功**读到 Keychain 里已存的称呼（键不存在 = 全新用户，也算成功）。
    ///
    /// 读取失败时输入框是空的：此时按回车会走 `setOwnerName("")`，
    /// 而空串在 `AppEnvironment` 里的语义是**删除**已存称呼。所以没读成功就不写。
    @State private var didLoad = false
    /// 成功读到的已存称呼，用来判断「输入确实变化」——没变就不重复写 Keychain / 重推 settings。
    @State private var loadedOwnerName = ""
    /// 读取失败时的可读说明（显示在个人卡里，不弹窗打断）。
    @State private var ownerNameNotice: String?
    /// 钥匙串读取失败时提供一次「清除并重设」出路。
    ///
    /// 没有它，坏掉的 Keychain 条目会让 `didLoad` 永远为 false ——
    /// 用户再也无法保存称呼，这一项设置被**永久锁死**。
    @State private var canResetStoredOwnerName = false

    // 检查更新（第 258 轮）
    @State private var isCheckingUpdate = false
    @State private var updateSummary: String?
    @State private var updateIsGood = false
    /// 查到新版本时待用户确认打开的 Release 页（不再查到就直接把 App 切走）。
    @State private var updateURL: URL?
    @State private var updateLatest = ""
    private let log = Logger(subsystem: "com.yunian.ai", category: "update")

    var body: some View {
        NavigationStack {
            List {
                // 第 274 轮：Aru 的页面骨架。
                //
                // 副标题放**角色名 + 渠道状态**：这一页是"我是谁、我连着什么"，
                // 而不是"A 组设置、B 组设置"。把身份信息放进页头之后，
                // 下面的个人卡就不用再重复说一遍。
                // ⚠️ 第 284 轮：kicker 从「已连接 / 未配置渠道」改回品牌名。
                //
                // 另外两页的 kicker 都是"予念"（这一页属于谁），
                // 只有这里是渠道状态 —— 读起来像"这个 App 叫已连接"。
                // 渠道状态本来就有地方说：没配好时个人卡里有感叹号提示，
                // 配好了「模型渠道」行的右侧就写着服务商名。
                YNPageHeader(kicker: "予念", title: "我")
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 8, trailing: 4))

                profileCard
                aiSection
                systemSection
                dataSection
                diagnosticSection
                aboutSection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(YNCanvas())
            // ⚠️ 第 222 轮第二次修正：页头交回**系统大标题**。
            // 自绘页头（`YNPageHeader`）在真机上出现"标题缺字 / 内容被裁"，
            // 所以三个页签统一用系统 `.largeTitle`（34pt 粗体，量级一致、几何由系统保证）。
            // 原来挂在页头上的版本号与渠道状态，移进下面的个人卡（那里本来就是身份位）。
            // 导航栏标题留空：页头已经有大标题。
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { appLockToolbar }
            .task {
                loadOnce()
                // 每次这一页出现都问一次张数：导入完返回、或别处改了表情库，
                // 徽标立刻跟上（不能只靠启动时那一次）。
                environment.refreshStickerCount()
            }
        }
        .tint(YNTheme.palette(scheme).accent)
        .alert("发现新版本", isPresented: Binding(
            get: { updateURL != nil },
            set: { if !$0 { updateURL = nil } }
        )) {
            Button("去下载") {
                if let url = updateURL {
                    Task { _ = await UIApplication.shared.open(url) }
                }
                updateURL = nil
            }
            Button("稍后", role: .cancel) { updateURL = nil }
        } message: {
            Text("可前往 GitHub Releases 下载 \(updateLatest)。")
        }
    }

    /// 导航栏右上角的 App 锁。
    ///
    /// 单独写成 `@ToolbarContentBuilder` 而不是内联 `if let`：
    /// 内联条件会让 `.toolbar` 的重载解析跑到 `toolbar(_:for:)` 去，编译报
    /// "trailing closure passed to parameter of type 'Visibility'"。
    @ToolbarContentBuilder
    private var appLockToolbar: some ToolbarContent {
        if let onToggleAppLock {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: onToggleAppLock) {
                    Image(systemName: appLockEnabled ? "lock.fill" : "lock.open")
                        .foregroundStyle(appLockEnabled
                                         ? YNTheme.palette(scheme).accent
                                         : YNTheme.palette(scheme).textSecondary)
                }
                .disabled(appLockBusy)
                .accessibilityLabel(appLockEnabled ? "关闭 App 锁" : "开启 App 锁")
                .accessibilityHint(appLockEnabled
                                   ? "需要验证后关闭"
                                   : "开启后进入 App 需要 Face ID 或密码")
            }
        }
    }

    /// 个人信息卡：大头像（首字）+ 内联改称呼 + **渠道状态 / 版本号**。
    ///
    /// 第 222 轮：原来这三样分别挂在"自绘页头"和一行带图标的输入框上；
    /// 页头改回系统大标题后，把它们都收进这张卡 —— 它本来就是这一页的身份位。
    private var profileCard: some View {
        let c = YNTheme.palette(scheme)
        // 与系统「设置 → Apple 账户」同构：**头像 + 名字 + 一行状态**，
        // 不再把版本号、渠道状态、损坏提示全堆在这里（那是设置页的行，不是卡片的活）。
        return Section {
            HStack(spacing: 16) {
                YNAvatarHalo(avatarURL: nil,
                             name: ownerName.isEmpty ? "我" : ownerName,
                             size: 60)

                VStack(alignment: .leading, spacing: 3) {
                    // 内联编辑而不是跳页：只有一个字段，开一屏是多余的。
                    TextField("你的称呼", text: $ownerName)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(c.textPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { saveOwnerName() }
                        .accessibilityLabel("你的称呼")

                    Text(ownerName.isEmpty ? "角色会用它称呼你" : "点一下可以改")
                        .font(.subheadline)
                        .foregroundStyle(c.textSecondary)
                }
            }
            .padding(.vertical, 4)

            // 状态行单独一行（设置页的做法），不挤在身份区里。
            if !channelReady {
                Label {
                    Text("还没有可用渠道 —— 先在「模型渠道」里配一条")
                        .font(.footnote)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.footnote)
                }
                .foregroundStyle(c.warning)
            }

            if let ownerNameNotice {
                Text(ownerNameNotice)
                    .font(.footnote)
                    .foregroundStyle(c.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if canResetStoredOwnerName {
                Button("清除损坏的称呼并重设") { resetStoredOwnerName() }
                    .font(.footnote)
            }
        }
    }

    /// 版本号：`1.0.0 (1)`。与 Release 标签前缀一致（第 217 轮起两者对齐）。
    private static var versionText: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return "\(short) (\(build))"
    }

    // MARK: - 个人卡

    /// 个人信息卡：大头像（首字）+ 内联改称呼。
    ///
    /// 旧版这一处只是一行带图标的 `TextField` —— 一整页里没有任何"人的痕迹"。
    /// 头像用**暖色光晕**：这是这个 App 唯一属于"你"的形象位。
    private func profileCard(_ c: YNTheme.Palette) -> some View {
        Section {
            HStack(spacing: YNTheme.Space.md) {
                YNAvatarHalo(avatarURL: nil,
                             name: ownerName.isEmpty ? "我" : ownerName,
                             size: 64)

                VStack(alignment: .leading, spacing: 4) {
                    // 内联编辑而不是跳页：只有一个字段，开一屏是多余的。
                    TextField("你的称呼", text: $ownerName)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(c.textPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { saveOwnerName() }
                        .accessibilityLabel("你的称呼")

                    Text(ownerName.isEmpty ? "角色会用它称呼你（留空则不下发）" : "点一下可以改")
                        .font(.caption)
                        .foregroundStyle(c.textTertiary)
                }
            }
            .padding(.vertical, YNTheme.Space.sm)
            .listRowBackground(Color.clear)
        }
    }

    private func saveOwnerName() {
        let name = ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
        // ⚠️ 没成功读过已存值就不写：读取失败时输入框是空的，
        // 回车会调用 `setOwnerName("")`，而空串的语义是**删除**钥匙串里的称呼。
        guard didLoad else {
            ownerNameNotice = "尚未读取到已保存的称呼，本次修改未保存。请退出本页重试。"
            return
        }
        // 输入没变（含只多了空白）就不保存：避免每次回车都重写 Keychain、重推 settings。
        guard name != loadedOwnerName else {
            ownerNameNotice = nil
            return
        }
        // 只有真的写进钥匙串才算成功。失败时保留输入与旧值，
        // 让用户能重试 —— 不能先改 `loadedOwnerName` 伪装成已保存。
        guard environment.setOwnerName(name) else {
            ownerNameNotice = "称呼保存失败，原设置未改动。请稍后重试。"
            return
        }
        loadedOwnerName = name
        ownerNameNotice = nil
    }

    /// 钥匙串里的称呼读不出来时的最后一次出路。
    ///
    /// 数据损坏（例如存的不是 UTF-8）会让读取永远失败 —— 不提供删除入口，
    /// 用户就再也无法设置称呼。删除成功等同于「从未设置过」，之后正常保存即可。
    private func resetStoredOwnerName() {
        guard KeychainStore.remove(KeychainStore.Key.ownerName) else {
            ownerNameNotice = "无法清除钥匙串中的称呼记录，请稍后重试。"
            return
        }
        // 同步内存 settings / runtime（空串 = 删除；刚删过，幂等）。
        _ = environment.setOwnerName("")
        didLoad = true
        loadedOwnerName = ""
        ownerName = ""
        canResetStoredOwnerName = false
        ownerNameNotice = "已清除无法读取的旧称呼，可以重新设置。"
    }

    // MARK: - AI 能力

    private var aiSection: some View {
        let c = YNTheme.palette(scheme)
        return Section {
            NavigationLink {
                ChannelListView()
            } label: {
                YNSettingsRow(
                    icon: "cpu",
                    title: "模型渠道",
                    subtitle: "对话用哪个服务商与密钥；可配多条并随时切换。",
                    badge: channelBadge,
                    badgeTint: channelReady ? nil : c.warning
                )
            }

            // 第 203 轮（P0 ②）：四条用途线路。
            // 单独一层入口而不是塞进渠道页 —— 渠道页回答"我配了哪些渠道"，
            // 这里回答"哪个用途用哪条"，是两件事。
            NavigationLink {
                FeatureRouteView()
            } label: {
                YNSettingsRow(
                    icon: "arrow.triangle.branch",
                    title: "用途线路",
                    subtitle: "对话 / 生图 / 朗读 / 向量嵌入各自用哪条渠道与模型。",
                    badge: routesBadge,
                    badgeTint: routesBoundCount == 0 ? nil : c.accent
                )
            }

            // 第 218 轮：回复语言。
            //
            // 起因是一条用户反馈「回复有时是英文」。查下来引擎里**根本没有语言指令**，
            // 用什么语言回答全靠模型自己从人设与历史里猜 —— 这一项把它变成显式下发。
            // 默认「跟随模型」= 不下发，行为与 Android 一致。
            NavigationLink {
                ReplyLanguageView()
            } label: {
                YNSettingsRow(
                    icon: "character.bubble",
                    title: "回复语言",
                    subtitle: "要求它固定用哪种语言回复（含思考过程与工具参数）。",
                    badge: replyLanguageBadge
                )
            }

            // 提示词缓存（第 267 轮）：省的是「每轮重发同一段系统提示」的钱。
            NavigationLink {
                PromptCacheView()
            } label: {
                YNSettingsRow(
                    icon: "bolt.horizontal.circle",
                    title: "提示词缓存",
                    subtitle: "缓存稳定的系统提示前缀；只对 Anthropic 协议生效。",
                    badge: promptCacheBadge
                )
            }

            // 病娇模式（第 262 轮，BACKLOG B13）。
            //
            // ## 为什么放在这里
            // 它和「回复语言」是同一类：**改变模型这一轮怎么表现**，
            // 而不是改界面。放在语言设置旁边，用户能理解"这是对话风格"。
            //
            // ## 为什么要有说明文字
            // 这个开关**确实改变行为**（角色对关系的假设变了），
            // 不是换个措辞。不写清楚，用户打开后会以为 App 出问题。
            // 同时明说三条底线 —— 这是角色扮演，不是情感操纵。
            Section {
                Toggle(isOn: Binding(
                    get: { YandereMode.isEnabled(environment.apiConfigs) },
                    set: { newValue in
                        try? YandereMode.setEnabled(newValue, repo: environment.apiConfigs)
                        environment.syncRuntimeConfig()
                    }
                )) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("病娇模式")
                        Text("角色会更黏人、容易吃醋，用试探而不是施压的方式表达在意。")
                            .font(.caption)
                            .foregroundStyle(c.textTertiary)
                    }
                }
            } header: {
                Text("对话风格")
            } footer: {
                Text("这是角色扮演的语气倾向，不改变真实关系里的健康边界。开启后对下一轮对话生效。")
            }

            // 外观与字号（浅色/深色 + 四档字号）。
            //
            // 放在「回复语言」旁边：这一组里唯二**不改变模型行为**的入口 ——
            // 它们只改界面呈现。用户带着"字太小了""晚上太刺眼"这类问题来，
            // 最先翻的就是这组纯偏好项。
            // 存储走 `app_meta` 的 `appearance.*` 键，由对话页接线方读取应用；
            // 生效时机是"重启对话页后完全生效"，页面里有如实说明。
            NavigationLink {
                AppearanceSettingsView(environment: environment)
            } label: {
                YNSettingsRow(
                    icon: "paintpalette",
                    title: "外观与字号",
                    subtitle: "浅色/深色/跟随系统，四档聊天字号。"
                )
            }

            // 第 270 轮：气泡的形状与宽度。与上面那项分工明确 ——
            // 那个管字号与明暗，这个只管气泡本身（材质/圆角/鼓胀/宽度/浮起感）。
            NavigationLink {
                AppearanceCustomizeView()
            } label: {
                YNSettingsRow(
                    icon: "bubble.left.and.bubble.right",
                    title: "气泡外观",
                    subtitle: "材质、圆润度、鼓胀、宽度与浮起感，带实时预览。"
                )
            }

            // 第 227 轮：通知与提醒（角标 / 回复完成提醒 / 每日提醒）。
            // 放在「AI 能力」组里是因为它决定"它会不会在你不看的时候出现"，
            // 属于陪伴体验的一部分；开关本身在系统连接那种"配置"语义之外。
            NavigationLink {
                NotificationSettingsView()
            } label: {
                YNSettingsRow(
                    icon: "bell.badge",
                    title: "通知与提醒",
                    subtitle: "角标显示未读、回复跑完提醒你、每天固定时间提醒。",
                    badge: notificationBadge
                )
            }

            // 第 277 轮：角色主动留言（打开 App 时补发，iOS 无后台常驻）。
            NavigationLink {
                ProactiveSettingsView()
            } label: {
                YNSettingsRow(
                    icon: "message.badge.waveform",
                    title: "角色主动留言",
                    subtitle: "设一个时间与话题；到点没打开就下次打开时补上，并标注补发。"
                )
            }

            // 第 251 轮：生图设置。
            //
            // 为什么必须有这一页：「画一张」的入口早就有了，但**永远画不出图** ——
            // 生图走 `feature_route.image` 指向的渠道，而 iOS 没有任何界面能绑这条路由，
            // 于是 `Deps.imageModel` 恒为空串，请求体是 `{"model": "", …}`，任何服务端都拒。
            NavigationLink {
                ImageGenSettingsView(environment: environment)
            } label: {
                YNSettingsRow(
                    icon: "paintbrush.pointed",
                    title: "生图设置",
                    subtitle: "选哪家渠道画、用什么模型、画多大。不配这个「画一张」用不了。"
                )
            }

            NavigationLink {
                StickerLibraryView()
            } label: {
                YNSettingsRow(
                    icon: "face.smiling",
                    title: "表情库",
                    subtitle: "导入表情并命名 —— 名称决定标签，模型按标签挑表情。",
                    // ⚠️ 第 226 轮：这里原先显示 `stickerTagsSummary`（**标签数**），
                    // 而它只在 `syncRuntimeConfig()` 里被赋值（发消息前 / 改渠道后才跑）
                    // → 刚开机会显示 `—`，用户反馈"有时候正常有时候不正常"。
                    // 现在显示**张数**（这才是"表情总数"），并在下面 `.task` 里按需刷新。
                    badge: environment.stickerCount.map { "\($0) 张" } ?? "—"
                )
            }

            // 第 207 轮（P1）：上下文与收据。
            //
            // 入口在这里而不是只挂在消息菜单里：收据是"这一句为什么这么答"的取证面，
            // 而**上下文选项**（历史条数 / 短期记忆上限）需要有个固定的家 ——
            // 放在能看到它效果的那一页旁边，改完立刻能在材料清单里看到差别。
            NavigationLink {
                TurnReceiptView(receipt: nil)
            } label: {
                YNSettingsRow(
                    icon: "list.bullet.rectangle",
                    title: "上下文与收据",
                    subtitle: "看模型每一轮实际收到了什么，并调历史条数与记忆注入上限。"
                )
            }

            // 第 207 轮（P1）：记忆。
            //
            // 与「上下文与收据」是一对：那边说**这一轮带了什么**，
            // 这边说**库里还有什么、哪些不再注入**（"它怎么忘了"的另一半答案）。
            NavigationLink {
                MemoryView()
            } label: {
                YNSettingsRow(
                    icon: "brain",
                    title: "记忆",
                    subtitle: "短期（每回合注入）与长期（按相关度召回）分别看，可逐条软删除。",
                    badge: environment.memoryRepo.flatMap { $0.counts().active }
                        .map { "\($0) 条" }
                )
            }

            // 第 209 轮：技能。
            //
            // 这一页补的是一条**死链**：模型一直看得到 `load_skill` 工具，
            // 但 iOS 既没有界面也没有导入路径 → 技能表恒为空，
            // 模型永远只能得到「未找到技能」。现在能看、能导、能开关。
            NavigationLink {
                SkillLibraryView()
            } label: {
                YNSettingsRow(
                    icon: "wrench.and.screwdriver",
                    title: "技能",
                    subtitle: "按需加载的操作说明：导入、启用/禁用、看正文。",
                    badge: skillBadge
                )
            }

            // 第 209 轮：世界书。
            //
            // 与技能同一种病、但更隐蔽：表在、每回合也会推给引擎，
            // 却没有任何界面与写入路径 → 恒为空，而界面上看不出异常。
            NavigationLink {
                WorldbookLibraryView()
            } label: {
                YNSettingsRow(
                    icon: "book.closed",
                    title: "世界书",
                    subtitle: "按关键词注入设定：导入、启用/停用、看条目与生效状态。",
                    badge: worldbookBadge
                )
            }

            // 说明：表情库此前没有入口，是因为导入页没做。
            // 现在 `StickerImportRepository` 有了调用方。

        } header: {
            Text("AI 能力")
        } footer: {
            if !channelReady {
                // 明确告诉用户"不配就用不了"，而不是等他发消息才弹错。
                Text("未配置可用的 API Key，聊天无法获得回复。")
            }
        }
    }

    private var channelReady: Bool {
        (try? environment.apiConfigs?.activeConfig()) != nil
    }

    /// 用户**显式指定**过渠道的线路条数。
    ///
    /// ⚠️ 刻意**不数「对话」**：对话线路由 `upsertActiveConfig` / `activate`
    /// 自动与「当前启用渠道」保持同步（见 `ApiConfigRepository.activate` 的不变式），
    /// 所以它几乎恒为已绑定 —— 数进去的话，一个刚装好、从没进过线路页的用户
    /// 也会看到「已指定 1 条」，那是在描述实现细节，不是在描述用户做过什么。
    private var routesBoundCount: Int {
        guard let repo = environment.apiConfigs else { return 0 }
        return FeaturePurpose.allCases
            .filter { $0 != .chat }
            .filter { purpose in
                let bound = (try? repo.routeConfigId(purpose: purpose)) ?? nil
                return bound != nil
            }
            .count
    }

    /// 徽标回答两个问题：另外三条线路有没有单独指定；没有就是全部跟随当前。
    private var routesBadge: String {
        let count = routesBoundCount
        return count == 0 ? "跟随当前渠道" : "已单独指定 \(count) 条"
    }

    /// 回复语言徽标：显示**实际下发的内容**（跟随模型时明说"跟随模型"）。
    ///
    /// 不用"已设置/未设置"这种含糊说法 —— 这一项的意义全在"到底有没有下发指令"。
    private var replyLanguageBadge: String {
        guard let repo = environment.apiConfigs else { return "—" }
        return ReplyLanguage.load(from: repo).title
    }

    /// 提示词缓存徽标（第 267 轮）：显示当前档位，关闭时明说"关闭"。
    ///
    /// 不用"已配置/未配置"——用户看这一行只想知道**现在到底缓不缓存**。
    private var promptCacheBadge: String {
        guard let repo = environment.apiConfigs else { return "—" }
        return PromptCachePolicy.load(from: repo).title
    }

    /// 通知徽标：如实显示"现在会不会响"（第 227 轮）。
    ///
    /// 不显示开关数量那种虚的 —— 用户看这一行只想知道一件事：
    /// **它到底会不会在我没看的时候提醒我**。
    private var notificationBadge: String {
        let settings = environment.notificationSettings
        switch (settings.replyDoneEnabled, settings.dailyEnabled) {
        case (true, true): return "回复 + 每日 \(settings.dailyTimeText)"
        case (true, false): return "回复提醒"
        case (false, true): return "仅每日 \(settings.dailyTimeText)"
        case (false, false): return "全部关闭"
        }
    }

    /// 技能徽标：已启用 / 全部。
    ///
    /// 用"已启用"而不是总数：技能页的主开关语义就是"模型能看到几个"。
    private var skillBadge: String? {
        guard let database = environment.database else { return nil }
        let counts = SkillRepository(database: database).counts()
        guard counts.all > 0 else { return "还没导入" }
        return "\(counts.enabled)/\(counts.all) 启用"
    }

    /// 世界书徽标：**回答"现在到底注不注入"**，而不是"有几本"。
    ///
    /// 引擎只取第一本启用的（`LIMIT 1`），所以"有 3 本"完全可能等于"没注入"。
    private var worldbookBadge: String? {
        guard let database = environment.database else { return nil }
        let repo = WorldbookRepository(database: database)
        guard let active = repo.activeGlobalBook() else { return "未注入" }
        return "生效：\(active.name)"
    }

    /// 徽标只回答一个问题：「现在能不能用」。
    private var channelBadge: String {
        guard let active = try? environment.apiConfigs?.activeConfig() else {
            return "未配置"
        }
        let name = environment.visibleApiPresets()
            .first { $0.provider == active.provider }?.displayName ?? active.provider
        let hasKey = !environment.resolvedAPIKey(configId: active.id).isEmpty
        return hasKey ? name : "\(name) · 缺密钥"
    }

    // MARK: - 系统连接

    /// 系统能力授权。
    ///
    /// 完整形态（每类三态 + 写入确认 + 访问日志）需要真正接入各系统框架，
    /// 见 `SystemConnectionsView` 的说明。这里先把**入口**立起来，
    /// 并把当前实际状态如实写进徽标（"只读"），不假装能开关。
    private var systemSection: some View {
        Section {
            NavigationLink {
                SystemConnectionsView()
            } label: {
                YNSettingsRow(
                    icon: "link",
                    title: "系统连接",
                    subtitle: "本 App 声明了哪些系统能力，以及去哪里管理授权。",
                    badge: "只读"
                )
            }
        } header: {
            Text("系统连接")
        }
    }

    // MARK: - 数据

    private var dataSection: some View {
        Section {
            NavigationLink {
                BackupView()
            } label: {
                YNSettingsRow(
                    icon: "externaldrive",
                    title: "数据与备份",
                    subtitle: "导出加密备份、从备份恢复；数据始终能带走。"
                )
            }

            // 第 265 轮：从**别的 App** 导入。
            //
            // 与上面「数据与备份」是两件事：那个是予念自己的加密备份（往返），
            // 这个是别人的导出（ChatGPT / Claude / Markdown）—— 单向进，不出去。
            // 没有它，用户换过来就得放弃全部历史，迁移成本高到直接劝退。
            NavigationLink {
                ConversationImportView(onImported: {})
            } label: {
                YNSettingsRow(
                    icon: "square.and.arrow.down",
                    title: "导入聊天记录",
                    subtitle: "从 ChatGPT / Claude 的导出或纯文本迁移历史。"
                )
            }

            // 第 266 轮：Aru 的完整备份（协作者 + 对话 + 记忆 + 世界书）。
            //
            // 与上一条的区别：那个只搬对话文本，这个连角色人设、
            // 条目记忆、世界书一起搬 —— 是真正的「换 App」。
            NavigationLink {
                AruImportView(onImported: {})
            } label: {
                YNSettingsRow(
                    icon: "shippingbox",
                    title: "导入 Aru 备份",
                    subtitle: "从 .polarisarchive 迁移协作者、对话、记忆与世界书。"
                )
            }

            // 第 207 轮：用量页终于有数据可看 ——
            // `token_usage` 在此之前 iOS 侧只有备份恢复会写，运行时无人写。
            NavigationLink {
                UsageStatsView()
            } label: {
                YNSettingsRow(
                    icon: "chart.bar",
                    title: "用量",
                    subtitle: "输入/输出 token 与请求次数（供应商回执口径）。"
                )
            }
        } header: {
            Text("数据")
        } footer: {
            Text("没有导出入口的数据等于不属于你。备份以自设口令加密，口令不存本机。")
        }
    }

    // MARK: - 诊断

    private var diagnosticSection: some View {
        let c = YNTheme.palette(scheme)
        return Section {
            NavigationLink {
                DiagnosticsView()
            } label: {
                YNSettingsRow(
                    icon: "stethoscope",
                    title: "诊断",
                    subtitle: "构建标记、数据状态、安全基线、渠道状态；只读自查。",
                    badge: environment.startupError == nil ? "正常" : "有错误",
                    badgeTint: environment.startupError == nil ? nil : c.danger
                )
            }
        } header: {
            Text("诊断")
        } footer: {
            Text("构建 SDK 与设计兼容模式决定系统是否渲染新外观 —— 排查外观问题时先看这两项。")
        }
    }

    /// 诊断摘要（已移入 `DiagnosticsView`，此处保留供「我」页快速一瞥）。
    private var diagnosticSummarySection: some View {
        let c = YNTheme.palette(scheme)
        return Section("诊断") {
            // 只读汇总。完整诊断页（含契约自检）是后续项 ——
            // 这里先把"当前能不能用"如实摆出来，避免用户靠猜。
            LabeledContent("数据库", value: environment.resolvedFTSVersion)
            LabeledContent("内容过滤", value: environment.contentFilterReady ? "已就绪" : "未就绪")
            LabeledContent("安全种子", value: environment.securitySeedSummary)
            LabeledContent("渠道数量", value: "\(channelCount) 条")
            // 表情状态放在这里：目前还没有导入页，所以只如实汇报"有没有"，
            // 不做一个点不动的入口。
            LabeledContent("表情标签", value: environment.stickerTagsSummary)

            if let error = environment.startupError {
                // T6：不只靠颜色 —— 图标 + 文字共同传达
                Label {
                    Text(error).font(.caption)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(c.danger)
                }
            }
        }
    }

    private var channelCount: Int {
        ((try? environment.apiConfigs?.allConfigs()) ?? []).count
    }

    // MARK: - 关于

    private var aboutSection: some View {
        Section("关于") {
            // 第 211 轮：使用指南。
            //
            // 放在「关于」旁边而不是塞进 AI 能力：它回答的是"这个 App 怎么用起来"，
            // 覆盖第一次配置、记忆/技能/世界书、权限、以及"遇到问题先看哪儿"。
            NavigationLink {
                GuideView()
            } label: {
                Label("使用指南", systemImage: "questionmark.circle")
            }
            LabeledContent("版本", value: Self.appVersion)
            LabeledContent("引擎", value: "Rust Agent + SwiftUI")
            // 检查更新（第 258 轮）：App 未上架，唯一真实的更新源是 GitHub Release。
            //
            // 这里直接内联而不是抽成 `@ViewBuilder` 计算属性：本行要读
            // `isCheckingUpdate` / `updateSummary` / `updateIsGood` 三个
            // `@State`，内联最直白。抽出去当然也能编译通过 ——
            // 这只是可读性取舍，不是"不抽就不渲染"。
            //
            // 实测（模拟器）：点这一行 → 请求 GitHub → 回显「已是最新 1.0.0」。
            Button {
                Task { await runUpdateCheck() }
            } label: {
                HStack {
                    Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if isCheckingUpdate {
                        ProgressView().controlSize(.small)
                    } else if let summary = updateSummary {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(updateIsGood ? YNTheme.palette(scheme).success
                                                           : YNTheme.palette(scheme).textSecondary)
                            .lineLimit(1)
                    }
                }
            }
            .disabled(isCheckingUpdate)
            .accessibilityHint("查询 GitHub 上是否有新版本")
        }
    }

    private func runUpdateCheck() async {
        isCheckingUpdate = true
        defer { isCheckingUpdate = false }

        switch await UpdateChecker.check() {
        case let .updateAvailable(current, latest, url):
            updateSummary = "有新版本 \(latest)"
            updateIsGood = false
            // 先问一句再切 App：检查更新不该在用户没点「去下载」时就把页面切到浏览器。
            updateLatest = latest
            updateURL = url
            log.notice("发现新版本 \(latest, privacy: .public)（当前 \(current, privacy: .public)）")
        case let .upToDate(current):
            updateSummary = "已是最新 \(current)"
            updateIsGood = true
        case let .failed(message):
            updateSummary = message
            updateIsGood = false
        }
    }

    private static var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(v) (\(b))"
    }

    // MARK: - 载入

    private func loadOnce() {
        guard !didLoad else { return }
        switch readStoredOwnerName() {
        case let .success(stored):
            ownerName = stored
            loadedOwnerName = stored
            didLoad = true
            ownerNameNotice = nil
            canResetStoredOwnerName = false
        case .failure:
            // 「键不存在」已在读取里映射成成功（空串）；走到这里说明钥匙串读不了。
            // 保持 didLoad = false，保存入口会拒绝并显示说明；
            // 同时给一次「清除并重设」的出路，避免坏条目永久锁死这一项。
            didLoad = false
            canResetStoredOwnerName = true
            ownerNameNotice = "没能读取已保存的称呼，修改暂不会保存。请退出本页重试，或清除损坏的记录后重设。"
        }
    }

    /// 读取已存的「你的称呼」。
    ///
    /// ⚠️ 不用 `KeychainStore.string(for:)`：它把「键不存在」和「读取失败」
    /// 都折叠成 `nil`。这两种情况在本页必须区别对待 ——
    /// 前者是全新用户（允许保存新称呼），后者说明钥匙串不可用，
    /// 此时输入框是空的，按回车会删掉已存称呼。所以直接看
    /// `SecItemCopyMatching` 的 status 来分三态。
    ///
    /// 查询条件与 `KeychainStore.baseQuery` 保持一致（service / account）；
    /// 那里是 private，且本文件是「称呼」保存的唯一改动点，故在此展开。
    private func readStoredOwnerName() -> Result<String, Error> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: KeychainStore.Key.ownerName,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let text = String(data: data, encoding: .utf8) else {
                return .failure(KeychainStore.KeychainError.dataCorrupted)
            }
            return .success(text)
        case errSecItemNotFound:
            // 从没设置过 —— 相当于「已存值为空」，允许保存新称呼。
            return .success("")
        default:
            return .failure(KeychainStore.KeychainError.unexpectedStatus(status))
        }
    }

    /// 与 `KeychainStore` 的 service 一致（读取同一条 Keychain 记录）。
    private static let keychainService = "com.yunian.ai"
}
