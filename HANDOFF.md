# 予念 iOS · 当前进度与接手说明

> **这份文档是给「对话记录丢失后接手的 AI」看的。**
> 最后更新：2026-12-23
> 如果你是新接手的助手，**先读这一份**，再按「快速验证」跑一遍确认基线。

---

## 0. 三十秒了解现状

**予念**是一个 iOS 伴侣聊天 App（SwiftUI + 共用 Rust 引擎）。
已经能编译、能跑、能装模拟器。功能基本齐全，剩下几项有硬阻塞。
最新正式发布是 **Beta 8（1.0.0 (8)）**，标签 `v1.0.0-ios-beta.8`（MCP OAuth 收尾 + 通话体验 + 对话回顾增强）。

| 项 | 状态 |
|---|---|
| 仓库 | `github.com/YueYingQingMeng/YuNian-iOS`，main 分支 |
| 最新提交 | 见 `git log -1`（第 295 轮：v7 UI/UX 完整重构 —— 松石青识别色、消息/通讯录/我 三标签、单聊与群聊合并、聊天组件统一） |
| 构建 | ✅ 模拟器 + 真机（无签名）都通过 |
| Rust 测试 | 216 项全过 |
| iOS 测试 | **962 项全过**（76 个测试文件） |
| 本地关卡 | 35 项全过 |
| CI | 4 个 job（`4b0a678` 全绿）。⚠️ 2026-12-22 晚 macos-26 runner 紧张时，排队满 15 分钟会被 GitHub 取消 —— 遇到 `cancelled` 且没有 runner 名，直接 `gh run rerun <id> --failed` 重跑即可 |

**不要做的事**：
- 不要再用 xtool / WSL（已迁到原生 Mac + Xcode）
- 不要改 `core/`、`feature/`（Android 侧，只读）
- 不要改 DB schema（与 Android Room 共用）
- 不要给 `PromptOrchestratorOptions` 加字段（UniFFI Record，ABI break）
- 不要在 CI 命令行传 `PRODUCT_BUNDLE_IDENTIFIER=`（见 §7 构建）

---

## 1. 快速验证（5 分钟）

```bash
cd /Users/coldbreeze/Desktop/YuNian-iOS

# 1) 关卡（最快，先跑这个）
python3 ios/Tools/run_all_gates.py          # 期望：35 项 0 失败

# 2) Rust
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:$PATH"
cd agent-native && cargo test --quiet       # 期望：216 passed
cd ..
export PATH="$HOME/.cargo/bin:$PATH"

# 3) 构建 + 测试
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cd ios && xcodegen generate
xcodebuild test -project YuNian.xcodeproj -scheme YuNian \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  CODE_SIGNING_ALLOWED=NO                   # 期望：962 passed
```

### 环境注意

- `xcode-select` 指向 CommandLineTools，**必须用 `DEVELOPER_DIR` 绕开**
- Xcode 27 默认不带模拟器 runtime，需 `xcodebuild -downloadPlatform iOS`（8.3GB）
- 模拟器 GUI 是 `DeviceHub.app`（不是 Simulator.app）：
  `/Applications/Xcode.app/Contents/Applications/DeviceHub.app`
- 模拟器 UDID（iPhone 18 Pro）：`9C26A41F-C6BB-4E3B-8341-4732157EBD31`
- idb 点击/滑动/输入失效时：
  `defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool true` 后重启模拟器
- idb 启动：`idb_companion --udid <UDID> &`，然后 `idb connect localhost 10882`
- 主页面 tab 坐标（402pt 宽）：「消息」x≈111 ·「通讯录」x≈201 ·「我」x≈292
- **滚动起点别用 y>700**，会触发回主屏手势
- 改了 Rust 必须跑 `./scripts/build_agent_ios.sh` 重建框架
- 模拟器 App 重装后容器 UUID 会变；查数据库路径：
  `find ~/Library/Developer/CoreSimulator/Devices/$UDID/data/Containers/Data/Application -name 'yunian_database' -not -path '*/tmp/*'`
