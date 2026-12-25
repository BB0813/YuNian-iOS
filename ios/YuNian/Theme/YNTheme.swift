import SwiftUI
import UIKit

/// 予念 iOS · 设计 token（v7「系统原生 · 一条松石青识别线」）。
///
/// # 一句话的设计方向
///
/// **骨架 100% 交给系统；自有面只剩一条识别色。**
/// 列表、分组、导航、标签栏、工具栏、材质、字体、无障碍 —— 全部交给系统。
/// 予念自己只留三样：**一条 accent 色族**、**聊天气泡**、**设置行图标块**。
///
/// # accent 色族怎么算出来的
///
/// 每个值都按 WCAG 2.x 的对比度公式实算过（不是"约""达标"），实测表在
/// `ios/DESIGN.md` §1.3。选取规则：
///
/// - **浅色下压深**（`#0B534D`）：浅底上同样的饱和度会看不清；
/// - **深色下提亮**（`#4FD1C5`）：深底上同样的饱和度会发暗；
/// - **增强对比度另给一套**（`#05413C` / `#99F6E4`）：HIG `color` 要求
///   增强对比档"提供明显更高的视觉区分度"，所以不是简单地把常规值调亮/调暗。
/// - `accentFill` 是**唯一允许配白字的底色**（用户气泡、填充型按钮）。
///   深色下它的白字恰好 7.00:1 —— 这是数学上限：白字对比度 × 对纯黑的
///   对比度恒为 21，两者不可同时抬高（详见 `DESIGN.md` §1.3 的说明）。
///
/// # 依据
///
/// `ios/APPLE-DESIGN-CONSTRAINTS.md`（验收标准）与 `ios/DESIGN.md`（自主决策）。
/// 每条"为什么"都指向 `ios/_apple-docs/hig-2026-12-25.md` 里的逐字原文。
enum YNTheme {

    // MARK: - 颜色

    /// 系统语义色包装 + 唯一的品牌色族。
    ///
    /// 用 `Color(uiColor:)` 而不是硬编码 hex：系统会在浅/深色、
    /// 增强对比度、降低透明度时自动给出正确的值 —— 代码里不判断 `colorScheme`。
    struct Palette {
        /// 页面底色（列表页）。
        let background: Color
        /// 卡片 / 行底色。
        let surface: Color
        /// 次要块（思考过程、内联提示、图标块之外的浅块）。
        let fill: Color
        let separator: Color

        let textPrimary: Color
        let textSecondary: Color
        let textTertiary: Color

        /// 品牌色：文字、符号、选中态、链接、图标块里的符号。
        let accent: Color
        /// 品牌色的**填充态**：唯一允许配 `onAccent`（白字）的底色。
        /// 用户气泡、填充型按钮用它 —— 别的色不配白字。
        let accentFill: Color
        /// 压在 `accentFill` 上的文字色（恒为白）。
        let onAccent: Color
        /// 品牌色的**不透明浅底**：图标块底、选中行底、定位高亮。
        let accentSoft: Color

        let success: Color
        let warning: Color
        let danger: Color
    }

    /// 系统语义色解析结果。
    ///
    /// ⚠️ 逐项赋值而不是一次性构造：成员一多，单表达式会让
    /// Swift 类型检查超时（"unable to type-check in reasonable time"）。
    static var systemPalette: Palette {
        Palette(
            background: Color(uiColor: .systemGroupedBackground),
            surface: Color(uiColor: .secondarySystemGroupedBackground),
            fill: Color(uiColor: .tertiarySystemFill),
            separator: Color(uiColor: .separator),
            textPrimary: Color(uiColor: .label),
            textSecondary: Color(uiColor: .secondaryLabel),
            textTertiary: Color(uiColor: .tertiaryLabel),
            accent: accentColor,
            accentFill: accentFillColor,
            onAccent: .white,
            accentSoft: accentSoftColor,
            success: Color(uiColor: .systemGreen),
            warning: Color(uiColor: .systemOrange),
            danger: Color(uiColor: .systemRed)
        )
    }

    /// 按 colorScheme 取 palette。
    ///
    /// 参数保留（调用点很多），但**不使用** —— 系统动态色自己会适配。
    static func palette(_ scheme: ColorScheme) -> Palette { systemPalette }

    // MARK: - 予念自己的颜色

