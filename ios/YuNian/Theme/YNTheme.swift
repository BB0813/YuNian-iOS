import SwiftUI
import UIKit

/// 予念 iOS · 设计 token（v6「墨与紫」）。
///
/// # 一句话的设计方向
///
/// **系统原生骨架 + 一条冷紫识别线。**
/// 骨架（列表、分组、导航、材质、字体、无障碍）全部交给系统；
/// 予念只留三样自己的东西：**一张带色度的画布**、**一个品牌 tint**、
/// **聊天气泡与抽屉这两处系统没有的面**。其余一律系统语义色。
///
/// # v6 相对 v5 改了什么（为什么）
///
/// | 改动 | 原因 |
/// |---|---|
/// | 删掉 `Display` 里所有 `Font.system(size:)` 固定字号 | **T1**：固定字号破坏动态字体。显示级标题改用语义字号 + 字重 |
/// | 删掉 `weight(.light)` 的一切用法（含页头大标题） | **T2**：HIG 明令禁止 Light/Thin/UltraLight。v5 给自己开的"显示级例外"与 `APPLE-DESIGN-CONSTRAINTS.md` 冲突，按该文档 §4「冲突时以本文档为准」取消 |
/// | `accentSoft` / 图标底块从"运行时 opacity"改成**不透明动态色** | 反模式 6「用透明度伪造层级」；且 opacity 在增强对比度下不可控 |
/// | 新增 `Size`（头像 / 图标块 / 热区）一组尺寸 token | v5 只有间距与圆角，头像尺寸在三个页面各写一个数（44 / 30 / 26 散落各处），是漂移的源头 |
/// | 新增 `Motion` 的 Reduce Motion 感知入口 | v5 的动画常量由每个调用点自己 `reduceMotion ? nil : …` 判断，十几处各写一遍 |
///
/// # 依据
/// `ios/APPLE-DESIGN-CONSTRAINTS.md`（验收标准）与 `ios/APPLE-HIG-DATA.md`（官方数值）。
enum YNTheme {

    // MARK: - 颜色

    /// 系统语义色包装。
    ///
    /// 用 `Color(uiColor:)` 而不是硬编码 hex：系统会在浅/深色、
    /// 增强对比度、降低透明度时自动给出正确的值 —— 代码里不判断 `colorScheme`。
    struct Palette {
        let background: Color
        let backgroundElevated: Color

        let surface: Color
        let surfaceElevated: Color
        /// 次要块（思考过程、内联提示）—— 用 `tertiarySystemFill`，
        /// **不要**把 `surface` 降透明度当次要块（反模式 6）。
        let fill: Color
        let separator: Color

        let textPrimary: Color
        let textSecondary: Color
        let textTertiary: Color

        let accent: Color
        let onAccent: Color
        /// 品牌色的**不透明**浅底（图标块、选中行底、命中高亮）。
        let accentSoft: Color
        /// 品牌色的更浅一档（分组头里的强调、极轻的提示底）。
        let accentFaint: Color
        /// 第二强调 —— 保留 API 以免大范围改动，但**等于 accent**。
        ///
        /// 旧版用蜜琥珀承担"情感与注意"，那是自造色板的一部分。
        /// 系统 App 不会有第二个强调色；未读/提醒用系统角标（红）表达。
        let warm: Color
        let warmSoft: Color

        let success: Color
        let warning: Color
        let danger: Color

        /// 画布渐变的两端。
        let canvasTop: Color
        let canvasBottom: Color

        /// 用户气泡底色（深色中性，不是品牌紫）。
        let userBubble: Color
        /// 用户气泡上的文字。
        let onUserBubble: Color

        /// 画布光源 —— 保留 API，v6 不再有。
        let canvasGlow: Color
        let canvasGlowWarm: Color
    }

    /// 深色（值来自系统动态色，浅深自动切换）。
    static var dark: Palette { systemPalette }
    /// 浅色（同上）。
    static var light: Palette { systemPalette }

