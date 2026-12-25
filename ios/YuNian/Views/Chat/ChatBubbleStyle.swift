import SwiftUI

/// 气泡的几何与配色 —— 单聊与群聊**共用**这一份（v7）。
///
/// ## 为什么抽出来
///
/// v6 里两套气泡各写各的：单聊走 `ChatAppearance`（圆角 / 内边距 / 宽度可调），
/// 群聊写死圆角 18、内边距 14×10、宽度 72%。于是：
///
/// - 同一个 App 里两种气泡形状与宽度不同，并排看能看出是两套设计；
/// - 用户在「气泡外观」里调了圆角，**群里不变** —— 设置说"改气泡"，
///   却只对一半对话生效。
///
/// 现在两边都从这里取几何与颜色：设置对两者同时生效。
///
/// ## 形状规则
///
/// 同组消息里只有**最后一条**朝说话人一侧收窄（"尾巴"），
/// 用以区分"这是上一段的最后一句"。尾巴半径跟着主圆角走，
/// 但有上限 —— 圆角调到 24 时尾巴仍是 8 左右，否则"收窄"这个线索会消失。
///
/// ## 配色
///
/// - **用户气泡**：`accentFill` 底 + `onAccent`（白）字。
///   深色下 accentFill 是深青（`#0E645D`）—— 亮青压白字只有 1.87:1，读不了。
/// - **对方气泡**：中性灰（`systemGray5`）与页面底色按材质档**预先混合**，
///   不再用运行时 `.opacity()`。
/// - 两者**都不投影**：靠底色分主次（Messages 语言）。
struct ChatBubbleStyle {

    /// 用户调的气泡外观（圆角 / 内边距 / 宽度 / 材质）。
    let appearance: ChatAppearance
    /// 这一条是不是用户自己说的。
    let isUser: Bool
    /// 这一条是不是同组里的最后一条（决定要不要画尾巴）。
    let isLastOfGroup: Bool
    /// 页面底色（对方气泡的混合基准）。
    let pageBackground: Color

    /// 主圆角。
    var cornerRadius: CGFloat { CGFloat(appearance.cornerRadius) }

    /// 尾巴半径：跟着主圆角走，但不超过主圆角的 1/3。
    private var tailRadius: CGFloat {
        min(CGFloat(YNTheme.Radius.bubbleTail), cornerRadius / 3)
    }

    /// 气泡形状（四角可能不同）。
    ///
    /// ⚠️ 用户的气泡在**右下**收角，对方在**左下** ——
    /// 朝说话人那一侧，跟真人说话时的气泡方向一致。
    var shape: some Shape {
        UnevenRoundedRectangle(
            topLeadingRadius: cornerRadius,
            bottomLeadingRadius: isUser ? cornerRadius : (isLastOfGroup ? tailRadius : cornerRadius),
            bottomTrailingRadius: isUser ? (isLastOfGroup ? tailRadius : cornerRadius) : cornerRadius,
            topTrailingRadius: cornerRadius,
            style: .continuous
        )
    }

    /// 底色。
    var fill: Color {
        isUser
            ? YNTheme.accentFillColor
            : YNTheme.assistantBubbleColor(ratio: appearance.material.assistantOpacity)
    }

    /// 文字色。
    var textColor: Color {
        isUser ? YNTheme.onAccentColor : YNTheme.primaryTextColor
    }

    /// 内边距倍率（图片/表情等视觉内容自己收边，不吃文字的气泡内边距）。
    func contentPadding(hasVisualContent: Bool) -> EdgeInsets {
        let horizontal = hasVisualContent ? 4 : 14 * appearance.paddingScale
        let vertical = hasVisualContent ? 4 : 10 * appearance.paddingScale
        return EdgeInsets(top: vertical, leading: horizontal, bottom: vertical, trailing: horizontal)
    }

    /// 气泡最大宽度（占屏宽的比例）。
    ///
    /// 用屏幕宽度折算：聊天气泡永远在整宽列表里，容器宽度是屏幕宽度减掉
    /// 左右内边距，两者差 32pt —— 折算进去更准确。
    func maxWidth(screenWidth: CGFloat) -> CGFloat {
        (screenWidth - 32) * appearance.width.fraction
    }
}
