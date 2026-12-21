import Foundation
import os

/// 角色主动留言 · 打开 App 时补发（第 277 轮，BACKLOG B11）。
///
/// ## 这一项到底能做什么（语义必须诚实，不能写成"定时推送"）
///
/// iOS 没有后台常驻：App 关着的时候**不会**有人替你跑模型、生成一句话、推给你。
/// 所以"角色主动发消息"在 iOS 上唯一可靠的实现是：
///
/// ```
/// 用户为某角色设一个留言（时间 + 话题）
///   → 到点 App 若开着：当场生成一句，落进会话
///   → 到点 App 没开：什么都不发生
///   → 下次打开：发现有一条过期的留言 → 此刻才生成 → 落进会话
///     └─ 气泡明确标注「这是今天 09:00 想对你说的，打开时补上」
/// ```
///
/// 界面与文案**不许**说成"每天 9 点叫你起床"——那是说谎（见 ENGINE-ANALYSIS §3.4）。
///
/// ## 为什么这样存
///
/// - 设置与待办都放 `app_meta`（`settings_json` 旁的 KV 表）：**不新增表、不改 schema**，
///   那张表与 Android Room 共用且有闸门逐字比对。
/// - 补发的正文就是**普通助手消息**，落进 `messages` 表、参与上下文、算未读、可删；
///   "这是补发的"只是按 turnId 查 `app_meta` 得到的一行标注，不污染正文、不进模型上下文。
enum ProactiveAutomation {

    /// 一条角色留言计划。
    struct Rule: Equatable, Codable {
        /// 目标角色 id。
        var companionId: Int64
        /// 是否启用。
        var enabled: Bool = false
        /// 本地时区的时刻（小时 0-23 / 分钟 0-59）。
        var hour: Int = 9
        var minute: Int = 0
        /// 给模型的触发话题（"聊聊今天""提醒我喝水"）。空串 = 通用主动问候。
        var topic: String = ""
        /// 上一次**实际生成**的时刻（毫秒时间戳）。补发后写入，防止同一条反复补。
        var lastFiredAtMs: Int64 = 0

        static let keyPrefix = "proactive.rule."
        static func key(companionId: Int64) -> String { "\(keyPrefix)\(companionId)" }
    }

    /// 一条补发标注：某 turnId 的助手消息其实是补发的。
    struct MakeupMark: Equatable, Codable {
        var turnId: String
        /// 原本计划说的时刻（毫秒时间戳），用于气泡上的诚实标注。
        var scheduledAtMs: Int64
        /// 实际补发时刻。
        var deliveredAtMs: Int64
    }

    static let marksKey = "proactive.makeup_marks"
    /// 最多保留多少条补发标注（防止 app_meta 那行无限增长）。
    static let marksCap = 50

    private static let log = Logger(subsystem: "com.yunian.ai", category: "proactive")

    // MARK: - 待办判定（纯函数，便于单测钉死诚实语义）

    /// 这条留言此刻是否该补发。
    ///
    /// ## 三条硬条件（缺一不可）
    /// 1. 规则启用、话题合法（过长/纯空白都不发）；
    /// 2. **计划时刻已经过去**（用"下一次发生时刻"判断，见 `nextOccurrence`）；
    /// 3. 上次生成时间**早于**这次计划时刻 —— 防止同一条计划补两次。
    ///
    /// - Parameters:
    ///   - rule: 留言计划
    ///   - now: 当前时刻
    ///   - calendar: 本地时区日历（由调用方传，便于测试固定时区）
    /// - Returns: 该不该补发；以及这次对应的计划时刻（用于标注与 lastFired）
    static func isDue(rule: Rule, now: Date,
                      calendar: Calendar = .current) -> (due: Bool, scheduledAt: Date?) {
        guard rule.enabled else { return (false, nil) }
        let topic = rule.topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard topic.count <= 200 else { return (false, nil) }

        guard let scheduled = nextOccurrence(of: rule, before: now, calendar: calendar) else {
            return (false, nil)
        }
        // 上次已经生成过这一条（lastFired ≥ 计划时刻）→ 不重复补。
        let scheduledMs = Int64(scheduled.timeIntervalSince1970 * 1000)
        if rule.lastFiredAtMs >= scheduledMs { return (false, nil) }
        return (true, scheduled)
    }

