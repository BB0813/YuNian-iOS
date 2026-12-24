import Foundation
import AVFoundation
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

    /// 常听（全双工）时是否把一段监听到的转写当作「用户开口了」。
    ///
    /// 纯判定便于单测：必须正在监听、处于思考/说话阶段、且有实际文字。
    /// 单字符也放行（用户可能只说「嗯」「等一下」）。
    nonisolated static func shouldBargeIn(isMonitoring: Bool, phase: VoiceCallController.Phase,
                                          transcript: String) -> Bool {
        guard isMonitoring else { return false }
        guard phase == .thinking || phase == .speaking else { return false }
        return !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// 语音通话控制器（第 290 轮；第 291 轮补全双工常听 / 回声消除 / 后台音频 / 系统中断）。
///
/// ## 三种说话方式
/// - **按键说话（手动）**：点一下说 → 再点一下说完发送 → 朗读，回到待命。
/// - **持续对话（默认，`isContinuous`）**：第一次开口之后，回复朗读完毕自动回到「在听」，
///   不用再点；通话期间音频会话保持 `.playAndRecord + .voiceChat`（后台也继续）。
/// - **全双工打断**：等回复 / 朗读期间麦克风**一直开着**（输入端启用语音处理做回声消除），
///   检测到用户开口（转写出现文字）立即停播并取消当前回合，直接进入听写。
///
/// ## 为什么不碰引擎
/// `ChatSession` 已经通过 `AgentStreamSink` 把文字增量发布到 `streamingText`；
/// 切句、合成、排队、打断、常听全部在 iOS 侧完成（与 `ENGINE-ANALYSIS.md` 的建议一致）。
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
    /// 最近一条回复的预览（流式时是增量文本）。
    @Published private(set) var replyPreview: String = ""
    /// 正在听的实时转写（来自 `SpeechTranscriber.transcript`）。
    @Published private(set) var liveTranscript: String = ""
    /// 一行提示（失败原因 / 语音线路未配置等）。
    @Published private(set) var statusText: String?
    @Published private(set) var companionName: String = "语音通话"
    /// 持续对话：回复读完后自动回到「在听」，不用每次点麦克风。
    @Published var isContinuous: Bool = true {
        didSet {
            if isContinuous && phase == .idle && didStart && !awaitingReply && !session.isRunning {
                beginListening()
            }
        }
    }

    let companionId: Int64
    let transcriber = SpeechTranscriber()

    private let environment: AppEnvironment
    private let session: ChatSession
    private let speaker = TtsSpeaker()
    private let log = Logger(subsystem: "com.yunian.ai", category: "chat.voicecall")

    // MARK: - 第 292 轮：通话体验（计时 / 静音 / 输出路由）

    /// 通话已进行秒数（页面打开开始计）。
    @Published private(set) var callDurationSeconds: Int = 0
    /// 静音：只停麦克风输入（`SpeechTranscriber.setMuted`），朗读照常。
    @Published var isMuted: Bool = false {
        didSet { transcriber.setMuted(isMuted) }
    }
    /// 扬声器开关：true = 扬声器（默认）；false = 听筒 / 系统默认路由。
    @Published private(set) var isSpeakerOn: Bool = true
    /// 当前输出路由名（「扬声器」/「听筒」/蓝牙设备名），来自 AVAudioSession。
    @Published private(set) var routeName: String = ""
    /// 本次通话是否打断过正在生成 / 朗读的回复（挂断时给聊天页一句「已打断」提示）。
    private(set) var didInterruptTurn = false

    private var timerTask: Task<Void, Never>?
    private var callStartedAt: Date?

    /// 把秒数格式化成 `mm:ss`（满 1 小时 `h:mm:ss`）。纯函数便于单测。
    nonisolated static func formatDuration(_ seconds: Int) -> String {
        let total = max(0, seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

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

    /// 等回复 / 朗读期间麦克风保持监听（全双工打断用）。
    private var isMonitoring = false
    /// 常听时识别器自然收尾（静音 / 时长上限）后的续听任务。
    private var monitorRestartTask: Task<Void, Never>?
    /// 通话音频会话是否已由本控制器配置（`.playAndRecord + .voiceChat`）。
    private var callAudioConfigured = false
    /// 被系统中断过（来电等），等 `.shouldResume` 再恢复。
    private var wasInterrupted = false
    /// 朗读失败 / 空回复之后不要自动续听一次（否则会把错误提示立刻清掉、还可能循环）。
    private var autoListenBlocked = false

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

        didInterruptTurn = false
        transcriber.setMuted(isMuted)
        configureCallAudio()
        callStartedAt = Date()
        startTimer()
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshRouteName() }
            .store(in: &cancellables)

        speaker.onFinish = { [weak self] _ in
            guard let self else { return }
            self.ttsBusy = false
            self.pumpTTS()
        }

        // 识别器：实时文本 + 自然收尾（静音后 SFSpeechRecognizer 会自己 final）。
        transcriber.$transcript
            .receive(on: RunLoop.main)
            .sink { [weak self] value in self?.handleTranscript(value) }
            .store(in: &cancellables)

        transcriber.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in self?.handleTranscriberState(state) }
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

        // 系统音频中断（来电 / 其他 App 占用）：停播停听并如实提示；结束后可恢复则续听。
        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in self?.handleInterruption(note) }
            .store(in: &cancellables)

        // 通话在聊天回合进行中打开：接上这一段（把已发布的状态当作本回合）。
        if session.isRunning {
            awaitingReply = true
            phase = .thinking
        }
    }

    /// 挂断 / 关闭页面：停录音、停播、停 TTS 队列、关闭通话音频会话；
    /// **不取消**正在生成的回合（让它留在聊天页后台跑完并落库，与聊天页离开时的约定一致）。
    func stop() {
        timerTask?.cancel()
        timerTask = nil
        if isMuted { isMuted = false } else { transcriber.setMuted(false) }
        isSpeakerOn = true
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
        isMonitoring = false
        monitorRestartTask?.cancel()
        monitorRestartTask = nil
        manualStop = true
        transcriber.cancel()
        manualStop = false
        ttsTask?.cancel()
        ttsTask = nil
        ttsQueue.removeAll()
        ttsBusy = false
        speaker.onFinish = nil
        speaker.stop()
        speaker.configuresSession = true
        awaitingReply = false
        pendingUtterance = nil
        discardCurrentTurn = false
        autoListenBlocked = false
        wasInterrupted = false
        cancellables.removeAll()
        phase = .idle
        if callAudioConfigured {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            callAudioConfigured = false
        }
    }

    /// 通话音频会话：`.playAndRecord + .voiceChat`（降噪/回声消除）+ 保持激活（配合 UIBackgroundModes audio）。
    private func configureCallAudio() {
        guard !callAudioConfigured else { return }
        applyCallAudioSession()
        speaker.configuresSession = false
        callAudioConfigured = true
        refreshRouteName()
    }

    /// 按当前 `isSpeakerOn` 设置音频会话（扬声器 / 听筒；蓝牙由系统优先路由）。
    private func applyCallAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            if isSpeakerOn {
                try session.setCategory(.playAndRecord, mode: .voiceChat,
                                        options: [.defaultToSpeaker, .allowBluetooth])
                try session.overrideOutputAudioPort(.speaker)
            } else {
                try session.setCategory(.playAndRecord, mode: .voiceChat,
                                        options: [.allowBluetooth])
                try session.overrideOutputAudioPort(.none)
            }
            try session.setActive(true)
        } catch {
            log.error("通话音频会话配置失败：\(error.localizedDescription, privacy: .public)")
            statusText = "无法启用通话音频：\(error.localizedDescription)"
        }
    }

    /// 切换扬声器 / 听筒（第 292 轮）。
    func toggleSpeaker() {
        isSpeakerOn.toggle()
        applyCallAudioSession()
        refreshRouteName()
    }

    private func refreshRouteName() {
        let name = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? ""
        if !name.isEmpty { routeName = name }
    }

    private func startTimer() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled, let started = self.callStartedAt else { return }
                let seconds = max(0, Int(Date().timeIntervalSince(started)))
                if seconds != self.callDurationSeconds { self.callDurationSeconds = seconds }
            }
        }
    }

    // MARK: - 识别器回调

    private func handleTranscript(_ value: String) {
        liveTranscript = value
        if VoiceCallSpeech.shouldBargeIn(isMonitoring: isMonitoring, phase: phase, transcript: value) {
            bargeIn()
        }
    }

    private func handleTranscriberState(_ state: SpeechTranscriber.State) {
        guard !manualStop else { return }
        switch state {
        case .idle:
            if phase == .listening {
                if !liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    finishListening()
                }
            } else if isMonitoring {
                // 常听：识别器自然收尾（静音 / 时长上限）。有字就打断，没字就续听。
                if !liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    bargeIn()
                    if phase == .listening && transcriber.state == .idle {
                        finishListening()
                    }
                } else {
                    scheduleMonitoringRestart()
                }
            }
        case let .unavailable(reason):
            if phase == .listening {
                statusText = reason
                phase = .idle
            } else if isMonitoring {
                isMonitoring = false
                statusText = reason
            }
        default:
            break
        }
    }

    /// 常听续一轮：识别器停了但没人说话 → 稍等 0.3 秒重新开一轮（避免忙等）。
    private func scheduleMonitoringRestart() {
        monitorRestartTask?.cancel()
        monitorRestartTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.isMonitoring, self.isContinuous, !self.manualStop else { return }
            guard self.phase == .thinking || self.phase == .speaking else { return }
            self.liveTranscript = ""
            await self.transcriber.start(callMode: true)
        }
    }

    /// 用户打断：停播 + 取消当前回合，把麦克风里已听到的话直接当作新一轮输入。
    private func bargeIn() {
        guard isMonitoring else { return }
        isMonitoring = false
        monitorRestartTask?.cancel()
        monitorRestartTask = nil
        let text = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        stopPlayback()
        // 只要本回合还在等回复（包括 send 已提交、performTurn 还没来得及把 isRunning 置真的窗口），
        // 就把这一回合标记为丢弃 —— 否则中断后迟到的回复会被当成正常回复念出来。
        let hadPendingTurn = awaitingReply || session.isRunning
        if hadPendingTurn {
            discardCurrentTurn = true
            didInterruptTurn = true
        }
        if session.isRunning {
            session.cancel(in: environment)
        }
        awaitingReply = false
        statusText = nil
        manualStop = false
        phase = .listening
        if text.isEmpty {
            // 理论上不会发生（有文字才触发）；兜底重开一轮。
            beginListening()
        } else if transcriber.state == .idle {
            // 识别器已经自然收尾：直接发送这句话。
            finishListening()
        }
    }

    // MARK: - 用户操作

    /// 主按钮：待命 → 开始听；在听 → 说完发送；在说 → 打断并开始听；在想 → 打断并开始听。
    func toggleTalk() {
        switch phase {
        case .idle:
            autoListenBlocked = false
            beginListening()
        case .listening:
            finishListening()
        case .speaking, .thinking:
            // 手动按键也能打断（不只靠常听）。与 bargeIn 同一套：只要还有本回合在等回复
            // 或仍在流式生成（说话中也可能还在吐字），就要取消并标记丢弃，
            // 否则流式增量会继续排队朗读，把"在听"重新顶成"正在说"。
            stopPlayback()
            let hadPendingTurn = awaitingReply || session.isRunning
            if hadPendingTurn {
                discardCurrentTurn = true
                didInterruptTurn = true
            }
            if session.isRunning {
                session.cancel(in: environment)
            }
            awaitingReply = false
            isMonitoring = false
            monitorRestartTask?.cancel()
            monitorRestartTask = nil
            autoListenBlocked = false
            beginListening()
        }
    }

    private func beginListening() {
        statusText = nil
        replyPreview = ""
        liveTranscript = ""
        manualStop = true
        transcriber.cancel()
        manualStop = false
        isMonitoring = false
        monitorRestartTask?.cancel()
        monitorRestartTask = nil
        phase = .listening
        Task { await transcriber.start(callMode: true) }
    }

    /// 等回复 / 朗读期间把麦克风保持开着，用于全双工打断。
    private func startMonitoringIfNeeded() {
        guard isContinuous, callAudioConfigured, !isMonitoring, phase != .listening else { return }
        isMonitoring = true
        manualStop = false
        liveTranscript = ""
        monitorRestartTask?.cancel()
        monitorRestartTask = nil
        Task { await transcriber.start(callMode: true) }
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
        autoListenBlocked = false
        // 上一轮停在写入确认上：用户直接开口说下一句 = 放弃那次确认（fail-closed 登记拒绝），
        // 否则新回合会覆盖 lastTurnRequest，确认卡成了悬着的死按钮。
        if session.pendingConfirmation != nil {
            session.abandonConfirmation(in: environment)
        }
        // 上一回合还在跑：先取消，等它收尾后再发。
        if session.isRunning {
            discardCurrentTurn = true
            awaitingReply = false
            pendingUtterance = text
            session.cancel(in: environment)
            phase = .thinking
            startMonitoringIfNeeded()
            return
        }
        statusText = nil
        replyPreview = ""
        spokenOffset = 0
        awaitingReply = true
        phase = .thinking
        startMonitoringIfNeeded()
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
                if session.pendingConfirmation != nil {
                    // 工具写入确认停在 confirm_pending：不是"没有回复"，也不能替用户放行。
                    // 确认卡在聊天页（同一个 session），如实指路并停掉自动续听。
                    statusText = "有一个工具调用需要你在聊天页确认"
                    autoListenBlocked = true
                } else if session.lastError == nil, statusText == nil {
                    statusText = "这次没有可以朗读的文字回复"
                    autoListenBlocked = true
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
            autoListenBlocked = true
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
                self.autoListenBlocked = true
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

    // MARK: - 阶段收敛

    private func settlePhase() {
        guard phase != .listening else { return }
        if ttsBusy || !ttsQueue.isEmpty {
            if phase != .speaking { phase = .speaking }
            return
        }
        if awaitingReply || session.isRunning {
            if phase != .thinking { phase = .thinking }
            return
        }
        // 回复与朗读都结束了。
        if isContinuous && !autoListenBlocked {
            if isMonitoring {
                // 常听已经开着：从「想/说」切回「在听」；识别器可能已经自然收尾。
                isMonitoring = false
                monitorRestartTask?.cancel()
                monitorRestartTask = nil
                phase = .listening
                if transcriber.state == .idle {
                    beginListening()
                }
            } else {
                phase = .idle
                beginListening()
            }
        } else {
            autoListenBlocked = false
            if phase != .idle { phase = .idle }
        }
    }

    // MARK: - 系统音频中断

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw)
        else { return }
        switch type {
        case .began:
            wasInterrupted = true
            isMonitoring = false
            monitorRestartTask?.cancel()
            monitorRestartTask = nil
            stopPlayback()
            manualStop = true
            transcriber.cancel()
            manualStop = false
            awaitingReply = false
            if session.isRunning {
                discardCurrentTurn = true
                session.cancel(in: environment)
            }
            phase = .idle
            statusText = "音频被系统中断（来电或其他应用占用）"
        case .ended:
            guard wasInterrupted else { return }
            wasInterrupted = false
            let rawOptions = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            if options.contains(.shouldResume) && isContinuous {
                statusText = nil
                configureCallAudio()
                beginListening()
            }
        @unknown default:
            break
        }
    }
}