- **App 在跑时 WAL 可能读不到最新写入**（外部 `sqlite3` 查询前先 `simctl terminate`）

---

## 2. 12-04 之后做了什么（时间顺序）

| 提交 | 内容 |
|---|---|
| `0503b7f` | `ARU-ALIGNMENT.md`：以 Aru 为基准的功能与交互盘点矩阵 |
| `3a56fef` | **B5 群聊**：多位角色依次回应，彼此能看见（iOS 侧编排轮转，不改引擎） |
| `6723d3b` | `ENGINE-ANALYSIS.md`：硬阻塞项若要动引擎的分析报告 |
| `6eeca78` | 使用指南补上群聊 / 语音 / 自动化三项，并支持搜索 |
| `d010078` | 语音链路：按住说话 → 整段回复 → 朗读 |
| `48cb0d1` | **B11 自动化**：角色每天定时主动留言（打开 App 时补发，诚实标注） |
| `3f5d3c1` `8cb0ee9` `b67727d` `810115a` | 群聊补全：成员增删 / 改群名、名册下发引擎、`group_id` 归 GROUP 记忆、群内表情与图片 |
| `2277f17` `03b4bea` | D9 二级页滚动后导航栏补页名锚点（`YNNavAnchor`） |
| `e600379` | D10/D11 搜索三处硬伤 + 群聊命中归属 |
| `1d02944` | 自动化补发标注改用注入日历（修 CI 时区偏 8 小时假红） |
| `1bd7bda` | **Beta 4（1.0.0 (4)）** |
| `3d33ffa` | 收尾 Issue #1：结束原因补中文映射、Anthropic 留空不再回落 800 |
| `68bc1c5` | **Beta 5（1.0.0 (5)）** + CI 增量构建缓存 |
| `8470ccb` | 全量排查出的 8 个功能缺陷（群聊上下文 / 主动留言 / 更新检查 / 搜索等） |
| 第 295 轮 | **v7 UI/UX 完整重构**（P0 证据 → P1 主题层 → P2 导航与信息架构 → P3 聊天统一 → P4 二级页外壳 → P5 无障碍 → P6 收口）：松石青识别色（每值实算）、删冷紫画布 / 自绘页头 / 自绘抽屉 / 浮层 toast / 外观开关 / 第二强调色、`消息·通讯录·我` 三标签、单聊与群聊合并成一张消息表、聊天气泡与输入栏共用组件、群聊补「重新生成」/ 单聊补「语音消息」、CI 第二遍改真编译期开关（原环境变量没人读，是空跑）。**验证**：iOS 962 项 / Rust 216 项 / 35 项关卡全绿 |
| `9aeaa8a` | **全量 UI/UX 重写 v6「墨与紫」**（已被 v7 取代） |
| `9a09692` | **Issue #2**：Live Activity 扩展 Bundle ID 被 CI 全局覆盖，侧载失败（改为由 `YUNIAN_BUNDLE_ID` 派生 + 组装断言） |
| `615924b` | **Beta 6（1.0.0 (6)）** + 我 → 关于 → 意见反馈 |
| `eba63b8` | FEATURES 状态核对（群聊 / 快捷指令 / 主动留言 / 删除会话）；NEXT-AGENT.md 收敛为 Aru 参考索引 |
| `9410fb5` | **B10 MCP 设置**（第 289 轮：Streamable HTTP 客户端 + `mcp__<服务>__<工具>` 桥接 + 「我 → AI 能力 → MCP 服务」）与 **B4 语音通话**（第 290 轮：全屏通话页，流式按句朗读 + 打断） |
| 本轮（第 293 轮） | MCP OAuth 收尾（手填授权/令牌端点、客户端凭据模式、手动刷新令牌与有效期显示）；对话回顾增强（按日分组、搜索、跳转原消息）；**Beta 8（1.0.0 (8)）** |
| 第 292 轮 | MCP 第三期（工具写入确认 / 预注册 OAuth 客户端 + scope / 刷新工具清单）；通话体验（计时 / 静音 / 扬声器-听筒 / 打断提示）；角色页新增技能、对话回顾（含持久化 v2 账本回读修复）；`e9aef3c` 自查加固 |
| 自查修复 | 旧版 SSE 握手失败关闭长连接；旧版 SSE 工具调用失败不盲目重试（防副作用重复）；打断窗口期丢弃迟到回复；OAuth 补 RFC 8707 `resource` 与 `scopes_supported` |
| `7a8fe9e` | **MCP 第二期**（第 291 轮：旧版 HTTP+SSE / OAuth 2.1 + PKCE / JSON 导入与格式适配层）与 **语音通话进阶**（持续对话 / 全双工打断 / 回声消除 / 后台音频 / 系统中断）；**Beta 7（1.0.0 (7)）** |
| 第 294 轮 | 群聊 ABC：写入确认卡（保留成员 `ChatSession` + 剩余队列，批准/拒绝后重跑并继续该轮，离页 fail-closed）；群内语音消息（复用 `VoiceRecorder` / `VoiceRecordBar` / `GroupAudioBubble` + `VoiceMessagePlayer` 字符串键）；群聊多选删除（库行 + 同回合 REASONING + 附件 + FTS）；MCP 单个工具启用/禁用（`app_meta.mcp.disabled_tools.<serverId>`，装配前过滤并注销 handler，列表徽标显示启用/总数） |

