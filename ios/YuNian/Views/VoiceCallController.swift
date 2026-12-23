import Foundation
import Combine
import os

/// 语音通话的纯文本切句（第 290 轮，BACKLOG B4；可单测）。
///
/// 流式回复是一段一段来的：只有遇到**句末标点**才把这一句交给 TTS，
/// 半句先留着 —— 否则会把「今天天气真」先念出来，再念「不错。」。
enum VoiceCallSpeech {

    /// 把一段文本按句切完。
    ///
    /// - Returns: `sentences`：完整句子（已去首尾空白，保留标点）；
    ///   `consumed`：从文本开头算起、已被切走的字符数（用于推进流式偏移）。
    ///   没有句末标点的尾巴不计入 `consumed`。
    nonisolated static func splitSentences(_ text: String) -> (sentences: [String], consumed: Int) {
        var sentences: [String] = []
        var start = text.startIndex
        var i = text.startIndex
        let terminators: Set<Character> = ["。", "！", "？", "!", "?", "；", ";", "\n"]
        let closers: Set<Character> = ["”", "’", "」", "』", "）", ")", "》", "】", "…", "\""]

        while i < text.endIndex {
            let ch = text[i]
            var boundary = terminators.contains(ch)
            if ch == "." {
                // 英文句点只在后面是空白/结尾时才算句末（避免拆开 1.0、example.com）。
                let next = text.index(after: i)
                boundary = next == text.endIndex || text[next].isWhitespace
            }
            if boundary {
                var end = text.index(after: i)
                // 句末的后引号 / 右括号跟着这一句走，不要单独成句。
                while end < text.endIndex, closers.contains(text[end]) {
                    end = text.index(after: end)
                }
                let raw = text[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty { sentences.append(raw) }
                start = end
                i = end
            } else {
                i = text.index(after: i)
            }
        }
        return (sentences, text.distance(from: text.startIndex, to: start))
    }

    /// 从 `offset`（字符数）之后截取剩余文本；越界时钳到合法范围。
    nonisolated static func remaining(after offset: Int, of text: String) -> String {
        let safe = max(0, min(offset, text.count))
        let start = text.index(text.startIndex, offsetBy: safe)
        return String(text[start...])
    }
}

/// 语音通话控制器（第 290 轮，BACKLOG B4）。
///
/// ## 两阶段都在这里
/// - **阶段 1（对讲机式）**：点一下说 → 转写 → 松手发送 → 整段回复朗读 → 回到待命。
/// - **阶段 2（流式按句朗读 + 打断）**：监听 `ChatSession.streamingText`，按句切分、
///   逐句合成播放（首句提前出声）；点麦克风立刻停播并进入听写（打断）。
///
/// ## 为什么不碰引擎
/// `ChatSession` 已经通过 `AgentStreamSink` 把文字增量发布到 `streamingText`；
/// 切句、合成、排队、打断全部在 iOS 侧完成（与 `ENGINE-ANALYSIS.md` 的建议一致）。
///
/// ## 与聊天页共用同一个会话
/// 会话取自 `environment.chatSession(for:)`，就是聊天页那一份 ——
/// 通话里说的话会出现在聊天气泡里，反之亦然；不会多出第二个 StreamSink 订阅者。
/// 聊天页的「自动朗读」在通话期间由 `ChatViewModel.setVoiceCallActive` 压住，
/// 否则同一句回复会被读两遍。
@MainActor
final class VoiceCallController: ObservableObject {

    enum Phase: Equatable {
        case idle
        case listening
        case thinking
        case speaking
    }

    @Published private(set) var phase: Phase = .idle
    /// 正在听的实时转写（来自 `SpeechTranscriber.transcript`）。
    @Published private(set) var liveTranscript: String = ""
    /// 最近一条回复的预览（流式时是增量文本）。
    @Published private(set) var replyPreview: String = ""
    /// 一行提示（失败原因 / 语音线路未配置等）。
    @Published private(set) var statusText: String?
    @Published private(set) var companionName: String = "语音通话"

    let companionId: Int64
    let transcriber = SpeechTranscriber()

    private let environment: AppEnvironment
    private let session: ChatSession
    private let speaker = TtsSpeaker()
    private let log = Logger(subsystem: "com.yunian.ai", category: "chat.voicecall")

    private var cancellables = Set<AnyCancellable>()
    private var ttsQueue: [String] = []
    private var ttsBusy = false
    private var ttsTask: Task<Void, Never>?
    /// 流式文本里已经交给 TTS 的字符数（按 Character 计）。
    private var spokenOffset = 0
    /// 本回合是否还在等助手回复（防止把历史消息当新回复念）。
    private var awaitingReply = false
    private var lastSpokenMessageId: UUID?
    /// 等待上一回合结束（被打断）后再发送的用户话语。
    private var pendingUtterance: String?
    private var discardCurrentTurn = false
    /// 手动 stop 时置位：避免把「用户点的结束」当成识别器自然收尾再触发一次发送。
    private var manualStop = false
    private var didStart = false

