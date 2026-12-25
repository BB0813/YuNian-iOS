import Foundation
import Speech
import AVFoundation
import os

/// 语音转文字（第 245 轮）。
///
/// ## 为什么用 `SFSpeechRecognizer` 而不是自己接 ASR 服务
///
/// 系统识别在设备本地就能跑（`requiresOnDeviceRecognition = true`），
/// **不需要网络、不上传音频、不花 token**。对我们这种"说一句话填进输入框"
/// 的场景足够，而且隐私上最干净 —— 用户说的话不出设备。
///
/// ## 边界（写清楚，免得以后以为能做更多）
///
/// - iOS 的 `SFSpeechRecognizer` 在**长时连续识别**上有分钟级限制，
///   所以这里按"一次说一句"设计，不追求实时听写整段。
/// - 中文识别质量取决于设备是否装了对应语言包；没装时 `onDevice` 会失败，
///   这里会自动回落到联网识别（前提是用户允许）。
/// 音频线程与主线程共用的静音开关（第 292 轮：语音通话的「静音」按钮）。
private final class SpeechMuteFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var muted = false

    func set(_ value: Bool) {
        lock.lock(); muted = value; lock.unlock()
    }

    var isMuted: Bool {
        lock.lock(); defer { lock.unlock() }
        return muted
    }
}

@MainActor
final class SpeechTranscriber: NSObject, ObservableObject {

    enum State: Equatable {
        case idle
        case requesting
        /// 正在听（`level` 是 0~1 的实时音量，用来画波形）
        case listening
        /// 听完了，正在出最终文本
        case finishing
        case unavailable(String)
    }

    @Published private(set) var state: State = .idle
    /// 已识别出的文本（边说边更新，用户能看到字在长出来）
    @Published private(set) var transcript = ""
    /// 实时音量 0~1（给波形用）
    @Published private(set) var level: CGFloat = 0

    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    /// 音频引擎**每一轮新建、这一轮结束就释放**（第 296 轮修的崩溃）。
    ///
    /// ## 为什么不能复用同一个引擎
    ///
    /// 实测崩溃栈（模拟器 iOS 27.2，两条路径栈完全一致 ——
    /// 语音通话与普通语音输入都崩）：
    ///
    /// ```
    /// SpeechTranscriber.start(locale:callMode:)
    ///  → -[AVAudioEngine inputNode]              ← getter
    ///  → AVAudioEngineImpl::UpdateInputNode(bool)
    ///  → -[AVAudioNode inputFormatForBus:]
    ///  → AUInterfaceBaseV3::Uninitialize()
    ///  → -[AUAudioUnit deallocateRenderResources]
    ///  → AURemoteIO::Cleanup()                    ← 阻塞的 RPC
    ///  → _ReportRPCTimeout → abort(SIGABRT)
    /// ```
    ///
    /// `engine.inputNode` 这个 getter 不是「取个属性」：它会检查当前音频会话的
    /// 格式与节点上已挂的 IO 单元是否还匹配，不匹配就**当场把旧 IO 单元拆掉重建**
    /// （`UpdateInputNode` → `Uninitialize` → `deallocateRenderResources`）。
    /// 而拆单元要走 CoreAudio 的 RPC —— 那一趟 RPC 在会话类别刚被改过时可能永远不回，
    /// 9 秒后 CoreAudio 自己判定死锁并 abort 整个 App。
    ///
    /// 跨轮复用引擎 = 每轮 `start()` 都要拆一次上一轮的 IO 单元 = 反复踩这条 RPC。
    /// 改成「一轮一个引擎、这轮结束就扔」，`inputNode` getter 每轮都是第一次访问，
    /// 没有旧单元可拆 —— 那条 RPC 根本不会发生。
    ///
    /// 顺带修掉的第二个隐患：摘 tap 时不再走 `engine.inputNode` getter，
    /// 而是用**缓存的节点引用**（`inputNode` 属性）。getter 本身就是上面那条
    /// 拆除路径的入口，摘 tap 也不该碰它。
    private var engine: AVAudioEngine?
    /// 本轮 `installTap` 用的那个输入节点（第 296 轮）。
    private var inputNode: AVAudioInputNode?
    private var hasTap = false
    private let log = Logger(subsystem: "com.yunian.ai", category: "speech")
    /// 通话静音：为 true 时 tap 不再往识别请求里塞音频（等于把麦克风静音，引擎照常跑）。
    private let muteFlag = SpeechMuteFlag()

