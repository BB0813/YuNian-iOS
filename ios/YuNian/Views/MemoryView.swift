import SwiftUI
import GRDB

/// 记忆页 —— 「它到底记住了我什么」。
///
/// ## 这一页显示的就是**会进提示词的那批**
/// 已核实过（见 `MemoryRepository` 的注释）：`build_user_context` 调
/// `memory.select_working(...)`，**只看编排器持有的 MemorySelector**，
/// 完全不看 `request.tools`。所以这里不是"数据库里有什么"的展示，
/// 而是"模型每回合真的会看到什么"的一部分。
///
/// ## 三层分桶（分桶规则与引擎一致，不是我们自己编的）
/// | 桶 | 条件 | 引擎行为 |
/// |---|---|---|
/// | 短期（`WORKING`） | 未删、未过期 | `select_working` → 每回合注入 |
/// | 长期（`EPISODIC` / `SEMANTIC` …） | 未删、未过期 | 由 `recall_memory` / 每回合召回按相关度挑选 |
/// | 不再注入 | 已软删除**或已过期** | 既不注入也不召回 |
///
/// 第三桶是"它怎么忘了"的常见答案 —— 与聊天页「本轮收据」的
/// 「跳过与说明」正好互补：那里说这一轮带了什么，这里说库里还有什么。
struct MemoryView: View {

    /// 只看某个角色的记忆（第 219 轮：从角色页进来时带上）。
    ///
    /// `nil` = 全部（从「我 → 记忆」进来时的既有行为，保持不变）。
    /// ⚠️ 过滤按 `scope == "COMPANION" && sourceId == companionId` ——
    /// 与 Rust `scope_json_for_ids` 的编码一致；**群聊记忆不属于任何单个角色**，
    /// 所以在角色页里看不到它们（页脚写明了这一点，不装作"这就是全部"）。
    var companionId: Int64?
    /// 只用于说明文案（"只看「阿念」的记忆"）。
    var companionName: String?

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var memories: [MemoryRepository.Memory] = []
    @State private var query = ""
    @State private var showInactive = false
    @State private var sort: MemorySort = .importance
    @State private var notice: String?
    /// 正在编辑的记忆（nil = 编辑 sheet 没开着）。
    @State private var editingMemory: MemoryRepository.Memory?

    /// 作用域过滤（纯函数，可单测）：按角色挑出伴侣记忆。
    static func scoped(_ all: [MemoryRepository.Memory], companionId: Int64?) -> [MemoryRepository.Memory] {
        guard let companionId else { return all }
        return all.filter { $0.scope == "COMPANION" && $0.sourceId == companionId }
    }

    /// 排序方式（**本机排序**，不动引擎召回顺序 —— 那只由 importance/observedAt 决定）。
    enum MemorySort: String, CaseIterable, Identifiable {
        case importance
        case recent

        var id: String { rawValue }

        var title: String {
            switch self {
            case .importance: return "重要度"
            case .recent: return "最近"
            }
        }
    }

    /// 分桶（与引擎行为一致的判定）。
    enum MemoryBucket: String, CaseIterable {
        case working
        case longTerm
        case inactive

        var title: String {
            switch self {
            case .working: return "短期记忆（每回合都带给模型）"
            case .longTerm: return "长期记忆（按相关度召回）"
            case .inactive: return "不再注入（已删除或已过期）"
            }
        }

        var footer: String? {
            switch self {
            case .working:
                return "这些是 WORKING 层：只要未过期，每回合都会被注入，不依赖召回。"
            case .longTerm:
                return "这些不是每回合都送：引擎按相关度挑选（召回条数上限写死在引擎侧，宿主改不了）。"
            case .inactive:
                return "软删除的记录仍在库里（可被备份带走），但既不注入也不再被召回 —— 这就是「它怎么忘了」最常见的原因。"
            }
        }
    }

    /// 一组（供界面直接渲染）。
    struct Group: Identifiable {
        var bucket: MemoryBucket
        var items: [MemoryRepository.Memory]
        var id: String { bucket.rawValue }
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        // 作用域过滤在**分组之前**做：概览数字、分组、搜索都跟着同一个集合走，
        // 否则会出现"上面写 3 条、下面列出 5 条"。
        let scoped = Self.scoped(memories, companionId: companionId)
        let groups = Self.groups(scoped, query: query, showInactive: showInactive,
                                 sort: sort, now: Self.nowMs())