    /// 品牌色 —— 文字 / 符号 / 选中态 / 链接。
    ///
    /// 浅色 `#0B534D`、深色 `#4FD1C5`，增强对比度另给一套
    /// （`#05413C` / `#99F6E4`）。实测对比度见 `DESIGN.md` §1.3。
    static let accentColor = Color(uiColor: UIColor { traits in
        UIColor(hex: accentHex(traits))
    })

    /// 填充态品牌色 —— 用户气泡、填充型按钮的底色。
    ///
    /// **与 `accent` 分开的原因**：深色下 `accent` 是亮青（当文字用），
    /// 亮青上压白字只有 1.87:1 —— 读不了。填充态必须是**深**青，
    /// 白字才有 ≥ 4.5:1（深色下取到 7.00:1）。
    static let accentFillColor = Color(uiColor: UIColor { traits in
        UIColor(hex: accentFillHex(traits))
    })

    /// 品牌浅底 —— 图标块底、选中行底、定位高亮。
    ///
    /// **不透明**：把 accent 按 12% 预先混进行底色（增强对比度时 19.2%），
    /// 而不是运行时 `.opacity(0.12)`。运行时透明度在增强对比度下不可控，
    /// 而且它与系统 fill 叠出来的脏色无法预测。
    static let accentSoftColor = Color(uiColor: UIColor { traits in
        let base = UIColor.secondarySystemGroupedBackground.resolvedColor(with: traits)
        return blend(brand: UIColor(hex: accentHex(traits)),
                     over: base,
                     ratio: softRatio(traits))
    })

    // MARK: - 颜色的取值表

    /// 品牌色：浅 / 深 / 增强对比浅 / 增强对比深。
    private static func accentHex(_ traits: UITraitCollection) -> UInt32 {
        if traits.userInterfaceStyle == .dark {
            return traits.accessibilityContrast == .high ? 0x99F6E4 : 0x4FD1C5
        }
        return traits.accessibilityContrast == .high ? 0x05413C : 0x0B534D
    }

    /// 填充态品牌色：浅 / 深 / 增强对比浅 / 增强对比深。
    ///
    /// 深色的两档取同一个值：白字对比度 × 对纯黑对比度恒为 21，
    /// 白字要 7:1 就只能让对黑恰好 3:1，没有再抬的余地
    /// （`DESIGN.md` §1.3 有完整推导）。
    private static func accentFillHex(_ traits: UITraitCollection) -> UInt32 {
        if traits.userInterfaceStyle == .dark {
            return 0x0E645D
        }
        return traits.accessibilityContrast == .high ? 0x05413C : 0x0B534D
    }

    /// 浅底混合比例。
    ///
    /// 浅色 12%、深色 22%：深色底本身已经很暗，混少了看不出"这是一块底"。
    /// 增强对比度时 ×1.6（浅 19.2% / 深 35.2%）——
    /// 实测 accent 压在其上仍有 8.10 / 4.79，都 ≥ 4.5。
    private static func softRatio(_ traits: UITraitCollection) -> CGFloat {
        let base = traits.userInterfaceStyle == .dark ? 0.22 : 0.12
        return traits.accessibilityContrast == .high ? base * 1.6 : base
    }

    /// 把品牌色按 `ratio` 混到 `base` 上，返回**不透明**结果。
    private static func blend(brand: UIColor, over base: UIColor, ratio: CGFloat) -> UIColor {
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        var sr: CGFloat = 0, sg: CGFloat = 0, sb: CGFloat = 0, sa: CGFloat = 0
        brand.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        base.getRed(&sr, green: &sg, blue: &sb, alpha: &sa)
        let k = ratio
        return UIColor(red: sr + (br - sr) * k,
                       green: sg + (bg - sg) * k,
                       blue: sb + (bb - sb) * k,
                       alpha: 1)
    }

    // MARK: - 投影
    //
    // v7：**内容层一律不投影**（气泡、卡片、图标块都靠系统背景色差分层）。
    // 自绘投影至此全部清空 —— 内容层不需要它，而它一旦存在就会被滥用
    // （"给这张卡加点层次" 是投影被加回来的最常见理由）。
    //
    // ⚠️ 描边与投影不同时出现 —— 要分层就选其中一个。

    // MARK: - 聊天气泡底色

