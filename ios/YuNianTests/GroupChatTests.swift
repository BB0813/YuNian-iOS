import GRDB
import XCTest

/// 群聊（第 276 轮；第 278 轮补名册下发；第 279 轮补记忆作用域）。
///
/// ## 这套测试要守住的六件事
///
/// 1. **`senderId` 是唯一能区分发言人的东西** —— 群里所有助手气泡的
///    `isFromUser` 都是 false，没有 senderId 就分不出是谁。
/// 2. **建群 / 改群 / 删群要连带的都动** —— `messages` 对 `chat_groups`
///    没有外键，不显式清会留下永远删不掉的孤儿消息。
/// 3. **成员 id 的 JSON 编解码要成对** —— 格式与 Android 的 TypeConverter 一致，
///    写错不报错，只是群成员会变空。
/// 4. **发言顺序要轮转** —— 永远同一个人开头，两次就腻。
/// 5. **名册要真的从库里读出来并下发**（第 278 轮加的）——
///    它曾经写死成 `nil`，群里角色互相看不见，812 个绿测试没一个发现。
/// 6. **群聊请求要带 `group_id`，单聊绝不能带**（第 279 轮加的）——
///    它决定记忆归 `GROUP` 还是 `COMPANION`，写错不报错，
///    只让群里的私房话混进某个角色的单聊记忆。
@testable import YuNian
final class GroupChatTests: XCTestCase {

    private func makeDatabase() throws -> (YuNianDatabase, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("group_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try YuNianDatabase(databaseURL: dir.appendingPathComponent("yunian_database")), dir)
    }

    // MARK: - 编解码

    func testEncodeDecodeIdsRoundTrip() {
        XCTAssertEqual(ConversationRepository.decodeIds(ConversationRepository.encodeIds([3, 1, 2])),
                       [3, 1, 2], "顺序也要保住 —— 它决定发言顺序")
    }

    /// 坏 JSON 返回空数组而不是崩 —— 备份恢复来的数据可能不是我们写的。
    func testDecodeIdsHandlesGarbage() {
        XCTAssertEqual(ConversationRepository.decodeIds(""), [])
        XCTAssertEqual(ConversationRepository.decodeIds("不是 JSON"), [])
        XCTAssertEqual(ConversationRepository.decodeIds(#"{"a":1}"#), [])
        XCTAssertEqual(ConversationRepository.decodeIds("[1,\"x\",2]"), [1, 2],
                       "非数字元素应被跳过，而不是整段作废")
    }

    func testEncodeEmptyIds() {
        XCTAssertEqual(ConversationRepository.decodeIds(ConversationRepository.encodeIds([])), [])
    }

    // MARK: - 建群 / 读群 / 改群 / 删群

    func testCreateGroupAndReadBack() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = ConversationRepository(database: database)

        let id = try repo.createGroup(name: "测试群", companionIds: [5, 7])
        XCTAssertGreaterThan(id, 0)
        XCTAssertEqual(try repo.groupMemberIds(groupId: id), [5, 7])

        let groups = try repo.groupRows()
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].name, "测试群")
        XCTAssertEqual(groups[0].memberCount, 2)
    }

    /// 空名字回落可读名 —— `chat_groups.name` 是 NOT NULL 列。
    func testEmptyNameFallsBack() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = ConversationRepository(database: database)

