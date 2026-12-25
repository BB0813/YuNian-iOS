import SwiftUI

/// 头像 —— 全 App 唯一的头像实现（v7）。
///
/// # 为什么放在 `Theme/`
///
/// v6 里它住在 `Views/ChatView.swift`，于是「行语言」组件（`Theme/YNPrimitives.swift`）
/// 要去引用一个聊天页里的私有类型 —— 依赖方向是反的。
/// v7 把它挪进主题层：`Theme/` 不依赖 `Views/`，`Views/` 依赖 `Theme/`。
///
/// # 形状与尺寸只有一套
///
/// - **形状恒为圆形**（`DESIGN.md` §7.1 第 2 条）。圆角方块只允许出现在"图标"上。
/// - **尺寸取自 `YNTheme.Size`**（§7.1 第 1 条）。同一个角色在列表行、聊天气泡旁、
///   个人卡里不能是三张不同大小的脸。
/// - 加载中的占位用 `accentSoft` 底 + `accent` 字 —— 灰圆在一屏里出现三四次时，
///   整屏就像未加载完的骨架屏。
struct CompanionAvatar: View {
    let avatarURL: String?
    let name: String
    var size: CGFloat = YNTheme.Size.avatarRow

    var body: some View {
        // ⚠️ 顺序很重要：先 `frame` 定尺寸，再 `scaledToFill`，
        // 最后 `clipShape`。若把 `scaledToFill` 写在 `frame` 之前，
        // 图片会按原始尺寸（这里是 1080×1033）撑开，再被 `frame` 裁掉——
        // 在列表行里表现为"头像区域是空的"，而 `UIImage(named:)` 明明返回了图片。
        Group {
            if let asset = AvatarResolver.assetName(for: avatarURL) {
                Image(asset)
                    .resizable()
                    .scaledToFill()
            } else if let remote = AvatarResolver.remoteURL(for: avatarURL) {
                AsyncImage(url: remote) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .contentShape(Circle())
        .accessibilityHidden(true)
    }

    private var placeholder: some View {
        Circle()
            .fill(YNTheme.accentSoftColor)
            .overlay {
                Text(String(name.prefix(1)))
                    .font(.headline)
                    .foregroundStyle(YNTheme.accentColor)
            }
    }
}