### 其他大块功能（12-04 之前已做，接手时不要重复做）

- **Prompt 缓存策略**（Anthropic `cache_control`）、**语义索引构建**（`MemoryIndexService`，float32 little-endian 金标测试）
- **Aru 备份导入**（B20）：`.polarisarchive` 自研 ZIP 读取 + 只读 SQLite + 单事务落库
- **从别的 App 导入聊天记录**（B19）：ChatGPT / Claude `conversations.json` + Markdown
- **上下文账本**（B15）、**快捷指令**（C3）、**锁屏 Face ID**（C4）、**Live Activity**（C1）

---

## 3. UI 现状

### 现行 = v7「系统原生 · 一条松石青识别线」（已在 SwiftUI 落地，第 295 轮）

**骨架 100% 交给系统；自有面只剩三样：一条 accent 色族 / 聊天气泡 / 设置行图标块。**

v6 的「冷紫 + 画布 + 自绘页头 + 自绘抽屉 + 浮层 toast + App 内外观开关」整套自绘系统已删。
每条删除都对着 Apple 原文（逐条引文见 `ios/_apple-docs/hig-2026-12-25.md`）：

| 删掉的 | 依据 |
|---|---|
| `YNCanvas` 冷紫画布（24 处） | HIG dark-mode Q1「Prefer the system background colors.」 |
| `YNPageHeader` 自绘页头 + 导航锚点（30 处） | HIG toolbars Q1「Use a large title to help people stay oriented」 |
| `CorridorDrawer` 自绘抽屉 | HIG sidebars Q1「Consider using a tab bar first.」 |
| `YNToast` 浮层提示 | HIG accessibility Q1「Minimize use of time-boxed interface elements.」 |
| 首屏错峰入场动画 | HIG motion Q1「avoid adding motion to UI interactions that occur frequently」 |
| App 内「外观与字号」页 | HIG dark-mode Q2「Avoid offering an app-specific appearance setting.」 |
| 第二个强调色 `warm` | HIG branding Q1「Apply your app's accent color judiciously.」 |

**颜色**：唯一自定义色是松石青（色相 175°）。每个值都按 WCAG 公式实算，
实测表在 `ios/DESIGN.md` §1.3 —— **不写「约」「达标」**：