    init(companionId: Int64, environment: AppEnvironment) {
        self.companionId = companionId
        self.environment = environment
        let adopted = environment.chatSession(for: companionId)
        self.session = adopted.session
        self.companionName = (try? environment.companions?.fetch(id: companionId))?.name ?? "语音通话"
        self.lastSpokenMessageId = session.messages.last(where: {
            $0.role == .assistant && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })?.id
    }

    // MARK: - 生命周期

    func start() {
        guard !didStart else { return }
        didStart = true

        speaker.onFinish = { [weak self] _ in
            guard let self else { return }
            self.ttsBusy = false
            self.pumpTTS()
        }

        // 识别器：实时文本 + 自然收尾（静音后 SFSpeechRecognizer 会自己 final）。
        transcriber.$transcript
            .receive(on: RunLoop.main)
            .sink { [weak self] value in self?.liveTranscript = value }
            .store(in: &cancellables)

        transcriber.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self, self.phase == .listening, !self.manualStop else { return }
                switch state {
                case .idle:
                    if !self.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.finishListening()
                    }
                case let .unavailable(reason):
                    self.statusText = reason
                    self.phase = .idle
                default:
                    break
                }
            }
            .store(in: &cancellables)

        // 流式文字：按句切给 TTS（阶段 2）。
        session.$streamingText
            .receive(on: RunLoop.main)
            .sink { [weak self] text in
                guard let self else { return }
                if !text.isEmpty { self.replyPreview = text }
                self.handleStreaming(text)
            }
            .store(in: &cancellables)

