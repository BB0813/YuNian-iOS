import SwiftUI
import GRDB

/// 生图设置页（第 251 轮）。
///
/// ## 为什么必须有这一页
///
/// 「画一张」的入口早就有了（顶栏 `⋯`），但它**永远画不出图**：
///
/// 1. 生图走 `feature_route.image` 指向的渠道，而 iOS **没有任何界面能把这条路由绑上**
///    —— `ApiConfigRepository.bind(purpose:configId:)` 存在，但没人调用 `.image`。
/// 2. `ImageGenCoordinator.Deps.imageModel` 取自 `route.model`，路由为空时它是空串，
///    请求体就是 `{"model": "", …}`，任何服务端都会拒。
///
/// 换句话说：**功能代码是完整的，缺的是"让用户告诉它用哪家画"这一步。**
///
/// ## 设计
///
/// 三块，从上到下就是用户的思考顺序：
///
/// 1. **用哪家画** —— 从已配置的渠道里选一个（或"跟随聊天"）
/// 2. **用什么模型** —— 常见生图模型一键选，也能手填
/// 3. **画多大** —— 尺寸与张数
///
/// ## 存哪里（第 265 轮修复：单一真相）
/// 全部落 `app_meta`，且**只写一次**：
///
/// - 渠道 → `feature_route.image`（与「用途线路」页同一个键）
/// - 模型 → `feature_route.image.model`（`resolve(.image)` 读的就是它）
/// - 开关 / 尺寸 / 张数 → `ImageGenPreferences.Key`
///
/// `ImageGenStore.load()` 直接从这套键读取，`ImageGenCoordinator` 再从
/// `resolve(.image)` 取渠道与模型 —— 保存一次，整条链路就通了。
/// 原先这里写的是 `image_gen.model/config_id`，而读取端根本不看它们，
/// 才会出现"设置页显示已保存、生图却完全用不了"。
struct ImageGenSettingsView: View {

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    /// 所有已配置渠道（供选择）。
    @State private var channels: [Channel] = []
    /// 当前绑定到 `.image` 的渠道 id（nil = 跟随聊天）。
    @State private var boundConfigId: Int64?
    /// 生图模型名（空 = 用渠道默认）。
    @State private var modelName = ""
    @State private var size = ImageGenSettingsView.defaultSize
    @State private var count = 1
    @State private var loadError: String?
    @State private var savedToast: String?
    /// 是否启用生图（自动触发）。手动「画一张」不受它限制。
    @State private var enabled = false
    /// 是否已完成一次成功加载 —— 未加载完就保存会把默认值写回去。
    @State private var didLoad = false

    /// 由调用方传入：`ApiConfigRepository` 的 init 需要 database，
    /// 而这个页面是独立 sheet，拿不到上层注入的 environment。
    let environment: AppEnvironment

    struct Channel: Identifiable, Equatable {
        let id: Int64
        let name: String
        let provider: String
        let model: String
        let baseUrl: String
    }

    static let defaultSize = "1024x1024"
    static let sizeOptions = ["1024x1024", "1024x1792", "1792x1024", "512x512"]

    /// 常见生图模型（点一下填进去，省得手打错）。
    /// 不追求穷举 —— 生图模型更新太快，列表迟早过时，所以同时保留手填。
    static let commonModels = [
        "dall-e-3",
        "gpt-image-1",
        "flux-schnell",
        "flux-dev",
        "stable-diffusion-3",
        "seedream-3.0",
    ]

    /// 开关 / 尺寸 / 张数 / 模型键统一由 `ImageGenPreferences` 与
    /// `FeaturePurpose.image` 提供 —— 与 `ImageGenStore.load()` 读的是同一份。
    private static let imagePurpose = FeaturePurpose.image

