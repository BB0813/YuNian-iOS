import SwiftUI

/// 本轮收据 —— 「这一轮模型到底收到了什么」。
///
/// ## 为什么放在聊天页而不是设置页
/// 它回答的是"**这一句**为什么这么答"，天然属于那一轮回复；放进设置页就
/// 失去了与具体回合的绑定（Aru 也是把它挂在消息菜单里）。
///
/// ## 两种口径**分开列、绝不相加**
/// 「本机估算」（按材料字符数）在请求前就能算；「供应商回执」（真实 token）
/// 只有服务端知道，且含缓存命中与新算输入。加成一个"总数"是错的。
///
/// ## 入口
/// 1. 聊天页长按某条助手回复 → 「本轮收据」（带那一轮的清单）
/// 2. 我 → AI 能力 → 「上下文与收据」（不带收据，只看选项与说明）
///
/// 第二个入口让这个页面同时承担"上下文选项"的家 ——
/// 选项摆在**能看到它效果**的地方旁边（改完这里就能看到材料条数与字数变化）。
struct TurnReceiptView: View {

    /// nil = 只显示选项与说明（从设置进的）。
    let receipt: TurnReceipt?
    /// 由聊天页注入：拿最新一轮的收据 / 读上下文选项。
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    @State private var contextSettings = ContextSettings()
    /// 是否已**成功**读到上下文选项。
    ///
    /// 两个 Stepper 都是改动即保存；未加载成功时 `ContextSettings()` 的默认值
    /// （100 / 200）会把用户已存的上限覆盖掉。加载成功前锁住，失败时给可读说明。
    @State private var didLoad = false
    /// 加载失败的可读说明（显示在「上下文选项」节内）。
    @State private var loadError: String?

    var body: some View {
        let c = YNTheme.palette(scheme)

        List {
            if let receipt {
                summarySection(receipt, colors: c)
                materialSection(receipt, colors: c)
                tokenSection(receipt, colors: c)
                toolSection(receipt, colors: c)
                skippedSection(receipt, colors: c)
                technicalSection(receipt, colors: c)
            } else {
                explainSection(colors: c)
            }
            contextOptionsSection(colors: c)
        }
        .ynListCanvas()
        .navigationTitle(receipt == nil ? "上下文" : "本轮收据")
        .onAppear {
            loadContextSettings()
        }
    }

    /// 读取上下文选项。
    ///
    /// `ContextSettings.load` 对单键读失败 / 值非法都会静默回落默认值
    /// （100 / 200）。所以先逐键验证：键不存在是正常的首次使用，
    /// 存在但解析不了或越界则是坏数据 —— 此时锁住 Stepper，
    /// 避免下一次拨动把默认值写回去。
    ///
    /// ⚠️ 用验证过的**同一批**原始值构造设置，不再 `ContextSettings.load`
    /// 二次读库：两次读之间失败会让 `load` 回落默认值，而 `didLoad` 已置真。
    private func loadContextSettings() {
        guard let repo = environment.apiConfigs else {
            didLoad = false
            loadError = "上下文选项暂时无法读取（数据库未就绪），已锁定，避免用默认值覆盖已存设置。"
            return
        }
        do {
            let historyRaw = try repo.metaValue(forKey: ContextSettings.historyLimitKey)
            let workingRaw = try repo.metaValue(forKey: ContextSettings.workingMemoryLimitKey)
            guard Self.isValidLimit(historyRaw, range: ContextSettings.historyLimitRange),
                  Self.isValidLimit(workingRaw, range: ContextSettings.workingMemoryLimitRange) else {
                didLoad = false
                loadError = "已存的上下文选项无法解析，已锁定，避免覆盖原设置。"
                return
            }
            var loaded = ContextSettings()
            if let historyRaw, let value = Int(historyRaw) {
                loaded.historyLimit = value
            }
            if let workingRaw, let value = Int(workingRaw) {
                loaded.workingMemoryLimit = value
            }
            contextSettings = loaded
            didLoad = true
            loadError = nil
        } catch {
            didLoad = false
            loadError = "上下文选项读取失败，已锁定，避免用默认值覆盖已存设置。请稍后重试。"
        }
    }

    /// `nil`（键不存在）合法；有值则必须是可解析且落在范围内的整数。
    private static func isValidLimit(_ raw: String?, range: ClosedRange<Int>) -> Bool {
        guard let raw else { return true }
        guard let value = Int(raw) else { return false }
        return range.contains(value)
    }

