import os
import Foundation
import AVFoundation
import os
import Combine   // ObservableObject / @Published —— 不依赖 SwiftUI 的传递导入

/// 一次对话会话的状态与回合驱动。
///
/// ## 线程模型（关键，来自 Rust 侧审计）
/// `runTurnStream` 是**阻塞**调用：内部做阻塞 HTTP、`sleep` 退避，并有回合级全局 `Mutex`。
/// 因此本类把它提交到 `AgentHostThreading.turnQueue`，用 continuation 桥回 `async`。
/// 主线程只消费 `AsyncStream` 的增量。
///
/// ## 死锁防护
/// 若 Rust 因非流式降级或异常路径**没有**回调 `onDone` / `onError`，
/// `AsyncStream` 就不会结束，`await consumer.value` 会永久挂起。
/// 因此阻塞调用返回后**强制收束** sink（`closeAll()`），这是必须的，不是冗余。
@MainActor
final class ChatSession: ObservableObject {

    /// 会话内的一条消息（仅用于展示；发给 Rust 的历史是 `AgentHistoryMessage`）。
    ///
    /// ⚠️ `isSticker` 必须是**显式字段**，不能靠"文本是 [数字]"反推。
    /// 第 120 轮前的实现就是反推的：用户手动打 `[123]` 会被渲染成表情，
    /// 而模型真发的表情反而不一定带得上格式。协议约定归约定，
    /// 展示层要有自己的真值。
    struct Message: Identifiable, Equatable {
        let id = UUID()
        let role: AgentHistoryRole
        var text: String
        /// 是否为表情消息（内容仍按 Android 约定存 `[entryId]`）。
        var isSticker: Bool = false
        /// 生图产出的图片字节（第 165 轮）。
        ///
        /// ⚠️ 与 `isSticker` 同理：**显式字段**，不靠文本反推。
        /// Android 侧图片消息是 `type=IMAGE` + `linkString=<文件路径>`
        /// （ImageGenTrigger.kt:370-381），iOS 侧消息是内存数组、
        /// 无落库路径，故直接把字节带在消息上。
        ///
        /// 展示层 `ChatView` 据此渲染；为 nil 时走普通文本气泡。
        var imageData: Data?
        /// 画面描述（对应 Android 的 `searchContent`）。
        /// 供将来回喂模型与 UI 说明，当前不进历史。
        var imagePrompt: String?
        /// 消息时间。
        ///
        /// ## 为什么现在才加（第 202 轮）
        /// 审计已记过这个缺口：`Message` 原先只有 `UUID id`，**没有任何时间信息**，
        /// 因此聊天页无法插入时间分隔线 —— 而 Android 规格 §5 明确要求
        /// 「相邻可见消息间隔 ≥5 分钟时插入 `TimeDivider`」。
        /// 这与 Apple Messages 的行为也一致。
        ///
        /// 加它是**加法式改动**：带默认值，所有既有构造点不受影响；
        /// 从数据库装载时用真实时间戳，实时追加时用当前时间。
        var timestamp: Date

        /// 语音消息的音频文件 URL（第 253 轮）。
        ///
        /// ⚠️ 与 `imageData` 同理：**显式字段**，不靠文本反推。
        /// 语音消息不落 `messages.content`（那里放时长文字），
        /// 音频字节在 `attachments/` 里，由 `linkString` 指向。
        var audioURL: URL?
        /// 语音时长（秒），用于气泡宽度与显示。
        var audioDuration: TimeInterval?

        /// 视频消息的文件 URL。
        ///
        /// 与 `audioURL` 同一条约定：**显式字段**，不靠文本反推。
        /// 视频字节在 `attachments/` 里（`saveAttachment` 拷文件落盘，
        /// 几十 MB 不过一次 RAM），`messages.content` 只放用户配的文字
        /// （可以没有）。展示层据此渲染视频气泡（播放卡片 + 全屏播放入口；
        /// 当前不做首帧缩略图，避免每个气泡常驻解码器与内存）。
        var videoURL: URL?
        /// 视频时长（秒）。发送时从落盘后的文件读（见 `mediaDuration`），
        /// 取不到就是 nil —— 气泡显示不带时长的图标块，而不是假装 0 秒。
        var videoDuration: TimeInterval?

        /// 本轮思考过程（REASONING）。
        ///
        /// ## 为什么挂到消息上，而不是只留一个实时 buffer（第 202 轮）
        /// Android 规格 §5 明确：`REASONING` 是**与助手 turn 关联的正式消息**
        /// （含 duration），只有「**负 ID** 表示临时流态」。
        /// 也就是说思考过程在 Android 上是**持久保留**的。
        ///
        /// iOS 上一版在 `complete()` 里直接把 `reasoningText` 清空，
        /// 回复一结束思考过程就消失 —— 那是保真度缺口，不是设计选择。
        /// 现在把它附到该轮产出的助手消息上，回复完成后仍可展开回看。
        ///
        /// 注意：它**不进模型上下文**（与 Android 一致：REASONING 不参与
        /// 上下文/摘要/未读），`historyForRequest()` 只取 `text`。
        var reasoning: String?

        /// 表情消息对应的**文件名**。
        ///
        /// ## 为什么要有它（第 202 轮）
        /// `send_sticker` 的事件里本来就同时带着 `entry_id` 和 `file_name`：
        /// ```
        /// entry_id=123;file_name=custom_1699_1.png
        /// ```
        /// 而 `updateStickers(stickers: [String])` 下发的**只是标签名**，
        /// 生成绑定原文写明它「供 builtin_send_sticker 精确匹配校验与
        /// 无匹配报告展示」—— 它不负责产出本地 id，所以事件里的 `entry_id`
        /// 不保证落在本地 `sticker_entries.id` 空间里。
        ///
        /// 真机症状：表情库里 25 张都正常显示，模型发出来后聊天页**只有占位符**。
        /// 因此这里把 `file_name` 一并带上：**文件名是物理标识**，
        /// 渲染时直接按它读文件，不再依赖任何一侧的 id 分配。
        var stickerFileName: String?

        /// 表情图片的**原始字节**。
        ///
        /// ## 为什么让消息自己带图（第 202 轮）
        /// 前三次修的都是「ViewModel 事后按 id / 文件名解析」那条路 ——
        /// 结果**连诊断字都没出现过**，说明那条路根本没跑到这条消息上。
        /// 在同一条路上继续试是浪费轮次。
        ///
        /// 改成**在源头带上**：`applyEvents` 拿到事件时就直接把文件读进来，
        /// 渲染层只用它，不再依赖任何异步解析、sink 触发或 id 映射。
        /// 代价是一张表情常驻内存（几十 KB），换掉的是整条链路上的中间环节。
        var stickerImageData: Data?

        /// 本轮的唯一标识（`messages.turnId` / REASONING 行配对 / `prompt_audit.sessionId`）。
        ///
        /// ## 为什么挂到消息上（第 207 轮）
        /// 「本轮收据」要能按消息找到**那一轮**的装箱清单。收据落在
        /// `prompt_audit` 表里，而它只带 `sessionId` —— 消息不带 turnId 的话，
        /// 重启后就再也对不上（只能按时间戳猜，那必然出错）。
        var turnId: String?

        /// **数据库行 id**（`messages.id`，第 221 轮）。
        ///
        /// ## 与 `id: UUID` 的区别（别混）
        /// - `id`（UUID）= **界面身份**：ForEach 的身份、贴图缓存的键，只在本进程有意义；
        /// - `storedId` = **库里的那一行**：删除、回查的依据。
        ///
        /// ⚠️ 旧注释写着"加它要动所有构造点，属下轮"—— 实际不会：给 init 参数**默认值**，
        /// 既有构造点一行都不用改。所以这里只做加法。
        ///
        /// 只有**从库里读出来**的消息才有值；内存里新构造的（流式草稿、
        /// 刚追加还没落库的）是 nil —— 界面据此**不提供删除**（宁可没有入口，
        /// 也不给一个点了没反应的按钮）。
        var storedId: Int64?

        init(role: AgentHistoryRole, text: String, isSticker: Bool = false,
             imageData: Data? = nil, imagePrompt: String? = nil,
             timestamp: Date = Date(),
             audioURL: URL? = nil, audioDuration: TimeInterval? = nil,
             videoURL: URL? = nil, videoDuration: TimeInterval? = nil,
             reasoning: String? = nil,
             stickerFileName: String? = nil, stickerImageData: Data? = nil,
             turnId: String? = nil, storedId: Int64? = nil) {
            self.role = role
            self.text = text
            self.isSticker = isSticker
            self.imageData = imageData
            self.imagePrompt = imagePrompt
            self.timestamp = timestamp
            self.audioURL = audioURL
            self.audioDuration = audioDuration
            self.videoURL = videoURL
            self.videoDuration = videoDuration
            self.reasoning = reasoning
            self.stickerFileName = stickerFileName
            self.stickerImageData = stickerImageData
            self.turnId = turnId
            self.storedId = storedId
        }
    }

    @Published private(set) var messages: [Message] = []
    @Published private(set) var streamingText: String = ""
    @Published private(set) var reasoningText: String = ""
    @Published private(set) var isRunning = false
    @Published private(set) var lastError: String?
    @Published private(set) var lastRoundsUsed: UInt32 = 0

    /// 本轮是否已经把助手正文追加到 UI 并落库。
    ///
    /// ⚠️ 第 205 轮：现在**一回合只提交一次**（`commitTurn`），
    /// 所以它实际拦住的是"同一回合被提交两次"，而不是"每个 `.done` 提交一次"。
    /// （`.done` 是**每轮**一次的 —— 见 `consumer` 里的说明。）
    private var assistantCommittedThisTurn = false

    /// 最后一轮 `.done` 带回来的正文与结束原因。
    ///
    /// 用途只有一个：**流式累计与 `result.finalText` 都为空时的最后兜底**
    /// （例如 Anthropic 降级路径只回调一次 `on_done`）。
    /// ⚠️ 不要用它当"回合最终文本"——多轮时那只是**最后一轮**的内容，
    /// 会丢掉前面几轮（这正是"回复被截断"的旧病根）。
    private var lastRoundFullText = ""
    private var lastRoundFinishReason = ""

    /// 待用户确认的工具调用（P0 ③ 的"写入确认"）。
    ///
    /// 非 nil 时界面上要弹确认卡；Rust 已经把回合停在这一步
    /// （`finished_reason == "confirm_pending"`），等宿主批准/拒绝后重跑。
    @Published private(set) var pendingConfirmation: ToolConfirmation?

    /// 回合是否停在"等确认"。
    ///
    /// 与 `pendingConfirmation != nil` 分开：事件可能只带工具名而参数为空
    /// （那时确认卡没法回传，仍要如实告诉界面"这一轮在等确认"）。
    @Published private(set) var isAwaitingConfirmation = false

    /// 一次待确认的工具调用。
    struct ToolConfirmation: Equatable, Identifiable {
        var toolName: String
        /// 参数 JSON **原文**。回传时逐字匹配（Rust 按「名称+参数」精确比对，
        /// 见 agent.rs:1356），所以这里不做任何规范化。
        var argumentsJson: String
        /// 给用户看的一句话（工具名 + 参数摘要）。
        var summary: String

        var id: String { "\(toolName)|\(argumentsJson)" }
    }

    /// 上一次装配好的回合请求 —— "确认后重跑"用的是同一个。
    private var lastTurnRequest: AgentTurnRequest?
    private var lastTurnText = ""

    /// 本轮收据（按 `turnId`）—— 详见 `TurnReceipt`。
    ///
    /// 内存里留最近若干条，供聊天页"本轮收据"菜单即时打开；
    /// 同时落 `prompt_audit`（材料/轮数/工具/指纹）供重启后回读。
    @Published private(set) var receipts: [String: TurnReceipt] = [:]
    /// 内存里最多留多少条（够翻最近几轮即可；历史回读走 `prompt_audit`）。
    private static let receiptsInMemory = 20

    /// 本回合请求前采集的材料清单（见 `TurnManifest`）。
    private var lastManifest: TurnManifest?

