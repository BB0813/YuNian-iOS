import SwiftUI

/// 输入栏的语音输入按钮（第 245 轮）。
///
/// ## 交互（对齐微信，因为这是用户已经长在肌肉记忆里的动作）
///
/// - **点一下**：开始听，再点一下结束，把识别结果填进输入框
/// - 听的时候按钮变红 + 呼吸，输入框上方出现实时文本与音量波形
/// - **上滑取消**：手指从按钮往上移出一定距离就丢弃这次识别
///
/// ## 为什么不做"长按说话"
///
/// 长按要按住不放，识别时间越长手越累；而语音输入常常要说一整句。
/// 点一下开始、说完再点一下结束，手可以放下 —— 长时间说话更舒服。
/// 微信的语音消息是长按（因为那是录音，要按住才录），
/// 而**语音输入是转文字，不是录音**，交互本来就该不同。
struct ComposerVoiceButton: View {

    let colors: YNTheme.Palette
    @ObservedObject var transcriber: SpeechTranscriber
    /// 识别完成后回调（把文字追加到草稿）。
    let onTranscript: (String) -> Void

    var body: some View {
        Button {
            toggle()
        } label: {
            Image(systemName: transcriber.state == .listening ? "waveform" : "mic")
                .font(.body.weight(.medium))
                .symbolEffect(.variableColor.iterative, isActive: transcriber.state == .listening)
                // 闲置次级色 / 聆听 accent 色。
                // ⚠️ v7 之前这里两个分支都是 accent（`warm` 本来就是 accent 的别名），
                // 于是"正在聆听"在视觉上没有任何区别 —— 现在靠图标（波形 vs 麦克风）
                // + 颜色 + symbolEffect 三处一起表达状态。
                .foregroundStyle(transcriber.state == .listening ? colors.accent : colors.textSecondary)
                .frame(width: 28, height: 28)
                // ⚠️ 第 248 轮：命中区撑到 44×44 + `contentShape`。
                // 原来 28×28 且没有 contentShape —— 透明区域不接收点击，
                // 而图标本身只有中间那一小块可点。发送按钮是系统样式自带命中区，
                // 所以"发送能按、麦克风按不到"完全可能是这个差异。
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(transcriber.state == .requesting || transcriber.state == .finishing)
        .accessibilityLabel(transcriber.state == .listening ? "结束语音输入" : "语音输入")
    }

    private func toggle() {
        if transcriber.state == .listening {
            let text = transcriber.stop()
            if !text.isEmpty { onTranscript(text) }
        } else {
            Task { await transcriber.start() }
        }
    }
}

/// 语音输入时的实时提示条（第 245 轮）。
///
/// 为什么单独一条：用户在说话时**需要看到"它听到了什么"** ——
/// 否则说完发现识别错了，只能删掉重说。实时显示让错误立刻可见。
struct VoiceInputStrip: View {

    let colors: YNTheme.Palette
    @ObservedObject var transcriber: SpeechTranscriber
    let onConfirm: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: YNTheme.Space.sm) {
            levelBars

            Text(displayText)
                .font(.subheadline)
                .foregroundStyle(transcriber.transcript.isEmpty ? colors.textTertiary : colors.textPrimary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                let text = transcriber.stop()
                onCancel()
                if !text.isEmpty { onConfirm(text) }
            } label: {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(colors.accent)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("完成")

            Button {
                transcriber.cancel()
                onCancel()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(colors.textTertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            // v7：不用运行时透明度（深色下混出来几乎不可见，且不响应「降低透明度」）。
            // 系统 `tertiarySystemFill` 是不透明的系统填充色。
            colors.fill,
            in: RoundedRectangle(cornerRadius: YNTheme.Radius.composer, style: .continuous)
        )
    }

    private var displayText: String {
        switch transcriber.state {
        case .requesting: return "正在准备麦克风…"
        case .listening: return transcriber.transcript.isEmpty ? "在听…" : transcriber.transcript
        case .finishing: return "正在整理…"
        case .unavailable(let reason): return reason
        case .idle: return transcriber.transcript
        }
    }

    /// 五根音量条。
    private var levelBars: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<5, id: \.self) { index in
                Capsule()
                    .fill(colors.accent)
                    // 中间高两边低：视觉上像一个波形，而不是一条等高柱
                    .frame(width: 3, height: barHeight(index: index))
                    .animation(.easeOut(duration: 0.12), value: transcriber.level)
            }
        }
        .frame(width: 26)
        .accessibilityHidden(true)
    }

    private func barHeight(index: Int) -> CGFloat {
        let center = 2.0
        let distance = abs(Double(index) - center) / center  // 0（中）~1（边）
        let base: CGFloat = 4
        let peak: CGFloat = 20
        let scaled = base + (peak - base) * transcriber.level * CGFloat(1 - distance * 0.55)
        return max(base, scaled)
    }
}

