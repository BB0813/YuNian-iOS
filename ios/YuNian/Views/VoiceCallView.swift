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

    @StateObject private var controller: VoiceCallController

    init(companionId: Int64, environment: AppEnvironment) {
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
                Spacer(minLength: YNTheme.Space.lg)
                transcriptArea(c)
                Spacer(minLength: YNTheme.Space.lg)
                controls(c)
            }
            .padding(.horizontal, YNTheme.Space.xl)
            .padding(.top, YNTheme.Space.xxl)
            .padding(.bottom, YNTheme.Space.lg)
        }
        .onAppear { controller.start() }
        .onDisappear { controller.stop() }
    }

    // MARK: - 头部

    private func header(_ c: YNTheme.Palette) -> some View {
        VStack(spacing: YNTheme.Space.sm) {
            Image(systemName: "person.fill")
                .font(.largeTitle)
                .foregroundStyle(c.accent)
                .frame(width: 84, height: 84)
                .background(c.accentSoft, in: Circle())
                .accessibilityHidden(true)

            Text(controller.companionName)
                .font(.title2.weight(.semibold))
                .foregroundStyle(c.textPrimary)

            Text(phaseTitle)
                .font(.subheadline)
                .foregroundStyle(c.textSecondary)
                .accessibilityLabel("通话状态：\(phaseTitle)")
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
            .frame(maxHeight: 220)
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
        VStack(spacing: YNTheme.Space.lg) {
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

            Text(micTitle)
                .font(.footnote)
                .foregroundStyle(c.textSecondary)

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
                controller.stop()
                dismiss()
            } label: {
                VStack(spacing: 6) {
                    Image(systemName: "phone.down.fill")
                        .font(.title3)
                        .foregroundStyle(c.onAccent)
                        .frame(width: 60, height: 60)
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
