import SwiftUI
import UniformTypeIdentifiers
import os

/// 用途线路 —— 四条线路各自选渠道与模型（P0 ②）。
///
/// ## 这一页在回答什么
/// 「对话用哪家、生图用哪家、朗读用哪家、向量检索用哪家」。
/// 在此之前只有一条「当前启用渠道」，四个用途被迫共用同一个渠道与模型 ——
/// 拿对话模型去调 `/audio/speech` 或 `/embeddings`，服务端只会报错。
///
/// ## 两条硬要求（第 202 轮的教训换来的）
/// 1. **每条线路都标出"谁在读它"**：对话由推理引擎读，其余三条由本机读。
///    不写清楚，用户会以为"配了就是本机在用"。
/// 2. **界面显示的就是实际生效的** —— 一律走 `ApiConfigRepository.resolve`，
///    界面不自己另算一套，否则必然出现「UI 说没配、引擎却照样跑」这类分歧。
struct FeatureRouteView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var configs: [ApiConfigRepository.ApiConfig] = []
    @State private var resolutions: [FeaturePurpose: FeatureRouteResolution] = [:]

    var body: some View {
        let c = YNTheme.palette(scheme)
        List {
            // 第 271 轮：Aru 的页面骨架（副标题 + 大标题）

            Section {
                ForEach(FeaturePurpose.allCases) { purpose in
                    NavigationLink {
                        PurposeRouteDetailView(purpose: purpose)
                    } label: {
                        row(purpose, colors: c)
                    }
                }
            } header: {
                Text("用途线路")
            } footer: {
                Text("每条线路各自指定渠道与模型。没绑定过的线路跟随「当前启用渠道」，行为与只有一条渠道时完全一致。")
            }

            Section {
                // 把这四条线路各自的**读方**摊开写，而不是藏在注释里 ——
                // 否则「我明明配了朗读，怎么没反应」这种问题无从自查。
                ForEach(FeaturePurpose.allCases) { purpose in
                    LabeledContent(purpose.title) {
                        Text(purpose.reader)
                            .foregroundStyle(c.textSecondary)
                    }
                    .font(.subheadline)
                }
            } header: {
                Text("谁读这条线路")
            } footer: {
                Text("「推理引擎」= Rust Agent 在建库后自己读；「本机」= iOS 的 HTTP 客户端直连。两者都读同一批配置。")
            }
        }
        .ynPage("用途线路")
        .onAppear { reload() }
    }

    // MARK: - 行

    private func row(_ purpose: FeaturePurpose, colors c: YNTheme.Palette) -> some View {
        let resolved = resolutions[purpose]
        let displayName = resolved.map { environment.displayName(forProvider: $0.provider) }
        let hasKey = resolved.map { !environment.resolvedAPIKey(configId: $0.configId).isEmpty }

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(purpose.title)
                    .foregroundStyle(c.textPrimary)
                Text(resolved?.isBound == true ? "已指定" : "跟随当前")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.quaternary,
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .foregroundStyle(resolved?.isBound == true ? c.accent : c.textTertiary)
            }
            if let resolved, let displayName {
                HStack(spacing: 6) {
                    Text(displayName)
                    if !resolved.model.isEmpty {
                        Text("· \(resolved.model)")
                    }
                    if resolved.isModelOverridden {
                        Text("（本线路模型）")
                    }
                    if hasKey == false {
                        Text("· 缺密钥").foregroundStyle(c.warning)
                    }
                }
                .font(.caption)
                .foregroundStyle(c.textSecondary)
                .lineLimit(1)
            } else {
                Text("尚未配置任何渠道")
                    .font(.caption)
                    .foregroundStyle(c.textTertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - 数据

    private func reload() {
        guard let repo = environment.apiConfigs else { return }
        configs = (try? repo.allConfigs()) ?? []
        // ⚠️ `try?` 自己就拍平成一层可选（Swift 5+），不要再写第二个 `let`。
        var map: [FeaturePurpose: FeatureRouteResolution] = [:]
        for purpose in FeaturePurpose.allCases {
            if let resolved = try? repo.resolve(purpose: purpose) {
                map[purpose] = resolved
            }
        }
        resolutions = map
    }
}

// MARK: - 单条线路

/// 一条线路的详情：选渠道 + 改模型（+ 朗读参数）。
///
/// ## 对话那条为什么选了渠道就等于切了「当前启用渠道」
/// 引擎读 `feature_route.chat`，旧版引擎读 `isEnabled = 1`。
/// 两者必须指向同一行，否则同一台机器上会出现两个"当前渠道"。
/// 所以对话线路的绑定就是 `activate` —— 界面上也照实说。
private struct PurposeRouteDetailView: View {

    let purpose: FeaturePurpose

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.colorScheme) private var scheme

    @State private var configs: [ApiConfigRepository.ApiConfig] = []
    @State private var resolved: FeatureRouteResolution?
    @State private var modelDraft = ""
    @State private var tts = TtsSettings()
    /// 七个朗读设置键**全部读通**后才置 true。读取失败时保持 false，
    /// `saveTTS` 因此跳过整包写入（BACKLOG E7 剩余）。
    @State private var ttsLoaded = false
    /// 读取失败的说明；与 `ttsLoaded == false` 一起决定界面是否显示控件。
    @State private var ttsLoadError: TtsSettingsLoadError?
    @State private var status: String?
    // 生图参数（第 295 轮 v7）：从独立的「生图设置」页搬到这里。
    //
    // 键与 `ImageGenPreferences.Key` 完全一致（`image_gen.enabled/size/count`），
    // 读取端 `ImageGenStore.load()` 读的就是它们 —— 搬家不改键，只改入口。
    @State private var imageEnabled = false
    @State private var imageSize = ImageGenPreferences.defaultSize
    @State private var imageCount = 1
    /// 试听（第 208 轮）：必须由被持有的对象拿住播放器（见 `VoicePreviewer`）。
    @StateObject private var previewer = VoicePreviewer()
    /// 音色复刻的参考音频导入（第 258 轮）。
    @State private var showVoiceSampleImporter = false
    @State private var voiceSampleError: String?

    var body: some View {
        let c = YNTheme.palette(scheme)
        List {
            Section {
                // 第一项：不绑定，跟随「当前启用渠道」
                choice(
                    title: "跟随当前启用渠道",
                    subtitle: activeSubtitle,
                    selected: resolved?.isBound != true,
                    colors: c
                ) {
                    // 已经是「跟随」时再点一次不该 unbind ——
                    // `unbind` 会顺手删掉 `<purpose>.model`，
                    // 而生图设置页把模型也存在这个键上，
                    // 重复点击会把刚配好的生图模型清空。
                    guard resolved?.isBound == true else { return }
                    apply(nil)
                }

                ForEach(configs, id: \.id) { config in
                    choice(
                        title: environment.displayName(forProvider: config.provider),
                        subtitle: subtitle(for: config),
                        selected: resolved?.isBound == true && resolved?.configId == config.id,
                        colors: c
                    ) { apply(config.id) }
                }
            } header: {
                Text("渠道")
            } footer: {
                // 第一句是这条线路的用途说明（`FeaturePurpose.detail`，与枚举同源，
                // 避免这里再抄一遍措辞导致两处不一致）。
                Text(purpose.detail + "\n" + (purpose == .chat
                     ? "对话线路与「当前启用渠道」是同一条：选定后它会成为当前渠道，聊天随即走它。"
                     : "选定后只影响「\(purpose.title)」，不会动到对话正在用的渠道。"))
            }

            Section {
                LabeledContent("模型") {
                    TextField(modelPlaceholder, text: $modelDraft)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                Button("应用模型") { applyModel() }
                    .disabled(modelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("模型")
            } footer: {
                Text(purpose == .chat
                     // 引擎从渠道行读模型，所以这条线路改的就是渠道本身。
                     ? "对话由推理引擎读渠道行里的模型，因此这里改的就是该渠道的模型（渠道页看到的是同一个值）。"
                     : "留空表示用该渠道的模型。填了就只对「\(purpose.title)」生效，不动渠道本身。")
            }

            if purpose == .image {
                imageParamsSection(colors: c)
            }

            if purpose == .tts, resolved?.isBound == true {
                if let ttsLoadError {
                    // 读不全就不展示控件：界面上的默认值会让人误以为
                    // "当前配置就是这样"，而任何编辑又不会保存。
                    ttsUnavailableSection(ttsLoadError, colors: c)
                } else if ttsLoaded {
                    ttsSection
                    autoReadSection
                }
                // 「按角色音色」有自己的存储键（`voice.voice.<角色 id>`），
                // 与七个朗读设置键无关 —— 七键读失败时它仍然可见可编辑，
                // 不能被一起锁死。它引用的全局音色在失败时未知，只影响占位文案。
                voiceProfileSection
            }

            if let status {
                Section {
                    Label(status, systemImage: "info.circle")
                        .font(.subheadline)
                        .foregroundStyle(c.textSecondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(purpose.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .onDisappear {
            // 离开这一页就停试听：声音继续响而屏幕上没有任何指示，
            // 用户只能靠"声音从哪来"猜。
            previewer.reset()
            applyModel(silentlyWhenUnchanged: true)
        }
        .onChange(of: tts) { _, value in saveTTS(value) }
        // 参考音频导入（第 258 轮）。
        //
        // 用系统 `fileImporter` 而不是 PhotosPicker：参考音频是**声音**，
        // 常在「文件」里（用户从录音 App / 电脑拷进来），相册还得多一步导视频。
        .fileImporter(
            isPresented: $showVoiceSampleImporter,
            allowedContentTypes: [.audio],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                importVoiceSample(from: url)
            case .failure(let error):
                voiceSampleError = error.localizedDescription
            }
        }
    }

    /// 读取 + 校验 + 落盘 + 写回设置。
    ///
    /// 校验在**落盘之前**：不合法的文件不该先存进磁盘再报错 ——
    /// 那样用户会看到"导入失败"但磁盘上留了个垃圾文件，
    /// 而 `app_meta` 里的文件名已是新的。
    private func importVoiceSample(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let mime = try TtsClient.validateVoiceSample(data)
            let name = try TtsVoiceSampleStore.save(data, mime: mime)
            tts.voiceCloneSampleFileName = name
            voiceSampleError = nil
            status = "已导入参考音频（\(mime == "audio/wav" ? "WAV" : "MP3")）。"
        } catch let error as TtsClient.TtsError {
            voiceSampleError = error.message
        } catch {
            voiceSampleError = error.localizedDescription
        }
    }

    // MARK: - 朗读参数

    /// 读取失败时的替代内容：只给说明，不给控件。
    ///
    /// 控件不显示是因为 `tts` 此时还是默认值 —— 展示出来等于撒谎；
    /// 写入则由 `saveTTS` 的 `ttsLoaded` 守卫统一跳过。
    private func ttsUnavailableSection(_ error: TtsSettingsLoadError,
                                       colors c: YNTheme.Palette) -> some View {
        Section {
            Label(error.message, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(c.warning)
        } header: {
            Text("朗读参数")
        } footer: {
            Text("朗读设置必须七项全部读出后才能保存。本次已跳过所有写入，原有配置保持原样；返回上一页再进来会重试读取。")
        }
    }

    @ViewBuilder
    private var ttsSection: some View {
        // ⚠️ `body` 里的 `c` 在这些 `some View` 计算属性里**不在作用域**，
        // 每个都要自己取一份（与 DiagnosticsView 的分节写法一致）。
        let c = YNTheme.palette(scheme)
        Section {
            LabeledContent("音色") {
                TextField(tts.proto == .mimo ? "mimo_default" : "alloy", text: $tts.voice)
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }

            Picker("接口协议", selection: $tts.proto) {
                ForEach(TtsClient.SpeechProtocol.allCases) { item in
                    Text(item.title).tag(item)
                }
            }

            Picker("音频格式", selection: $tts.format) {
                ForEach(TtsClient.Format.allCases) { item in
                    Text(item.title).tag(item)
                }
            }

            // ── 音色设计 / 音色复刻（第 258 轮，B6）───────────────
            //
            // 只在 MiMo 协议 + 对应模型时出现：别的组合下这两个字段没有意义，
            // 显示出来只会让用户以为"填了就会生效"。
            if isMimoProtocol, ttsModelKind == TtsClient.mimoModelVoiceDesign {
                LabeledContent("音色描述") {
                    TextField(
                        "例如：年轻女声，温和偏轻，语速稍慢",
                        text: $tts.voiceDesign,
                        axis: .vertical
                    )
                    .lineLimit(2...4)
                    .multilineTextAlignment(.trailing)
                }
            }

            if isMimoProtocol, ttsModelKind == TtsClient.mimoModelVoiceClone {
                Button {
                    showVoiceSampleImporter = true
                } label: {
                    HStack {
                        Label("参考音频", systemImage: "waveform.badge.plus")
                        Spacer()
                        Text(TtsVoiceSampleStore.displayName(
                            fileName: tts.voiceCloneSampleFileName
                        ) ?? "未导入")
                            .foregroundStyle(c.textSecondary)
                    }
                }
                if let voiceSampleError {
                    Text(voiceSampleError)
                        .font(.caption)
                        .foregroundStyle(c.warning)
                } else if !tts.voiceCloneSampleFileName.isEmpty {
                    Button("移除参考音频", role: .destructive) {
                        TtsVoiceSampleStore.remove(fileName: tts.voiceCloneSampleFileName)
                        tts.voiceCloneSampleFileName = ""
                        status = "已移除参考音频。"
                    }
                }
            }

            Toggle("跳过括号内容", isOn: $tts.skipParentheses)

            // 试听（第 208 轮）：改完音色/协议/格式**当场听**。
            // 没有它就只能回聊天页长按一条回复去试，改一次音色要跑一趟。
            Button {
                previewVoice(voice: tts.voice)
            } label: {
                Label(previewer.state.isBusy ? "停止试听" : "试听这一条", systemImage: "play.circle")
            }
            if let title = previewer.state.title {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(previewer.state.isFailed ? c.warning : c.textSecondary)
            }
        } header: {
            Text("朗读参数")
        } footer: {
            Text("""
            自动：渠道是小米 MiMo 时走对话式语音接口（/chat/completions），其余走 OpenAI 兼容的 /audio/speech。
            音色留空则用默认（OpenAI alloy / MiMo mimo_default）；MiMo 可选 冰糖、茉莉、苏打、白桦、Mia、Chloe、Milo、Dean。
            只列 mp3 与 wav —— iOS 用系统播放器朗读，裸 PCM 播不了。
            跳过括号内容 = Android 的同名开关，关闭时括号里的动作描写也会被念出来。

            MiMo 三个模型的分工（在「模型」里填）：
            · mimo-v2.5-tts —— 预置音色，用上面的「音色」；
            · mimo-v2.5-tts-voicedesign —— 用文字描述设计音色，填「音色描述」；
            · mimo-v2.5-tts-voiceclone —— 用一段 MP3/WAV 复刻声音，导入「参考音频」。
            """)
        }
    }

    /// 当前协议是否会走 MiMo 的对话式语音接口。
    private var isMimoProtocol: Bool {
        TtsClient.resolveProtocol(tts.proto, provider: resolved?.provider ?? "") == .mimo
    }

    /// 当前生效的 MiMo 模型（未填/未知值按普通 TTS 处理，与 `normalizeMimoModel` 一致）。
    private var ttsModelKind: String {
        let raw = resolved?.model.trimmingCharacters(in: .whitespaces) ?? ""
        guard !raw.isEmpty else { return TtsClient.mimoModelTTS }
        return TtsClient.normalizeMimoModel(raw)
    }

    // MARK: - 自动朗读（第 208 轮）

    /// **自动朗读新回复**是全局开关（不是按角色），因为它回答的是
    /// "这台设备要不要出声"，而音色回答的是"这个角色什么声音"。
    @ViewBuilder
    private var autoReadSection: some View {
        Section {
            Toggle("自动朗读新回复", isOn: $tts.autoRead)
        } header: {
            Text("自动朗读")
        } footer: {
            Text("""
            默认关 —— 默认开等于"刚装上就突然出声"。
            它用播放类别（`.playback`），**不受静音开关影响**：尊重静音会变成
            "看起来在念、其实没声音"，那比出声更让人困惑。不想听就关掉这个开关。
            只念**助手的新文本回复**：表情、图片、历史消息都不会被念。
            """)
        }
    }

    // MARK: - 按角色音色（第 208 轮）

    /// 每个角色一套音色（留空 = 用上面的全局音色）。
    ///
    /// ## 为什么放在这里而不是角色编辑页
    /// 音色是"这条语音线路怎么念"，与线路设置强相关；
    /// 而且用户配音色时正看着这条线路的模型/协议，不该被拆到两个页面。
    @ViewBuilder
    private var voiceProfileSection: some View {
        let c = YNTheme.palette(scheme)
        // ⚠️ 取列表放在**普通计算属性**里（`companionList`），不在这里 `if let`：
        // ViewBuilder 里的 `if` 会被当成"产出某个 View"，只做赋值会报
        // `type '()' cannot conform to 'View'`。
        let companions = companionList
        Section {
            if companions.isEmpty {
                Text("还没有角色。")
                    .font(.subheadline)
                    .foregroundStyle(c.textTertiary)
            } else {
                ForEach(companions, id: \.id) { companion in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(companion.name)
                                .font(.subheadline)
                            Spacer()
                            TextField(tts.voice.isEmpty ? "用全局音色" : "用全局（\(tts.voice)）",
                                      text: bindingForVoice(companion.id))
                                .multilineTextAlignment(.trailing)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .font(.subheadline)
                        }
                        Button {
                            previewVoice(voice: VoiceProfileStore.effectiveVoice(
                                companionId: companion.id,
                                global: tts.voice,
                                repository: environment.apiConfigs))
                        } label: {
                            Label("试听这个角色", systemImage: "play.circle")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(c.accent)
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text("按角色音色")
        } footer: {
            Text("""
            留空 = 用上面的全局音色。填了则**该角色优先**（这条语音线路不变，只换声音）。
            存 `app_meta`（`voice.voice.<角色 id>`），不新增表。
            试听按**这个角色最终会用的音色**发一次请求 —— 听到什么，聊天里就是什么。
            """)
        }
        .onAppear { resetPreviewer() }
    }

    /// 角色列表（供「按角色音色」一节）。
    ///
    /// 放在普通计算属性里而不是 ViewBuilder 内联：
    /// ① ViewBuilder 里的 `if` 只做赋值会报 `type '()' cannot conform to 'View'`；
    /// ② `(try? x?.f()) ?? []` 这种「可选链 + 自动闭包」的组合在 macOS 的 Swift 上
    ///    会撞编译器崩溃（`failed to produce diagnostic for expression`）——
    ///    本地 WSL 的 Swift 6.4 能过而 CI 不能。拆开后两边都过。
    private var companionList: [CompanionRepository.Companion] {
        guard let repo = environment.companions else { return [] }
        return (try? repo.fetchAll()) ?? []
    }

    /// 某个角色的音色覆盖绑定（空串 = 清除覆盖）。
    private func bindingForVoice(_ companionId: Int64) -> Binding<String> {
        Binding(
            get: { VoiceProfileStore.voiceOverride(companionId: companionId,
                                              repository: environment.apiConfigs) ?? "" },
            set: { newValue in
                try? VoiceProfileStore.setVoiceOverride(newValue, companionId: companionId,
                                                   repository: environment.apiConfigs)
            }
        )
    }

    /// 试听当前设置（先停掉上一次；缺 Key 等前置条件直接给出可读原因）。
    private func previewVoice(voice: String) {
        // 七项朗读设置没读出来时 `tts` 还是默认值：拿它试听会得到与实际配置
        // 不符的声音，也掩盖了"读取失败"这件事。按角色音色一节仍可编辑，
        // 但试听要等设置读成功（返回上一页再进来会重试）。
        if purpose == .tts, !ttsLoaded {
            status = ttsLoadError?.message ?? "朗读设置尚未读取成功，暂不能试听。"
            return
        }
        guard let repo = environment.apiConfigs else { return }
        if previewer.state.isBusy {
            previewer.stop()
            return
        }
        guard let route = resolved else { return }
        let apiKey = environment.resolvedAPIKey(configId: route.configId)
        guard !apiKey.isEmpty else {
            status = "「\(environment.displayName(forProvider: route.provider))」缺少 API Key"
            return
        }
        previewer.preview(baseUrl: route.baseUrl,
                          apiKey: apiKey,
                          model: route.model,
                          provider: route.provider,
                          settings: tts,
                          voice: voice)
    }

    private func resetPreviewer() {
        previewer.reset()
    }

    // MARK: - 组件

    private func choice(
        title: String,
        subtitle: String?,
        selected: Bool,
        colors c: YNTheme.Palette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: YNTheme.Space.md) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? c.accent : c.textTertiary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(c.textPrimary)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(c.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - 生图参数（第 295 轮 v7：从独立的「生图设置」页搬来）

    /// 画幅 / 张数 / 自动配图开关。
    ///
    /// ## 为什么搬到这里
    ///
    /// v6 有一个独立的「生图设置」页，而它做的第一件事就是
    /// **选渠道 + 选模型** —— 那正是「用途线路 → 生图」这一页已经在做的事。
    /// 两页各写一遍同一套键（`feature_route.image`、`feature_route.image.model`），
    /// 于是「生图设置页显示已保存、生图却完全用不了」这类问题
    /// 从结构上就注定会发生。
    ///
    /// 现在线路页管**用哪家画**，这里管**画多大** —— 两件事在同一页，
    /// 用户不用在两个页面之间来回。
    ///
    /// **键一个都没改**：`image_gen.enabled/size/count`，
    /// 读取端 `ImageGenStore.load()` 读的就是它们。
    private func imageParamsSection(colors c: YNTheme.Palette) -> some View {
        Section {
            Picker("尺寸", selection: $imageSize) {
                ForEach(ImageGenPreferences.sizeOptions, id: \.self) { option in
                    Text(option).tag(option)
                }
            }
            .pickerStyle(.menu)
            .onChange(of: imageSize) { _, _ in saveImageParams() }

            Stepper(value: $imageCount, in: 1...ImageGenClient.maxImagesPerRequest) {
                HStack {
                    Text("张数")
                    Spacer()
                    Text("\(imageCount)")
                        .foregroundStyle(c.textSecondary)
                        .monospacedDigit()
                }
            }
            .onChange(of: imageCount) { _, _ in saveImageParams() }

            Toggle("自动生图", isOn: $imageEnabled)
                .onChange(of: imageEnabled) { _, _ in saveImageParams() }
        } header: {
            Text("画多大")
        } footer: {
            Text("「自动生图」只控制**回合末自动触发**；手动「画一张」不受它影响。下一轮生效。")
        }
    }

    /// 写生图参数。改一个键写一次 —— 这三个键互不依赖，没有整包保存的必要。
    private func saveImageParams() {
        guard let repo = environment.apiConfigs else { return }
        try? repo.setMetaValue(imageEnabled ? "1" : "0",
                              forKey: ImageGenPreferences.Key.enabled)
        try? repo.setMetaValue(ImageGenPreferences.normalizeSize(imageSize),
                              forKey: ImageGenPreferences.Key.size)
        try? repo.setMetaValue(String(ImageGenPreferences.normalizeCount(String(imageCount))),
                              forKey: ImageGenPreferences.Key.count)
    }

    private var activeSubtitle: String? {
        // `try?` + 可选链已经拍平成一层可选，只解一次（Swift 5+）。
        guard let active = try? environment.apiConfigs?.activeConfig() else { return nil }
        let name = environment.displayName(forProvider: active.provider)
        return active.model.isEmpty ? name : "\(name) · \(active.model)"
    }

    private func subtitle(for config: ApiConfigRepository.ApiConfig) -> String {
        var parts: [String] = []
        if !config.model.isEmpty { parts.append(config.model) }
        if config.name != config.provider, !config.name.isEmpty { parts.append("名称：\(config.name)") }
        if environment.resolvedAPIKey(configId: config.id).isEmpty { parts.append("缺密钥") }
        return parts.joined(separator: " · ")
    }

    private var modelPlaceholder: String {
        guard let resolved else { return "模型名" }
        if resolved.purpose == .embedding, resolved.model.isEmpty {
            return EmbeddingClient.recommendedModel(provider: resolved.provider)
        }
        return resolved.model.isEmpty ? "模型名" : resolved.model
    }

    // MARK: - 数据读写

    private func reload() {
        guard let repo = environment.apiConfigs else { return }
        configs = (try? repo.allConfigs()) ?? []
        resolved = (try? repo.resolve(purpose: purpose)) ?? nil
        modelDraft = resolved?.isModelOverridden == true ? (resolved?.model ?? "") : ""
        // 生图参数：键与 `ImageGenPreferences.Key` 一致，`ImageGenStore.load()` 读的就是它们。
        if purpose == .image {
            imageEnabled = ImageGenPreferences.isEnabled(
                (try? repo.metaValue(forKey: ImageGenPreferences.Key.enabled)) ?? nil)
            imageSize = ImageGenPreferences.normalizeSize(
                (try? repo.metaValue(forKey: ImageGenPreferences.Key.size)) ?? nil)
            imageCount = ImageGenPreferences.normalizeCount(
                (try? repo.metaValue(forKey: ImageGenPreferences.Key.count)) ?? nil)
        }
        if purpose == .tts, !ttsLoaded {
            switch TtsSettingsStrictLoader.load(from: repo) {
            case .success(let loaded):
                // 先置 loaded 再赋值：赋值会触发 onChange → saveTTS，
                // 此刻守卫就应处于放行状态（与旧实现的可见行为一致）。
                ttsLoaded = true
                ttsLoadError = nil
                tts = loaded
            case .failure(let error):
                // 保持 ttsLoaded == false：saveTTS 跳过任何写入。
                // 不把半份默认值赋给 tts —— 那正是 E7 要防的。
                ttsLoadError = error
            }
        }
    }

    private func apply(_ configId: Int64?) {
        guard let repo = environment.apiConfigs else { return }
        do {
            if let configId {
                try repo.bind(purpose: purpose, configId: configId)
                status = purpose == .chat ? "已切换当前渠道。" : "已指定「\(purpose.title)」使用的渠道。"
            } else {
                try repo.unbind(purpose: purpose)
                status = "已改为跟随「当前启用渠道」。"
            }
            environment.syncRuntimeConfig()
        } catch {
            status = "保存失败，请重试。"
        }
        reload()
    }

    /// 把模型写到它该去的地方。
    ///
    /// - 对话：引擎从**渠道行**读模型 → 写行（`updateModel`）。
    /// - 其余三条：本机读 → 写线路覆盖键；留空即清除覆盖。
    private func applyModel(silentlyWhenUnchanged: Bool = false) {
        guard let repo = environment.apiConfigs, let resolved else { return }
        let draft = modelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if purpose == .chat {
                guard draft != resolved.model else { return }
                guard !draft.isEmpty else {
                    if !silentlyWhenUnchanged { status = "对话渠道的模型不能留空。" }
                    return
                }
                _ = try repo.updateModel(id: resolved.configId, model: draft)
                if !silentlyWhenUnchanged { status = "已更新渠道模型。" }
            } else {
                let currentOverride = resolved.isModelOverridden ? resolved.model : ""
                guard draft != currentOverride else { return }
                try repo.setMetaValue(draft, forKey: purpose.modelKey)
                if !silentlyWhenUnchanged {
                    status = draft.isEmpty ? "已改为使用渠道自身的模型。" : "已设为「\(purpose.title)」专用模型。"
                }
            }
        } catch {
            if !silentlyWhenUnchanged { status = "保存失败，请重试。" }
        }
        reload()
    }

    private func saveTTS(_ value: TtsSettings) {
        // ttsLoaded 只在**七键全部读通**后为 true；读取失败时这里是唯一闸门，
        // 防止首次编辑把没读出来的键整包写成默认值（BACKLOG E7 剩余）。
        guard purpose == .tts, ttsLoaded, ttsLoadError == nil,
              let repo = environment.apiConfigs else { return }
        try? value.save(to: repo)
    }
}

// MARK: - 朗读设置的严格读取（BACKLOG E7 剩余）

/// `TtsSettings` 七键的**全有或全无**读取。
///
/// `TtsSettings.load` 对每个键单独 `try?`：某个键读库失败时静默用默认值，
/// 而界面 `onChange(of: tts)` 会把整包 7 个键写回去 —— 一次编辑就把
/// 没读出来的真实配置覆盖成默认。这里要求 7 个键**全部读通**才返回成功：
///
/// - 键不存在 → 默认值（没配过，正常情况）；
/// - 读库抛错 → 失败；
/// - 协议 / 格式的枚举值无法解析 → 失败。
///
/// 布尔键沿用 `TtsSettings.load` 的语义（值 == "1" 为真，其余为假）——
/// 这只是解释方式，不是解析失败，不为它引入与正常保存路径不同的行为。
enum TtsSettingsStrictLoader {

    /// 读库失败的具体原因（SQL 错误等）只进日志，不上界面。
    private static let log = Logger(subsystem: "com.yunian.ai", category: "tts")

    static func load(from repo: ApiConfigRepository) -> Result<TtsSettings, TtsSettingsLoadError> {
        do {
            var settings = TtsSettings()
            if let voice = try repo.metaValue(forKey: TtsSettings.voiceKey) {
                settings.voice = voice
            }
            if let raw = try repo.metaValue(forKey: TtsSettings.protocolKey) {
                guard let proto = TtsClient.SpeechProtocol(rawValue: raw) else {
                    return .failure(.invalidValue(key: TtsSettings.protocolKey, value: raw))
                }
                settings.proto = proto
            }
            if let raw = try repo.metaValue(forKey: TtsSettings.formatKey) {
                guard let format = TtsClient.Format(rawValue: raw) else {
                    return .failure(.invalidValue(key: TtsSettings.formatKey, value: raw))
                }
                settings.format = format
            }
            settings.skipParentheses =
                (try repo.metaValue(forKey: TtsSettings.skipParenthesesKey)) == "1"
            settings.autoRead =
                (try repo.metaValue(forKey: TtsSettings.autoReadKey)) == "1"
            if let value = try repo.metaValue(forKey: TtsSettings.voiceDesignKey) {
                settings.voiceDesign = value
            }
            if let value = try repo.metaValue(forKey: TtsSettings.voiceCloneSampleKey) {
                settings.voiceCloneSampleFileName = value
            }
            return .success(settings)
        } catch {
            // 数据库原文只进日志：界面上它既不可读，也属于内部实现细节。
            log.error("朗读设置读取失败：\(error.localizedDescription, privacy: .public)")
            return .failure(.unreadable(error.localizedDescription))
        }
    }
}

/// 朗读设置读取失败的原因（只用于界面说明与测试断言）。
enum TtsSettingsLoadError: Error, Equatable {
    /// 读库本身失败（例如 `app_meta` 不可读）。
    case unreadable(String)
    /// 键存在但值无法解析成期望的类型。
    case invalidValue(key: String, value: String)

    /// 面向用户的一句话。
    ///
    /// ⚠️ **不带数据库原文 / 原始值**：`unreadable` 的 detail 里可能有 SQL 错误
    /// 与内部路径，`invalidValue` 的 value 是库里的脏数据 —— 对用户没有意义，
    /// 也不该出现在界面上。原文只由 `TtsSettingsStrictLoader` 写进日志。
    var message: String {
        switch self {
        case .unreadable:
            return "朗读设置读取失败，已跳过保存，原配置未改动"
        case .invalidValue(let key, _):
            return "朗读设置项「\(Self.label(for: key))」无法识别，已跳过保存，原配置未改动"
        }
    }

    /// 写日志用的描述（含数据库原文），**不要**展示到界面。
    var logDescription: String {
        switch self {
        case .unreadable(let detail):
            return "读库失败：\(detail)"
        case .invalidValue(let key, let value):
            return "键 \(key) 的值「\(value)」无法识别"
        }
    }

    /// 键 → 界面里的中文名。
    static func label(for key: String) -> String {
        switch key {
        case TtsSettings.voiceKey: return "音色"
        case TtsSettings.protocolKey: return "接口协议"
        case TtsSettings.formatKey: return "音频格式"
        case TtsSettings.skipParenthesesKey: return "跳过括号内容"
        case TtsSettings.autoReadKey: return "自动朗读新回复"
        case TtsSettings.voiceDesignKey: return "音色描述"
        case TtsSettings.voiceCloneSampleKey: return "参考音频"
        default: return key
        }
    }
}
