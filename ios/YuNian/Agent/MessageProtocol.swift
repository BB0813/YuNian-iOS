import Foundation

/// 消息正文里的「协议写法」—— 不是给人读的文字，而是给程序读的约定。
///
/// # 为什么要单独抽出来
///
/// 表情在全仓的约定是**普通 TEXT 消息、正文 `[<entryId>]`**
/// （见 `ChatSession.persistProtocolMessage`，Android 侧同一约定）。
/// 这个约定现在有两个消费方：
///
/// 1. 单聊重载：`ChatSession.loadHistory` 由正文反推 `isSticker`；
/// 2. 群聊渲染：群里一条 `[12]` 也要显示成表情，而不是字面的方括号数字。
///
/// 两个消费方各写一份解析，迟早分叉 —— 一边认 `[12]`、另一边顺手认了
/// `[12 ]`，同一条消息在单聊是表情、在群里变成文字，而且**不报错**。
/// 所以规则只留这一份，两边都调它。
enum MessageProtocol {

    /// 正文形如 `[123]`（纯数字）时返回 id，否则 nil。
    ///
    /// 判据刻意窄：必须整段只有一个方括号数字。
    /// 放宽成「包含 `[数字]`」会把用户真写的「我买了[2]个」误判成表情。
    static func stickerEntryId(from content: String) -> Int64? {
        guard content.hasPrefix("["), content.hasSuffix("]"), content.count > 2 else { return nil }
        return Int64(content.dropFirst().dropLast())
    }

    /// 表情要落库的正文。
    static func stickerContent(entryId: Int64) -> String { "[\(entryId)]" }

    /// 图片消息的 `messages.type`。与 Android `MessageType.IMAGE.serialName` 一致。
    ///
    /// 定义放在这里（而不是继续只在 `ChatSession` 里）：群聊的形态判定
    /// 是 nonisolated 的纯函数，碰不到 `@MainActor` 的 `ChatSession` 静态成员。
    static let imageType = "IMAGE"

    /// 图片消息在**没有配文**时的替代文字。
    ///
    /// 用于两处：群聊气泡（图文件丢了也不能留一个空气泡）、
    /// 以及会话列表预览里那种只剩文字的位置。
    static let imageFallbackText = "[图片]"

    /// 语音消息的 `messages.type`（与 Android `MessageType.AUDIO.serialName` 一致）。
    static let audioType = "AUDIO"

    /// 思考过程消息的 `messages.type`（不是可见气泡，随助手回合清理）。
    ///
    /// 与 `ChatSession.reasoningType` 同值：那边是 `@MainActor` 类的成员，
    /// 这里的 nonisolated 纯函数（群聊删除）读不到它。字面量契约关卡要求
    /// `ChatSession` 里保留字面量 `"REASONING"`，两处改动必须同步。
    static let reasoningType = "REASONING"

    /// 语音消息文件缺失时的占位文字。
    static let audioFallbackText = "[语音]"

    /// 图片消息能显示的文字：有配文用配文，没有用占位。
    static func imageText(caption: String) -> String {
        let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? imageFallbackText : trimmed
    }

    /// 列表预览文字（会话列表与群列表共用）。
    ///
    /// 非文本消息的 `content` 是空串（内容在 `linkString` 里），
    /// 直接显示会让整行看起来"没有内容"。这里按类型给标签，
    /// 与系统「信息」的「[照片]」「[语音]」一致。
    ///
    /// 表情是**唯一靠正文识别的**：`type` 是 `TEXT`、正文是 `[12]`，
    /// 所以要在 default 分支里再判一次协议 —— 会话列表的历史行同理。
    static func previewText(type: String?, content: String?) -> String {
        switch (type ?? "TEXT").uppercased() {
        case "IMAGE": return "[图片]"
        case "VIDEO": return "[视频]"
        case "AUDIO": return "[语音]"
        case "STICKER": return "[表情]"
        default: break
        }
        let text = content ?? ""
        if stickerEntryId(from: text) != nil { return "[表情]" }
        return text.isEmpty ? "还没有聊天记录，开始聊天吧" : text
    }
}
