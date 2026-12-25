import Foundation
import os
import Combine
// 表情图片要持有 UIImage —— 解析在 ViewModel 做（见 stickerImages 的注释），
// 而不是在 View 的 body 里每次重绘查一次库。
import UIKit

/// 单聊页的 UI 适配层。
///
/// ## 边界
/// - 页面只观察这个对象，不散取 `AppEnvironment` 的十几个成员；
/// - 现有 `ChatSession` 仍负责请求组装、流消费与落库；
/// - 不在这里重做 ContentFilter、工具装配或消息持久化，避免双重执行；
/// - 不暴露逻辑层尚未实现的图片输入、语音、重试、引用与精确分页。
@MainActor
final class ChatViewModel: ObservableObject {

    enum Phase: Equatable {
        case booting
        case idle
        case typing
        case streaming
        case stopping
    }

    @Published private(set) var companion: CompanionRepository.Companion?
    @Published private(set) var messages: [ChatSession.Message] = []
    private static let stickerLog = Logger(subsystem: "com.yunian.ai", category: "chat.sticker")

    /// 表情消息 → 真实图片。
    ///
    /// ## 为什么放在 ViewModel 而不是 View
    /// `StickerBubbleModel.init?` 会**同步读一次 SQLite**，而它的注释明确要求
    /// 「避免每次重绘都去读一次 SQLite」。若在 `MessageBubble` 里构造它，
    /// 列表每次重绘就会对每个表情各查一次库。
    /// 因此在这里**按消息变化解析一次**，视图只做字典查找。
    ///
    /// 解析不到的（表情被删、备份导入后 id 变了、文件丢失）不进字典，
    /// 由视图退化为占位 —— 与 Android「资源缺失时显示描述」一致。
    @Published private(set) var stickerImages: [UUID: UIImage] = [:]

    /// 表情渲染失败的原因（按消息 id）。
    ///
    /// ## 为什么要显示到界面上，而不是只写日志
    /// 真机反复出现"气泡在、图不在"。**拿不到设备日志时，界面就是唯一的取证面。**
    /// 一个沉默的占位符会把三种完全不同的原因混成一件事：
    ///   · 事件里没有文件名，且 entry_id 在本地不存在
    ///   · 条目在，但 fileName 指向的文件不在磁盘上
    ///   · 事件里连 entry_id 都没有
    /// 三者要修的地方完全不同，所以必须在界面上分开。
    @Published private(set) var stickerFailures: [UUID: String] = [:]

    /// 补发标注（按消息 id，第 277 轮）：turnId 命中 marks 的助手消息，
    /// 显示"这是 X 想对你说的，打开时补上"。按消息变化解析一次，不在 body 里逐条查库。
    @Published private(set) var makeupLabels: [UUID: String] = [:]
    @Published private(set) var streamingText = ""
    @Published private(set) var reasoningText = ""
    @Published private(set) var phase: Phase = .booting
    @Published private(set) var errorMessage: String?

    /// 朗读状态（按消息 id）。
    ///
    /// ## 为什么要显示到界面上，而不是只写日志
    /// 与表情失败原因同一条原则：**拿不到设备日志时，界面就是唯一的取证面**。
    /// 一个沉默的"点了没反应"会把三种完全不同的原因混成一件事：
    ///   · 这条消息没有可朗读的文字（表情 / 图片 / 只剩括号内容）
    ///   · 朗读线路没配，或渠道没密钥
    ///   · 接口返回的不是音频（这时要给出状态码与正文开头）
    enum TtsState: Equatable {
        case synthesizing
        case speaking
        case failed(String)

        var label: String {
            switch self {
            case .synthesizing: return "正在合成语音…"
            case .speaking: return "朗读中…"
            case .failed(let reason): return "朗读失败：\(reason)"
            }
        }

        var symbol: String {
            switch self {
            case .synthesizing: return "waveform"
            case .speaking: return "speaker.wave.2.fill"
            case .failed: return "exclamationmark.triangle.fill"
            }
        }

        var isFailure: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    @Published private(set) var ttsStates: [UUID: TtsState] = [:]

    /// 待确认的工具调用（P0 ③ 的"写入确认"）。
    ///
    /// Rust 对需要确认的工具会**停下回合**并把这次调用交出来
    /// （`finished_reason == "confirm_pending"` + `confirm_request` 事件）。
    /// 界面据此弹一张卡；用户点允许/拒绝后重跑那一回合。
    @Published private(set) var pendingConfirmation: ChatSession.ToolConfirmation?
    /// 回合是否停在"等确认"（用于把状态显示成"等你确认"而不是"正在输入"）。
    @Published private(set) var isAwaitingConfirmation = false
    private var confirmTask: Task<Void, Never>?
    @Published var draft: String {
        didSet { UserDefaults.standard.set(draft, forKey: draftKey) }
    }

    let companionId: Int64

    /// 界面上的一行提示（删除成功、删除失败等）。
    /// 用**会自己消失**的方式显示（见 ChatView），不弹窗打断。
    @Published var notice: String?

    /// 会话是不是从 App 级拿到的**已存在**那一份（第 221 轮）。
    /// true = 用户返回时回合可能还在跑，`appear()` 不能再灌历史（会把流式那条挤掉）。
    private let reusedSession: Bool
    /// 若因为切到别的角色而中断了上一个角色的回复，这里是被中断者的名字（可空）。
    /// 界面用一行提示如实说明 —— 静默中断比中断更糟。
    let interruptedCompanionName: String?

    private let environment: AppEnvironment
    private let session: ChatSession
    private var cancellables = Set<AnyCancellable>()
    private var sendTask: Task<Void, Never>?
    private var didAppear = false

    /// 朗读播放器（持有 `AVAudioPlayer` —— 见 TtsSpeaker 的注释：
    /// 播放器一旦被释放声音立刻停）。
    private let speaker = TtsSpeaker()

    /// 历史是否已灌完（自动朗读的前置条件之一，见 `autoReadIfNeeded`）。
    private var didFinishInitialLoad = false
    /// 上一次看到的助手消息数（用来识别"刚刚新增了一条"）。
    private var lastSeenMessageCount = 0
    private var ttsTask: Task<Void, Never>?

