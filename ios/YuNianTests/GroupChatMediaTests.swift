import GRDB
import XCTest

/// 群聊的表情与图片（第 280 轮）。
///
/// ## 这套测试要守住的三件事
///
/// 1. **表情靠正文认，不靠 type** —— 表情落库时 `type` 是 `TEXT`
///    （全仓约定），只认 `type == STICKER` 的话群里永远显示 `[12]` 字面量。
/// 2. **图片没有文件引用时不能变成空气泡** —— 旧行、备份丢文件都会到这一步，
///    退回 `[图片]` 文字比"什么都没有"好，用户至少知道这里曾有张图。
/// 3. **落盘命名只有一份规则** —— 群聊与单聊共用 `AttachmentStore`；
///    分叉的后果是"历史装载认不出某些图"，而且只在部分设备上出现。
@testable import YuNian
final class GroupChatMediaTests: XCTestCase {

    // MARK: - 表情协议

    func testStickerEntryIdParsesPlainBracketNumber() {
        XCTAssertEqual(MessageProtocol.stickerEntryId(from: "[12]"), 12)
        XCTAssertEqual(MessageProtocol.stickerEntryId(from: "[0]"), 0,
                       "0 是合法 id：判据不能用 > 0")
    }

    func testStickerEntryIdRejectsLookalikes() {
        XCTAssertNil(MessageProtocol.stickerEntryId(from: "[]"))
        XCTAssertNil(MessageProtocol.stickerEntryId(from: "[abc]"))
        XCTAssertNil(MessageProtocol.stickerEntryId(from: "[12"))
        XCTAssertNil(MessageProtocol.stickerEntryId(from: "12]"))
        XCTAssertNil(MessageProtocol.stickerEntryId(from: "[[12]]"),
                     "双层方括号不是协议写法")
        XCTAssertNil(MessageProtocol.stickerEntryId(from: "我买了[2]个"),
                     "正文中间出现方括号不能被当成表情 —— 那是用户真写的字")
    }

    func testStickerContentRoundTrip() {
        for id: Int64 in [1, 7, 12, 999] {
            XCTAssertEqual(MessageProtocol.stickerEntryId(from: MessageProtocol.stickerContent(entryId: id)), id)
        }
    }

    // MARK: - 图片文字

    func testImageTextFallsBackWhenCaptionEmpty() {
        XCTAssertEqual(MessageProtocol.imageText(caption: ""), MessageProtocol.imageFallbackText)
        XCTAssertEqual(MessageProtocol.imageText(caption: "   \n "), MessageProtocol.imageFallbackText)
        XCTAssertEqual(MessageProtocol.imageText(caption: "看看这个"), "看看这个")
    }

    // MARK: - 形态判定

    private func row(type: String = "TEXT",
                     content: String,
                     link: String? = nil) -> MessageRepository.HistoryRow {
        MessageRepository.HistoryRow(messageId: 1, isFromUser: true, timestamp: 0,
                                     type: type, turnId: nil, content: content,
                                     searchContent: nil, linkString: link, senderId: 0)
    }

    func testClassifyPlainText() {
        XCTAssertEqual(GroupBubble.classify(row(content: "晚上吃什么")), .text("晚上吃什么"))
    }

    /// **关键**：表情落库时 `type` 是 `TEXT`，只按 type 判会漏。
    func testClassifyStickerEvenThoughTypeIsText() {
        XCTAssertEqual(GroupBubble.classify(row(type: "TEXT", content: "[7]")), .sticker(entryId: 7))
    }

    func testClassifyImageWithLink() {
        XCTAssertEqual(GroupBubble.classify(row(type: "IMAGE", content: "", link: "img_1_abc.jpg")),
                       .image(link: "img_1_abc.jpg", caption: MessageProtocol.imageFallbackText))
    }

    func testClassifyImageKeepsCaption() {
        XCTAssertEqual(GroupBubble.classify(row(type: "IMAGE", content: "今天的日落", link: "a.jpg")),
                       .image(link: "a.jpg", caption: "今天的日落"))
    }

    /// 文件引用丢了：退回文字而不是空气泡。
    func testClassifyImageWithoutLinkDegradesToText() {
        XCTAssertEqual(GroupBubble.classify(row(type: "IMAGE", content: "", link: nil)),
                       .text(MessageProtocol.imageFallbackText))
        XCTAssertEqual(GroupBubble.classify(row(type: "IMAGE", content: "", link: "   ")),
                       .text(MessageProtocol.imageFallbackText))
    }

    /// 老行 / 备份来的行可能写小写 —— Android 读端也做 `uppercase()` 容错。
    func testClassifyAcceptsLowercaseImageType() {
        XCTAssertEqual(GroupBubble.classify(row(type: "image", content: "", link: "b.jpg")),
                       .image(link: "b.jpg", caption: MessageProtocol.imageFallbackText))
    }

