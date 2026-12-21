import Foundation

/// 群聊的轮转编排（第 276 轮）。
///
/// # 为什么轮转在 iOS 侧
///
/// 引擎的 `run_turn` **只接受一个 `companion_id`** —— 它没有「一轮里多个角色
/// 依次发言」的概念。但引擎已经给了三样群聊原语：
///
/// | 原语 | 作用 |
/// |---|---|
/// | `group_id` | 让记忆走 `GROUP` 作用域，而不是某个角色私有的 |
/// | `companion_name_map_json` | 渲染成「群聊成员：ID 1 = 小鱼、ID 2 = 阿岚」 |
/// | `system_prompt` 覆盖 | 单轮换人格 |
///
/// 所以做法是：**用户发一句 → 依次给每个成员调一次 `run_turn`**，
/// 每次都带同一个 `group_id` 与全体成员的 name map。
/// 这样每个角色都能"看见"群里的人是谁，以及之前所有成员的发言
/// （因为历史里已经包含了它们）。
///
/// ⚠️ **不能改 `PromptOrchestratorOptions`** —— 那是 UniFFI Record、跨端共享，
/// 加字段会让 Android 两处手写构造编译不过。
///
/// # 为什么不是并发
///
/// 并发调用会让后一个角色看不到前一个角色的发言（历史快照在调用时定下）。
/// 群聊的观感恰恰依赖"接着说"——所以必须串行。
enum GroupChatOrchestrator {

    /// 一个成员（id + 名字）。名字用于 `companion_name_map_json`。
    ///
    /// `avatarUrl` 只给界面用（群里气泡要认出是谁），**不进 name map** ——
    /// 引擎那边只需要名字，多塞一个字段会改变 prompt 渲染，属于改引擎行为。
    struct Member: Equatable {
        var id: Int64
        var name: String
        var avatarUrl: String? = nil
    }

