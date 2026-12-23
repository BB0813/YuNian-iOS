import SwiftUI

/// 对话回顾（第 292 轮，Aru 对齐）—— 这个角色最近的回复与每一轮的上下文账本。
///
/// ## 数据从哪来
/// - 回复列表：`MessageRepository.history`（单聊、本机已落库的助手文本消息）；
/// - 每轮的收据：`TurnReceiptStore.loadAudit` 按 `turnId` 回查 `prompt_audit`
///   （重启后也能看；只是没有 token，账本页照旧如实显示「未留存」）。
///
/// 只读页面：不新增表、不写任何数据。
struct CompanionReviewView: View {

    let companionId: Int64
    let companionName: String

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var rows: [ReviewRow] = []
    @State private var didLoad = false
    @State private var loadError: String?

    struct ReviewRow: Identifiable {
        let id: String
        let timestamp: Int64
        let preview: String
        let receipt: TurnReceipt?
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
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

            if didLoad && rows.isEmpty {
                Section {
                    Text("还没有可回顾的回复。先和「\(companionName)」聊几句再来。")
                        .font(.subheadline)
                        .foregroundStyle(c.textSecondary)
                }
            }

            Section {
                ForEach(rows) { row in
                    NavigationLink {
                        destination(row)
                    } label: {
                        rowView(row, c)
                    }
                }
            } header: {
                if !rows.isEmpty { Text("最近 \(rows.count) 轮") }
            } footer: {
                if !rows.isEmpty {
                    Text("点一条查看这一轮模型实际收到的上下文账本（材料清单 / 跳过的部分 / 工具）。")
                }
            }
        }
        .ynPage(anchor: "对话回顾")
        .task { load() }
        .onAppear { if !didLoad { load() } }
    }

    private func rowView(_ row: ReviewRow, _ c: YNTheme.Palette) -> some View {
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
    private func destination(_ row: ReviewRow) -> some View {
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
            var result: [ReviewRow] = []
            for message in history {
                guard !message.isFromUser,
                      let turnId = message.turnId, !turnId.isEmpty,
                      !seen.contains(turnId) else { continue }
                let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                seen.insert(turnId)
                let receipt = TurnReceiptStore.loadAudit(turnId: turnId, database: environment.database)
                result.append(ReviewRow(
                    id: turnId,
                    timestamp: message.timestamp,
                    preview: String(text.prefix(60)),
                    receipt: receipt
                ))
            }
            result.sort { $0.timestamp > $1.timestamp }
            rows = Array(result.prefix(30))
            loadError = nil
            didLoad = true
        } catch {
            loadError = "读取对话记录失败：\(error.localizedDescription)"
            didLoad = true
        }
    }
}
