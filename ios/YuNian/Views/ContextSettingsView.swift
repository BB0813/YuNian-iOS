import SwiftUI

/// 上下文 —— 两个**真的能生效**的上限。
///
/// ## 为什么单独一页
///
/// v6 这一页叫「上下文与收据」，把两件不相干的东西塞在一起：
/// 收据（某一轮模型收到了什么）与上下文选项（两个上限）。
/// 于是它有两个标题（「上下文」/「本轮收据」），
/// 而且从设置进来看不到任何收据 —— 那一半是永远走不到的死代码。
///
/// v7 拆开：收据由聊天页长按回复进入的上下文账本页呈现，
/// 这一页只管两个上限。
///
/// ## 只放真能生效的
///
/// 其它上下文开关（记忆召回条数、L2 安全说明、L4 记忆技能说明）
/// 目前**写死在引擎侧、宿主改不了** —— 放上来就是一个拨了没反应的开关。
struct ContextSettingsView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var contextSettings = ContextSettings()
    /// 是否已**成功**读到上下文选项。
    ///
    /// 两个 Stepper 都是改动即保存；未加载成功时 `ContextSettings()` 的默认值
    /// （100 / 200）会把用户已存的上限覆盖掉。加载成功前锁住，失败时给可读说明。
    @State private var didLoad = false
    /// 加载失败的可读说明。
    @State private var loadError: String?

    var body: some View {
        let c = YNTheme.palette(scheme)

        List {
            Section {
                if let loadError {
                    Label(loadError, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(c.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Stepper(value: $contextSettings.historyLimit,
                        in: ContextSettings.historyLimitRange,
                        step: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("历史消息上限")
                        Text("当前 \(contextSettings.historyLimit) 条")
                            .font(.caption)
                            .foregroundStyle(c.textSecondary)
                    }
                }
                .disabled(!didLoad)
                Stepper(value: $contextSettings.workingMemoryLimit,
                        in: ContextSettings.workingMemoryLimitRange,
                        step: 20) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("短期记忆注入上限")
                        Text("当前 \(contextSettings.workingMemoryLimit) 条")
                            .font(.caption)
                            .foregroundStyle(c.textSecondary)
                    }
                }
                .disabled(!didLoad)
            } header: {
                Text("上下文选项")
            } footer: {
                Text("""
                下一回合生效。
                「历史消息上限」由本机截断（引擎收到多少就送多少）；「短期记忆注入上限」写在 settings 里，引擎读它。
                其它上下文开关（记忆召回条数、L2 安全说明、L4 记忆技能说明）目前**写死在引擎侧、宿主改不了**，
                所以这里不放 —— 放上去就是一个拨了没反应的开关。
                """)
            }
            .onChange(of: contextSettings) { _, newValue in
                // ⚠️ 未成功加载就保存 = 用默认值（100 / 200）覆盖已存上限。
                guard didLoad else { return }
                guard let repo = environment.apiConfigs else { return }
                try? newValue.save(to: repo)
            }
        }
        .ynPage()
        .navigationTitle("上下文")
        .onAppear { loadContextSettings() }
    }

    /// 读取上下文选项。
    ///
    /// `ContextSettings.load` 对单键读失败 / 值非法都会静默回落默认值
    /// （100 / 200）。所以先逐键验证：键不存在是正常的首次使用，
    /// 存在但解析不了或越界则是坏数据 —— 此时锁住 Stepper，
    /// 避免下一次拨动把默认值写回去。
    ///
    /// ⚠️ 用验证过的**同一批**原始值构造设置，不再 `ContextSettings.load`
    /// 二次读库：两次读之间失败会让 `load` 回落默认值，而 `didLoad` 已置真。
    private func loadContextSettings() {
        guard let repo = environment.apiConfigs else {
            didLoad = false
            loadError = "上下文选项暂时无法读取（数据库未就绪），已锁定，避免用默认值覆盖已存设置。"
            return
        }
        do {
            let historyRaw = try repo.metaValue(forKey: ContextSettings.historyLimitKey)
            let workingRaw = try repo.metaValue(forKey: ContextSettings.workingMemoryLimitKey)
            guard Self.isValidLimit(historyRaw, range: ContextSettings.historyLimitRange),
                  Self.isValidLimit(workingRaw, range: ContextSettings.workingMemoryLimitRange) else {
                didLoad = false
                loadError = "已存的上下文选项无法解析，已锁定，避免覆盖原设置。"
                return
            }
            var loaded = ContextSettings()
            if let historyRaw, let value = Int(historyRaw) {
                loaded.historyLimit = value
            }
            if let workingRaw, let value = Int(workingRaw) {
                loaded.workingMemoryLimit = value
            }
            contextSettings = loaded
            didLoad = true
            loadError = nil
        } catch {
            didLoad = false
            loadError = "上下文选项读取失败，已锁定，避免用默认值覆盖已存设置。请稍后重试。"
        }
    }

    /// `nil`（键不存在）合法；有值则必须是可解析且落在范围内的整数。
    private static func isValidLimit(_ raw: String?, range: ClosedRange<Int>) -> Bool {
        guard let raw else { return true }
        guard let value = Int(raw) else { return false }
        return range.contains(value)
    }
}
