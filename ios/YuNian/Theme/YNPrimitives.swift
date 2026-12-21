import SwiftUI

/// 视觉原语（v6）。
///
/// # 这一版的原则
///
/// **能用系统组件就不自绘；必须自绘的那几样，全 App 只有一份实现。**
///
/// v5 的问题不是"自绘太多"，是**同一件事在十几个文件里各写了一遍**：
/// 图标块在设置行、抽屉、群设置里是三套尺寸与圆角；
/// 行内标签在搜索页是描边、在设置行是纯文字；
/// 空态在两个页面是自绘大字、在其余二十个页面是 `ContentUnavailableView`；
/// 提示条在会话列表是圆角矩形、在聊天页是胶囊。
/// 单看每一屏都成立，并排就露馅。
///
/// v6 把它们收进这个文件，页面只组装、不再各写一份：
///
/// | 组件 | 替代了什么 |
/// |---|---|
/// | `YNRow` | 设置行 / 头像行 / 通讯录行 / 会话行的**同一种行语言** |
/// | `YNIconTile` | 三处各写一遍的"图标 + 品牌浅底方块" |
/// | `YNBadge` | 描边标签、纯文字徽标、胶囊标签 |
/// | `YNEmptyState` | 自绘空态（v5 用 52pt 细体，违反 T1/T2）→ 包系统 `ContentUnavailableView` |
/// | `YNOptionRow` | 回复语言 / 提示词缓存 / 外观等七八个页面各写一遍的单选行 |
/// | `YNUnreadDot` | 会话行里的未读圆点（含基线对齐） |
///
/// ⚠️ 仍需遵守 `DESIGN.md` §8 的反模式清单：
/// 描边与投影互斥、不用侧边色条、不做渐变文字、不用胶囊标签。

// MARK: - 图标块

/// 图标 + 品牌浅底方块。
///
/// 之前它有三份实现：`YNSettingsRow`（34×34 / 圆角 9）、抽屉动作行
/// （30×30 / 圆角 9）、群设置的删除行（另一套色）。同一类元素三张脸。
/// 现在只有这一份，尺寸走 `YNTheme.Size`。
struct YNIconTile: View {
    let systemName: String
    /// 图标与底块色的语义色。`nil` = 普通入口（品牌色）。
    var tint: Color?
    var size: CGFloat = YNTheme.Size.iconTile

    @Environment(\.colorScheme) private var scheme
    /// 图标块随动态字体长大（HIG："随字号增大缩放有意义的图标"），
    /// 但封顶 1.5× —— 再大就会把列表行撑得比文字还高。
    @ScaledMetric(relativeTo: .body) private var metric: CGFloat = 1

    private var resolvedSize: CGFloat { min(size * metric, size * 1.5) }

    var body: some View {
        let c = YNTheme.palette(scheme)
        let resolved = tint ?? c.accent
        Image(systemName: systemName)
            // 语义字号：符号随动态字体缩放，不写死 pt（**T1**）
            .font(.body.weight(.medium))
            .foregroundStyle(resolved)
            .frame(width: resolvedSize, height: resolvedSize)
            .background(
                RoundedRectangle(cornerRadius: YNTheme.Radius.tile, style: .continuous)
                    .fill(tint == nil ? c.accentSoft : resolved.opacity(0.14))
            )
            .accessibilityHidden(true)
    }
}

// MARK: - 徽标 / 标签

/// 行内文字徽标。
///
/// `.plain`：设置行右侧的状态文字（次级色、无底）。
/// `.tag`：需要"这是个标签"时用 —— **不是胶囊**（胶囊留给真正的按钮），
/// 用系统 `quaternarySystemFill` + 4pt 圆角。
struct YNBadge: View {
    enum Style {
        /// 次级文字、无底 —— 设置行的状态位。
        case plain
        /// 语义色文字（警告 / 危险 / 品牌）。
        case tinted(Color)
        /// 标签：quaternary 底 + 4pt 圆角。
        case tag
    }