    /// 语音对话的一次性朗读请求（第 276 轮）。
    ///
    /// 用户既然按住了说话，就是打算**听**回复 —— 所以这一轮的回复落地后必须朗读，
    /// 不受全局「自动朗读」开关（默认关）影响。它是**一次性**的：
    /// 这一轮助手消息落地就消费掉，绝不留到下一轮（否则普通打字的回复会突然出声）。
    private var pendingVoiceRead = false
    /// 语音通话页是否开着（第 290 轮）。开着时聊天页的自动朗读让位给通话控制器 ——
    /// 同一句回复不能由两个播放器各念一遍。
    private var isVoiceCallActive = false

    private var draftKey: String { "chat.draft.\(companionId)" }

    /// 当前生效的模型名（输入栏下方显示）。
    ///
    /// ## 为什么这里只有模型名
    /// 输入栏下方回答的是"现在用什么"；"这一轮花了多少"属于**那一轮** ——
    /// 它在「本轮收据」里按供应商回执口径显示。
    ///
    /// ⚠️ 这段注释此前写着"`AgentTurnResult` 没有用量字段 / `token_usage`
    /// 运行时无人写 → 所以不做这个数字"。第 207 轮起：用量**一直在事件流里**
    /// （`AgentEvent.kind == "usage"`，Rust agent.rs:1294），
    /// 收据会读它，并每回合写 `token_usage` + `prompt_audit`。
    /// 刻意不在这里放数字，是**位置**的选择，不是能力的限制（已按现状更正）。
    var activeModelName: String? {
        guard let active = try? environment.apiConfigs?.activeConfig(),
              !active.model.isEmpty else { return nil }
        return active.model
    }

    /// 取某条助手消息对应的「本轮收据」。
    ///
    /// 先查内存（刚跑完的那几轮，带供应商回执），再回查 `prompt_audit`
    /// （重启后仍在，但没有 token —— 由上下文账本页如实说明）。
    func receipt(for message: ChatSession.Message) -> TurnReceipt? {
        session.receipt(for: message, environment: environment)
    }

    // MARK: - 每轮的「谁答的」（第 269 轮）

    /// `turnId → 「模型 · N 轮」`。
    ///
    /// ## 为什么要有
    ///
    /// 借 Aru 的聊天页层级：每条助手回复头上除了名字，还有一行**这一轮是谁答的**。
    /// 换了模型、或者一轮里跑了几次工具调用，用户能一眼看出来 ——
    /// 而不是只能去「本轮收据」里翻。
    ///
    /// ## 为什么一次性建表，不在滚动时逐条查
    ///
    /// `MessageBubble` 在 `List` 里滚动时会反复求值。逐条查库会让滚动掉帧，
    /// 而这个信息**整个会话一次查询**就能全拿到（`agent_dispatch_log`
    /// 每回合一行，`sessionId` 就是 `turnId`）。
    @Published private(set) var turnMeta: [String: String] = [:]

    /// 用户调的气泡外观（第 270 轮）。默认值 = 第 260 轮定稿，不改任何人的观感。
    @Published private(set) var appearance: ChatAppearance = .default

    /// 重建 `turnMeta`。`appear` 时调用；一回合结束后再调一次（新的一行）。
    func refreshTurnMeta() {
        guard let database = environment.database else { return }
        turnMeta = AgentDispatchLogStore.turnMeta(companionId: companionId, database: database)
    }

    var canSend: Bool {
        // 第 244 轮：带附件时不需要文字 —— 光发一张图也是完整的一句话。
        (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || pendingAttachment != nil)
            && phase == .idle
            // 有待确认的工具调用时先处理它：批准要重跑"最后那份请求"，
            // 此时发新消息会把请求覆盖掉（见 ChatComposer 的确认卡注释）。
            && pendingConfirmation == nil
    }

    // MARK: - 页面渲染入口

    /// 页面渲染统一走这几个属性。
    ///
    /// ⚠️ 第 243 轮：它们原先会被"预览模式"覆盖（`previewMessages ?? messages` 之类），
    /// 现在预览已删除，所以**全部直通**。保留这四个名字而不是让调用方直接读
    /// `messages`/`phase`，是为了留一个**单一渲染入口** ——
    /// 将来若再需要"显示层覆盖"（比如草稿态、编辑态），只改这里，不动 19 处调用点。
    var displayMessages: [ChatSession.Message] { messages }
    var displayReasoning: String { reasoningText }
    var displayStreaming: String { streamingText }
    var displayPhase: Phase { phase }

    // MARK: - 聊天内搜索

    /// 搜索关键词。
    ///
    /// ## 为什么是内存过滤，不走 FTS
    /// 历史已经**一次性灌进内存**（`displayMessages`），在数组上过滤是零成本；
    /// `message_search_index`（FTS）是给跨会话的全局搜索（`MessageSearchView`）
    /// 用的 —— 聊天页内搜索用它反而要另开查询面。两者共存，互不替代。
    ///
    /// ## 第 258 轮：接上了 UI
    /// 这三个成员此前**没有任何视图引用**（`find_dead_swift.py` 一直列在
    /// 「完全未引用」里，但那是 report-only，没有关卡拦）。现在 `ChatView`
    /// 用 `.searchable` 接了 `searchText`，`messageScroll` 在搜索态换数据源。
    @Published var searchText: String = ""

    /// 搜索是否在生效（有非空白关键词）。
    var isSearchFiltering: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 搜索过滤后的消息。
    ///
    /// ⚠️ **不改 `displayMessages` 的语义**（19 处引用的是"完整展示列表"）——
    /// 这是给搜索态 ForEach 用的**新**计算属性，搜索时由视图换数据源。
    var searchFilteredMessages: [ChatSession.Message] {
        Self.filter(displayMessages, by: searchText)
    }

