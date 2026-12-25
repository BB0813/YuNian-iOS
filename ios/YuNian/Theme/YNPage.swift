import SwiftUI

/// 页面外壳与共用块（v7）。
///
/// # v7 相对 v6 改了什么
///
/// | v6 | v7 | 为什么 |
/// |---|---|---|
/// | `ynPage(anchor:)`：隐藏系统底色 + 自绘页头 + 导航栏锚点 | `ynPage()`：只做 `.insetGrouped` + 系统大标题 + tint | HIG toolbars Q1「Use a large title to help people stay oriented」；自绘页头与锚点是在解决系统已经解决的问题 |
/// | `ynListCanvas()`：另一种外壳（画布 + inline 标题） | 删 | 全 App 只剩一种外壳 —— 两种外壳是「同一契约两处维护」的典型 |
/// | `YNToast` / `.ynToast(_:)`：浮在内容之上、自动消失 | 删 | HIG accessibility Q1「Minimize use of time-boxed interface elements. … Prefer dismissing views with an explicit action.」 |
/// | `YNNoticeSection(text:)`：不可关的提示行 | `YNNoticeSection(text: Binding<String?>)`：内联状态行，带关闭按钮 | 同一件事（"刚才那一下的结果"）全 App 只有一种形态，且必须能显式关掉 |
///
/// # 为什么「结果提示」不自动消失
///
/// 自动消失的提示对用辅助技术的用户是负担 —— HIG accessibility Q1 写得很直白：
/// 「Views and controls that auto-dismiss on a timer can be problematic for people who
/// need longer to process information」。所以 v7 的状态行**不设定时器**：
/// 它一直留在原地，直到用户关掉它、或下一次操作替换掉它的内容。

// MARK: - 页面外壳

extension View {

    /// 二级页统一外壳。
    ///
    /// 只做四件事：**系统列表样式**、**系统大标题**、**页面名**、**品牌 tint**。
    /// 页面名由这里给 —— 系统大标题会随滚动折叠成 inline 标题，
    /// 不需要自绘页头，也不需要导航栏锚点
    /// （HIG toolbars Q1：large title 会自己 transition）。
    ///
    /// ```swift
    /// List { … }
    ///     .ynPage("模型渠道")
    /// ```
    ///
    /// `title` 传 `nil` = 页面自己另有标题（`.navigationTitle` 在别处）。
    func ynPage(_ title: String? = nil) -> some View {
        modifier(YNPageChrome(title: title))
    }
}

private struct YNPageChrome: ViewModifier {
    let title: String?
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .listStyle(.insetGrouped)
            // ⚠️ **不设** `.navigationBarTitleDisplayMode`。
            //
            // 系统的默认值 `.automatic` 恰好就是我们要的：
            // 导航栈的**根页**用大标题（滚走时折叠成 inline），
            // **push 进去的**详情页用 inline（系统「设置」里每一层都是这样）。
            //
            // 在这里强制 `.large` 会让所有二级页都顶着大标题 ——
            // 而 HIG toolbars Q1 说的「large title 随滚动折叠」是**根页**的行为。
            .tint(YNTheme.palette(scheme).accent)
            .modifier(YNPageTitle(title: title))
    }
}

/// 有标题才设标题 —— 避免和页面自己的 `.navigationTitle` 打架
/// （两个 modifier 同时给标题时，谁生效取决于 SwiftUI 的合并顺序，
/// 那是不该依赖的东西）。
private struct YNPageTitle: ViewModifier {
    let title: String?

    func body(content: Content) -> some View {
        if let title {
            content.navigationTitle(title)
        } else {
            content
        }
    }
}

// MARK: - 结果提示行

