import GRDB
import XCTest

/// 全局搜索结果的归属解析（第 286 轮，BACKLOG D11）。
///
/// ## 这套测试守的是什么
///
/// `messages.conversationId` 在单聊里是**角色 id**、在群里是**群 id**。
/// `companions` 与 `chat_groups` 各自 `AUTOINCREMENT`，id 空间**必然重叠** ——
/// 只要一个库里既有角色 1 又有群 1，只按 id join `companions` 的写法
/// 就会把群消息记到角色头上：名字错、点进去还开错会话。
///
/// 这不是理论风险：模拟器上搜「hello group」就显示成了「小鱼」。
/// 所以这里刻意造出「两张表都有 id 1」的冲突，断言名字取的是群名。
@testable import YuNian
final class GlobalSearchHitTests: XCTestCase {

    private func makeEnv() throws -> (YuNianDatabase,
                                      MessageRepository,
                                      CompanionRepository,
                                      ConversationRepository,
                                      URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghit_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let database = try YuNianDatabase(databaseURL: dir.appendingPathComponent("yunian_database"))
        return (database,
                MessageRepository(database: database),
                CompanionRepository(database: database),
                ConversationRepository(database: database),
                dir)
    }

    private func hits(_ database: YuNianDatabase, matching keyword: String) throws -> [GlobalSearchHit] {
        let ids = try database.searchMessageIds(matching: keyword, limit: 50)
        return try GlobalSearchHit.load(ids: ids, database: database)
    }

    /// 群消息必须认群名，不能撞上同号角色。
    func testGroupHitUsesGroupNameNotSameNumberedCompanion() throws {
        let (database, messages, companions, conversations, dir) = try makeEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let companionId = try companions.create(name: "甲", personality: "x")
        let groupId = try conversations.createGroup(name: "乙群", companionIds: [companionId])
        // 这条用例的全部意义就在这个前提上：两张表的 id 撞了。
        XCTAssertEqual(companionId, groupId, "前提：角色 id 与群 id 相同")

        try messages.insert(conversationId: groupId, conversationType: .group,
                            isFromUser: false, senderId: companionId,
                            type: "TEXT", content: "群里说的话", searchContent: "群里说的话")

        let found = try hits(database, matching: "群里说的话")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.kind, .group)
        XCTAssertEqual(found.first?.name, "乙群", "群消息的名字必须来自 chat_groups")
        XCTAssertEqual(found.first?.conversationId, groupId)
    }

    /// 单聊消息仍然认角色名（别修群的时候把单聊 join 条件写坏）。
    func testChatHitUsesCompanionName() throws {
        let (database, messages, companions, conversations, dir) = try makeEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let companionId = try companions.create(name: "丙", personality: "x")
        // 同时建一个同号群：单聊解析也不该受它影响。
        _ = try conversations.createGroup(name: "丁群", companionIds: [companionId])

        try messages.insert(conversationId: companionId, conversationType: .chat,
                            isFromUser: false, senderId: companionId,
                            type: "TEXT", content: "私下说的话", searchContent: "私下说的话")

        let found = try hits(database, matching: "私下说的话")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.kind, .chat)
        XCTAssertEqual(found.first?.name, "丙", "单聊消息的名字必须来自 companions")
    }

    /// 群解散后消息还在：名字要说清状态，不能留空、也不能退回「未知角色」。
    func testDissolvedGroupStillHasAnHonestName() throws {
        let (database, messages, companions, conversations, dir) = try makeEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let companionId = try companions.create(name: "甲", personality: "x")
        let groupId = try conversations.createGroup(name: "要解散的群",
                                                    companionIds: [companionId])
        try messages.insert(conversationId: groupId, conversationType: .group,
                            isFromUser: false, senderId: companionId,
                            type: "TEXT", content: "解散前的话", searchContent: "解散前的话")
        try database.pool.write { db in
            try db.execute(sql: "DELETE FROM chat_groups WHERE id = ?", arguments: [groupId])
        }

        let found = try hits(database, matching: "解散前的话")
        XCTAssertEqual(found.count, 1, "群没了，消息还在 —— 搜索仍应能搜到")
        XCTAssertEqual(found.first?.name, "已解散的群")
    }

    /// 归档（>5000 条后由维护任务移入 archived_messages）的旧消息也要搜得到。
    ///
    /// FTS 索引不随归档移动（rowid 仍是 messageId），但 `GlobalSearchHit` 原先
    /// 只查 `messages` 热表 —— 命中的 rowid 被静默丢掉，用户看到「0 条结果」。
    func testArchivedMessageIsStillSearchable() throws {
        let (database, messages, companions, _, dir) = try makeEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let companionId = try companions.create(name: "甲", personality: "x")
        try messages.insert(conversationId: companionId, conversationType: .chat,
                            isFromUser: true, senderId: 0, type: "TEXT",
                            content: "归档里的话", searchContent: "归档里的话")
        let moved = try messages.archiveOldMessages(conversationId: companionId,
                                                    type: .chat, retainCount: 0)
        XCTAssertEqual(moved, 1, "前提：消息已从热表移入归档表")

        let found = try hits(database, matching: "归档里的话")
        XCTAssertEqual(found.count, 1, "归档消息被搜到时不该被静默丢弃")
        XCTAssertEqual(found.first?.text, "归档里的话")
        XCTAssertEqual(found.first?.name, "甲")
    }
}