    let text: String
    var style: Style = .plain

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = YNTheme.palette(scheme)
        switch style {
        case .plain:
            Text(text)
                .font(.footnote)
                .foregroundStyle(c.textSecondary)
                .monospacedDigit()
        case .tinted(let color):
            Text(text)
                .font(.footnote.weight(.medium))
                .foregroundStyle(color)
                .monospacedDigit()
        case .tag:
            Text(text)
                .font(.caption2.weight(.medium))
                .foregroundStyle(c.textSecondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: YNTheme.Radius.tag, style: .continuous)
                        .fill(Color(uiColor: .quaternarySystemFill))
                )
        }
    }
}

// MARK: - 统一行

/// **全 App 唯一的行语言**（DESIGN.md §7.1 硬约定 3）。
///
/// ```
/// 头像/图标块(44/34) + 标题(body) + 副标题(subheadline/caption)
///                      + 右侧列（时间 / 计数 / 徽标，caption，三级色）
/// ```
///
/// 分隔线从**文字列**起笔（`listRowSeparatorLeading` = 16 + 44 + 12），
/// 由页面层套 `.ynRowSeparator()`（见下），不在这里画线。
struct YNRow: View {

    /// 行的左侧。
    enum Leading {
        /// 图标块（设置 / 动作）
        case icon(String, tint: Color? = nil)
        /// 头像（人）
        case avatar(url: String?, name: String, size: CGFloat = YNTheme.Size.avatarRow)
        /// 裸 SF Symbol（无底）
        case symbol(String, tint: Color? = nil)
        case none
    }

    /// 行的右侧。
    enum Trailing {
        case none
        /// 一段说明文字（caption / caption2，三级色）
        case text(String)
        /// 语义色徽标
        case badge(String, tint: Color? = nil)
        /// 选中对勾
        case checkmark
        /// 未读实心圆点
        case unread
    }

    var leading: Leading = .none
    let title: String
    var subtitle: String?
    /// 标题字重。`nil` = body regular；未读时传 `.semibold`。
    var titleWeight: Font.Weight?
    /// 标题语义色（危险操作传 `c.danger`）。
    var titleTint: Color?
    /// 标题后面的小图标（置顶 / 免打扰）。视觉上它们是"这一行的状态"，
    /// 不是内容，所以用 caption2 + 三级色。
    var titleSymbols: [String] = []
    /// 副标题最多几行。列表行默认 2 行；会话列表要 1 行（预览不换行）。
    var subtitleLineLimit: Int = 2
    /// 副标题字号。默认 `.subheadline`（会话 / 通讯录这类"内容预览"）；
    /// 设置行传 `.caption` —— 那一页每行都有一句说明，15pt 会把整页撑成两倍长。
    var subtitleFont: Font = .subheadline
    /// 整行降一档色（人已被删除 / 功能不可用）。
    var isDimmed = false
    /// 右上角的小字（时间）。
    var topTrailing: String?
    /// 右下角（未读点 / 计数）。
    var trailing: Trailing = .none

    @Environment(\.colorScheme) private var scheme