    var body: some View {
        let c = YNTheme.palette(scheme)
        NavigationStack {
            Form {
            // 第 271 轮：Aru 的页面骨架（副标题 + 大标题）
            YNPageHeaderRow(kicker: "能力", title: "生图设置")

                channelSection(c)
                modelSection(c)
                sizeSection(c)
                enableSection(c)
                statusSection(c)
            }
            .ynPage(anchor: "生图设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { save() }
                }
            }
            .task { load() }
            .overlay(alignment: .bottom) {
                if let savedToast {
                    Text(savedToast)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(.black.opacity(0.72), in: Capsule())
                        .padding(.bottom, 24)
                }
            }
        }
    }

    // MARK: - 用哪家画

    private func channelSection(_ c: YNTheme.Palette) -> some View {
        Section {
            // 「跟随聊天」是默认：多数用户的聊天渠道也能生图（OpenAI 兼容）。
            // 把它放在第一项，用户不动就是最省事的配置。
            YNOptionRow(title: "跟随聊天渠道",
                        subtitle: "用当前启用的聊天渠道画",
                        isSelected: boundConfigId == nil) {
                boundConfigId = nil
            }

            ForEach(channels) { channel in
                YNOptionRow(title: channel.name,
                            subtitle: "\(channel.provider) · \(channel.model)",
                            isSelected: boundConfigId == channel.id) {
                    // 只有**换了渠道**才清模型名；重复点当前渠道不该清掉。
                    if boundConfigId != channel.id, modelName.isEmpty == false {
                        modelName = ""
                    }
                    boundConfigId = channel.id
                }
            }
        } header: {
            Text("用哪家画")
        } footer: {
            if channels.isEmpty {
                Text("还没有配置任何渠道。先到「我 → 渠道」添加一个，再回来选。")
                    .foregroundStyle(c.warning)
            } else {
                Text("生图会走这里选的渠道。选「跟随聊天渠道」时用当前启用的那条。")
            }
        }
    }

    // MARK: - 用什么模型

    private func modelSection(_ c: YNTheme.Palette) -> some View {
        Section {
            TextField("模型名，例如 dall-e-3", text: $modelName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.body.monospaced())

            // 一键填入常见模型
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: YNTheme.Space.sm) {
                    ForEach(Self.commonModels, id: \.self) { name in
                        Button {
                            modelName = name
                        } label: {
                            Text(name)
                                .font(.caption.monospaced())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    (modelName == name ? c.accent.opacity(0.22) : c.surface),
                                    in: Capsule()
                                )
                                .foregroundStyle(modelName == name ? c.accent : c.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("用什么模型")
        } footer: {
            Text("留空则用所选渠道的默认模型。名字必须和服务商文档一致 —— 写错会直接返回错误。")
        }
    }

    // MARK: - 画多大

    private func sizeSection(_ c: YNTheme.Palette) -> some View {
        Section("画多大") {
            Picker("尺寸", selection: $size) {
                ForEach(Self.sizeOptions, id: \.self) { option in
                    Text(option).tag(option)
                }
            }
            .pickerStyle(.menu)

            Stepper(value: $count, in: 1...4) {
                HStack {
                    Text("张数")
                    Spacer()
                    Text("\(count)")
                        .foregroundStyle(c.textSecondary)
                        .monospacedDigit()
                }
            }
        }
    }

    // MARK: - 开关

    /// 「自动生图」总开关。
    ///
    /// ⚠️ 只控制**回合末自动触发**；手动「画一张」不受影响
    /// （用户点名要图时再被开关挡住，是很莫名其妙的失败）。
    private func enableSection(_ c: YNTheme.Palette) -> some View {
        Section {
            Toggle("自动生图", isOn: $enabled)
        } footer: {
            Text("关掉后，回合结束时不会再自动配图；手动「画一张」不受这个开关影响。")
        }
    }

    // MARK: - 状态

    private func statusSection(_ c: YNTheme.Palette) -> some View {
        Section {
            if let loadError {
                Label(loadError, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(c.warning)
                    .font(.footnote)
            }
            HStack {
                Text("当前生效")
                Spacer()
                Text(effectiveSummary)
                    .foregroundStyle(c.textSecondary)
                    .font(.footnote)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }
        } header: {
            Text("状态")
        } footer: {
            Text("改完点「完成」保存。生图时会按这里的设置发请求。")
        }
    }

    private var effectiveSummary: String {
        let channelName: String
        if let boundConfigId, let channel = channels.first(where: { $0.id == boundConfigId }) {
            channelName = channel.name
        } else if let firstName = channels.first?.name {
            channelName = "跟随聊天（\(firstName)）"
        } else {
            channelName = "跟随聊天"
        }
        let model = modelName.isEmpty ? "默认模型" : modelName
        return "\(channelName) · \(model)"
    }

    // MARK: - 读写

    private func load() {
        guard let db = AppEnvironment.shared.database else {
            loadError = "数据库未就绪"
            return
        }
        do {
            // 渠道列表
            let rows = try db.pool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT id, name, provider, model, baseUrl
                    FROM api_configs ORDER BY id
                    """)
            }
            channels = rows.compactMap { row in
                guard let id = row["id"] as Int64? else { return nil }
                return Channel(
                    id: id,
                    name: (row["name"] as String?) ?? "未命名",
                    provider: (row["provider"] as String?) ?? "",
                    model: (row["model"] as String?) ?? "",
                    baseUrl: (row["baseUrl"] as String?) ?? ""
                )
            }

            // 已保存的设置（键与 ImageGenStore.load() 完全同源）
            guard let repo = environment.apiConfigs else { return }
            // 绑定：无 `feature_route.image` = 跟随聊天（resolve 会回退当前启用渠道）
            boundConfigId = (try? repo.routeConfigId(purpose: Self.imagePurpose)) ?? nil
            // 只回填「线路覆盖」；空 = 用渠道自身的模型（与占位说明一致）
            modelName = (try? repo.metaValue(forKey: Self.imagePurpose.modelKey)) ?? ""
            if let s = try? repo.metaValue(forKey: ImageGenPreferences.Key.size), !s.isEmpty {
                size = ImageGenPreferences.normalizeSize(s)
            }
            if let cRaw = try? repo.metaValue(forKey: ImageGenPreferences.Key.count),
               let n = Int(cRaw), n > 0 {
                count = ImageGenPreferences.normalizeCount(cRaw)
            }
            enabled = ImageGenPreferences.isEnabled(
                (try? repo.metaValue(forKey: ImageGenPreferences.Key.enabled)) ?? nil
            )
            didLoad = true
        } catch {
            loadError = "读取渠道失败：\(error.localizedDescription)"
        }
    }

    private func save() {
        // ⚠️ 未成功加载就保存 = 用默认值抹掉已有配置
        //（渠道解绑、模型清空、尺寸/张数回默认）。直接拦住。
        guard didLoad, loadError == nil else {
            loadError = loadError ?? "设置尚未加载完成，请稍后再试"
            return
        }
        guard let repo = environment.apiConfigs else {
            loadError = "数据库未就绪"
            return
        }
        do {
            // 1. 渠道：显式选择 = 绑定生图线路；「跟随聊天」= 清除绑定
            //    （resolve(.image) 随后回退到当前启用渠道）。
            //    ⚠️ 旧实现只在非 nil 时 bind，选回「跟随聊天」后旧绑定会一直留着。
            if let boundConfigId {
                try repo.bind(purpose: Self.imagePurpose, configId: boundConfigId)
            } else {
                try repo.unbind(purpose: Self.imagePurpose)
            }

            // 2. 模型：唯一落点是线路覆盖键（`resolve(.image)` 读的就是它）。
            //    `unbind` 会顺手清覆盖，所以必须写在绑定之后。
            //    留空 = 用渠道自身的模型。
            let model = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
            try repo.setMetaValue(model.isEmpty ? nil : model,
                                  forKey: Self.imagePurpose.modelKey)

            // 3. 开关 / 画幅：`ImageGenStore.load()` 从同名键读取。
            //    只有点了「完成」才写 `image_gen.enabled`，所以缺省仍是关闭。
            try repo.setMetaValue(enabled ? "1" : "0",
                                  forKey: ImageGenPreferences.Key.enabled)
            try repo.setMetaValue(ImageGenPreferences.normalizeSize(size),
                                  forKey: ImageGenPreferences.Key.size)
            try repo.setMetaValue(String(ImageGenPreferences.normalizeCount(String(count))),
                                  forKey: ImageGenPreferences.Key.count)

            withAnimation { savedToast = "已保存" }
            Task {
                try? await Task.sleep(for: .seconds(1.4))
                withAnimation { savedToast = nil }
            }
        } catch {
            loadError = "保存失败：\(error.localizedDescription)"
        }
    }
}
