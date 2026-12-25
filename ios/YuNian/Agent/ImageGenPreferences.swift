import Foundation

/// 「生图设置」的键契约与纯逻辑（可单测）。
///
/// ## 单一真相：`app_meta`
/// 生图设置只存一处（`app_meta`），写读双方共用本文件里的键：
///
/// | 值 | 键 | 写方 | 读方 |
/// |---|---|---|---|
/// | 开关 | `image_gen.enabled` | 用途线路 → 生图 | `ImageGenStore.load()` |
/// | 渠道 | `feature_route.image` | 用途线路 → 生图 | `ApiConfigRepository.resolve(.image)` |
/// | 模型 | `feature_route.image.model` | 用途线路 → 生图 | 同上 |
/// | 尺寸 | `image_gen.size` | 用途线路 → 生图 | `ImageGenStore.load()` |
/// | 张数 | `image_gen.count` | 用途线路 → 生图 | `ImageGenStore.load()` |
///
/// ⚠️ 第 295 轮（v7）：写方从独立的「生图设置」页**并入「用途线路 → 生图」**。
/// 那一页做的第一件事就是选渠道 + 选模型 —— 而线路页已经在做同一件事，
/// 两页各写一遍同一套键，于是「设置页显示已保存、生图却完全用不了」
/// 从结构上就注定发生。键名一个都没改。
///
/// ⚠️ 模型**不再**另存一份 `image_gen.model`：`ImageGenCoordinator` 发请求用的
/// 就是 `resolve(.image).model`（线路覆盖优先，其次渠道行）。另存一份只会让
/// 「设置页显示 A、请求发 B」这种最难查的分歧再次出现。
///
/// ⚠️ 开关缺省为**关闭**：没有显式保存过设置时 `ImageGenStore.load()` 返回 nil，
/// 生图明确不可用 —— 绝不会因为装了 App 就默认出图（对齐 Kotlin
/// `DEFAULT_IMAGE_GEN_ENABLED = false`）。
enum ImageGenPreferences {

    /// `app_meta` 键。模型不在这里 —— 它归「线路」系统（`FeaturePurpose.image.modelKey`）。
    enum Key {
        /// "1" = 用户保存过生图设置。缺省 / 其它值 = 关。
        static let enabled = "image_gen.enabled"
        static let size = "image_gen.size"
        static let count = "image_gen.count"
    }

    /// 尺寸缺省值（Kotlin `image_gen_size` 默认 `1024x1024`）。
    static let defaultSize = "1024x1024"

    /// 可选的画幅。
    ///
    /// ⚠️ 放在契约层而不是视图里：v7 把生图参数搬进「用途线路 → 生图」，
    /// 而**写读双方**都要用同一份列表（设置项展示 + 值归一校验）。
    /// 放在视图里的话，读取端就拿不到"哪些值是合法的"这件事。
    static let sizeOptions = ["1024x1024", "1024x1792", "1792x1024", "512x512"]

    // MARK: - 归一（纯函数）

    /// 开关原始值 → Bool。只认显式写入的 `1` / `true`（大小写不敏感）。
    ///
    /// 缺 key、空串、`0`、`false` 或任意其它值一律视为关闭 ——
    /// "解析失败 = 不可用"而不是"默认开启"。
    static func isEnabled(_ raw: String?) -> Bool {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return value == "1" || value == "true"
    }

    /// 尺寸归一：缺省 / 空白 → `1024x1024`；否则去空白后原样使用。
    static func normalizeSize(_ raw: String?) -> String {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? defaultSize : value
    }

    /// 张数归一：解析失败或 < 1 → 1；超过单次上限 → 上限。
    static func normalizeCount(_ raw: String?) -> Int {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let n = Int(value) ?? 0
        return min(max(n, 1), ImageGenClient.maxImagesPerRequest)
    }

    // MARK: - 合并

    /// 把存储原值合并成触发引擎的配置。
    ///
    /// 返回 nil 的两类情况（=「明确不可用」，调用方据此不触发）：
    /// 1. 没有显式保存过设置（`enabledRaw` 不是 `1`/`true`）；
    /// 2. 生图线路解析不出模型（没配渠道，或绑定渠道的模型为空）。
    ///
    /// - Parameters:
    ///   - enabledRaw: `image_gen.enabled` 原值
    ///   - effectiveModel: `resolve(.image).model`（线路覆盖优先，其次渠道行）
    ///   - sizeRaw / countRaw: `image_gen.size` / `image_gen.count` 原值
    ///   - base: 触发策略（概率 / 冷却 / 关键词 / 模板），由 `ImageGenStore` 提供
    /// - Parameter requireEnabled: `false` 用于**手动「画一张」** ——
    ///   用户已经点名要图，不应再被「自动生图」开关挡住；
    ///   自动触发（回合末按关键词/概率）仍必须要求开关为真。
    static func makeGlobal(
        enabledRaw: String?,
        effectiveModel: String?,
        sizeRaw: String?,
        countRaw: String?,
        base: ImageGenTrigger.GlobalConfig = .init(),
        requireEnabled: Bool = true
    ) -> ImageGenTrigger.GlobalConfig? {
        if requireEnabled {
            guard isEnabled(enabledRaw) else { return nil }
        }

        let model = effectiveModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // 空模型名没有合理降级：`resolveEffective.ready` 会恒 false，
        // 手动路径也会撞上 `ImageGenError.noModel`。在这里就当"没配置"。
        guard !model.isEmpty else { return nil }

        var g = base
        g.enabled = true
        g.model = model
        g.size = normalizeSize(sizeRaw)
        g.count = normalizeCount(countRaw)
        return g
    }
}