        // 回合落地：补念流式没覆盖到的尾巴（非流式降级整段来这里）。
        session.$messages
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.flushLatestAssistantIfNeeded() }
            .store(in: &cancellables)

        session.$isRunning
            .receive(on: RunLoop.main)
            .sink { [weak self] running in
                guard let self else { return }
                if running {
                    if self.phase == .idle && self.awaitingReply { self.phase = .thinking }
                } else {
                    self.handleTurnFinished()
                }
            }
            .store(in: &cancellables)

        session.$lastError
            .receive(on: RunLoop.main)
            .sink { [weak self] error in
                guard let self, let error, !error.isEmpty else { return }
                self.statusText = "刚才没回上来：\(error)"
                if self.awaitingReply && !self.session.isRunning {
                    self.awaitingReply = false
                    self.settlePhase()
                }
            }
            .store(in: &cancellables)

        // 通话在聊天回合进行中打开：接上这一段（把已发布的状态当作本回合）。
        if session.isRunning {
            awaitingReply = true
            phase = .thinking
        }
    }

    /// 挂断 / 关闭页面：停录音、停播、停 TTS 队列；**不取消**正在生成的回合
    /// （让它留在聊天页后台跑完并落库，与聊天页离开时的约定一致）。
    func stop() {
        manualStop = true
        transcriber.cancel()
        manualStop = false
        ttsTask?.cancel()
        ttsTask = nil
        ttsQueue.removeAll()
        ttsBusy = false
        speaker.onFinish = nil
        speaker.stop()
        awaitingReply = false
        pendingUtterance = nil
        discardCurrentTurn = false
        cancellables.removeAll()
        phase = .idle
    }

    // MARK: - 用户操作

    /// 主按钮：待命 → 开始听；在听 → 说完发送；在说 → 打断并开始听；在想 → 无动作。
    func toggleTalk() {
        switch phase {
        case .idle:
            beginListening()
        case .listening:
            finishListening()
        case .speaking:
            stopPlayback()
            beginListening()
        case .thinking:
            break
        }
    }

    private func beginListening() {
        statusText = nil
        replyPreview = ""
        liveTranscript = ""
        manualStop = false
        phase = .listening
        Task { await transcriber.start() }
    }

    private func finishListening() {
        guard phase == .listening else { return }
        manualStop = true
        let text = transcriber.stop()
        manualStop = false
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        liveTranscript = trimmed
        guard !trimmed.isEmpty else {
            phase = .idle
            return
        }
        sendUtterance(trimmed)
    }

    private func sendUtterance(_ text: String) {
        // 上一回合还在跑（比如用户打断的是「生成中」）：先取消，等它收尾后再发。
        if session.isRunning {
            discardCurrentTurn = true
            awaitingReply = false
            pendingUtterance = text
            session.cancel(in: environment)
            phase = .thinking
            return
        }
        statusText = nil
        replyPreview = ""
        spokenOffset = 0
        awaitingReply = true
        phase = .thinking
        Task { [weak self] in
            guard let self else { return }
            await self.session.send(text, in: self.environment)
        }
    }

    private func stopPlayback() {
        ttsTask?.cancel()
        ttsTask = nil
        speaker.stop()
        ttsBusy = false
        ttsQueue.removeAll()
    }

    // MARK: - 流式按句朗读

    private func handleStreaming(_ text: String) {
        guard awaitingReply, !text.isEmpty else { return }
        if text.count < spokenOffset { spokenOffset = 0 }
        guard text.count > spokenOffset else { return }
        let pending = VoiceCallSpeech.remaining(after: spokenOffset, of: text)
        let split = VoiceCallSpeech.splitSentences(pending)
        guard split.consumed > 0 else { return }
        for sentence in split.sentences {
            enqueueSpeech(sentence)
        }
        spokenOffset += split.consumed
    }

    private func flushLatestAssistantIfNeeded() {
        guard awaitingReply, !discardCurrentTurn,
              let last = session.messages.last,
              last.role == .assistant,
              last.id != lastSpokenMessageId,
              !last.isSticker,
              last.imageData == nil,
              !last.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        lastSpokenMessageId = last.id
        let remaining = VoiceCallSpeech.remaining(after: spokenOffset, of: last.text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !remaining.isEmpty {
            enqueueSpeech(remaining)
        }
        spokenOffset = last.text.count
        awaitingReply = false
        settlePhase()
    }

    private func handleTurnFinished() {
        if discardCurrentTurn {
            discardCurrentTurn = false
            lastSpokenMessageId = session.messages.last(where: { $0.role == .assistant })?.id
            awaitingReply = false
        } else {
            flushLatestAssistantIfNeeded()
            if awaitingReply {
                awaitingReply = false
                if session.lastError == nil, statusText == nil {
                    statusText = "这次没有可以朗读的文字回复"
                }
            }
        }
        if let pending = pendingUtterance, !session.isRunning {
            pendingUtterance = nil
            sendUtterance(pending)
            return
        }
        settlePhase()
    }

    private func enqueueSpeech(_ raw: String) {
        guard let repo = environment.apiConfigs else { return }
        let settings = TtsSettings.load(from: repo)
        let cleaned = TtsClient.cleanText(raw, skipParentheses: settings.skipParentheses)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        ttsQueue.append(cleaned)
        pumpTTS()
    }

    private func pumpTTS() {
        guard !ttsBusy else { return }
        guard !ttsQueue.isEmpty else {
            settlePhase()
            return
        }
        let next = ttsQueue.removeFirst()
        guard let plan = makeTTSPlan(text: next) else {
            ttsQueue.removeAll()
            awaitingReply = false
            settlePhase()
            return
        }
        ttsBusy = true
        if phase != .speaking { phase = .speaking }
        ttsTask = Task { [weak self] in
            guard let self else { return }
            do {
                let audio = try await TtsClient().synthesize(plan)
                guard !Task.isCancelled else { return }
                try self.speaker.play(audio, format: plan.format)
                // 播放结束由 speaker.onFinish 回调继续下一句。
            } catch {
                guard !Task.isCancelled else { return }
                self.ttsBusy = false
                self.ttsQueue.removeAll()
                self.awaitingReply = false
                self.statusText = "朗读失败：\(TtsClient.describe(error))"
                self.settlePhase()
            }
        }
    }

    private func makeTTSPlan(text: String) -> TtsClient.Plan? {
        guard let repo = environment.apiConfigs else {
            statusText = "数据库未就绪"
            return nil
        }
        let settings = TtsSettings.load(from: repo)
        guard let route = (try? repo.resolve(purpose: .tts)) ?? nil else {
            statusText = "还没有可用的语音线路（我 → 用途线路 → 朗读）"
            return nil
        }
        let apiKey = environment.resolvedAPIKey(configId: route.configId)
        guard !apiKey.isEmpty else {
            statusText = "语音渠道缺少 API Key"
            return nil
        }
        // 与聊天页的「朗读」同一套音色解析（角色覆盖 > 全局）。
        let voice = VoiceProfileStore.effectiveVoice(
            companionId: companionId,
            global: settings.voice,
            repository: repo
        )
        return TtsClient.Plan(
            baseUrl: route.baseUrl,
            apiKey: apiKey,
            model: route.model,
            provider: route.provider,
            proto: settings.proto,
            voice: voice,
            format: settings.format,
            text: text,
            voiceDesign: settings.voiceDesign,
            voiceCloneSample: TtsVoiceSampleStore.load(
                fileName: settings.voiceCloneSampleFileName
            )
        )
    }

    private func settlePhase() {
        guard phase != .listening else { return }
        if ttsBusy || !ttsQueue.isEmpty {
            if phase != .speaking { phase = .speaking }
        } else if awaitingReply || session.isRunning {
            if phase != .thinking { phase = .thinking }
        } else {
            if phase != .idle { phase = .idle }
        }
    }
}
