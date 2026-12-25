import Foundation

/// 聊天外观（第 270 轮）—— 借 Aru 的主题体系，但**只借结构不借配色**。
///
/// # 借了什么
///
/// Aru 的主题页把外观拆成几个**正交**的维度，每条一个滑杆或一段选择器：
/// 材质 / 配色 / 染色 / 晕染 / 浮起感 / 圆润度 / 鼓胀 / 宽度模式。
/// 拆得细的好处是每一项都能独立调，用户不必在"整体好看"和"某处别扭"之间妥协。
///
/// # 没借什么
///
/// **配色相关的三项（染色 / 晕染 / 自定义配色）一律不做。**
/// 理由不是审美偏好，是第 260 轮已经裁过的结论：
/// 自造色板与系统控件（搜索框、TabView、Sheet）并置时，观感就是"不像 iOS"。
/// 现在全部映射到系统语义色，浅色深色由系统切 —— 引入染色等于把那个问题请回来。
///
/// 剩下四项与颜色无关，而且都是**真实可感知**的差异：
///
/// | Aru | 予念 | 效果 |
/// |---|---|---|
/// | 材质 | `material` | 气泡填充强度（柔和 / 半磨砂 / 玻璃感） |
/// | 圆润度 | `cornerRadius` | 8–24pt |
/// | 鼓胀 | `paddingScale` | 气泡内边距倍率 0.8–1.3 |
/// | 短句/长句/分段 | `width` | 气泡最大宽度 70% / 86% / 94% |
/// | 浮起感 | `lift` | 气泡阴影强度 0–1 |
///
/// # 为什么不放进 `YNTheme`
///
/// `YNTheme` 是**编译期常量**（字号、间距、圆角的一组定值）。这里是**运行期用户偏好**，
/// 存在 `app_meta` 里、随用户改。两者混在一起会让"改哪个生效"变得难以回答。
struct ChatAppearance: Equatable {

    /// 材质。对应 Aru 的「柔和填充 / 半磨砂 / 液态玻璃」。
    ///
    /// ⚠️ 这里的 `glass` 不是真的毛玻璃材质 —— 内容层用 `.ultraThinMaterial`
    /// 会让文字对比度随壁纸变化，读长文时很累。它只是"更低的不透明度 + 描边"，
    /// 视觉上更轻。名字保持用户熟悉的说法。
    enum Material: String, Codable, CaseIterable, Identifiable {
        case soft
        case frosted
        case glass

        var id: String { rawValue }

        var title: String {
            switch self {
            case .soft: return "柔和填充"
            case .frosted: return "半磨砂"
            case .glass: return "轻玻璃"
            }
        }

        /// 助手气泡的不透明度（用户气泡恒定 1.0 —— 它是品牌色，淡了就不像"我说的"）。
        var assistantOpacity: Double {
            switch self {
            case .soft: return 1.0
            case .frosted: return 0.82
            case .glass: return 0.62
            }
        }
    }

    /// 气泡宽度模式。对应 Aru 的「短句 / 长句 / 分段」。
    enum Width: String, Codable, CaseIterable, Identifiable {
        case short
        case wide
        case segmented

        var id: String { rawValue }

        var title: String {
            switch self {
            case .short: return "短句"
            case .wide: return "长句"
            case .segmented: return "分段"
            }
        }

        /// 气泡最大宽度占屏幕宽度的比例。
        var fraction: Double {
            switch self {
            case .short: return 0.70
            case .wide: return 0.86
            case .segmented: return 0.94
            }
        }
    }

    var material: Material = .soft
    /// 圆角 8–24pt。默认 18 = `YNTheme.Radius.bubble`。
    var cornerRadius: Double = 18
    /// 内边距倍率 0.8–1.3。默认 1.0 = 现有 14×10。
    var paddingScale: Double = 1.0
    var width: Width = .wide
    /// 阴影强度 0–1。默认 0.5。
    ///
    /// ⚠️ **v7 起这个字段不再有视觉作用**：气泡不再投影（内容层靠底色分层，
    /// 见 `DESIGN.md` §8 反模式 7），于是"浮起感"无处可施。
    /// 字段与默认值**保留**（`ChatAppearanceTests` 锁住它们，且旧存档里有这个键），
    /// 但设置界面里的滑杆会被移除 —— 一个不生效的开关比没有开关更糟。
    var lift: Double = 0.5

    static let `default` = ChatAppearance()

    // MARK: - 取值边界

    /// 圆角范围。上限 24：再大就不是气泡而是胶囊了，长文本会显得"陷进去"。
    static let cornerRange: ClosedRange<Double> = 8...24
    /// 内边距倍率范围。0.8 已经很紧；1.3 以上一条短回复会占掉半屏。
    static let paddingRange: ClosedRange<Double> = 0.8...1.3
    /// 阴影强度范围。
    static let liftRange: ClosedRange<Double> = 0...1

    /// 夹到合法范围。**任何来源的值都要过这一步** ——
    /// 手滑把圆角设成 200 会让气泡变成一整个圆，看起来像界面坏了。
    func clamped() -> ChatAppearance {
        var copy = self
        copy.cornerRadius = min(max(cornerRadius, Self.cornerRange.lowerBound),
                                Self.cornerRange.upperBound)
        copy.paddingScale = min(max(paddingScale, Self.paddingRange.lowerBound),
                                Self.paddingRange.upperBound)
        copy.lift = min(max(lift, Self.liftRange.lowerBound), Self.liftRange.upperBound)
        return copy
    }

    // MARK: - 存取

    /// app_meta 键（与 `chat.reply_language` / `provider.prompt_cache` 同级）。
    static let storageKey = "chat.appearance"

    /// 默认值 = 与第 260 轮定稿一致（圆角 18 / 内边距 1.0 / 宽度 86% / 柔和填充）。
    /// 也就是说：**从没调过的人看到的和以前一模一样**。
    static func load(from repo: ApiConfigRepository) -> ChatAppearance {
        guard let raw = try? repo.metaValue(forKey: storageKey),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(ChatAppearance.self, from: data) else {
            return .default
        }
        return decoded.clamped()
    }

    func save(to repo: ApiConfigRepository) throws {
        let data = try JSONEncoder().encode(clamped())
        guard let json = String(data: data, encoding: .utf8) else { return }
        try repo.setMetaValue(json, forKey: Self.storageKey)
    }

    /// 恢复默认。
    static func reset(in repo: ApiConfigRepository) throws {
        try repo.setMetaValue("", forKey: storageKey)
    }
}

// 存 JSON：比逐个键更省事，也不会因为将来加字段而让旧值读不出来。
extension ChatAppearance: Codable {
    enum CodingKeys: String, CodingKey {
        case material, cornerRadius, paddingScale, width, lift
    }
}
