import Foundation
import os

/// 打开 App 时补发角色留言的编排（第 277 轮）。
///
/// ## 边界（与 `ProactiveAutomation` 的分工）
/// - `ProactiveAutomation`：纯数据 + 判定（该不该补、标注文案）——可单测
/// - 本类型：编排（读规则 → 判到期 → 调模型生成 → 落库 → 标注 → 更新 lastFired）
///
/// ## 为什么每个角色一条独立 ChatSession
/// 补发是"无用户输入的主动轮次"：用 `insertUserMessage:false, appendUserMessage:false`
/// 让触发语不落库、不显示为气泡；助手回复照常落库成一条普通消息。
/// 独立实例（与群聊同款）避免污染正在进行的聊天会话状态。
///
/// ## 为什么整体 @MainActor
/// `AppEnvironment` 的成员、`ChatSession` 都是 @MainActor；编排本身只读少量状态、
/// 真正的模型生成在 `send` 内部已切到 turnQueue 后台线程，不会阻塞首屏。
@MainActor
enum ProactiveCatchUpService {

    private static let log = Logger(subsystem: "com.yunian.ai", category: "proactive.catchup")

    /// App 启动时调（在 boot 的 detached 队列里）。
    /// - Returns: 本次补发了几条（供启动摘要显示；失败的不算）。
    @discardableResult
    static func runIfDue(environment: AppEnvironment) async -> Int {
        guard let repo = environment.apiConfigs,
              let companions = try? environment.companions?.fetchAll(),
              let messageRepo = environment.messages,
              !companions.isEmpty else { return 0 }

        let now = Date()
        var delivered = 0
        for companion in companions {
            let rule = ProactiveAutomation.loadRule(companionId: companion.id, from: repo)
            let due = ProactiveAutomation.isDue(rule: rule, now: now)
            guard due.due, let scheduled = due.scheduledAt else { continue }

            let trigger = ProactiveAutomation.triggerText(
                topic: rule.topic, scheduledAt: scheduled, now: now)
            let session = makeSession(companionId: companion.id,
                                      trigger: trigger,
                                      repository: messageRepo)
            let countBefore = session.messages.count
            await session.send(trigger, in: environment,
                               insertUserMessage: false,
                               appendUserMessage: false,
                               proactive: true)

            // 只认**本次新增**的助手消息（历史里本来就有助手气泡，取 last 会标错那条）。
            let newMessages = session.messages.dropFirst(countBefore)
            guard let reply = newMessages.last(where: { $0.role == .assistant && !$0.isSticker }),
                  let turnId = reply.turnId else {
                log.notice("角色 \(companion.id) 补发未产出可标注的回复，跳过")
                continue
            }
            let mark = ProactiveAutomation.MakeupMark(
                turnId: turnId,
                scheduledAtMs: Int64(scheduled.timeIntervalSince1970 * 1000),
                deliveredAtMs: Int64(now.timeIntervalSince1970 * 1000)
            )
            ProactiveAutomation.addMark(mark, to: repo)

            // 更新 lastFired：只有真正产出回复才算，失败下次还能重试。
            var fired = rule
            fired.lastFiredAtMs = Int64(scheduled.timeIntervalSince1970 * 1000)
            try? ProactiveAutomation.saveRule(fired, to: repo)
            delivered += 1
            log.info("角色 \(companion.id) 补发一条（turn \(turnId.prefix(8), privacy: .public)）")
        }
        return delivered
    }

    /// 造一份用于补发的会话：先灌历史（让角色接着上次说），
    /// 再把触发语作为一条**只在内存里的** user 消息塞进去。
    ///
    /// ⚠️ 触发语必须进上下文：`AgentTurnRequest` 没有独立的 query 字段，
    /// 模型只看得到 `history_json`。只传 `send(trigger, appendUserMessage: false)`
    /// 而不塞消息的话，模型根本收不到"现在该主动说句话"的指令。
    @MainActor
    static func makeSession(companionId: Int64,
                            trigger: String,
                            repository: MessageRepository,
                            historyLimit: Int = 30) -> ChatSession {
        let session = ChatSession(companionId: companionId)
        session.loadHistory(from: repository, limit: historyLimit)
        session.appendTransientUserMessage(trigger)
        return session
    }
}