    /// 对方气泡底色：中性灰（`systemGray5`）按 `ratio` 与**页面底色**混合。
    ///
    /// ## 为什么不是运行时 `.opacity()`
    ///
    /// v6 是 `surface.opacity(0.62)` —— 运行时透明度叠在什么底上就混出什么色，
    /// 增强对比度下不可控，而且底色一变观感就变。
    /// v7 预先混好：柔和 = 纯中性灰，半磨砂 = 混 18% 页面底，轻玻璃 = 混 38% 页面底。
    ///
    /// 实测值见 `DESIGN.md` §1.3。
    ///
    /// - Parameter ratio: 保留气泡色的比例（1 = 纯灰，越小越透）。
    static func assistantBubbleColor(ratio: Double) -> Color {
        Color(uiColor: UIColor { traits in
            let page = UIColor.systemBackground.resolvedColor(with: traits)
            return blend(brand: UIColor.systemGray5.resolvedColor(with: traits),
                         over: page,
                         ratio: ratio)
        })
    }

    /// 压在 `accentFill` 上的文字色（恒为白）。
    static let onAccentColor = Color.white

    /// 正文色（`label`）。
    static let primaryTextColor = Color(uiColor: .label)

    /// 页面底色（聊天页是 `systemBackground`；列表页是分组底色）。
    static let pageBackgroundColor = Color(uiColor: .systemBackground)

    // MARK: - 间距（4pt 基网）

    enum Space {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        /// 页面左右边距
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 28
        /// 发丝线
        static let hairline: CGFloat = 0.5
    }

    // MARK: - 尺寸

    /// **DESIGN.md §7.1 硬约定 1「头像只有一个尺寸族」**的落地处。
    /// 任何页面要用头像/图标块/热区，都从这里取，不要写字面量 ——
    /// 同一个角色在三处出现三种尺寸，就是"同一个人三张脸"的成因。
    ///
    /// ⚠️ v6 的文档写着这条硬约定，代码里却有 **7 种**头像尺寸
    /// （26 / 28 / 30 / 44 / 60 / 72 / 76），逐个写死。
    /// v7 收成四档语义：行 44 / 紧凑 30 / 资料 60 / 开场 72。
    enum Size {
        /// 列表行头像（会话 / 通讯录 / 群成员）
        static let avatarRow: CGFloat = 44
        /// 紧凑头像（群成员选择行、聊天页说话人头像）
        static let avatarCompact: CGFloat = 30
        /// 设置页顶部个人卡
        static let avatarProfile: CGFloat = 60
        /// 新会话开场大头像
        static let avatarHero: CGFloat = 72
        /// 列表行里的图标块
        static let iconTile: CGFloat = 34
        /// 最小命中区（HIG buttons / accessibility）
        static let hitTarget: CGFloat = 44
        /// 未读圆点
        static let unreadDot: CGFloat = 8
        /// 列表行分隔线的起笔位置 = 左边距 + 头像 + 行内间距
        static var rowSeparatorLeading: CGFloat { Space.lg + avatarRow + Space.md }
    }

    // MARK: - 圆角
    //
    // 数值取自 iOS 组件规格：卡片 10、图标块 8、气泡 18、输入框 20。
    // 嵌套在容器里的圆角用 `ConcentricRectangle`（见 APPLE-DESIGN-CONSTRAINTS S1），
    // 这里给的是**独立形状**的固定值。

    enum Radius {
        /// 最外层容器（卡片、弹层）
        static let container: CGFloat = 10
        /// 图标块 / 小方块
        static let tile: CGFloat = 8
        /// 行内标签（不是胶囊 —— 胶囊留给真正的按钮）
        static let tag: CGFloat = 4
        /// 气泡主体圆角
        static let bubble: CGFloat = 18
        /// 气泡"尾巴"那一角的圆角（同组只有最后一条收窄）
        static let bubbleTail: CGFloat = 5
        /// 气泡内的图片圆角
        static let bubbleImage: CGFloat = 14
        /// 内联提示 / 思考过程块
        static let notice: CGFloat = 12
        /// 输入框圆角
        static let composer: CGFloat = 20
    }

    // MARK: - 动效
    //
    // 只保留有信息意义的动效（PRODUCT.md「Every motion communicates state」、
    // HIG motion「avoid adding motion to UI interactions that occur frequently」）。

    enum Motion {
        /// 状态切换
        static let quick = Animation.easeOut(duration: 0.25)

        /// **A2**：`Reduce Motion` 为真时返回 `nil` —— 调用点写
        /// `withAnimation(YNTheme.Motion.enter(reduceMotion)) { … }`，
        /// `nil` 即"直接终态"，不需要每处再写一遍三元表达式。
        static func enter(_ reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : quick
        }
    }
}

// MARK: - 颜色工具

extension UIColor {
    /// 由 `0xRRGGBB` 构造不透明色（仅供主题层内部使用）。
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: 1
        )
    }
}