| token | 浅 | 深 | 高对比浅 | 高对比深 |
|---|---|---|---|---|
| `accent`（文字/符号/选中） | `#0B534D` | `#4FD1C5` | `#05413C` | `#99F6E4` |
| `accentFill`（唯一配白字的底） | `#0B534D` | `#0D6059` | `#05413C` | `#0D6059` |

`accent` 与 `accentFill` **必须分开**：深色下 `accent` 是亮青（当文字用），
亮青压白字只有 1.87:1 —— 读不了；填充态必须是深青，白字才有 ≥ 4.5:1。

**组件只有一份实现**：

- `ios/YuNian/Theme/YNTheme.swift` —— 色板与 token
- `ios/YuNian/Theme/YNPrimitives.swift` —— `YNRow` / `YNIconTile` / `YNBadge` /
  `YNUnreadDot` / `YNOptionRow` / `YNSettingsRow` / `YNAvatarRow`
- `ios/YuNian/Theme/YNPage.swift` —— `ynPage(_:)` / `YNNoticeSection` / `YNInlineNotice` /
  `YNReasoningBlock` / `YNChatSkeleton`
- `ios/YuNian/Theme/CompanionAvatar.swift` —— 唯一头像实现
- `ios/YuNian/Views/Chat/` —— `ChatBubbleStyle` / `ChatSelectionBar` / `ChatConfirmationCard`
  （单聊与群聊共用）

**导航**：`消息 / 通讯录 / 我` 三个标签。消息列表把**单聊与群聊合并成一张表**
（分段筛选 全部/单聊/群聊），群聊不再藏在抽屉里。

**用户已明确：照搬 Aru 的信息层级，不照搬它的配色。**
Aru 研究材料在 `/Users/coldbreeze/Dev/Aru-study/`（2.6GB）。
**合规边界**：不抄 Aru 的配色 / 资源 / 9,507 条文案；不把文档与 IPA 提交进仓库。

历史原型（Open Design `yunian-native-ui` / `yunian-new-ui`）只作参考，**不再是待办**。

### v7 还没做完的

- **App 图标**：现有 `icon_1024.png` 是**预切了圆角**的（角落是深色底），
  HIG 要求交付未遮罩方形 + 由系统遮罩；图内还有「予念」二字
  （HIG `app-icons` 说「Include text only when it's essential」—— 是限制不是绝对禁止）。
  **美术稿由用户出**，工程侧只做机械合规（全出血方形）。
- **设计实验室**里的旧配色未跟 v7 同步（独立 target，不影响生产）。

### 设计实验室

`ios/YuNianDesignLab/` 是独立 target（Bundle ID `com.bb0813.yunian.designlab`），不影响生产代码。
启动：`xcrun simctl launch "iPhone 18 Pro" com.bb0813.yunian.designlab`

---

## 4. 剩余未完成项

| 项 | 状态 / 阻塞原因 | 能不能解 |
|---|---|---|
| **B4 语音通话** | ✅ 已完成（第 290–292 轮）：`⋯ → 语音通话`；按键说话 + 流式按句朗读 + **持续对话 / 全双工打断 / 回声消除（.voiceChat + setVoiceProcessingEnabled）/ 后台音频 / 系统中断处理 / 计时 / 静音 / 扬声器-听筒切换 / 打断提示**。待真机听感与 AEC 实测 | 真机复核 |
| **B10 MCP 设置** | ✅ 已完成（第 289–292 轮）：Streamable HTTP + **旧版 HTTP+SSE**、**OAuth 2.1（DCR + PKCE + 刷新 + 预注册 client_id / scope 手填）**、**JSON 导入与适配层**、**非只读工具写入前确认（annotations）**、刷新工具清单、令牌/授权进钥匙串、缓存 `mcp.tools.<id>`。**没做**OAuth 客户端凭据模式 | Android 格式到了改适配器即可 |
| **C2 桌面小组件** | 需要 App Group（免费签名不支持） | 用户已说不管 |
| **C5 分享扩展** | 同上 | 用户已说不管 |
| **C6 iCloud 备份** | 需要付费 entitlement | 用户已说不管 |

