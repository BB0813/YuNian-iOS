import SwiftUI

/// 页面头：副标题 + 大标题。借 Aru 的页面骨架（第 270 轮）。
///
/// # 它解决什么
///
/// Aru 的每个二级页顶上都有两行：**小字副标题 + 大字标题**。
///
/// ```
/// 协作者
/// 主题
/// ```
///
/// 副标题说的是「这是谁的设置 / 从哪进来的」，大标题才是这一页的名字。
/// 予念之前只有 `navigationTitle` —— 系统会把标题塞进导航栏中间的小字里，
/// 页面上方没有任何层级，读起来像"功能列表"而不是"设置项"。
///
/// # 为什么不自己画大标题进导航栏
///
/// 第 222 轮踩过一次：自绘的 `YNPageHeader` 放进 `List` 的页头后，
/// 真机上**标题被切掉第一个字**、右侧计数被切到屏幕外。
/// 原因是 `Spacer + fixedSize` 叠加让整行超宽、被居中后两侧裁掉。
///
/// 所以这里**只作为内容区的第一行**，不接管导航栏的大标题位置 ——
/// 宽度由父容器决定，不存在"整行超宽"的可能。
///
/// # 和导航栏锚点的关系（见 `YNNavAnchor`）
///
/// 这一行随内容滚走之后，导航栏就只剩一个返回按钮 —— 用户失去「我在哪」的
/// 锚点（BACKLOG D9）。补锚点的实现**不在这里**，而在页面层的 `YNNavAnchor`：
/// `List` 会把滚出屏幕的行销毁，挂在行上的 `@State` 与 `.toolbar`
/// 会跟着一起消失 —— 偏偏就是滚走之后最需要它的那一刻（第 285 轮实测）。
struct YNPageHeader: View {

    /// 小字副标题。`nil` = 不显示这一行。
    let kicker: String?
    let title: String
    /// 可选的一句话说明（灰、正文下方）。
    var subtitle: String?

    @Environment(\.colorScheme) private var scheme
    /// 页面层的锚点状态。根页面（对话/通讯录/我）没有 `.ynNavAnchor`，
    /// 这里就是 `nil` —— 页头照旧，不往导航栏塞东西。
    @Environment(YNNavAnchorState.self) private var anchorState: YNNavAnchorState?

