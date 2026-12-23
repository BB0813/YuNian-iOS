import SwiftUI

/// 语音通话页（第 290 轮，BACKLOG B4）。
///
/// 全屏通话界面：点一下麦克风开始说 → 再点一下说完发送 → 边生成边按句朗读
/// （首句提前出声）→ 朗读中点麦克风可**打断**并直接开始说下一句。
///
/// 与聊天页的关系：通话与聊天共用同一个 `ChatSession`，说的话会以普通消息落进对话；
/// 关闭页面不取消正在生成的回合。所有识别/合成失败都如实显示原因，不静默。
struct VoiceCallView: View {

    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    /// 挂断时回调：true = 本次通话打断过正在生成的回复（聊天页据此提示「已打断」）。
    var onEnded: (Bool) -> Void = { _ in }
    @StateObject private var controller: VoiceCallController

    init(companionId: Int64, environment: AppEnvironment, onEnded: @escaping (Bool) -> Void = { _ in }) {
        self.onEnded = onEnded
        _controller = StateObject(
            wrappedValue: VoiceCallController(companionId: companionId, environment: environment)
        )
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        ZStack {
            YNCanvas().ignoresSafeArea()

            VStack(spacing: 0) {
                header(c)
                Spacer(minLength: YNTheme.Space.sm)
                transcriptArea(c)
                Spacer(minLength: YNTheme.Space.sm)
                controls(c)
            }
            .padding(.horizontal, YNTheme.Space.xl)
            .padding(.top, YNTheme.Space.md)
            .padding(.bottom, YNTheme.Space.sm)
        }
        .onAppear { controller.start() }
        .onDisappear { controller.stop() }
    }

    // MARK: - 头部

    private func header(_ c: YNTheme.Palette) -> some View {
        VStack(spacing: YNTheme.Space.sm) {
            Image(systemName: "person.fill")
                .font(.title)
                .foregroundStyle(c.accent)
                .frame(width: 64, height: 64)
                .background(c.accentSoft, in: Circle())
                .accessibilityHidden(true)

            Text(controller.companionName)
                .font(.title2.weight(.semibold))
                .foregroundStyle(c.textPrimary)

            Text("\(VoiceCallController.formatDuration(controller.callDurationSeconds)) · \(phaseTitle)")
                .font(.subheadline)
                .foregroundStyle(c.textSecondary)
                .monospacedDigit()
                .accessibilityLabel("通话状态：\(phaseTitle)，已通话 \(VoiceCallController.formatDuration(controller.callDurationSeconds))")
        }
    }

    private var phaseTitle: String {
        switch controller.phase {
        case .idle: return "待命"
        case .listening: return "在听…"
        case .thinking: return "正在想…"
        case .speaking: return "正在说…"
        }
    }

    // MARK: - 文字区

