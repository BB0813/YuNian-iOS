import SwiftUI

/// 全局消息搜索 —— 跨所有会话搜历史消息内容。
///
/// ## 为什么需要它
/// 会话列表的搜索只匹配**角色名**和**最后一条消息**；
/// 聊天内搜索只在**当前会话**里找。想找"上周说过的那句话在哪"时，
/// 两者都做不到。
///
/// ## 为什么用 FTS 而不是内存过滤
/// 与聊天内搜索不同，这里要扫的是**全库所有消息**（可能几万条），
/// 不可能全部读进内存。`message_search_index` 是两端共用的 FTS 表，
/// 正是为这个场景设计的。
///
/// ## ⚠️ 索引维护的责任
/// FTS 表没有外键，索引由写入方手工维护（见 `upsertSearchIndex` 的注释）。
/// 若某条消息写入时漏了索引，这里就搜不到 —— 这是与 Android 共用的约束，
/// 不是本页能修的。
struct GlobalSearchView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var query = ""
    /// 解析逻辑在 `GlobalSearchHit`（可测：D11 就是这段 SQL 的 join 条件错了）。
    @State private var results: [GlobalSearchHit] = []
    @State private var isSearching = false
    /// 正在跑的搜索任务。连续输入时取消上一次 ——
    /// 否则旧关键词的查询晚回来会盖掉新关键词的结果（结果与输入框对不上）。
    @State private var searchTask: Task<Void, Never>?

    // 第 260 轮起 `YNTheme` 全用系统语义色，浅深自动切换 —— 不需要判断 scheme。
    private var textPrimary: Color { YNTheme.palette(scheme).textPrimary }
    private var textSecondary: Color { YNTheme.palette(scheme).textSecondary }
    private var textTertiary: Color { YNTheme.palette(scheme).textTertiary }

    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                Section {
                    Text("输入关键词，搜索所有会话里的历史消息。")
                        .font(.footnote)
                        .foregroundStyle(textTertiary)
                }
            } else if isSearching {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("搜索中…").font(.footnote).foregroundStyle(textTertiary)
                    }
                }
            } else if results.isEmpty {
                Section {
                    ContentUnavailableView.search(text: query)
                }
            } else {
                Section {
                    ForEach(results) { hit in
                        NavigationLink {
                            // `focusMessageId`：落到命中的那一条，而不是会话底部。
                            // 群聊与单聊是两页两条导航路径 —— 不能混着走，
                            // 否则群消息会开成某个角色的私聊（D11）。
                            switch hit.kind {
                            case .chat:
                                ChatView(companionId: hit.conversationId, focusMessageId: hit.id)
                            case .group:
                                GroupChatView(groupId: hit.conversationId, focusMessageId: hit.id)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    // 群聊命中给个「群」标签：只写名字时，
                                    // 群里那句和同名角色的私聊那句在列表里长得一模一样。
                                    if hit.kind == .group {
                                        Text("群")
                                            .font(.caption2)
                                            .foregroundStyle(textTertiary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .overlay {
                                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                    .strokeBorder(textTertiary.opacity(0.35), lineWidth: 0.5)
                                            }
                                    }
                                    Text(hit.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(textPrimary)
                                    Spacer()
                                    // 与聊天页时间分隔线同一套口径（`MessageTimeFormat`）：
                                    // 原先这里用 `.abbreviated`，同一条消息在搜索页是
                                    // 「2026年12月12日 14:16」、在聊天页是「12月3日 06:29」。
                                    Text(MessageTimeFormat.label(for: hit.timestamp))
                                        .font(.caption2)
                                        .foregroundStyle(textTertiary)
                                }
                                Text(hit.text)
                                    .font(.footnote)
                                    .foregroundStyle(textSecondary)
                                    .lineLimit(2)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                } header: {
                    Text("\(results.count) 条结果")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(YNCanvas())
        .navigationTitle("搜索消息")
        .navigationBarTitleDisplayMode(.inline)
        // ⚠️ 第 285 轮：`placement` 必须显式指定。
        //
        // 用默认值时搜索栏藏在导航栏抽屉里，**要下拉才出现** —— 而这个页面存在的
        // 唯一理由就是搜索：用户进来看到"搜索消息"标题、下面一行说明文字、
        // 一片空白，会以为坏了（实测就是这个反应）。
        // `.navigationBarDrawer(displayMode: .always)` 让它一进来就在。
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索所有聊天记录"
        )
        .onChange(of: query) { _, newValue in
            runSearch(newValue)
        }
        .onDisappear {
            searchTask?.cancel()
            searchTask = nil
        }
    }

    // MARK: - 搜索

    private func runSearch(_ keyword: String) {
        searchTask?.cancel()
        searchTask = nil
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let database = environment.database else {
            results = []
            isSearching = false
            return
        }
        isSearching = true
        searchTask = Task {
            // 120ms 防抖：连续打字时不必每个字都打一次 FTS。
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let ids = (try? database.searchMessageIds(matching: trimmed, limit: 100)) ?? []
            let loaded = (try? GlobalSearchHit.load(ids: ids, database: database)) ?? []
            guard !Task.isCancelled else { return }
            results = loaded
            isSearching = false
        }
    }
}