    private var hasSubtitle: Bool {
        if let subtitle, !subtitle.isEmpty { return true }
        return false
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        HStack(alignment: .center, spacing: YNTheme.Space.md) {
            leadingView(c)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: YNTheme.Space.xs) {
                    Text(title)
                        .font(.body)
                        .fontWeight(titleWeight)
                        .foregroundStyle(isDimmed ? c.textTertiary : (titleTint ?? c.textPrimary))
                        .lineLimit(1)

                    ForEach(titleSymbols, id: \.self) { symbol in
                        Image(systemName: symbol)
                            .font(.caption2)
                            .foregroundStyle(c.textTertiary)
                            .accessibilityHidden(true)
                    }

                    Spacer(minLength: YNTheme.Space.sm)

                    if let topTrailing {
                        Text(topTrailing)
                            .font(.caption)
                            .foregroundStyle(c.textTertiary)
                            .monospacedDigit()
                            // 时间不能被标题挤没：让标题先截断
                            .layoutPriority(1)
                    }

                    // 没有副标题时，右侧列并到标题这一行（否则会多出一行空行）
                    if !hasSubtitle { trailingView(c) }
                }

                if hasSubtitle {
                    HStack(alignment: .firstTextBaseline, spacing: YNTheme.Space.sm) {
                        Text(subtitle ?? "")
                            .font(subtitleFont)
                            .foregroundStyle(c.textSecondary)
                            .lineLimit(subtitleLineLimit)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: YNTheme.Space.sm)

                        trailingView(c)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func leadingView(_ c: YNTheme.Palette) -> some View {
        switch leading {
        case .icon(let name, let tint):
            YNIconTile(systemName: name, tint: tint)
        case .avatar(let url, let name, let size):
            CompanionAvatar(avatarURL: url, name: name, size: size)
        case .symbol(let name, let tint):
            Image(systemName: name)
                .font(.body)
                .foregroundStyle(tint ?? c.textSecondary)
                .frame(width: YNTheme.Size.iconTile)
                .accessibilityHidden(true)
        case .none:
            EmptyView()
        }
    }

    @ViewBuilder
    private func trailingView(_ c: YNTheme.Palette) -> some View {
        switch trailing {
        case .none:
            EmptyView()
        case .text(let text):
            Text(text)
                .font(.caption)
                .foregroundStyle(c.textTertiary)
                .monospacedDigit()
                .layoutPriority(1)
        case .badge(let text, let tint):
            YNBadge(text: text, style: tint.map { .tinted($0) } ?? .plain)
        case .checkmark:
            Image(systemName: "checkmark")
                .font(.body.weight(.semibold))
                .foregroundStyle(c.accent)
                .accessibilityHidden(true)
        case .unread:
            YNUnreadDot()
        }
    }
}

extension View {
    /// 行分隔线从**文字列**起笔（DESIGN.md §7.1 硬约定 3）。
    ///
    /// 调用点原来各写一份 `YNTheme.Space.lg + 44 + YNTheme.Space.md`，
    /// 而且第一页写的是 40 而不是 44 —— 那个 40 就是"三张列表对不齐"的根。
    func ynRowSeparator(leading: CGFloat = YNTheme.Size.rowSeparatorLeading) -> some View {
        alignmentGuide(.listRowSeparatorLeading) { _ in leading }
    }

    /// 统一的行内边距（左边距 16 / 上下 8）。
    func ynRowInsets() -> some View {
        listRowInsets(EdgeInsets(top: YNTheme.Space.sm,
                                 leading: YNTheme.Space.lg,
                                 bottom: YNTheme.Space.sm,
                                 trailing: YNTheme.Space.lg))
    }
}

// MARK: - 未读点

/// 未读实心圆点（信息 App 的做法：圆点，不是数字角标）。
///
/// 数字角标留给 App 图标那种"真正的计数"场景；
/// 列表里的"这条有新的"用圆点 + 名字加粗两者同时出现（**T6** 不只靠颜色）。
struct YNUnreadDot: View {
    var size: CGFloat = YNTheme.Size.unreadDot

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = YNTheme.palette(scheme)
        Circle()
            .fill(c.accent)
            .frame(width: size, height: size)
            // 与预览文字的光学基线对齐：圆点没有基线，
            // `.firstTextBaseline` 会把它推到行顶。
            .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 4 }
            .accessibilityHidden(true)
    }
}

// MARK: - 单选行

/// 单选行：标题 + 一句说明 + 选中对勾。
///
/// 回复语言、提示词缓存、通知、生图、外观……七八个页面都各写了一份
/// 「Button + VStack(标题/说明) + Spacer + checkmark」。现在只有这一份。
struct YNOptionRow: View {
    let title: String
    var subtitle: String?
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = YNTheme.palette(scheme)
        Button(action: action) {
            HStack(spacing: YNTheme.Space.md) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .foregroundStyle(c.textPrimary)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(c.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: YNTheme.Space.sm)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(c.accent)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityLabel(subtitle.map { "\(title)，\($0)" } ?? title)
    }
}

// MARK: - 卡片