        return List {
            // 第 270 轮：Aru 的页面骨架（副标题 + 大标题）。
            // 副标题说"看的是谁"，大标题是这一页的名字 —— 之前只有导航栏里
            // 一行小字，页面上方完全没有层级。
            YNPageHeaderRow(
                kicker: companionId == nil ? "全部角色" : "这个角色",
                title: "记忆")

            overviewSection(c, memories: scoped)
            ForEach(groups) { group in
                Section {
                    ForEach(group.items) { memory in
                        row(memory, colors: c)
                    }
                } header: {
                    Text("\(group.bucket.title)（\(group.items.count)）")
                } footer: {
                    if let footer = group.bucket.footer {
                        Text(footer)
                    }
                }
            }
            optionsSection(c)
            YNNoticeSection(text: notice)
        }
        .ynPage(anchor: "记忆")
        .searchable(text: $query, prompt: "搜记忆内容")
        .onAppear(perform: reload)
        .sheet(item: $editingMemory) { memory in
            MemoryEditView(memory: memory) { saved in
                // 生效路径不需要任何额外同步：Rust `MemorySelector.select`
                // 每回合经 `AgentStores.listMemories` **实时读库**，没有记忆行缓存。
                notice = saved ? "已保存修改（下一回合起生效）"
                               : "保存失败：这条记录可能已经不在了"
                reload()
            }
        }
    }

    // MARK: - 概览

    private func overviewSection(_ c: YNTheme.Palette,
                                 memories: [MemoryRepository.Memory]) -> some View {
        let counts = Self.counts(memories, now: Self.nowMs())
        return Section {
            LabeledContent("短期", value: "\(counts.working) 条")
            LabeledContent("长期", value: "\(counts.longTerm) 条")
            LabeledContent("不再注入", value: "\(counts.inactive) 条")

            // 第 268 轮：语义召回的前置 —— 记忆本身要先把向量算出来，
            // 否则 Rust 那边的余弦相似度对真实数据恒为 0。
            NavigationLink {
                MemoryIndexView()
            } label: {
                LabeledContent("语义索引", value: "查看")
            }
        } header: {
            Text(companionId == nil ? "总共 \(memories.count) 条"
                                    : "「\(companionName ?? "这个角色")」的记忆 \(memories.count) 条")
        } footer: {
            Text(companionId == nil
                 ? """
                   只有"短期"与"长期"里的记录会被模型看到。想确认**最近一轮**到底带了哪些记忆，
                   去聊天里长按那条回复 → 「本轮收据」—— 那里有逐条材料与字数。
                   """
                 : """
                   这里只显示**属于这个角色**的记忆。群聊记忆不属于任何单个角色，
                   所以不在这一页（要全看就去「我 → 记忆」）。
                   想确认**最近一轮**带了哪些，长按那条回复 → 「本轮收据」。
                   """)
        }
    }

    // MARK: - 一行记忆

