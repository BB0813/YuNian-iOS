import SwiftUI

/// 写入确认卡 —— 单聊与群聊**共用**这一份（v7）。
///
/// ## 它是什么
///
/// 引擎对**需要确认的工具**停下回合（`finished_reason = "confirm_pending"`），
/// 并交出一个 `confirm_request` 事件；宿主 `approveTool` / `rejectTool`
/// 之后必须**重跑同一个回合** —— 审批是"名称 + 参数"完全匹配的**一次性**授权，
/// 重跑时匹配的调用才执行（拒绝则把「用户拒绝」回灌给模型）。
///
/// 所以这张卡的两个按钮都不是"关掉弹窗"：它们会真的重跑那一轮。
///
/// ## 为什么它摆在输入栏上方而不是浮在中间
///
/// 它属于**这一轮还没结束**，不是一个可以忽略的提示 ——
/// 忽略它意味着这一轮永远停在半路。浮在中间反而会挡住聊天记录。
struct ChatConfirmationCard: View {
    /// 谁的回合被拦下了（群聊里是成员名；单聊里可以是"对方"）。
    let title: String
    /// 这一轮要做什么（引擎给的摘要）。
    let summary: String
    /// 拒绝。
    var onReject: () -> Void
    /// 允许一次。
    var onApprove: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = YNTheme.palette(scheme)
        VStack(alignment: .leading, spacing: YNTheme.Space.sm) {
            Label(title, systemImage: "hand.raised.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(c.textPrimary)
            Text(summary)
                .font(.caption)
                .foregroundStyle(c.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: YNTheme.Space.sm) {
                Button("拒绝", action: onReject)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("允许一次", action: onApprove)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            c.surface,
            in: RoundedRectangle(cornerRadius: YNTheme.Radius.composer, style: .continuous)
        )
        .accessibilityElement(children: .contain)
    }
}