/// 内容面容器。
///
/// ⚠️ **只加投影，不加描边** —— `DESIGN.md` 反模式 7 明写
/// "1px 描边 + 大范围软投影同时出现"是幽灵卡片。
/// 需要更强的分层时就换 `surfaceElevated`，不要加第二层阴影。
struct YNCard<Content: View>: View {
    var padding: CGFloat = YNTheme.Space.xl
    var elevated: Bool = false
    var radius: CGFloat = YNTheme.Radius.container
    @ViewBuilder var content: () -> Content

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = YNTheme.palette(scheme)
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(c.surface, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .ynElevation(elevated ? YNTheme.Elevation.raised : YNTheme.Elevation.card)
    }
}

// MARK: - 头像

/// 头像。**全 App 只有一种形状：圆形**（DESIGN.md §7.1 硬约定 2）。
///
/// v5 留着这个包装类型只为了兼容旧调用点；它现在就是 `CompanionAvatar`。
/// `unread` 参数保留但不影响外观 —— 未读由 `YNUnreadDot` 承担。
struct YNAvatarHalo: View {
    let avatarURL: String?
    let name: String
    var size: CGFloat = YNTheme.Size.avatarRow
    var unread: Bool = false

    var body: some View {
        CompanionAvatar(avatarURL: avatarURL, name: name, size: size)
            .clipShape(Circle())
            .accessibilityHidden(true)
    }
}

// MARK: - 空态

/// 空态：**必须有出路**（`DESIGN.md` 反模式：无出路的空态是反模式）。
///
/// v5 的自绘版用了 `Font.system(size: 52, weight: .light)` —— 固定字号（**T1**）
/// 加细体（**T2**），两条硬约束同时违反，而且与另外二十个页面用的
/// `ContentUnavailableView` 是两套东西。现在直接包系统的，
/// 图标、文案、动作区、动态字体、无障碍全由系统负责。
struct YNEmptyState<Actions: View>: View {
    let icon: String
    let title: String
    let message: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: {
            Text(message)
        } actions: {
            actions()
        }
    }
}

extension YNEmptyState where Actions == EmptyView {
    init(icon: String, title: String, message: String) {
        self.init(icon: icon, title: title, message: message) { EmptyView() }
    }
}

// MARK: - 兼容旧调用点

/// 设置行：图标 + 标题 + 一句人话解释 + 右侧状态徽标。
///
/// v6 起它是 `YNRow` 的固定形状（图标块 + 标题 + 说明 + 徽标）——
/// 保留类型名与参数，避免 4 个调用点逐个改。
struct YNSettingsRow: View {
    let icon: String
    let title: String
    let subtitle: String
    var badge: String?
    var badgeTint: Color?
    /// 图标与标题的语义色。`nil` = 普通入口（品牌色）。
    var iconTint: Color?

    var body: some View {
        YNRow(
            leading: .icon(icon, tint: iconTint),
            title: title,
            subtitle: subtitle,
            titleTint: iconTint,
            // 设置行每行都有一句说明：15pt 会把「我」页撑成两倍长，用 caption。
            subtitleFont: .caption,
            trailing: badge.map { .badge($0, tint: badgeTint) } ?? .none
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)。\(subtitle)\(badge.map { "，\($0)" } ?? "")")
    }
}

/// 头像行：与 `YNSettingsRow` 同一套行语言，只是左边换成**人**。
struct YNAvatarRow: View {
    let avatarURL: String?
    let name: String
    let subtitle: String
    var badge: String?
    /// 找不到这个人（角色已被删除）时整行降一档色，
    /// 而不是显示一个空白行。
    var isMissing = false

    var body: some View {
        YNRow(
            leading: .avatar(url: avatarURL, name: isMissing ? "" : name,
                             size: YNTheme.Size.iconTile),
            title: name,
            subtitle: subtitle,
            subtitleFont: .caption,
            isDimmed: isMissing,
            trailing: badge.map { .badge($0) } ?? .none
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name)。\(subtitle)\(badge.map { "，\($0)" } ?? "")")
    }
}