> B5 群聊、B11 自动化已完成。E6 标 `[-]`（不适用）。
> 「B11 自动化」的诚实边界：iOS 不能后台常驻，只能「打开 App 时补发」，设置页与标注都写清了。
> MCP 与语音通话**都没有改引擎**（`AgentStreamSink` / `PromptOrchestratorOptions` 原样）。

---

## 5. 代码地图（改什么去哪）

| 想改 | 文件 |
|---|---|
| 聊天页 UI | `ios/YuNian/Views/ChatView.swift` |
| 聊天状态机 | `ios/YuNian/Views/ChatViewModel.swift` |
| 群聊页 | `ios/YuNian/Views/GroupChatView.swift` + `ios/YuNian/Agent/GroupChatOrchestrator.swift` |
| 群列表 / 建群 | `ios/YuNian/Views/GroupListView.swift` |
| Agent 会话 | `ios/YuNian/Agent/ChatSession.swift`（`conversationType` / `speakerId` / `personaId`） |
| 工具宿主 | `ios/YuNian/Agent/AgentHost.swift`（`AgentToolHostImpl`）、`AgentToolCatalog.swift` |
| MCP 设置 | `ios/YuNian/Agent/MCPServer.swift`（配置/存储）、`MCPClient.swift`（Streamable HTTP）、`MCPLegacyClient.swift`（旧版 SSE）、`MCPOAuth.swift`（OAuth）、`MCPConfigAdapter.swift`（格式适配）、`MCPToolBridge.swift`（工具桥接）、`ios/YuNian/Views/MCPListView.swift` |
| 语音通话 | `ios/YuNian/Views/VoiceCallView.swift`、`VoiceCallController.swift`（切句/朗读队列/打断）；入口在 `ChatView` 顶栏 `⋯` |
| Rust 引擎入口 | `agent-native/src/agent.rs` |
| 提示词组装 | `agent-native/src/prompt_orchestrator.rs` |
| 主题 token | `ios/YuNian/Theme/YNTheme.swift`；共享组件 `YNPage.swift`；页头 `YNPageHeader.swift` |
| 数据 schema | `ios/YuNian/Data/Schema/YuNianSchema.swift`（**禁区**） |
| 待办 | `ios/BACKLOG.md` |
| 功能清单 | `ios/FEATURES.md`（末尾有「验证记录」） |
| Aru 对齐盘点 | `ARU-ALIGNMENT.md` |
| 硬阻塞分析 | `ENGINE-ANALYSIS.md` |
| 设计规范 | `ios/DESIGN.md` + `ios/APPLE-DESIGN-CONSTRAINTS.md` + `ios/APPLE-HIG-DATA.md` |
| 本地关卡 | `ios/Tools/verify_*.py`（35 个关卡，入口 `run_all_gates.py`） |
| CI | `.github/workflows/ios-agent.yml`（4 job：模拟器测试 / 设备 archive 出未签名 IPA / 等） |

---

## 6. 工作约定（必须遵守）

1. **改完跑 `python3 ios/Tools/run_all_gates.py`**，35 项必须 0 失败
2. **改了 Rust 必须重建**：`./scripts/build_agent_ios.sh`
3. **新增测试文件要登记到 `ios/M0-RUNBOOK.md`**（关卡会抓）
4. **README 统计会漂移**：提交前跑 `python3 ios/Tools/verify_readme_accounting.py --fix`
   （必须先 `git add` 新文件，否则统计与 CI 不一致）
5. **提交信息写中文，说清「为什么」**
6. **新增系统框架类型**被关卡判成「不存在的自有类型」时，
   加到 `ios/Tools/verify_own_types.py` 的 `EXTERNAL_ALLOWLIST`，不是改代码