    /// 系统语义色解析结果。
    ///
    /// ⚠️ 逐项赋值而不是一次性构造：成员一多，单表达式会让
    /// Swift 类型检查超时（"unable to type-check in reasonable time"）。
    static var systemPalette: Palette {
        let accent = brandAccent
        let groupedBG = Color(uiColor: .systemGroupedBackground)
        let secondaryGrouped = Color(uiColor: .secondarySystemGroupedBackground)
        let tertiaryGrouped = Color(uiColor: .tertiarySystemGroupedBackground)
        let sep = Color(uiColor: .separator)
        let primary = Color(uiColor: .label)
        let secondary = Color(uiColor: .secondaryLabel)
        let tertiary = Color(uiColor: .tertiaryLabel)
        let soft = accentSoftColor
        let faint = accentFaintColor

        return Palette(
            background: groupedBG,
            backgroundElevated: secondaryGrouped,
            surface: secondaryGrouped,
            surfaceElevated: tertiaryGrouped,
            fill: Color(uiColor: .tertiarySystemFill),
            separator: sep,
            textPrimary: primary,
            textSecondary: secondary,
            textTertiary: tertiary,
            accent: accent,
            onAccent: .white,
            accentSoft: soft,
            accentFaint: faint,
            warm: accent,
            warmSoft: soft,
            success: Color(uiColor: .systemGreen),
            warning: Color(uiColor: .systemOrange),
            danger: Color(uiColor: .systemRed),
            canvasTop: canvasTopColor,
            canvasBottom: canvasBottomColor,
            userBubble: userBubbleColor,
            onUserBubble: .white,
            canvasGlow: .clear,
            canvasGlowWarm: .clear
        )
    }

    /// 按 colorScheme 取 palette。
    ///
    /// 参数保留（调用点很多），但**不再使用** —— 系统动态色自己会适配。
    static func palette(_ scheme: ColorScheme) -> Palette { systemPalette }

    // MARK: - 予念自己的三个颜色

