import SwiftUI

/// 页面外壳、提示条与聊天页共用块（v6）。
///
/// # 为什么要抽这一层
///
/// 打开任何一个二级页，开头是同一段四行：
///
/// ```swift
/// .listStyle(.insetGrouped)
/// .scrollContentBackground(.hidden)
/// .background(YNCanvas())
/// .navigationTitle("")
/// .navigationBarTitleDisplayMode(.inline)
/// .ynNavAnchor("页名")
/// .tint(c.accent)
/// ```
///
/// 三十多个页面各写一遍的后果不是"啰嗦"，是**漂移**：
/// 有的页面漏了 `.scrollContentBackground(.hidden)`（画布被系统灰底盖掉）、
/// 有的漏了 `.ynNavAnchor`（滚走后导航栏空着）、有的把 `.tint` 写成别的色。
/// 现在合成一个 `ynPage(anchor:)`，页面只说"我叫什么名字"。
///
/// 提示条同理：会话列表用圆角矩形、聊天页用胶囊、群聊用另一种圆角，
/// 同一个 App 三种"我刚才做了什么"的形状。现在只有 `YNToast`。

// MARK: - 页面外壳

extension View {

    /// 二级页统一外壳。
    ///
    /// - Parameter anchor: 页头滚走后接进导航栏的页名；`nil` = 一级页
    ///   （页头常驻，不接管）。
    ///
    /// 内部按顺序做四件事：系统列表样式 → 让出画布 → 导航栏不画重复标题 →
    /// 页名锚点 + 品牌 tint。**不要**在页面里再写一遍这几行。
    ///
    /// 列表样式固定 `.insetGrouped` —— 全 App 没有第二种列表样式
    /// （`DESIGN.md` §7.1 硬约定 3「列表只有一种行语言」）。
    func ynPage(anchor: String?) -> some View {
        modifier(YNPageChrome(anchor: anchor))
    }

    /// 只统一"列表样式 + 画布 + inline 标题栏 + tint"，**不碰导航标题、不加锚点**。
    ///
    /// 给导航栏标题必须常显的页面用（目前只有群设置页：它的导航栏标题同时是
    /// 「保存并退出」这个动作的上下文，页头滚走后也不能被页名换掉）。
    func ynListCanvas() -> some View {
        modifier(YNListCanvasChrome())
    }
}

private struct YNListCanvasChrome: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let c = YNTheme.palette(scheme)
        content
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(YNCanvas())
            .navigationBarTitleDisplayMode(.inline)
            .tint(c.accent)
    }
}

private struct YNPageChrome: ViewModifier {
    let anchor: String?

    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let c = YNTheme.palette(scheme)
        let base = content
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(YNCanvas())
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .tint(c.accent)
        return Group {
            if let anchor {
                base.ynNavAnchor(anchor)
            } else {
                base
            }
        }
    }
}

/// 页头行：`YNPageHeader` + 它在 `List` 里必须带的那三个行修饰符。
///
/// 之前每个页面都写：
///
/// ```swift
/// YNPageHeader(kicker: "AI 能力", title: "提示词缓存")
///     .listRowSeparator(.hidden)
///     .listRowBackground(Color.clear)
///     .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 8, trailing: 4))
/// ```
///
/// 四个数字也是各写各的（有的页面写 `top: 4`、有的写 `top: 2`）。
struct YNPageHeaderRow: View {
    let kicker: String?
    let title: String
    var subtitle: String?

    var body: some View {
        YNPageHeader(kicker: kicker, title: title, subtitle: subtitle)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: YNTheme.Space.xs,
                                      leading: YNTheme.Space.xs,
                                      bottom: YNTheme.Space.sm,
                                      trailing: YNTheme.Space.xs))
    }
}

// MARK: - 结果提示行

/// 一条"刚才那一下的结果"（保存成功 / 失败原因）。
///
/// 十七个页面各写了同一段：
///
/// ```swift
/// if let notice {
///     Section { Text(notice).font(.caption).foregroundStyle(c.textSecondary) }
/// }
/// ```
///
/// 差异只在色（次级 / 警告）与有没有固定尺寸。收成这一个之后，
/// "结果提示"在全 App 只有一种长相。
struct YNNoticeSection: View {
    let text: String?
    /// `nil` = 次级色（普通结果）；传 `c.warning` / `c.danger` 表示这是失败。
    var tint: Color?

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let text, !text.isEmpty {
            let c = YNTheme.palette(scheme)
            Section {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(tint ?? c.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - 提示条

/// 一条会自己消失的提示。
///
/// **形状只有一种**：系统 `.regularMaterial` + 连续圆角。
/// 它是"刚才那一下的结果"，不是通知、不是按钮 —— 所以不用胶囊
/// （胶囊在本 App 里只留给真正的按钮）。
struct YNToast: View {
    let text: String

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = YNTheme.palette(scheme)
        Text(text)
            .font(.footnote)
            .foregroundStyle(c.textPrimary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                .regularMaterial,
                in: RoundedRectangle(cornerRadius: YNTheme.Radius.notice, style: .continuous)
            )
            .accessibilityAddTraits(.isStaticText)
    }
}

extension View {
    /// 底部提示条（自动消失）。
    ///
    /// `text` 是 `Binding<String?>`：写进去就显示，`duration` 秒后自己清回 `nil`。
    /// 调用点**不需要**再写 `.task { sleep; notice = nil }` —— 那一段在十几个页面
    /// 里各写了一遍，有的不清、有的清了但不判断值有没有变。
    func ynToast(_ text: Binding<String?>,
                 alignment: Alignment = .bottom,
                 duration: Double = 3,
                 padding: CGFloat = 24) -> some View {
        overlay(alignment: alignment) {
            if let value = text.wrappedValue {
                YNToast(text: value)
                    .padding(.bottom, alignment == .bottom ? padding : 0)
                    .padding(.top, alignment == .top ? padding : 0)
                    .transition(.opacity)
                    .id(value)
                    .task(id: value) {
                        try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
                        guard text.wrappedValue == value else { return }
                        withAnimation(.easeIn(duration: 0.25)) {
                            text.wrappedValue = nil
                        }
                    }
            }
        }
    }

    /// 只读提示条（调用点自己管生命周期 —— 例如它由 ViewModel 的两个字段拼出来）。
    func ynToast(text: String?,
                 alignment: Alignment = .bottom,
                 padding: CGFloat = 24) -> some View {
        overlay(alignment: alignment) {
            if let text {
                YNToast(text: text)
                    .padding(.bottom, alignment == .bottom ? padding : 0)
                    .padding(.top, alignment == .top ? padding : 0)
                    .transition(.opacity)
                    .id(text)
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

// MARK: - 思考过程块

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
/// 用主色的低透明度而不是 `surfaceElevated`：骨架属于"占位内容"，
/// 而画布与卡片底只差一两级，浅色下**完全看不见** ——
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
