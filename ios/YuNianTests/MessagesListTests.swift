import GRDB
import XCTest

/// v7 消息列表：单聊与群聊**合并**成一张表（第 295 轮 P2/P6）。
///
/// ## 这套测试要挡住的几类错
///
/// 1. **排序错**：合并后的第一行必须是"最近说过话的那个"。
///    一个从没聊过的群如果因为"建群时间新"就压在刚聊过的会话上面，
///    用户打开列表第一眼看到的是"我没说过话的那个" —— 症状极像 bug 但不是。
/// 2. **筛选漏项**：分段控件说"只看群聊"却混进了单聊，
///    或者搜"某句话"却搜不到 —— 因为群预览不参与匹配。
/// 3. **置顶/免打扰串号**：群 id 与角色 id 都从 1 开始，
///    放同一个键里就会出现"置顶了 A 群，B 角色也置顶了"。
///
@testable import YuNian
final class MessagesListTests: XCTestCase {

    private func makeRepo() throws -> (ApiConfigRepository, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("msglist_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let database = try YuNianDatabase(databaseURL: dir.appendingPathComponent("yunian_database"))
        return (ApiConfigRepository(database: database), dir)
    }

    /// 造一条会话行。
    private func chatRow(id: Int64, name: String,
                          lastMessage: String? = "hi", at: Int64? = 100) -> ConversationRepository.ConvRow {
        var row = ConversationRepository.ConvRow(
            companionId: id, name: name, avatarUrl: nil,
            lastMessage: lastMessage, lastMessageType: "TEXT",
            lastMessageAt: at, lastMessageFromUser: false)
        row.hasUnread = false
        return row
    }

    /// 造一条群行。
    private func groupRow(id: Int64, name: String, members: Int = 2) -> ConversationRepository.GroupRow {
        ConversationRepository.GroupRow(groupId: id, name: name, avatarUrl: nil, memberCount: members)
    }

    /// 造一条群摘要。
    private func summary(count: Int = 3, at: Int64? = 100,
                         fromUser: Bool = false, senderId: Int64 = 0,
                         preview: String = "群里的消息") -> ConversationRepository.GroupSummary {
        ConversationRepository.GroupSummary(messageCount: count, lastMessageAt: at,
                                            lastFromUser: fromUser, lastSenderId: senderId,
                                            preview: preview)
    }

    // MARK: - 合并

    func testMergeKeepsBothChatsAndGroups() {
        let items = MessagesListItem.merge(
            chats: [chatRow(id: 1, name: "小鱼")],
            groups: [groupRow(id: 1, name: "NightClub")],
            summaries: [1: summary()],
            filter: .all, query: "")
        XCTAssertEqual(items.count, 2, "单聊与群聊必须都在同一张表里")
        XCTAssertTrue(items.contains { $0.name == "小鱼" })
        XCTAssertTrue(items.contains { $0.name == "NightClub" })
    }

    /// 群 id 与角色 id 撞号时，两条都要在（id 相同不代表是同一个东西）。
    func testMergeKeepsItemsWithCollidingIds() {
        let items = MessagesListItem.merge(
            chats: [chatRow(id: 1, name: "角色一")],
            groups: [groupRow(id: 1, name: "群一")],
            summaries: [:],
            filter: .all, query: "")
        XCTAssertEqual(items.count, 2, "id 撞号不该让其中一条被吞掉")
        XCTAssertEqual(Set(items.map(\.id)).count, 2, "两类项的 id 必须带类型前缀才不撞")
    }

    // MARK: - 排序

    /// 有消息的按时间倒序。
    func testSortedByLastMessageTimeDescending() {
        let items = MessagesListItem.merge(
            chats: [chatRow(id: 1, name: "旧", at: 100), chatRow(id: 2, name: "新", at: 300)],
            groups: [], summaries: [:],
            filter: .all, query: "")
        XCTAssertEqual(items.map(\.name), ["新", "旧"])
    }

    /// 没消息的排**最后** —— 不能因为"建群时间新"就压在刚聊过的会话上面。
    func testItemsWithoutMessagesSortLast() {
        let items = MessagesListItem.merge(
            chats: [chatRow(id: 1, name: "聊过", at: 100),
                    chatRow(id: 2, name: "没聊过", at: nil)],
            groups: [groupRow(id: 3, name: "新群")],
            summaries: [:],
            filter: .all, query: "")
        XCTAssertEqual(items.first?.name, "聊过", "最近说过话的必须排第一")
        XCTAssertEqual(items.last?.name, "新群", "没消息的排最后")
    }

    /// 两条都没消息时按名字排 —— 顺序必须**稳定**，否则每次刷新列表都在跳。
    func testItemsWithoutMessagesSortByNameStably() {
        let items = MessagesListItem.merge(
            chats: [chatRow(id: 1, name: "乙", at: nil), chatRow(id: 2, name: "甲", at: nil)],
            groups: [], summaries: [:],
            filter: .all, query: "")
        XCTAssertEqual(items.map(\.name), ["甲", "乙"])
    }

    // MARK: - 分段筛选

    func testFilterChatsOnlyKeepsChats() {
        let items = MessagesListItem.merge(
            chats: [chatRow(id: 1, name: "小鱼")],
            groups: [groupRow(id: 2, name: "群")],
            summaries: [:],
            filter: .chats, query: "")
        XCTAssertEqual(items.map(\.name), ["小鱼"])
    }

    func testFilterGroupsOnlyKeepsGroups() {
        let items = MessagesListItem.merge(
            chats: [chatRow(id: 1, name: "小鱼")],
            groups: [groupRow(id: 2, name: "群")],
            summaries: [:],
            filter: .groups, query: "")
        XCTAssertEqual(items.map(\.name), ["群"])
    }

    // MARK: - 搜索

    /// 搜索要匹配**名字**。
    func testSearchMatchesName() {
        let items = MessagesListItem.merge(
            chats: [chatRow(id: 1, name: "小鱼"), chatRow(id: 2, name: "阿岚")],
            groups: [], summaries: [:],
            filter: .all, query: "小")
        XCTAssertEqual(items.map(\.name), ["小鱼"])
    }

    /// 搜索要匹配**最后一条正文** —— 用户记得的是"说过的那句话"。
    func testSearchMatchesLastMessage() {
        let items = MessagesListItem.merge(
            chats: [chatRow(id: 1, name: "小鱼", lastMessage: "记得吃早饭"),
                    chatRow(id: 2, name: "阿岚", lastMessage: "今天天气不错")],
            groups: [], summaries: [:],
            filter: .all, query: "早饭")
        XCTAssertEqual(items.map(\.name), ["小鱼"])
    }

    /// **群预览也参与匹配** —— 用户找的是"群里说过的那句话"。
    func testSearchMatchesGroupPreview() {
        let items = MessagesListItem.merge(
            chats: [], groups: [groupRow(id: 1, name: "群")],
            summaries: [1: summary(preview: "大家今晚聚一下")],
            filter: .all, query: "今晚")
        XCTAssertEqual(items.map(\.name), ["群"])
    }

    /// 空查询不该过滤掉任何东西（哪怕预览是空的）。
    func testBlankQueryKeepsEverything() {
        let items = MessagesListItem.merge(
            chats: [chatRow(id: 1, name: "小鱼", lastMessage: nil)],
            groups: [groupRow(id: 2, name: "群")],
            summaries: [:],
            filter: .all, query: "   ")
        XCTAssertEqual(items.count, 2, "空白查询 = 不过滤")
    }

    /// 名字排序**不能**跟着设备语言环境漂。
    ///
    /// 第 295 轮 CI 上踩到过：实现用的是 `localizedStandardCompare`，
    /// 它按**当前设备 locale** 排 —— 中文系统上按拼音、英文系统上退回码点序。
    /// 于是同一份列表在两种设备上顺序不同，而且测试在两种环境下结果不同
    /// （本机中文环境通过，CI 的英文环境失败）。
    ///
    /// 现在排序 locale 钉死为 `zh-Hans`，所以这条断言在任何环境下都成立。
    func testNameOrderDoesNotDependOnDeviceLocale() {
        let zh = MessagesListItem.nameOrderForTest("甲", "乙")
        // 甲(jiā) 在 乙(yǐ) 之前 —— 拼音序，不是 Unicode 码点序（乙 U+4E59 < 甲 U+7532）。
        XCTAssertTrue(zh, "甲必须在乙之前（拼音序）")
        XCTAssertFalse(MessagesListItem.nameOrderForTest("乙", "甲"))
    }

    /// 同名项的相对顺序也必须稳定（`sorted` 不保证稳定）。
    func testSameNameItemsHaveStableOrder() {
        let items = MessagesListItem.merge(
            chats: [chatRow(id: 2, name: "同名", at: nil), chatRow(id: 1, name: "同名", at: nil)],
            groups: [], summaries: [:],
            filter: .all, query: "")
        XCTAssertEqual(items.map(\.id), ["chat-1", "chat-2"],
                       "同名项必须按 id 兜底排序，否则每次刷新顺序会跳")
    }

    // MARK: - 置顶 / 免打扰的群作用域

    /// 群的置顶与免打扰必须**单独存** —— 群 id 与角色 id 都从 1 开始，
    /// 放同一个键里就会出现"置顶了 A 群，B 角色也莫名其妙置顶了"。
    func testGroupFlagsAreStoredSeparatelyFromChatFlags() throws {
        let (repo, dir) = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 角色 1 置顶 + 免打扰
        try ConversationFlagsStore.setPinned([1], in: repo)
        try ConversationFlagsStore.setMuted([1], in: repo)
        // 群 1 也置顶 + 免打扰
        try ConversationFlagsStore.setPinnedGroup([1], in: repo)
        try ConversationFlagsStore.setMutedGroup([1], in: repo)

        XCTAssertEqual(ConversationFlagsStore.loadPinned(from: repo), [1])
        XCTAssertEqual(ConversationFlagsStore.loadMuted(from: repo), [1])
        XCTAssertEqual(ConversationFlagsStore.loadPinnedGroup(from: repo), [1])
        XCTAssertEqual(ConversationFlagsStore.loadMutedGroup(from: repo), [1])
    }

    /// 改群的置顶**不能**动角色的置顶。
    func testChangingGroupPinnedDoesNotTouchChatPinned() throws {
        let (repo, dir) = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }

        try ConversationFlagsStore.setPinned([7], in: repo)
        try ConversationFlagsStore.setPinnedGroup([3], in: repo)

        XCTAssertEqual(ConversationFlagsStore.loadPinned(from: repo), [7],
                       "角色的置顶不该被群的置顶改动带偏")
        XCTAssertEqual(ConversationFlagsStore.loadPinnedGroup(from: repo), [3])
    }

    /// 群的键必须是**不同的键** —— 否则两套数据会互相覆盖。
    func testGroupFlagKeysDifferFromChatFlagKeys() {
        XCTAssertNotEqual(ConversationFlagsStore.pinnedKey, ConversationFlagsStore.pinnedGroupKey)
        XCTAssertNotEqual(ConversationFlagsStore.mutedKey, ConversationFlagsStore.mutedGroupKey)
    }
}
