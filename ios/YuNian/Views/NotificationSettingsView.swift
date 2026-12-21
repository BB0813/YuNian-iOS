import SwiftUI
import UIKit
import UserNotifications

/// 通知与提醒（第 227 轮）。
///
/// ## 这一页要回答的问题
/// 「它会不会在我没看的时候找我？怎么找我？」—— iOS 上这个问题有个**硬边界**：
/// 没有服务端推送、App 也不能后台常驻，所以"角色主动找你"只能是
/// **本地定时提醒** + 你点开。这一页把边界写在明面上，
/// 而不是放几个开关让用户以为它会一直在后台陪着。
///
/// ## 只放真的会生效的开关
/// 每个开关的保存路径都会**立刻执行副作用**（排程 / 撤销 / 刷角标），
/// 见 `AppEnvironment.updateNotificationSettings`。
struct NotificationSettingsView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL

    @State private var settings = NotificationSettings()
    @State private var status: UNAuthorizationStatus = .notDetermined
    /// 是否已**成功**从 `app_meta` 读到设置。
    ///
    /// 这个页面没有「保存」按钮（改动即保存），所以未加载完时拨动开关
    /// 会把 `NotificationSettings()` 的默认值整包写回去 —— 用户关掉的每日提醒
    /// 会重新打开、改过的文案会变回默认。加载失败时必须锁住开关，而不是静默覆盖。
    @State private var didLoad = false
    /// 加载失败的可读说明（显示在列表顶部，不用弹窗打断）。
    @State private var loadError: String?

    var body: some View {
        let c = YNTheme.palette(scheme)
        List {
            if let loadError {
                Section {
                    Label(loadError, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(c.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            permissionSection(c)
            badgeSection.disabled(!didLoad)
            replySection.disabled(!didLoad)
            dailySection(c).disabled(!didLoad)
            limitSection(c)
        }
        .ynListCanvas()
        .navigationTitle("通知与提醒")
        .task {
            loadSettings()
            status = await AppNotifications.authorizationStatus()
        }
        // 每一处改动都立刻保存 + 生效（不设"保存"按钮：设置类页面多一步就多一次漏保存）
        // ⚠️ 但只有成功加载后才允许保存 —— 否则写回的是默认值（见 `didLoad`）。
        .onChange(of: settings) { _, next in
            guard didLoad else { return }
            environment.updateNotificationSettings(next)
        }
    }

    /// 读取通知设置。
    ///
    /// `NotificationSettings.load` 内部对每个键都用 `try?`：某个键读失败时
    /// 会**静默回落成默认值**。所以这里先把六个键全部试读一遍，
    /// 再在**同一批原始值**上做解析校验：键不存在是正常的首次使用；
    /// 读库抛错、或值解析不了（开关值认不出、时分越界）都锁定开关。
    ///
    /// ⚠️ 不能"先试读校验、再 `NotificationSettings.load` 二次读库"：
    /// 两次读之间失败时 `load` 会回落默认值，而 `didLoad` 已被置真 ——
    /// 用户随后拨一下开关就把默认值整包写回去，真实配置被覆盖。
    private func loadSettings() {
        guard !didLoad else { return }
        guard let repo = environment.apiConfigs else {
            loadError = "通知设置暂时无法读取（数据库未就绪），开关已锁定，避免用默认值覆盖已存设置。"
            return
        }
        do {
            let badgeRaw = try repo.metaValue(forKey: NotificationSettings.badgeKey)
            let replyDoneRaw = try repo.metaValue(forKey: NotificationSettings.replyDoneKey)
            let dailyEnabledRaw = try repo.metaValue(forKey: NotificationSettings.dailyEnabledKey)
            let hourRaw = try repo.metaValue(forKey: NotificationSettings.dailyHourKey)
            let minuteRaw = try repo.metaValue(forKey: NotificationSettings.dailyMinuteKey)
            let textRaw = try repo.metaValue(forKey: NotificationSettings.dailyTextKey)
            switch Self.decodeSettings(badge: badgeRaw,
                                       replyDone: replyDoneRaw,
                                       dailyEnabled: dailyEnabledRaw,
                                       hour: hourRaw,
                                       minute: minuteRaw,
                                       text: textRaw) {
            case .success(let loaded):
                settings = loaded
                didLoad = true
                loadError = nil
            case .failure(let error):
                didLoad = false
                loadError = error.message
            }
        } catch {
            didLoad = false
            loadError = "通知设置读取失败，开关已锁定，避免用默认值覆盖已存设置。请退出本页重试。"
        }
    }

    /// 把**同一批** `app_meta` 原始值解释成设置；任一项不可解释即失败。
    ///
    /// 解释规则与 `NotificationSettings.load` 一致（缺键 = 默认值、
    /// 空文案回退默认、时分夹取），区别只在于不再二次读库。
    static func decodeSettings(badge: String?,
                               replyDone: String?,
                               dailyEnabled: String?,
                               hour: String?,
                               minute: String?,
                               text: String?) -> Result<NotificationSettings, StoredValueError> {
        for (key, raw) in [(NotificationSettings.badgeKey, badge),
                           (NotificationSettings.replyDoneKey, replyDone),
                           (NotificationSettings.dailyEnabledKey, dailyEnabled)] {
            guard isInterpretableBool(raw) else {
                return .failure(.invalidBool(key: key))
            }
        }
        guard isValidHour(hour) else {
            return .failure(.invalidTime(key: NotificationSettings.dailyHourKey))
        }
        guard isValidMinute(minute) else {
            return .failure(.invalidTime(key: NotificationSettings.dailyMinuteKey))
        }

        var settings = NotificationSettings()
        settings.badgeEnabled = NotificationSettings.boolValue(
            badge, fallback: settings.badgeEnabled)
        settings.replyDoneEnabled = NotificationSettings.boolValue(
            replyDone, fallback: settings.replyDoneEnabled)
        settings.dailyEnabled = NotificationSettings.boolValue(
            dailyEnabled, fallback: settings.dailyEnabled)
        if let hour, let value = Int(hour) {
            settings.dailyHour = value
        }
        if let minute, let value = Int(minute) {
            settings.dailyMinute = value
        }
        if let text, !text.isEmpty {
            settings.dailyText = text
        }
        let time = NotificationSettings.normalizedTime(hour: settings.dailyHour,
                                                       minute: settings.dailyMinute)
        settings.dailyHour = time.hour
        settings.dailyMinute = time.minute
        return .success(settings)
    }

    /// 已存值无法解释的原因（给用户一句人话，不弹窗）。
    enum StoredValueError: Error, Equatable {
        case invalidBool(key: String)
        case invalidTime(key: String)

        var message: String {
            switch self {
            case .invalidBool(let key):
                return "已存的通知设置「\(NotificationSettingsView.storedKeyLabel(key))」"
                    + "不是可识别的开关值，已锁定，避免覆盖原设置。"
            case .invalidTime(let key):
                return "已存的通知设置「\(NotificationSettingsView.storedKeyLabel(key))」"
                    + "不是合法时间，已锁定，避免覆盖原设置。"
            }
        }
    }

    /// 布尔键只接受能解释的值（与 `NotificationSettings.boolValue` 同一套取值）。
    /// `nil`（键不存在）是正常首次使用。
    static func isInterpretableBool(_ raw: String?) -> Bool {
        guard let raw else { return true }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on", "0", "false", "no", "off": return true
        default: return false
        }
    }

    /// `nil` 合法（首次使用，用默认时刻）；有值必须是 0...23 的整数。
    static func isValidHour(_ raw: String?) -> Bool {
        guard let raw else { return true }
        guard let value = Int(raw) else { return false }
        return (0...23).contains(value)
    }

    /// `nil` 合法（首次使用，用默认时刻）；有值必须是 0...59 的整数。
    static func isValidMinute(_ raw: String?) -> Bool {
        guard let raw else { return true }
        guard let value = Int(raw) else { return false }
        return (0...59).contains(value)
    }

    /// 键 → 界面里的中文名。
    static func storedKeyLabel(_ key: String) -> String {
        switch key {
        case NotificationSettings.badgeKey: return "图标角标"
        case NotificationSettings.replyDoneKey: return "回复完成提醒"
        case NotificationSettings.dailyEnabledKey: return "每日提醒"
        case NotificationSettings.dailyHourKey: return "提醒时间（时）"
        case NotificationSettings.dailyMinuteKey: return "提醒时间（分）"
        case NotificationSettings.dailyTextKey: return "提醒文案"
        default: return key
        }
    }

    // MARK: - 各段

    private func permissionSection(_ c: YNTheme.Palette) -> some View {
        Section {
            switch status {
            case .authorized, .provisional, .ephemeral:
                Label("系统已允许通知", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(c.success)
                    .font(.subheadline)
            case .denied:
                VStack(alignment: .leading, spacing: YNTheme.Space.xs) {
                    Label("系统里被关掉了", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(c.warning)
                        .font(.subheadline)
                    Text("下面的开关是 App 内的意愿；系统总开关在「设置 → 通知 → 予念」里。")
                        .font(.caption)
                        .foregroundStyle(c.textSecondary)
                    Button("打开系统设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    }
                    .font(.footnote)
                    .buttonStyle(.bordered)
                    .tint(c.accent)
                }
            default:
                Button("允许通知") {
                    Task {
                        await AppNotifications.requestAuthorization()
                        status = await AppNotifications.authorizationStatus()
                    }
                }
                .font(.subheadline)
                .tint(c.accent)
            }
        } header: {
            Text("系统权限")
        }
    }

    private var badgeSection: some View {
        Section {
            Toggle("图标角标显示未读数", isOn: $settings.badgeEnabled)
            LabeledContent("当前未读", value: "\(badgePreview) 条")
        } footer: {
            Text("角标数字 = 所有会话的未读总数，口径与首页列表完全一致"
                 + "（思考过程与工具卡片不算未读）。")
        }
    }

    private var replySection: some View {
        Section {
            Toggle("回复跑完时提醒我", isOn: $settings.replyDoneEnabled)
        } footer: {
            Text("只在你**不在看这一页**时发。切到别的 App 后 iOS 通常会挂起本 App，"
                 + "所以它覆盖的是「切走但还没被挂起」这类窗口期 —— "
                 + "长回复不保证跑完（这是系统的限制，不是开关的问题）。")
        }
    }

    private func dailySection(_ c: YNTheme.Palette) -> some View {
        Section {
            Toggle("每天固定时间提醒", isOn: $settings.dailyEnabled)
            if settings.dailyEnabled {
                DatePicker("提醒时间",
                           selection: timeBinding,
                           displayedComponents: .hourAndMinute)
                TextField("提醒文案", text: $settings.dailyText)
                    .textInputAutocapitalization(.never)
            }
        } header: {
            Text("每天提醒")
        } footer: {
            Text("这条是**本地定时通知**：到点由系统弹出来，不需要 App 在运行。"
                 + "文案由你定 —— 刻意不写角色名，因为这条是 App 发的，"
                 + "假装成角色本人在说话会让人出戏。")
        }
    }

    private func limitSection(_ c: YNTheme.Palette) -> some View {
        Section {
            Label("iOS 上没有服务端推送，App 也不能后台常驻 —— "
                  + "所以「角色主动找你」只能靠上面的每日提醒 + 你点开。",
                  systemImage: "info.circle")
                .font(.footnote)
                .foregroundStyle(c.textSecondary)
        } header: {
            Text("这一页的能力边界")
        }
    }

    // MARK: - 帮手

    /// 当前未读（只读展示，让"角标会显示几"在设置里就能看见）。
    private var badgePreview: Int {
        guard let database = environment.database else { return 0 }
        return (try? ConversationRepository(database: database).unreadTotal()) ?? 0
    }

    /// `DatePicker` 要 `Date`，设置里存的是时/分 —— 这里做双向桥接。
    private var timeBinding: Binding<Date> {
        Binding(
            get: {
                var components = DateComponents()
                components.hour = settings.dailyHour
                components.minute = settings.dailyMinute
                return Calendar.current.date(from: components) ?? Date()
            },
            set: { newValue in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: newValue)
                settings.dailyHour = parts.hour ?? settings.dailyHour
                settings.dailyMinute = parts.minute ?? settings.dailyMinute
            }
        )
    }
}