    /// 用户已在 `start()` 的权限回调返回前要求停止（第 276 轮语音对话暴露的竞态）。
    ///
    /// 场景：按住说话时，权限弹窗刚弹出用户就松手了。此时 `state` 还是 `.requesting`，
    /// `stop()` 无法真正停掉一个还没启动的识别；等权限回调回来，`start()` 会把状态
    /// 推到 `.listening` 并开始听 —— 表现成「松手了还在听」。
    /// 与 `VoiceRecorder` 的同类处理对称：记下意图，等 `start()` 走到就绪点时立刻收尾。
    private var stopRequestedWhileStarting = false

    /// 是否处于「语音通话」模式（第 291 轮）。
    ///
    /// 区别：通话要用 `.playAndRecord` + `.voiceChat` 并启用输入端的语音处理（AEC），
    /// 这样播放 TTS 时麦克风不会被自己的声音灌满；停引擎时也不主动关闭音频会话
    /// （会话由 `VoiceCallController` 在挂断时统一关闭）。
    private var callModeActive = false

    /// 开始听。已在进行中时是幂等的。
    ///
    /// - Parameter callMode: 语音通话说 true（播放与收音并存 + 回声消除）；普通语音输入保持 false。
    func start(locale: Locale = .current, callMode: Bool = false) async {
        guard state == .idle || isUnavailable else { return }
        state = .requesting
        transcript = ""
        stopRequestedWhileStarting = false
        callModeActive = callMode

        // 1. 权限（麦克风 + 语音识别）
        guard await requestPermissions() else {
            state = .unavailable("没有麦克风或语音识别权限，请到「设置」里允许")
            return
        }

        // 2. 识别器
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            state = .unavailable("这台设备的语音识别暂不可用")
            return
        }
        self.recognizer = recognizer

        // 3. 音频会话：
        //    普通语音输入 `.record` + `duckOthers`（让播放中的语音消息让路）；
        //    语音通话 `.playAndRecord` + `.voiceChat`（降噪 + 回声消除，边播边收）。
        do {
            let session = AVAudioSession.sharedInstance()
            if callMode {
                try session.setCategory(.playAndRecord, mode: .voiceChat,
                                        options: [.defaultToSpeaker, .allowBluetooth])
            } else {
                try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
            }
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            state = .unavailable("无法启用麦克风：\(error.localizedDescription)")
            return
        }

        // 4. 识别请求
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // 优先本地识别：不上传音频、不依赖网络
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.request = request

