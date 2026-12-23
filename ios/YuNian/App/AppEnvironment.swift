import Foundation
import UIKit
import os
import Combine   // ObservableObject / @Published

/// 应用级依赖装配 —— 对应 Android 侧 `YuNianApplication` 的 `ServiceRegistry` 绑定部分。
///
/// 启动顺序（与 Rust 的期望一致）：
///   1. 解析路径（Application Support）
///   2. 打开数据库（建立/校验 v45 基线）
///   3. 构造回调宿主（stores / tool host / sink / 签名器）
///   4. 用 `AgentGlobalConfig` 构造 `AgentRuntime`
///   5. 注入签名器，并下发 settings / credentials
@MainActor
final class AppEnvironment: ObservableObject {

    static let shared = AppEnvironment()

    private let log = Logger(subsystem: "com.yunian.ai", category: "app")

    @Published private(set) var database: YuNianDatabase?
    @Published private(set) var stores: AgentStores?
    @Published private(set) var companions: CompanionRepository?
    @Published private(set) var messages: MessageRepository?
    /// API 配置（M3 最小读实现）—— 用于 PARTNER 门控与自检面板。
    @Published private(set) var apiConfigs: ApiConfigRepository?
    /// 表情可用标签（供 `builtin_send_sticker` 精确匹配校验）。
    @Published private(set) var stickerTags: StickerTagProvider?
    /// 记忆读侧仓储（M3 记忆设置界面用）。
    @Published private(set) var memoryRepo: MemoryRepository?
    /// 标签数量摘要（自检面板用）。
    @Published private(set) var stickerTagsSummary: String = "—"
    /// 表情**张数**（`我` 页「表情库」那行的徽标用）。
    ///
    /// ⚠️ 第 226 轮：原先那行显示的是 `stickerTagsSummary`（**标签数**），
    /// 而它只在 `syncRuntimeConfig()` 里被赋值 —— 那个函数只在「发消息前 / 改渠道后 /
    /// 改线路后」调用，**启动时不调用** ✗。于是刚开机会显示 `—`，
    /// 发过一条消息才变正常（用户原话："有时候正常有时候不正常"）。
    ///
    /// 现在：`nil` 表示"还不知道"，由 `refreshStickerSummary()` 按需取真值，
    /// 并在 `boot()` 结束时、以及界面出现时各刷一次。
    @Published private(set) var stickerCount: Int?
    /// 实际标签列表（自检面板展开显示；下发给 Rust 的就是这批）。
    @Published private(set) var stickerTagList: [String] = []
    @Published private(set) var runtime: AgentRuntime?
    @Published private(set) var streamSink = AgentStreamSinkImpl()
    @Published private(set) var toolHost = AgentToolHostImpl()
    @Published private(set) var signatureProvider = AgentSignatureProviderImpl()

    @Published private(set) var startupError: String?
    @Published private(set) var resolvedFTSVersion: String = "unknown"

    /// 当前下发给 Rust 的 settings / credentials，供自检面板显示（不含密钥明文）。
    @Published private(set) var settingsSummary: String = "—"
    @Published private(set) var credentialsSummary: String = "—"
    /// 从服务端拉到的模型列表（`ApiProbe.fetchModels`）。
    @Published private(set) var serverModels: [String] = []
    /// 拉取结果的一句话说明（含失败原因）。
    @Published private(set) var modelsMessage: String?
    /// 是否正在拉取。
    @Published private(set) var modelsLoading = false
    /// 最近一次拉取是否属于「该服务商不支持列表查询」。
    ///
    /// ⚠️ 第 108 轮加。这是**正常分支,不是故障**,UI 据此不标红，
    /// 并提示改走「手动填模型名 + 测试连接」。
    @Published private(set) var modelsNotSupported = false
    /// 安全基线播种结果（keywords / quiz_questions 各写入多少行）。
    @Published private(set) var securitySeedSummary: String = "—"
    /// 内容过滤是否已装载（对应 Android 的 `ContentFilter.initialize`）。
    @Published private(set) var contentFilterReady: Bool = false
    /// 上次数据库维护的结果摘要（对应 Android 的 `DataCleanupManager`）。
    @Published private(set) var maintenanceSummary: String = "—"
    /// 本次打开补发了多少条角色留言（第 277 轮，供界面如实显示"补上了 N 条"）。
    @Published private(set) var proactiveSummary: String?

    private var didBoot = false
    // ⚠️ 初始值也走 currentSettings()，与 boot()/syncRuntimeConfig() 同一来源
    private var settings: AgentSettings

    private init() {
        settings = AgentSettings.withSystemTimezone()
        settings.workingMemoryLimit = 200
        settings.imageGenRules = ImageGenProtocol.defaultPrompt
    }

