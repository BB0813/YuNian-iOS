import SwiftUI

/// 提示词缓存（第 267 轮）。
///
/// ## 这一页回答的问题
/// 「为什么我每轮都在为同一段系统提示付全价？」
/// —— 因为默认情况下每一轮都把「工具定义 + 系统提示」原样重发，
/// 供应商按全价计费。
///
/// ## 为什么只有三档，不做自动判断
/// 自动判断需要知道「这个渠道的缓存策略是什么」，而那取决于供应商实现，
/// 我们只能猜。一个能看见、能改、说清边界的三档开关，比猜错更可靠。
struct PromptCacheView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var policy: PromptCachePolicy = .fiveMinutes
    @State private var notice: String?

    var body: some View {
        let c = YNTheme.palette(scheme)
        return List {
            // 第 271 轮：Aru 的页面骨架（副标题 + 大标题）
            YNPageHeaderRow(kicker: "AI 能力", title: "提示词缓存")

            Section {
                ForEach(PromptCachePolicy.allCases) { option in
                    YNOptionRow(title: option.title,
                                subtitle: option.subtitle,
                                isSelected: policy == option) {
                        select(option)
                    }
                }
            } header: {
                Text("缓存时长")
            } footer: {
                Text("""
                缓存的是「工具定义 + 系统提示」这一整段**稳定前缀**（角色设定、记忆、世界书、运行时指令）。
                Anthropic 的计费是：写入 1.25 倍、读取 **0.1 倍** —— 同一段对话聊过两轮以上就是净赚。
                """)
            }

            Section {
                LabeledContent("当前下发", value: policy.title)
            } footer: {
                Text("""
                ⚠️ **只对 Anthropic 协议的渠道生效**。DeepSeek / Kimi / OpenAI 的缓存是\
                服务端自动的，没有可下发的字段 —— 往它们的请求里塞未知字段会让网关直接报错。
                """)
            }

            Section {
                Text("""
                如果你用的是第三方中转/兼容网关，而它还没实现这个字段，\
                开启后可能收到 400。遇到这种情况把它关掉即可 —— \
                关掉会退回原来的请求形状，与之前完全一致。
                """)
                .font(.caption)
                .foregroundStyle(c.textSecondary)
            }

            YNNoticeSection(text: notice)
        }
        .ynPage(anchor: "提示词缓存")
        .onAppear(perform: load)
    }

    private func load() {
        guard let repo = environment.apiConfigs else { return }
        policy = PromptCachePolicy.load(from: repo)
    }

    private func select(_ option: PromptCachePolicy) {
        guard let repo = environment.apiConfigs else {
            notice = "运行环境未就绪"
            return
        }
        do {
            try option.save(to: repo)
            policy = option
            notice = option == .off
                ? "已关闭，下一轮起不再下发缓存标记"
                : "已改为 \(option.title)，下一轮起生效"
        } catch {
            notice = "保存失败，请稍后重试"
        }
    }
}
