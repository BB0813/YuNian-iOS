import SwiftUI

/// 左侧抽屉「走廊」—— 借 Aru 的主入口结构（第 272 轮，第 283 轮重做视觉）。
///
/// # Aru 的走廊里有什么
///
/// 汉堡按钮在会话列表左上角，拉开后是一列：新建 / 群聊（带计数）/
/// 协作者列表（每人带「N 个对话」）/ 左下角设置。
///
/// # 予念为什么不是照搬一张清单
///
/// 予念已经有底栏三个 tab（予念 / 通讯录 / 我），抽屉如果再把同样的东西列一遍
/// 就是重复入口 —— 用户面对两套导航会犹豫该点哪个。
///
/// 所以这里的取舍是：**抽屉只放"跨 tab 的快捷动作"**，不复制 tab 本身：
///
/// | 抽屉项 | 去向 | 为什么放在抽屉 |
/// |---|---|---|
/// | 新建对话 | 通讯录 | 从会话列表到"选一个人"要跨 tab，抽屉是最短路径 |
/// | 角色列表 | 直接进某个会话 | 常用会话一键直达，不用先回列表再点 |
/// | 设置 | 我 | 从任何地方两步到设置 |
///
/// 换句话说：**底栏管"我在哪一类"，抽屉管"我要马上做这件事"**。
///
/// # 第 283 轮：从"一张贴纸"改成"一块面板"
///
/// 上一版在真机截图上是**一块没有厚度的色块**：贴在屏幕中间偏上，
/// 右边是硬边，下面空掉三分之二，左边还漏出半截被压暗的「对话」大标题。
/// 四个具体毛病：
///
/// 1. **面板不带厚度** —— 和它盖住的页面是同一个"平面"，读者分不出谁在上面。
///    现在：白色 `surface` 面板 + 向右投影，形成明确的层。
/// 2. **内容全部挤在顶部**，下半屏空白 —— 看起来像没做完。
///    现在：设置钉在底部（Aru 的走廊也是左下角），中间是唯一可滚的区域。
/// 3. **没有关闭控件**，只能戳右边那 20% 的遮罩。
///    现在：右上角一个 ×，遮罩照旧可点。
/// 4. **行是裸符号 + 裸文字**，和系统设置页一个样，没有"面"。
///    现在：图标给底色方块（`accentSoft`），行距按 4pt 基网。
struct CorridorDrawer: View {

    /// 角色行（名字 + 会话条数）。会话列表已经算好了，直接传进来，不重复查库。
    let rows: [ConversationRepository.ConvRow]
    /// 打开某个角色的会话。
    var onOpenConversation: (Int64) -> Void
    /// 新建对话（跳通讯录选人）。
    var onNewConversation: () -> Void
    /// 打开设置（跳「我」）。
    var onOpenSettings: () -> Void
    /// 打开群聊列表（第 276 轮）。
    var onOpenGroups: () -> Void
    /// 去通讯录看全部角色（第 283 轮：替换掉原来那句不可点的「还有 N 个」）。
    var onOpenContacts: () -> Void = {}
    /// 点 × 或选中某项后关闭。
    var onClose: () -> Void

    @Environment(\.colorScheme) private var scheme

    /// 抽屉里最多列几个角色。
    ///
    /// 抽屉是"马上要做的事"，不是第二份通讯录 —— 超过就交给「全部」。
    /// 6 个也保证小屏（SE 级）不溢出：面板从状态栏铺到 home 指示条，
    /// 中间那段是可滚的，但一进来不该就需要滚。
    private let maxRows = 6

