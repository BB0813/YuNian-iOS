import SwiftUI

/// 多选操作条 —— 单聊与群聊**共用**这一份（v7）。
///
/// ## 为什么共用
///
/// v6 里两个页面各写了一份，字段名、按钮顺序、确认文案都一样 ——
/// 同一件"整理模式"的事有两份实现，改一处忘一处是必然的。
///
/// 它是**替换**输入栏而不是叠加在上面 —— 多选时输入栏没有意义，
/// 两层 chrome 叠着只会让人以为还能打字。
struct ChatSelectionBar: View {
    /// 已选条数。
    let selectedCount: Int
    /// 「取消」—— 退出多选。
    var onCancel: () -> Void
    /// 「删除」—— 交给调用方去弹确认（破坏性动作要先确认）。
    var onDelete: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = YNTheme.palette(scheme)
        HStack(spacing: YNTheme.Space.md) {
            Button(action: onCancel) {
                Text("取消")
                    .font(.subheadline)
                    .foregroundStyle(c.textSecondary)
                    .frame(minWidth: YNTheme.Size.hitTarget,
                           minHeight: YNTheme.Size.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text("已选 \(selectedCount) 条")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(c.textPrimary)

            Spacer()

            Button(action: onDelete) {
                Label("删除", systemImage: "trash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(c.danger)
                    .frame(minWidth: YNTheme.Size.hitTarget,
                           minHeight: YNTheme.Size.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(selectedCount == 0)
        }
        .padding(.horizontal, YNTheme.Space.lg)
        .padding(.vertical, YNTheme.Space.sm)
        .background(c.surface)
    }
}

/// 多选删除的确认文案 —— 两页共用一份，避免文案漂移。
///
/// ⚠️ 破坏性动作**先确认**：删除不可撤销。
/// `confirmationDialog` 而不是 `alert`：这是"对某个动作的选择"，
/// 不是"告知一个错误"（HIG action-sheets Q1）。
struct ChatBatchDeleteConfirm {
    static func title(count: Int) -> String {
        "删除选中的 \(count) 条消息？"
    }
    static func message() -> String {
        "删除不可撤销。"
    }
}
