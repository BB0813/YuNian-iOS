import AppIntents
import Foundation
import os

/// 快捷指令：「跟某人说句话」（BACKLOG C3）。
///
/// ## 为什么只做这一个动作
/// AppIntents 能做很多事（查未读、看记忆、切渠道），但**每个动作都要在
/// 真机的「快捷指令」App 里逐项联调**。先做用户最高频的那一个：
/// 不用打开 App 就能发一句话。
///
/// ## 为什么用 `openAppWhenRun = false`
/// 用户要的是"说完就走"。若每次都跳进 App，快捷指令就失去意义。
/// 但 iOS 的后台限制是真实的：`ChatSession.send` 需要网络 + 数据库，
/// 系统只给有限的后台执行时间。这里做的是**启动发送**，结果会以通知告知
/// （与 App 内「回复跑完提醒」共用同一套）。
///
/// ## 与 App 内发送的关系
/// 完全复用 `AppEnvironment.chatSession(for:)` 与 `ChatSession.send` ——
/// 不另写一条发送路径。两条路径各自实现，必然漂移（这个仓库的历史教训）。
struct SendMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "跟角色说句话"
    static let description = IntentDescription(
        "不用打开予念，直接给某个角色发一句话。回复会在生成完成后通知你。"
    )

    /// 不在前台打开 App —— 用户要的是"说完就走"。
    static let openAppWhenRun: Bool = false

    @Parameter(title: "角色名", description: "要发给哪位角色（例如「小鱼」）")
    var companionName: String

    @Parameter(title: "要说的话", inputOptions: String.IntentInputOptions(multiline: true))
    var message: String

    static var parameterSummary: some ParameterSummary {
        Summary("跟\(\.$companionName)说「\(\.$message)」")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let log = Logger(subsystem: "com.yunian.ai", category: "intent")

        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return .result(dialog: "要说的话是空的，没有发送。")
        }

        let env = AppEnvironment.shared
        // 启动流程是幂等的（`didBoot` 守卫），快捷指令可能在冷启动时进来。
        env.boot()

        // 等运行时就绪。冷启动时 boot 是异步的，这里给一个上限。
        var waited = 0
        while env.runtime == nil && waited < 50 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 1
        }
        guard env.runtime != nil else {
            log.error("快捷指令：运行时未就绪")
            return .result(dialog: "予念还没准备好，请先打开一次 App。")
        }

        guard let companions = env.companions,
              let companion = try? companions.fetchAll().first(where: {
                  $0.name == companionName
              }) else {
            log.notice("快捷指令：找不到角色 \(companionName, privacy: .public)")
            return .result(dialog: "没有找到叫「\(companionName)」的角色。")
        }

        let (session, _, _) = env.chatSession(for: companion.id)
        // 快捷指令不会经过聊天页：这里必须自己灌历史，否则新建会话的
        // 内存历史是空的 —— 模型收不到任何上下文（连刚才那句话也在 history 里）。
        if !session.hasLoadedHistory {
            session.loadHistory(from: env, limit: 100)
        }
        await session.send(text, in: env)

        if let error = session.lastError {
            log.error("快捷指令发送失败：\(error, privacy: .public)")
            return .result(dialog: "发送失败：\(error)")
        }
        return .result(dialog: "已发给\(companion.name)。")
    }
}

/// 快捷指令的发现入口。
///
/// ## 为什么单独一个短语
/// `AppShortcutsProvider` 让动作**不用手动添加到快捷指令**就能被 Siri 与
/// 快捷指令 App 发现。`shortTitle` 会出现在快捷指令的搜索里。
struct YuNianShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SendMessageIntent(),
            phrases: [
                "跟\(.applicationName)说句话",
                "给\(.applicationName)发条消息",
            ],
            shortTitle: "跟角色说句话",
            systemImageName: "bubble.left.and.text.bubble.right"
        )
    }
}
