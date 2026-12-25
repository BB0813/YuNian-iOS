import GRDB
import XCTest

/// 单聊的**语音消息**（第 295 轮）。
///
/// ## 这套测试要挡住的错
///
/// 1. **语音消息触发模型回合** —— 引擎**没有 ASR**，它听不见音频。
///    硬触发一回合，模型收到的是一条它听不到的消息，
///    只会给出驴唇不对马嘴的回应 —— 而用户明明只是发了段语音。
///    语音是**表达**，不是**提问**（与群聊同一口径）。
/// 2. **语音消息落库后读不回来** —— 正文留空、音频在 `linkString` 里，
///    `type` 必须是 `AUDIO`；读回时按 `type` 认出「这是语音」。
///    写错 type 的话，重启后气泡会退化成空方块。
/// 3. **空正文进了 FTS** —— 搜不到任何有意义的东西，
///    还把索引撑大（与图片路径一致）。
///
@testable import YuNian
final class VoiceMessageTests: XCTestCase {

    private func makeDatabase() throws -> (YuNianDatabase, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let database = try YuNianDatabase(databaseURL: dir.appendingPathComponent("yunian_database"))
        return (database, dir)
    }

    /// 造一个最小的 m4a 字节（只是要一个非空文件；解码不在这条路径上）。
    private func makeAudioFile(in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("voice.m4a")
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: url)
        return url
    }

    // MARK: - 附件构造

    /// 语音附件能从文件读出来。
    func testAudioAttachmentReadsFromFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice_att_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = try makeAudioFile(in: dir)
        let attachment = try XCTUnwrap(MessageAttachment.fromAudioURL(url))
        XCTAssertEqual(attachment.kind, .audio)
        XCTAssertEqual(attachment.fileExtension, "m4a")
        XCTAssertEqual(attachment.data, Data([0x00, 0x01, 0x02, 0x03]))
    }

    /// 读不出来的文件 → nil（不是"造一个空附件"）。
    func testAudioAttachmentFromMissingFileIsNil() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("no_such_\(UUID().uuidString).m4a")
        XCTAssertNil(MessageAttachment.fromAudioURL(missing))
    }

    // MARK: - 落库口径

    /// 语音消息落库：`type` = AUDIO、正文空、`searchContent` 空、附件文件名在 linkString。
    ///
    /// 这条直接对着 `MessageRepository` 的契约写 —— 与群聊语音逐字一致。
    func testVoiceMessageRowShape() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let messages = MessageRepository(database: database)

        let attachment = MessageAttachment(kind: .audio, data: Data([1, 2, 3]),
                                           url: nil, fileExtension: "m4a")
        let saved = try XCTUnwrap(AttachmentStore.save(attachment))
        defer { try? FileManager.default.removeItem(at: saved.url) }

        let audioId = try messages.insert(
            conversationId: 7, conversationType: .chat,
            isFromUser: true, senderId: 0,
            type: MessageProtocol.audioType, content: "", searchContent: "",
            attachmentFileName: saved.fileName
        )

        let rows = try messages.history(conversationId: 7, type: .chat, limit: 100)
        let row = try XCTUnwrap(rows.first { $0.messageId == audioId })
        XCTAssertEqual(row.type, MessageProtocol.audioType, "type 必须是 AUDIO，否则重启后气泡退化")
        XCTAssertEqual(row.content, "", "正文留空（音频在 linkString 里）")
        XCTAssertEqual(row.linkString, saved.fileName, "附件文件名要能读回来")
        XCTAssertTrue(row.isFromUser)
        XCTAssertEqual(row.senderId, 0, "单聊里用户自己的 senderId 恒 0（Android 契约）")
    }

    /// 空正文不进 FTS —— 与图片、表情同一条口径。
    func testVoiceMessageIsNotSearchable() throws {
        let (database, dir) = try makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let messages = MessageRepository(database: database)

        let audioId = try messages.insert(
            conversationId: 7, conversationType: .chat,
            isFromUser: true, senderId: 0,
            type: MessageProtocol.audioType, content: "", searchContent: "",
            attachmentFileName: "voice.m4a"
        )

        let hits = try messages.search(conversationId: 7, type: .chat, query: "语音")
        XCTAssertFalse(hits.contains { $0.id == audioId },
                       "空正文的语音消息不该进搜索结果")
    }

    /// 预览文案是「[语音]」，不是空串。
    func testVoiceMessagePreviewText() {
        XCTAssertEqual(MessageProtocol.previewText(type: "AUDIO", content: ""), "[语音]")
    }
}