    var body: some View {
        let c = YNTheme.palette(scheme)
        // ZStack 而不是 `.background(...)`：面板底要**铺到屏幕物理边缘**
        // （状态栏后面、home 指示条后面），而内容仍要留在安全区内。
        // 底走 `ignoresSafeArea`，内容什么都没加 —— 安全区自然生效。
        ZStack(alignment: .topLeading) {
            // 面板底：**从上到下淡出**，而不是一整块纯白。
            //
            // 抽屉里的条目是"稀有"的（三五个角色 + 两三个动作），
            // 纯白面板会让下半屏变成一块空荡荡的白板，像没做完。
            // 渐变到 `background` 后，空白那一段自然读成"面板的底"，
            // 而不是"还没填内容的槽"；底部的设置行落在这层浅底上，
            // 也就有了"页脚"的位置感。
            // 渐变分两段：上半段纯白（内容区），过 45% 之后才开始往下沉。
            // 这样"内容 / 页脚"两段的分界不靠一根线，靠明度缓慢递进 ——
            // 中间那块留白因此落在"已经开始变浅的那一半"里，读起来是余白，
            // 不是一块没填的白板。
            Rectangle()
                .fill(LinearGradient(stops: [
                    .init(color: c.surface, location: 0),
                    .init(color: c.surface, location: 0.45),
                    .init(color: c.background, location: 1)
                ], startPoint: .top, endPoint: .bottom))
                .ignoresSafeArea()
                // 投影向右：抽屉是"从左推进来的"，光从右上来。
                // v7：自绘投影只剩这一处（内容层一律不投影）；
                // **P2 删掉抽屉后这一处也删**。
                .shadow(color: .black.opacity(0.18), radius: 22, x: 10)
                // 深色下投影是黑上叠黑 = 看不见，边界会糊掉；
                // 补一根 0.5pt 的发丝线，只在暗色下承担"这是边缘"的活。
                // （浅色下它有投影就够了 —— 所以这里跟 colorScheme 走。）
                .overlay(alignment: .trailing) {
                    if scheme == .dark {
                        Rectangle()
                            .fill(c.separator.opacity(0.55))
                            .frame(width: 0.5)
                    }
                }

            VStack(alignment: .leading, spacing: 0) {
                header(c)
                quickActions(c)

                // 角色区是唯一需要滚的部分：条目多了滚它，标题与底部不动。
                ScrollView {
                    characterList(c)
                }
                .scrollIndicators(.hidden)

                footer(c)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
    }

    // MARK: - 头部

    private func header(_ c: YNTheme.Palette) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("走廊")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(c.textPrimary)
                Text(rows.isEmpty ? "还没有对话" : "\(rows.count) 位角色")
                    .font(.caption)
                    .foregroundStyle(c.textSecondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
            // 关闭：只画一个 ×，不给底色块 —— 灰底圆钮在整块白面板上像一颗脏点。
            // 44pt 的热区由 `frame` 保证，视觉只是一根细笔画。
            Button {
                onClose()
            } label: {
                Image(systemName: "xmark")
                    // 语义字号（**T1**：不写死 pt），细笔画靠 `.semibold` 而不是小字号
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(c.textTertiary)
                    .frame(width: YNTheme.Size.hitTarget,
                           height: YNTheme.Size.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭走廊")
        }
        .padding(.horizontal, YNTheme.Space.xl)
        .padding(.top, 14)
        .padding(.bottom, YNTheme.Space.md)
    }

    // MARK: - 快捷动作

    private func quickActions(_ c: YNTheme.Palette) -> some View {
        VStack(spacing: 0) {
            actionRow(icon: "square.and.pencil",
                      title: "新建对话",
                      subtitle: "去通讯录选一位角色",
                      c: c,
                      action: onNewConversation)

            actionRow(icon: "person.3",
                      title: "群聊",
                      subtitle: "多位角色一起聊",
                      c: c,
                      action: onOpenGroups)
        }
    }

    // MARK: - 角色列表

    private func characterList(_ c: YNTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text("角色")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(c.textSecondary)
                Spacer(minLength: 8)
                if !rows.isEmpty {
                    Button {
                        onOpenContacts()
                        onClose()
                    } label: {
                        Text("全部")
                            .font(.footnote)
                            .foregroundStyle(c.accent)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, YNTheme.Space.xl)
            .padding(.top, YNTheme.Space.xl)
            .padding(.bottom, YNTheme.Space.xs)

            if rows.isEmpty {
                Text("新建一个对话，这里就会出现。")
                    .font(.caption)
                    .foregroundStyle(c.textTertiary)
                    .padding(.horizontal, YNTheme.Space.xl)
                    .padding(.vertical, YNTheme.Space.sm)
            } else {
                ForEach(rows.prefix(maxRows)) { row in
                    Button {
                        onOpenConversation(row.companionId)
                        onClose()
                    } label: {
                        HStack(spacing: YNTheme.Space.md) {
                            CompanionAvatar(avatarURL: row.avatarUrl, name: row.name,
                                         size: YNTheme.Size.avatarCompact)
                            Text(row.name)
                                .font(.subheadline)
                                .foregroundStyle(c.textPrimary)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            // 0 段不显示 —— 一个「0」比没有更吵。没聊过就是没聊过，
                            // 名字后面留白比写「0 段」干净。
                            if row.messageCount > 0 {
                                Text("\(row.messageCount) 段")
                                    .font(.caption2)
                                    .foregroundStyle(c.textTertiary)
                                    .monospacedDigit()
                            }
                        }
                        .padding(.horizontal, YNTheme.Space.xl)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.bottom, YNTheme.Space.md)
    }

    // MARK: - 底部

    private func footer(_ c: YNTheme.Palette) -> some View {
        // 不画分隔线：面板底已经用渐变标出"页脚"这一段，
        // 再来一根 0.5pt 的线就是两种分层手法打架（第 282 轮同一条原则）。
        actionRow(icon: "gearshape",
                  title: "设置",
                  subtitle: "渠道、记忆、外观与诊断",
                  c: c,
                  action: onOpenSettings)
            .padding(.bottom, YNTheme.Space.md)
    }

    // MARK: - 动作行

    /// 一行"图标 + 标题 + 副标题"。
    ///
    /// 图标带品牌浅底方块：裸 SF Symbol 与下面的角色头像混在一起，
    /// 读者看不出"这几行是动作、那几行是人"。底色块把它们归成另一类元素。
    /// v6：图标块改用 `YNIconTile`（与设置行同一个实现，尺寸走 `YNTheme.Size`）。
    private func actionRow(icon: String,
                           title: String,
                           subtitle: String,
                           c: YNTheme.Palette,
                           action: @escaping () -> Void) -> some View {
        Button {
            action()
            onClose()
        } label: {
            HStack(spacing: YNTheme.Space.md) {
                YNIconTile(systemName: icon, size: YNTheme.Size.iconTile)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline)
                        .foregroundStyle(c.textPrimary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(c.textTertiary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, YNTheme.Space.xl)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