// MARK: - 语音对话（按住说话 → 转文字 → 松手发送 → 朗读回复）

/// 语音对话的按住条（第 276 轮）。
///
/// ## 与 `VoiceRecordBar` / `ComposerVoiceButton` 的区别（三者别混）
/// - `ComposerVoiceButton`（点一下）：转文字**填草稿**，用户再自己点发送；
/// - `VoiceRecordBar`（旧，按住）：录一段音频发给对方 —— 引擎没有 ASR，模型听不懂，
///   本轮已由语音对话取代；
/// - 本组件（按住）：转文字后**立即发送**，并让这一轮回复朗读一次。
///   是「按住说话 → 整段回复 → 朗读」这条链的入口，全程不碰引擎。
///
/// ## 为什么按钮必须常驻视图树（第 254 轮真锤的坑，照抄过来）
/// 一按下就用 `if/else` 把按钮换成录音指示器，正在跟踪的 `DragGesture` 会随按钮
/// 一起被移除，松手时 `onEnded` 永远不执行 —— 表现为「松手还在听」。
/// 所以这里用透明度藏按钮、叠一层指示器，视图身份保持稳定。
struct VoiceConversationBar: View {
    let colors: YNTheme.Palette
    @ObservedObject var transcriber: SpeechTranscriber
    /// 松手且识别出文字后回调（由调用方发送 + 触发朗读）。
    let onFinish: (String) -> Void
    let onCancel: () -> Void

    @State private var isPressing = false
    @State private var dragOffset: CGFloat = 0
    /// 上滑超过这个距离就取消（与 VoiceRecordBar 一致的肌肉记忆）。
    private let cancelThreshold: CGFloat = 70

    var body: some View {
        ZStack {
            holdToTalkButton
                .opacity(isListening ? 0 : 1)
            if isListening {
                listeningIndicator
            }
        }
        .frame(height: 40)
        .accessibilityElement(children: .contain)
    }

    private var isListening: Bool {
        switch transcriber.state {
        case .requesting, .listening, .finishing: return true
        case .idle, .unavailable: return false
        }
    }

    // MARK: 按住说话
    private var holdToTalkButton: some View {
        Text("按住说话，松手发送")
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
                            Task { await transcriber.start() }
                        }
                        dragOffset = value.translation.height
                    }
                    .onEnded { _ in
                        isPressing = false
                        let cancelled = dragOffset < -cancelThreshold
                        dragOffset = 0
                        if cancelled {
                            transcriber.cancel()
                            onCancel()
                            return
                        }
                        // stop() 可能遇到"权限回调还没到"的竞态（state 还在 requesting）：
                        // SpeechTranscriber 内部会记住待停止，回调落地后立刻收尾。
                        let text = transcriber.stop()
                        if text.isEmpty {
                            onCancel()
                        } else {
                            onFinish(text)
                        }
                    }
            )
            .accessibilityLabel("按住说话，松手发送")
    }

    // MARK: 听的过程中（波形 + 实时文字，让识别错误立刻可见）
    private var listeningIndicator: some View {
        HStack(spacing: YNTheme.Space.sm) {
            HStack(spacing: 2) {
                ForEach(0..<5, id: \.self) { index in
                    Capsule()
                        .fill(colors.accent)
                        .frame(width: 3, height: barHeight(index: index))
                        .animation(.easeOut(duration: 0.1), value: transcriber.level)
                }
            }
            .frame(width: 26)

            Text(displayText)
                .font(.subheadline)
                .foregroundStyle(transcriber.transcript.isEmpty ? colors.textTertiary : colors.textPrimary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                transcriber.cancel()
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

    private var displayText: String {
        switch transcriber.state {
        case .requesting: return "正在准备麦克风…"
        case .listening: return transcriber.transcript.isEmpty ? "在听…" : transcriber.transcript
        case .finishing: return "正在整理…"
        case .unavailable(let reason): return reason
        case .idle: return transcriber.transcript
        }
    }

    private func barHeight(index: Int) -> CGFloat {
        let center = 2.0
        let distance = abs(Double(index) - center) / center
        let base: CGFloat = 4
        let peak: CGFloat = 20
        return max(base, base + (peak - base) * transcriber.level * CGFloat(1 - distance * 0.55))
    }
}
