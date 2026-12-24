import Foundation

/// 群聊里**一行库记录**该渲染成什么形态。
///
/// # 为什么需要它
///
/// 群聊页拿到的不是 `ChatSession.Message`，而是库里的一行
/// （`MessageRepository.HistoryRow`）—— 它没有 `isSticker` / `imageData`，
/// 只有 `type` / `content` / `linkString` 三样东西。
///
/// 但群聊里用户能发表情和图片（第 280 轮），三种形态混在同一条 `history` 里。
/// 把「怎么从这三个字段认出形态」写成纯函数，而不是散在 `body` 的 if 里：
///
/// - 判定错不会报错，只会**默默显示成文字** —— 用户看到的是 `[12]`、`[图片]`，
///   像是消息坏了。这种错只能靠测试盯，靠肉眼很难复现。
/// - 图片文件是否读得到是**视图**的事（文件可能被清、iCloud 没回），
///   不在这一层判定，否则同一条消息会因为设备状态不同而"变形"。
enum GroupBubble: Equatable {

    /// 普通文字（含所有我们识别不了的形态）。
    case text(String)
    /// 表情。`entryId` 指向 `sticker_entries`，由视图去取图。
    case sticker(entryId: Int64)
    /// 图片。`link` 是 `message_bodies.linkString`（文件名或绝对路径）。
    case image(link: String, caption: String)
    /// 语音（第 293 轮，群内语音消息）。`link` 同图片，是附件文件名或绝对路径；
    /// 时长不在这里算 —— 文件是否可读是视图的事（与图片同一原则）。
    case audio(link: String)

    /// 一条库行的形态。
    ///
    /// 判定顺序**不能换**：
    /// 1. 先认表情协议（`[12]`）—— 表情落库时 `type` 是 `TEXT`，
    ///    晚一步就会被当成普通文字。
    /// 2. 再认图片 —— `type == IMAGE` 且 `linkString` 非空才算真图片；
    ///    `linkString` 空了（旧行、备份丢文件）就退回文字，
    ///    正文用 `[图片]` 占位 —— 一个没有任何内容的空气泡比占位更让人困惑。
    /// 3. 再认语音 —— `type == AUDIO` 且 `linkString` 非空才算；
    ///    文件引用丢了同样退回 `[语音]` 文字占位。
    static func classify(_ row: MessageRepository.HistoryRow) -> GroupBubble {
        if let entryId = MessageProtocol.stickerEntryId(from: row.content) {
            return .sticker(entryId: entryId)
        }
        if row.type.uppercased() == MessageProtocol.imageType {
            let caption = MessageProtocol.imageText(caption: row.content)
            if let link = row.linkString,
               !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .image(link: link, caption: caption)
            }
            return .text(caption)
        }
        if row.type.uppercased() == MessageProtocol.audioType {
            if let link = row.linkString,
               !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .audio(link: link)
            }
            return .text(MessageProtocol.audioFallbackText)
        }
        let trimmed = row.content.trimmingCharacters(in: .whitespacesAndNewlines)
        // 空正文在群聊里没有任何渲染物 —— 会给出一条**看不见的气泡**。
        // 这不该发生，但真发生了要能看出「这里本来有一条消息」。
        return .text(trimmed.isEmpty ? Self.emptyTextFallback : row.content)
    }

    /// 正文为空时的替代文字。
    static let emptyTextFallback = "（这条消息内容为空）"
}

/// 群聊消息删除（B：多选删除的共用逻辑，抽出来便于单测）。
///
/// 删一条群消息要连带三样东西，漏掉哪一样都不报错、只会慢慢坏：
/// 1. 库行 + 正文 + FTS（`MessageRepository.delete` 负责，顺序敏感）；
/// 2. 同一回合的 REASONING 行（否则重启后思考过程可能挂到下一轮）；
/// 3. 附件文件（只删库行会留下永不引用的孤儿文件）。
enum GroupMessageDeletion {

    /// 删除一条群消息并清理附件。返回是否删掉了库行。
    @discardableResult
    static func delete(row: MessageRepository.HistoryRow,
                       repository: MessageRepository) -> Bool {
        // 删除前先记下附件路径：库行删掉后就查不到了。
        let attachmentLink = (try? repository.attachmentLink(messageId: row.messageId)) ?? nil
        do {
            try repository.delete(messageId: row.messageId)
            if let turnId = row.turnId {
                try? repository.deleteByTurn(turnId: turnId,
                                             type: MessageProtocol.reasoningType)
            }
            if let attachmentLink,
               let url = AppPaths.attachmentURL(forLink: attachmentLink) {
                try? FileManager.default.removeItem(at: url)
            }
            return true
        } catch {
            return false
        }
    }
}