    func testClassifyEmptyTextIsStillVisible() {
        XCTAssertEqual(GroupBubble.classify(row(content: "")), .text(GroupBubble.emptyTextFallback))
        XCTAssertEqual(GroupBubble.classify(row(content: "  \n ")), .text(GroupBubble.emptyTextFallback))
    }

    // MARK: - 列表预览

    /// 非文本消息的正文是空串 —— 预览必须按类型给标签，否则整行是空白。
    func testPreviewTextByType() {
        XCTAssertEqual(MessageProtocol.previewText(type: "IMAGE", content: ""), "[图片]")
        XCTAssertEqual(MessageProtocol.previewText(type: "audio", content: ""), "[语音]")
        XCTAssertEqual(MessageProtocol.previewText(type: "VIDEO", content: ""), "[视频]")
        XCTAssertEqual(MessageProtocol.previewText(type: "TEXT", content: "晚上好"), "晚上好")
        XCTAssertEqual(MessageProtocol.previewText(type: nil, content: nil),
                       "还没有聊天记录，开始聊天吧")
    }

    /// 表情的 `type` 是 `TEXT`，只能靠正文协议认出来。
    func testPreviewTextRecognizesStickerProtocol() {
        XCTAssertEqual(MessageProtocol.previewText(type: "TEXT", content: "[7]"), "[表情]")
        XCTAssertEqual(MessageProtocol.previewText(type: "STICKER", content: ""), "[表情]")
        XCTAssertEqual(MessageProtocol.previewText(type: "TEXT", content: "我买了[2]个"), "我买了[2]个",
                       "句中的方括号不是表情")
    }

    // MARK: - 群摘要

    private func makeDatabase() throws -> (YuNianDatabase, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("groupmedia_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try YuNianDatabase(databaseURL: dir.appendingPathComponent("yunian_database")), dir)
    }

    /// 群列表行要的摘要：最后一条**可见**消息 + 条数，口径与会话列表逐字一致。
    func testGroupSummaryTakesLatestVisibleMessage() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = ConversationRepository(database: database)
        let messages = MessageRepository(database: database)
        let groupId = try repo.createGroup(name: "测试群", companionIds: [1, 2])

        try messages.insert(conversationId: groupId, conversationType: .group,
                            isFromUser: true, senderId: 0, type: "TEXT",
                            content: "第一句", searchContent: "第一句", timestamp: 1_000)
        // 思考过程比最后一句还新 —— 不能被当成"最后一条"。
        try messages.insert(conversationId: groupId, conversationType: .group,
                            isFromUser: false, senderId: 2, type: "REASONING",
                            content: "内心戏", searchContent: "", timestamp: 4_000)
        try messages.insert(conversationId: groupId, conversationType: .group,
                            isFromUser: false, senderId: 2, type: "TEXT",
                            content: "回应", searchContent: "回应", timestamp: 3_000)

        let summary = try XCTUnwrap(repo.groupSummaries()[groupId])
        XCTAssertEqual(summary.messageCount, 2, "REASONING 不计入可见条数")
        XCTAssertEqual(summary.lastMessageAt, 3_000)
        XCTAssertEqual(summary.lastSenderId, 2, "群里最后一句是谁说的要能读出来")
        XCTAssertFalse(summary.lastFromUser)
        XCTAssertEqual(summary.preview, "回应")
    }

    /// 单聊消息不能混进群摘要 —— 群会话按 `conversationType = 'group'` 过滤。
    func testGroupSummaryIgnoresChatMessages() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = ConversationRepository(database: database)
        let messages = MessageRepository(database: database)
        let groupId = try repo.createGroup(name: "测试群", companionIds: [1, 2])

        try messages.insert(conversationId: groupId, conversationType: .chat,
                            isFromUser: true, senderId: 0, type: "TEXT",
                            content: "私聊", searchContent: "私聊", timestamp: 9_000)