    private func row(_ memory: MemoryRepository.Memory, colors c: YNTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(memory.content)
                .font(.subheadline)
                .foregroundStyle(memory.isDeleted ? c.textTertiary : c.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: YNTheme.Space.sm) {
                Text(Self.typeTitle(memory.memoryType))
                Text(memory.scope == "GROUP" ? "群组" : "伴侣")
                if let expires = memory.expiresAt {
                    Text(Self.expiryTitle(expires, now: Self.nowMs()))
                }
                if memory.accessCount > 0 {
                    Text("取用 \(memory.accessCount) 次")
                }
                Spacer()
                Text(Self.importanceTitle(memory.importance))
            }
            .font(.caption2)
            .foregroundStyle(c.textTertiary)
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing) {
            if !memory.isDeleted {
                Button(role: .destructive) {
                    softDelete(memory)
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
        // 左滑 = 恢复（只对已删除的出现）。与右滑删除方向相反，
        // 避免"同一个方向既是删又是恢复"而误触。
        .swipeActions(edge: .leading) {
            if memory.isDeleted {
                Button {
                    restore(memory)
                } label: {
                    Label("恢复", systemImage: "arrow.uturn.backward")
                }
                .tint(YNTheme.palette(scheme).accent)
            }
        }
        // 点按 = 编辑（改动最小的入口，比行内展开多一步但能放下完整表单）。
        // 已删除的行没有编辑意义 —— 引擎根本不读它；提示先恢复再编辑，
        // 不然用户会以为"改了没生效"。
        .onTapGesture {
            if memory.isDeleted {
                notice = "这条已删除 —— 先左滑恢复，再编辑"
            } else {
                editingMemory = memory
            }
        }
    }

    // MARK: - 选项

    private func optionsSection(_ c: YNTheme.Palette) -> some View {
        Section {
            Picker("排序", selection: $sort) {
                ForEach(MemorySort.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            Toggle("显示已删除 / 已过期", isOn: $showInactive)
                .tint(c.accent)
        } header: {
            Text("显示")
        } footer: {
            Text("""
            排序只影响**这一页**的显示，不影响引擎的召回顺序（那是按重要度与时间算的）。
            删除是**软删除**：记录留在库里，可被备份带走，但不再注入、不再召回；
            已删除的条目**左滑可恢复**（恢复后若已过期，仍不会进提示词）。
            """)
        }
    }

    // MARK: - 数据

    private func reload() {
        guard let repo = environment.memoryRepo else {
            memories = []
            return
        }
        memories = repo.listAll()
    }

    private func softDelete(_ memory: MemoryRepository.Memory) {
        guard let repo = environment.memoryRepo else { return }
        let ok = repo.softDelete(id: memory.id)
        notice = ok ? "已删除一条记忆（软删除，左滑可恢复）"
                    : "删除失败：这条记录可能已经不在了"
        reload()
    }

    /// 恢复（撤销软删除）。
    ///
    /// ⚠️ 恢复**不等于**一定被注入：已过期的记忆恢复后仍不进提示词
    /// （有效期是另一个维度）。所以提示语要把这两种结果分开说。
    private func restore(_ memory: MemoryRepository.Memory) {
        guard let repo = environment.memoryRepo else { return }
        let ok = repo.restore(id: memory.id)
        if !ok {
            notice = "恢复失败：这条记录可能已经不在了"
        } else if let expires = memory.expiresAt, expires <= Self.nowMs() {
            notice = "已恢复，但它已过期 —— 仍不会进提示词（有效期不因恢复而延长）"
        } else {
            notice = "已恢复（下一回合起重新参与注入/召回）"
        }
        reload()
    }

    private static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    // MARK: - 纯逻辑（可单测）

    /// 分桶判定。
    ///
    /// ⚠️ 判定必须与引擎**逐条对齐**（`memory_selector.rs:135/169`）：
    /// `WORKING` 走短期注入、其余走召回；已删除或已过期的两边都不进。
    /// 这里写错的表现是"界面说会注入、实际没注入" —— 比不显示更误导。
    nonisolated static func bucket(of memory: MemoryRepository.Memory,
                                   now: Int64) -> MemoryBucket {
        if memory.isDeleted { return .inactive }
        if let expires = memory.expiresAt, expires <= now { return .inactive }
        return memory.memoryType == "WORKING" ? .working : .longTerm
    }

    nonisolated static func counts(_ memories: [MemoryRepository.Memory],
                                   now: Int64) -> (working: Int, longTerm: Int, inactive: Int) {
        var working = 0, longTerm = 0, inactive = 0
        for memory in memories {
            switch bucket(of: memory, now: now) {
            case .working: working += 1
            case .longTerm: longTerm += 1
            case .inactive: inactive += 1
            }
        }
        return (working, longTerm, inactive)
    }

    /// 过滤 + 分桶 + 排序（纯函数，便于单测；界面直接渲染它）。
    nonisolated static func groups(_ memories: [MemoryRepository.Memory],
                                   query: String,
                                   showInactive: Bool,
                                   sort: MemorySort,
                                   now: Int64) -> [Group] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var buckets: [MemoryBucket: [MemoryRepository.Memory]] = [:]
        for memory in memories {
            let target = bucket(of: memory, now: now)
            if target == .inactive, !showInactive { continue }
            if !keyword.isEmpty, !memory.content.lowercased().contains(keyword) { continue }
            buckets[target, default: []].append(memory)
        }
        // 桶的顺序固定：短期 → 长期 → 不再注入（"会注入的"永远在上面）
        return MemoryBucket.allCases.compactMap { bucket in
            guard let items = buckets[bucket], !items.isEmpty else { return nil }
            let sorted = items.sorted { lhs, rhs in
                switch sort {
                case .importance:
                    if lhs.importance != rhs.importance { return lhs.importance > rhs.importance }
                    return lhs.observedAt > rhs.observedAt
                case .recent:
                    if lhs.observedAt != rhs.observedAt { return lhs.observedAt > rhs.observedAt }
                    return lhs.importance > rhs.importance
                }
            }
            return Group(bucket: bucket, items: sorted)
        }
    }

    // MARK: - 文案

    /// 记忆类型的中文名（未知类型回退成原名 —— 引擎加了新类型也不会显示空白）。
    static func typeTitle(_ type: String) -> String {
        switch type {
        case "WORKING": return "短期"
        case "EPISODIC": return "情景"
        case "SEMANTIC": return "语义"
        case "PROCEDURAL": return "程序"
        default: return type.isEmpty ? "未标注" : type
        }
    }

    static func importanceTitle(_ importance: Double) -> String {
        String(format: "重要度 %.2f", importance)
    }

    static func expiryTitle(_ expiresAt: Int64, now: Int64) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        let date = Date(timeIntervalSince1970: TimeInterval(expiresAt) / 1000)
        if expiresAt <= now { return "已过期 \(formatter.string(from: date))" }
        return "有效至 \(formatter.string(from: date))"
    }
}

// MARK: - 编辑

/// 编辑一条记忆的内容与重要度。
///
/// ## 为什么只开放这两列
/// `unified_memories` 其余列都背着引擎语义：`memoryType` 决定进短期还是召回、
/// `expiresAt` 决定过期、`scope`/`sourceId` 决定归属 —— 改错任何一列都会让
/// 这条记忆静默地从提示词里消失或串到别的角色身上。内容与重要度才是用户
/// 真正会想改的，而且改它们不改变"这条记忆属于谁、何时失效"。
///
/// ## 为什么不走 `AgentStores.updateMemory`
/// 那是 Rust 记忆工具（`memory.update`）的宿主实现：它把未提供的字段一并重置、
/// 还会把 `lastAccessedAt` 刷成 now（把"界面改一笔"伪装成一次取用）。
/// 界面编辑只需要 content + importance，直接按 `MemoryRepository.setDeleted`
/// 的同款最小 UPDATE 写库；`version = version + 1` 与引擎侧更新路径
/// （`AgentStores.updateMemory`）保持一致。
///
/// ## 生效路径（无需额外同步）
/// Rust `MemorySelector.select` 每回合经 `AgentStores.listMemories` **实时读库**
/// （`pool.read` 现查，唯一的缓存是按文本键的 embedding 缓存，与本编辑无关），
/// 保存后下一回合自然生效。
private struct MemoryEditView: View {

    let memory: MemoryRepository.Memory
    /// 保存结果（false = 行不存在或已删除，界面据此给提示）。
    var onSaved: (Bool) -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    @State private var content: String
    @State private var importance: Double

    init(memory: MemoryRepository.Memory, onSaved: @escaping (Bool) -> Void) {
        self.memory = memory
        self.onSaved = onSaved
        _content = State(initialValue: memory.content)
        _importance = State(initialValue: min(max(memory.importance, 0), 1))
    }

    /// 空白内容不允许保存：引擎写入侧本就拒绝空白记忆
    /// （`AgentStores.insertMemory` 收到空白直接丢弃），编辑侧保持同一约束。
    private var contentIsValid: Bool {
        !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let c = YNTheme.palette(scheme)
        return NavigationStack {
            List {
                Section {
                    TextEditor(text: $content)
                        .frame(minHeight: 120)
                } header: {
                    Text("内容")
                } footer: {
                    Text("这里改的就是会进提示词的原文（`unified_memories.content`）。")
                }

                Section {
                    Slider(value: $importance, in: 0...1, step: 0.05)
                    LabeledContent("重要度", value: String(format: "%.2f", importance))
                } header: {
                    Text("重要度")
                } footer: {
                    Text("0~1。长期记忆按重要度参与召回挑选（越高越优先）；短期记忆只要未过期每回合都注入。")
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(YNCanvas())
            .navigationTitle("编辑记忆")
            .navigationBarTitleDisplayMode(.inline)
            .tint(c.accent)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(!contentIsValid)
                }
            }
        }
    }

    /// 列名对齐 schema v45 的 `unified_memories`（content / importance / updatedAt / version）。
    /// `WHERE isDeleted = 0` 与 `AgentStores.updateMemory` 同一语义：
    /// 编辑一条已删除的记忆没有意义，行不在了就如实报失败。
    private func save() {
        guard let database = environment.database else {
            onSaved(false)
            dismiss()
            return
        }
        let clamped = min(max(importance, 0), 1)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        do {
            let changed = try database.pool.write { db -> Int in
                try db.execute(sql: """
                    UPDATE unified_memories
                    SET content = ?, importance = ?, updatedAt = ?, version = version + 1
                    WHERE id = ? AND isDeleted = 0
                    """, arguments: [content, clamped, now, memory.id])
                return db.changesCount
            }
            onSaved(changed > 0)
        } catch {
            onSaved(false)
        }
        dismiss()
    }
}