    /// 找"最近一次已经过去的计划时刻"（本地时区、每天重复）。
    ///
    /// 用 `nextDate(after:matching:)` 往前找：先取今天该时刻，若还在未来就退到昨天。
    /// 这样 App 每天首次打开时，补的总是"昨天/今天早上本该说的那句"，而不是拉开一周。
    static func nextOccurrence(of rule: Rule, before now: Date,
                               calendar: Calendar = .current) -> Date? {
        let time = normalizedTime(hour: rule.hour, minute: rule.minute)
        // 尊重调用方日历的时区（生产传 .current，测试传固定时区）——
        // 这里若强制写 .current，测试固定时区就失效，"该不该补发"会在不同机器上飘。
        var cal = calendar
        var components = DateComponents()
        components.hour = time.hour
        components.minute = time.minute
        // 今天这一次
        if let today = cal.nextDate(after: cal.startOfDay(for: now),
                                    matching: components, matchingPolicy: .nextTime),
           today <= now {
            return today
        }
        // 今天还没到 → 只看昨天那次（补发语义：补的是"本该更早说的"）
        let yesterday = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: now))
        guard let yesterday else { return nil }
        return cal.nextDate(after: yesterday, matching: components, matchingPolicy: .nextTime)
    }

    /// 把时分夹到合法范围（越界值会被 `DateComponents` 静默忽略 → 提醒永不触发）。
    static func normalizedTime(hour: Int, minute: Int) -> (hour: Int, minute: Int) {
        (min(max(hour, 0), 23), min(max(minute, 0), 59))
    }

    /// 触发文本：让角色在"没有用户输入"时也自然开口。
    ///
    /// ⚠️ 不传 `systemPrompt` 覆盖（那会丢人设/记忆/世界书）——让引擎照常组装，
    /// 只把这段作为"本轮用户输入"送进去。措辞明确告诉模型：这是它在主动找用户，
    /// 而不是复述指令，因此回答应是**角色口吻的一两句话**。
    static func triggerText(topic: String, scheduledAt: Date, now: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        let when = formatter.string(from: scheduledAt)
        let base = "（这是你在 \(when) 想主动说的一句话，现在才有机会说。用你自己的口吻说给对方听，一两句就好，不要解释这是补发。）"
        let trimmed = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? base : "\(base)\n话题：\(trimmed)"
    }

    /// 气泡下方的诚实标注。
    ///
    /// `calendar` 可注入（第 286 轮）：默认 `Calendar.current` 就是设备本地时区，
    /// 但测试机与 CI 的时区不同 —— 用例固定按北京时间造 `Date`，
    /// 而这里若读设备时区（CI 是 UTC），"今天"会判错、时刻会整体偏 8 小时，
    /// 于是 `XCTAssertTrue(label.contains("9:00"))` 在 CI 上红、在本机绿。
    /// 传进来的日历同时决定"是不是同一天"和"格式化成几点"，
    /// 两件事必须用同一个时区，否则标注会说"今天 1:00"。
    static func makeupLabel(scheduledAt: Date, now: Date,
                            calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateStyle = .medium
        // ⚠️ 先取"日期"时把 timeStyle 关掉：medium+short 会得到
        // 「2026年12月12日 09:00」，下面再拼一次时间就变成「09:00 09:00」。
        formatter.timeStyle = .none
        let sameDay = calendar.isDate(scheduledAt, inSameDayAs: now)
        let day = sameDay ? "今天" : formatter.string(from: scheduledAt)
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return "这是 \(day) \(formatter.string(from: scheduledAt)) 想对你说的，打开时补上"
    }

    // MARK: - 存取（app_meta，不碰 schema）

    /// 读一条规则。键不存在 = 默认（关闭），与"缺键默认关"一致。
    static func loadRule(companionId: Int64, from repo: ApiConfigRepository?) -> Rule {
        var rule = Rule(companionId: companionId)
        guard let repo,
              let raw = try? repo.metaValue(forKey: Rule.key(companionId: companionId)),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(Rule.self, from: data)
        else { return rule }
        // companionId 以 key 为准，不信 JSON 里的值（防止串号）。
        rule = decoded
        rule.companionId = companionId
        let time = normalizedTime(hour: rule.hour, minute: rule.minute)
        rule.hour = time.hour
        rule.minute = time.minute
        return rule
    }

    static func saveRule(_ rule: Rule, to repo: ApiConfigRepository?) throws {
        guard let repo else { return }
        let data = try JSONEncoder().encode(rule)
        try repo.setMetaValue(String(data: data, encoding: .utf8),
                              forKey: Rule.key(companionId: rule.companionId))
    }

    /// 读全部补发标注。坏数据整包忽略（宁可没标注，也不要显示错的）。
    static func loadMarks(from repo: ApiConfigRepository?) -> [String: MakeupMark] {
        guard let repo,
              let raw = try? repo.metaValue(forKey: marksKey),
              let data = raw.data(using: .utf8),
              let list = try? JSONDecoder().decode([MakeupMark].self, from: data)
        else { return [:] }
        return Dictionary(uniqueKeysWithValues: list.map { ($0.turnId, $0) })
    }

    /// 记一条补发标注（按 turnId；超过上限丢最旧的）。
    static func addMark(_ mark: MakeupMark, to repo: ApiConfigRepository?) {
        guard let repo else { return }
        var marks = loadMarks(from: repo)
        marks[mark.turnId] = mark
        var list = Array(marks.values).sorted { $0.deliveredAtMs < $1.deliveredAtMs }
        if list.count > marksCap { list = Array(list.suffix(marksCap)) }
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? repo.setMetaValue(String(data: data, encoding: .utf8), forKey: marksKey)
    }
}
