import SwiftUI

/// 语义索引（第 268 轮）。
///
/// ## 这一页补的是什么
///
/// 予念的「语义召回」需要的三样东西一直在：`embedding` 列、Rust 的余弦相似度、
/// 查询侧嵌入。**唯独没有人给记忆本身算过向量** ——
/// 于是 `rank_memory` 的语义分量对真实数据恒为 0，语义召回静默退化成关键词匹配。
///
/// 这一页就是那个缺失的索引器的界面：看还差多少条、点一下补齐、失败看原因。
///
/// ## 为什么是「手动点」而不是自动后台跑
///
/// 索引要发网络请求（按条计费）。自动跑意味着用户可能在自己不知情的情况下
/// 花掉几百次调用。一次点击、一次明确的进度，比"后台悄悄花你的钱"诚实。
struct MemoryIndexView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var status: MemoryIndexService.Status = .empty
    @State private var running = false
    @State private var progress: (done: Int, total: Int) = (0, 0)
    @State private var notice: String?

    /// 每批多少条。32 是个折中：太少会让"每批一次事务 + 一次 UI 更新"的开销
    /// 盖过嵌入本身；太多则一条坏数据拖住整批的时间变长。
    private let batchSize = 32

    var body: some View {
        let c = YNTheme.palette(scheme)
        return List {
            // 第 271 轮：Aru 的页面骨架（副标题 + 大标题）
            YNPageHeaderRow(kicker: "记忆", title: "语义索引")

            Section {
                LabeledContent("记忆总数", value: "\(status.total) 条")
                LabeledContent("已索引", value: "\(status.indexed) 条")
                LabeledContent("待索引", value: "\(status.pending) 条")
            } header: {
                Text("进度")
            } footer: {
                Text(status.isComplete
                     ? "全部索引完成 —— 语义召回可以正常工作了。"
                     : "这些记忆目前只能靠关键词被召回。补齐后，意思相近但用词不同的记忆也能被找出来。")
            }

            Section {
                LabeledContent("向量线路", value: status.routeSummary)
            } footer: {
                Text(status.routeReady
                     ? "索引会按这个模型逐条计算向量。换模型后需要重新索引（旧向量与新模型不在同一空间，不能混用）。"
                     : "还没有可用的向量线路。去「我 → 用途线路 → 向量嵌入」选一条。")
            }

            Section {
                if running {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: Double(progress.done),
                                     total: Double(max(progress.total, 1)))
                        Text("正在索引 \(progress.done)/\(progress.total) 条")
                            .font(.caption)
                            .foregroundStyle(c.textSecondary)
                    }
                    .padding(.vertical, 4)
                } else if !status.routeReady {
                    // ⚠️ 只写 `.disabled(...)` 是不够的 —— SwiftUI 不会因为
                    // disabled 改变按钮颜色，看起来仍然可点，用户会反复点、
                    // 然后疑惑"为什么没反应"。这里直接换成说明性文字。
                    Label("先配置向量线路", systemImage: "exclamationmark.circle")
                        .foregroundStyle(c.textTertiary)
                } else if status.isComplete {
                    Label("全部已索引", systemImage: "checkmark.circle")
                        .foregroundStyle(c.textSecondary)
                } else {
                    Button {
                        startIndexing()
                    } label: {
                        Label("开始索引（\(status.pending) 条）",
                              systemImage: "wand.and.stars")
                    }
                }
            } header: {
                Text("操作")
            } footer: {
                Text(status.routeReady
                     ? "索引会按条调用向量接口，产生费用。中途退出会保留已完成的部分，下次接着补。"
                     : "去「我 → 用途线路 → 向量嵌入」选一条渠道后，这里就能点了。")
            }

            YNNoticeSection(text: notice)
        }
        .ynPage(anchor: "语义索引")
        .onAppear(perform: refresh)
    }

    // MARK: - 动作

    private func refresh() {
        guard let database = environment.database else { return }
        status = (try? MemoryIndexService.status(database: database)) ?? .empty
    }

    private func startIndexing() {
        guard let database = environment.database else {
            notice = "运行环境未就绪"
            return
        }
        running = true
        notice = nil
        let total = status.pending
        progress = (0, total)

        // `runBatch` 是**同步阻塞**的（内部等网络），必须离开主线程。
        Task.detached(priority: .utility) {
            var done = 0
            var lastError: String?

            while true {
                let outcome = MemoryIndexService.runBatch(database: database, limit: batchSize)
                if outcome.attempted == 0 { break }

                done += outcome.succeeded
                if let error = outcome.lastError { lastError = error }

                let doneSnapshot = done
                await MainActor.run {
                    progress = (doneSnapshot, total)
                }

                // 一条都没成功 → 说明线路本身有问题（鉴权/地址/模型），
                // 继续跑只会把同一批再失败一次。立刻停。
                if outcome.succeeded == 0 { break }
                if done >= total { break }
            }

            let finalDone = done
            await MainActor.run {
                running = false
                refresh()
                if let lastError {
                    notice = "已索引 \(finalDone) 条；最后一次失败：\(lastError)"
                } else {
                    notice = "已索引 \(finalDone) 条"
                }
            }
        }
    }
}