    /// 幂等启动；失败时把原因暴露给 UI（不 crash —— 首启失败要有可读提示）。
    /// 启动时打一行**几何诊断**（第 224 轮）。
    ///
    /// ## 为什么需要它
    /// 真机上出现"内容被裁"（标题缺字、右列被切、头像缺角），
    /// 而本地**没有任何办法看渲染结果**：
    /// - 没有 Mac / 模拟器；
    /// - `idevicescreenshot` 需要 Developer Disk Image，而 DDI 没挂载；
    /// - 用户截图只能靠人肉回传，且容易拍到旧版本。
    ///
    /// 但 `idevicesyslog` **是通的**（不需要 DDI）—— 所以让 App 自己把
    /// 屏幕 / 窗口 / 安全区几何报出来，我在 WSL 里读日志即可判断
    /// "窗口是不是比屏幕宽"这类根因。
    ///
    /// 注意：`UIScreen.main` 在新系统上已不推荐，这里优先用 `UIWindowScene.screen`。
    private func logGeometry() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        let screen = scene?.screen
        log.notice("""
            geometry idiom=\(UIDevice.current.userInterfaceIdiom.rawValue, privacy: .public) \
            screenBounds=\(String(describing: screen?.bounds), privacy: .public) \
            nativeBounds=\(String(describing: screen?.nativeBounds), privacy: .public) \
            scale=\(screen?.scale ?? 0, privacy: .public) \
            windowFrame=\(String(describing: window?.frame), privacy: .public) \
            windowBounds=\(String(describing: window?.bounds), privacy: .public) \
            safeArea=\(String(describing: window?.safeAreaInsets), privacy: .public) \
            sceneBounds=\(String(describing: scene?.coordinateSpace.bounds), privacy: .public) \
            sceneCount=\(scenes.count, privacy: .public)
            """)
    }

    func boot() {
        guard !didBoot else { return }
        didBoot = true
        logGeometry()

        do {
            let dbURL = try AppPaths.databaseURL()
            let database = try YuNianDatabase(databaseURL: dbURL)
            let stores = AgentStores(database: database)
            let companions = CompanionRepository(database: database)
            let messages = MessageRepository(database: database)
            let apiConfigs = ApiConfigRepository(database: database)
            let memoryRepo = MemoryRepository(database: database)

            AppPaths.excludeDiagnosticsFromBackup()

            // settings：必须带 timezone，否则 Rust 的时间感知退化为 UTC（文档 §4.2 的 R8）
            //
            // ⚠️ 键集合必须与 Android `buildSettingsJson` 一致：role / timezone /
            // working_memory_limit /（条件）image_gen_rules。
            // **不要**加 `session_id` —— Android 无此键，多发会让 Rust 往
            // system prompt 注入一行「会话ID：」，两端提示词就此分叉。（曾误加过，已删。）
            // ⚠️ 第 105 轮补两个漏发的键。上一版到这里就停了，
            // 而 Kotlin 的 buildSettingsJson 四键全发（role / timezone /
            // working_memory_limit / image_gen_rules）：
            //   · imageGenRules 缺失 → Rust 的 setting_str("image_gen_rules")
            //     返回 None，**生图协议的提示词文本整块消失**，模型不知道
            //     [[生图: 描述]] 这个语法，用户要图时它不会输出该标记。
            //   · workingMemoryLimit 缺失 → 退回 Rust 默认值（恰好也是 200，
            //     所以此前无症状，但那是巧合不是等价）。
            settings = currentSettings()
            //
            // owner_name 是**有意的跨端分歧**：Android 从不发它，iOS 因「用户昵称」
            // 功能而多注入一行「群主：{昵称}」。详见 AgentSettings.ownerName 注释。
            // 若要对齐 Android，删掉下一行即可（功能保留，仅不注入提示词）。
            settings.ownerName = KeychainStore.string(for: KeychainStore.Key.ownerName)

            // credentials：Rust 无法解密库里的 apiKey（Tink 密文），必须由宿主传明文
            //
            // ⚠️ 第 187 轮：boot 也必须按配置解析 key。
            // 上一版我漏了这一处（CI 报 "missing argument for parameter 'apiKey'"）——
            // 它是**启动路径**，`pushCredentials` 是回合前路径，两者都要改。
            // 只改后者的话，冷启动到第一回合之间 credentials 是错的
            // （读的是旧单槽，可能为空或属于别家配置）。
            //
            // `apiConfigs` 此处是 boot 内的局部变量（L84），到 L150 才赋给 self ——
            // 所以这里直接用局部那个，不必等 self 就绪。
            let bootConfig = (try? apiConfigs.activeConfig()) ?? nil
            let credentials = AgentCredentials.fromKeychain(
                isPartner: bootConfig?.provider == "PARTNER",
                apiKey: KeychainStore.resolvedAPIKey(configId: bootConfig?.id)
            )

            let config = AgentGlobalConfig(
                dbPath: dbURL.path,
                deviceId: DeviceIdentity.deviceId,
                settingsJson: settings.jsonString(),
                stickers: [],
                credentialsJson: credentials.jsonString(),
                // ⚠️ **不能传 nil** —— 这是本次修复的关键。
                //
                // `orchestrator` 为 nil 时，Rust `agent.rs` 里两处 `if let Some(orchestrator)`
                // 都不成立，后果是：
                //   1. 1091 行：用户上下文前缀不注入 → 丢 `[当前时间]` / `[对话轮数]` / `[近期记忆]`
                //   2. 1186 行：**system prompt 完全不组装** → `request.system_prompt` 保持空
                // 也就是回合在没有任何人设/环境上下文的情况下跑，模型只看到历史。
                //
                // Android 侧 `AgentFacade.runtime()` 传的是真实的
                // `promptOrchestrator(context)`，从来不是 nil。
                //
                // 构造链（三个构造函数都由 UniFFI 暴露，`ios/Generated/LianyuAgent.swift`）：
                //   MemorySelector(store:) ← AgentStores 实现 MemoryStore
                //   SkillSelector(store:)  ← AgentStores 实现 SkillStore
                //   PromptOrchestrator(memory:skill:) ← 上面两者
                // memory / skill 两个参数本身可为空（空选择器时对应层不产出），
                // 但**编排器本身必须存在**。
                orchestrator: PromptOrchestrator(
                    memory: MemorySelector(store: stores),
                    skill: SkillSelector(store: stores)
                )
            )
            let runtime = AgentRuntime(config: config)

            // PARTNER 通道签名（fail-closed：未注入时 Rust 会拒绝发送 PARTNER 请求）
            runtime.setSignatureProvider(provider: signatureProvider)

            self.database = database
            self.stores = stores
            self.companions = companions
            self.messages = messages
            self.apiConfigs = apiConfigs
            self.stickerTags = StickerTagProvider(database: database, stores: stores)
            self.memoryRepo = memoryRepo
            self.runtime = runtime

            // 启动就把「表情张数」问出来 —— 不能让界面等某次 `syncRuntimeConfig()`
            // 的副作用（那正是"刚开机显示 —、发过消息才正常"的成因）。
            refreshStickerCount()

            // 通知设置也要启动就位：角标与"回复完成提醒"都以它为准，
            // 晚一步就出现"设置里关着、行为上还开着"。
            loadNotificationSettings()
            Task { await refreshBadge() }

            // 装配工具目录（记忆工具 + load_skill）并注册执行器。
            // 必须在 runtime 就绪后、且 ChatSession 发送前完成。
            AgentToolCatalog.install(
                memory: MemorySelector(store: stores),
                skill: SkillSelector(store: stores),
                host: toolHost
            )

            // ⚠️ 第 119 轮：注册 `sticker_pick` —— Rust builtin_send_sticker 的预选回调。
            // 不注册的后果链：Rust 调 execute("sticker_pick") 拿不到 handler
            // → 预选失败 → 因"表情库为空时 allow_passthrough=false"
            //   （agent.rs:455-459）→ 直接告诉模型"没有可用表情包，改用文字"
            // → 用户永远收不到表情，且**不报错**。
            // 这是发送侧最后一环：标签表（第 100 轮前的 stickers 下发）→
            // 预选（本轮）→ 事件落地（ChatSession.applyEvents）。
            toolHost.register("sticker_pick") { argsJson, _ in
                StickerToolBridge(database: database).pick(argumentsJson: argsJson)
            }

            // MCP 工具（第 289 轮，B10）：先按缓存同步装配，再后台联网刷新启用的服务。
            // 必须在 `AgentToolCatalog.install` 之后 —— MCP 工具是追加到目录上的。
            MCPToolBridge.sync(host: toolHost, repository: apiConfigs)
            Task { await MCPToolBridge.refreshAll(host: toolHost, repository: apiConfigs) }

            // 首启播种：Rust 的 load_companion 会按 id 读 companions；
            // 没有伴侣行就无法进行带人设的回合（Rust 返回 Err）。
            seedDefaultCompanionIfNeeded(companions)

            // 保证有一条启用的 api_configs 行 —— Rust 的关键路径依赖它
            // （load_api_config 无行时报「无可用 API 配置」，第 40 轮发现的缺口）。
            // 已有可用配置时不动，避免覆盖用户在别处的设置。
            try? ensureActiveApiConfig()

            // 安全基线（keywords / quiz_questions）—— 对应 Android 的
            // SecurityDataSeeder.seedIfEmpty()：表非空则跳过，因此可重复调用。
            securitySeedSummary = (try? SecuritySeedLoader.seedIfEmpty(database)) ?? "播种失败"

            // 内置聊天工具协议技能（builtin_chat_tool_protocol）。
            //
            // ⚠️ 这不是可选项：Rust 的 L4 技能层要求 agent_skills 里存在这一行，
            // 否则「必须用 emit_bubble 输出气泡」的协议注不进 system prompt，
            // 模型工具调用积极度不足。Android 由 BuiltinChatSkillPlugin 播种；
            // 由 Tools/generate_builtin_skill_seed.py 从源码程序化提取。
            let skillSeeded = BuiltinChatToolSkill.seed(into: stores)
            log.info("内置聊天协议技能种子：\(skillSeeded ? "成功" : "失败", privacy: .public)")

            // 内容过滤：编译过滤正则（对应 Android ContentFilter.initialize）
            contentFilterReady = ContentFilter.shared.load()
            let filterStats = ContentFilter.shared.stats
            log.info("内容过滤：正则 \(filterStats.patterns) 条（编译失败 \(filterStats.failed)）")

            // 数据库维护：对应 Android DataCleanupManager.cleanupIfNeeded ——
            // 距上次不足 24 小时会自行跳过，因此可在每次启动时安全调用。
            // Android 侧由 WorkManager 每日触发；iOS 侧的 BGTaskScheduler 等价物属 M5。
            let maintenance = DatabaseMaintenance.runIfNeeded(database: database, messages: messages)
            maintenanceSummary = maintenance.summary
            self.resolvedFTSVersion = database.resolvedFTSVersion

            settingsSummary = settings.jsonString()
            refreshCredentialsSummary()
            AppPaths.excludeDiagnosticsFromBackup()

            // 本机自动备份（B9）：打开 App 时补做 —— iOS 没有可靠的后台定时，
            // 语义必须如实：距上次成功不足间隔就跳过，不是"后台每天跑"。
            // 放 detached 队列：全表序列化 + PBKDF2 + AES 不该阻塞首屏。
            if let repo = self.apiConfigs {
                let db = database
                Task.detached(priority: .utility) {
                    AutoBackupService.runIfDue(database: db, repo: repo)
                }
            }

            // 角色主动留言（B11 / 第 277 轮）：打开 App 时补发到期的留言。
            // 语义必须诚实：iOS 不能后台跑模型，补的那一句此刻才生成、落进会话，
            // 并标注原本想说的时刻（见 ProactiveAutomation 的文档）。
            // `Task {}` 继承主 actor（编排要读 @MainActor 的状态）；真正的模型生成
            // 在 ChatSession.send 内部切到 turnQueue 后台线程，不会阻塞首屏。
            Task { [weak self] in
                guard let self else { return }
                let delivered = await ProactiveCatchUpService.runIfDue(environment: self)
                if delivered > 0 {
                    self.proactiveSummary = "补上了 \(delivered) 条角色留言"
                }
            }

            log.info("启动完成：schema v\(YuNianSchema.version) / FTS \(database.resolvedFTSVersion, privacy: .public) / 硬件签名 \(SecureEnclaveSigner.isHardwareBacked)")
        } catch {
            let description = (error as? YuNianDatabase.BootstrapError)?.description
                ?? String(describing: error)
            startupError = description
            log.error("启动失败：\(description, privacy: .public)")
        }
    }

    // MARK: - 便捷访问

    /// 默认伴侣。
    ///
    /// 写成计算属性而不是在视图里直接 `try? repo?.fetchDefault()` ——
    /// 后者会得到 `Companion??`（可选链 + 返回可选 + try? 叠加），
    /// `if let` 只解开一层，编译期看不出、运行期表现为「拿不到伴侣」。
    var defaultCompanion: CompanionRepository.Companion? {
        guard let companions else { return nil }
        return try? companions.fetchDefault()
    }

    /// 当前下发给引擎的角色枚举（`settings.role`）。
    ///
    /// 存在的理由与 `defaultCompanion` 一样：宿主侧重算提示词材料时
    /// （见 `ContextProbe`）必须拿到**与 Rust 同一份** role ——
    /// Rust 从 `settings_json.role` 读（默认 `GIRLFRIEND`），这里要保持一致，
    /// 否则收据里的「L1 人设」片段与模型实际收到的不一样。
    var agentRole: String {
        settings.role ?? "GIRLFRIEND"
    }

    // MARK: - 播种

    /// 首启播种默认伴侣。
    ///
    /// 逻辑在 `DefaultCompanionSeeder`（对应 Android 的同名类），
    /// 人设内容来自 `YuNianSeed`（由 `Tools/generate_seeds.py` 从 `RolePresets.kt` 生成）。
    /// 注意 `deleted_by_user` 语义：用户删过默认伴侣后不再自动重建。
    private func seedDefaultCompanionIfNeeded(_ repo: CompanionRepository) {
        DefaultCompanionSeeder.seedIfNeeded(repo)
    }

    // MARK: - 运行时更新

    /// 设置 API Key 并立即下发给 Rust。
    /// 这是 M2 阶段的最小凭证入口；M3 会接上完整的 `api_configs` 管理界面。
    ///
    /// ⚠️ 除了写 Keychain，还必须写一条启用的 `api_configs` 行 ——
    /// Rust 的 `load_api_config` 需要它提供 provider / baseUrl / model，
    /// 否则每个回合都报「无可用 API 配置」。详见 `ApiConfigRepository.upsertActiveConfig`。
    func setAPIKey(_ key: String, provider: String = "OPENAI", model: String? = nil) throws {
        // ⚠️ 第 186 轮：改成**先建/更新配置行，再往那一行自己的槽写 key**。
        // 旧版顺序反了（先写全局槽再建行），且只有一个全局槽 ——
        // 于是多配置切换时 key 换不了。
        try ensureActiveApiConfig(provider: provider, model: model)

        let slot = try apiConfigs?.activeConfig().map { KeychainStore.Key.apiKeyFor($0.id) }
        if key.isEmpty {
            if let slot { KeychainStore.remove(slot) }
            KeychainStore.remove(KeychainStore.Key.apiKey)   // 旧槽一并清，避免残留
        } else if let slot {
            try KeychainStore.set(key, for: slot)
        } else {
            // 极端情况：拿不到配置 id（例如无任何可用预设、建不出行）——
            // 退回旧单槽，至少不把用户刚输入的 key 丢掉。
            try KeychainStore.set(key, for: KeychainStore.Key.apiKey)
        }
        pushCredentials()
    }

    /// 写入某条配置的**额外** API Key（多密钥轮换）。
    ///
    /// 与主 key 同样只进 Keychain，不落库明文
    /// （`api_configs.extraApiKeys` 列在 iOS 上恒为空串，理由同 `apiKey`）。
    /// 多个 key 用**逗号或换行**分隔；Rust 侧按逗号 split 并 trim，
    /// 所以这里统一转成逗号分隔再存。
    func setExtraAPIKeys(_ keys: String, configId: Int64) {
        let slot = KeychainStore.Key.extraApiKeysFor(configId)
        let normalized = keys
            .split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: ",")

        if normalized.isEmpty {
            KeychainStore.remove(slot)
        } else {
            try? KeychainStore.set(normalized, for: slot)
        }
        pushCredentials()
    }

    /// 某条配置额外密钥的**数量**（不回显内容）。
    ///
    /// 刻意只给数量：界面没有必要把密钥再显示出来，
    /// 而"配了几个"是需要让用户知道的（轮换是否真的生效）。
    func extraAPIKeyCount(configId: Int64) -> Int {
        let raw = KeychainStore.string(for: KeychainStore.Key.extraApiKeysFor(configId)) ?? ""
        return raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .count
    }

    // MARK: - 服务商预设（读库）

    /// 界面上应该出现的服务商列表。
    ///
    /// 优先读库（尊重 `isVisible` / `sortOrder`），库为空或读失败时回退到
    /// 编译期种子 —— 保证界面在任何情况下都不是空白。
    func visibleApiPresets() -> [YuNianSeed.ApiProviderPreset] {
        if let fromDatabase = try? apiConfigs?.visiblePresets(), !fromDatabase.isEmpty {
            return fromDatabase
        }
        return YuNianSeed.apiProviderPresets
    }

    /// 服务商的中文显示名（预设里没有这个 provider 时回退到原值）。
    ///
    /// 界面上多处要它，此前每处各写一遍 `first { $0.provider == … }?.displayName ?? …`。
    /// 抽一处的直接理由：新增的「用途线路」页要显示四条线路各自的渠道名，
    /// 再抄第五遍就一定会有一处漏掉兜底分支。
    func displayName(forProvider provider: String) -> String {
        visibleApiPresets().first { $0.provider == provider }?.displayName ?? provider
    }

    // MARK: - 余额

    /// 余额查询结果。服务端大多不返回结构化余额，此时只看 `rawSubscription`。
    @Published private(set) var balance: BalanceInfo?
    @Published private(set) var balanceMessage: String?
    @Published private(set) var balanceLoading = false

    /// 查询当前启用渠道的余额。
    ///
    /// 与 `testConnection` 同一条线程约束：`ApiProbeService.queryBalance`
    /// 是同步阻塞调用（内部要循环打四个端点），**必须离开主线程**，
    /// 否则界面冻结 —— 那正是「测试连接卡几秒」的同款 bug。
    func queryBalance() async {
        balanceLoading = true
        balanceMessage = nil
        defer { balanceLoading = false }

        guard let config = try? apiConfigs?.activeConfig() else {
            balance = nil
            balanceMessage = "尚未选择供应商（或未填密钥）"
            return
        }
        let extraHeaders = ApiProbeService.authHeaders(
            provider: config.provider,
            apiKey: resolvedAPIKey(configId: config.id),
            partnerSession: KeychainStore.string(for: KeychainStore.Key.partnerToken),
            partnerClientId: KeychainStore.string(for: KeychainStore.Key.partnerClientId)
        )

        let result: Result<BalanceInfo, ApiProbeService.ProbeError> = await withCheckedContinuation { continuation in
            AgentHostThreading.turnQueue.async {
                continuation.resume(
                    returning: ApiProbeService.queryBalance(config: config, extraHeaders: extraHeaders)
                )
            }
        }

        switch result {
        case let .success(info):
            balance = info
            balanceMessage = info.rawSubscription ?? info.rawUsage
        case let .failure(error):
            balance = nil
            balanceMessage = error.description
        }
    }

    /// 读取某条配置的 API Key。
    ///
    /// ⚠️ 第 186 轮：实现**已下沉到 `KeychainStore.resolvedAPIKey`** ——
    /// Agent 层（`ApiProbeService`）也要用同一份规则，而它不该依赖
    /// AppEnvironment。这里只是保留一个语义清晰的转发入口，
    /// 避免 App 层各处再各写一遍"按配置优先、旧槽回退"。
    func resolvedAPIKey(configId: Int64?) -> String {
        KeychainStore.resolvedAPIKey(configId: configId)
    }

    /// 保证有一条启用的 `api_configs` 行（Rust 的关键路径依赖它）。
    ///
    /// ⚠️ 第 106 轮：`model` 显式传入时才允许覆盖已有行。
    /// 上一版只要有启用行就 return —— 用户改 provider 或 model 都**静默无效**，
    /// 日志还打"已创建启用配置"（其实早就有、没建新的），
    /// 症状是"我明明选了 Claude 怎么还是走 OpenAI"。
    func ensureActiveApiConfig(provider: String = "OPENAI", model: String? = nil) throws {
        guard let repo = apiConfigs else { return }
        let existing = try repo.activeConfig()
        let explicitModel = (model?.isEmpty == false) ? model! : nil

        // 已有可用配置且未显式传 model → 不动（可能是从别处配好的）
        if let existing, !existing.model.isEmpty, explicitModel == nil {
            return
        }
        // 从预设备里取该 provider 的默认 baseUrl / model
        let preset = YuNianSeed.apiProviderPresets.first { $0.provider == provider }
            ?? YuNianSeed.apiProviderPresets.first { $0.provider == "OPENAI" }
        guard let preset else { return }
        let finalModel = explicitModel ?? preset.model
        _ = try repo.upsertActiveConfig(
            provider: preset.provider,
            model: finalModel,
            baseUrl: preset.baseUrl,
            formatHint: preset.formatHint
        )
        if existing != nil {
            log.info("已更新启用配置：\(preset.provider, privacy: .public) / \(finalModel, privacy: .public)")
        } else {
            log.info("已创建启用配置：\(preset.provider, privacy: .public) / \(finalModel, privacy: .public)")
        }
    }

    // MARK: - PARTNER 会话：iOS 不接入（第 193 轮）
    //
    // 第 185 轮这里有过 `setPartnerSession(session:clientId:)`，
    // 是 PARTNER 会话（写 Keychain 的 partnerToken / partnerClientId）的
    // **唯一写入路径**。第 192 轮撤掉 UI 入口后它零调用方，本轮一并删除 ——
    // 这样"iOS 不接入 Clove 通道"就是**结构性**的：
    // 没有任何代码路径能在 iOS 上写出一份 PARTNER 会话。
    //
    // ## ⚠️ 但 partnerToken / partnerClientId 两个 Keychain 槽**没删**
    // 它们仍被两处读取：
    //   · `AgentCredentials.fromKeychain` —— 装配下发给 Rust 的凭证
    //   · `ApiProbeService.authHeaders` —— 探针的 PARTNER 分支
    // 删掉就要连带改 Swift↔Rust 的凭证契约，而那份契约与 Android 共用。
    //
    // ## ⚠️ 为什么不"彻底删干净"
    // `agent-native/src/` 的 Rust 源码是 **Android 与 iOS 共享的**：
    //   · `native_gateway.rs:936  fn inject_partner_signature(...)`
    //   · `D:\Project\予念\agent-native\src\` 下有同一套实现与其测试
    // Android 出厂的 `liblianyu_agent.so` 就是从这份 Rust 编的，
    // **删 Rust 的 PARTNER 支持会打断 Android 的 Clove 通道**。
    // 因此本轮只删 Swift 侧"iOS 自己"的那部分，不碰共用契约。

    /// 写入「你的称呼」。
    ///
    /// 返回是否真的写成功：Keychain 失败时**不更新**内存 settings、不下发 runtime，
    /// 调用方据此保留输入并给出可读提示（否则界面会显示"已保存"，重启又变回去）。
    /// 空串的语义是删除；`remove` 对「键不存在」幂等成功。
    @discardableResult
    func setOwnerName(_ name: String) -> Bool {
        if name.isEmpty {
            guard KeychainStore.remove(KeychainStore.Key.ownerName) else {
                log.error("删除称呼失败：钥匙串条目删不掉")
                return false
            }
        } else {
            do {
                try KeychainStore.set(name, for: KeychainStore.Key.ownerName)
            } catch {
                log.error("称呼写入钥匙串失败：\(error.localizedDescription, privacy: .public)")
                return false
            }
        }
        settings.ownerName = name.isEmpty ? nil : name
        runtime?.updateSettings(settingsJson: settings.jsonString())
        settingsSummary = settings.jsonString()
        return true
    }

    /// 从 Keychain 重新装配 credentials 并下发。
    ///
    /// ⚠️ 第 186 轮：key 改为按**当前启用配置**解析
    /// （`resolvedAPIKey(configId:)`），不再固定读旧单槽。
    private func pushCredentials() {
        guard let runtime else { return }
        // PARTNER 门控：只有当前启用配置是 PARTNER 时才下发 session / client_id。
        // 对应 Android `syncRuntimeConfig` 的 `if (isPartner) ... else null`。
        let config = (try? apiConfigs?.activeConfig()) ?? nil
        let isPartner = config?.provider == "PARTNER"
        let credentials = AgentCredentials.fromKeychain(
            isPartner: isPartner,
            apiKey: resolvedAPIKey(configId: config?.id),
            // 第 202 轮：多密钥此前恒不下发（fromKeychain 里写死 nil）。
            // 与主 key 同一套按配置寻址的规则。
            extraApiKeys: config.flatMap {
                KeychainStore.string(for: KeychainStore.Key.extraApiKeysFor($0.id))
            }
        )
        runtime.updateCredentials(credentialsJson: credentials.jsonString())
        refreshCredentialsSummary(credentials: credentials)
    }

    // MARK: - 后台继续的聊天会话（第 221 轮）

    /// 正在跑（或刚跑完）的聊天会话。
    ///
    /// ## 为什么需要它（用户反馈）
    /// 「发送完消息后直接返回列表会**取消模型回复**」。
    /// 根因是 `ChatViewModel.disappear()` 主动 `session.cancel(...)` ——
    /// 而它那么写是有原因的：**全局 StreamSink 只有一个订阅位**，
    /// 两个 `ChatSession` 同时订阅会把两个会话的事件串在一起。
    ///
    /// 所以正确做法不是"不取消"，而是**让回合留在后台跑完、回来时复用同一份会话**：
    /// 会话由本类（App 级）持有，离开聊天页不再销毁它；
    /// 只要还是同一个角色，回到聊天页就接着用这一份 —— 不会出现第二个订阅者。
    ///
    /// ⚠️ 仍然只有一个订阅位：若在 A 正回复时打开 B 的聊天，
    /// A 的回合会被取消（并把这件事回报给界面，让用户知道），
    /// 这是引擎的单订阅约束，不是偷懒。
    private(set) var liveChatSession: ChatSession?
    private(set) var liveChatCompanionId: Int64?

    /// 取（或建）某个角色的聊天会话。
    ///
    /// - Returns: `session` 会话本体；`reused` 是否复用了**上一份仍在用**的会话；
    ///   `cancelledOtherCompanion` 因切到别的角色而被取消回复的**那个角色的名字**（可空）。
    func chatSession(for companionId: Int64)
        -> (session: ChatSession, reused: Bool, cancelledOtherCompanion: String?)
    {
        if let existing = liveChatSession, liveChatCompanionId == companionId {
            return (existing, true, nil)
        }

        var cancelledName: String?
        if let existing = liveChatSession, let otherId = liveChatCompanionId, otherId != companionId {
            if existing.isRunning {
                existing.cancel(in: self)
                cancelledName = (try? companions?.fetch(id: otherId))?.name ?? "上一位角色"
            }
            liveChatSession = nil
            liveChatCompanionId = nil
        }

        let session = ChatSession(companionId: companionId)
        liveChatSession = session
        liveChatCompanionId = companionId
        return (session, false, cancelledName)
    }

    /// 构造当前生效的 settings —— **全仓唯一入口**。
    ///
    /// ⚠️ 第 107 轮从 boot() 里抽出。此前 boot() 与 syncRuntimeConfig()
    /// **各自拼一份 settings**,后者漏了 imageGenRules / workingMemoryLimit,
    /// 于是每回合前都把这两个键覆盖丢。这正是第 8 轮记录的教训:
    /// 「同一个契约两处各自硬编码、互相掩盖」。
    private func currentSettings() -> AgentSettings {
        // ⚠️ 第 110 轮：`AgentSettings` 是 struct，`let s = ...` 拿到的是 let 值绑定，
        // 不能逐字段赋值（CI 报 330/331 "cannot assign to property: 's' is a 'let' constant"）。
        //
        // ⚠️ 第二个坑（差点犯）：不能图省事只 `AgentSettings(workingMemoryLimit:200,
        // imageGenRules:...)`。`withSystemTimezone()` 除那两个键外还设了
        // **role = "GIRLFRIEND"** 与 **timezone = 系统当前时区**（AgentDTOs.swift:202-208），
        // 丢掉 timezone 会让 Rust 时间感知退化为 UTC（注释明写「不能省」）。
        //
        // 用 var 局部变量，把 withSystemTimezone() 的三个键原样继承，再补后面的。
        var s = AgentSettings.withSystemTimezone()
        s.workingMemoryLimit = 200
        s.imageGenRules = ImageGenProtocol.defaultPrompt
        // 第 218 轮：回复语言。
        // ⚠️ **跟随模型时保持 nil**（不下发这个键）—— 下发空串会多一个空片段，
        // 而且会让"宿主没配"与"宿主配了空"这两种情况在引擎侧无法区分。
        if let repo = apiConfigs {
            s.replyLanguage = ReplyLanguage.load(from: repo).languageName
        }
        // 第 262 轮：病娇模式。
        // ⚠️ 关闭时**保持 nil**（不下发这个键）—— 与 Android 完全一致。
        // 开启时下发 "true"，Rust 侧 `setting_str("yandere")` 读取并注入关系倾向块。
        if let repo = apiConfigs,
           (try? repo.metaValue(forKey: YandereMode.key)) == "1" {
            s.yandere = "true"
        }
        // 第 267 轮：提示词缓存策略。
        // ⚠️ 与上面两个不同，这里**总是下发** —— 缺键在 Rust 侧默认按 5m 处理，
        // 用户选「关闭」时必须显式写 "off" 才关得掉。
        if let repo = apiConfigs {
            s.promptCachePolicy = PromptCachePolicy.load(from: repo).wireValue
        }
        return s
    }

    /// 测试连接：发一个最小请求验证 key / baseUrl / 协议。
    ///
    /// ## ⚠️ 为什么必须离开主线程（第 202 轮修）
    /// `ApiProbeService.testConnection` 是**同步阻塞**调用（内部是阻塞 HTTP + Rust FFI）。
    /// 本类是 `@MainActor`，直接在方法体里调用它 = **在主线程上阻塞到网络返回或超时**。
    /// 用户可见症状：点「测试连接」后**界面冻住几秒**。
    ///
    /// 这与 `run_turn` 是同一条线程约束（见 `AgentHostThreading` 的注释），
    /// 所以走同一个后台队列，并用 continuation 桥回 async。
    func testConnection() async {
        modelsLoading = true
        modelsMessage = nil
        defer { modelsLoading = false }

        guard let config = try? apiConfigs?.activeConfig() else {
            modelsMessage = "尚未选择供应商（或未填密钥）"
            return
        }
        let extraHeaders = ApiProbeService.authHeaders(
            provider: config.provider,
            apiKey: resolvedAPIKey(configId: config.id),
            partnerSession: KeychainStore.string(for: KeychainStore.Key.partnerToken),
            partnerClientId: KeychainStore.string(for: KeychainStore.Key.partnerClientId)
        )

        // 阻塞调用丢到后台队列；主线程只等结果，不参与等待。
        let outcome: Result<String, ApiProbeService.ProbeError> = await withCheckedContinuation { continuation in
            AgentHostThreading.turnQueue.async {
                continuation.resume(
                    returning: ApiProbeService.testConnection(config: config, extraHeaders: extraHeaders)
                )
            }
        }

        switch outcome {
        case let .success(reply):
            let brief = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            modelsMessage = "连接成功" + (brief.isEmpty ? "" : "：\(brief)")
        case let .failure(error):
            modelsMessage = "连接失败：\(error.description)"
        }
    }
    ///
    /// ## 为什么值得做成 UI 动作
    /// 没有它，iOS 用户填完 key 后**无法验证 key 是否可用**，也无法从服务端
    /// 拉模型列表，只能手填模型名。而填错的症状是"发消息没反应"——
    /// 第 40 轮把这类问题列为「上线即故障」。
    func loadServerModels() async {
        modelsLoading = true
        modelsMessage = nil
        modelsNotSupported = false
        defer { modelsLoading = false }

        guard let config = try? apiConfigs?.activeConfig() else {
            modelsMessage = "尚未选择供应商（或未填密钥）"
            serverModels = []
            return
        }

        // 认证头由 ApiProbeService 按 provider 规则构造（PARTNER/XIAOMI/Bearer）。
        // 与回合内的头是两条路径但同一份 Keychain 数据，结论一致。
        let extraHeaders = ApiProbeService.authHeaders(
            provider: config.provider,
            apiKey: resolvedAPIKey(configId: config.id),
            partnerSession: KeychainStore.string(for: KeychainStore.Key.partnerToken),
            partnerClientId: KeychainStore.string(for: KeychainStore.Key.partnerClientId)
        )

        // 同 testConnection：`ApiProbeService.fetchModels` 也是阻塞调用，
        // 在 @MainActor 上直接调会冻住界面。
        let result: Result<[String], ApiProbeService.ProbeError> = await withCheckedContinuation { continuation in
            AgentHostThreading.turnQueue.async {
                continuation.resume(
                    returning: ApiProbeService.fetchModels(config: config, extraHeaders: extraHeaders)
                )
            }
        }
        switch result {
        case let .success(models):
            serverModels = models
            modelsNotSupported = false
            modelsMessage = models.isEmpty ? "服务端返回空列表" : "拉到 \(models.count) 个模型"
        case let .failure(error):
            serverModels = []
            if case let .modelsNotSupportedByProvider(provider) = error {
                modelsNotSupported = true
                modelsMessage = "\(provider) 不支持模型列表查询"
            } else {
                modelsNotSupported = false
                modelsMessage = error.description
            }
        }
    }

    /// 每回合前重新同步运行时配置。
    ///
    /// ## 对应 Android 的 `AgentDialogueCoordinator.syncRuntimeConfig()`
    /// Android 在**构造每个回合请求之前**都会调用它（源码 284 行），
    /// 而不是只在启动时配一次。它刷新：
    ///   1. `stickers` —— 表情标签 Top-30（`availableTagsWithFallback`）
    ///   2. `session` / `client_id` —— PARTNER 会话（会随握手过期/刷新）
    ///   3. `apiKey` —— 从库里**现取现解密**的当前启用配置
    ///   4. `settings` —— 重新构造
    ///
    /// 只在启动时配一次的问题：任何**不经本类 setter** 的变更都不会生效 ——
    /// 例如 PARTNER 会话被 `RemoteKeyProvider` 刷新、或 API 配置在其它入口被修改。
    ///
    /// ## iOS 侧的已知简化（与 Android 的差异，M3 补齐）
    /// - `stickers` 仍为空：iOS 未实现 `StickerPreferenceFacade.availableTagsWithFallback`
    ///   （依赖表情偏好引擎与 `sticker_tags` 表的 Top-N 查询）。
    /// - `apiKey` 来自 Keychain 而非现取现解密 api_configs 行：M2 凭证入口只写
    ///   Keychain，因此这里等价于「读 Keychain 现值」。
    ///   **PARTNER 门控已按 Android 语义实现**（读取当前启用配置的 provider）。
    /// MCP 配置变化后调用（第 289 轮，B10）：按缓存即时重装，再后台刷新工具清单。
    /// 立即生效的只是缓存里的旧清单；新清单要等网络刷新完成后的下一回合才会出现。
    func refreshMCPTools() {
        guard let repo = apiConfigs else { return }
        MCPToolBridge.sync(host: toolHost, repository: repo)
        Task { await MCPToolBridge.refreshAll(host: toolHost, repository: repo) }
    }

    func syncRuntimeConfig() {
        guard let runtime else { return }
        // ⚠️ 第 107 轮：与 boot() 用同一个构造路径，不要在这里重新拼 settings。
        // 上一版这里写 `settings = AgentSettings.withSystemTimezone()`，
        // 只设 role + timezone —— 把 boot() 里补的 imageGenRules 和
        // workingMemoryLimit **在每次回合前覆盖丢**。这类"两处各写一份"正是
        // 第 8 轮的教训：同一个契约两处各自维护就会互相掩盖。
        settings = currentSettings()
        // owner_name 是有意的跨端分歧，见 AgentSettings.ownerName 注释
        settings.ownerName = KeychainStore.string(for: KeychainStore.Key.ownerName)
        runtime.updateSettings(settingsJson: settings.jsonString())
        settingsSummary = settings.jsonString()

        // 表情可用标签：经 stickers 下发给 Rust 的 `builtin_send_sticker`
        // 做精确匹配校验。⚠️ 这是**活需求** —— 内置工具不受 request.tools 门控，
        // iOS 上模型确实能调用 send_sticker（见 ChatSession.swift 的说明）。
        if let stickerTags {
            let tags = stickerTags.tagsWithFallback(topN: 30)
            runtime.updateStickers(stickers: tags)
            stickerTagsSummary = "\(tags.count) 个标签"
            stickerTagList = tags
        }
        refreshStickerCount()

        pushCredentials()
    }

    /// 刷新「表情张数」徽标（`我` 页用）。
    ///
    /// 独立成一个方法，是因为它**不能只靠 `syncRuntimeConfig()` 的副作用**：
    /// 那个函数启动时不跑，界面就会出现"刚开机是 `—`、发过消息才正常"。
    /// 现在 `boot()` 结束、以及界面出现时都会各刷一次，导入完返回也会刷新。
    func refreshStickerCount() {
        guard let database else {
            stickerCount = nil
            return
        }
        stickerCount = try? StickerLibraryRepository(database: database).count()
    }

    // MARK: - 通知与角标（第 227 轮）

    /// 通知设置（角标 / 回复完成提醒 / 每日提醒）。
    @Published private(set) var notificationSettings = NotificationSettings()

    /// 从 `app_meta` 读设置；读不到就是默认值（不猜）。
    func loadNotificationSettings() {
        notificationSettings = NotificationSettings.load(from: apiConfigs)
    }

    /// 保存设置并**立刻生效**（角标、每日提醒排程都跟着改）。
    ///
    /// 「保存了但没生效」是设置类功能最常见的坑：
    /// 用户关掉每日提醒，如果这里不 `cancel`，到点还会响。
    func updateNotificationSettings(_ settings: NotificationSettings) {
        var next = settings
        let time = NotificationSettings.normalizedTime(hour: next.dailyHour,
                                                       minute: next.dailyMinute)
        next.dailyHour = time.hour
        next.dailyMinute = time.minute
        notificationSettings = next

        do {
            try next.save(to: apiConfigs)
        } catch {
            log.error("保存通知设置失败：\(String(describing: error), privacy: .public)")
        }

        Task {
            if next.dailyEnabled {
                let granted = await AppNotifications.requestAuthorization()
                guard granted else { return }
                await AppNotifications.scheduleDailyReminder(hour: next.dailyHour,
                                                             minute: next.dailyMinute,
                                                             text: next.dailyText)
            } else {
                // 关掉时必须真的撤掉待触发的那条
                AppNotifications.cancelDailyReminder()
            }
            await refreshBadge()
        }
    }

    /// 把角标刷成**未读总数**（口径与列表完全一致，见 `unreadTotal`）。
    ///
    /// 调用点：启动、App 进后台 / 回前台、标已读之后。
    func refreshBadge() async {
        guard notificationSettings.badgeEnabled else {
            await AppNotifications.setBadge(0)
            return
        }
        guard let database else { return }
        let total = (try? ConversationRepository(database: database).unreadTotal()) ?? 0
        await AppNotifications.setBadge(total)
    }

    /// 只显示「是否已配置」，不泄露明文。
    private func refreshCredentialsSummary(credentials: AgentCredentials = .init()) {
        credentialsSummary = "api_key: \(credentials.apiKey?.isEmpty == false ? "已配置" : "未配置")"
            + " / session: \(credentials.session?.isEmpty == false ? "已配置" : "未配置")"
    }
}