    /// 本轮的工具裁剪决定（第 242 轮）—— 供收据解释"为什么少了几个工具"。
    private var lastTrimDecision: ToolTrim.Decision?
    /// 本轮装配现场算出的工具成本（来自 Rust 的 `ledger_tools` 事件）。
    ///
    /// 每轮重置：这是"这一轮"的事实，沿用上一轮的值会算错账。
    private var ledgerToolsJson: String?

    /// 当前会话绑定的伴侣。
    ///
    /// Rust 的 `load_companion` 按这个 id 读 `companions` 表拿到人设；
    /// nil 时回合仍能跑，但没有伴侣人设（Rust 侧人设注入会缺失）。
    var companionId: Int64?

    /// 最近一次 `send` 是否把用户消息追加进了内存数组。
    ///
    /// 与 `didPersist…` 分开：重试/重新生成要**同时**避免"重复气泡"与"重复落库"，
    /// 只拦一个就会出现「库里一条、界面两条」或反过来。
    private(set) var didAppendUserMessageForLastSend = false

    /// 最近一次 `send` 是否真的写入了用户消息。
    ///
    /// 重试的语义是「把刚才那条再发一次」，而失败的那次**已经把用户消息
    /// 落库了**（插入在发请求之前）。不跳过插入就会重复：界面两个气泡、
    /// 历史里两遍同一句话，模型看到两次提问。
    private(set) var didPersistUserMessageForLastSend = false

    private let log = Logger(subsystem: "com.yunian.ai", category: "chat")

    /// 会话类型（第 276 轮）。
    ///
    /// 群聊复用同一个 `ChatSession`，只是把 `conversationId` 当群 id、
    /// 类型换成 `.group` —— 消息落库与历史装载都跟着走，
    /// 不需要第二套聊天实现（那会让群聊与单聊的功能逐渐分叉）。
    let conversationType: MessageRepository.ConversationType

    /// 这一轮的**发言者**（群聊用）。
    ///
    /// ## 为什么必须与 `companionId` 分开
    ///
    /// `companionId` 在单聊里同时是三个东西：会话 id、人设 id、消息的
    /// `conversationId`。群聊里这三者不同：
    /// - 会话 id = 群 id（消息落在哪个会话）
    /// - 人设 id = 当前发言的成员（引擎按它加载人设）
    ///
    /// 混用会让「群消息被写进某个角色的私聊里」
    /// 或者「所有成员都用同一个人的口吻说话」—— 两种都很难看出来。
    ///
    /// `nil` = 单聊，发言者就是 `companionId`（行为与之前逐字一致）。
    let speakerId: Int64?

    init(companionId: Int64? = nil,
         conversationType: MessageRepository.ConversationType = .chat,
         speakerId: Int64? = nil) {
        self.companionId = companionId
        self.conversationType = conversationType
        self.speakerId = speakerId
    }

    /// 人设 / 工具 / 安全门都用这个 —— 群聊时是发言者，单聊时是角色本身。
    private var personaId: Int64? { speakerId ?? companionId }

    /// 引擎 `run_turn` 的 `companion_id`（加载人设 / 记忆作用域用）。
    ///
    /// ⚠️ 群聊**必须**是发言成员，不是群 id：
    /// - 群 id 是**会话** id（落库、读历史用它）；
    /// - 引擎拿 `companion_id` 去 `companions` 表加载人设
    ///   （`native_gateway.load_companion_profile(companion_id)`）。
    /// 传群 id 的话，引擎会当成某个同号角色（两张表各自自增，必然撞号）
    /// 或查不到人设 —— 群里每位成员都会用别人的口吻，或完全没有设定。
    var requestCompanionId: Int64? { personaId }

    /// 落库的 `senderId`。
    ///
    /// - 单聊：两端恒 **0**（与 Android 一致，方向靠 `isFromUser` 区分）。
    /// - 群聊：助手消息记发言成员（群里唯一能区分"谁说的"的依据）；
    ///   用户消息恒 0。
    ///
    /// ⚠️ 群聊那轮把这里的旧值 `0` 全换成了 `personaId`，而 `personaId`
    /// 在单聊里等于角色 id —— 结果单聊用户/助手消息的 senderId 变成了角色 id，
    /// 与 Android 的 0 契约分叉。这里按会话类型分开算。
    nonisolated static func storedSenderId(conversationType: MessageRepository.ConversationType,
                                           personaId: Int64?,
                                           isFromUser: Bool) -> Int64 {
        guard conversationType == .group, !isFromUser else { return 0 }
        return personaId ?? 0
    }

    /// 本会话是否已经成功装载过历史（`loadHistory` 成功跑完一次）。
    ///
    /// 为什么需要：会话可由快捷指令等非聊天页入口创建，
    /// 它们拿到的会话如果从没装载过历史，进聊天页时又会因
    /// 「复用会话」跳过装载 —— 页面一片空白、发消息也没有上下文。
    private(set) var hasLoadedHistory = false

