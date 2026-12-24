import SwiftUI
import UIKit
import AVFoundation

/// 群聊里的表情气泡。
///
/// # 为什么单独一个视图
///
/// 单聊的表情在 `ChatView` 里靠 `ChatViewModel.stickerImages` 预解析整屏，
/// 群聊页没有那个 view model —— 也不该为了一个表情把那一整套搬过来。
/// 这里按需加载：`LazyVStack` 只构造可见行，`task` 也只对可见行跑。
///
/// # 失败必须说出来
/// 表情有三种失败：库里没这条、文件丢了、id 对不上。一个沉默的占位符
/// 会把三件事混成"表情坏了"，而这三种的修法完全不同
/// （重新导入 / 重新导入 / 备份恢复导致的 id 变化）。所以原因直接写在气泡里。
struct GroupStickerBubble: View {

    let entryId: Int64
    let database: YuNianDatabase?
    let colors: YNTheme.Palette
    let isUser: Bool

    @State private var image: UIImage?
    @State private var failure: String?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 132, maxHeight: 132)
                    .accessibilityLabel("表情")
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Label("表情", systemImage: "face.smiling")
                        .font(.body)
                        .foregroundStyle(isUser ? colors.onAccent : colors.textPrimary)
                    if let failure {
                        Text(failure)
                            .font(.caption2)
                            .foregroundStyle(colors.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .task(id: entryId) { load() }
    }

    private func load() {
        guard let model = StickerBubbleModel(entryId: entryId, database: database) else {
            failure = "表情库里没有这一条（可能已被删除）"
            return
        }
        guard let loaded = model.image else {
            failure = "表情文件不在本地（多半没导入）"
            return
        }
        image = loaded
        failure = nil
    }
}

/// 群聊里的图片气泡。
///
/// 数据来源是 `message_bodies.linkString`（文件名或历史绝对路径），
/// 与单聊的装载路径共用 `AppPaths.attachmentURL(forLink:)` ——
/// 两处各写一份解析的话，"部分图片能看、部分看不到"这种问题会查很久。
struct GroupImageBubble: View {

    let link: String
    let caption: String
    let colors: YNTheme.Palette
    let isUser: Bool
    /// 点开全屏。传原始字节而不是 `UIImage`：保存时要原图，重编码会掉质量。
    let onTap: (Data) -> Void

    @State private var data: Data?
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image, let data {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 220, maxHeight: 260)
                    .clipShape(RoundedRectangle(cornerRadius: YNTheme.Radius.bubbleImage,
                                                style: .continuous))
                    .onTapGesture { onTap(data) }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(caption == MessageProtocol.imageFallbackText
                                        ? "图片" : "图片，\(caption)")
                    .accessibilityHint("点按全屏查看")
            } else {
                // 文件读不到时**保留配文**：至少还知道这里曾有张图、旁边写了什么。
                VStack(alignment: .leading, spacing: 2) {
                    Text(caption)
                        .font(.body)
                        .foregroundStyle(isUser ? colors.onAccent : colors.textPrimary)
                    Text("图片文件不在这台设备上（iCloud 未下载或被清理）")
                        .font(.caption2)
                        .foregroundStyle(colors.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .task(id: link) { load() }
    }

    private func load() {
        guard let url = AppPaths.attachmentURL(forLink: link) else {
            return
        }
        guard let raw = try? Data(contentsOf: url), let loaded = UIImage(data: raw) else {
            return
        }
        data = raw
        image = loaded
    }
}

/// 群聊里的语音气泡（第 293 轮，群内语音消息）。
///
/// 与单聊 `ChatView.audioBubble` 同一套观感：宽度随时长增长、播放时图标变暂停、
/// 进度细线跟着走；播放器共用 `VoiceMessagePlayer`，同一时刻只播一条。
///
/// 数据来源同样是 `message_bodies.linkString`，经 `AppPaths.attachmentURL(forLink:)`
/// 解析 —— 与图片、与单聊的装载路径只有这一份规则。
///
/// 文件读不到时**保留 `[语音]` 占位并说明原因**：一条无声的空气泡比占位更困惑。
struct GroupAudioBubble: View {

    let messageId: Int64
    let link: String
    let colors: YNTheme.Palette
    let isUser: Bool
    @ObservedObject var voicePlayer: VoiceMessagePlayer

    @State private var url: URL?
    @State private var duration: TimeInterval?
    @State private var missing = false

    /// 群聊消息的库行 id 是 Int64，用带前缀的字符串当播放器键，
    /// 与单聊的 UUID 键不会撞。
    private var playerKey: String { "group-\(messageId)" }
    private var isPlaying: Bool { voicePlayer.playingKey == playerKey }

    var body: some View {
        Group {
            if let url {
                audioButton(url: url)
            } else if missing {
                VStack(alignment: .leading, spacing: 2) {
                    Text(MessageProtocol.audioFallbackText)
                        .font(.body)
                        .foregroundStyle(isUser ? colors.onAccent : colors.textPrimary)
                    Text("语音文件不在这台设备上（iCloud 未下载或被清理）")
                        .font(.caption2)
                        .foregroundStyle(colors.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .task(id: link) { load() }
    }

    private func audioButton(url: URL) -> some View {
        let seconds = max(1, Int((duration ?? 0).rounded()))
        let width = min(200, 62 + CGFloat(min(seconds, 60)) * 2.3)
        let tint = isUser ? colors.onAccent : colors.accent

        return Button {
            voicePlayer.toggle(key: playerKey, url: url)
        } label: {
            HStack(spacing: YNTheme.Space.sm) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(tint)

                ZStack(alignment: .leading) {
                    Capsule().fill(tint.opacity(0.22)).frame(height: 3)
                    if isPlaying {
                        GeometryReader { geo in
                            Capsule()
                                .fill(tint)
                                .frame(width: geo.size.width * voicePlayer.progress, height: 3)
                        }
                        .frame(height: 3)
                    }
                }
                .frame(maxWidth: .infinity)

                Text("\(seconds)\u{2033}")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(tint.opacity(0.85))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(width: width)
            .background(isUser ? colors.userBubble : colors.surface,
                        in: RoundedRectangle(cornerRadius: YNTheme.Radius.bubble,
                                             style: .continuous))
            .ynElevation(isUser ? YNTheme.Elevation.card : YNTheme.Elevation.bubble)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("语音消息 \(seconds) 秒")
    }

    private func load() {
        guard let resolved = AppPaths.attachmentURL(forLink: link),
              FileManager.default.fileExists(atPath: resolved.path) else {
            url = nil
            missing = true
            return
        }
        url = resolved
        duration = (try? AVAudioPlayer(contentsOf: resolved))?.duration
        missing = false
    }
}