    /// 品牌色 —— 唯一自定义色，只用于**可点元素 / 选中态 / 主按钮**。
    ///
    /// iOS 允许 App 有自己的 tint。深色下提亮一档，否则同一饱和度在深底上发暗。
    static let brandAccent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.66, green: 0.55, blue: 0.98, alpha: 1)  // #A98CFA
            : UIColor(red: 0.49, green: 0.36, blue: 0.90, alpha: 1)  // #7C5CE6
    })

    /// 品牌浅底 —— **不透明**动态色（不是 `brandAccent.opacity(0.12)`）。
    ///
    /// ## 为什么不用 opacity
    /// `opacity` 是运行时混合：叠在什么底上就混出什么色，
    /// 增强对比度（Increase Contrast）打开时系统不会替你调它。
    /// 这里在 trait 闭包里按「品牌色 × 底色」预先算出一个**不透明**结果，
    /// 并在 `UIAccessibility.isDarkerSystemColorsEnabled` 时加深一档 ——
    /// 图标块、选中行底、命中高亮全走这一个 token。
    static let accentSoftColor = Color(uiColor: UIColor { traits in
        blend(brand: brandComponents(traits),
              over: traits.userInterfaceStyle == .dark ? darkBase : lightBase,
              ratio: boost(traits, traits.userInterfaceStyle == .dark ? 0.22 : 0.12))
    })

    /// 品牌更浅一档（分组头强调、极轻提示底）。
    static let accentFaintColor = Color(uiColor: UIColor { traits in
        blend(brand: brandComponents(traits),
              over: traits.userInterfaceStyle == .dark ? darkBase : lightBase,
              ratio: boost(traits, traits.userInterfaceStyle == .dark ? 0.12 : 0.06))
    })

    /// 画布上端：比系统分组底**亮一档**的冷紫白。
    static let canvasTopColor = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.075, green: 0.070, blue: 0.100, alpha: 1)   // #13121A
            : UIColor(red: 0.925, green: 0.910, blue: 0.969, alpha: 1)   // #ECE8F7
    })

    /// 画布下端：更接近白，页面越往下越亮（内容重心在下）。
    static let canvasBottomColor = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.043, green: 0.040, blue: 0.060, alpha: 1)   // #0B0A0F
            : UIColor(red: 0.961, green: 0.949, blue: 0.984, alpha: 1)   // #F5F2FB
    })

    /// 用户气泡：深色中性（带一点紫，和品牌色同族但不抢戏）。
    static let userBubbleColor = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.400, green: 0.370, blue: 0.500, alpha: 1)   // #665E80
            : UIColor(red: 0.200, green: 0.180, blue: 0.245, alpha: 1)   // #332E3E
    })

    // MARK: - 颜色合成（不透明）

    private static let lightBase = UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1)
    private static let darkBase = UIColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 1)

    private static func brandComponents(_ traits: UITraitCollection) -> UIColor {
        UIColor(red: traits.userInterfaceStyle == .dark ? 0.66 : 0.49,
                green: traits.userInterfaceStyle == .dark ? 0.55 : 0.36,
                blue: traits.userInterfaceStyle == .dark ? 0.98 : 0.90,
                alpha: 1)
    }

    /// `accentSoft` / `accentFaint` 的合成。
    ///
    /// 增强对比度（Increase Contrast）打开时多混一档，保证浅底上仍能分辨。
    /// 判据取 trait 集合里的 `accessibilityContrast`（iOS 13+ 的官方入口），
    /// 不读 `UIAccessibility` 的全局开关 —— 后者在动态色闭包里不可靠。
    private static func boost(_ traits: UITraitCollection, _ ratio: CGFloat) -> CGFloat {
        traits.accessibilityContrast == .high ? min(ratio * 1.6, 0.4) : ratio
    }

    /// 把品牌色按 `ratio` 混到 `base` 上，返回**不透明**结果。
    private static func blend(brand: UIColor,
                              over base: UIColor,
                              ratio: CGFloat) -> UIColor {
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

    // MARK: - 间距（4pt 基网）

    enum Space {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        /// 页面左右边距
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 28
        static let section: CGFloat = 40
        /// 发丝线
        static let hairline: CGFloat = 0.5
    }

    // MARK: - 尺寸（v6 新增）

    /// **DESIGN.md §7.1 硬约定 1「头像只有一个尺寸族」**的落地处。
    /// 任何页面要用头像/图标块/热区，都从这里取，不要写字面量 ——
    /// 三个页面各写一个数就是"同一个人三张不同大小的脸"的成因。
    enum Size {
        /// 列表行头像（会话 / 通讯录 / 群成员）
        static let avatarRow: CGFloat = 44
        /// 抽屉里的头像
        static let avatarDrawer: CGFloat = 30
        /// 聊天页说话人头像
        static let avatarSpeaker: CGFloat = 26
        /// 个人卡头像（设置页顶部）
        static let avatarProfile: CGFloat = 60
        /// 新会话开场的大头像
        static let avatarHero: CGFloat = 72

        /// 列表行里的图标块
        static let iconTile: CGFloat = 34
        /// 抽屉里的图标块（比列表小一档，因为抽屉面板窄）
        static let iconTileCompact: CGFloat = 30

        /// 最小命中区（HIG C4）
        static let hitTarget: CGFloat = 44
        /// 裸图标按钮的命中区
        static let hitTargetCompact: CGFloat = 36

        /// 未读圆点
        static let unreadDot: CGFloat = 8
        /// 列表行分隔线的起笔位置 = 左边距 + 头像 + 行内间距
        static var rowSeparatorLeading: CGFloat { Space.lg + avatarRow + Space.md }
    }

    // MARK: - 圆角
    //
    // 数值取自 iOS 27 UI Kit 的组件规格：卡片 10、按钮 12、
    // 气泡 18、输入框 20、Sheet 10。

    enum Radius {
        /// 最外层容器（卡片、弹层）
        static let container: CGFloat = 10
        /// 容器内元素（同心：外径 − 内边距，下限 6）
        static func inner(container: CGFloat = container, inset: CGFloat) -> CGFloat {
            max(container - inset, 6)
        }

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
        /// 主按钮
        static let button: CGFloat = 12
        /// 搜索框
        static let search: CGFloat = 10
    }

    // MARK: - 字体
    //
    // **全部语义字号**（HIG：iOS 正文 17pt，最小 11pt）。
    // 禁止 `Font.system(size:)` 排任何正文或标题（**T1**），
    // 禁止 Light / Thin / UltraLight（**T2**）—— v6 已把这条从"有例外"改回"无例外"。

    enum TextStyle {
        /// 页头大标题（HIG Large Title = 34pt Regular）
        static let pageTitle = Font.largeTitle
        static let title = Font.title2.weight(.semibold)
        static let headline = Font.headline
        static let body = Font.body
        static let callout = Font.callout
        static let subheadline = Font.subheadline
        static let footnote = Font.footnote
        static let caption = Font.caption
        static let caption2 = Font.caption2
        /// Tab 标签 —— 系统语义字号，不写死
        static let tabLabel = Font.caption2.weight(.medium)
        /// 等宽数字（时间、计数）—— 避免数字跳动
        static func monoNumber(_ base: Font) -> Font { base.monospacedDigit() }
    }

    // MARK: - 无障碍

    /// **A1**：`Reduce Transparency` 为真时，半透明背景必须变不透明。
    static func adaptiveAlpha(_ alpha: Double, reduceTransparency: Bool) -> Double {
        reduceTransparency ? 1.0 : alpha
    }
}