    /// 发送一条用户消息并驱动一轮 Agent 回合。
    /// 把附件落盘，返回文件名（写进 `message_bodies.linkString`）。
    ///
    /// 为什么落盘而不是只留内存：聊天历史要能跨重启回读。
    /// `messages` 是内存数组，重启就没了；`linkString` 是 Android/iOS 共用的
    /// 文件引用字段（见 `MessageBody.kt`），图片文件名存这里，
    /// 装载时按它去 `attachmentsDirectory` 找字节。
    /// 从音频/视频文件读时长（`AVURLAsset`）。
    /// 拿不到就返回 nil —— 气泡按「未知时长」渲染，而不是假装 0 秒。
    /// （语音与视频气泡共用这一份；本地文件同步读足够快，与既有语音路径一致。）
    private static func mediaDuration(from url: URL?) -> TimeInterval? {
        guard let url else { return nil }
        let asset = AVURLAsset(url: url)
        let seconds = CMTimeGetSeconds(asset.duration)
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    /// `linkString` → 附件文件 URL。
    ///
    /// 实现收敛到 `AppPaths.attachmentURL(forLink:)` —— 删除消息时也要用同一套
    /// 解析规则清理文件，两处各写一份迟早漂移。
    private static func attachmentURL(forLink link: String) -> URL {
        AppPaths.attachmentURL(forLink: link)
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(link)
    }

    /// 发送一条文本（可附带一张图片）。
    ///
    /// - Parameter attachment: 要随消息发出的图片（第 244 轮，BACKLOG D2 的上一环）。
    ///   `nil` = 纯文本。**这是 iOS 侧第一个真正的视觉输入通路** ——
    ///   此前 `AgentTurnRequest.image` 一直写死 `nil`，所以聊天里的图片
    ///   只能是 AI 生成的，用户没法发图给模型看。
    /// - Parameter proactive: 主动留言（第 277 轮）——这是 App 自己生成的触发语，
    ///   不是用户输入，因此**跳过输入安全门**（否则"想主动说句话"这类措辞会被误拦）。
    ///   仍照常走人设组装、落库、通知；仅此一个开关区分。
    func send(_ text: String, attachment: MessageAttachment? = nil,
              in environment: AppEnvironment,
              insertUserMessage: Bool = true,
              appendUserMessage: Bool = true,
              proactive: Bool = false) async {
        // ⚠️ 两个标志必须在**任何早退之前**复位。
        // 早退（Agent 未就绪 / 安全门拦截）既没插库也没 append，
        // 若沿用上一次的值，重试会误判"已在库里/已显示"。
        didPersistUserMessageForLastSend = false
        didAppendUserMessageForLastSend = false

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 带图时允许空文本（"发一张图给它看"本身就是完整意图）
        guard !trimmed.isEmpty || attachment != nil, !isRunning else { return }
        guard let runtime = environment.runtime else {
            lastError = "Agent 未就绪"
            return
        }

        let sink = environment.streamSink
        let toolHost = environment.toolHost
        let companionId = self.companionId

        // 输入安全检查门：对应 Android `startSendMessage` 的那一段。
        // ⚠️ 它**不是**每回合无条件执行的 —— 仅在「全局无启用配置 && 当前伴侣无可用绑定」时
        // 才检查（详见 ChatInputGuard 的注释）。按直觉改成每回合检查会造成跨端不一致。
        // ⚠️ 主动留言（proactive）跳过：触发语是 App 自己写的角色指令，不是用户输入，
        // 过这道门会把"想主动说句话"当成违规内容拦掉（第 277 轮）。
        if let database = environment.database, !proactive {
            let activeEnabled = (try? environment.apiConfigs?.activeConfig()) != nil
            switch ChatInputGuard.evaluate(
                text: trimmed, database: database,
                companionId: personaId ?? 0, activeEnabled: activeEnabled
            ) {
            case .blocked(let reason):
                lastError = "内容违规: \(reason)"
                return
            case .checkFailed:
                lastError = "安全检查异常"
                return
            case .needsCheck:
                // Android 在这一支的末尾报「请先配置API」（先安全、后引导）
                lastError = "请先配置API：我 → API设置 → 添加密钥"
                return
            case .notChecked:
                break
            }
        }

        // ⚠️ 第 166 轮：落库。此前 `messages` 是纯内存数组，App 一重启
        // 聊天历史全丢 —— 现在写入 SQLite（messages + message_bodies + FTS 索引）。
        //
        // conversationId 用 companionId（iOS 侧无群聊数据模型，恒 chat）。
        // 落库失败**不阻断发送**：打招呼/首轮对话比持久化更重要，
        // 失败只进日志。
        let conversationId = companionId ?? 0
        // 带图时先落盘，拿到文件名再落库 —— 图片按「消息 id 或时间戳」命名，
        // 与 `Message.imageData` 的回读约定一致（见 `ChatSession` 里 imageData 的读取）。
        // 落盘后拿到文件名与最终 URL（第 253 轮：语音消息要 URL 才能播）。
        // 重试/重新生成时消息已经在内存里，附件也早已落过盘 ——
        // 再存一份只会多出一个永不引用的孤儿文件。
        let savedAttachment = (insertUserMessage || appendUserMessage)
            ? attachment.flatMap { AttachmentStore.save($0) } : nil
        let attachmentFileName = savedAttachment?.fileName
        var persistedUserMessageId: Int64?
        if insertUserMessage, let repo = messageRepository(for: environment) {
            do {
                let storedId = try repo.insert(
                    conversationId: conversationId,
                    conversationType: conversationType,
                    isFromUser: true,
                    senderId: Self.storedSenderId(conversationType: conversationType,
                                                  personaId: personaId,
                                                  isFromUser: true),
                    // 附件类型决定落库的 type：无附件 = TEXT，音频 = AUDIO，
                    // 视频 = VIDEO，其余（图片）= IMAGE。与 Android 的枚举名一致。
                    type: attachmentFileName == nil ? Self.textType
                        : (attachment?.kind == .audio ? Self.audioType
                            : (attachment?.kind == .video ? Self.videoType : Self.imageType)),
                    content: trimmed,
                    searchContent: trimmed,
                    attachmentFileName: attachmentFileName
                )
                persistedUserMessageId = storedId
                didPersistUserMessageForLastSend = true
            } catch {
                log.error("用户消息落库失败：\(error.localizedDescription, privacy: .public)")
            }
        }

        if appendUserMessage {
            messages.append(Message(
                role: .user,
            text: trimmed,
            imageData: attachment?.kind == .image ? attachment?.data : nil,
            // ⚠️ 参数顺序必须与 `Message` 的属性声明顺序一致
            // （`imageData` → `timestamp` → `audioURL` → `audioDuration`
            //   → `videoURL` → `videoDuration`）。
            timestamp: Date(),
            // 第 253 轮：语音消息带 URL 与时长，供气泡渲染与播放。
            audioURL: attachment?.kind == .audio ? savedAttachment?.url : nil,
            audioDuration: attachment?.kind == .audio
                ? Self.mediaDuration(from: savedAttachment?.url) : nil,
            // 视频（发视频）：URL 供气泡首帧/播放，时长从落盘后的文件读。
            videoURL: attachment?.kind == .video ? savedAttachment?.url : nil,
                videoDuration: attachment?.kind == .video
                    ? Self.mediaDuration(from: savedAttachment?.url) : nil
            ))
            // ⚠️ 回填库行 id：没有 storedId 的刚发消息**删不掉**
            // （删除入口要求 storedId != nil），重新生成也找不到它。
            if let persistedUserMessageId {
                messages[messages.count - 1].storedId = persistedUserMessageId
            }
            didAppendUserMessageForLastSend = true
        }
        // ⚠️ 缓冲与回合标志的复位已移进 `performTurn` ——
        // "确认后重跑"也要复位，放在这里会漏掉那条路径。

        // 对应 Android `AgentDialogueCoordinator` 在构造请求前的 `syncRuntimeConfig()`：
        // 每回合都重新同步 settings / credentials / stickers。
        // `AgentRuntime.setWorldbook` 是覆盖式注入，故世界书也必须每回合同步
        // （Android 侧由 `WorldbookRepository.syncActiveToRuntime` 负责，此前 iOS 漏了）。
        environment.syncRuntimeConfig()
        if let database = environment.database {
            WorldbookRuntimeSync.syncActiveToRuntime(
                runtime, database: database, companionId: personaId ?? 0
            )
        }

        // ⚠️ 第 206 轮（P0 ③）：这里是**用户可见性开关的落点** ——
        // 下发给模型的是 `gatedDefinitions`（按工具集过滤 + 按确认策略改类别），
        // 不是完整目录 `definitions`。
        let toolSettings = self.toolSettings(for: environment)

        // ⚠️ 第 242 轮：**按这一轮说了什么**再裁掉用不到的组。
        //
        // 真机数据：工具 Schema 占输入 62%（1,823 tok / 2,951），
        // 而一句「今天好累」用不到 `device_set_clipboard` 或 `device_open_url`。
        // 这些工具每轮都在付费，却几乎不会被调用。
        //
        // 裁剪规则刻意保守（见 `ToolTrim` 的注释）：只裁 `device` 组 ——
        // 猜错的代价是"这轮用不了、下轮就回来"（可逆）；
        // `chat` 是地基、`memory` 猜错会永久丢记忆（不可逆），都不裁。
        let trimDecision = ToolTrim.decide(userText: trimmed)
        let effectiveToolSettings = ToolTrim.merge(trimDecision, into: toolSettings)
        let gatedTools = AgentToolCatalog.gatedDefinitions(effectiveToolSettings)
        let contextSettings = self.contextSettings(for: environment)
        let history = historyForRequest(limit: contextSettings.historyLimit)

        // 收据要能解释"这轮为什么少了几个工具" —— 否则用户看到工具数变化会以为出 bug。
        lastTrimDecision = trimDecision

        // ── 本轮收据的材料清单（第 207 轮，P1）──
        // ⚠️ **必须在请求之前采集**，且用与 Rust `orchestration_options` 同一套参数
        // （`ContextProbe`）。事后重算会得到"看起来对、其实不是这一轮"的清单。
        lastManifest = captureManifest(environment: environment,
                                       contextSettings: contextSettings,
                                       toolSettings: toolSettings,
                                       query: trimmed,
                                       toolNames: gatedTools.map(\.name),
                                       droppedHistory: history.dropped)

        let request = AgentTurnRequest(
            // ⚠️ 第 278 轮：这里从移植以来一直是写死的 `nil` ——
            // 于是群聊的每一轮都用**发言成员自己的 COMPANION 记忆作用域**：
            // 群里说的话被记进那个角色的单聊记忆，群聊又召不回群里的记忆。
            // 引擎侧 `memory_selector` 全靠这个字段判 GROUP / COMPANION，
            // 规则与测法见 `GroupChatOrchestrator.requestGroupId`。
            groupId: GroupChatOrchestrator.requestGroupId(conversationType: conversationType,
                                                          companionId: companionId),
            historyJson: AgentRequestBuilder.encodeHistory(history.history),
            // ⚠️ **已知功能性缺口：iOS 侧没有任何 session/global 工具。**
            //
            // Android 主对话路径（`AgentDialogueCoordinator.kt`）传的是真实工具列表：
            // ```kotlin
            // tools = (AgentFacade.memoryToolDefinitions(context) +
            //     AgentFacade.skillToolDefinitions() +
            //     AgentFacade.toolDefinitionsFor(companionId, ToolRegistry.availableTools()))
            //     .distinctBy { it.name }
            // ```
            //
            // ## ⚠️ 但要注意：这不等于「模型看不到任何工具」
            // Rust `agent.rs::available_tool_definitions` 的拼接顺序是
            // `builtin → global → request.tools → core_plugin`，
            // **内置工具（send_sticker / emit_bubble / emit_segmented）不受
            // `request.tools` 门控，永远会注入模型**。
            // 因此 iOS 上模型**能**看到并调用这三个内置工具 ——
            // 缺的是记忆/技能/领域工具，以及 `send_sticker` 依赖的表情标签表。
            // （把这两件事分清很重要：否则会误判「反正没工具，stickers 也不用管」。）
            //
            // 影响面：
            //   - 模型无法主动读写记忆、调用技能、查询用户资料
            //   - `send_sticker` 会因为 `stickers` 为空而匹配不到标签
            //
            // 补全路径：按 Android 的三段式实现 `ToolDefinition` 组装，
            // 并经 `AgentToolHost` 提供调用实现。
            // 工具定义：记忆工具（Rust 提供）+ load_skill。
            //
            // ⚠️ 这不是可选项：`prompt_orchestrator.rs:270` 的技能目录菜单注入
            // 以 `available_tools` 含 `load_skill` 为前提；不加它，模型永远看不到技能目录。
            // 另注意内置工具（send_sticker 等）不受此字段门控、恒注入。
            // 领域工具（ToolRegistry）尚未移植，属已记录缺口。
            // ⚠️ 第 206 轮（P0 ③）：这里是**用户可见性开关的落点** ——
            // 下发给模型的是 `gatedDefinitions`（按工具集过滤 + 按确认策略改类别），
            // 不是完整目录 `definitions`。
            tools: gatedTools,
            maxRounds: AgentRequestBuilder.defaultMaxRounds,
            toolChoice: "auto",
            stickerProbability: 0,
            // ⚠️ 第 244 轮：这里从移植以来一直是写死的 `nil` ——
            // 所以视觉输入这条链路**从来没被用过**。现在接上附件。
            // 用 base64 而不是 path：Rust 侧两种都支持，但 path 在沙盒里
            // 会因容器路径变化（每次安装 UUID 都不同）而失效，
            // 而 base64 是自包含的 —— 一次请求里数据跟着走，没有"文件找不到"这种失败态。
            //
            // ⚠️ 只有**图片**附件才进视觉输入：语音/视频不是图，把它们的
            // 字节塞进 `ImageInput` 等于让 Rust 拿一段 m4a/mp4 当图片解码。
            image: attachment?.kind == .image ? attachment.map { att in
                ImageInput(
                    path: nil,
                    base64Data: att.data?.base64EncodedString(),
                    mimeType: att.mimeType
                )
            } : nil,
            systemPrompt: nil,
            // ⚠️ 第 278 轮：这里从移植以来一直是写死的 `nil` ——
            // 于是 `GroupChatOrchestrator` 注释里写的"每个角色都能看见群里的人是谁"
            // **从来没成立过**：引擎侧 `env_static_context` 拿到的 name map 永远是空的，
            // 「群聊成员：ID 1 = 小鱼…」这一行从没进过 prompt。
            // 群聊页算出来的 `nameMapJSON` 也没人接（算了就扔）。
            // 现在按会话类型填：群聊查库现编，单聊给 nil。
            companionNameMapJson: groupNameMapJson(environment: environment)
        )

        // 记住这一回合的请求：确认门批准/拒绝后要**重跑同一个请求**
        // （Rust 的审批是一次性的，重跑时匹配的调用才直接执行）。
        lastTurnRequest = request
        lastTurnText = trimmed
        await performTurn(request: request, text: trimmed, environment: environment)
    }

    /// 这一轮要下发的「群聊成员」名册。单聊返回 `nil`。
    ///
    /// 名册由库现读（见 `GroupChatOrchestrator.nameMapJSON(groupId:database:)`），
    /// 不在调用方手里传来传去 —— 名册是会话的当前事实，任何一处留着旧名单
    /// 都会让角色对着已经退群的人说话，而且不报错。
    ///
    /// 单聊返回 `nil` 而不是空 map：引擎只在条目 > 1 时渲染这一段，
    /// 但 `nil` 在日志里表示"这不是群聊"，比一个空 `{}` 好读。
    private func groupNameMapJson(environment: AppEnvironment) -> String? {
        // `companionId` 在群聊里就是群 id（消息落在哪个会话）；单聊为 nil 或角色 id，
        // 两种都不该查群——所以只认 `conversationType == .group`。
        guard conversationType == .group,
              let groupId = companionId,
              let database = environment.database else { return nil }
        return GroupChatOrchestrator.nameMapJSON(groupId: groupId, database: database)
    }

    /// 跑一个**已经装配好**的回合请求。
    ///
    /// `send`（新消息）与"确认后重跑"共用这一段 —— 重跑不能再走 `send`：
    /// 那会重复插入用户消息、重复落库、重复显示。
    private func performTurn(request: AgentTurnRequest, text: String,
                             environment: AppEnvironment) async {
        guard let runtime = environment.runtime else {
            lastError = "Agent 未就绪"
            return
        }
        let sink = environment.streamSink
        let toolHost = environment.toolHost
        // ⚠️ 引擎按 companion_id 加载人设：群聊必须是**当前发言成员**，
        // 不是会话所在的群 id（见 `requestCompanionId` 的注释）。
        let engineCompanionId = requestCompanionId

        // 清掉上一回合残留的工具调用明细（BACKLOG E4）。
        // 回合串行，正常不会残留；确认后重跑会复用同一个宿主，清一次更稳。
        _ = toolHost.drainToolCalls()

        // 运行态由这里管：新消息与"确认后重跑"共用同一条路径。
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }

        streamingText = ""
        reasoningText = ""
        lastError = nil
        assistantCommittedThisTurn = false
        lastRoundFullText = ""
        lastRoundFinishReason = ""
        // 本轮开始打点：REASONING 行的 durationMs 由它算（见 turnStartedAt）
        turnStartedAt = Date()

        let stream = sink.makeStream()

        let consumer = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { return }
                switch event {
                case let .textDelta(delta):
                    self.streamingText += delta
                case let .reasoningDelta(delta):
                    self.reasoningText += delta
                case let .done(fullText, finishReason):
                    // ⚠️ 第 205 轮：**`onDone` 不是回合结束信号，它是"每一轮"的信号。**
                    //
                    // Rust 的 `run_turn_inner` 在**轮次循环里**每轮调一次
                    // `native.send_stream(...)`（agent.rs:1251-1252），而
                    // `send_stream` 每被调一次就 `sink.on_done(...)`
                    // （native_gateway.rs:926 / :1222）。
                    // 于是工具轮 / 多轮叙述的回合会来**多次** `.done`。
                    //
                    // 之前在这里直接 `complete()` → 第一次 `.done` 就把
                    // `assistantCommittedThisTurn` 置真，**后续轮次的正文整段丢掉**
                    // （这就是"回复被截断"的真身：留下的往往是第一轮的引子）。
                    // 现在这里只记录本轮结果，提交统一放在回合末（见 `commitTurn`）。
                    self.lastRoundFullText = fullText
                    self.lastRoundFinishReason = finishReason
                    // 轮次边界补一个空行：多轮叙述（"边调边说"）的各轮文本
                    // 会累积进同一个气泡，不加分隔就会粘成一段。
                    // 末尾多出来的空行在 `commitTurn` 里会被 trim 掉。
                    if !self.streamingText.isEmpty, !self.streamingText.hasSuffix("\n\n") {
                        self.streamingText += "\n\n"
                    }
                case let .error(message):
                    self.lastError = message
                }
            }
        }

        let result: AgentTurnResult = await withCheckedContinuation { continuation in
            AgentHostThreading.turnQueue.async {
                let outcome = runtime.runTurnStream(
                    request: request,
                    companionId: engineCompanionId,
                    toolHost: toolHost,
                    sink: sink
                )
                continuation.resume(returning: outcome)
            }
        }

        // 强制收束：Rust 未回调 onDone/onError 时（非流式降级 / 异常路径）
        // AsyncStream 不会自行结束，这里必须显式关闭，否则 await consumer.value 永久挂起。
        sink.closeAll()
        await consumer.value

        // 取走本回合的工具调用明细（BACKLOG E4）：之后要写进调度日志。
        // 必须在 `applyEvents` / 提交之前取 —— 那之后没有新的工具执行。
        let dispatchToolCalls = toolHost.drainToolCalls()

        lastRoundsUsed = result.roundsUsed
        if let error = result.error, !error.isEmpty {
            lastError = error
            log.error("回合失败：\(error, privacy: .public)")
        }
        // 本轮的唯一标识：助手消息、REASONING 行、`prompt_audit.sessionId` 都用它。
        // ⚠️ 在**提交之前**生成 —— 收据要在提交时一起落库（两处各生成一次会错位）。
        let turnId = UUID().uuidString
        // 供应商回执的用量：**只看事件流**（sink 不带它）。
        // Rust 每轮推一条 `kind == "usage"`（agent.rs:1294）；多轮要相加 ——
        // 每一轮都把上下文重发了一遍，真实花费就是各轮之和。
        let usage = TurnReceipt.Usage.parseAll(events: result.events)
        // ⚠️ 第 119 轮：消费回合内产生的 AgentEvent。
        // StreamSink 只有 text/reasoning/done/error 四个回调，**没有事件回调**
        // （已核对生成的绑定 L3733-3755），sticker 等事件只存在于
        // `AgentTurnResult.events` 里。此前完全没读它 ——
        // 于是模型调 send_sticker 成功也无声无息。
        applyEvents(result.events, environment: environment)

        // ⚠️ 第 206 轮（P0 ③ 写入确认）：**确认门停下的回合不算完成**。
        //
        // Rust 对需要确认的工具会在这里停下：`finished_reason="confirm_pending"`、
        // `final_text=""`，并把 `confirm_request` 事件交给宿主
        // （agent.rs:1347-1372）。此时：
        //   · **不提交**（否则那段引子会先落一条消息，重跑后再落一条 → 重复气泡）
        //   · **不触发生图**（回合并未结束）
        //   · 缓冲清掉：重跑时模型会把同一轮重新输出一遍
        if result.finishedReason == "confirm_pending" {
            // 确认门停下也算一次调度（finishedReason 如实记 confirm_pending）——
            // 否则"点了确认却什么都没发生"时，日志里只能看到半截。
            recordDispatchLog(
                result: result, turnId: turnId, toolCalls: dispatchToolCalls,
                request: request, query: text, environment: environment
            )
            streamingText = ""
            reasoningText = ""
            isAwaitingConfirmation = true
            return
        }
        isAwaitingConfirmation = false

        // 提交**一次**：整回合的正文 + 整回合的思考过程（第 205 轮）。
        commitTurn(result: result, turnId: turnId, environment: environment)

        // ── 本轮收据（第 207 轮，P1）──
        // 清单来自请求前采集（`lastManifest`），用量来自事件流，
        // 合成后**内存留一份**（供菜单即时打开）并**落 `prompt_audit`**（供重启后回读）。
        finishReceipt(turnId: turnId,
                      usage: usage,
                      result: result,
                      environment: environment)

        // ── 调度日志（BACKLOG E4）──
        // 与 `prompt_audit` 互补：那边记"编排内容"，这边记"调度过程"。
        // 排「该回复没回复」时，provider/model、轮数、完成原因、工具明细都在这里。
        recordDispatchLog(
            result: result, turnId: turnId, toolCalls: dispatchToolCalls,
            request: request, query: text, environment: environment
        )

        // ⚠️ 第 160 轮：回合结束后尝试生图。
        // Kotlin 在 `ChatGenerationManager.kt:1419-1456` 用**独立协程**做这件事，
        // 绝不阻塞聊天主流程；这里同样放在 `defer` 之外、`isRunning` 置回 false
        // **之前**调用，保证用户看到的"停止"状态与生图互斥。
        await maybeTriggerImageGen(
            userText: text,
            aiText: result.finalText,
            environment: environment
        )
    }

    /// 写一条调度日志（BACKLOG E4）。
    ///
    /// provider/model 取**当前启用渠道**：对话线路与它同源
    /// （`ApiConfigRepository.activate` 的约定），不会出现"日志里的模型
    /// 与真正发请求的渠道不一致"。
    private func recordDispatchLog(
        result: AgentTurnResult,
        turnId: String,
        toolCalls: [AgentToolCallRecord],
        request: AgentTurnRequest,
        query: String,
        environment: AppEnvironment
    ) {
        let active = (try? environment.apiConfigs?.activeConfig()) ?? nil
        AgentDispatchLogStore.record(
            companionId: companionId,
            // 单聊的 conversationId 恒等于 companionId（iOS 无群聊模型）。
            sessionId: String(companionId ?? 0),
            dispatchId: turnId,
            provider: active?.provider ?? "",
            model: active?.model ?? "",
            startedAt: turnStartedAt,
            completedAt: Date(),
            roundsUsed: result.roundsUsed,
            finishedReason: result.finishedReason,
            error: result.error,
            toolNames: request.tools.map(\.name),
            toolCalls: toolCalls,
            events: result.events,
            querySummary: query,
            database: environment.database
        )
    }

    /// 组装并留存本轮收据。
    private func finishReceipt(turnId: String,
                               usage: TurnReceipt.Usage?,
                               result: AgentTurnResult,
                               environment: AppEnvironment) {
        // ⚠️ 第 241 轮：这里原先静默 `return`。`lastManifest` 是**请求前**采集的，
        // 任何让它在收尾时变成 nil 的路径（重试、并发回合、异常提前返回）
        // 都会让账本**悄悄不落库**，而界面上那一轮看起来完全正常
        // （数字来自内存里的 receipt）。这类"只在数据库里缺一条"的 bug
        // 没有日志就只能靠猜 —— 所以这里必须留痕。
        guard let manifest = lastManifest else {
            TurnReceiptStore.auditTraceForMissingManifest(turnId: turnId)
            return
        }
        let settings = environment.apiConfigs.map { ToolSettings.load(from: $0) } ?? ToolSettings()
        // 线路/模型名：**走与回合同一套解析**（`resolve(.chat)`），
        // 而不是读"当前启用渠道"那一行 —— 收据要回答"这一轮到底走的哪条线"。
        let route = try? environment.apiConfigs?.resolve(purpose: .chat)
        let receipt = TurnReceipt(
            turnId: turnId,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            companionId: personaId ?? 0,
            provider: route?.provider ?? "",
            model: route?.model ?? "",
            segments: manifest.segments,
            usage: usage,
            roundsUsed: result.roundsUsed,
            finishReason: result.finishedReason,
            toolNames: manifest.toolNames,
            systemPromptHash: manifest.systemPromptHash,
            skipped: manifest.skipped + confirmNote(settings: settings), ledgerToolsJson: ledgerToolsJson
        )
        receipts[turnId] = receipt
        // 内存只留最近若干条（其余靠 prompt_audit 回读）
        if receipts.count > Self.receiptsInMemory {
            let overflow = receipts.count - Self.receiptsInMemory
            for key in receipts.keys.prefix(overflow) { receipts.removeValue(forKey: key) }
        }
        TurnReceiptStore.saveAudit(receipt, database: environment.database)
        if let usage {
            TurnReceiptStore.recordTokenUsage(usage,
                                              companionId: personaId ?? 0,
                                              database: environment.database)
        }
    }

    /// 确认门相关的"说明"（不写进 skipped 的"跳过"语义里会误导 ——
    /// 这些工具**送了**，只是要问过用户）。
    private func confirmNote(settings: ToolSettings) -> [String] {
        let gated = manifestToolNames().filter { settings.confirmTools.contains($0) }
        guard !gated.isEmpty else { return [] }
        return ["需要你确认后才执行的工具：" + gated.joined(separator: " / ")]
    }

    private func manifestToolNames() -> [String] {
        lastManifest?.toolNames ?? []
    }

    // MARK: - 写入确认（P0 ③）

    /// 放弃待确认（离页 / 取消）：**只登记拒绝，不重跑**。
    ///
    /// 与 Android `AgentConfirmGuard` 的 fail-closed 同一条原则：
    /// 没有确认界面的回合上，写操作不得被放行。
    /// 不重跑的理由很实际 —— 用户已经离开这一页了，重跑只是白烧一次请求；
    /// 而"拒绝"是一次性的，将来匹配到同名同参数的调用时会被消费掉。
    func abandonConfirmation(in environment: AppEnvironment) {
        guard let pending = pendingConfirmation else { return }
        environment.runtime?.rejectTool(name: pending.toolName, args: pending.argumentsJson)
        pendingConfirmation = nil
        isAwaitingConfirmation = false
    }

    /// 批准 / 拒绝一次待确认的工具调用，并**重跑同一个回合**。
    ///
    /// ## 为什么是"重跑"而不是"继续"
    /// Rust 的审批是一次性授权：`approveTool(name:args:)` 把
    /// `(工具名, 参数)` 记进一个集合（agent.rs:819-821），**下次回合**中
    /// 匹配的调用才直接执行（用完即失效）；`rejectTool` 则让重跑时
    /// 把「用户拒绝」回灌给模型（agent.rs:825-827 + :1376-1380）。
    /// 也就是说回合在 `confirm_pending` 时**已经结束**了，宿主必须重跑。
    ///
    /// 重跑用的是 `lastTurnRequest`（与首次完全同一个请求）——
    /// 历史、工具、设置都不变，只有审批状态变了。
    func resolveConfirmation(approve: Bool, in environment: AppEnvironment) async {
        guard let pending = pendingConfirmation,
              let runtime = environment.runtime,
              let request = lastTurnRequest else { return }
        if approve {
            runtime.approveTool(name: pending.toolName, args: pending.argumentsJson)
        } else {
            runtime.rejectTool(name: pending.toolName, args: pending.argumentsJson)
        }
        pendingConfirmation = nil
        isAwaitingConfirmation = false
        await performTurn(request: request, text: lastTurnText, environment: environment)
    }

    // MARK: - 生图协调

    /// 回合结束后的生图尝试。
    ///
    /// ## 权威来源（第 160 轮）
    /// Kotlin `ChatGenerationManager.kt:1419-1456`：
    /// 独立协程 + 总开关预检（:1420）+ 异常全吞（生图失败绝不影响聊天）。
    ///
    /// ## iOS 侧的开关从哪来
    /// Kotlin 用 DataStore 的 `image_gen_enabled`（默认 false）。
    /// iOS 侧没有那份设置，故此处**恒不自动触发**，除非：
    /// - 用户已在「AI 生图」页保存过配置（见 `ImageGenStore`）
    ///
    /// 这样默认行为与 Kotlin 的 `DEFAULT_IMAGE_GEN_ENABLED = false` 一致，
    /// 不会在用户没要生图时突然弹图。
    ///
    /// ⚠️ 未做：per-companion override（Kotlin 的
    /// `ChatDetailSettingsStore` 那套）。iOS 恒传空 override。
    private func makeImageCoordinator(
        environment: AppEnvironment,
        requireEnabled: Bool = true
    ) -> ImageGenCoordinator? {
        // ⚠️ 第 161 轮：`var` 而非 `let` —— saveLastGenAt 闭包要改它。
        // 未配置 → 不触发。手动路径传 `requireEnabled: false`：
        // 用户点名要图时，不应被「自动生图」开关挡住（开关只管家自动触发）。
        guard let loaded = ImageGenStore.load(requireEnabled: requireEnabled) else { return nil }

        // ⚠️ 第 203 轮（P0 ②）：改用**「生图」线路**指向的渠道，而不是
        // 「当前启用渠道」。理由很直接：当前启用渠道是**对话**用的那家，
        // 它多半只提供对话模型；拿它去打 /images/generations 是注定的 404。
        // 取法由 `ApiConfigRepository.resolve` 统一给出（绑定 → 行；无绑定 → 当前启用），
        // 所以**没配过多线路的库行为与改动前完全一致**。
        guard let repo = environment.apiConfigs,
              let route = (try? repo.resolve(purpose: .image)) ?? nil else { return nil }
        var prefs = loaded

        // apiKey 取一次，避免闭包里重复读 Keychain
        // 第 186 轮：按**该条配置**解析 key（不再是全局单槽）
        let apiKey = KeychainStore.resolvedAPIKey(configId: route.configId)

        var coordinator = ImageGenCoordinator(
            deps: .init(
                global: prefs.global,
                override: .init(),
                mainConnection: (route.baseUrl, apiKey),
                configBaseUrl: route.baseUrl,
                configApiKey: apiKey,
                // 第 204 轮：模型名也是「生图线路」的一部分 ——
                // 不传的话请求体是 `{"model": ""}`，任何服务端都拒。
                imageModel: route.model,
                lastGenAtMs: prefs.lastGenAtMs,
                saveLastGenAt: { ms in
                    prefs.lastGenAtMs = ms
                    ImageGenStore.save(prefs)
                }
            )
        )
        // ⚠️ 第 162 轮：闭包里必须显式 self.（ChatSession 是 class，
        // 闭包是 escaping）。CI（ca98194）报 3 处
        // "reference to property 'messages'/'lastError' in closure
        //  requires explicit use of 'self'"。
        coordinator.onMessage = { [weak self] (text: String, isError: Bool) in
            self?.messages.append(Message(role: .assistant, text: text, isSticker: false))
            // ⚠️ 生图失败**不是回合失败**：不能写 `lastError`。
            // 写它会触发 ChatViewModel 的失败订阅，把上一轮的 pendingRetrySnapshot
            // 变成"可重试项" —— 聊天明明成功了，界面却弹出「发送失败 + 重试」，
            // 点重试还会再生成一条助手回复（复审发现 2）。
            // 错误文本已经作为一条助手消息显示在对话里，日志留痕即可。
            if isError {
                self?.log.error("生图失败：\(text, privacy: .public)")
            }
        }
        coordinator.onImages = { [weak self] (datas: [Data], prompt: String) in
            // 一条图片消息一张图（Kotlin ImageGenTrigger.kt:367-384）。
            // ⚠️ 第 165 轮：把字节带进消息，不再是 "[图片]" 文本占位。
            // text 仍存 "[图片]"，与 Android 的系统保留标签约定一致
            // （ImageGenTrigger.kt:408-409），但真值在 imageData 上。
            //
            // ⚠️ 第 167 轮：写文件 + 落库 + 填 linkString。
            // 上一版只在内存里带字节 —— App 一重启图就没了。
            // Kotlin 把图存 `getExternalFilesDir/generated_images`
            // （ImageGenerationProvider.kt:51-55 明确**不可用 cache**）；
            // iOS 侧对应物是 Application Support 下的 generated_images。
            //
            // ⚠️ 落库失败**不阻断**渲染：图已经在屏幕上了，
            // 重启后少这一条比"这条消息挡住下一张"好。
            for data in datas {
                guard let self else { return }
                self.messages.append(
                    Message(role: .assistant, text: "[图片]", isSticker: false,
                            imageData: data, imagePrompt: prompt))
                let index = self.messages.count - 1
            // 需要 repo 才能落库；拿不到就只在内存里显示
            //（拿不到 database 的情况极少，且上面已 guard 过一次）。
                if let repo = self.messageRepository(for: environment),
                   let storedId = self.persistImage(data: data, prompt: prompt, repo: repo) {
                    // ⚠️ 必须回填：否则这条图片消息不能删、不能重新生成，
                    // 且 `loadHistory` 的去重键对不上会产生重复图片气泡。
                    self.messages[index].storedId = storedId
                }
            }
        }

        return coordinator
    }

    /// 自动触发（回合结束后调用）：由关键词 + 冷却 + 概率决定要不要配图。
    private func maybeTriggerImageGen(
        userText: String,
        aiText: String,
        environment: AppEnvironment
    ) async {
        guard var coordinator = makeImageCoordinator(environment: environment) else { return }
        _ = await coordinator.run(
            userText: userText,
            aiText: aiText,
            companionId: companionId ?? 0
        )
    }

    /// **用户主动要一张图**（第 228 轮，BACKLOG B2 的入口）。
    ///
    /// 与自动路径共用 `makeImageCoordinator` —— 线路解析、Keychain 取 key、
    /// 模型名校验只有一处，两条路才不会漂（漂了的后果是"自动能出图、手动不能"）。
    ///
    /// - Returns: 失败时给界面看的一句话；成功返回 nil（成功由消息流表达）。
    func requestImage(prompt: String, in environment: AppEnvironment) async -> String? {
        guard var coordinator = makeImageCoordinator(
            environment: environment, requireEnabled: false
        ) else {
            return "还没配置生图：先到「我 → AI 能力 → 用途线路」，给生图线路指定渠道与模型"
        }
        let outcome = await coordinator.runManual(prompt: prompt, companionId: companionId ?? 0)
        guard !outcome.triggered else { return nil }
        return outcome.message ?? "生图没有成功"
    }

    // MARK: - 事件落地
    /// 把回合事件转成界面消息。
    ///
    /// ## 表情消息的编码约定（**与 Android 全仓统一**）
    /// `AiResponseFinalizer.kt:448-449`：
    /// > 贴纸消息编码约定：**普通 TEXT 消息，内容为 `[stickerId]`**，
    /// > 由渲染层识别为表情包（`MessageType` 无 STICKER 枚举，全仓库统一此约定）。
    ///
    /// 所以这里 text 存 `[<entryId>]`，渲染层据此判断是不是表情。
    ///
    /// `AgentEvent.extra` 的格式（agent.rs:441-444）**不是 JSON**，是 KV 串：
    ///     entry_id=123;file_name=custom_1699_1.png
    /// 需要手工解析，不能想当然按 JSON 解。
    private func applyEvents(_ events: [AgentEvent], environment: AppEnvironment) {
        // 账本的"工具成本"来自 Rust 装配现场（第 233 轮）。
        // 内置工具的定义只在 Rust 侧，我们拿不到 —— 所以不能自己估。
        if let ledger = events.last(where: { $0.kind == "ledger_tools" }) {
            ledgerToolsJson = ledger.text
            // 取证：把事件原文长度与前 200 字记下来 —— 区分"Rust 没给工具"与"iOS 丢了"
            Logger(subsystem: "com.yunian.ai", category: "ledger")
                .notice("event len=\(ledger.text.count, privacy: .public) head=\(String(ledger.text.prefix(200)), privacy: .public)")
        } else {
            ledgerToolsJson = nil
        }
        // 确认门：Rust 停下回合时，把**待确认的那次调用**交出来
        // （agent.rs:1360-1364，text = 工具名，extra = 参数 JSON）。
        // 这里只负责把它变成界面上的一张卡；批准/拒绝与重跑见 `resolveConfirmation`。
        if let event = events.last(where: { $0.kind == "confirm_request" }) {
            pendingConfirmation = ToolConfirmation(
                toolName: event.text,
                argumentsJson: event.extra,
                summary: Self.confirmationSummary(toolName: event.text,
                                                   argumentsJson: event.extra)
            )
        } else {
            pendingConfirmation = nil
        }

        // ⚠️ 第 205 轮：思考过程**也走事件流**，别只认 sink。
        //
        // Rust 在解析响应时会额外推一条 `kind == "reasoning"` 的事件
        // （agent.rs:1303-1311），它与 `sink.on_reasoning_delta` 是**两条路**：
        //   · 流式请求：装配好的响应体里也带 reasoning_content → 事件是重复的
        //   · 非流式请求（`stream_sink.is_none()`，如 Anthropic 降级路径）
        //     或任何 sink 没交付增量的情况 → **事件是唯一来源**
        // 此前这里只处理 `kind == "sticker"`，那条事件被静默丢掉 ——
        // 于是"有时候有思考过程、有时候没有"多了一个成因。
        //
        // 只在 sink 什么都没给时才用事件，避免与增量拼成两遍。
        if reasoningText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let last = events.last(where: { $0.kind == "reasoning" }),
           !last.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reasoningText = last.text
        }

        for event in events where event.kind == "sticker" {
            let fields = parseKeyValues(event.extra)
            let entryId = fields["entry_id"] ?? ""
            guard !entryId.isEmpty else { continue }

            // ⚠️ 第 202 轮：**不能只信 entry_id**。
            //
            // 真机症状：表情库里 25 张都正常显示（说明行在、文件也在），
            // 但模型发出来的表情在聊天页**只能渲染成占位符**，甚至什么都没有。
            //
            // 成因：`updateStickers(stickers: [String])` 下发的**只是标签名**，
            // 生成绑定的原文写明它「供 builtin_send_sticker 精确匹配校验与
            // 无匹配报告展示」—— 它**本来就不负责产出本地 entry_id**。
            // 因此事件里的 `entry_id` 来自 Rust 侧存储实现，其 id 空间
            // 不保证与本地 `sticker_entries.id` 一致。
            //
            // 而事件同时带着 `file_name`（agent.rs 的 KV 串格式：
            // `entry_id=123;file_name=custom_1699_1.png`）。**文件名是物理标识**，
            // 不依赖任何一侧的 id 分配 —— 所以拿它兜底反查本地行。
            let database = environment.database
            let eventFileName = fields["file_name"] ?? ""

            var resolvedId: Int64?
            if let numericId = Int64(entryId), let database,
               StickerBubbleModel(entryId: numericId, database: database) != nil {
                resolvedId = numericId
            } else if !eventFileName.isEmpty, let database {
                resolvedId = (try? database.pool.read { db in
                    try Int64.fetchOne(
                        db,
                        sql: "SELECT id FROM sticker_entries WHERE fileName = ? LIMIT 1",
                        arguments: [eventFileName])
                }) ?? nil
            }

            guard let resolvedId else {
                log.error("表情事件落不到本地条目，已丢弃：entry_id=\(entryId, privacy: .public) file_name=\(eventFileName, privacy: .public)")
                continue
            }

            // 内容 = "[<entryId>]"，与 Android 约定一致；
            // 同时带上 file_name 与**图片字节**供渲染层直接使用
            // （不依赖任何一侧的 id 空间，也不依赖事后异步解析）。
            var fileName = eventFileName
            if fileName.isEmpty, let database,
               let model = StickerBubbleModel(entryId: resolvedId, database: database) {
                fileName = model.fileName
            }
            var imageData: Data?
            if !fileName.isEmpty, let dir = try? AppPaths.stickersDirectory() {
                imageData = try? Data(contentsOf: dir.appendingPathComponent(fileName))
            }

            messages.append(
                Message(role: .assistant, text: "[\(resolvedId)]", isSticker: true,
                        stickerFileName: fileName.isEmpty ? nil : fileName,
                        stickerImageData: imageData))
            let stickerMessageIndex = messages.count - 1
            // ⚠️ 第 204 轮：**必须落库**。
            //
            // 在此之前只 append 到内存数组 —— 于是"重启后表情整条消失"，
            // 与上一轮修的"思考过程离开聊天页就丢"是**同一类缺口**：
            // 界面上看得见、库里没有，重载路径自然拿不回来。
            //
            // Android 侧一直是这样做的：`AiResponseFinalizer.flushPendingSticker`
            // 把表情当**普通 ChatMessage** 落库（`content = "[$stickerId]"`、
            // `isFromUser = false`），靠全仓统一的正文约定在渲染层还原。
            if let storedId = persistProtocolMessage(
                text: "[\(resolvedId)]", isFromUser: false,
                environment: environment
            ) {
                messages[stickerMessageIndex].storedId = storedId
            }
            log.info("表情已落地：entry_id=\(resolvedId, privacy: .public) file=\(fileName, privacy: .public) bytes=\(imageData?.count ?? -1, privacy: .public)")
        }
    }

    /// 把待确认的调用翻成**一句人话**（工具名 + 参数摘要）。
    ///
    /// 确认卡上只写 `save_memory` 用户看不懂 —— 要把"要做什么"说出来；
    /// 参数原样带上（截断到 300 字），因为写剪贴板/记记忆的内容本身就是
    /// 用户要审的东西。
    private static func confirmationSummary(toolName: String, argumentsJson: String) -> String {
        let action: String
        switch toolName {
        case "save_memory": action = "把一段内容记进长期记忆"
        case "consolidate_memory": action = "整理长期记忆"
        case "device_set_clipboard": action = "写入系统剪贴板"
        case "device_open_url": action = "打开一个链接（会切到浏览器或其它 App）"
        case "device_notify": action = "发一条系统通知"
        default: action = "执行工具 \(toolName)"
        }
        let args = argumentsJson.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !args.isEmpty, args != "{}" else { return action }
        let shown = args.count > 300 ? String(args.prefix(300)) + "…" : args
        return "\(action)：\(shown)"
    }

    /// 读工具可见性 / 写入确认策略（`app_meta`；没配过就是默认值）。
    private func toolSettings(for environment: AppEnvironment) -> ToolSettings {
        guard let repo = environment.apiConfigs else { return ToolSettings() }
        return ToolSettings.load(from: repo)
    }

    /// 读上下文选项（历史条数上限 / WORKING 记忆上限）。
    private func contextSettings(for environment: AppEnvironment) -> ContextSettings {
        guard let repo = environment.apiConfigs else { return ContextSettings() }
        return ContextSettings.load(from: repo)
    }

    /// 采集本轮收据的材料清单（请求前调用，见 `TurnManifest` 的说明）。
    private func captureManifest(environment: AppEnvironment,
                                 contextSettings: ContextSettings,
                                 toolSettings: ToolSettings,
                                 query: String,
                                 toolNames: [String],
                                 droppedHistory: Int) -> TurnManifest {
        let orchestrator = ContextProbe.makeOrchestrator(stores: environment.stores)
        let options = ContextProbe.makeOptions(
            ownerName: KeychainStore.string(for: KeychainStore.Key.ownerName),
            timezone: TimeZone.current.identifier,
            workingMemoryLimit: contextSettings.workingMemoryLimit,
            toolNames: toolNames
        )
        // 群聊要采集发言成员自己的画像与 GROUP 作用域 —— 与真实回合一致
        // （`requestCompanionId` / `requestGroupId`），不能用「默认角色 + 单聊」。
        let speaker: CompanionRepository.Companion? = {
            guard let id = personaId, let repo = environment.companions else { return nil }
            return try? repo.fetch(id: id)
        }()
        let profile = ContextProbe.makeProfile(speaker ?? environment.defaultCompanion,
                                               role: environment.agentRole)
        return TurnReceipt.captureManifest(
            orchestrator: orchestrator,
            companion: profile,
            companionId: personaId,
            groupId: GroupChatOrchestrator.requestGroupId(conversationType: conversationType,
                                                          companionId: companionId),
            query: query,
            options: options,
            toolNames: toolNames,
            toolSettings: toolSettings,
            contextSettings: contextSettings,
            // 回复语言：读的是**与回合同一处**的存储（app_meta），
            // 否则收据会显示一条与实际下发不一致的指令。
            replyLanguage: environment.apiConfigs
                .flatMap { ReplyLanguage.load(from: $0).languageName },
            droppedHistory: droppedHistory
        )
    }

    /// 取某条助手消息的收据。
    ///
    /// 两级：**内存**（本轮刚跑完，含供应商回执用量）→ **`prompt_audit`**
    /// （重启后仍能看清单，但没有 token —— 见 `TurnReceiptStore.loadAudit` 的说明）。
    func receipt(for message: Message, environment: AppEnvironment) -> TurnReceipt? {
        guard let turnId = message.turnId, !turnId.isEmpty else { return nil }
        if let cached = receipts[turnId] { return cached }
        return TurnReceiptStore.loadAudit(turnId: turnId, database: environment.database)
    }

    /// 解析 `k=v;k=v` 形式的 KV 串。
    private func parseKeyValues(_ raw: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in raw.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                out[String(kv[0]).trimmingCharacters(in: .whitespaces)] =
                    String(kv[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        return out
    }

    /// 用户手动发送一个表情。
    ///
    /// ## 为什么需要（第 120 轮）
    /// 在此之前表情只能由**模型**通过 `send_sticker` 发出，用户被绑在
    /// "等模型心情好"上。而 `sticker_pick` 的挑选逻辑本就是共享的 ——
    /// 用户手动选只是把"谁发起"换掉，链路完全复用。
    ///
    /// ## 发送前先落一次使用计数
    /// 与 `StickerToolBridge` 命中后的处理一致（`modelUsageCount + 1`
    /// 改为 `userUsageCount + 1`），否则偏好统计里用户发的不算，越用它越排后面。
    func sendSticker(entryId: Int64, in environment: AppEnvironment) {
        guard let database = environment.database else { return }
        // ⚠️ StickerBubbleModel 没实现 Equatable，不能 `== nil`。
        // 它 init? 失败即返回 nil，故用 let 绑定判断存在性。
        guard let _ = StickerBubbleModel(entryId: entryId, database: database) else {
            lastError = "表情不存在或已被删除"
            return
        }
        // 累加用户使用计数（对齐 Android recordUsage 的 USER 来源）
        try? database.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE sticker_entries
                    SET userUsageCount = userUsageCount + 1, lastUsedAt = ?
                    WHERE id = ?
                    """,
                arguments: [Int64(Date().timeIntervalSince1970 * 1000), entryId])
        }

        let stickerText = MessageProtocol.stickerContent(entryId: entryId)
        messages.append(Message(role: .user, text: stickerText, isSticker: true))
        // 用户发的表情同样要落库（第 204 轮）—— 否则重启后自己发的那张也消失。
        if let storedId = persistProtocolMessage(
            text: stickerText, isFromUser: true, environment: environment
        ) {
            messages[messages.count - 1].storedId = storedId
        }
        lastError = nil
    }

    /// 把一条**协议文本消息**（表情的 `[<id>]`）落库。
    ///
    /// ## 为什么与用户文本消息共用一个 insert
    /// 表情在全仓的约定就是"普通 TEXT 消息，正文 `[id]`"
    /// （`AiResponseFinalizer.kt:448-449`），所以它落库时 `type` 也是 `"text"`，
    /// 重载时由 `stickerId(fromContent:)` 反推回 `isSticker`。
    ///
    /// ## `searchContent` 留空
    /// `[12]` 进 FTS 索引只会变成搜索噪声（用户搜不到任何有意义的东西），
    /// Android 的贴纸消息同样没有可搜内容。这与"用户文本消息
    /// searchContent = 正文"的参数不同，是**有意**的。
    @discardableResult
    private func persistProtocolMessage(text: String, isFromUser: Bool,
                                        environment: AppEnvironment) -> Int64? {
        guard let repo = messageRepository(for: environment) else { return nil }
        do {
            let storedId = try repo.insert(
                conversationId: companionId ?? 0,
                conversationType: conversationType,
                isFromUser: isFromUser,
                senderId: Self.storedSenderId(conversationType: conversationType,
                                              personaId: personaId,
                                              isFromUser: isFromUser),
                type: Self.textType,
                content: text,
                searchContent: ""
            )
            return storedId
        } catch {
            // 落库失败不阻断渲染：表情已经在屏幕上了，
            // 重启后少这一条比"这条挡住下一个表情"好（与图片落库同一条取舍）。
            log.error("表情落库失败：\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// 发一条**语音消息**（音频本身，不触发模型回合）。
    ///
    /// ## 为什么它不触发回合
    ///
    /// 引擎**没有 ASR** —— 它听不见音频。所以「发一条语音」如果硬触发一回合，
    /// 模型收到的是一条**它听不到的消息**，只会给出驴唇不对马嘴的回应，
    /// 而用户明明只是发了段语音（那本身是一次完整的表达）。
    ///
    /// 与群聊里的语音消息同一口径（`GroupChatView.sendAudio`）：
    /// 语音是**表达**，不是**提问**。
    ///
    /// ## 落库
    ///
    /// 正文留空（音频在 `linkString` 里），`type` 记 `AUDIO` ——
    /// 与群聊、图片路径逐字一致，读取端按 `type` 认出「这是语音」。
    func sendVoiceMessage(from url: URL, in environment: AppEnvironment) {
        guard let repo = messageRepository(for: environment) else {
            lastError = "消息库未就绪"
            return
        }
        guard let attachment = MessageAttachment.fromAudioURL(url) else {
            lastError = "这段录音读不出来"
            return
        }
        guard let saved = AttachmentStore.save(attachment) else {
            lastError = "语音保存失败，请重试"
            return
        }
        let duration = Self.mediaDuration(from: saved.url)
        messages.append(Message(
            role: .user,
            text: "",
            // ⚠️ 参数顺序必须与 `Message` 的属性声明顺序一致
            // （`imageData` → `timestamp` → `audioURL` → `audioDuration`
            //   → `videoURL` → `videoDuration`）。
            timestamp: Date(),
            audioURL: saved.url,
            audioDuration: duration
        ))
        do {
            let storedId = try repo.insert(
                conversationId: companionId ?? 0,
                conversationType: conversationType,
                isFromUser: true,
                senderId: 0,
                type: MessageProtocol.audioType,
                content: "",
                // 与图片一致：空正文不进 FTS —— 搜不到任何有意义的东西。
                searchContent: "",
                attachmentFileName: saved.fileName
            )
            messages[messages.count - 1].storedId = storedId
            lastError = nil
        } catch {
            // 落库失败不阻断渲染：音频已经在屏幕上了，
            // 重启后少这一条比"这条挡住下一条"好（与图片落库同一条取舍）。
            lastError = "语音已发出，但没能保存到历史里"
        }
    }

    /// 取消当前回合（Rust 侧的 `turn_cancel` 标志会让重试循环中断）。
    func cancel(in environment: AppEnvironment) {
        environment.runtime?.cancelCurrentTurn()
    }

    // MARK: - 内部

    /// 提交本回合的助手正文与思考过程（**一回合只调一次**）。
    ///
    /// ## 为什么从 `complete(fullText:finishReason:)` 改成这样（第 205 轮）
    /// 旧版把提交挂在 StreamSink 的 `.done` 上，而 **`.done` 是每轮一次的**
    /// （见 `consumer` 里的说明）—— 多轮工具回合因此只有第一轮的正文被留下。
    ///
    /// ## 正文取哪一个
    /// 1. **流式累计**（`streamingText`）优先：那是用户**已经逐字看到**的内容，
    ///    多轮里每一轮的增量都在里面。落库与所见一致，不会再出现
    ///    "屏幕上有一句、切窗回来少一截"。
    /// 2. 累计为空（例如 Anthropic 降级路径只回调一次 `on_done` 而没走增量）→
    ///    用 `result.finalText`（引擎给的回合最终文本）。
    /// 3. 仍为空 → 用最后一轮 `.done` 带回来的文本。
    ///
    /// ## 正文为空但**有思考过程**时不再丢弃
    /// Rust 对"思考型模型把 max_tokens 花在推理上"的情形会明确报 error
    /// （agent.rs:1516-1531 的 `finish_reason=length` 分支）。此前这里因为
    /// `text.isEmpty` 早退，而 `reasoningText` **已经在早退之前被清空** ——
    /// 用户看到的是"想了一下，然后什么都没了"，且重启后也查不到。
    /// 现在即便没有正文，也把思考过程落一行、留一条消息（渲染层不画空气泡）。
    private func commitTurn(result: AgentTurnResult, turnId: String,
                            environment: AppEnvironment) {
        let streamed = streamingText
        var text: String
        if !streamed.isEmpty {
            text = streamed
        } else if !result.finalText.isEmpty {
            text = result.finalText
        } else {
            text = lastRoundFullText
        }
        // 去掉轮次分隔（以及模型输出）留下的**尾部**空行 —— 只动尾部，
        // 不碰正文内部的换行（模型自己排的段落要保留）。
        while text.hasSuffix("\n") { text.removeLast() }
        let reasoning = reasoningText.trimmingCharacters(in: .whitespacesAndNewlines)

        streamingText = ""
        reasoningText = ""

        guard !assistantCommittedThisTurn else { return }
        guard !text.isEmpty || !reasoning.isEmpty else {
            // 空回合：**把结束原因写进日志**。
            // 否则"发了消息什么反应都没有"在日志里是一片空白，
            // 而 `finish_reason=length` 与"模型真的返回空"要修的地方完全不同。
            // ⚠️ guard 的 else 是闭包上下文，属性访问必须显式 `self.`。
            self.log.error("回合无任何可见输出：finish=\(self.lastRoundFinishReason, privacy: .public) rounds=\(result.roundsUsed) err=\(result.error ?? "无", privacy: .public)")
            return
        }
        assistantCommittedThisTurn = true

        messages.append(Message(role: .assistant, text: text,
                                reasoning: reasoning.isEmpty ? nil : reasoning,
                                turnId: turnId))

        // ⚠️ 第 166 轮：AI 回复落库。`searchContent` 与 `content` 同值 ——
        // Android 侧图片消息在这里存画面描述（ImageGenTrigger.kt:381），
        // 文本消息两者一致（MessageSearchTokenizer 会再切词）。
        // 落库失败不阻断对话（同上）。
        if let repo = messageRepository(for: environment) {
            // 一轮一个 turnId：**正文行与 REASONING 行共用它配对**，
            // 也是"本轮收据"的查找键（`prompt_audit.sessionId`）。
            // 不用"插入顺序/时间戳"配对 —— 两行时间戳会完全相同，
            // 顺序取决于 `history()` 的 ORDER BY，那太脆。
            do {
                // ⚠️ 正文为空（思考型模型把预算花在推理上、finish_reason=length）
                // **也要写这一行**：REASONING 行靠 `turnId` 与正文行配对
                // （`loadHistory` 的 pairing），没有正文行的话那一行会被
                // "行序兜底"挂到**下一轮**的助手消息上 —— 思考过程就跑错轮了。
                // 渲染层对"正文为空但有思考过程"的消息不画气泡（见 ChatView）。
                let storedId = try repo.insert(
                    conversationId: companionId ?? 0,
                    conversationType: conversationType,
                    isFromUser: false,
                    senderId: Self.storedSenderId(conversationType: conversationType,
                                                  personaId: personaId,
                                                  isFromUser: false),
                    type: Self.textType,
                    content: text,
                    searchContent: text,
                    turnId: turnId
                )
                // ⚠️ 必须回填：刚生成的助手消息此前没有 `storedId`，
                // 于是「删除这一条」和「重新生成」都对最新回复**点不动**
                // （删除需要 storedId，拿不到就直接 return false）。
                if let index = messages.lastIndex(where: {
                    $0.turnId == turnId && $0.role != .user
                }) {
                    messages[index].storedId = storedId
                }

                // ⚠️ 第 202 轮：思考过程**必须落库**。
                //
                // 此前它只挂在内存里的 `Message.reasoning` 上 ——
                // 真机症状：能展开看到完整推理，但**一切窗再回来就没了**。
                //
                // Android 规格 §5 写得很明确：`REASONING` 是「与助手 turn 关联、
                // **含 duration**」的正式消息，**只有负 ID 那条是临时流态**
                // —— 也就是说它本来就该持久保留。而 `messages` 表
                // 恰好有 `type` / `turnId` / `durationMs` 三列，结构上早就支持。
                //
                // 它**不进上下文/摘要/未读**：`historyForRequest()` 只取 `text`，
                // 这里只是多存一行供回看。
                if !reasoning.isEmpty {
                    _ = try repo.insert(
                        conversationId: companionId ?? 0,
                        conversationType: conversationType,
                        isFromUser: false,
                        senderId: Self.storedSenderId(conversationType: conversationType,
                                                      personaId: personaId,
                                                      isFromUser: false),
                        type: Self.reasoningType,
                        content: reasoning,
                        searchContent: "",
                        turnId: turnId,
                        durationMs: lastTurnDurationMs
                    )
                }
            } catch {
                log.error("AI 回复落库失败：\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// 落库用的 REASONING 类型标记。
    ///
    /// 小写：与既有的 `"text"` / `"image"` 一致（iOS 侧存 MessageType 序列名），
    /// 而 `loadHistory` 会按它把这一行排除出「可见消息」。
    /// 思考过程消息的类型串（写库用）。
    ///
    /// ## ⚠️ 必须与 Android **存进 Room 的值**一致：大写枚举名
    /// Android 的 `MessageType` 有两套写法，别混：
    /// - `@SerialName("reasoning")` —— 那是 **kotlinx.serialization**（备份 JSON）用的，小写；
    /// - `AppDatabase.Converters.fromMessageType(value) = value.name` —— 那才是
    ///   **Room 落库**的值，即枚举名 **`"REASONING"`（大写）**；
    ///   而它的读取端 `toMessageType` 会先 `value.trim().uppercase()` 再匹配（容错）。
    ///
    /// ## 这条常量曾经写错过（第 223 轮，用户可见 bug）
    /// 它原先写的是 **小写 `"reasoning"`** —— 于是 iOS 自己写进去的行，
    /// 被自己那些 `NOT IN ('REASONING', ...)` 的 SQL **排不掉**：
    /// 会话列表把**思考过程当成"最后一条消息"显示**（用户看到一句英文分析，
    /// 于是反馈"回复为什么是英文"），未读数也被思考过程撑大。
    ///
    /// 修法两条一起：
    /// 1. 写入改成大写（与 Room 一致）；
    /// 2. **过滤改成大小写不敏感**（`UPPER(type) NOT IN ...`）——
    ///    既兼容已经写成小写的老行，也与 Android 读取端的 `uppercase()` 容错同一条思路。
    static let reasoningType = "REASONING"

    /// 普通文本消息的类型串。
    ///
    /// ⚠️ 与 `reasoningType` **同一条契约**：Android Room 的 `MessageType` 转换器是
    /// `fromMessageType(value) = value.name`，所以库里存的是**大写枚举名** `"TEXT"`；
    /// `@SerialName("text")` 那套小写只用于**备份 JSON**。
    /// iOS 原先写小写 —— 症状与第 223 轮那个 bug 同类（自己写的行自己认不出），
    /// 只是文本消息恰好没人按类型过滤，所以一直没暴露。
    static let textType = "TEXT"

    /// 图片消息的类型串（同 `textType` 的契约）。
    ///
    /// 真值在 `MessageProtocol.imageType`：群聊的形态判定是 nonisolated 纯函数，
    /// 读不到 `@MainActor` 的这个类型。两边各写一个 `"IMAGE"` 迟早分叉，
    /// 所以这里只留一个转发。
    static let imageType = MessageProtocol.imageType

    /// 语音消息（第 253 轮）。与 Android 的 `type=AUDIO` 对应。
    static let audioType = MessageProtocol.audioType

    /// 视频消息（用户发视频）。与 Android 的 `type=VIDEO` 对应 ——
    /// Android 规格：VIDEO 当前只落**用户发的**视频，附件路径存 `linkString`，
    /// 点按走播放器，不自动触发 AI 理解。iOS 侧行为对齐：视频不进
    /// `ImageInput`，模型看到的只是用户配的那句话（可以没有）。
    static let videoType = "VIDEO"

    /// 正文形如 `[123]`（纯数字）时返回 id，否则 nil。
    ///
    /// 只在**重载**路径用：库里没有 `isSticker` 列，而正文 `[<id>]`
    /// 是全仓统一约定（Android 的 Sticker 同样是 TEXT 投影，靠正文判定）。
    /// 这不与 live 路径「不要靠文本反推」的告诫冲突 ——
    /// 那条说的是建模时有条件就该带显式字段；重载路径没有别的持久信号。
    ///
    /// 解析规则本身在 `MessageProtocol`：群聊渲染要用同一条，
    /// 各写一份迟早出现「同一条消息在单聊是表情、在群里是文字」。
    private static func stickerId(fromContent content: String) -> Int64? {
        MessageProtocol.stickerEntryId(from: content)
    }

    /// 本轮开始时刻 —— 用于 REASONING 行的 `durationMs`。
    /// Android 规格 §5：REASONING「与助手 turn 关联，**含 duration**」。
    private var turnStartedAt = Date()

    /// 本轮已耗时（毫秒）。
    private var lastTurnDurationMs: Int {
        max(0, Int(Date().timeIntervalSince(turnStartedAt) * 1000))
    }

    /// 构造消息 repository（第 166 轮）。
    ///
    /// 没有数据库时返回 nil —— 调用方据此跳过错库。
    private func messageRepository(for environment: AppEnvironment) -> MessageRepository? {
        guard let database = environment.database else { return nil }
        return MessageRepository(database: database)
    }

    /// 装载该会话的历史消息（第 166 轮）。
    ///
    /// ⚠️ **不覆盖已有消息**。若上层已灌入消息，这里只补数据库里更早的部分。
    ///
    /// ## 去重是近似的（如实记录）
    /// `Message` 没有 dbId 字段，只能用「role + text + 类型」近似判重。
    /// 精确去重需要给 `Message` 加 `messageId` —— 那会动所有构造点，
    /// 不是一行能完事，属下轮。
    /// 从内存展示列表移除一条消息（库删除后调用）。
    ///
    /// ## 为什么需要它
    /// `loadHistory` 只把"库里、内存没有"的行**补到头部**，从不清空内存 ——
    /// 删库后消息仍留在 `messages` 里，既继续显示，也会被
    /// `historyForRequest`（读内存）送进下一轮请求。
    @discardableResult
    func removeMessage(_ message: Message) -> Bool {
        messages.removeAll { $0.id == message.id }
        return true
    }

    /// 追加一条**只在内存里**的用户消息：不落库、不显示给用户。
    ///
    /// 用途：主动留言的触发语。`AgentTurnRequest` 没有独立的 `query` 字段 ——
    /// 本轮"说了什么"只能靠 `history_json` 的最后一条 user 消息承载。
    /// 而主动留言的触发语按设计要求不落库（否则重启后多一条用户气泡）、
    /// 也不显示。把它塞进内存历史，模型才会知道"现在该主动说句话"。
    func appendTransientUserMessage(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        messages.append(Message(role: .user, text: trimmed))
    }

    func loadHistory(from environment: AppEnvironment, limit: Int = 100) {
        guard let repo = messageRepository(for: environment) else { return }
        loadHistory(from: repo, limit: limit)
    }

    /// 从仓储装载历史（不依赖 `AppEnvironment`，便于群聊/主动留言/测试直接复用）。
    func loadHistory(from repo: MessageRepository, limit: Int = 100) {
        guard let companionId else { return }     // 未绑定伴侣无从查
        guard let rows = try? repo.history(
            conversationId: companionId, type: conversationType, limit: limit) else { return }
        // 读库成功（哪怕为空）就算装载过：避免"空库 = 没装载"而被反复查询。
        hasLoadedHistory = true
        guard !rows.isEmpty else { return }

        // ⚠️ 去重必须优先按**库行 id**。
        // 旧实现按内容哈希，而图片消息的内存键是 `imageData.count`、
        // 库行键写死 -1 —— 两者永远不同，于是每次 `loadHistory`
        // 都会把最近 100 条里的图片重新插到数组头部（重复气泡 + 重复送模型）。
        var seenStoredIds = Set<Int64>()
        var seenUnstored = Set<String>()
        for m in messages {
            if let sid = m.storedId {
                seenStoredIds.insert(sid)
            } else {
                seenUnstored.insert("\(m.role.rawValue)|\(m.text)|\(m.isSticker)|\(m.imageData?.count ?? -1)")
            }
        }

        // ⚠️ 第 202 轮：先把 REASONING 行按 turnId 收起来。
        //
        // 它们是**正式消息**（Android 规格 §5：与助手 turn 关联、含 duration，
        // 只有负 ID 那条是临时流态），但**不是可见气泡** ——
        // 必须挂到同 turn 的助手消息上，而**不能**作为普通消息渲染。
        // 漏掉这一步的后果：思考过程会以一条文字气泡出现在对话里，比丢更糟。
        //
        // 用 turnId 配对而不是行顺序：两行时间戳完全相同，
        // 顺序取决于 `history()` 的 ORDER BY，太脆。
        var reasoningByTurn: [String: String] = [:]
        for r in rows where r.type.uppercased() == Self.reasoningType {
            guard let turnId = r.turnId, !turnId.isEmpty else { continue }
            reasoningByTurn[turnId] = r.content
        }

        // 兜底：turnId 没落上（旧行、或写入路径漏了）时，按**行顺序**配对 ——
        // REASONING 行紧邻它所属的助手行。两者都试，尽量不让思考过程丢。
        var reasoningByRowIndex: [Int: String] = [:]
        var pendingReasoning: String?
        for (index, r) in rows.enumerated() {
            if r.type.uppercased() == Self.reasoningType {
                pendingReasoning = r.content.isEmpty ? nil : r.content
                continue
            }
            if r.isFromUser {
                // 用户消息是轮次边界：跨轮的思考过程不该挂到下一轮
                pendingReasoning = nil
                continue
            }
            if let pending = pendingReasoning {
                reasoningByRowIndex[index] = pending
                pendingReasoning = nil
            }
        }

        var loaded: [Message] = []
        for (index, r) in rows.enumerated() {
            // REASONING 行不进可见消息（它已按 turnId / 行序收进上面两张表）
            if r.type.uppercased() == Self.reasoningType { continue }

            // ⚠️ 第 204 轮：键里的 `isSticker` 必须**按正文约定算**，不能写死 false。
            // 内存里的表情消息 `isSticker == true`，而库行反推出来的也是 true ——
            // 写死 false 会让同一条消息在两边的键不同，重载时就**重复插入一条**。
            if seenStoredIds.contains(r.messageId) { continue }
            let key = "\(r.isFromUser ? "user" : "assistant")|\(r.content)"
                + "|\(Self.stickerId(fromContent: r.content) != nil)|-1"
            if seenUnstored.contains(key) { continue }

            // 数据库存的是毫秒时间戳；转成 Date 供聊天页插入时间分隔线。
            let stamp = Date(timeIntervalSince1970: TimeInterval(r.timestamp) / 1000)

            // ⚠️ 第 167 轮：图片消息从 linkString 读文件回来。
            // 上一版读到 "[图片]" 就只是个文本占位 —— 重启后图没了。
            // ⚠️ linkString 存的是**文件名**（saveAttachment 落库路径），
            // 必须拼回 attachments 目录；更早的生图路径回填的是绝对路径 ——
            // 两种历史形态都由 `attachmentURL(forLink:)` 接住。
            // 读不到文件时退回文本（消息仍可见），与 Android
            // "资源缺失时显示描述"的处理一致。
            if r.type.uppercased() == Self.imageType,
               let linkString = r.linkString, !linkString.isEmpty {
                let link = Self.attachmentURL(forLink: linkString)
                if let data = FileManager.default.contents(atPath: link.path) {
                    loaded.append(Message(role: r.isFromUser ? .user : .assistant,
                                          text: r.content, isSticker: false,
                                          imageData: data,
                                          imagePrompt: r.searchContent,
                                          timestamp: stamp,
                                          turnId: r.turnId,
                                          storedId: r.messageId))
                    continue
                }
            }

            // 语音消息（第 254 轮）：与视频同理，从 linkString 读回文件 URL。
            // ⚠️ 之前漏了 AUDIO —— 录音刚发完能在内存里播，但重启后
            // `audioURL` 丢失，气泡退化成一个空的紫色小方块（A11 复测暴露）。
            // 读不到文件时退回文本，消息本身不丢。
            if r.type.uppercased() == Self.audioType,
               let linkString = r.linkString, !linkString.isEmpty {
                let link = Self.attachmentURL(forLink: linkString)
                if FileManager.default.fileExists(atPath: link.path) {
                    loaded.append(Message(role: r.isFromUser ? .user : .assistant,
                                          text: r.content,
                                          timestamp: stamp,
                                          audioURL: link,
                                          audioDuration: Self.mediaDuration(from: link),
                                          turnId: r.turnId,
                                          storedId: r.messageId))
                    continue
                }
            }

            // 视频消息（发视频）同样从 linkString 读回文件。
            // 读不到（文件被清 / iCloud 未回）时退回文本，消息不凭空消失。
            if r.type.uppercased() == Self.videoType,
               let linkString = r.linkString, !linkString.isEmpty {
                let link = Self.attachmentURL(forLink: linkString)
                if FileManager.default.fileExists(atPath: link.path) {
                    loaded.append(Message(role: r.isFromUser ? .user : .assistant,
                                          text: r.content,
                                          timestamp: stamp,
                                          videoURL: link,
                                          videoDuration: Self.mediaDuration(from: link),
                                          turnId: r.turnId,
                                          storedId: r.messageId))
                    continue
                }
            }
            let stickerId = Self.stickerId(fromContent: r.content)
            loaded.append(Message(role: r.isFromUser ? .user : .assistant,
                                  text: r.content,
                                  isSticker: stickerId != nil,
                                  timestamp: stamp,
                                  reasoning: r.turnId.flatMap { reasoningByTurn[$0] } ?? reasoningByRowIndex[index],
                                  // turnId 也带上：重启后「本轮收据」靠它回查 `prompt_audit`
                                  turnId: r.turnId,
                                  // 库行 id：删除该条时的依据（第 221 轮）
                                  storedId: r.messageId))
        }
        guard !loaded.isEmpty else { return }
        messages.insert(contentsOf: loaded, at: 0)
    }

    /// 把生图结果落盘 + 落库（第 167 轮）。
    ///
    /// ## 顺序很关键
    /// 先写库拿到 `messageId`，再用它命名文件 —— 这样
    /// `linkString`（Android 侧的绝对路径）与文件名永远对得上，
    /// 不会出现"库里有 messageId 27、磁盘上却是 gen_28.png"。
    ///
    /// ## Kotlin 对应
    /// `ImageGenTrigger.kt:370-381` 的 `ChatMessage` 构造：
    /// `content = "[图片]"`（系统保留标签）、`type = IMAGE`、
    /// `linkString = image.filePath`、`searchContent = prompt`。
    /// iOS 侧 type 用字符串 "image"（MessageType 序列名）。
    @discardableResult
    private func persistImage(data: Data, prompt: String, repo: MessageRepository) -> Int64? {
        do {
            let messageId = try repo.insert(
                conversationId: companionId ?? 0,
                conversationType: conversationType,
                isFromUser: false,
                senderId: Self.storedSenderId(conversationType: conversationType,
                                              personaId: personaId,
                                              isFromUser: false),
                type: Self.imageType,
                content: "[图片]",
                searchContent: prompt
            )
            let url = try AppPaths.generatedImageURL(messageId: messageId)
            try data.write(to: url, options: .atomic)
            // 把路径回填进 linkString（Kotlin 的附件就是它，无独立附件表）。
            try repo.updateLinkString(messageId: messageId, linkString: url.path)
            return messageId
        } catch {
            // 落盘/落库失败只进日志：图已在屏幕上显示，
            // 用户此刻的体验不受影响；重启后少这一条是可接受的损失。
            log.error("生图落库失败：\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// 组装发给 Rust 的历史。
    ///
    /// 说明 `systemPrompt` 传 nil：system prompt 完全由 Rust 侧编排器组装
    /// （`AgentRuntime` 持有 `PromptOrchestrator`）。若将来要由宿主提供，
    /// 应走 `AgentTurnRequest.systemPrompt`，**不要**塞进历史 ——
    /// 历史里的 system 消息会被 Rust 的人设替换逻辑处理，语义不同。
    ///
    /// ## ⚠️ 必须经过 `DialogueHistoryPolicy.sanitizeForModel`
    /// Rust 的注释明确说 `history_json` 是「Kotlin 侧 AiDialogueHistoryPolicy 产物」
    /// （`agent.rs:1059`、`native_gateway.rs:12`）——**模型看到的是清洗过的历史**。
    /// 不清洗的后果：把 toast / API 错误提示 / 空消息也喂给模型，
    /// 且相邻同角色消息不合并（协议上通常是 user/assistant 交替，
    /// 连续两条同角色可能被上游拒绝或行为异常）。
    /// 消息喂给模型时的正文（第 168 轮）。
    ///
    /// ## Kotlin 对应
    /// `ChatMessage.contentForModel()`（ChatTypeConverters.kt:37-43）：
    /// type == IMAGE **且** searchContent 非空时，给 content 附加一段
    /// 「系统注记」。content 本身不变 —— 渲染层仍按 "[图片]" 标签渲染气泡。
    ///
    /// ⚠️ **措辞逐字对齐，别顺手"优化"**。
    /// Kotlin 的注释（ChatTypeConverters.kt:33-35）记着一个真实事故：
    /// 早期版本写成 `[图片]（画面：xxx）`，模型会把这段**原样抄进回复**，
    /// 导致画面描述泄漏成独立文本气泡（BUG-1 的根因诱导源）。
    /// 现在的写法用「系统注记 + 显式禁止模仿」，让模型没有可照抄的模板。
    ///
    /// 没有它，用户追问「再生成一张」时模型看不到上一张画的是什么 ——
    /// Kotlin 的测试 `图片消息送给模型时附带画面描述`（Test:438-459）正是锁这条。
    ///
    /// 写成 `nonisolated static` 有两个原因：
    /// 1. 便于单测（否则被 private 挡住，测试只能间接验证）；
    /// 2. ⚠️ ChatSession 是 `@MainActor`（ObservableObject），
    ///    static 方法默认继承 main-actor 隔离 —— 同步的 XCTest
    ///    是非隔离上下文，直接调会编译不过
    ///    （CI 2ceaabc 报 9 处 "call to main actor-isolated static method
    ///     'contentForModel' in a synchronous nonisolated context"）。
    ///    本方法是纯字符串变换，不碰任何隔离状态，故可安全 nonisolated。
    nonisolated static func contentForModel(_ message: Message) -> String {
        guard message.imageData != nil,
              let prompt = message.imagePrompt,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return message.text
        }
        return "\(message.text)（系统注记：该图画面描述为 \(prompt)；"
            + "此注记仅用于你理解图片内容，禁止在回复中输出任何「画面：」或括号包裹的画面描述）"
    }

    /// 送入模型的历史（本机**真截断**）。
    ///
    /// ## 这是「历史条数上限」这个选项的落点
    /// `ContextSettings.historyLimit` 是宿主侧唯一能真控制"送多少上下文"的旋钮 ——
    /// 引擎收到的是宿主给的 `history_json`，它不会再砍一遍。
    ///
    /// - Returns: 截断后的历史 + **被丢掉多少条**（收据里要如实写出来，
    ///   否则用户看到"上下文里没有那句话"却找不到原因）。
    func historyForRequest(limit: Int) -> (history: [AgentHistoryMessage], dropped: Int) {
        let raw = messages.map { message in
            // ⚠️ 第 168 轮：图片消息走 contentForModel 附加系统注记。
            let text = Self.contentForModel(message)
            switch message.role {
            case .user: return AgentHistoryMessage.user(text)
            case .assistant: return AgentHistoryMessage.assistant(text)
            case .system: return AgentHistoryMessage.system(text, preserve: true)
            case .tool: return AgentHistoryMessage.tool(text, toolCallId: "")
            }
        }
        let sanitized = DialogueHistoryPolicy.sanitizeForModel(raw)
        return Self.truncateHistory(sanitized, limit: limit)
    }

    /// 截断逻辑本身（`nonisolated static` = 可单测的纯函数）。
    ///
    /// ⚠️ 留**最近的** limit 条（`suffix`）而不是最早的那些 ——
    /// "最近 100 条"这个语义如果方向搞反，模型会拿到最旧的对话、
    /// 丢掉刚说的话，而那在界面上看起来只是"它变笨了"。
    nonisolated static func truncateHistory(_ history: [AgentHistoryMessage],
                                            limit: Int) -> (history: [AgentHistoryMessage], dropped: Int) {
        let capped = limit > 0 && history.count > limit
            ? Array(history.suffix(limit))
            : history
        return (capped, max(0, history.count - capped.count))
    }
}