    init(kicker: String?, title: String, subtitle: String? = nil) {
        self.kicker = kicker
        self.title = title
        self.subtitle = subtitle
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        VStack(alignment: .leading, spacing: 3) {
            if let kicker, !kicker.isEmpty {
                Text(kicker)
                    .font(.footnote)
                    .foregroundStyle(c.textSecondary)
            }
            Text(title)
                // v6：细体改回 Regular。
                //
                // v5 这里是 `.largeTitle.weight(.light)`，理由是"Aru 的大标题是 thin"。
                // 但 `APPLE-DESIGN-CONSTRAINTS.md` **T2** 写的是「禁止 Light / Thin /
                // UltraLight 字重」，没有任何例外；该文档 §4 又写明"冲突时以本文档为准"。
                // 一条"我们觉得细体更好看"的产品偏好不能凌驾于硬约束之上 ——
                // 这正是 DESIGN.md §9 说的"要改就改产品偏好，不是绕过约束"。
                //
                // HIG Large Title 本身就是 34pt Regular：量级不变，层级仍靠
                // kicker（13pt 次级色）+ 标题（34pt）+ 副标题（15pt 次级色）三级拉开。
                .font(YNTheme.TextStyle.pageTitle)
                .foregroundStyle(c.textPrimary)
                // 一行就够 —— 标题不该换行。换行说明它太长，去改文案。
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(c.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 报告"我还在屏幕上"。`List` 回收滚出屏幕的行 ——
        // 行销毁正是"页头看不见了"的信号，而状态在页面层（见 YNNavAnchor），
        // 所以不会跟着行一起没掉。
        .onAppear { anchorState?.headerVisible = true }
        .onDisappear { anchorState?.headerVisible = false }
    }
}

// MARK: - 导航栏锚点

/// 给二级页补上导航栏锚点（BACKLOG D9 / 第 285 轮）。
///
/// # 问题
///
/// 二级页的内容里有一块自绘大标题（`YNPageHeader`），导航栏标题是空的
/// （否则屏幕上会有两个一样的名字）。它随内容滚走之后，导航栏只剩一个返回按钮 ——
/// 在「模型渠道 → 某条渠道」这种两三层深的路径里，用户不知道自己站在哪一层。
///
/// # 做法
///
/// 页名**滚走之后**淡入导航栏的标题位置（`ToolbarItem(.principal)`），
/// 静止时不显示（避免"标题写两遍"）。
///
/// # 信号：页头被回收 = 页头滚走了
///
/// `List` 回收滚出屏幕的行，行被销毁时 `onDisappear` 触发 —— 那正是
/// "内容里的大字已经彻底滚出去"的时刻。页头把这个事件写进页面层的
/// `YNNavAnchorState`（见下），这里读它。
///
/// 为什么不用 `onScrollVisibilityChange` / `contentOffset` 判断：
/// iOS 26 的导航栏是毛玻璃，不吃滚动边距 —— 内容会从它**下面**滑过去。
/// 于是"这个视图在滚动容器里还剩多少可见"会在文字刚钻到栏下、肉眼仍看得见
/// 的时候翻成不可见，比真正需要的时点早出整整一个导航栏的高度。
/// 第 285 轮先用它做过一版，屏幕顶部就是两行一样的字叠着。
///
/// 也正因为拦不住这段重叠，页名接管的同时会把导航栏底色打开
/// （`.toolbarBackground`）：那一刻栏里有页名了，就让栏不透明，把下面
/// 那半截字盖住。静止时仍透明 —— 画布照常透到状态栏，与其它页面一致。
///
/// # 为什么状态必须在页面层
///
/// 第一版把 `@State` 与 `.toolbar` 都写在页头里。静止时导航栏确实能显示页名
/// （行内的 `.toolbar` 能冒到导航栈），但**一滚动页名就消失** ——
/// 行被回收，它的 `@State` 和那条 `.toolbar` 一起没了。
/// 锚点正好死在最需要它的时刻。
///
/// # 版本
///
/// 全部是 iOS 16/17 就有的 API（`onAppear` / `onDisappear` / `toolbarBackground`），
/// 部署目标 iOS 17 上照常生效，没有 `#available` 分支。
struct YNNavAnchor: ViewModifier {

    let title: String

    @Environment(\.colorScheme) private var scheme
    /// 页头是否在屏幕上。页头往里写，这里读 —— 状态活在页面层，
    /// 不会跟着被回收的行一起消失。
    @State private var state = YNNavAnchorState()

    func body(content: Content) -> some View {
        content
            .environment(state)
            // 页名接管的同时把导航栏底色打开。
            //
            // iOS 26 的导航栏是毛玻璃且不吃滚动边距，内容会从它下面滑过去；
            // 页头的 34pt 大字因此在"已经钻到栏下、但还没滑出去"的那一小段里
            // 依然透过玻璃看得见 —— 此刻页名压上去，屏幕上就是两行一样的字叠着
            // （第 285 轮实测截图）。既然这一刻栏里已经有页名，就让栏变成不透明的
            // 画布底色，把下面那半截字盖住。静止时仍透明（画布照常透到状态栏）。
            .toolbarBackground(YNTheme.palette(scheme).canvasTop, for: .navigationBar)
            .toolbarBackground(state.headerVisible ? .hidden : .visible, for: .navigationBar)
            .toolbar {
                if !state.headerVisible {
                    ToolbarItem(placement: .principal) {
                        Text(title)
                            // `.headline` 而不是 inline 标题的默认字重：
                            // 它在这里是接替 34pt 细体大字，semibold 17pt
                            // 读起来才不像中途掉了一档。
                            .font(.headline)
                            .foregroundStyle(YNTheme.palette(scheme).textPrimary)
                            .lineLimit(1)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            }
            .animation(.easeInOut(duration: 0.16), value: state.headerVisible)
    }
}

extension View {
    /// 页名在滚走之后接管导航栏标题位置。见 `YNNavAnchor`。
    func ynNavAnchor(_ title: String) -> some View {
        modifier(YNNavAnchor(title: title))
    }
}

/// 页头是否在屏幕上。页面层持有，页头往里写（见 `YNNavAnchor`）。
@Observable
final class YNNavAnchorState {
    var headerVisible = true
}
