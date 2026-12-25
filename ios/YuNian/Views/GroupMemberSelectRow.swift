import SwiftUI

/// 群成员多选的一行（建群页与「添加成员」页共用）。
///
/// # 为什么不用 `List(selection:)`
///
/// 第 280 轮在模拟器上实测到的真 bug：`List(selection: Set<Int64>)`
/// 在**非编辑模式**下只有单选语义 —— 点第二行会替换第一行，
/// `Set` 永远只装得下 1 个元素。于是建群页一直显示「已选 1」、
/// 右上角 `创建` 永远是灰的，**根本建不了群**。
///
/// 它不报错、不弹提示，只在屏幕上：看起来像"没点中"。
/// 打开编辑模式（`EditButton` / `.environment(\.editMode, ...)`）确实能多选，
/// 但会把整个表单变成"编辑"态（左侧圆圈、顶部 Done），
/// 对一个三五行的小选择器太重，且与「取消 / 创建」这套导航按钮打架。
///
/// 所以选中态改成**自己维护 `Set` + 逐行点击**：状态在我们手里，
/// 系统版本怎么改都不会退回单选。
///
/// # 为什么行要 `contentShape(Rectangle())`
///
/// `onTapGesture` 只认内容实际占的像素。这一行是 `HStack` + `Spacer`，
/// 没有这个修饰的话**只有文字与头像能点**，空白处点了没反应 ——
/// 用户会以为"这一行点不动"，而它其实只是没铺满。
struct GroupMemberSelectRow: View {

    let companion: CompanionRepository.Companion
    let isSelected: Bool
    let onToggle: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = YNTheme.palette(scheme)
        return HStack(spacing: 12) {
            CompanionAvatar(avatarURL: companion.avatarUrl,
                            name: companion.name,
                            size: YNTheme.Size.avatarCompact)
            Text(companion.name)
                .foregroundStyle(c.textPrimary)
            Spacer(minLength: 0)
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isSelected ? c.accent : c.textTertiary)
        }
        // 整行可点（见类型注释里的原因）。
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        // 读屏要把"选中了吗"读出来 —— 视觉上有勾，读屏里没有就是信息缺失。
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isSelected ? "已选" : "未选")
        .accessibilityHint("轻点切换选中")
    }
}
