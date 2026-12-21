import Foundation
import GRDB

/// 一条全局搜索结果 —— 连同「这条消息属于谁」的解析规则。
///
/// # 为什么单独抽出来（第 286 轮，BACKLOG D11）
///
/// 原先这段 SQL 写在 `GlobalSearchView.loadHits` 里，是视图的私有实现：
/// 私有就测不到，于是下面这个 bug 只在模拟器上点键盘才被发现 ——
/// `messages.conversationId` 在单聊里是**角色 id**、在群里是**群 id**，
/// 两张表各自自增、id 空间会重叠。只按 id join `companions`，
/// 群消息就会撞上同号角色：结果显示成别人的名字，点进去开的还是别人的私聊。
///
/// 现在它是一次**可以建库验证**的查询：`GlobalSearchHitTests` 直接插
/// 「角色 1 叫甲、群 1 叫乙」的冲突数据，断言名字取的是「乙」。
struct GlobalSearchHit: Identifiable, Equatable {

    let id: Int64
    /// 单聊是角色 id，群聊是群 id —— 必须先看 `kind` 才知道往哪张表认。
    let conversationId: Int64
    let kind: MessageRepository.ConversationType
    let name: String
    let text: String
    let timestamp: Date

    var isGroup: Bool { kind == .group }

    /// 把消息 id 翻译成可展示的结果。
    ///
    /// 两个 LEFT JOIN 都带类型条件：只按 `conversationId` join 的话，
    /// 两张表会各自撞上一个同号行（见类型注释）。
    ///
    /// `LOWER(conversationType)` 而不是直接比：早期备份导入的行可能写成
    /// `CHAT` / `GROUP`，类型大小写在 SQL 里不该决定对不对。
    static func load(ids: [Int64], database: YuNianDatabase) throws -> [GlobalSearchHit] {
        guard !ids.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let sql = """
            SELECT m.id AS id, m.conversationId AS conversationId,
                   LOWER(m.conversationType) AS kind, m.timestamp AS ts,
                   COALESCE(hot_b.content, cold_b.content) AS content,
                   c.name AS companionName, g.name AS groupName
            FROM (
                SELECT id, conversationId, conversationType, timestamp, type, 1 AS isHot
                FROM messages
                UNION ALL
                SELECT id, conversationId, conversationType, timestamp, type, 0 AS isHot
                FROM archived_messages
            ) m
            LEFT JOIN message_bodies hot_b
                   ON m.isHot = 1 AND hot_b.messageId = m.id
            LEFT JOIN archived_message_bodies cold_b
                   ON m.isHot = 0 AND cold_b.messageId = m.id
            LEFT JOIN companions c
                   ON c.id = m.conversationId AND LOWER(m.conversationType) = 'chat'
            LEFT JOIN chat_groups g
                   ON g.id = m.conversationId AND LOWER(m.conversationType) = 'group'
            WHERE m.id IN (\(placeholders))
              AND UPPER(m.type) NOT IN ('REASONING', 'TOOL_ACTIVITY')
            ORDER BY m.timestamp DESC
            """
        let rows = try database.pool.read { db in
            try GRDB.Row.fetchAll(db, sql: sql, arguments: StatementArguments(ids))
        }
        return rows.compactMap { r in
            guard let id = r["id"] as Int64?,
                  let conversationId = r["conversationId"] as Int64? else { return nil }
            let content = (r["content"] as String?) ?? ""
            // 图片/表情的正文是空的 —— 列表里一行空白比没有这行更怪。
            guard !content.isEmpty else { return nil }
            let ts = (r["ts"] as Int64?) ?? 0
            let kind = MessageRepository.ConversationType(
                rawValue: (r["kind"] as String?) ?? ""
            ) ?? .chat
            let name: String
            switch kind {
            case .chat:
                name = (r["companionName"] as String?) ?? "未知角色"
            case .group:
                // 群被解散后消息还在 —— 说清是哪个状态，别让人以为搜到了私聊。
                name = (r["groupName"] as String?) ?? "已解散的群"
            }
            return GlobalSearchHit(
                id: id,
                conversationId: conversationId,
                kind: kind,
                name: name,
                text: content,
                timestamp: Date(timeIntervalSince1970: Double(ts) / 1000)
            )
        }
    }
}