    // MARK: - 概览

    private func summarySection(_ receipt: TurnReceipt, colors c: YNTheme.Palette) -> some View {
        Section {
            LabeledContent("时间", value: Self.stampFormatter.string(
                from: Date(timeIntervalSince1970: TimeInterval(receipt.timestamp) / 1000)))
            if !receipt.model.isEmpty {
                LabeledContent("线路模型", value: receipt.model)
            }
            if !receipt.provider.isEmpty {
                LabeledContent("供应商", value: receipt.provider)
            }
            LabeledContent("轮数", value: "\(receipt.roundsUsed)")
            if !receipt.finishReason.isEmpty {
                LabeledContent("结束原因", value: Self.finishReasonTitle(receipt.finishReason))
            }
        } header: {
            Text("这一轮")
        }
    }

    // MARK: - 材料（本机估算口径）

    private func materialSection(_ receipt: TurnReceipt, colors c: YNTheme.Palette) -> some View {
        Section {
            if receipt.segments.isEmpty {
                Text("没有采集到材料片段（编排器未就绪时会这样）。")
                    .font(.subheadline)
                    .foregroundStyle(c.textTertiary)
            } else {
                ForEach(receipt.segments) { segment in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(segment.sourceTitle)
                                .font(.subheadline)
                            Spacer()
                            Text("\(segment.chars) 字")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(c.textSecondary)
                        }
                        Text("\(segment.layerTitle) · \(segment.lifetime) · \(segment.id)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(c.textTertiary)
                            .lineLimit(1)
                    }
                }
            }
        } header: {
            Text("本轮带入的材料（共 \(receipt.segments.count) 段 / \(receipt.estimatedChars) 字）")
        } footer: {
            Text("这是**本机估算**：按片段字符数统计，在请求发出前就能算出来。它不是 token 数。")
        }
    }

    // MARK: - Token（供应商回执口径）

    private func tokenSection(_ receipt: TurnReceipt, colors c: YNTheme.Palette) -> some View {
        Section {
            if let usage = receipt.usage {
                LabeledContent("输入", value: "\(usage.promptTokens)")
                LabeledContent("输出", value: "\(usage.completionTokens)")
                LabeledContent("合计", value: "\(usage.totalTokens)")
                LabeledContent("请求次数", value: "\(usage.requests)")
            } else {
                Text(receipt.timestamp == 0 || receipt.roundsUsed == 0
                     ? "本轮未留存供应商回执。"
                     : "供应商没有回传用量（部分中转/降级路径不给）。")
                    .font(.subheadline)
                    .foregroundStyle(c.textTertiary)
            }
        } header: {
            Text("供应商回执")
        } footer: {
            Text("""
            输入/输出是**供应商回执**的真实 token；多轮工具调用会把上下文重发，故按各轮累加。
            ⚠️ 它和上面的「本机估算」是**两种口径，不能相加** —— 前者含缓存命中与新算输入之分，只有服务端清楚。
            重启后打开的收据没有这一节：`prompt_audit` 只存材料清单，用量按日聚合在 `token_usage` 里。
            """)
        }
    }

    // MARK: - 工具

    private func toolSection(_ receipt: TurnReceipt, colors c: YNTheme.Palette) -> some View {
        Section {
            if receipt.toolNames.isEmpty {
                Text("本回合没有可下发的工具。")
                    .font(.subheadline)
                    .foregroundStyle(c.textTertiary)
            } else {
                ForEach(receipt.toolNames, id: \.self) { name in
                    Text(name).font(.caption.monospaced())
                }
            }
        } header: {
            Text("下发给模型的工具（\(receipt.toolNames.count) 个）")
        } footer: {
            Text("内置的回复/表情工具（send_sticker / emit_bubble / emit_segmented）由引擎恒注入，不在此列表内，也不受可见性开关控制。")
        }
    }

    // MARK: - 跳过与说明

    private func skippedSection(_ receipt: TurnReceipt, colors c: YNTheme.Palette) -> some View {
        Section {
            if receipt.skipped.isEmpty {
                Text("没有跳过任何部分。")
                    .font(.subheadline)
                    .foregroundStyle(c.textTertiary)
            } else {
                ForEach(receipt.skipped, id: \.self) { reason in
                    Label(reason, systemImage: "info.circle")
                        .font(.subheadline)
                        .foregroundStyle(c.textSecondary)
                }
            }
        } header: {
            Text("跳过与说明")
        } footer: {
            Text("「它怎么忘了」的答案通常在这一节：不是模型记性差，而是某一段根本没送进去。")
        }
    }

    // MARK: - 技术细节

    private func technicalSection(_ receipt: TurnReceipt, colors c: YNTheme.Palette) -> some View {
        Section {
            LabeledContent("系统提示词指纹", value: receipt.systemPromptHash.isEmpty ? "（未采集）" : receipt.systemPromptHash)
            LabeledContent("turnId", value: receipt.turnId)
        } header: {
            Text("技术细节")
        } footer: {
            Text("指纹变了 = 拼给模型的系统提示词变了（内容或顺序）。同一次会话里它应当稳定；抖动说明有东西在每轮变化。")
        }
    }

    // MARK: - 无收据时的说明

    private func explainSection(colors c: YNTheme.Palette) -> some View {
        Section {
            Text("""
            收据记录的是**一轮请求的装箱清单**：模型实际收到什么、没收到什么、各占多少。
            它不是日志，也不是设置备份 —— 它是"这一句为什么这么答"的取证面。
            """)
            .font(.subheadline)
            .foregroundStyle(c.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            Label("在聊天里长按一条回复 → 「本轮收据」", systemImage: "hand.tap")
                .font(.subheadline)
                .foregroundStyle(c.textPrimary)
        } header: {
            Text("怎么看收据")
        }
    }

    // MARK: - 上下文选项（**只放真能生效的**）

    private func contextOptionsSection(colors c: YNTheme.Palette) -> some View {
        Section {
            if let loadError {
                Label(loadError, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(c.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Stepper(value: $contextSettings.historyLimit,
                    in: ContextSettings.historyLimitRange,
                    step: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("历史消息上限")
                    Text("当前 \(contextSettings.historyLimit) 条")
                        .font(.caption)
                        .foregroundStyle(c.textSecondary)
                }
            }
            .disabled(!didLoad)
            Stepper(value: $contextSettings.workingMemoryLimit,
                    in: ContextSettings.workingMemoryLimitRange,
                    step: 20) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("短期记忆注入上限")
                    Text("当前 \(contextSettings.workingMemoryLimit) 条")
                        .font(.caption)
                        .foregroundStyle(c.textSecondary)
                }
            }
            .disabled(!didLoad)
        } header: {
            Text("上下文选项")
        } footer: {
            Text("""
            下一回合生效。
            「历史消息上限」由本机截断（引擎收到多少就送多少）；「短期记忆注入上限」写在 settings 里，引擎读它。
            其它上下文开关（记忆召回条数、L2 安全说明、L4 记忆技能说明）目前**写死在引擎侧、宿主改不了**，
            所以这里不放 —— 放上去就是一个拨了没反应的开关。
            """)
        }
        .onChange(of: contextSettings) { _, newValue in
            // ⚠️ 未成功加载就保存 = 用默认值（100 / 200）覆盖已存上限。
            guard didLoad else { return }
            guard let repo = environment.apiConfigs else { return }
            try? newValue.save(to: repo)
        }
    }

    // MARK: - 文案

    /// 引擎给的结束原因 → 人话。
    ///
    /// ⚠️ 这张表要跟 `AgentTurnResult.finished_reason` 的真实取值对齐
    /// （`agent-native/src/agent.rs`）：`completed` / `max_rounds` / `max_tokens` /
    /// `max_text` / `confirm_pending` / `state_stop` / `error`。
    ///
    /// 第 286 轮改：以前只认 `stop` / `length` 这些**服务商**的写法，
    /// 而收据里存的是**引擎**的写法，于是最常见的那一轮直接把英文原文
    /// `completed` 摆在用户面前；Issue #1 报的「结束原因显示 max_rounds」
    /// 有一半就是这里没有映射。现在两侧写法都收，默认分支只做兜底。
    ///
    /// 不写成 `private` 是为了能被测试直接锁住 —— 文案表最怕悄悄漂。
    static func finishReasonTitle(_ reason: String) -> String {
        switch reason.lowercased() {
        case "completed", "stop":
            return "正常结束"
        case "max_tokens", "length":
            return "达到输出上限"
        case "max_rounds":
            return "达到轮数上限"
        case "max_text":
            return "达到文本上限"
        case "tool_calls":
            return "工具调用"
        case "confirm_pending":
            return "等待用户确认"
        case "state_stop", "cancelled", "cancel", "interrupted":
            return "已停止"
        case "error", "failed":
            return "出错"
        default:
            return reason
        }
    }

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()
}
