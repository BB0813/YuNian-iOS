import SwiftUI

/// 对话回顾的一条记录（可单测的逻辑与界面分开）。
struct CompanionReviewItem: Equatable, Identifiable {
    let turnId: String
    let messageId: Int64
    let timestamp: Int64
    let text: String
    let receipt: TurnReceipt?

    var id: String { turnId }
    var preview: String { String(text.prefix(80)) }
}

/// 对话回顾的纯逻辑（第 293 轮：按日分组 + 搜索）。`nonisolated` 便于单测。
enum CompanionReviewLogic {

    nonisolated static func filter(_ items: [CompanionReviewItem], query: String) -> [CompanionReviewItem] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return items }
        return items.filter { $0.text.localizedStandardContains(keyword) }
    }

    /// 按自然日分组（日期倒序、组内时间倒序）。
    nonisolated static func groupByDay(_ items: [CompanionReviewItem],
                                       calendar: Calendar = .current) -> [(day: Date, items: [CompanionReviewItem])] {
        var buckets: [Date: [CompanionReviewItem]] = [:]
        for item in items {
            let date = Date(timeIntervalSince1970: TimeInterval(item.timestamp) / 1000)
            let start = calendar.startOfDay(for: date)
            buckets[start, default: []].append(item)
        }
        return buckets.keys.sorted(by: >).map { day in
            (day, (buckets[day] ?? []).sorted { $0.timestamp > $1.timestamp })
        }
    }

    /// 分组标题：今天 / 昨天 / M月d日（跨年加年份）。
    nonisolated static func dayTitle(_ day: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "今天" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) {
            return "昨天"
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "zh_CN")
        if calendar.component(.year, from: day) == calendar.component(.year, from: now) {
            formatter.dateFormat = "M月d日"
        } else {
            formatter.dateFormat = "yyyy年M月d日"
        }
        return formatter.string(from: day)
    }
}

/// 对话回顾（第 292–293 轮，Aru 对齐）—— 这个角色最近的回复与每一轮的上下文账本。
///
/// - 列表按自然日分组（今天 / 昨天 / 日期），支持搜索回复正文；
/// - 点一行查看该轮的上下文账本；行尾按钮直接跳回聊天页并定位到原消息气泡。
/// - 只读页面：不新增表、不写任何数据。
struct CompanionReviewView: View {

    let companionId: Int64
    let companionName: String

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var items: [CompanionReviewItem] = []
    @State private var didLoad = false
    @State private var loadError: String?
    @State private var query = ""
    @State private var chatFocus: ChatFocus?

    private struct ChatFocus: Identifiable, Hashable {
        let id: Int64
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        let filtered = CompanionReviewLogic.filter(items, query: query)
        let groups = CompanionReviewLogic.groupByDay(filtered)

        List {
            YNPageHeaderRow(
                kicker: companionName,
                title: "对话回顾",
                subtitle: "最近的回复和那一轮的上下文账本（仅本机记录）。"
            )

            if let loadError {
                Section {
                    Text(loadError)
                        .font(.caption)
                        .foregroundStyle(c.warning)
                }
            }

            if didLoad && items.isEmpty {
                Section {
                    Text("还没有可回顾的回复。先和「\(companionName)」聊几句再来。")
                        .font(.subheadline)
                        .foregroundStyle(c.textSecondary)
                }
            }

            if didLoad && items.isEmpty == false && filtered.isEmpty {
                Section {
                    Text("没有找到包含「\(query.trimmingCharacters(in: .whitespacesAndNewlines))」的回复。")
                        .font(.subheadline)
                        .foregroundStyle(c.textSecondary)
                }
            }

            ForEach(groups, id: \.day) { group in
                Section {
                    ForEach(group.items) { item in
                        HStack(spacing: YNTheme.Space.sm) {
                            NavigationLink {
                                destination(item)
                            } label: {
                                rowView(item, c)
                            }
                            Button {
                                chatFocus = ChatFocus(id: item.messageId)
                            } label: {
                                Image(systemName: "bubble.left.and.bubble.right")
                                    .font(.subheadline)
                                    .foregroundStyle(c.accent)
                                    .frame(width: YNTheme.Size.hitTarget, height: YNTheme.Size.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("跳到原消息")
                        }
                    }
                } header: {
                    Text(CompanionReviewLogic.dayTitle(group.day))
                } footer: {
                    if group.day == groups.last?.day && !items.isEmpty {
                        Text("点一行看这一轮的上下文账本；右侧气泡按钮跳回聊天里的原消息。")
                    }
                }
            }
        }
        .ynPage(anchor: "对话回顾")
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索对话回顾"
        )
        .task { load() }
        .onAppear { if !didLoad { load() } }
        .navigationDestination(item: $chatFocus) { focus in
            ChatView(companionId: companionId, focusMessageId: focus.id)
        }
    }