        let id = try repo.createGroup(name: "   ", companionIds: [1, 2])
        XCTAssertEqual(try repo.groupRows().first?.name, "未命名群聊")
        XCTAssertEqual(try repo.groupMemberIds(groupId: id), [1, 2])
    }

    func testUpdateGroup() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = ConversationRepository(database: database)

        let id = try repo.createGroup(name: "旧名", companionIds: [1, 2])
        try repo.updateGroup(groupId: id, name: "新名", companionIds: [1, 2, 3])

        XCTAssertEqual(try repo.groupRows().first?.name, "新名")
        XCTAssertEqual(try repo.groupMemberIds(groupId: id), [1, 2, 3])
    }

    /// **关键**：删群必须连消息一起删。
    /// `messages` 对 `chat_groups` 没有外键 —— 不清的话这些消息会永远
    /// 出现在全局搜索里，用户删不掉。
    func testDeleteGroupRemovesMessagesToo() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = ConversationRepository(database: database)
        let messages = MessageRepository(database: database)

        let id = try repo.createGroup(name: "要删的群", companionIds: [1, 2])
        try messages.insertBatch(
            [(isFromUser: true, content: "群消息", timestampMs: 1_000)],
            conversationId: id, conversationType: .group
        )
        XCTAssertEqual(try messages.count(conversationId: id, conversationType: .group), 1)

        _ = try repo.deleteGroup(groupId: id, messages: messages)

        XCTAssertTrue(try repo.groupRows().isEmpty)
        XCTAssertEqual(try messages.count(conversationId: id, conversationType: .group), 0,
                       "群删了但消息还在 —— 它们会永远出现在全局搜索里")
    }

    /// 删群不能误伤别的群的消息。
    func testDeleteGroupDoesNotTouchOtherGroups() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = ConversationRepository(database: database)
        let messages = MessageRepository(database: database)

        let keep = try repo.createGroup(name: "保留", companionIds: [1, 2])
        let drop = try repo.createGroup(name: "删掉", companionIds: [3, 4])
        try messages.insertBatch([(isFromUser: true, content: "保留的", timestampMs: 1_000)],
                                 conversationId: keep, conversationType: .group)
        try messages.insertBatch([(isFromUser: true, content: "删掉的", timestampMs: 1_000)],
                                 conversationId: drop, conversationType: .group)

        _ = try repo.deleteGroup(groupId: drop, messages: messages)

        XCTAssertEqual(try messages.count(conversationId: keep, conversationType: .group), 1)
        XCTAssertEqual(try messages.count(conversationId: drop, conversationType: .group), 0)
    }

    /// 群消息与单聊消息**不能串**：同一个 conversationId、不同类型，
    /// 各查各的。串了的话群消息会出现在某个角色的私聊里。
    func testGroupAndChatMessagesAreIsolated() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }

        let messages = MessageRepository(database: database)
        try messages.insertBatch([(isFromUser: true, content: "群里的", timestampMs: 1_000)],
                                 conversationId: 9, conversationType: .group)
        try messages.insertBatch([(isFromUser: true, content: "私聊的", timestampMs: 2_000)],
                                 conversationId: 9, conversationType: .chat)

        let groupHistory = try messages.history(conversationId: 9, type: .group, limit: 10)
        let chatHistory = try messages.history(conversationId: 9, type: .chat, limit: 10)
        XCTAssertEqual(groupHistory.map(\.content), ["群里的"])
        XCTAssertEqual(chatHistory.map(\.content), ["私聊的"])
    }

    /// `senderId` 必须能被读回来 —— 这是群里区分发言人的**唯一**依据。
    func testSenderIdIsReadBack() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let messages = MessageRepository(database: database)

        _ = try messages.insert(
            conversationId: 9, conversationType: .group, isFromUser: false,
            senderId: 42, type: "TEXT", content: "我是 42 号成员", searchContent: "",
            timestamp: 1_000
        )

        let history = try messages.history(conversationId: 9, type: .group, limit: 10)
        XCTAssertEqual(history.first?.senderId, 42,
                       "senderId 读不回来，群聊就分不出是谁说的")
    }

    // MARK: - 记忆作用域（第 279 轮）

    /// 群聊必须带 `group_id` —— 引擎靠它把记忆归到 `GROUP`。
    ///
    /// 不带的话（第 279 轮之前就是写死 `nil`），群里说的话会写进
    /// **发言角色自己的** `COMPANION` 记忆，群聊又召不回群里的记忆。
    func testRequestGroupIdForGroupChat() {
        XCTAssertEqual(
            GroupChatOrchestrator.requestGroupId(conversationType: .group, companionId: 42),
            42, "群聊的 group_id 就是群 id（companionId 在群聊里就是它）")
    }

    /// **单聊绝不能带群 id。**
    ///
    /// 带了就等于把角色 id 当群 id 用：记忆会被写进一个不存在的"群"，
    /// 而且不报错 —— 只表现为"它记不住我说的话"。
    func testRequestGroupIdNilForSingleChat() {
        XCTAssertNil(GroupChatOrchestrator.requestGroupId(conversationType: .chat, companionId: 7))
    }

    /// 群聊但没绑定会话 id（异常态）→ `nil`，不要编一个 0 出来。
    /// 编 0 会让所有这类会话共用同一个 `source_id` 的记忆。
    func testRequestGroupIdNilWhenUnbound() {
        XCTAssertNil(GroupChatOrchestrator.requestGroupId(conversationType: .group, companionId: nil))
    }

    // MARK: - 轮转顺序

    /// 名字映射的键必须是**字符串** —— Rust 侧 `as_object()` 只接受字符串键，
    /// 传数字键会被 serde 拒绝，然后 name map 静默失效。
    func testNameMapUsesStringKeys() throws {
        let members = [
            GroupChatOrchestrator.Member(id: 1, name: "小鱼"),
            GroupChatOrchestrator.Member(id: 2, name: "阿岚"),
        ]
        let json = GroupChatOrchestrator.nameMapJSON(members)
        let data = try XCTUnwrap(json.data(using: .utf8))
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])

        XCTAssertEqual(parsed["1"], "小鱼")
        XCTAssertEqual(parsed["2"], "阿岚")
        XCTAssertEqual(parsed.count, 2)
    }

    func testNameMapEmpty() {
        XCTAssertEqual(GroupChatOrchestrator.nameMapJSON([]), "{}")
    }

    /// 群聊成员会话必须能看到群历史（含用户刚发的那句 + 前面成员的回复）。
    ///
    /// `AgentTurnRequest` 没有独立的 query 字段 —— 本轮输入只能靠
    /// `history_json` 的最后一条 user 消息承载。群聊每轮给每位成员新建
    /// `ChatSession`，若不先 `loadHistory` 就会拿空历史去请求模型。
    @MainActor
    func testMemberSessionSeesGroupHistory() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let messages = MessageRepository(database: database)
        let groupId: Int64 = 9

        try messages.insert(conversationId: groupId, conversationType: .group,
                            isFromUser: true, senderId: 0, type: "TEXT",
                            content: "今晚吃什么", searchContent: "今晚吃什么", timestamp: 1_000)

        // 第一位发言的成员：此刻群里只有用户刚发的那句 —— 历史必须以 user 消息收尾，
        // 否则模型根本看不到本轮输入（旧实现的历史是空的）。
        let first = GroupChatOrchestrator.makeMemberSession(
            groupId: groupId,
            speaker: GroupChatOrchestrator.Member(id: 11, name: "小鱼"),
            repository: messages
        )
        XCTAssertTrue(first.hasLoadedHistory)
        let firstHistory = first.historyForRequest(limit: 20).history
        XCTAssertEqual(firstHistory.last?.role, .user, "本轮用户消息要在最后一条 user 消息里")
        XCTAssertEqual(firstHistory.last?.content, "今晚吃什么")

        // 第一位成员回复落库后，第二位成员的新会话要能看到这句回复（串行"接着说"）。
        try messages.insert(conversationId: groupId, conversationType: .group,
                            isFromUser: false, senderId: 11, type: "TEXT",
                            content: "我想吃火锅", searchContent: "我想吃火锅", timestamp: 2_000)
        let second = GroupChatOrchestrator.makeMemberSession(
            groupId: groupId,
            speaker: GroupChatOrchestrator.Member(id: 22, name: "阿岚"),
            repository: messages
        )
        XCTAssertEqual(second.requestCompanionId, 22, "引擎用的 companion_id 是当前发言成员")
        let history = second.historyForRequest(limit: 20).history
        XCTAssertTrue(history.contains { $0.role == .user && $0.content == "今晚吃什么" },
                      "用户本轮的话要在历史里")
        XCTAssertTrue(history.contains { $0.content == "我想吃火锅" },
                      "前面成员的发言也要在历史里")
    }

    /// 群聊发给引擎的 companion_id 必须是**当前发言成员**，不是群 id。
    ///
    /// 引擎拿它去 `companions` 表加载人设；传群 id 会撞上同号角色
    /// （两张表各自自增），所有成员都用同一个人的口吻说话。
    @MainActor
    func testRequestCompanionIdIsSpeakerForGroup() {
        let group = ChatSession(companionId: 9, conversationType: .group, speakerId: 42)
        XCTAssertEqual(group.requestCompanionId, 42)
        let single = ChatSession(companionId: 7)
        XCTAssertEqual(single.requestCompanionId, 7, "单聊不变：角色自己")
    }

    /// 单聊 senderId 两端恒 0（Android 契约）；群聊只有助手消息记发言成员。
    func testStoredSenderIdSeparatesSingleAndGroup() {
        XCTAssertEqual(ChatSession.storedSenderId(conversationType: .chat, personaId: 7,
                                                  isFromUser: true), 0,
                       "单聊用户消息恒 0（不能写角色 id）")
        XCTAssertEqual(ChatSession.storedSenderId(conversationType: .chat, personaId: 7,
                                                  isFromUser: false), 0,
                       "单聊助手消息恒 0（不能写角色 id）")
        XCTAssertEqual(ChatSession.storedSenderId(conversationType: .group, personaId: 42,
                                                  isFromUser: false), 42,
                       "群聊助手消息记发言成员")
        XCTAssertEqual(ChatSession.storedSenderId(conversationType: .group, personaId: 42,
                                                  isFromUser: true), 0,
                       "群聊用户消息恒 0")
    }

    // MARK: - 名册从库里来（第 278 轮）

    /// 这一节守的是一件事：**名册真的会从库里读出来并下发**。
    ///
    /// 之前 `ChatSession` 把 `companionNameMapJson` 写死成 `nil`，
    /// 群里每个角色都看不见彼此 —— 而当时 812 个测试全绿，
    /// 因为没有任何一条断言碰过"这一轮到底下发了什么"。
    func testNameMapFromDatabaseHasEveryMember() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let companions = CompanionRepository(database: database)
        let a = try companions.create(name: "小鱼", personality: "")
        let b = try companions.create(name: "阿岚", personality: "")
        let groupId = try ConversationRepository(database: database)
            .createGroup(name: "茶话会", companionIds: [a, b])

        let json = try XCTUnwrap(
            GroupChatOrchestrator.nameMapJSON(groupId: groupId, database: database))
        let parsed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])

        XCTAssertEqual(parsed[String(a)], "小鱼")
        XCTAssertEqual(parsed[String(b)], "阿岚")
        XCTAssertEqual(parsed.count, 2, "两个成员都要在，少一个角色就会对着空气说话")
    }

    /// 只有一个人时**不下发**。
    ///
    /// Rust 侧按「条目 > 1」才渲染「群聊成员」，所以这里给 `nil` 与给 `"{}"`
    /// 渲染结果一样；但一个人不是群聊，prompt 里多一行成员表只会让它演独角戏。
    func testNameMapNilForSingleMemberGroup() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let only = try CompanionRepository(database: database)
            .create(name: "独苗", personality: "")
        let groupId = try ConversationRepository(database: database)
            .createGroup(name: "一个人的群", companionIds: [only])

        XCTAssertNil(GroupChatOrchestrator.nameMapJSON(groupId: groupId, database: database),
                     "不足两人就不是群聊")
    }

    func testNameMapNilWhenGroupMissing() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertNil(GroupChatOrchestrator.nameMapJSON(groupId: 999, database: database),
                     "群不存在时不能编出一个空名单下发给模型")
    }

    /// 角色被删掉后 `companionIds` 里会留残 id —— 名册按**实际还在的人**算。
    ///
    /// 三个人的群删掉一个，剩下两人仍要下发，且坏 id 不能占位
    /// （否则模型会以为群里有个叫「成员」的人）。
    func testNameMapDropsDeletedCompanion() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let companions = CompanionRepository(database: database)
        let a = try companions.create(name: "小鱼", personality: "")
        let gone = try companions.create(name: "已离开", personality: "")
        let c = try companions.create(name: "阿岚", personality: "")
        let groupId = try ConversationRepository(database: database)
            .createGroup(name: "三人行", companionIds: [a, gone, c])

        try companions.delete(id: gone)

        let json = try XCTUnwrap(
            GroupChatOrchestrator.nameMapJSON(groupId: groupId, database: database))
        let parsed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])
        XCTAssertEqual(parsed.count, 2)
        XCTAssertNil(parsed[String(gone)], "被删掉的角色不能留在名册里")
        XCTAssertEqual(parsed[String(a)], "小鱼")
        XCTAssertEqual(parsed[String(c)], "阿岚")
    }

    /// 两人群里删掉一个 → 只剩一人 → 回到 `nil`。
    func testNameMapNilAfterMembersDropBelowMinimum() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let companions = CompanionRepository(database: database)
        let a = try companions.create(name: "小鱼", personality: "")
        let b = try companions.create(name: "阿岚", personality: "")
        let groupId = try ConversationRepository(database: database)
            .createGroup(name: "两人行", companionIds: [a, b])

        try companions.delete(id: b)

        XCTAssertNil(GroupChatOrchestrator.nameMapJSON(groupId: groupId, database: database))
    }

    /// 发言顺序轮转：每轮换一个人开头，但**顺序本身可预测**（不是随机）。
    func testSpeakingOrderRotates() {
        let members = [
            GroupChatOrchestrator.Member(id: 1, name: "A"),
            GroupChatOrchestrator.Member(id: 2, name: "B"),
            GroupChatOrchestrator.Member(id: 3, name: "C"),
        ]
        XCTAssertEqual(GroupChatOrchestrator.speakingOrder(members, turnIndex: 0).map(\.id), [1, 2, 3])
        XCTAssertEqual(GroupChatOrchestrator.speakingOrder(members, turnIndex: 1).map(\.id), [2, 3, 1])
        XCTAssertEqual(GroupChatOrchestrator.speakingOrder(members, turnIndex: 2).map(\.id), [3, 1, 2])
        // 回到起点 —— 周期必须是人数
        XCTAssertEqual(GroupChatOrchestrator.speakingOrder(members, turnIndex: 3).map(\.id), [1, 2, 3])
    }

    /// 每个人都能轮到开头，且**成员集合不变**（不能因为轮转丢了人）。
    func testRotationCoversEveryoneAsFirstSpeaker() {
        let members = (1...4).map { GroupChatOrchestrator.Member(id: Int64($0), name: "M\($0)") }
        var firstSpeakers: Set<Int64> = []
        for turn in 0..<members.count {
            let order = GroupChatOrchestrator.speakingOrder(members, turnIndex: turn)
            firstSpeakers.insert(order[0].id)
            XCTAssertEqual(Set(order.map(\.id)), Set(members.map(\.id)), "轮转不能丢人")
        }
        XCTAssertEqual(firstSpeakers.count, members.count, "每个人都该轮到开头")
    }

    func testSpeakingOrderSingleMember() {
        let members = [GroupChatOrchestrator.Member(id: 1, name: "独苗")]
        XCTAssertEqual(GroupChatOrchestrator.speakingOrder(members, turnIndex: 5).map(\.id), [1])
    }
}