7. **新增源码根目录**（如新的 extension target）要加进
   `verify_own_types.py` 的 `BUSINESS_DIRS`
8. **新增 settings 键**要登记到 `verify_literals.py` 的 `allowed_extra`；
   只读外部 schema 的文件登记到 `verify_swift_sql.py` 的 `FOREIGN_SCHEMA_FILES`
9. **Bundle ID 只能由 `YUNIAN_BUNDLE_ID` 派生**（`ios/project.yml` settings.base），
   workflow 只覆盖 `YUNIAN_BUNDLE_ID`，不得在 xcodebuild 命令行传
   `PRODUCT_BUNDLE_IDENTIFIER`（Issue #2，`verify_ci_workflow.py` 已加断言）

---

## 7. 已知的坑（都踩过，别再踩）

### UI / SwiftUI
- **输入栏不能放 `safeAreaBar`**：那里裸按钮收不到点击
- **一个视图只能挂一个 `.sheet`**：多个时只有一个可靠呈现
- **SwiftUI 类型推断会超时**：复杂表达式先在闭包里算成 `let`，或抽成 `@ViewBuilder` 方法
- **`ZStack` 按最大子视图定尺寸**：装饰层用 `.overlay`/`.background`，不要做兄弟 `ZStack`
- **`.searchable` 的搜索框改不了颜色**：它是 UIKit 控件，SwiftUI 修饰符碰不到内部
- **头像放 `HStack` 里会被气泡宽度挤掉**：用 `overlay` + `offset`
- **`scaledToFill` 必须在 `frame` 之后**：否则按原始尺寸撑开再被裁，头像会完全看不见
- **Markdown 不能直接 `Text(message.text)`**：`**粗体**` 会原样显示；用
  `AttributedString(markdown:)` 的 `.inlineOnlyPreservingWhitespace`，失败回落原文（`ChatMarkdown`）
- **`List` 行里的裸 `Button` 会被多选选择吃掉**：用 `List(selection: $selected)` + `.tag(id)`
- **`.sheet` 里 `.toolbar` 的闭包可能不触发**：把提交逻辑放到 sheet 内部，用回调通知父视图
- **同一个视图只能挂一个可靠的 `.sheet`**：多个 sheet 时 SwiftUI 只呈现其中一个 ——
  聊天页与通讯录都因此合并成**一个枚举驱动的 `.sheet(item:)`**
- **同一个视图链上只能有一个 `navigationDestination`**：两个并列时 SwiftUI 只认一个
  （第 284 轮踩过：「点群聊」点了没反应）—— 消息列表用一个路由枚举
- **`List` 会回收行**：任何跨行存活的状态都不能放行内
- **`URLSession.AsyncBytes.lines` 不产出空行**：SSE 靠空行分隔事件，用 `bytes.lines` 解析旧版 MCP SSE 会卡在握手；要按字节自己切行保留空行（`MCPLegacySSE.defaultLineStream`）
- **Swift 里 `"\r\n"` 是一个 Character**：按 `"\n"` split 拆不开 CRLF（MCP 的 SSE 解析踩过，先归一化行尾）
- **变量别叫 `runtime`**：`verify_generated_api_usage.py` 会把 `runtime.xxx` 当成对 UniFFI `AgentRuntime` 的调用而报「未声明成员」（MCPToolBridge 里改叫 `mcpRuntime`）
- **语音通话与聊天页共用 `ChatSession`**：通话期间必须 `ChatViewModel.setVoiceCallActive(true)` 压住自动朗读，否则同一句会读两遍
- **Live Activity 的 extension 在 Debug 下必须关 `ENABLE_DEBUG_DYLIB`**：否则 chronod 拉不起来
- **WidgetKit extension 必须有自己图标**，否则系统静默杀进程