    /// 把成员编成引擎要的 `{"1":"小鱼","2":"阿岚"}`。
    ///
    /// 键必须是**字符串**：Rust 侧 `map.as_object()` 的键只能是字符串。
    /// 传 `{1: "小鱼"}` 会被 `serde_json` 拒绝，然后 name map 静默失效 ——
    /// 群里每个角色都会看不见其他人。
    static func nameMapJSON(_ members: [Member]) -> String {
        var map: [String: String] = [:]
        for member in members {
            map[String(member.id)] = member.name
        }
        return (try? JSONSerialization.data(withJSONObject: map))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// 从**库里**读一个群的成员名册并编成 name map。读不到返回 `nil`。
    ///
    /// # 为什么这里要自己去查库，而不是等调用方传进来
    ///
    /// 名册是**会话的当前事实**，不是调用参数。传参数的话，任何一处
    /// 没跟上"刚才有人被移出群"的调用方都会把过期名单交给模型 ——
    /// 这种错不报错、不崩，只在多轮里让角色按不存在的人说话，
    /// 最难查的就是它。库是唯一真源，每个回合现读一次最省心。
    /// 代价是每个成员一轮多几行 SQLite 读，相对一次模型调用可忽略。
    ///
    /// # 为什么不足两人返回 `nil` 而不是 `"{}"`
    ///
    /// Rust 侧 `env_static_context` 只在条目数 **> 1** 时才渲染「群聊成员」
    /// （`prompt_orchestrator.rs`），所以两种写法渲染结果一样。
    /// 但语义不同：`nil` = "没有这份信息"，`"{}"` = "群里一个人也没有"。
    /// 真出问题时，前者在日志里一眼看得出"没接上"，后者会伪装成空名单。
    static func nameMapJSON(groupId: Int64, database: YuNianDatabase) -> String? {
        let conversations = ConversationRepository(database: database)
        guard let ids = try? conversations.groupMemberIds(groupId: groupId),
              ids.count >= GroupMembership.minimum else { return nil }
        let companions = (try? CompanionRepository(database: database).fetchAll()) ?? []
        // 角色被删掉后 `companionIds` 里会留残 id —— 名册可能比 id 列表短。
        // 短到不足两人就别下发：那说明这个"群"已经没有对象可听了。
        let members = GroupMembership.members(from: ids, companions: companions)
        guard members.count >= GroupMembership.minimum else { return nil }
        return nameMapJSON(members)
    }

    /// 这一轮请求该挂的 `group_id`。单聊返回 `nil`。
    ///
    /// # 为什么它不能是 `nil`
    ///
    /// `AgentTurnRequest.group_id` 在引擎里决定**记忆归属**：
    /// `memory_selector` 按 `group_id.is_some()` 判 `GROUP` 还是 `COMPANION`，
    /// `prompt_orchestrator` 据此把召回范围写成
    /// `{"scope":"GROUP","source_id":<gid>}`。
    ///
    /// 第 278 轮之前这里是写死的 `nil`，于是群聊的每一轮都在用
    /// **发言成员自己的 COMPANION 作用域**：
    /// - 群里聊的事被写进「小鱼」的单聊记忆 → 单聊里它突然提起群里的私房话；
    /// - 群聊反过来召不回群里的记忆 → 群里每个人像刚认识。
    ///
    /// 两种错都不会崩、不会报错，只表现为"它记性有点怪"。
    ///
    /// # 为什么抽成一个函数
    ///
    /// 规则只有一条但很要紧：**单聊绝不能带群 id**。写在内联三元里
    /// （`conversationType == .group ? companionId : nil`）看着无害，
    /// 可一旦有人为了修别的问题把手改成 `companionId`，单聊的记忆就会
    /// 全部挂到某个 id 当群 id 用 —— 而且照样不报错。抽出来才测得住。
    static func requestGroupId(conversationType: MessageRepository.ConversationType,
                               companionId: Int64?) -> Int64? {
        // 群聊里 `companionId` 就是群 id（消息落在哪个会话），单聊里是角色 id，
        // 两者不能混 —— 混了等于把角色 id 当群 id 用。
        guard conversationType == .group else { return nil }
        return companionId
    }

    /// 发言顺序。
    ///
    /// ## 为什么按"活跃度"而不是固定顺序
    ///
    /// 固定顺序（永远 A → B → C）两次就腻了，而且第一个角色永远抢到话头。
    /// 这里用**轮转起点**：每次把上一次第一个发言的人挪到队尾，
    /// 于是每次都有人开头不一样，同时顺序仍然可预测（不是随机）。
    ///
    /// 随机顺序会让同一个群每次对话结构都不同，用户会觉得"它今天有点怪"。
    static func speakingOrder(_ members: [Member], turnIndex: Int) -> [Member] {
        guard members.count > 1 else { return members }
        let offset = turnIndex % members.count
        return Array(members[offset...] + members[..<offset])
    }

    /// 给一位群成员造一份**带群历史**的会话。
    ///
    /// ## 为什么必须灌历史
    /// 群聊每轮给每位成员都新建一个 `ChatSession`，而 `historyForRequest()`
    /// 只读内存里的 `messages`。不先 `loadHistory` 的话：
    /// - 用户刚发的那句话（已落库）不在历史里；
    /// - 前面成员的发言也不在；
    /// - 而 `AgentTurnRequest` **没有独立的 query 字段** —— 本轮输入只能靠
    ///   `history_json` 的最后一条 user 消息承载。
    /// 结果就是模型收到空历史，只能凭空回复。
    ///
    /// 每位成员调用时重新读库，所以后发言的人自然能看到前面成员的刚写进来的回复。
    @MainActor
    static func makeMemberSession(groupId: Int64,
                                  speaker: Member,
                                  repository: MessageRepository,
                                  limit: Int = 100) -> ChatSession {
        let session = ChatSession(companionId: groupId,
                                  conversationType: .group,
                                  speakerId: speaker.id)
        session.loadHistory(from: repository, limit: limit)
        return session
    }
}