        XCTAssertNil(try repo.groupSummaries()[groupId])
    }

    // MARK: - 附件落盘

    /// 落盘必须留下文件、扩展名对得上、名字带 `img_` 前缀（历史清理按它认）。
    func testAttachmentStoreWritesFile() throws {
        let attachment = MessageAttachment(kind: .image, data: Data([0xFF, 0xD8, 0xFF]),
                                           url: nil, fileExtension: "jpg")
        let saved = try XCTUnwrap(AttachmentStore.save(attachment))
        defer { try? FileManager.default.removeItem(at: saved.url) }

        XCTAssertTrue(saved.fileName.hasPrefix("img_"), "命名规则要能被历史清理认出来")
        XCTAssertTrue(saved.fileName.hasSuffix(".jpg"), "扩展名要跟着附件走")
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.url.path))
        XCTAssertEqual(try Data(contentsOf: saved.url), attachment.data)
    }

    /// 既没有字节也没有 URL：报失败，而不是写一个 0 字节文件。
    func testAttachmentStoreRejectsEmptyAttachment() {
        let empty = MessageAttachment(kind: .image, data: nil, url: nil, fileExtension: "jpg")
        XCTAssertNil(AttachmentStore.save(empty))
    }

    // MARK: - 群内语音消息（第 293 轮）

    func testClassifyAudioWithLink() {
        XCTAssertEqual(GroupBubble.classify(row(type: "AUDIO", content: "", link: "img_1_abc.m4a")),
                       .audio(link: "img_1_abc.m4a"))
    }

    /// 老行 / 备份来的行可能写小写 —— 与图片同一套容错。
    func testClassifyAcceptsLowercaseAudioType() {
        XCTAssertEqual(GroupBubble.classify(row(type: "audio", content: "", link: "v.m4a")),
                       .audio(link: "v.m4a"))
    }

    /// 文件引用丢了：退回 `[语音]` 文字，而不是一个看不见的空气泡。
    func testClassifyAudioWithoutLinkDegradesToText() {
        XCTAssertEqual(GroupBubble.classify(row(type: "AUDIO", content: "", link: nil)),
                       .text(MessageProtocol.audioFallbackText))
        XCTAssertEqual(GroupBubble.classify(row(type: "AUDIO", content: "", link: "   ")),
                       .text(MessageProtocol.audioFallbackText))
    }

    /// 语音附件的落盘：扩展名跟着附件走（m4a），文件内容原样。
    func testAudioAttachmentStoreWritesM4A() throws {
        let attachment = MessageAttachment(kind: .audio, data: Data([0x01, 0x02, 0x03]),
                                           url: nil, fileExtension: "m4a")
        let saved = try XCTUnwrap(AttachmentStore.save(attachment))
        defer { try? FileManager.default.removeItem(at: saved.url) }
        XCTAssertTrue(saved.fileName.hasSuffix(".m4a"))
        XCTAssertEqual(try Data(contentsOf: saved.url), attachment.data)
    }

    // MARK: - 群聊多选删除（第 293 轮）

    /// 删一条群语音消息：库行 + 同回合 REASONING + 附件文件 + FTS 一起清，
    /// 其他群消息不受影响。
    func testDeleteGroupMessageRemovesAttachmentReasoningAndFTS() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let messages = MessageRepository(database: database)
        let groupId = try ConversationRepository(database: database)
            .createGroup(name: "测试群", companionIds: [1, 2])

        let attachment = MessageAttachment(kind: .audio, data: Data([1, 2, 3]),
                                           url: nil, fileExtension: "m4a")
        let saved = try XCTUnwrap(AttachmentStore.save(attachment))
        defer { try? FileManager.default.removeItem(at: saved.url) }

        let turnId = "turn-group-1"
        let audioId = try messages.insert(
            conversationId: groupId, conversationType: .group,
            isFromUser: true, senderId: 0,
            type: MessageProtocol.audioType, content: "", searchContent: "",
            turnId: turnId, attachmentFileName: saved.fileName
        )
        let reasoningId = try messages.insert(
            conversationId: groupId, conversationType: .group,
            isFromUser: false, senderId: 2,
            type: MessageProtocol.reasoningType, content: "思考", searchContent: "思考",
            turnId: turnId
        )
        let keepId = try messages.insert(
            conversationId: groupId, conversationType: .group,
            isFromUser: true, senderId: 0,
            type: "TEXT", content: "留下这句", searchContent: "留下这句"
        )

        let rows = try messages.history(conversationId: groupId, type: .group, limit: 100)
        let target = try XCTUnwrap(rows.first { $0.messageId == audioId })
        XCTAssertEqual(GroupBubble.classify(target), .audio(link: saved.fileName))

        XCTAssertTrue(GroupMessageDeletion.delete(row: target, repository: messages))
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.url.path),
                       "附件文件要跟着消息一起删")

        let remaining = try messages.history(conversationId: groupId, type: .group, limit: 100)
        XCTAssertEqual(remaining.map(\.messageId), [keepId],
                       "同回合 REASONING 要清掉，其他消息不能动")
        XCTAssertFalse(remaining.contains { $0.messageId == reasoningId })

        let leftover = try database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM message_search_index WHERE rowid IN (?, ?)",
                             arguments: [audioId, reasoningId]) ?? -1
        }
        XCTAssertEqual(leftover, 0, "FTS 里不能残留被删的行（否则搜得到、点不开）")
    }

    /// 删除不存在的 id 不能抛错/影响其他行（多选里混进已被删的行）。
    func testDeleteMissingGroupRowIsHarmless() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let messages = MessageRepository(database: database)
        let ghost = MessageRepository.HistoryRow(
            messageId: 999_999, isFromUser: true, timestamp: 0,
            type: "TEXT", turnId: nil, content: "不存在", searchContent: nil,
            linkString: nil, senderId: 0
        )
        XCTAssertTrue(GroupMessageDeletion.delete(row: ghost, repository: messages))
    }
}