### 数据
- **消息 type 必须大写**（`TEXT`/`IMAGE`/`REASONING`/`AUDIO`/`VIDEO`）
- **`conversation_summary` 表 iOS 侧没人写**：列表直接联表查 messages
- **`messages` 对 `companions` 没有级联删除**：删角色前必须显式清消息
- **`settings_json` 的键必须 snake_case**：写错不报错，静默读不到
- **Rust 的 `setting_str()` 只读字符串**：下发 Bool 会读不到
- **往 `unified_memories` 插测试数据必须填对 `deviceId`**
- **群聊落库**：`conversationType = "group"`、`conversationId = groupId`、`senderId` = 发言角色 id（用户发言 0）；单聊 `senderId` 恒 0（Android 契约）
- **文件选择器不要用 `UTType(filenameExtension:)`**：未注册扩展名拿到动态类型会让文件被灰掉，用 `[.item]`

### 构建 / CI
- **CI 的「第二遍」必须真的走到旧分支**：`YUNIAN_GLASS_STYLE=legacy` 那个环境变量
  **代码里从来没人读过**（`ios/YuNian` 下没有一处 `ProcessInfo` / `environment[`），
  那一遍实际是与第一遍逐字节相同的重复运行 —— 第 295 轮改成编译期开关
  `OTHER_SWIFT_FLAGS="-D YUNIAN_FORCE_LEGACY_UI"`（见 `YNUIFeature.swift`），
  并把 `verify_ci_workflow.py` 的断言改成**三重**：workflow 传了开关 / 源码定义了开关 /
  源码真的读了开关（只定义不读 = 又变回空跑）
- **Issue #2**：`xcodebuild` 命令行的 `PRODUCT_BUNDLE_IDENTIFIER` 会覆盖**所有 target**，
  App 与 `YuNianLiveActivity.appex` 同 ID → 侧载报 `APIInternalError`。
  各 target 的 ID 一律写 `$(YUNIAN_BUNDLE_ID)` 或 `$(YUNIAN_BUNDLE_ID).后缀`；
  workflow 只传 `YUNIAN_BUNDLE_ID`，组装 IPA 时会断言扩展 ID 是 App ID 的子 ID
- **`Cargo.toml` 的 `strip` 必须是 `"debuginfo"`**：`true` 会让绑定为空
- **模拟器架构**：xcframework 只有 arm64，`project.yml` 已设
  `EXCLUDED_ARCHS[sdk=iphonesimulator*]: x86_64`
- **编辑器临时文件绝不能提交**：`.swp` 会被 XcodeGen 当资源，导致构建失败
- **Keychain 在模拟器需要 ad-hoc 签名 + entitlements**，否则 `-34018` 保存失败
- **模拟器测试用 `CODE_SIGNING_ALLOWED=NO`**；真机需自签

---

## 8. 下一步建议

用户没有指定方向时，按这个顺序：

1. **问用户哪里用起来有问题**——比自己找效率高
2. **等 B10 的 Android MCP 配置格式**（拿到即可纯 iOS 实现，不需改引擎）
3. **质量加固**：补关键路径测试、检查错误提示、找数据一致性问题
4. **若有真实设备**：验证 Live Activity、语音听感、快捷指令（模拟器覆盖不到）

**不要**在没有明确需求时大改架构。
**不要**再重做一版 UI —— **v7「系统原生 · 一条松石青识别线」是现行方案**
（第 295 轮落地），改它要走 `DESIGN.md` 决策流程。
**不要**在设计文档里写「约」「达标」这种没法核对的颜色描述 —— 每个数字都要实算
（对照度公式的推导与实测表在 `ios/DESIGN.md` §1.3）。
**不要**只给 App 内换颜色就说"改好了" —— v7 的判据是**与 Apple 原文逐条对照**
（摘录在 `ios/_apple-docs/hig-2026-12-25.md`，由 `ios/Tools/fetch_hig.py` 生成可重跑复核）。