        // 5. 音频输入
        // ⚠️ 第 296 轮：引擎每轮新建。复用引擎会在下一轮 `engine.inputNode` 时
        //    触发旧 IO 单元的拆除 RPC，模拟器上那次 RPC 挂死 → abort 整个 App。
        //    详见 `engine` 属性上的说明。
        let engine = AVAudioEngine()
        let input = engine.inputNode
        self.engine = engine
        self.inputNode = input
        if callMode && !input.isVoiceProcessingEnabled {
            // 输入端的语音处理（AEC / 降噪）。失败不致命：仍能听，只是可能收到自己的播报。
            do {
                try input.setVoiceProcessingEnabled(true)
            } catch {
                log.notice("voice processing unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
        let format = input.outputFormat(forBus: 0)
        // ⚠️ 采样率为 0 时 installTap 会崩（模拟器/无麦克风设备会这样）
        guard format.sampleRate > 0 else {
            stopEngine()
            state = .unavailable("拿不到麦克风输入")
            return
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self, !self.muteFlag.isMuted else { return }
            request.append(buffer)
            self.updateLevel(from: buffer)
        }
        hasTap = true

        engine.prepare()
        do {
            try engine.start()
        } catch {
            stopEngine()
            state = .unavailable("麦克风启动失败：\(error.localizedDescription)")
            return
        }

        // ⚠️ 权限回调期间用户可能已经松手（语音对话）。此时不要进入 listening，
        // 否则就成了"松手还在听"。音频已经 start 了，立刻停掉并回到 idle。
        guard !stopRequestedWhileStarting else {
            stopRequestedWhileStarting = false
            stopEngine()
            state = .idle
            return
        }

        state = .listening

        // 6. 结果回调
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let result {
                    self.transcript = result.bestTranscription.formattedString
                    if result.isFinal {
                        self.state = .finishing
                        self.stopEngine()
                        self.state = .idle
                    }
                }
                if let error {
                    // 「听不到声音」之类的瞬时错误不该把界面卡在 listening
                    self.log.notice("识别中断：\(error.localizedDescription, privacy: .public)")
                    if self.state == .listening {
                        self.stopEngine()
                        self.state = .idle
                    }
                }
            }
        }
    }

    /// 停止并返回已识别的文本。
    @discardableResult
    func stop() -> String {
        // 还在等权限回调：识别任务根本没建，这里停不了它。记下意图，
        // start() 走到就绪点时会检查并立刻收尾（见上面的 stopRequestedWhileStarting）。
        if state == .requesting {
            stopRequestedWhileStarting = true
        }
        request?.endAudio()
        stopEngine()
        if state == .listening || state == .finishing || state == .requesting {
            state = .idle
        }
        return transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 设置静音（第 292 轮）：只停送音频，不停识别引擎；取消静音后继续。
    func setMuted(_ muted: Bool) {
        muteFlag.set(muted)
    }

    /// 取消（丢弃已识别内容）。
    func cancel() {
        task?.cancel()
        task = nil
        request = nil
        stopEngine()
        transcript = ""
        state = .idle
    }

    private var isUnavailable: Bool {
        if case .unavailable = state { return true }
        return false
    }

    private func stopEngine() {
        // ⚠️ 第 296 轮：摘 tap 用**缓存的节点引用**，不再走 `engine.inputNode` getter。
        //    那个 getter 会触发 IO 单元的拆除（`UpdateInputNode` → `deallocateRenderResources`
        //    → `AURemoteIO::Cleanup()`），而那次 CoreAudio RPC 在会话类别刚改过时可能挂死，
        //    9 秒后 abort 整个 App。详见 `engine` 属性上的说明。
        if hasTap {
            inputNode?.removeTap(onBus: 0)
            hasTap = false
        }
        inputNode = nil
        if let engine {
            if engine.isRunning { engine.stop() }
            // 引擎这一轮就用完了 —— 释放掉，下一轮 `start()` 会新建一个。
            self.engine = nil
        }
        request = nil
        task = nil
        level = 0
        // 不 deactivate session 会让后续播放语音消息音量变小。
        // 通话模式不在这里关会话 —— 通话期间要一直保持 .playAndRecord，挂断时由控制器关闭。
        if !callModeActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// 从 PCM buffer 估算音量（给波形用）。
    ///
    /// 用 RMS 而不是峰值：峰值抖动太大，波形会跳得看不清。
    private func updateLevel(from buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }
        var sum: Float = 0
        for i in 0..<count { sum += channel[i] * channel[i] }
        let rms = sqrt(sum / Float(count))
        // 归一到 0~1：-50dB ~ 0dB 是正常说话范围
        let db = 20 * log10(max(rms, 1e-7))
        let normalized = max(0, min(1, (db + 50) / 50))
        Task { @MainActor [weak self] in
            // 轻微平滑，避免波形抽搐
            self?.level = (self?.level ?? 0) * 0.6 + CGFloat(normalized) * 0.4
        }
    }

    private func requestPermissions() async -> Bool {
        // 麦克风
        let micGranted = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
        guard micGranted else { return false }

        // 语音识别
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }
}