// MARK: - 阴影

/// ⚠️ 遵守反模式：**描边与投影不同时出现**。
///
/// 系统 App 几乎不用自定义投影 —— 分层靠 `systemGroupedBackground`
/// 与 `secondarySystemGroupedBackground` 的色差。这里保留极轻的一档，
/// 只给"浮在内容之上"的元素（抽屉面板、输入栏）。
extension YNTheme {
    enum Elevation {
        struct Spec {
            let color: Color
            let radius: CGFloat
            let y: CGFloat
            var x: CGFloat = 0
        }

        /// 内容面：系统列表本身不投影，这里给 0 效果（保留 API）
        static let card = Spec(color: .clear, radius: 0, y: 0)
        /// 悬浮块：极轻
        static let raised = Spec(color: .black.opacity(0.08), radius: 8, y: 2)
        /// 抽屉面板：向右投影（抽屉从左推进来，光从右上来）
        static let drawer = Spec(color: .black.opacity(0.18), radius: 22, y: 0, x: 10)
        /// 助手气泡：极淡的中性投影。
        ///
        /// 画布是带色度的浅紫，白气泡与它几乎同亮度，没有投影就看不出边界。
        static let bubble = Spec(color: .black.opacity(0.05), radius: 6, y: 1)
        static func glow(_ color: Color, radius: CGFloat = 12) -> Spec {
            Spec(color: .clear, radius: 0, y: 0)
        }
    }
}

// MARK: - 动效

extension YNTheme {
    enum Motion {
        /// iOS 系统动画节奏
        static let spring = Animation.spring(response: 0.35, dampingFraction: 0.85)
        static let quick = Animation.easeOut(duration: 0.25)

        /// **A2**：`Reduce Motion` 为真时返回 `nil` —— 调用点写
        /// `withAnimation(YNTheme.Motion.enter(reduceMotion)) { … }`，
        /// `nil` 即"直接终态"，不需要每处再写一遍三元表达式。
        static func enter(_ reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : quick
        }

        /// 列表逐个入场的延迟。
        ///
        /// ⚠️ 只给**首屏第一组**用；上限写死 0.24s。
        static func entryDelay(_ index: Int, step: Double = 0.03, cap: Double = 0.24) -> Double {
            min(Double(index) * step, cap)
        }
    }
}

extension View {
    /// 套一层高度（与描边互斥）。
    func ynElevation(_ spec: YNTheme.Elevation.Spec) -> some View {
        shadow(color: spec.color, radius: spec.radius, x: spec.x, y: spec.y)
    }
}

// MARK: - Color(hex:)

extension Color {
    /// 由 `0xRRGGBB` 构造（不含 alpha；需要透明处用 `.opacity`）。
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0
        )
    }
}