    private func transcriptArea(_ c: YNTheme.Palette) -> some View {
        VStack(spacing: YNTheme.Space.md) {
            if let status = controller.statusText, !status.isEmpty {
                YNInlineNotice(text: status, kind: .warning)
            }

            ScrollView {
                Text(bodyText(c))
                    .font(controller.phase == .listening ? .title3 : .body)
                    .foregroundStyle(bodyColor(c))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, YNTheme.Space.sm)
            }
            .frame(maxHeight: 110)
            .scrollIndicators(.hidden)
        }
    }

    private func bodyText(_ c: YNTheme.Palette) -> String {
        switch controller.phase {
        case .listening:
            return controller.liveTranscript.isEmpty ? "说吧，我在听" : controller.liveTranscript
        case .thinking, .speaking:
            return controller.replyPreview.isEmpty ? "……" : controller.replyPreview
        case .idle:
            if !controller.replyPreview.isEmpty { return controller.replyPreview }
            return controller.statusText == nil ? "点下方按钮开始说话" : ""
        }
    }

    private func bodyColor(_ c: YNTheme.Palette) -> Color {
        switch controller.phase {
        case .listening:
            return controller.liveTranscript.isEmpty ? c.textTertiary : c.textPrimary
        case .thinking:
            return controller.replyPreview.isEmpty ? c.textTertiary : c.textSecondary
        case .speaking, .idle:
            return controller.replyPreview.isEmpty ? c.textTertiary : c.textPrimary
        }
    }

    // MARK: - 底部按钮

    private func controls(_ c: YNTheme.Palette) -> some View {
        VStack(spacing: YNTheme.Space.md) {
            // 第 292 轮：主麦克风居中，静音与扬声器/听筒分列两侧（横向排布，避免挤压纵向空间）
            HStack(spacing: 36) {
                sideControlButton(
                    symbol: controller.isMuted ? "mic.slash.fill" : "mic.fill",
                    title: controller.isMuted ? "取消静音" : "静音",
                    tint: controller.isMuted ? c.danger : c.textPrimary,
                    background: controller.isMuted ? c.fill : c.surface,
                    accessibility: controller.isMuted ? "取消静音" : "静音"
                ) {
                    controller.isMuted.toggle()
                }

                Button {
                    controller.toggleTalk()
                } label: {
                    ZStack {
                        Circle()
                            .fill(micFill(c))
                            .frame(width: 84, height: 84)
                        if controller.phase == .thinking {
                            ProgressView()
                                .controlSize(.large)
                        } else {
                            Image(systemName: micSymbol)
                                .font(.title)
                                .foregroundStyle(micIcon(c))
                        }
                    }
                    .frame(minWidth: YNTheme.Size.hitTarget, minHeight: YNTheme.Size.hitTarget)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(controller.phase == .thinking)
                .accessibilityLabel(micTitle)
                .accessibilityHint("通话中：点一下开始说话，再点一下说完；正在朗读时点一下可打断")

                sideControlButton(
                    symbol: controller.isSpeakerOn ? "speaker.wave.2.fill" : "phone.fill",
                    title: controller.isSpeakerOn ? "扬声器" : "听筒",
                    tint: c.accent,
                    background: c.surface,
                    accessibility: controller.isSpeakerOn ? "当前扬声器，点按切到听筒" : "当前听筒，点按切到扬声器"
                ) {
                    controller.toggleSpeaker()
                }
            }

            Text(micTitle)
                .font(.footnote)
                .foregroundStyle(c.textSecondary)

            if !controller.routeName.isEmpty {
                Text("当前输出：\(controller.routeName)")
                    .font(.caption2)
                    .foregroundStyle(c.textTertiary)
            }

            Toggle(isOn: $controller.isContinuous) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("持续对话")
                        .font(.subheadline)
                        .foregroundStyle(c.textPrimary)
                    Text("读完自动继续听；朗读时开口即可打断")
                        .font(.caption)
                        .foregroundStyle(c.textSecondary)
                }
            }
            .tint(c.accent)
            .padding(.horizontal, YNTheme.Space.md)
            .padding(.vertical, YNTheme.Space.sm)
            .background(c.surface, in: RoundedRectangle(cornerRadius: YNTheme.Radius.container, style: .continuous))
            .padding(.horizontal, YNTheme.Space.md)
            .accessibilityHint("打开后每轮读完会自动回到在听；关闭则每次说话都要点麦克风")

            Button {
                let interrupted = controller.didInterruptTurn
                controller.stop()
                onEnded(interrupted)
                dismiss()
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "phone.down.fill")
                        .font(.title3)
                        .foregroundStyle(c.onAccent)
                        .frame(width: 56, height: 56)
                        .background(c.danger, in: Circle())
                    Text("挂断")
                        .font(.footnote)
                        .foregroundStyle(c.danger)
                }
                .frame(minWidth: YNTheme.Size.hitTarget, minHeight: YNTheme.Size.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("挂断")
        }
    }

    /// 主按钮两侧的小控制（静音 / 扬声器-听筒）。
    private func sideControlButton(symbol: String, title: String, tint: Color,
                                   background: Color, accessibility: String,
                                   action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(tint)
                    .frame(width: 48, height: 48)
                    .background(background, in: Circle())
                Text(title)
                    .font(.caption)
                    .foregroundStyle(YNTheme.palette(scheme).textSecondary)
            }
            .frame(minWidth: YNTheme.Size.hitTarget, minHeight: YNTheme.Size.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibility)
    }

    private var micTitle: String {
        switch controller.phase {
        case .idle: return "点一下开始说话"
        case .listening: return "再点一下说完"
        case .thinking: return "正在想…"
        case .speaking: return "点一下打断，直接说话"
        }
    }

    private var micSymbol: String {
        switch controller.phase {
        case .listening: return "waveform"
        case .speaking: return "mic.fill"
        case .idle, .thinking: return "mic.fill"
        }
    }

    private func micFill(_ c: YNTheme.Palette) -> Color {
        switch controller.phase {
        case .listening: return c.accent
        case .thinking: return c.fill
        case .idle, .speaking: return c.accentSoft
        }
    }

    private func micIcon(_ c: YNTheme.Palette) -> Color {
        switch controller.phase {
        case .listening: return c.onAccent
        case .thinking: return c.textTertiary
        case .idle, .speaking: return c.accent
        }
    }
}