    /// 过滤逻辑本体 —— 抽成静态纯函数，便于单测（不需要构造整个 ViewModel）。
    ///
    /// ## 为什么用 `localizedStandardContains`
    /// 与系统搜索同口径：大小写不敏感、忽略变音符号差异。
    /// 用户搜"Hello"应该命中"hello"，搜"café"应该命中"cafe"。
    ///
    /// ## 为什么图片/语音消息天然不命中
    /// 它们的 `text` 为空串。`"".localizedStandardContains("x")` 为 false，
    /// 与"搜的是一句话"的直觉一致 —— 不需要额外排除逻辑。
    ///
    /// - Parameters:
    ///   - messages: 完整展示列表
    ///   - query: 用户输入；空白串表示不搜索，原样返回
    ///
    /// ⚠️ 必须 `nonisolated`：`ChatViewModel` 整体是 `@MainActor`，静态方法会
    /// 继承这个隔离。但这函数**只读入参、不碰任何共享状态**，标成主线程隔离
    /// 只会让测试和其它线程调用方被迫跳主线程（编译期直接报
    /// `call to main actor-isolated static method in a synchronous nonisolated context`）。
    nonisolated static func filter(
        _ messages: [ChatSession.Message],
        by query: String
    ) -> [ChatSession.Message] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return messages }
        return messages.filter { $0.text.localizedStandardContains(keyword) }
    }

    var isGenerating: Bool {
        switch displayPhase {
        case .typing, .streaming, .stopping: true
        case .booting, .idle: false
        }
    }

    /// 标题下方的第二行。
    ///
    /// 生成中显示进度词；**待机时显示「最近活跃」**（第 275 轮，借 Aru 的
    /// `最近活跃 8 分前`）。之前待机时这里是空白的 —— 顶栏只有名字一行，
    /// 看起来像"这条对话没有状态"。
    ///
    /// 为什么不显示"在线"：AI 没有在线与否的概念，那是编的。
    /// 最后一条消息的时间是**真实的**，用户想知道的是"上次聊到哪"。
    var subtitle: String? {
        switch displayPhase {
        case .typing: return "正在输入…"
        case .streaming: return "正在回复…"
        case .stopping: return "正在停止…"
        case .booting: return "正在载入…"
        case .idle:
            guard let last = session.messages.last(where: { !$0.text.isEmpty }) else {
                return nil
            }
            // `ChatSession.Message.timestamp` 是 `Date`，这里换算成毫秒。
            return Self.lastActiveText(for: Int64(last.timestamp.timeIntervalSince1970 * 1000))
        }
    }

    /// 「最近活跃 X」——
    /// 刚聊过的时间精度到分钟，久了就到天，避免出现「最近活跃 1440 分前」。
    ///
    /// `nonisolated`：纯函数（只做时间换算），不碰任何实例状态 ——
    /// 没有理由要求调用方在主线程。
    nonisolated static func lastActiveText(for timestampMs: Int64,
                                           now: Date = Date()) -> String {
        let then = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1000)
        let minutes = Int(now.timeIntervalSince(then) / 60)
        if minutes < 1 { return "刚刚" }
        if minutes < 60 { return "最近活跃 \(minutes) 分前" }
        if minutes < 60 * 24 { return "最近活跃 \(minutes / 60) 小时前" }
        let days = minutes / (60 * 24)
        if days < 30 { return "最近活跃 \(days) 天前" }
        return "最近活跃很久了"
    }

    init(companionId: Int64, environment: AppEnvironment) {
        self.companionId = companionId
        self.environment = environment
        // 第 221 轮：会话由 App 级持有（见 AppEnvironment.chatSession(for:)）。
        // 复用上一份时，用户返回聊天页会看到**仍在流式的回复**，而不是被清空重来。
        let adopted = environment.chatSession(for: companionId)
        self.session = adopted.session
        self.reusedSession = adopted.reused
        self.interruptedCompanionName = adopted.cancelledOtherCompanion
        self.draft = UserDefaults.standard.string(forKey: "chat.draft.\(companionId)") ?? ""
        bindSession()
        // 播完（或被停）清掉过程状态；失败提示保留 —— 那是用户要看的。
        speaker.onFinish = { [weak self] _ in self?.clearTtsProgress() }
    }

    func appear() async {
        guard !didAppear else {
            markRead()
            return
        }
        didAppear = true

        companion = try? environment.companions?.fetch(id: companionId)
        refreshTurnMeta()
        // 第 270 轮：气泡外观。每次进页面读一次即可 ——
        // 用户在「外观」页改完返回，走的也是这条路径。
        if let repo = environment.apiConfigs {
            appearance = ChatAppearance.load(from: repo)
        }

        if reusedSession, session.hasLoadedHistory {
            // ⚠️ 复用会话时**不要重新灌历史**：
            // 上一轮可能还在流式，`messages` 里已经有它；重灌会把正在跑的那条挤掉。
            // 阶段直接按会话当前状态推。
            phase = session.isRunning ? phase : .idle
            updatePhase()
        } else {
            // 新会话，或会话由非聊天页入口创建且从未装载过历史（快捷指令）——
            // 后者若不补灌，ChatView 会直接继承空消息数组显示成空白页。
            phase = .booting
            session.loadHistory(from: environment, limit: 100)
            updatePhase()
        }

        // ⚠️ 第 208 轮：灌完历史才允许自动朗读 ——
        // 否则"进聊天页"这个动作本身会让最后一条历史被念一遍。
        didFinishInitialLoad = true
        lastSeenMessageCount = session.messages.count
        markRead()
    }

    /// 页面离开：**不再取消正在生成的回合**（第 221 轮，用户反馈）。
    ///
    /// ## 改了什么，以及为什么可以改
    /// 旧实现里有 `session.cancel(in:)` 与 `sendTask?.cancel()`，注释写着
    /// "避免第二个 ChatSession 同时订阅全局 StreamSink 导致串会话"。
    /// 那个顾虑是真的，但**解法不是取消回合**：
    /// 现在会话由 `AppEnvironment` 持有（`chatSession(for:)`），
    /// 离开页面时它继续活着、继续消费事件流 —— 同一时刻仍然只有一个订阅者，
    /// 而回复会在后台跑完并正常落库（返回列表就能看到新消息）。
    ///
    /// 回到同一个角色的聊天页时复用这一份会话；若中途打开了**别的**角色，
    /// `chatSession(for:)` 会取消旧回合并把"是谁被中断了"回报给界面。
    func disappear() {
        // ❌ 删掉了 session.cancel(...) 与 sendTask?.cancel()（见上面的说明）
        //
        // 有待确认的写操作时离页：**登记拒绝**（fail-closed）。
        // 与 Android `AgentConfirmGuard` 同一条原则 —— 没有确认界面的回合上，
        // 写操作不得被放行；否则那份一次性批准会悬在集合里，
        // 将来某个同名同参数的调用会**静默**命中。
        session.abandonConfirmation(in: environment)
        confirmTask?.cancel()
        confirmTask = nil
        // 离开页面就停朗读：后台继续出声而屏幕上没有任何"正在念"的指示，
        // 用户只能靠"声音从哪来"猜，那还不如停掉。
        stopSpeaking()
    }

    // MARK: - 删除单条消息（第 221 轮，用户反馈"补一个删除句子"）

    /// 这条消息能不能删。
    ///
    /// 只有**已落库**的消息能删（`storedId != nil`）：
    /// 正在流式的草稿还没有库行，删它没有意义 —— 界面据此**不显示入口**。
    func canDelete(_ message: ChatSession.Message) -> Bool {
        message.storedId != nil
    }

    /// 删除一条消息（真的删库行，不是只从界面移除）。
    ///
    /// ## 为什么删完要重灌历史
    /// 发给模型的上下文来自**库**（`historyForRequest` 走仓储），
    /// 所以"界面少了这一条"与"请求里少了这一条"必须同时成立；
    /// 只改内存数组会让下一轮请求继续把已删的消息送给模型。
    ///
    /// - Returns: 是否删除成功（供界面给出可读反馈）
    @discardableResult
    func deleteMessage(_ message: ChatSession.Message) -> Bool {
        guard let storedId = message.storedId else { return false }
        guard let repo = environment.messages else { return false }
        // 删除前先记下附件路径：库行删掉后就查不到了。
        let attachmentLink = (try? repo.attachmentLink(messageId: storedId)) ?? nil
        do {
            try repo.delete(messageId: storedId)
            // 同一回合的 REASONING 行也要删：否则重启后 `loadHistory` 的
            // 配对兜底可能把旧思考过程挂到下一轮回复上。
            if let turnId = message.turnId {
                try? repo.deleteByTurn(turnId: turnId, type: ChatSession.reasoningType)
            }
        } catch {
            notice = "删除失败，请稍后重试"
            return false
        }
        // 附件文件随之清理：只删库行会留下永远不会被引用的孤儿文件
        //（实测发一张 702KB 的图再删除，文件仍留在 attachments/）。
        // 文件名每次发送都由时间戳 + UUID 生成，不存在被多条消息共用的情况。
        if let attachmentLink,
           let url = AppPaths.attachmentURL(forLink: attachmentLink) {
            try? FileManager.default.removeItem(at: url)
        }
        // ⚠️ 必须显式从内存移除：`loadHistory` 只补头部、从不清空内存，
        // 删库后消息仍会显示、也仍会被 `historyForRequest`（读内存）送进模型。
        session.removeMessage(message)
        // 再重灌一次，补齐可能因分页没进内存的旧行
        session.loadHistory(from: environment, limit: 100)
        notice = "已删除这一条"
        return true
    }

    // MARK: - 朗读

    /// 朗读一条消息（长按气泡 → 朗读）。
    ///
    /// 走 `feature_route.tts` 指向的语音渠道（多线路 P0 ②）。
    /// 再点同一条 = 停止。
    func speak(_ message: ChatSession.Message) {
        if ttsStates[message.id] != nil {
            stopSpeaking()
            return
        }
        stopSpeaking()

        guard let repo = environment.apiConfigs else { return }
        let settings = TtsSettings.load(from: repo)

        // 与 Android `ChatTtsController` 同一条清理链（`TtsTextCleaner`）：
        // 表情 id、`[图片]`、`[[生图: …]]`、Markdown 标记都不该被念出来。
        let text = TtsClient.cleanText(message.text, skipParentheses: settings.skipParentheses)
        guard !text.isEmpty else {
            ttsStates[message.id] = .failed("这条没有可朗读的文字")
            return
        }
        guard let route = (try? repo.resolve(purpose: .tts)) ?? nil else {
            ttsStates[message.id] = .failed("还没有可用的渠道")
            return
        }
        let apiKey = environment.resolvedAPIKey(configId: route.configId)
        guard !apiKey.isEmpty else {
            let name = environment.displayName(forProvider: route.provider)
            ttsStates[message.id] = .failed("「\(name)」缺少 API Key")
            return
        }

        // ⚠️ 第 208 轮：音色**按角色解析**（角色覆盖 > 全局）。
        // 直接用 `settings.voice` 会让"给这个角色单独配的音色"永远不生效。
        let voice = VoiceProfileStore.effectiveVoice(
            companionId: session.companionId,
            global: settings.voice,
            repository: repo
        )

        ttsStates[message.id] = .synthesizing
        let plan = TtsClient.Plan(
            baseUrl: route.baseUrl,
            apiKey: apiKey,
            model: route.model,
            provider: route.provider,
            proto: settings.proto,
            voice: voice,
            format: settings.format,
            text: text,
            voiceDesign: settings.voiceDesign,
            // 只有 voiceclone 会用到样本；读不到就保持 nil，
            // `mimoPayload` 会给出「需要先导入参考音频」的明确错误。
            voiceCloneSample: TtsVoiceSampleStore.load(
                fileName: settings.voiceCloneSampleFileName
            )
        )

        ttsTask = Task { [weak self] in
            guard let self else { return }
            do {
                let audio = try await TtsClient().synthesize(plan)
                guard !Task.isCancelled else { return }
                try self.speaker.play(audio, format: settings.format)
                self.ttsStates[message.id] = .speaking
            } catch {
                guard !Task.isCancelled else { return }
                self.ttsStates[message.id] = .failed(TtsClient.describe(error))
            }
        }
    }

    // MARK: - 自动朗读新回复（第 208 轮）

    /// 新回复落地后自动朗读。
    ///
    /// ## 触发条件（每一条都必须满足，否则"突然出声"）
    /// 1. 总开关 `feature_route.tts.auto_read` 开着（**默认关**）
    /// 2. **历史已灌完**（`didFinishInitialLoad`）——
    ///    否则一进聊天页会把最后一条历史也念一遍
    /// 3. 消息数**增加**且新增的最后一条是**助手的文本消息**
    ///    （表情/图片/自己的消息都不念）
    /// 4. 用户没有正在听另一条（`ttsStates` 里没有进行中的状态）
    private func autoReadIfNeeded(_ messages: [ChatSession.Message]) {
        defer { lastSeenMessageCount = messages.count }
        guard !isVoiceCallActive else {
            pendingVoiceRead = false
            return
        }
        guard let last = messages.last else { return }
        let decision = Self.voiceReadDecision(
            initialLoadDone: didFinishInitialLoad,
            messageCountDelta: messages.count - lastSeenMessageCount,
            lastIsAssistantText: last.role == .assistant && !last.isSticker
                && last.imageData == nil
                && !last.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            ttsIdle: ttsStates.values.allSatisfy({ $0.isFailure }),
            voiceReadPending: pendingVoiceRead,
            globalAutoRead: {
                guard let repo = environment.apiConfigs else { return false }
                return TtsSettings.load(from: repo).autoRead
            }()
        )
        // 一次性标记无论读不读都要消费：它只属于"这一轮刚落地的这条"，
        // 留到下一轮会让普通打字的回复突然出声。
        if decision.consumeVoiceRead { pendingVoiceRead = false }
        guard decision.shouldSpeak else { return }
        speak(last)
    }

    /// 是否朗读刚落地的这条回复 —— 纯判定，抽出来自测（第 276 轮）。
    ///
    /// 规则顺序（每一条都必须过，否则"突然出声"）：
    /// 1. 历史已灌完、恰好新增一条、那条是助手文本、当前没在朗读别的 —— 基本门槛；
    /// 2. **语音对话的一次性请求优先**：按住说了话就一定要听到回复，无视全局开关；
    /// 3. 否则才看全局「自动朗读」开关（默认关）。
    ///
    /// 一次性标记只要走过基本门槛就消费 —— 即便那条是图片/表情（不满足文本条件），
    /// 也属于"这一轮"，不能顺延给下一轮。
    nonisolated static func voiceReadDecision(
        initialLoadDone: Bool,
        messageCountDelta: Int,
        lastIsAssistantText: Bool,
        ttsIdle: Bool,
        voiceReadPending: Bool,
        globalAutoRead: Bool
    ) -> (shouldSpeak: Bool, consumeVoiceRead: Bool) {
        let basicGate = initialLoadDone && messageCountDelta == 1 && ttsIdle
        // 标记在通过门槛后就消费（哪怕这条不是可朗读文本）——它属于这一轮。
        let consume = basicGate && voiceReadPending
        let speakable = basicGate && lastIsAssistantText
        let should = speakable && (voiceReadPending || globalAutoRead)
        return (should, consume)
    }

    /// 通话页打开/关闭时由 ChatView 调用（第 290 轮）。
    ///
    /// 开着时压住聊天页自动朗读（通话控制器负责逐句朗读）；关闭时把「已看过」计数
    /// 对齐到当前消息数，避免把通话期间落进来的回复当成「刚新增」再念一遍。
    func setVoiceCallActive(_ active: Bool) {
        isVoiceCallActive = active
        lastSeenMessageCount = session.messages.count
        if active { pendingVoiceRead = false }
    }

    /// 语音对话：识别出的文字**直接作为这一轮输入发送**，并要求朗读回复一次。
    ///
    /// 与 `sendText()` 的区别只有两点：
    /// 1. 文字由 `SpeechTranscriber` 现场识别，不走草稿框（说完即发）；
    /// 2. 置一次性朗读标记 —— 这一轮的回复落地会朗读，与全局开关无关。
    ///
    /// 发送本身完全复用 `sendText()` 的落库/重试/通知链路，不另起一套。
    func sendVoiceConversation(_ transcript: String) {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, phase == .idle else { return }
        // 朗读线路没配也不用在这里拦：`speak()` 会把失败原因写到那条回复下方，
        // 与手动点「朗读」走同一条取证路径。静默才是更糟的结果。
        pendingVoiceRead = true
        draft = text
        sendText()
    }

    /// 停止朗读并清掉过程状态（失败提示保留）。
    func stopSpeaking() {
        ttsTask?.cancel()
        ttsTask = nil
        speaker.stop()
        clearTtsProgress()
    }

    /// 清掉"合成中 / 朗读中"，保留失败提示 —— 用户需要看到失败原因。
    private func clearTtsProgress() {
        ttsStates = ttsStates.filter { $0.value.isFailure }
    }

    /// 错误文案统一走 `TtsClient.describe` ——
    /// 聊天页与设置页试听共用一份，避免"同一句话两处说法不同"。

    /// 待发送的附件（第 244 轮）。选好图后先挂在这里，用户还能补一句文字再发。
    @Published var pendingAttachment: MessageAttachment?

    /// 由视图层报告一个可恢复的错误（第 244 轮）。
    ///
    /// 为什么不把 `errorMessage` 直接放开 `private(set)`：它被多处写，
    /// 一旦可写，任何视图都能随手改它 —— 那样"这条错误到底谁报的"就查不清了。
    /// 留一个语义明确的入口，比放开可见性更省事。
    func reportError(_ message: String) {
        errorMessage = message
    }

    // MARK: - 失败重试（第 246 轮）

    /// 一次失败的发送（保留原始输入，供"重试"原样再发一次）。
    struct FailedTurn: Equatable {
        let text: String
        let attachment: MessageAttachment?
        /// 失败那次是否已经把用户消息写进库。
        ///
        /// 为真时重试必须**跳过插入** —— 否则会重复：两个用户气泡、
        /// 历史里同一句话出现两遍、模型看到两次提问。
        var userMessagePersisted = false
        /// 失败那次是否已经把用户气泡追加进内存数组。
        ///
        /// 与 `userMessagePersisted` 必须分开判断：
        /// - 只拦库 → 界面仍会多一个气泡
        /// - 只拦内存 → 库里多一行（重启后又冒出来）
        var userMessageAppended = false
    }

    /// 最近一次失败的回合（nil = 没有可重试的）。
    @Published private(set) var failedTurn: FailedTurn?
    /// 发起发送时先记下这一份；失败时把它转成 `failedTurn`。
    private var pendingRetrySnapshot: FailedTurn?

    /// 原样重发上一次失败的回合。
    ///
    /// ⚠️ **不重新走 `sendText`**：那条路会读当前草稿，而用户此刻可能已经改了输入框。
    /// 重试的语义是"把刚才那条再发一次"，不是"发现在输入框里的东西"。
    func retryFailedTurn() {
        guard let failed = failedTurn, phase == .idle else { return }
        failedTurn = nil
        errorMessage = nil
        phase = .typing
        pendingRetrySnapshot = failed

        sendTask = Task { [weak self] in
            guard let self else { return }
            await self.session.send(
                failed.text,
                attachment: failed.attachment,
                in: self.environment,
                insertUserMessage: !failed.userMessagePersisted,
                appendUserMessage: !failed.userMessageAppended
            )
            if !Task.isCancelled {
                self.updatePhase()
                self.markRead()
                self.notifyReplyIfNeeded()
                // 成功（没有新错误）→ 快照作废，避免后续生图等错误复用旧快照
                if self.session.lastError == nil { self.pendingRetrySnapshot = nil }
            }
        }
    }

    // MARK: - 引用（第 247 轮）

    /// 把一条消息作为引用前缀放进输入框。
    ///
    /// ## 为什么只取前三行、且加 `>` 前缀
    ///
    /// 整段塞进去会让输入框变成"又一坨正文"，用户分不清哪是引用哪是自己写的。
    /// `>` 是 Markdown 引用标记，一眼可辨；只取前三行是因为
    /// 引用长回复的目的通常是"针对某句回应"，不是把整段搬过来。
    func quoteIntoDraft(_ message: ChatSession.Message) {
        let lines = message.text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .prefix(3)
            .map { "> " + $0 }
        guard !lines.isEmpty else { return }
        let quoted = lines.joined(separator: "\n") + "\n\n"
        draft = quoted + draft
    }

    /// 放弃这次重试（用户选择"不用了"）。
    func discardFailedTurn() {
        failedTurn = nil
        errorMessage = nil
    }

    // MARK: - 重新生成（第 247 轮）

    /// 让助手把最后一条回复重说一遍。
    ///
    /// ## 为什么是"删掉再重发上一条用户消息"
    ///
    /// 真正的"重生成"需要引擎支持「用同一份上下文、丢弃上一轮输出」，
    /// 而 `AgentTurnRequest` 没有这个语义 —— 硬加会给 Rust 引入一个新的回合模式，
    /// 影响 Android 共用协议。
    ///
    /// 折中做法：把最后一条助手消息从**显示层和库里**都删掉，
    /// 然后重发它前面那条用户消息。用户看到的效果是"这条回复重新生成了"，
    /// 而模型看到的是"同一句话再问一遍" —— 语义上完全等价。
    ///
    /// ⚠️ 前提：最后一条必须是助手消息（调用方用 `isLastAssistant` 保证）。
    func regenerateLastReply() {
        guard phase == .idle else { return }
        guard let lastAssistant = displayMessages.last(where: { $0.role != .user }) else { return }
        // 找到它前面最近的一条用户消息
        guard let index = displayMessages.firstIndex(where: { $0.id == lastAssistant.id }),
              let lastUser = displayMessages[..<index].last(where: { $0.role == .user }),
              !lastUser.text.isEmpty
        else {
            reportError("找不到可以重新生成的那句话")
            return
        }

        // 删掉那条助手回复（显示层 + 库）。删失败就别发 ——
        // 否则会在旧回复还在的情况下再生成一条，变成两条助手消息。
        guard deleteMessage(lastAssistant) else {
            reportError("上一轮回复删除失败，请重试")
            return
        }
        // 重发用户那句话
        failedTurn = nil
        errorMessage = nil
        phase = .typing
        let text = lastUser.text
        let attachment: MessageAttachment? = nil
        // ⚠️ 必须带上「这条用户消息已经存在」的种子：
        // 本次 send 传的是 insert/append=false，会话里的两个"本次是否写入"
        // 标志都会是 false；快照若也用默认值，重新生成失败后点重试
        // 会**再插一条用户消息、再冒一个气泡**（复审发现 1）。
        pendingRetrySnapshot = FailedTurn(
            text: text,
            attachment: attachment,
            userMessagePersisted: lastUser.storedId != nil,
            userMessageAppended: true
        )

        sendTask = Task { [weak self] in
            guard let self else { return }
            // ⚠️ 两个开关都要关：原用户消息已经在**库里和界面上**，
            // 这里只是"把同一句话再问一遍"。
            await self.session.send(
                text, attachment: attachment, in: self.environment,
                insertUserMessage: false,
                appendUserMessage: false
            )
            if !Task.isCancelled {
                self.updatePhase()
                self.markRead()
                self.notifyReplyIfNeeded()
                if self.session.lastError == nil { self.pendingRetrySnapshot = nil }
            }
        }
    }

    func sendText() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachment = pendingAttachment
        // 带图时允许空文本 —— "发一张图给它看"本身就是完整意图
        guard !text.isEmpty || attachment != nil, phase == .idle else { return }

        draft = ""
        pendingAttachment = nil
        errorMessage = nil
        failedTurn = nil
        // 记下这一份，失败时 `lastError` 的订阅会把它转成 `failedTurn`
        pendingRetrySnapshot = FailedTurn(text: text, attachment: attachment)
        // Android 语义：成功入队即乐观 typing。当前 iOS 无独立队列，
        // 这里在发起 session.send 前立即切换。
        phase = .typing

        sendTask = Task { [weak self] in
            guard let self else { return }
            // 正常发送：落库 + 追加内存气泡（默认行为）。
            await self.session.send(text, attachment: attachment, in: self.environment)
            if !Task.isCancelled {
                self.updatePhase()
                self.markRead()
                self.notifyReplyIfNeeded()
                if self.session.lastError == nil { self.pendingRetrySnapshot = nil }
            }
        }
    }

    /// 发送一个表情（第 262 轮补 UI 入口）。
    ///
    /// ## 为什么在 ViewModel 里转发
    /// `ChatSession.sendSticker` 早就实现了，但**没有任何 UI 调用它** ——
    /// AI 能发表情、用户不能。补入口的同时把状态更新收在这里，
    /// 与 `sendText` 保持一致（发送后刷新 phase、标已读、通知）。
    func sendSticker(entryId: Int64) {
        session.sendSticker(entryId: entryId, in: environment)
        updatePhase()
        markRead()
    }

    /// 发一条**语音消息**（音频本身，不触发模型回合）。
    ///
    /// 引擎没有 ASR，它听不见音频 —— 所以语音消息是**表达**不是**提问**，
    /// 不该触发一轮"我听到了什么"的臆测。详见 `ChatSession.sendVoiceMessage`。
    func sendVoiceMessage(_ url: URL) {
        session.sendVoiceMessage(from: url, in: environment)
        updatePhase()
        markRead()
        if let error = session.lastError { reportError(error) }
    }

    /// 回复跑完时，如果 App **不在前台**就发一条本地通知（第 227 轮）。
    ///
    /// ## 为什么要有"不在前台"这个判断
    /// 用户正盯着屏幕时再弹一条通知是打扰 —— 通知只解决"我没在看"的场景。
    ///
    /// ## iOS 的现实边界（写在代码里，免得以后有人以为能做更多）
    /// App 切到后台后通常会被挂起，回合也会停 —— 所以这条主要覆盖
    /// "切走但还没被挂起""回到桌面后系统仍给了几秒"这类窗口期。
    /// 真正"角色在后台主动找你"在 iOS 上只能靠**定时提醒**（见 `AppNotifications`）。
    private func notifyReplyIfNeeded() {
        guard environment.notificationSettings.replyDoneEnabled else { return }
        guard !AppNotifications.isActive else { return }
        // 取最后一条**非用户**消息当预览；没有就不发（空通知等于骚扰）
        guard let reply = messages.last(where: { $0.role != .user })?.text,
              !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let preview = String(reply.replacingOccurrences(of: "\n", with: " ").prefix(60))
        let name = (try? environment.companions?.fetch(id: companionId))?.name ?? "予念"
        Task {
            await AppNotifications.notifyReplyDone(companionName: name,
                                                  preview: preview,
                                                  companionId: companionId)
        }
    }

    // MARK: - 输入栏弹层（第 234 轮）

    /// 输入栏上两个按钮要打开的弹层。
    ///
    /// ## 为什么状态放在 ViewModel 而不是输入栏的 `@State`
    /// 输入栏（`ChatComposer`）活在 `safeAreaInset` 里，**从那里呈现 sheet 不可靠**；
    /// 而且它上面同时挂了两个 `.sheet`，SwiftUI 只会可靠呈现一个 ——
    /// 实测结果就是"点了没反应"。
    /// 现在按钮只写这个状态，呈现交给顶层的**单个**枚举 sheet。
    enum ComposerSheet: String, Identifiable {
        case image
        case ledger
        var id: String { rawValue }
    }

    @Published var composerSheet: ComposerSheet?

    // MARK: - 主动生图（第 228 轮，BACKLOG B2）

    /// 「画一张」输入框的内容（画面描述）。
    @Published var imagePromptDraft = ""
    /// 是否正在生图（按钮转圈 + 防重复点击）。
    @Published private(set) var imageBusy = false
    /// 生图失败原因（未配线路 / 未设模型 / 接口报错），成功时清空。
    @Published var imageError: String?

    /// 用户主动要一张图。
    ///
    /// ## 为什么与"自动配图"分开
    /// 自动路径靠关键词 + 冷却 + 概率，是"它想画就画"；
    /// 这条是**用户点名要** —— 再拿关键词去卡它就成了"点了没反应"。
    /// 两条路共用同一套线路解析与落库（见 `ChatSession.makeImageCoordinator`）。
    ///
    /// 过程与结果都走**消息流**（协调器的回调会 append「配图生成中…」/
    /// 图片消息 /「配图已生成」），所以这里只管状态与错误，
    /// 不在界面上另造一套进度展示。
    func requestImage() {
        let prompt = imagePromptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !imageBusy else { return }
        imageBusy = true
        imageError = nil

        Task { [weak self] in
            guard let self else { return }
            let failure = await self.session.requestImage(prompt: prompt, in: self.environment)
            self.imageBusy = false
            if let failure {
                self.imageError = failure
            } else {
                // 成功才清空输入 —— 失败时留着，用户可以直接改了重试
                self.imagePromptDraft = ""
            }
        }
    }

    func stopGenerating() {
        guard session.isRunning else { return }
        phase = .stopping
        session.cancel(in: environment)
    }

    func clearError() {
        errorMessage = nil
    }

    private func bindSession() {
        session.$messages
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                self?.messages = $0
                self?.resolveStickerImages($0)
                self?.resolveMakeupLabels($0)
                self?.autoReadIfNeeded($0)
            }
            .store(in: &cancellables)

        session.$streamingText
            .receive(on: RunLoop.main)
            .sink { [weak self] value in
                self?.streamingText = value
                self?.updatePhase()
            }
            .store(in: &cancellables)

        session.$reasoningText
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.reasoningText = $0 }
            .store(in: &cancellables)

        session.$isRunning
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updatePhase() }
            .store(in: &cancellables)

        session.$lastError
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                guard let value = $0, !value.isEmpty else { return }
                self?.errorMessage = value
                // 第 246 轮：失败时记下"能重试的那一份"。
                // 此前网络一断那条消息就废了 —— 只能重打一遍。
                if var snapshot = self?.pendingRetrySnapshot {
                    // ⚠️ 用 OR 累积：重试这一趟本身可能"没插库/没 append"，
                    // 但消息在更早的那次尝试里已经写过了。直接覆盖会丢掉这个事实。
                    snapshot.userMessagePersisted =
                        snapshot.userMessagePersisted
                        || (self?.session.didPersistUserMessageForLastSend ?? false)
                    snapshot.userMessageAppended =
                        snapshot.userMessageAppended
                        || (self?.session.didAppendUserMessageForLastSend ?? false)
                    self?.failedTurn = snapshot
                    // 快照一次性消费：后续非发送来源的错误（生图等）
                    // 不应再把它变回"可重试项"。
                    self?.pendingRetrySnapshot = nil
                }
            }
            .store(in: &cancellables)

        // 写入确认（P0 ③）：Rust 停下回合等宿主批准/拒绝，界面据此弹卡。
        session.$pendingConfirmation
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.pendingConfirmation = $0 }
            .store(in: &cancellables)

        session.$isAwaitingConfirmation
            .receive(on: RunLoop.main)
            .sink { [weak self] value in
                self?.isAwaitingConfirmation = value
                self?.updatePhase()
            }
            .store(in: &cancellables)
    }

    /// 批准 / 拒绝待确认的工具调用，然后由 session 重跑那一回合。
    func resolveConfirmation(approve: Bool) {
        guard pendingConfirmation != nil else { return }
        confirmTask = Task { [weak self] in
            guard let self else { return }
            await self.session.resolveConfirmation(approve: approve, in: self.environment)
        }
    }

    private func updatePhase() {
        if phase == .stopping, session.isRunning { return }
        let previous = phase
        if !session.isRunning {
            phase = .idle
        } else if streamingText.isEmpty {
            phase = .typing
        } else {
            phase = .streaming
        }
        // 第 269 轮：**刚结束一回合**才重读「谁答的」表 ——
        // 那一行刚刚落库，不刷新的话新回复头上要等下次进页面才出现模型名。
        // 加 `wasIdle` 判断是因为 `updatePhase` 在一次回合里会被调用很多次，
        // 每次都查库没有必要。
        if previous != .idle, phase == .idle {
            refreshTurnMeta()
            // 回复结束时补一次已读：若用户中途离开再回来，复用的是同一个会话，
            // 原先那个 sendTask 的收尾（markRead）已随旧 ViewModel 一起没了 ——
            // 不补的话"刚看完的回复"在列表/角标上仍算未读。
            if previous != .booting { markRead() }
        }
        syncLiveActivity()
    }

    /// 把当前生成状态同步到灵动岛 / 锁屏（第 258 轮）。
    ///
    /// ## 为什么放在 `updatePhase`
    /// 它是**所有** phase 变化的汇聚点（开始 / 流式 / 停止 / 结束都经过它）。
    /// 在别处再记一份"是否在生成"，两份状态迟早漂移 ——
    /// 这正是这个仓库历史上反复出现的"同一契约两处各自维护"。
    ///
    /// ## 为什么用角色名而不是 ID
    /// 灵动岛上显示 ID 没有意义；角色名在 `companion` 里，这里是已加载的。
    private func syncLiveActivity() {
        switch phase {
        case .typing:
            // `.typing` 既可能是"刚开始"，也可能是"还在等第一个 token"。
            // `start` 内部会判断是否已有活动，重复调用是安全的。
            ChatLiveActivity.shared.start(companionName: companion?.name ?? "对方")
            ChatLiveActivity.shared.update(phase: .typing, characters: 0)
        case .streaming:
            ChatLiveActivity.shared.update(
                phase: .streaming,
                characters: streamingText.count
            )
        case .idle, .stopping, .booting:
            // `stopping` 也收掉：用户主动停止后不该继续显示"正在回复"。
            ChatLiveActivity.shared.end()
        }
    }

    private func markRead() {
        guard let database = environment.database else { return }
        _ = try? ConversationRepository(database: database)
            .markReadThroughLatest(companionId: companionId)
        // 标已读之后角标要跟着掉 —— 否则"角标还在、消息已经读完"。
        Task { await environment.refreshBadge() }
    }

    // MARK: - 表情图片解析

    /// `[<entryId>]` → entryId。约定见 `ChatSession.applyEvents` 的注释
    /// （与 Android 全仓统一：贴纸是普通 TEXT 消息，内容为 `[stickerId]`）。
    /// 按文件名直接读表情图片。
    ///
    /// 用 `UIImage(contentsOfFile:)` 而不是 `Data(contentsOf:)` +
    /// `UIImage(data:)` 两步 —— 后者会先把整个文件读进内存再解码，
    /// 对 GIF/大图是双份开销；前者让 UIKit 自己按需映射。
    static func loadStickerImage(fileName: String) -> UIImage? {
        guard let directory = try? AppPaths.stickersDirectory() else { return nil }
        return UIImage(contentsOfFile: directory.appendingPathComponent(fileName).path)
    }

    private static func entryId(fromStickerText text: String) -> Int64? {
        guard text.hasPrefix("["), text.hasSuffix("]"), text.count > 2 else { return nil }
        return Int64(text.dropFirst().dropLast())
    }

    /// 解析补发标注（第 277 轮）：按消息变化查一次 app_meta，不在 body 里逐条查。
    /// 只标助手消息、且 turnId 命中 marks 的；标注文案由纯函数生成（诚实措辞）。
    private func resolveMakeupLabels(_ source: [ChatSession.Message]) {
        let marks = ProactiveAutomation.loadMarks(from: environment.apiConfigs)
        guard !marks.isEmpty else {
            if !makeupLabels.isEmpty { makeupLabels = [:] }
            return
        }
        let now = Date()
        var labels: [UUID: String] = [:]
        for message in source where message.role == .assistant {
            guard let turnId = message.turnId, let mark = marks[turnId] else { continue }
            let scheduled = Date(timeIntervalSince1970: TimeInterval(mark.scheduledAtMs) / 1000)
            labels[message.id] = ProactiveAutomation.makeupLabel(scheduledAt: scheduled, now: now)
        }
        makeupLabels = labels
    }

    /// 按「消息变化」解析一次，而不是每次重绘。
    private func resolveStickerImages(_ source: [ChatSession.Message]) {
        guard let database = environment.database else {
            if !stickerImages.isEmpty { stickerImages = [:] }
            return
        }
        var resolved: [UUID: UIImage] = [:]
        var failures: [UUID: String] = [:]
        for message in source where message.isSticker {
            // ① 首选事件里带来的**文件名**：它是物理标识，
            //    不依赖 Rust 侧与本地 id 空间是否一致。
            //    真机症状（表情库 25 张正常、聊天页只有占位符）正是
            //    id 空间不一致造成的，所以这条路必须是首选。
            let eventFileName = message.stickerFileName ?? ""
            if !eventFileName.isEmpty {
                if let image = Self.loadStickerImage(fileName: eventFileName) {
                    resolved[message.id] = image
                    continue
                }
                failures[message.id] = "文件缺失：\(eventFileName)"
                continue
            }

            // 事件没带文件名：只能用 entry_id 查库。
            // 库里查不到就说明 Rust 回的 id 不在本地 id 空间里。
            if Self.entryId(fromStickerText: message.text) == nil {
                failures[message.id] = "事件无文件名，且正文不是 [id]：\(message.text)"
                continue
            }

            // ② 文件名缺失（历史消息、旧版本落库）时退回按 entry_id 查库
            guard let entryId = Self.entryId(fromStickerText: message.text),
                  let model = StickerBubbleModel(entryId: entryId, database: database) else {
                // 条目不存在：正常情况下 `applyEvents` 已经拦掉了，
                // 这里再挡一次是为了历史数据（旧版本落过无效 id）。
                failures[message.id] = "本地无此表情（id=\(Self.entryId(fromStickerText: message.text) ?? -1)）"
                continue
            }
            guard let image = model.image else {
                // ⚠️ 条目在、**文件不在**。这与"没有这个表情"是两回事：
                // 前者是资源缺失（备份导入后文件名对不上、文件被清理），
                // 后者是数据本来就没有。留一行日志，否则界面只会
                // 沉默地显示占位，无从判断是哪种。
                Self.stickerLog.error("表情文件读不到：entry=\(entryId, privacy: .public) file=\(model.fileName, privacy: .public)")
                failures[message.id] = model.fileName.isEmpty
                    ? "条目无文件名（id=\(entryId)）"
                    : "文件缺失：\(model.fileName)"
                continue
            }
            resolved[message.id] = image
        }
        // 键集合相同就跳过赋值，避免无谓的 @Published 触发（否则列表白重绘一次）。
        // ⚠️ 只比 count 是不够的：预览消息与真实消息的**条数可能恰好相同**，
        // 而 id 完全不同 —— 那样会漏掉一次必要的更新。
        if Set(resolved.keys) != Set(stickerImages.keys) {
            stickerImages = resolved
        }
        if failures != stickerFailures {
            stickerFailures = failures
        }
    }
}