    private func rowView(_ row: CompanionReviewItem, _ c: YNTheme.Palette) -> some View {
        HStack(spacing: YNTheme.Space.md) {
            Image(systemName: row.receipt == nil ? "doc.text" : "doc.text.magnifyingglass")
                .foregroundStyle(row.receipt == nil ? c.textTertiary : c.accent)
                .frame(width: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(row.preview.isEmpty ? "（无文本）" : row.preview)
                    .foregroundStyle(c.textPrimary)
                    .lineLimit(2)
                if let receipt = row.receipt {
                    Text(subtitle(receipt, timestamp: row.timestamp))
                        .font(.caption)
                        .foregroundStyle(c.textSecondary)
                        .lineLimit(1)
                } else {
                    Text("\(timeText(row.timestamp)) · 这一轮没有留存账本")
                        .font(.caption)
                        .foregroundStyle(c.textTertiary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func destination(_ row: CompanionReviewItem) -> some View {
        if let receipt = row.receipt {
            ContextLedgerView(
                ledger: .best(receipt: receipt),
                providerInputTokens: receipt.usage?.promptTokens,
                turnStatus: ContextLedgerView.status(of: receipt)
            )
        } else {
            ContentUnavailableView(
                "这一轮没有账本",
                systemImage: "doc.text.magnifyingglass",
                description: Text("只有真正发出过请求的回合才有上下文账本。")
            )
        }
    }

    private func subtitle(_ receipt: TurnReceipt, timestamp: Int64) -> String {
        var parts = [timeText(timestamp), "\(receipt.roundsUsed) 轮"]
        if !receipt.toolNames.isEmpty { parts.append("\(receipt.toolNames.count) 个工具") }
        if receipt.persistedLedgerJson != nil || !receipt.segments.isEmpty { parts.append("有账本") }
        return parts.joined(separator: " · ")
    }

    private func timeText(_ timestamp: Int64) -> String {
        MessageTimeFormat.label(for: Date(timeIntervalSince1970: TimeInterval(timestamp) / 1000))
    }

    private func load() {
        guard let messages = environment.messages else {
            loadError = "数据库尚未就绪"
            didLoad = true
            return
        }
        do {
            let history = try messages.history(conversationId: companionId, type: .chat, limit: 200)
            var seen = Set<String>()
            var result: [CompanionReviewItem] = []
            for message in history {
                guard !message.isFromUser,
                      let turnId = message.turnId, !turnId.isEmpty,
                      !seen.contains(turnId) else { continue }
                let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                seen.insert(turnId)
                let receipt = TurnReceiptStore.loadAudit(turnId: turnId, database: environment.database)
                result.append(CompanionReviewItem(
                    turnId: turnId,
                    messageId: message.messageId,
                    timestamp: message.timestamp,
                    text: text,
                    receipt: receipt
                ))
            }
            result.sort { $0.timestamp > $1.timestamp }
            items = Array(result.prefix(50))
            loadError = nil
            didLoad = true
        } catch {
            loadError = "读取对话记录失败：\(error.localizedDescription)"
            didLoad = true
        }
    }
}