/// 一条"刚才那一下的结果"（保存成功 / 失败原因）。
///
/// **形态只有这一种**（v7 删掉了浮在内容之上的 toast）：
/// 内联在列表里，**不自动消失**，带一个显式的关闭按钮。
///
/// - `text` 是 `Binding<String?>`：`nil` 或空串 = 不显示。
///   传绑定而不是 `String?`，是为了让"关掉"这件事有地方可写 ——
///   自动消失的提示没有关闭按钮，而 HIG 要求用显式动作关闭。
/// - `tint`：`nil` = 次级文字；传 `warning` / `danger` 表示这是失败。
///
/// 十七个页面各写一遍提示行时，差异只有"颜色"，其余全一样 ——
/// 所以它收在这里，页面只管把文字塞进来。
struct YNNoticeSection: View {
    /// 要显示的文字。`nil` 或空串 = 不显示这一行。
    @Binding var text: String?
    /// `nil` = 次级色（普通结果）；传 `warning` / `danger` = 失败。
    var tint: Color?

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let value = text, !value.isEmpty {
            let c = YNTheme.palette(scheme)
            Section {
                HStack(alignment: .firstTextBaseline, spacing: YNTheme.Space.sm) {
                    // T6：图标 + 文字，不只靠颜色。
                    Image(systemName: tint == nil ? "checkmark.circle" : "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(tint ?? c.accent)
                        .accessibilityHidden(true)

                    Text(value)
                        .font(.footnote)
                        .foregroundStyle(tint ?? c.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: YNTheme.Space.sm)

                    Button {
                        text = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(c.textTertiary)
                            .frame(width: YNTheme.Size.hitTarget,
                                   height: YNTheme.Size.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭提示")
                }
            }
        }
    }
}

// MARK: - 内联提示块

/// 聊天流里的内联提示（失败 / 需要注意）。
///
/// **不用 modal alert**：iMessage 的发送失败也是内联的（"Not Delivered"），
/// 弹窗会打断整个对话 —— 而这条错误往往只是一句"还没配 API"。
/// 这里给：图标（**T6** 不只靠颜色）+ 文字 + 可选的一个动作 + 可选的关闭。
struct YNInlineNotice: View {
    enum Kind {
        case warning
        case info
        case error

        var symbol: String {
            switch self {
            case .warning: return "exclamationmark.triangle.fill"
            case .info: return "info.circle.fill"
            case .error: return "xmark.octagon.fill"
            }
        }
    }

    let text: String
    var kind: Kind = .warning
    /// 主动作（"重试"）。`nil` = 不出现。
    /// `accessibilityLabel` 为 `nil` 时读屏读 `label`。
    var action: (label: String, accessibilityLabel: String?, perform: () -> Void)?
    /// 关闭按钮。`nil` = 不出现（不可忽略的提示不给关闭）。
    var onDismiss: (() -> Void)?

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = YNTheme.palette(scheme)
        HStack(alignment: .top, spacing: YNTheme.Space.sm) {
            Image(systemName: kind.symbol)
                .font(.footnote)
                .foregroundStyle(tint(c))
                .accessibilityHidden(true)

            Text(text)
                .font(.footnote)
                .foregroundStyle(c.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let action {
                Button(action: action.perform) {
                    Text(action.label)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(c.accent)
                        .frame(minWidth: YNTheme.Size.hitTarget,
                               minHeight: YNTheme.Size.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(action.accessibilityLabel ?? action.label)
            }

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(c.textSecondary)
                        .frame(width: YNTheme.Size.hitTarget,
                               height: YNTheme.Size.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
            }
        }
        .padding(.leading, YNTheme.Space.md)
        .padding(.vertical, YNTheme.Space.xs)
        .background(
            c.fill,
            in: RoundedRectangle(cornerRadius: YNTheme.Radius.notice, style: .continuous)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("提示：\(text)")
    }

    private func tint(_ c: YNTheme.Palette) -> Color {
        switch kind {
        case .warning: return c.warning
        case .info: return c.accent
        case .error: return c.danger
        }
    }
}

// MARK: - 思考过程

/// 思考过程（单聊 / 群聊 / 已落地 / 过程态 —— 全部这一个实现）。
///
/// ## 层级原则：过程必须比内容**安静**
/// 底色用系统 `tertiarySystemFill`（不是把卡片色降透明度 —— 那样叠在分组底色上
/// 会混出脏色），字号降到 `.caption`，图标与箭头统一三级色。
/// 目标是让它读起来像**附注**，而不是一条消息。
struct YNReasoningBlock: View {
    let text: String
    @Binding var isExpanded: Bool
    var title: String = "思考过程"

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = YNTheme.palette(scheme)
        DisclosureGroup(isExpanded: $isExpanded) {
            Text(text)
                .font(.caption)
                .foregroundStyle(c.textTertiary)
                .textSelection(.enabled)
                .padding(.top, YNTheme.Space.sm)
        } label: {
            Label(title, systemImage: "brain")
                .font(.caption.weight(.medium))
                .foregroundStyle(c.textTertiary)
        }
        .tint(c.textTertiary)
        .padding(.horizontal, YNTheme.Space.md)
        .padding(.vertical, YNTheme.Space.sm)
        .background(
            RoundedRectangle(cornerRadius: YNTheme.Radius.notice, style: .continuous)
                .fill(c.fill)
        )
        .accessibilityLabel(isExpanded ? "收起\(title)" : "展开\(title)")
    }
}

// MARK: - 骨架屏

/// 聊天页首次读历史时的骨架条。
///
/// 用主色的低透明度而不是卡片色：骨架属于"占位内容"，
/// 而系统分组底色与卡片底只差一两级，浅色下**完全看不见** ——
/// "正在读历史"就会表现成一片空白，比不画骨架更糟。
struct YNChatSkeleton: View {
    var rows: Int = 3

    var body: some View {
        VStack(spacing: YNTheme.Space.sm) {
            ForEach(0..<rows, id: \.self) { index in
                HStack {
                    if index == 1 { Spacer(minLength: 72) }
                    RoundedRectangle(cornerRadius: YNTheme.Radius.bubbleImage, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                        .frame(width: index == 0 ? 210 : 150,
                               height: index == rows - 1 ? 64 : 48)
                    if index != 1 { Spacer(minLength: 72) }
                }
            }
        }
        .padding(.top, YNTheme.Space.md)
        .padding(.horizontal, YNTheme.Space.lg)
        .accessibilityHidden(true)
    }
}
