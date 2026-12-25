import Foundation

/// 生图的全局配置与上次生图时间 —— 持久化。
///
/// ## 权威来源（第 160 轮）
/// Kotlin 用 DataStore 存这套（`AppSettingsStore.kt:83-125`）：
///
/// | key | 默认值 | 出处 |
/// |---|---|---|
/// | `image_gen_enabled` | `false` | :83-84、438 |
/// | `image_gen_model` | `""` | :96 |
/// | `image_gen_size` | `"1024x1024"` | :101-102、497-501 |
/// | `image_gen_count` | `1`（1–4） | :104-105、507-511 |
/// | `image_gen_probability` | `0`（0–100） | :107-108、518-523 |
/// | `image_gen_keywords` | 18 个默认词，`\n` 连接 | :110-113、180-187 |
/// | `image_gen_last_at_<companionId>` | `0` | :124-125、578-584 |
///
/// ## iOS 落点：`app_meta`（第 265 轮修复）
/// Kotlin 的 DataStore 没有直接对应物。iOS 侧**分两处**，但每个值都只有**一个**
/// 权威来源：
///
/// - **开关 / 尺寸 / 张数 / 模型** → `app_meta`。
///   键与合并规则见 `ImageGenPreferences`；模型走「生图线路」的覆盖键
///   （`feature_route.image.model`），与 `ImageGenCoordinator` 实际发请求用的
///   `resolve(.image).model` 是同一份，不再另存 `image_gen.model`。
///   「用途线路 → 生图」页是唯一写入方。
/// - **触发策略**（概率 / 冷却 / 关键词 / 模板 / 上次生图时间）→ `UserDefaults`。
///   本版没有 UI 暴露它们，保持 Kotlin 默认值即可。
///
/// ⚠️ **未配置时 `load()` 返回 nil**（开关缺省关闭 + 线路解析不出模型），
/// 调用方据此不触发 —— 与 Kotlin 的 `DEFAULT_IMAGE_GEN_ENABLED = false` 一致。
/// 不会出现"装了 App 就默认开启自动生图"。
///
/// ⚠️ **这里不存 apiKey** —— apiKey 走 Keychain
/// （`KeychainStore.Key.apiKey`），与第 121 轮的设计一致：
/// 不明文落 SQLite/UserDefaults。
struct ImageGenStore {

    /// 落库的配置快照。
    struct Prefs {
        var global = ImageGenTrigger.GlobalConfig()
        /// 该伴侣上次生图的 epoch 毫秒。0 = 从未生过。
        ///
        /// ⚠️ 单伴侣单值。Kotlin 的 key 是
        /// `image_gen_last_at_<companionId>`（按伴侣分立），
        /// 这里先按「当前伴侣」存一个值 —— 多伴侣分立属下轮。
        var lastGenAtMs: Int64 = 0
    }

    /// 仍留在 `UserDefaults` 的触发策略键（没有 UI，保持默认值）。
    private enum K {
        static let probability = "image_gen_probability"
        static let keywords = "image_gen_keywords"
        static let template = "image_gen_prompt_template"
        static let cooldownMinutes = "image_gen_cooldown_minutes"
        static let lastGenAt = "image_gen_last_at"      // 单伴侣简化
        static let connectionMode = "image_gen_connection_mode"
    }

    private static let defaults = UserDefaults.standard

    /// 读取；**未配置时返回 nil**（调用方据此不触发）。
    ///
    /// 开关 / 尺寸 / 张数 / 模型都从 `app_meta` 读 —— 与「用途线路 → 生图」页的写入端
    /// 共用 `ImageGenPreferences` 的键与合并规则，避免"保存了但读不到"。
    ///
    /// `@MainActor`：`AppEnvironment.shared` 是主线程隔离的；
    /// 现有唯一调用方 `ChatSession.makeImageCoordinator` 本来就在主线程。
    @MainActor
    static func load(requireEnabled: Bool = true) -> Prefs? {
        guard let repo = AppEnvironment.shared.apiConfigs,
              // 线路解析同时给出「发给哪家」与「用什么模型」。
              // 解析不出渠道（没启用的渠道、也没显式绑定）→ 生图无法发请求。
              let route = (try? repo.resolve(purpose: .image)) ?? nil
        else { return nil }

        let enabledRaw = (try? repo.metaValue(forKey: ImageGenPreferences.Key.enabled)) ?? nil
        let sizeRaw = (try? repo.metaValue(forKey: ImageGenPreferences.Key.size)) ?? nil
        let countRaw = (try? repo.metaValue(forKey: ImageGenPreferences.Key.count)) ?? nil

        guard let global = ImageGenPreferences.makeGlobal(
            enabledRaw: enabledRaw,
            effectiveModel: route.model,
            sizeRaw: sizeRaw,
            countRaw: countRaw,
            base: policyConfig(),
            requireEnabled: requireEnabled
        ) else { return nil }

        var prefs = Prefs()
        prefs.global = global
        prefs.lastGenAtMs = Int64(defaults.double(forKey: K.lastGenAt))
        return prefs
    }

    /// 写入**属于 `UserDefaults` 的那部分**：触发策略与上次生图时间。
    ///
    /// 开关 / 尺寸 / 张数 / 模型在 `app_meta`，由「用途线路 → 生图」页负责；
    /// 这里不再重复写 —— 否则又会出现"两处各有一份、互相覆盖"的分歧。
    static func save(_ prefs: Prefs) {
        let d = defaults
        let g = prefs.global
        d.set(g.connectionMode, forKey: K.connectionMode)
        d.set(g.probability, forKey: K.probability)
        d.set(g.promptTemplate, forKey: K.template)
        d.set(g.cooldownMinutes, forKey: K.cooldownMinutes)
        d.set(g.keywords.joined(separator: "\n"), forKey: K.keywords)
        d.set(Double(prefs.lastGenAtMs), forKey: K.lastGenAt)
    }

    /// 关闭生图：清掉显式的开关标记（其余设置保留，下次保存即重新启用）。
    @MainActor
    static func disable() {
        guard let repo = AppEnvironment.shared.apiConfigs else { return }
        try? repo.setMetaValue(nil, forKey: ImageGenPreferences.Key.enabled)
    }

    // MARK: - 触发策略

    /// 从 `UserDefaults` 读触发策略（没有 UI，键缺失时用引擎默认值）。
    ///
    /// 与开关 / 尺寸 / 张数不同，这些值没有第二份存储，直接读即可。
    private static func policyConfig() -> ImageGenTrigger.GlobalConfig {
        var g = ImageGenTrigger.GlobalConfig()
        g.connectionMode = defaults.string(forKey: K.connectionMode) ?? "auto"
        g.probability = min(max(defaults.integer(forKey: K.probability), 0), 100)
        g.promptTemplate = defaults.string(forKey: K.template) ?? "{content}"
        g.cooldownMinutes = max(defaults.integer(forKey: K.cooldownMinutes), 0)
        let rawKeywords = defaults.string(forKey: K.keywords)
            ?? ImageGenTrigger.defaultKeywords.joined(separator: "\n")
        g.keywords = ImageGenTrigger.parseKeywords(rawKeywords)
        return g
    }
}
