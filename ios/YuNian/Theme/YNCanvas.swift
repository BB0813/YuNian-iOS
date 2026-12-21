import SwiftUI

/// 全屏画布（v6：仍然是**全 App 唯一带色度的面**）。
///
/// # 它是什么
///
/// 一张从上到下极缓的冷紫渐变：上端略带色、下端接近白。
/// 列表卡片、气泡、导航栏仍用系统色 —— 它们浮在一张很淡的纸上，
/// 而不是浮在一张彩色壁纸上。
///
/// # 为什么保留它（v3 曾把它整个删掉）
///
/// 第 260 轮把画布改成纯 `systemGroupedBackground`，理由是"系统 App 没有画布"。
/// 那一步走过头了：纯灰底 + 灰字母头像 + 满屏分隔线，整屏没有一个"面"是亮的，
/// 观感是灰、闷、像没做完的工程。
///
/// 真正的问题从来不是"有渐变"，是**自造色板**与系统语义色两套颜色并置。
/// 这里两个端点都是极低饱和的近白 / 近黑，所以不会和系统控件打架。
///
/// # 三个硬约束
///
/// 1. **只有这一处**可以有自造渐变（`DESIGN.md` §8 反模式 1）。
/// 2. 两个端点必须是**不透明色**，不能响应 Reduce Transparency 变成半透明 ——
///    画布是底，底一旦透就会和系统底色混出脏色。
/// 3. 它必须 `ignoresSafeArea()` 铺到 TabBar / 工具栏**之下**（**M6**），
///    让系统材质有东西可采样。
struct YNCanvas: View {

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = YNTheme.palette(scheme)
        LinearGradient(colors: [c.canvasTop, c.canvasBottom],
                       startPoint: .top,
                       endPoint: .bottom)
            .ignoresSafeArea()
    }
}
