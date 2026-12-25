import SwiftUI
import AVFoundation
import os

/// 语音消息录音条（第 252 轮）。
///
/// ## 交互
///
/// - **按住说话**：手指按下开始录，松开结束并发送
/// - 上滑取消：手指上移超过阈值就丢弃
/// - 录的时候显示时长与波形
///
/// ## 为什么语音消息用「按住」而语音输入用「点一下」
///
/// 这是两种不同的事：
/// - **语音输入**产文字，常常要说一整句，按住手会累 → 点一下开始、再点一下结束
/// - **语音消息**产音频，长度通常在几秒内，而且"按住"是微信培养出来的肌肉记忆
///   —— 用户按住时知道"松手就发"，这个反馈比"再点一下"更明确
///
/// 用错交互会让用户困惑，所以两者刻意不同。
struct VoiceRecordBar: View {

    let colors: YNTheme.Palette
    @ObservedObject var recorder: VoiceRecorder
    /// 录完回调（URL + 时长）。
    let onFinish: (URL, TimeInterval) -> Void
    let onCancel: () -> Void

    @State private var isPressing = false
    @State private var dragOffset: CGFloat = 0

    /// 上滑超过这个距离就取消
    private let cancelThreshold: CGFloat = 70

    var body: some View {
        HStack(spacing: YNTheme.Space.sm) {
            ZStack {
                // ⚠️ 按钮必须**一直留在视图树里**（第 254 轮真锤的 Bug）：
                // 录音一开始就用 if/else 把按钮换成录音指示器，正在跟踪的
                // DragGesture 会随视图一起被移除，松手时 onEnded 永远不执行 ——
                // 表现为「松手还在录」，一直录到 60 秒上限。
                // 所以这里用透明度藏起来，视图身份保持稳定，手势才能收到松手。
                holdToTalkButton
                    .opacity(isRecording ? 0 : 1)
                if isRecording {
                    recordingIndicator
                }
            }
        }
        .padding(.horizontal, YNTheme.Space.lg)
        .padding(.vertical, YNTheme.Space.sm)
        .background(colors.background)
        // 发送统一走状态变化：手动松手、60 秒自动停都会进入 .recorded，
        // 只在这里发一次，避免两条路径各发一次或都漏发。
        .onChange(of: recorder.state) { _, new in
            guard case .recorded(let url, let duration) = new else { return }
            onFinish(url, duration)
        }
    }

    private var isRecording: Bool {
        if case .recording = recorder.state { return true }
        return false
    }

    // MARK: - 按住说话

    private var holdToTalkButton: some View {
        Text("按住说话")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(colors.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background(
                colors.surface,
                in: RoundedRectangle(cornerRadius: YNTheme.Radius.composer, style: .continuous)
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isPressing {
                            isPressing = true
                            Task { await recorder.start() }
                        }
                        dragOffset = value.translation.height
                    }
                    .onEnded { _ in
                        isPressing = false
                        let cancelled = dragOffset < -cancelThreshold
                        dragOffset = 0
                        if cancelled {
                            recorder.cancel()
                            onCancel()
                        } else if recorder.stop() == nil {
                            // 没录成（松手太快 / 麦克风没起来）→ 退出录音模式，
                            // 别把用户停在一条空的录音条上。
                            onCancel()
                        }
                        // 录成了：stop() 会把状态切到 .recorded，
                        // 交给 body 上的 onChange 统一发送。
                    }
            )
            .accessibilityLabel("按住录音")
    }

    // MARK: - 录音中

    private var recordingIndicator: some View {
        HStack(spacing: YNTheme.Space.sm) {
            // 波形
            HStack(spacing: 2) {
                ForEach(0..<12, id: \.self) { index in
                    Capsule()
                        .fill(colors.danger)
                        .frame(width: 3, height: barHeight(index: index))
                        .animation(.easeOut(duration: 0.1), value: recorder.level)
                }
            }
            .frame(width: 60)

            Text(timeText)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(colors.textPrimary)

            Spacer()

            // 松手即发，所以这里给一个"取消"按钮兜底
            Button {
                recorder.cancel()
                onCancel()
            } label: {
                Text("取消")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(colors.warning)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(
            colors.surface,
            in: RoundedRectangle(cornerRadius: YNTheme.Radius.composer, style: .continuous)
        )
        .overlay(alignment: .top) {
            if dragOffset < -20 {
                Text(dragOffset < -cancelThreshold ? "松手取消" : "上滑取消")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(dragOffset < -cancelThreshold ? colors.warning : colors.textTertiary)
                    .offset(y: -22)
            }
        }
    }

    private func barHeight(index: Int) -> CGFloat {
        // 中间高两边低，让波形看起来像声音而不是一根柱子
        let center = 5.5
        let distance = abs(Double(index) - center) / center
        let base: CGFloat = 3
        let peak: CGFloat = 22
        return max(base, base + (peak - base) * recorder.level * CGFloat(1 - distance * 0.5))
    }

    private var timeText: String {
        let seconds = Int(recorder.elapsed)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

// MARK: - 语音消息气泡播放

/// 语音消息的播放器（第 252 轮）。
///
/// 一次只播一条：两条同时响会听不清，而且用户按第二条就是想听第二条。
@MainActor
final class VoiceMessagePlayer: NSObject, ObservableObject {

    /// 正在播放的消息键（nil = 没在播）。
    ///
    /// 用字符串而不是 UUID：单聊消息 id 是 UUID，群聊库行 id 是 Int64
    /// （`HistoryRow.messageId`）。两边共用同一个播放器，键必须能同时装下两者。
    @Published private(set) var playingKey: String?
    @Published private(set) var progress: CGFloat = 0

    /// 正在播放的单聊消息 id（兼容单聊 `ChatView` 的读法）。
    var playingId: UUID? { playingKey.flatMap(UUID.init(uuidString:)) }

    private var player: AVAudioPlayer?
    private var progressTimer: Timer?
    private let log = Logger(subsystem: "com.yunian.ai", category: "voice.player")

    /// 单聊入口：消息 id 是 UUID。
    func toggle(messageId: UUID, url: URL) {
        toggle(key: messageId.uuidString, url: url)
    }

    /// 群聊入口（也供单聊底层复用）：任意稳定键。
    func toggle(key: String, url: URL) {
        if playingKey == key {
            stop()
            return
        }
        stop()
        do {
            // `.playback` + `duckOthers`：语音要在静音键打开时也能出声吗？
            // 不能 —— 聊天语音属于"媒体"，应该遵守静音键（`.ambient` 那套语义）。
            // 但 `.ambient` 在静音时不响，用户会以为坏了。
            // 折中：用 `.playback`（静音也响），这是微信/Telegram 的做法 ——
            // 用户点播放就是明确想听。
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try session.setActive(true)

            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.prepareToPlay()
            player.play()
            self.player = player
            playingKey = key
            startProgress()
        } catch {
            log.error("play failed: \(error.localizedDescription, privacy: .public)")
            stop()
        }
    }

    func stop() {
        player?.stop()
        player = nil
        progressTimer?.invalidate()
        progressTimer = nil
        playingKey = nil
        progress = 0
        try? AVAudioSession.sharedInstance().setActive(false,
            options: .notifyOthersOnDeactivation)
    }

    private func startProgress() {
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player, player.duration > 0 else { return }
                self.progress = CGFloat(player.currentTime / player.duration)
            }
        }
    }
}

extension VoiceMessagePlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.stop()
        }
    }
}
