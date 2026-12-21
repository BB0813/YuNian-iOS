import SwiftUI

/// 使用指南 —— 「这个 App 怎么用起来」。
///
/// ## 为什么做在应用内（而不是只写 README）
/// README 面向开发者；用户装完 App 面对的是**空聊天页**和**一长串设置项**。
/// 参照里 `guide`（267 条 / 文章 226 条）也是一个正式模块，不是附带品。
///
/// ## 三条写作原则
/// 1. 每条只回答一个问题：**在哪、做什么、做完会看到什么**。
/// 2. **只写真的存在的功能** —— 指南里写一个点不动的入口，比没有指南更糟
///    （这条与"不放假按钮"是同一条原则）。
/// 3. 每条尽量带一个「去这里」的深链：指南的价值一半在"教我怎么做"，
///    另一半在"直接带我过去"。
struct GuideView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    /// 自检结果。
    ///
    /// ⚠️ **不能直接在 `body` 里算**：它要读系统权限（AVFoundation / Photos…）
    /// 与几张表的计数，放在 body 里会随每次重绘都跑一遍。
    /// 这里改成一次性算好放进 `@State`，下拉可重算。
    @State private var selfChecks: [Check] = []
    /// 搜索（第 277 轮，借 Aru 的指南页）。
    ///
    /// 指南有十几节，翻起来比搜起来慢得多。搜索只过滤**段落标题与正文**，
    /// 不过滤自检项 —— 那些是实时状态，不是文档。
    @State private var query = ""

    var body: some View {
        let c = YNTheme.palette(scheme)
        return List {
            // 第 271 轮：Aru 的页面骨架（副标题 + 大标题）
            YNPageHeaderRow(kicker: "帮助", title: "使用指南")

            // 自检项不受搜索影响 —— 它是实时状态，不是文档。
            if query.isEmpty { selfCheckSection(c) }

            quickStartSection(c)
            companionSection(c)
            groupSection(c)
            contextSection(c)
            memorySection(c)
            skillSection(c)
            worldbookSection(c)
            voiceSection(c)
            importSection(c)
            appearanceSection(c)
            privacySection(c)
            troubleshootingSection(c)
            diagnosticsSection(c)
        }
        .ynPage(anchor: "使用指南")
        .searchable(text: $query, prompt: "搜指南")
        .tint(c.accent)
        .task { if selfChecks.isEmpty { selfChecks = computeChecks() } }
        .refreshable { selfChecks = computeChecks() }
    }

    // MARK: - 开机自检

    /// 一条自检项（**全部来自真实状态**，不猜、不写死）。
    struct Check: Identifiable {
        var id: String
        var title: String
        var detail: String
        var ok: Bool
    }

    /// 「现在的状态」——把最容易卡住新用户的几处一次算出来。
    ///
    /// ## 为什么值得放在指南最上面
    /// 出问题的位置几乎总是这几处：没配渠道、生图线路没绑（于是拿对话模型去生图）、
    /// 技能没导入（于是模型说"未找到技能"）、世界书没启用（于是设定不生效）、
    /// 权限没给（于是那项能力永远不可用）。
    /// 让用户**一眼看到缺哪一项**，比让他读完整篇指南再回头查快得多。
    ///
    /// ## 只用既有读数
    /// 权限那一项复用 `SystemConnectionsView.read()` —— 同一份读数，
    /// 免得两页对同一个权限给出不同结论。
    private func selfCheckSection(_ c: YNTheme.Palette) -> some View {
        let items = selfChecks
        let failing = items.filter { !$0.ok }.count
        return Section {
            ForEach(items) { item in
                HStack(alignment: .top, spacing: YNTheme.Space.sm) {
                    Image(systemName: item.ok ? "checkmark.circle" : "exclamationmark.circle")
                        .foregroundStyle(item.ok ? c.accent : c.warning)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).font(.subheadline)
                        Text(item.detail)
                            .font(.caption)
                            .foregroundStyle(c.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text(failing == 0 ? "现在的状态：都就绪了" : "现在的状态：有 \(failing) 项可以补一下")
        } footer: {
            Text("这些读数来自本机真实状态，与你刚才的操作同步。缺项不影响聊天，只影响对应能力。")
        }
    }

    private func computeChecks() -> [Check] {
        var items: [Check] = []

        // ① 渠道
        let configs = (try? environment.apiConfigs?.allConfigs()) ?? []
        let enabledChannels = configs.filter(\.isEnabled).count
        // 这个形状与 FeatureRouteView 里既有的写法一致（`(try? …) ?? nil`），
        // 别在这里另造 `try?` 的组合 —— 见 VoiceProfileStore 的编译器崩溃注释。
        let activeChannel = (try? environment.apiConfigs?.activeConfig()) ?? nil
        items.append(Check(
            id: "channel",
            title: "渠道",
            detail: configs.isEmpty
                ? "还没配渠道 —— 聊天会提示「请先配置API」"
                : "已配 \(configs.count) 条，启用 \(enabledChannels) 条" + (activeChannel == nil ? "（当前没有启用中的渠道）" : ""),
            ok: activeChannel != nil
        ))

        // ② 三条功能线路（没绑定就是跟随当前渠道 —— 提示而不是报错）
        for purpose in [FeaturePurpose.image, .tts, .embedding] {
            let resolution = (try? environment.apiConfigs?.resolve(purpose: purpose)) ?? nil
            let bound = resolution?.isBound == true
            items.append(Check(
                id: "route-\(purpose.rawValue)",
                title: "\(purpose.title)线路",
                detail: bound ? "已单独绑定渠道" : "跟随当前渠道（若该渠道不擅长\(purpose.title)，建议单独绑一条）",
                ok: bound
            ))
        }

        // ③ 技能 / 世界书 / 记忆（引擎侧是否真的有东西可用）
        if let database = environment.database {
            let skills = SkillRepository(database: database).counts()
            items.append(Check(
                id: "skills",
                title: "技能",
                detail: skills.all == 0
                    ? "还没导入 —— 模型调用 load_skill 会得到「未找到技能」"
                    : "\(skills.all) 个，启用 \(skills.enabled) 个",
                ok: skills.enabled > 0
            ))

            let activeBook = WorldbookRepository(database: database).activeGlobalBook()
            items.append(Check(
                id: "worldbook",
                title: "世界书",
                detail: activeBook.map { "生效：\($0.name)（\($0.entryCount) 条）" }
                    ?? "没有启用的世界书 —— 设定不会注入",
                ok: activeBook != nil
            ))
        }

        if let counts = environment.memoryRepo?.counts() {
            items.append(Check(
                id: "memory",
                title: "记忆",
                detail: counts.active == 0
                    ? "还没有会进提示词的记忆（聊几轮后会有）"
                    : "会进提示词 \(counts.active) 条 / 共 \(counts.total) 条",
                ok: counts.active > 0
            ))
        }

        // ④ 权限（复用系统连接页的读数）
        let capabilities = SystemConnectionsView.read()
        let available = capabilities.filter { $0.state != .unavailable }
        let granted = available.filter { $0.state == .granted }.count
        let pending = available.filter { $0.state == .notDetermined }.count
        if !available.isEmpty {
            items.append(Check(
                id: "permissions",
                title: "系统权限",
                detail: "已授权 \(granted)/\(available.count)"
                    + (pending > 0 ? "（\(pending) 项还没申请过）" : ""),
                ok: granted == available.count
            ))
        }

        return items
    }

    // MARK: - 第一次用

    private func quickStartSection(_ c: YNTheme.Palette) -> some View {
        Section {
            step(1, "配一条渠道", "填服务商、API Key 与模型。Key 只进系统钥匙串，不写数据库、不进备份（备份导出的是表数据，不含钥匙串）。", c)
            NavigationLink { ChannelListView() } label: { linkRow("去「渠道配置」", c) }

            step(2, "决定四条用途线路", "对话 / 生图 / 朗读 / 向量嵌入可以各走一条渠道与模型；不确定就都跟随当前渠道。", c)
            NavigationLink { FeatureRouteView() } label: { linkRow("去「用途线路」", c) }

            step(3, "选一位角色开聊", "到「通讯录」选角色；聊天页输入框下方会显示当前用的是哪个模型。", c)
        } header: {
            Text("第一次用：三步")
        } footer: {
            Text("没有可用渠道时，发消息会直接提示「请先配置API」，不会静默失败。")
        }
        .searchFilter(query, keywords: ["开始", "上手", "第一次", "配置", "API", "key"])
    }

    // MARK: - 角色与角色卡

    private func companionSection(_ c: YNTheme.Palette) -> some View {
        Section {
            bullet("建角色有两条路", "通讯录右上「+」→ 自己写人设，或者**导入角色卡**（PNG 内嵌 `chara` / Tavern V1–V3 JSON——引擎早就能解析，这是它第一次被用起来）。", c)
            bullet("导入前先预览", "卡片字段会逐条摊开并写明落位；卡片自带的**世界书**可以一并导入，导入后归这个角色所有。", c)
            bullet("开场白不会被保存", "`companions` 表没有开场白列（两端都没有）——导入页会显示它并给你一键复制，你得自己贴成第一条消息。", c)
            bullet("改人设 / 导出", "通讯录左滑编辑；编辑页底部可**导出 Tavern V2 JSON**（复制或存成文件），页脚写明了四处已知损失。", c)
        } header: {
            Text("角色与角色卡")
        } footer: {
            Text("只有**引擎真的会读**的字段才摆在编辑页里（名字/年龄/人设/说话风格/背景/原始提示词/自定义指令），页脚逐条写清每条会变成什么。")
        }
        .searchFilter(query, keywords: ["角色", "人设", "角色卡", "导入角色", "编辑", "头像"])
    }

    // MARK: - 上下文

    private func contextSection(_ c: YNTheme.Palette) -> some View {
        Section {
            bullet("长按任意一条回复 → 「本轮收据」", "看这一轮模型到底收到了什么：材料片段与字数、下发了哪些工具、哪些被跳过及原因、供应商回执的 token。", c)
            bullet("「跳过与说明」是最有用的一节", "「它怎么忘了」通常不是记性问题，而是某一段根本没送进去 —— 收据会直接写出来。", c)
            bullet("两种口径不要相加", "本机估算按字数、供应商回执是真实 token，含缓存命中等差异，只能分别看。", c)
            NavigationLink { TurnReceiptView(receipt: nil) } label: { linkRow("去「上下文与收据」（含历史条数、记忆注入上限两个选项）", c) }
        } header: {
            Text("模型每轮看了什么")
        }
        .searchFilter(query, keywords: ["上下文", "账本", "收据", "token", "材料", "降级"])
    }

    // MARK: - 记忆

    private func memorySection(_ c: YNTheme.Palette) -> some View {
        Section {
            bullet("短期 vs 长期", "短期（WORKING）每回合都注入；长期按相关度召回，不是每回合都带。", c)
            bullet("「不再注入」是删过或过期的", "它们既不注入也不召回 —— 这是「它忘了」最常见的另一半答案。", c)
            bullet("误删可以恢复", "已删除条目**左滑**恢复；但恢复不改变有效期，过期的仍不会进提示词。", c)
            NavigationLink { MemoryView() } label: { linkRow("去「记忆」", c) }
        } header: {
            Text("记忆")
        }
        .searchFilter(query, keywords: ["记忆", "召回", "长期", "短期", "语义", "索引"])
    }

    // MARK: - 技能

    private func skillSection(_ c: YNTheme.Palette) -> some View {
        Section {
            bullet("技能 = 一段操作说明", "平时不占上下文；模型需要时用 `load_skill` 按需加载。", c)
            bullet("导入方式：粘贴 SKILL.md", "frontmatter 写 name / description，正文写怎么做。也可用页面里的示例模板。", c)
            bullet("禁用 = 模型看不到", "既不进技能目录，也不回应 `load_skill`；正文仍留在本机。", c)
            NavigationLink { SkillLibraryView() } label: { linkRow("去「技能」", c) }
        } header: {
            Text("技能")
        }
        .searchFilter(query, keywords: ["技能", "skill", "工具", "插件"])
    }

    // MARK: - 世界书

    private func worldbookSection(_ c: YNTheme.Palette) -> some View {
        Section {
            bullet("世界书 = 按关键词注入的设定", "命中关键词的条目进入提示词；标「常驻」的不看关键词，总是注入。", c)
            bullet("引擎只取第一本启用的", "同时启用多本时只有一本生效，页面会显示是哪一本，并可一键只留它。", c)
            NavigationLink { WorldbookLibraryView() } label: { linkRow("去「世界书」", c) }
        } header: {
            Text("世界书")
        }
        .searchFilter(query, keywords: ["世界书", "lorebook", "条目", "关键词", "注入"])
    }

    // MARK: - 朗读

    private func voiceSection(_ c: YNTheme.Palette) -> some View {
        Section {
            bullet("朗读走独立的语音线路", "在「用途线路 → 朗读」里绑定语音渠道与音色；页面里可以直接**试听**。", c)
            bullet("每个角色可以有自己的音色", "留空 = 用全局音色；填了则该角色优先。", c)
            bullet("自动朗读默认关", "打开后只念**助手的新文本回复**（表情、图片、历史都不会念）。", c)
        } header: {
            Text("朗读")
        }
        .searchFilter(query, keywords: ["朗读", "语音", "TTS", "音色", "播放"])
    }

    // MARK: - 权限与隐私


    // MARK: - 群聊（第 277 轮）

    private func groupSection(_ c: YNTheme.Palette) -> some View {
        Section {
            bullet("群聊怎么说话", "你发一句，群里每个角色会**依次**回应，彼此能看到对方的发言。不是同时抢话。", c)
            bullet("谁先开口", "每轮会轮转 —— 上一轮排在前面的挪到队尾。所以不会永远同一个人先说话。", c)
            bullet("怎么建群", "左滑抽屉「走廊」→ 群聊 → 建一个群。至少选 2 位角色。", c)
            bullet("删群会怎样", "群和里面的消息一起消失，**成员角色本身不受影响**。", c)
            NavigationLink { GroupListView() } label: { linkRow("去「群聊」", c) }
        } header: {
            Text("群聊")
        } footer: {
            Text("群聊的记忆走群组作用域（`GROUP`），不会混进某个角色的私聊记忆里。")
        }
        .searchFilter(query, keywords: ["群聊", "多人", "群组", "轮转", "建群"])
    }

    // MARK: - 导入与迁移（第 277 轮）

    private func importSection(_ c: YNTheme.Palette) -> some View {
        Section {
            bullet("从 ChatGPT / Claude 导入", "支持它们的 `conversations.json` 导出，也支持 `**User:**` / `用户:` 这类标记的纯文本。选完文件先预览，再决定导哪些。", c)
            bullet("从 Aru 导入", "`.polarisarchive` 整包迁移：协作者、全部对话、条目记忆、世界书。这个是真正的「换 App」。", c)
            bullet("导入是追加，不是覆盖", "不会删除任何已有记录。目标角色已有消息时，新消息按时间排进去。", c)
            bullet("予念自己的备份", "予念自己的备份是自设口令加密的（我 → 数据与备份）。与上面的「导入别人的」是两件事。", c)
        } header: {
            Text("导入与迁移")
        } footer: {
            Text("所有导入都只在本机进行，文件不会上传到任何地方。")
        }
        .searchFilter(query, keywords: ["导入", "迁移", "ChatGPT", "Claude", "Aru", "备份", "archive"])
    }

    // MARK: - 外观（第 277 轮）

    private func appearanceSection(_ c: YNTheme.Palette) -> some View {
        Section {
            bullet("字号与明暗", "我 → 外观与字号：浅色 / 深色 / 跟随系统，四档聊天字号。", c)
            bullet("气泡外观", "我 → 气泡外观：材质（柔和/半磨砂/轻玻璃）、圆润度、鼓胀、宽度、浮起感。带实时预览，调完直接生效。", c)
            bullet("会话列表的层级", "上排是标题与时间，下排是预览与条数。这样一眼能看出「最后说了什么」和「聊了多久」。", c)
            bullet("聊天页的「谁答的」", "助手回复头下会显示模型名；跑过工具调用时还会显示轮数。要看细节长按那条回复 → 本轮收据。", c)
            NavigationLink { AppearanceCustomizeView() } label: { linkRow("去「气泡外观」", c) }
        } header: {
            Text("外观")
        } footer: {
            Text("配色跟随系统语义色 —— 浅色深色由系统切换，不自造色板。")
        }
        .searchFilter(query, keywords: ["外观", "气泡", "字号", "深色", "浅色", "圆角", "材质", "主题"])
    }

    private func privacySection(_ c: YNTheme.Palette) -> some View {
        Section {
            bullet("系统连接页有三个维度", "① 系统授权（相机/麦克风/相册…）② 模型可见性（这条能力对应的工具要不要给模型看）③ 写入确认（写操作要不要先问你）。", c)
            bullet("写入确认默认开", "模型要写剪贴板 / 打开链接 / 发通知 / 存记忆时，聊天页会弹确认卡，你点允许它才做。", c)
            bullet("Key 与备份", "API Key 只进钥匙串；备份是自设口令加密的，口令不存本机。", c)
            NavigationLink { SystemConnectionsView() } label: { linkRow("去「系统连接」", c) }
        } header: {
            Text("权限与隐私")
        } footer: {
            Text("关掉某个工具集后，模型**完全看不到**它（不是「看得到但用不了」）。")
        }
        .searchFilter(query, keywords: ["权限", "隐私", "授权", "钥匙串", "安全", "确认"])
    }

    // MARK: - 遇到问题

    private func troubleshootingSection(_ c: YNTheme.Palette) -> some View {
        Section {
            bullet("有的模型不出思考过程", "只有会返回 `reasoning_content` 的模型才有；换模型就会时有时无，这是模型差异而不是故障。", c)
            bullet("它说「未找到技能 X」", "多半是正文被改过、哈希与索引不一致 —— 技能详情页的「完整性校验」会直接标出来。", c)
            bullet("时间说得不对", "注入的时段是**粗分的**（凌晨/清晨/上午…），模型常照着它自己补一个具体钟点。诊断页「模型看到的时间」可以核对注入的原文。", c)
            bullet("回复很长但断了", "已在第 205 轮修掉：一回合只提交一次，多轮叙述的正文不会再丢前面几轮。", c)
        } header: {
            Text("遇到这些先看哪儿")
        }
        .searchFilter(query, keywords: ["问题", "故障", "排查", "报错", "不能", "失败"])
    }

    // MARK: - 诊断

    private func diagnosticsSection(_ c: YNTheme.Palette) -> some View {
        Section {
            bullet("诊断页是取证面", "数据库路径、SDK 构建标记、渠道、人设、模型看到的时间、发给模型的工具名都在那里。", c)
            bullet("用量页", "按日与按角色的 token 统计（供应商回执口径）；从这一版开始才有记录。", c)
            NavigationLink { DiagnosticsView() } label: { linkRow("去「诊断」", c) }
            NavigationLink { UsageStatsView() } label: { linkRow("去「用量」", c) }
        } header: {
            Text("想确认状态")
        }
        .searchFilter(query, keywords: ["诊断", "状态", "自检", "日志", "版本"])
    }

    // MARK: - 组件

    private func step(_ index: Int, _ title: String, _ detail: String,
                      _ c: YNTheme.Palette) -> some View {
        HStack(alignment: .top, spacing: YNTheme.Space.sm) {
            Text("\(index)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(c.accent)
                .frame(width: 18, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(c.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    private func bullet(_ title: String, _ detail: String, _ c: YNTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline)
            Text(detail)
                .font(.caption)
                .foregroundStyle(c.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private func linkRow(_ title: String, _ c: YNTheme.Palette) -> some View {
        Label(title, systemImage: "arrow.turn.down.right")
            .font(.subheadline)
            .foregroundStyle(c.accent)
    }
}

// MARK: - 指南搜索

/// 让一节内容按搜索词显示/隐藏。
///
/// ## 为什么用 ViewModifier 而不是在 body 里 if
///
/// 十几节内容各自带 `NavigationLink` 与 `bullet`，在一处写 `if` 会让
/// 整个 `List` 的类型推断爆掉（这个仓库多次栽在复杂表达式上）。
/// 每节自己声明自己的关键词，加新节时只改那一处。
private struct SearchFilter: ViewModifier {
    let query: String
    let keywords: [String]

    func body(content: Content) -> some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            content
        } else {
            let hit = keywords.contains { $0.localizedCaseInsensitiveContains(trimmed) }
            // 不匹配时留一个空 Group —— 不能返回 `EmptyView()` 之外的东西，
            // 否则 `List` 会多出一行不可见的空隙。
            if hit { content } else { EmptyView() }
        }
    }
}

extension View {
    /// 这一节的关键词。搜不到就整节隐藏。
    ///
    /// 关键词要**包含用户可能想到的说法**（"主题" / "字号" 都指向外观），
    /// 只写节标题的话搜索基本没用。
    func searchFilter(_ query: String, keywords: [String]) -> some View {
        modifier(SearchFilter(query: query, keywords: keywords))
    }
}
