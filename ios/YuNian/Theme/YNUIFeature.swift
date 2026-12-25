import SwiftUI

/// 版本分叉的统一入口。
///
/// ## 为什么要有这一层
///
/// v7 之前，这个 App 里散落着若干处 `#available(iOS 26.0, *)`。
/// 每一处都是**编译期**就存在的两套代码，但**运行期**只会走其中一套 ——
/// 于是"iOS 17–25 那条路"在 iOS 26 的 CI 模拟器上**永远跑不到**。
///
/// CI 曾用环境变量 `YUNIAN_GLASS_STYLE=legacy` 试图强制走旧路，
/// 但**代码里没有任何地方读这个环境变量**（`ios/YuNian` 下没有一处
/// `ProcessInfo` / `environment[`）—— 那一遍实际上是与第一遍**逐字节相同**的重复运行，
/// 花了整整一遍测试的时间，验证了零件事。
///
/// 现在改用**编译期开关** `YUNIAN_FORCE_LEGACY_UI`：
///
/// ```
/// OTHER_SWIFT_FLAGS="-D YUNIAN_FORCE_LEGACY_UI" xcodebuild test ...
/// ```
///
/// 开关打开时，`legacy` 恒为真，`#available` 那条路被编译成死代码 ——
/// 于是第二遍跑的**确实是** iOS 17–25 的实现。
///
/// ## 怎么加新的版本分叉
///
/// 一律走 `YNUIFeature`，不要在业务代码里直接写 `#available`：
/// 直接写就又出现"第二遍验证不到"的同一个坑。
enum YNUIFeature {

    /// 是否强制走 iOS 17–25 的旧路径。
    ///
    /// 正常构建恒为 `false` —— 走系统的 `#available` 判断。
    /// CI 第二遍打开编译期开关后恒为 `true`。
    static let forceLegacy: Bool = {
        #if YUNIAN_FORCE_LEGACY_UI
        return true
        #else
        return false
        #endif
    }()

    /// 新的系统外观（Liquid Glass）是否可用。
    ///
    /// iOS 26 起系统给按钮自动加 Liquid Glass；iOS 17–25 只能用 `.bordered`。
    /// 两者视觉不同但**功能完全一样**（都是 44pt 命中区的停止键），
    /// 所以这一处分叉不需要单独的行为测试 —— CI 第二遍要保证的是
    /// **旧路径能编译、能跑**。
    ///
    /// ⚠️ 调用点必须写成 `if #available(iOS 26.0, *), !YNUIFeature.forceLegacy` ——
    /// `#available` 那一半是**给编译器看的**（`glass` 样式是 iOS 26 API，
    /// 没有它编译不过），`forceLegacy` 那一半是**给运行时看的**
    /// （CI 第二遍要走的正是旧路径）。
    /// 两半缺一不可：只有 `#available` 时第二遍验证不到旧路；
    /// 只有 `forceLegacy` 时编译不过。
    static var liquidGlassAvailable: Bool {
        !forceLegacy
    }
}
