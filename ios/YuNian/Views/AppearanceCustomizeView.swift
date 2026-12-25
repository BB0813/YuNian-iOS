import SwiftUI

/// 聊天外观（第 270 轮）。
///
/// 页面骨架照 Aru 的主题页：
///
/// ```
/// 对话                     ← 副标题（小、灰）
/// 外观                     ← 大标题
/// ┌──────────────────────┐
/// │ 外观 │ 气泡 │ 文字    │  ← 分段标签
/// └──────────────────────┘
///   实时预览（会用当前值渲染）
///   圆润度              18        ← 左标签 · 右数值
///   ──────●─────────
/// ```
///
/// 三个刻意的取舍：
/// - **实时预览放在最上面**：调滑杆时眼睛不用来回跳。
/// - **每行右边永远显示当前数值**：只说「圆润度」而不给数，
///   用户不知道自己在第几档，也没法复现"上次那个刚好"的位置。
/// - **配色不在这里**：见 `ChatAppearance` 的注释（第 260 轮的结论）。
struct AppearanceCustomizeView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var appearance: ChatAppearance = .default
    @State private var tab: Tab = .bubble
    @State private var notice: String?

    enum Tab: String, CaseIterable, Identifiable {
        case bubble, text
        var id: String { rawValue }
        var title: String { self == .bubble ? "气泡" : "文字" }
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header(c)
                preview(c)
                tabPicker(c)

                switch tab {
                case .bubble:
                    bubbleControls(c)
                case .text:
                    textControls(c)
                }

                if let notice {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(c.textSecondary)
                }

                resetRow(c)
            }
            .padding(.horizontal, 20)
            // 底部留够：这个 App 的 tab 栏是**浮动胶囊**，会盖住内容。
            // 40 不够 —— 实测「宽度」选择器与「恢复默认」被压掉一半。
            .padding(.bottom, 120)
        }
        .navigationBarTitleDisplayMode(.inline)
        .tint(c.accent)
        .onAppear(perform: load)
    }

    // MARK: - 页头

    /// Aru 的「副标题 + 大标题」——
    /// 副标题说的是"这是谁的设置"（协作者 / 对话），大标题才是这一页的名字。
    private func header(_ c: YNTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("对话")
                .font(.footnote)
                .foregroundStyle(c.textSecondary)
            Text("外观")
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(c.textPrimary)
        }
        .padding(.top, 8)
    }

    /// 分段标签。Aru 的「外观 / 精调 / 布局 / 气泡 / 思考流光 / 方案」有六段，
    /// 予念目前只有气泡与文字两类可调，摆六段会有一半是空页 —— 两段就够。
    private func tabPicker(_ c: YNTheme.Palette) -> some View {
        Picker("", selection: $tab) {
            ForEach(Tab.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    // MARK: - 实时预览

    /// 用**当前值**画两条样例气泡。
    ///
    /// 文案刻意选两种长度：一句话和一段话 —— 短句能看出圆角，
    /// 长段能看出宽度上限与行距。
    private func preview(_ c: YNTheme.Palette) -> some View {
        VStack(spacing: 10) {
            HStack {
                Spacer(minLength: 0)
                Text("今天几点见面？")
                    .font(.body)
                    .foregroundStyle(c.onAccent)
                    .padding(.horizontal, 14 * appearance.paddingScale)
                    .padding(.vertical, 10 * appearance.paddingScale)
                    .background(c.accent, in: previewShape(isUser: true))
                    .frame(maxWidth: previewMaxWidth, alignment: .trailing)
            }

            HStack {
                Text("下午三点吧。我提前十分钟到，先把靠窗那个位置占上。")
                    .font(.body)
                    .foregroundStyle(c.textPrimary)
                    .padding(.horizontal, 14 * appearance.paddingScale)
                    .padding(.vertical, 10 * appearance.paddingScale)
                    .background(YNTheme.assistantBubbleColor(ratio: appearance.material.assistantOpacity),
                                in: previewShape(isUser: false))
                    .frame(maxWidth: previewMaxWidth, alignment: .leading)
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 12)
        .background(c.fill,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// 预览气泡的圆角。与聊天页 `MessageBubble.bubbleShape` 同一口径 ——
    /// 这里和那里对不上的话，用户调完回聊天页会发现"跟预览不一样"。
    private func previewShape(isUser: Bool) -> UnevenRoundedRectangle {
        let normal = appearance.cornerRadius
        let tail = min(5.0, normal / 3)
        // 只有朝说话人那一侧的下角收窄（用户右下、助手左下），与聊天页一致。
        return UnevenRoundedRectangle(
            topLeadingRadius: normal,
            bottomLeadingRadius: isUser ? normal : tail,
            bottomTrailingRadius: isUser ? tail : normal,
            topTrailingRadius: normal,
            style: .continuous
        )
    }

    private var previewMaxWidth: CGFloat {
        // 预览区在页内还有 20+12 的边距，按比例折算，让观感与聊天页一致。
        let screen = UIScreen.main.bounds.width - 64
        return screen * appearance.width.fraction
    }

    // MARK: - 气泡控制

    private func bubbleControls(_ c: YNTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            label("材质", c)

            Picker("", selection: binding(\.material)) {
                ForEach(ChatAppearance.Material.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)

            sliderRow("圆润度",
                      value: binding(\.cornerRadius),
                      range: ChatAppearance.cornerRange,
                      display: "\(Int(appearance.cornerRadius))",
                      c: c)

            sliderRow("鼓胀",
                      value: binding(\.paddingScale),
                      range: ChatAppearance.paddingRange,
                      display: String(format: "%.0f%%", appearance.paddingScale * 100),
                      c: c)

            sliderRow("浮起感",
                      value: binding(\.lift),
                      range: ChatAppearance.liftRange,
                      display: String(format: "%.0f%%", appearance.lift * 100),
                      c: c)

            label("宽度", c)
            Picker("", selection: binding(\.width)) {
                ForEach(ChatAppearance.Width.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)

            Text("短句让对话看起来更像来回聊天；分段接近满宽，适合长回复。")
                .font(.caption)
                .foregroundStyle(c.textTertiary)
        }
    }

    // MARK: - 文字控制

    /// 字号现在**跟随系统的动态字体**。
    ///
    /// v6 这里原本指向「我 → 外观与字号」（四档字号 + 预览）。
    /// v7 删掉了那一页 —— HIG dark-mode Q2：
    /// 「Avoid offering an app-specific appearance setting.」
    /// App 自己的字号档会让用户要多调一处设置，还以为 App 没跟随系统。
    ///
    /// 现在只剩一句说明：要去哪里改。
    private func textControls(_ c: YNTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("字号跟随系统的「设置 → 辅助功能 → 显示与文字大小 → 更大字体」。")
                .font(.subheadline)
                .foregroundStyle(c.textSecondary)
            Text("这里只管气泡的形状与宽度 —— 两处的改动互不影响。")
                .font(.caption)
                .foregroundStyle(c.textTertiary)
        }
    }

    // MARK: - 复位

    private func resetRow(_ c: YNTheme.Palette) -> some View {
        Button {
            appearance = .default
            persist()
            notice = "已恢复默认外观"
        } label: {
            Text("恢复默认")
                .font(.subheadline)
                .foregroundStyle(c.accent)
        }
    }

    // MARK: - 组件

    private func label(_ text: String, _ c: YNTheme.Palette) -> some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(c.textPrimary)
    }

    /// 左标签 · 右数值 · 下面一根滑杆 —— Aru 每一行都是这个结构。
    ///
    /// 右边**永远显示数值**：只说名字不给数，用户没法复现"上次那个刚好"的位置。
    private func sliderRow(_ title: String,
                           value: Binding<Double>,
                           range: ClosedRange<Double>,
                           display: String,
                           c: YNTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(c.textPrimary)
                Spacer()
                Text(display)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(c.textSecondary)
            }
            Slider(value: value, in: range) { editing in
                // 只在松手时落库：拖动过程中每帧写一次 4 个键毫无意义。
                if !editing { persist() }
            }
            .tint(c.accent)
        }
    }

    // MARK: - 绑定

    /// 带落库的绑定：改值 → 夹范围 → 存 → 刷新提示。
    private func binding<Value>(_ keyPath: WritableKeyPath<ChatAppearance, Value>) -> Binding<Value> {
        Binding(
            get: { appearance[keyPath: keyPath] },
            set: { newValue in
                appearance[keyPath: keyPath] = newValue
                persist()
            }
        )
    }

    private func load() {
        guard let repo = environment.apiConfigs else { return }
        appearance = ChatAppearance.load(from: repo)
    }

    private func persist() {
        // 先夹再存：手滑设成 200 的圆角会让气泡变成一整个圆。
        appearance = appearance.clamped()
        guard let repo = environment.apiConfigs else { return }
        do {
            try appearance.save(to: repo)
            notice = nil
        } catch {
            notice = "保存失败，本次改动不会保留"
        }
    }
}
