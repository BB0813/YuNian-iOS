# M0 实跑 Runbook —— 首次在 macOS 上构建与测试

> **这份文档的目的**：让有 Mac 的人用一次运行，带回**最大信息量**。
> 每一步都写了「预期结果」「失败说明什么」「该回报什么」。
> 不要跳过步骤 —— 前面的失败会让后面的报错变得难以解读。

## 0. 前置条件

| 项 | 要求 | 检查 |
|---|---|---|
| 操作系统 | macOS 14 或更高 | `sw_vers` |
| Xcode | 16+（含 iOS 17+ SDK） | `xcodebuild -version` |
| XcodeGen | 已安装 | `xcodegen --version` |
| Rust | stable（含 `aarch64-apple-ios` target） | `rustc --version` 与 `rustup target list --installed` |
| 网络 | 需访问 crates.io 与 github.com（GRDB SPM） | — |

```bash
xcodebuild -version        # 记下版本
xcodegen --version
rustc --version
```

**如果 Rust 没装 iOS target**：

```bash
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
```

## 1. 构建 Rust Agent（最可能失败的一步）

```bash
cd <repo-root>
./scripts/build_agent_ios.sh
```

**预期**：产出 `ios/Generated/LianyuAgent.swift` 与
`ios/Frameworks/lianyu_agent.xcframework`，脚本退出码 0。

**失败说明什么**：
- `error[E0432]: unresolved import` → Rust 侧平台适配问题（**我没在本机验过 Rust 编译**）
- `crate-type` / 链接错误 → `uniffi.toml` 的 cdylib 配置
- `rustup target not installed` → 上面那条命令没跑

**回报什么**：完整输出（前 50 行 + 最后 30 行）。这是**整个流程里信息量最高的一段**。

## 2. 生成 Xcode 工程

```bash
cd ios && xcodegen generate
```

**预期**：生成 `YuNian.xcodeproj`，无警告缺失文件。

**失败说明什么**：
- `Unable to find file ...` → `project.yml` 引用了不存在的路径
- package 解析失败 → GRDB SPM 需要网络；离线会卡住

## 3. 编译（关键：先不签名）

```bash
xcodebuild build \
  -project YuNian.xcodeproj \
  -scheme YuNian \
  -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO
```

**预期**：`** BUILD SUCCEEDED **`

> ### ✅ 2026-12-02 Mac 实跑结果（第一次在真 Mac 上跑通，供后续对照）
>
> | 步骤 | 结果 |
> |---|---|
> | `build_agent_ios.sh` | 退出码 0；Rust 208 测试全过；绑定与双切片 xcframework 均产出 |
> | `xcodegen generate` | 成功（一条无害警告：`Unknown key "optional" in targets.YuNian.dependencies[1]`） |
> | 模拟器 `xcodebuild build` | `** BUILD SUCCEEDED **` |
> | 真机（`-sdk iphoneos`，不签名） | `** BUILD SUCCEEDED **`；产物 `LC_BUILD_VERSION` = `minos 17.0 / sdk 27.2`（符合 `APPLE-DESIGN-CONSTRAINTS.md` §0.4） |
> | `xcodebuild test` | 572 个测试，0 失败 |
> | 模拟器启动 | 安装 + 启动成功，首屏正常渲染 |
>
> **迁移时遇到并已修掉的两处问题**（不是代码缺陷）：
> 1. **CRLF**：Windows 留下的换行符让 `scripts/build_agent_ios.sh` 的 `bash -n` 失败（关卡 34 挂 1）。已把可编辑树统一为 LF；`core/`、`feature/`（Android 侧，只读）保持原样。
> 2. **模拟器架构**：xcframework 只有 arm64 切片，Xcode 在 `generic/platform=iOS Simulator` 下默认同时编 x86_64 → 链接期报 `Ld ... normal x86_64 ... failed`。已在 `project.yml` 的 `settings.base` 固化 `ARCHS: arm64` + `ONLY_ACTIVE_ARCH: YES`。
>
> **另外发现一个真实逻辑 bug**（与本机环境无关，已修）：
> `ToolTrim.Decision.reason` 先判 `droppedToolsets.isEmpty`，导致「命中关键词所以保留」那一句永远走不到。
> 真机上用户会看到「这一轮没有可裁的工具组」，而不是「因为提到『几点』所以保留设备工具」。
> 已调整判定顺序，`ToolTrimTests` 12 项全过。
>
> **环境注意**：Xcode 27 默认**不带** iOS Simulator runtime，需先
> `xcodebuild -downloadPlatform iOS`（约 8.3GB）。下载中途跑测试会报
> `The iOS 27.2 simulator runtime is not available`，那不是测试失败。

**失败说明什么**（按我看到过的风险排序）：

| 报错形态 | 最可能的原因 |
|---|---|
| `Cannot find type 'AgentHost'` / 类似 | 我引用了不存在的自有类型（第 50 轮抓到过 1 个，修了一个，可能还有） |
| `Cannot find 'X' in scope` | 同名类型/函数在别处定义或缺失 import |
| `Row` 解码 / `DatabaseValueConvertible` 相关 | GRDB 的 `as Bool?` 等转换不在内建集（我已核对过 77 处，用的是内建类型） |
| `@MainActor` / `Sendable` / 并发隔离 | `SWIFT_STRICT_CONCURRENCY: minimal` 下应为**警告**，不挡构建；若为错误请回报完整文本 |
| GRDB API 形态不符 | 我对 GRDB 6.29 的用法基于资料，未实跑 |
| SwiftUI 视图 body 相关 | 同上 |

**回报什么**：**前 20 个不同的错误**（不是全部 —— 第一个错误往往引发后续连锁）。
每条要带文件名与行号。

## 4. 跑单元测试

```bash
xcodebuild test \
  -project YuNian.xcodeproj \
  -scheme YuNian \
  -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO
```

**预期**：46 个测试文件全部通过。已知覆盖：

| 测试文件 | 覆盖 |
|---|---|
| `MessageSearchTokenizerTests` | 中文分词金标向量 |
| `AgentDTOsTests` | settings / credentials / history 的键契约 |
| `ContentFilterTests` | 过滤词表金标向量（依赖 test bundle 里的 `SecuritySeed.json`） |
| `DialogueHistoryPolicyTests` | 历史清洗 13 组边界 |
| `SkillContentParserTests` | frontmatter 解析 19 组边界 |
| `AgentStoresTests` | Rust 数据来源的 JSON 映射 + 过滤；**群聊记忆与单聊记忆按 `scope` + `source_id` 隔离**（第 279 轮：只过滤 scope 会让所有群的记忆混在一起）；`source_id` 缺失按 0 取而**不是不过滤** |
| `DeviceToolsTests` | 设备工具：星期映射（差一陷阱）/ 电量取整 / scheme 白名单 / 参数提取 |
| `SkillChainTests` | 种子 → discover → loadContent 全链路 |
| `BackupImporterTests` | 备份导入：按 name 重映射 ID / deviceId 改写 / anchorMessageId 二阶段 / 重复导入幂等 / 群消息系统哨兵 |
| `BackupRestoreTests` | 覆盖恢复（第 258 轮）：成功路径（替换数据 / 正文与 FTS 一起重建）；**中途违反主键 → 整体回滚、原数据不动**；非予念备份（只有未知分区）被拒绝且不碰数据；概要分区计数 |
| `AutoBackupTests` | 本机自动备份（第 258 轮）：备份落盘与滚动保留（keep=2 删最旧）/ 同秒文件名不覆盖 / **固定口令往返恢复** / 错口令必须失败 / 到期判定（默认 24h 与可配置间隔） |
| `BackupCryptoTests` | `.lybk` 容器：magic 校验 / 截断拒绝 / PBKDF2 密钥与夹具一致 / 端到端解密 / 错误密码 |
| `WorldbookRuntimeSyncTests` | 世界书合成：priority 回落 / 去重并列取后者 / 排序与重编号 / 禁用与空白过滤 / map+array 双形态 / depth 条件 / 绑定规则 |
| `SecuritySeedLoaderTests` | 种子装载与诊断 |
| `RequestSignerTests` | path 编码 / clientId / nonce |
| `LiteralContractTests` | 字面量取值钉死 |
| `ImageGenClientTests` | 生图纯逻辑：4 级参数回退序列与 distinct / 参数类错误判定 / 生图模型启发式（hint 命中且 exclude 不命中）/ base 候选规范化 |
| `ImageGenTriggerTests` | 生图触发判定：判定顺序（总开关→配置→关键词→概率→冷却）/ 概率严格 `<` 边界（roll 29 中 30 不中）/ 冷却三条边界（含"正好等于"不冷却）/ override 成对覆盖且无权动冷却 / parseKeywords 三分隔符保序去重 / buildPrompt 四级优先级与 800 截断 |
| `ContentForModelTests` | 图片消息回喂模型的系统注记：**逐字**对齐 Kotlin 措辞（BUG-1 教训）/ 无 prompt 或纯空白时原样 / 非图片消息不变 |
| `ReadCursorTests` | 已读游标：无游标时全未读 / 用户消息与 TOOL_ACTIVITY、REASONING 不计 / **同一毫秒内用 (timestamp, id) 二元组判界** / markRead 后新消息重新计未读 / 最新是 TOOL_ACTIVITY 不推进游标 |
| `ApiConfigSwitchTests` | 多渠道单活语义：列出全部（按创建序）/ 保存第二家自动停用第一家 / **activate 后仍须只有一条启用**（否则 Rust 取 id 最大者、与 UI 不一致）/ 激活失败 id 不影响当前 / 删启用中的那条**不自动顶上** |
| `PerConfigAPIKeyTests` | 按配置存放 API Key：槽名按 id 分立且不撞旧槽 / 纯规则 `pickAPIKey` —— **按配置优先**、缺失与空串都回退旧单槽、都没有给空串 / 不 trim（防将来"顺手 trim"改行为）。**不碰 Keychain**（测试宿主 entitlement 不可靠，规则与 I/O 已分离） |
| `BoundConfigUsabilityTests` | 伴侣绑定配置的可用性：配置不存在（provider nil）不可用 / **有 key 的非 PARTNER 可用**（第 188 轮修的 bug —— 旧实现读行内恒空 apiKey 而恒 false）/ 无 key 的非 PARTNER 不可用 / PARTNER 无 key 也可用 / 空格 key 算存在（把"是否 trim"记成被测试的决策） |
| `BackupCryptoEncryptTests` | `.lybk` 容器**加密**侧：往返（ASCII / 中日文+emoji 密码 / 空 / 10KB）/ **产物必须通过 `parse`**（只测"自己加自己解"会漏掉 salt-IV 顺序写反，而 Android 会解不开）/ 前 4 字节 `LYBK` / 空明文容器恰 48 字节不算 tooShort / 随机 salt 使两次产物不同 / 固定 salt 确实落在偏移 4 / 密码错→decryptionFailed / salt 长度错→badSaltLength / 篡改密文与篡改 tag 都失败 |
| `BackupExportRoundTripTests` | 导出→导入往返（**本地逼近"Android 读得懂"的最强手段**）：明文含全部 9 分区键且无多余键 / 各分区计数（含三处**表名与分区名不一致**：`temp_memory`→`tempMemories`、`token_usage`→`tokenUsages`、`diary_entries`→`diaries`）/ **导出→导入空库后伴侣名、非键字段、单聊与群聊正文、记忆都还原**（查目标库实际行，不看计数字段）/ 密码错必须失败而不是报告成功 / 空库导出仍产出合法容器 |
| `FeatureRouteTests` | 用途线路（多线路）：**不变式 —— 存在启用行时 `feature_route.chat` 必须指向它**（引擎读前者、旧引擎读后者）/ 绑定非对话线路**不得**动到当前启用渠道 / 绑定行不要求 `isEnabled` / 未绑定回退当前启用且 `isBound=false` / 模型覆盖优先与解绑时一并清除 / 值非数字按"没绑定" / 删行清掉指向它的绑定 / 绑不存在的 id 抛 `RouteError.configNotFound` 且什么都不写 / app_meta 空串=删键 / 四条线路互不干扰 / 键名逐字钉死 |
| `TtsClientTests` | 朗读纯逻辑：`/audio/speech` 地址规整（裸主机 / `/v1` / `/v1/audio` / 已是 speech / 未知路径拒绝 / 带 query 拒绝）/ http 只允许私网（含 172.16–31 与 169.254 边界）/ 音频魔数嗅探（RIFF / ID3 / MP3 帧同步 / fLaC / OggS / ADTS，json·html 判否，无魔数按长度兜底）/ MiMo 主机白名单与 `/v1` 规整 / 模型归一与不支持的两个模型给出可照做的提示 / `[[生图: …]]` 与闭合标签都被清掉 / 括号默认保留 / 超时预算（30–180s）/ 空文本与缺密钥不发请求 / 设置往返（`skip_parentheses` 关闭时删键） |
| `EmbeddingClientTests` | 向量纯逻辑：端点拼接（尾斜杠 / GEMINI 多一层 `/openai` / 空地址 nil）/ provider 白名单与推荐模型表逐字对应 Android / 响应解析（数字与数字字符串 / 缺字段·空数组·非数字一律 nil）/ 空文本·缺密钥·空地址提前退出（不发请求）/ 查询缓存（LRU 淘汰、更新不撑爆、容量下限 1）/ 失败退避（静默期边界、成功清除） |
| `ToolGateTests` | 工具可见性与写入确认（P0 ③）：隐藏工具集后工具**整个消失**（不是 `available=false`）/ 默认全可见 / 多个工具集同时隐藏 / 需确认的工具必须下发成 `ToolCategory.commerce`（否则 Rust 审批门永远不弹）/ 授权后类别回原样 / 改类别时**参数 schema 等字段原样保留** / **每个设备工具都必须归类**（新增工具忘了归类 → 写操作默认不确认）/ 只读与确认两表不重叠 / 默认确认表覆盖已知写操作 / `app_meta` 往返 / **空集持久化为 `[]`**（空串是删键，会让"关掉全部确认"一重启就自己开回来） |
| `UsageStatsTests` | 用量页（`token_usage` 读取侧）：空库无数据 / **全局行 -1 不重复计入按伴侣分布**（各伴侣之和必须等于全局合计）/ **读带 deviceId**（别的设备的行不算进来）/ 按日倒序且受 limitDays 限制、总量不受其影响 / 伴侣按用量降序、删档后名字为空不崩 / clearOlderThan 只删本机老行 / clearAll 只动本机 / 今日日期串与写入侧**同一份实现** / nil 数据库不崩 |
| `MemoryBrowseTests` | 记忆页：**分桶判定与引擎对齐**（WORKING 且有效 → 短期注入；其余有效 → 长期召回；已软删除或已过期 → 两边都不进，含「等于 now 也算过期」的边界）/ 计数 / 分组顺序固定（短期→长期→不再注入，默认隐藏第三桶）/ 搜索不区分大小写、空白查询不过滤、无命中不产生空分组 / 按重要度与按时间排序 + **并列时确定性兜底**（否则列表会自己跳）/ 类型名未知回退 / 仓储：`listActive` 排除已删过期、`listAll` 不过滤、`counts` 三项、**软删除后不进提示词但记录仍在库** |
| `VoiceProfileTests` | 语音方案（第 208 轮）：音色覆盖优先级（**角色 > 全局**）/ nil 与空白覆盖回退全局 / 全局为空 = 协议默认 / 覆盖读写往返且**角色之间互不影响** / **空串 = 清除覆盖**（依赖 `setMetaValue("")` 是删键，写错会「清不掉」）/ 无效 `companionId <= 0` 不写键 / `overriddenCompanionIds` / **自动朗读默认关**且开关能读回 false（不是「键还在就算真」）/ 音色覆盖不动线路参数 / 试听状态机（idle 不显示状态行、reset 清失败）/ 试听文本是通用短句 / **错误文案与聊天页共用同一份映射** |
| `SkillLibraryTests` | 技能页（第 209 轮）：导入**索引与文件一起落**且哈希一致 / 名称描述优先取 frontmatter / **重复导入 version+1 而不是插两行** / 缺 skill_id 生成 UUID / 未知分类回落 `CUSTOM` / **启用开关落库**并反映到计数 / **开关不动 version**（治理位不是内容变更）/ 不存在的技能返回 false / **正文被改过 → 哈希不一致要被查出来**（引擎会因此拒绝加载）/ **禁用技能仍可预览正文** / 正文文件缺失返回 nil（不假装正常）/ **按角色可见性排除别人私有的技能** / 删除**索引与文件一起删**（留孤儿文件会让下次导入哈希对不上）/ 启用项排在前面 |
| `WorldbookLibraryTests` | 世界书页（第 209 轮）：map 与 array 两种 `entries` 形态解析 / 顺序=insertion_order / **keys 空串被丢弃** / `enabled` 缺省 true 且显式 false 读得出 / **priority 回落 `ORDER_BASE − insertion_order`**（漏了会让旧书条目优先级全同）/ `_priority` 显式值优先 / **array 形态无 id 时界面唯一键不重复**（否则 ForEach 错行）/ `bookName` 与"像不像世界书"判定（含非 JSON、空串、`entries` 非对象）/ 同名导入**覆盖而不新增** / 空名字回落可读名 / **界面显示的「当前生效」必须等于引擎 `LIMIT 1` 取到的那一本** / 无启用书 = 不注入 / **一键只留一本** / 删除不存在的行返回 false / 坏 JSON 在列表被标出 / 角色专属书保留归属且全局路径不按归属过滤 |
| `CompanionEditingTests` | 角色编辑（第 212 轮）：新建后**逐字段到达引擎**（用 `ContextProbe.makeProfile` 按 `to_profile` 重建再断言，覆盖 `systemPrompt → customPrompt`）/ 编辑后未动字段不被清掉 / **编辑不动 `updatedAt`**（否则改人设会让列表跳到最前）/ 显式 `touch` 才置顶 / 空可选字段保持 nil（不写空串）/ **`rustReadColumns` 契约**（这份清单变了说明表单要跟着改）/ **只删角色保留聊天记录** / **连记录一起删要先清消息** / **默认角色识别是「标签 + 名字兜底」两条路**（清标签不足以绕开 —— CI 教的一条事实） |
| `CharacterCardImportTests` | 角色卡导入（第 213 轮）：V1 扁平 / V2 嵌套（`character_book.entries` 为 map）解析 / **PNG 的 `tEXt/chara` 路径**（测试里手搓最小 PNG，与 Rust 单测同构；大端字节手写以避开复杂表达式）/ `preview(bytes:)` 自动识别 PNG 与 JSON / 失败一律 nil（非 JSON、空串、签名对但无 chara chunk）/ **字段落位到引擎会读的列**（personality→人设、description→背景、system_prompt→自定义指令，其余为 nil 而非空串）/ **开场白不落库也不许塞进任何别的列** / 空名字回落可读名（NOT NULL 列不能写空串）/ **导入的内嵌世界书真的会被该角色合成带上**（`synthForCompanion` 端到端：条目出现 + 结果本身可解析且条目数对得上）/ 关掉开关不写书 / 卡片无世界书时开关为真也不造空书 / 无仓储时抛错 |
| `CharacterCardExportTests` | 角色卡导出（第 214 轮）：**导出的 JSON 能被引擎的导入器原样吃回来**（名字/人设/背景/系统提示词逐项对得上；开场白必然为空）/ **专属世界书往返条目数一致**（只断言"有 character_book 键"不算）/ 输出是标准 V2 结构（spec/spec_version/data，空字段也留键）/ 没有专属书就不带 `character_book` 键 / **别人的书不会被带出去** / 停用的专属书不导出 / 多本只嵌一本且**如实回报总数**（不断言具体哪一本 —— `updatedAt` 并列时顺序不稳，断它会变成偶发失败）/ **说话风格并入 description 的有损行为被固定下来** / 空说话风格不加噪音 / 文件名清洗（非法字符/换行/空白/超长/空 → 可读兜底）/ `worldbookObject` 只认含 `entries` 的对象（塞坏 JSON 会让对方整张卡解析失败）/ 无数据库也能产出合法卡 |
| `BackupReportTests` | 备份/恢复的结果展示（第 215 轮）：**导入失败必须报失败**（此前 UI 无条件写成功 → 错误信息配绿色对勾）/ 失败无文案也可读 / 成功列出九个分区的新增与匹配数逐项核对 / 成功但无明细仍算成功 / 导出报表（总条数 = 各分区之和、分区数、明文与加密后体积、**0 条的分区也要显示**、口令提醒）/ **分节顺序稳定**（已知分区按 `sectionKeys`、未知分区按名字补在后面 —— 字典顺序会让每次渲染都不同）/ `sectionKeys` 每个分区都有中文名（新增分区必须补）/ 体积格式化（B/KB/MB/GB 边界）/ 抛异常那条路的通用失败报告 |
| `ConversationListTests` | 会话列表（第 216 轮）：**可见条数排除 REASONING / TOOL_ACTIVITY**（与"最后一条消息"和未读统计同一口径 —— 不一致会让人以为数据丢了）/ 没聊过的会话条数 0 且用兜底文案 / 搜索纯函数（名字或最后消息、不区分大小写、空与纯空白不过滤、`lastMessage` 为 nil 不崩也不算命中）/ **清空记录保留角色** / **清空必须连 `conversation_summary` 一起删**（否则记录空了、未读还挂着）/ 传 nil 仓储也能清 summary / 清空空会话无害 / **清空只影响目标会话**，别的角色记录不动 |
| `ReplyLanguageTests` | 回复语言（第 218 轮，用户反馈"回复有时是英文"）：**默认「跟随模型」不下发该键**（下发空串会让"没配"与"配了空"在引擎侧无法区分，也改了 Android 既有行为）/ 存了不认识的旧值时回落跟随模型而不是猜 / 五个选项存取往返 / **下发的语言名与界面标题逐项一致**（含「繁體中文」用字）/ settings JSON 的键名逐字是 `reply_language`（不能把 Swift 属性名发出去）/ 跟随模型时**该键根本不出现** / 存储键命名空间 |
| `CompanionHubTests` | 角色页（第 219 轮，借鉴 Aru 协作者页的信息层级）：**世界书数字与引擎规则同源**（没有书 / 自己的书生效且确实注入 / 停用不算 / **别人的专属书不能漏进来** / 规则上生效但书里条目为空 → 必须说"当前不注入"）/**与 `synthForCompanion` 逐场景对齐**（界面说注入、引擎合成结果就不能是空串）/ 记忆计数按 `COMPANION` 作用域 + 未过期 + 未删（**群聊记忆不算任何单个角色**）/ 会话条数与首页列表同口径 / 人设摘要只写填过的字段、有长度上限 / 音色副标题三态 / **记忆页作用域过滤**（同 id 但 `scope = GROUP` 的不算） |
| `MessageDeletionTests` | 删除单条消息（第 221 轮，用户反馈"补一个删除句子"）：**只删这一条**（前后两条不动）/ **删完首页「共 N 条」跟着变**且最后一条回退到新的最后一条 / **FTS 行与正文行一起清**（顺序错了会留"搜得到点不开"的幽灵结果 —— 直接查 `message_search_index` 证明那行没了，不是只证明搜不到）/ 删不存在的 id 无害 / `HistoryRow.messageId` 就是库行 id（界面靠它判断"这条能不能删"） |
| `MessageTypeCaseTests` | 消息类型串的大小写契约（第 223 轮，**用户可见 bug**）：Android 的 `@SerialName("reasoning")` 是**备份 JSON** 用的（小写），而 **Room 落库**用的是枚举名 `"REASONING"`（大写，`fromMessageType = value.name`）—— iOS 原先"写入小写、过滤大写"，于是**自己写的行自己排不掉**，思考过程被当成会话列表的最后一条消息显示（用户看到一句英文分析，反馈"回复为什么是英文"）。本套锁：常量与 Room 一致（大写）/ **两种大小写都不出现在列表**（最后一条消息、可见条数）/ **未读数不被思考过程撑大** / 已读游标只停在可见消息上 |
| `StickerImportNamingTests` | 表情「括号里的描述 = 名字」：解析器对真实清单取括号内容为名（清掉落单引号）、四种括号都认、名称在链接前也认、都没有才回落文件名、无扩展名图床链接照常解析；标签派生与规范化（跨端契约）；**重复导入不再跳过而是补名字**（不新增行、文件名不变、标签聚合跟着更新、空名字不覆盖已有名字） |
| `NotificationSettingsTests` | 通知与角标（第 227 轮）：**越界时间必须夹取**（`UNCalendarNotificationTrigger` 拿到 25:61 不报错、只是静默不响 —— 表现为"提醒设了但从来不响"）；设置默认值与往返（含"关闭"状态、空文案不覆盖）；**角标口径 = 逐会话未读之和**且思考过程不算未读、标已读后归零 |
| `ContextLedgerTests` | 上下文账本解析（第 229 轮）：**双版本兼容**（v1 裸数组按 admitted 处理、不伪造当时未记账的工具/世界书；v2 四态）；**三部分区互不重叠**（已送入 / 降级 / not_applicable——最后一项混进降级会让用户以为丢了内容）；降级项必须带原因+三分类+结构化证据，且 `skipped_no_trigger` 不给 fixPath；**差异公式 `(供应商−本机)/本机`**（写成反的会得到 +5.8%，与 Aru 三轮验算的 −5.4%/−4.8%/−7.7% 全部对不上）；**无回执时 percent 必须为 nil**（界面据此整行不渲染，不是 0%）；未知片段 id 进 unmapped 不丢失 |
| `ToolTrimTests` | 工具裁剪（第 242 轮）：**chat / memory 永不裁**（两条独立断言 —— 前者是产品地基，后者猜错会永久丢记忆，不可逆）；6 类设备线索（时间/剪贴板/电量/提醒/URL/大小写无关）命中即**整组保留**；`merge` **只做并集不覆盖**（自动裁剪不能把用户手动关掉的组放回来）；空输入不崩且按无设备意图处理；解释文案非空（用户要能看到这轮为什么少了工具） |
| `ImageGenManualTests` | 主动生图（第 228 轮）：输入清洗（去空白 / 空描述返回 nil / 超长截断到上限）；**空描述必须在触网之前返回**（否则发一个空请求、用户等到超时）；**空模型名快速失败**并给出可执行原因（用必然连不上的地址，把"先发请求再校验"的顺序错误暴露出来） |
| `TurnReceiptTests` | 本轮收据（P1 上下文装箱清单）：用量解析（标准键 / 缺 `total_tokens` 用和兜底 / 缺关键字段或非数字一律 nil / **多轮相加** / 坏事件跳过而好事件仍算 / 无事件 nil）/ 片段 JSON 往返（空集、非 JSON、缺 id 项丢弃）/ 层名与来源名**未知值回退** / 本机估算字数求和 / **`prompt_audit` 真写入并回读**（材料、轮数、工具、指纹；回读**没有** token）/ **`token_usage` 写两行并按 (companionId,date,deviceId) 累加**（伴侣行 + `-1` 全局行，输入/输出/合计/请求次数逐项核对）/ 日期串 `yyyy-MM-dd` / **历史截断留最近而非最早** / limit≤0 = 不限制 / 上下文选项往返与越界回退 |
| `ChatSearchTests` | 聊天内搜索（第 258 轮接线）：空白查询原样返回（用户敲个空格不能把列表清空）/ 中文子串命中 / 大小写不敏感 / 查询前后空白被 trim / 无匹配返回空 / **空正文消息（图片/语音/视频）永不命中**（否则搜一个词冒出一堆无字气泡）/ 用户与助手两个角色都可搜 / **保持原顺序** |
| `CharacterCardPNGTests` | 角色卡 PNG 导出（第 258 轮）：CRC32 / Adler-32 金标向量；zlib 流的头尾与解压往返；PNG chunk 的 CRC / IHDR 字段 / tEXt(chara) 的 base64 JSON；IDAT 解压长度；系统 `UIImage` 可解码；**生成 → `CharacterCardImporter.preview` 往返** |
| `UpdateCheckerTests` | 检查更新（第 258 轮）：版本号**逐段数字比较**（`1.10.0` > `1.9.0`，按字符串比会得出反结论）/ 缺段按 0 / 非数字段按 0 / tag 归一化（剥 `v` 前缀、截掉 `-ios-beta.N` 后缀）/ **本仓库所有 Release 都是 prerelease** 时归一化后仍能正确判定「已是最新」 |
| `YandereModeTests` | 病娇模式（第 262 轮）：默认关闭且**不下发 `yandere` 键**（与 Android 一致）/ 开关往返 / 关闭时**删键**不写 "0" / **下发字符串 `"true"` 而不是 JSON 布尔**（Rust 的 `as_str()` 读不到布尔） |
| `GlobalSearchTests` | 全局消息搜索（第 262 轮）：跨会话都能搜到 / 无匹配返回空 / 空查询不吐全库 / limit 生效（避免一次拉几千条卡界面） |
| `AgentDispatchLogTests` | 回合调度日志（E4）：工具明细 JSON **键名与 Android 一致**（name/args/result/elapsedMs/ok）/ 事件流只写 kind/text/extra / 摘要**按字符**截断 200（中文不切半）/ `agent_dispatch_log` 真写入并回读（provider、起止 ms、轮数、完成原因、错误、工具名、JSON 列、query 摘要）/ `confirm_pending` 原样落库 |
| `ImageGenPreferencesTests` | 生图配置（B2 死链修复）：未配置/开关关 → nil；有开关无模型 → nil；尺寸/张数归一与参数合并；键契约（`image_gen.enabled/size/count` + `feature_route.image.model`） |
| `ConversationImporterTests` | 聊天记录迁移（第 265 轮）：**ChatGPT 只走 `current_node` 那条分支**（全量遍历 `mapping` 会把用户重生成后丢弃的分叉也导进来）/ `system` 与 `tool` 消息不是对话内容要跳过 / 多模态消息的图片占位对象不能变空串吞掉整条 / **秒转毫秒**（判据 1e11）/ Claude 的 `text` 与 `content[0].text` 是同一份 —— 不能拼两遍 / 只有 `content` 的老导出要能读 / Markdown 中英文说话人标记 / **同一人连续段落合并**（导出工具常插空行，不合并会把一句拆成几条）/ 时间戳严格递增 / 认不出格式时**指出缺哪个字段**而不是只说"格式错误" / 带 UTF-8 BOM 的导出能解析 / 二进制输入不崩 / 空数组不瞎认格式 |
| `MessageTimeFormatTests` | 消息时间标签（第 285 轮，聊天分隔线与全局搜索结果共用）：今天 / 昨天带相对前缀且时间 24 小时制 / **今年内不写年份**（一屏日期不该比消息还长）/ 跨年必须写年份（否则和今年的同一天混淆）/ 下午 13:05 不得写成 `01:05 PM`（列对齐依赖固定宽度）|
| `GlobalSearchHitTests` | 全局搜索结果的归属解析（第 286 轮，D11）：**角色 id 与群 id 撞号时群消息必须取群名**（`companions` / `chat_groups` 各自自增，只按 `conversationId` join 会串名、还会开错会话）/ 单聊命中仍取角色名（修群时别把单聊的 join 条件写坏）/ 群解散后消息仍在，名字要如实说「已解散的群」而不是「未知角色」 |
| `AruBackupTests` | Aru 备份导入（第 266 轮）：**ZIP 读 stored 与 deflate 两种压缩**；条目不存在 / 不是 ZIP / 文件过小都**报错而不是返回空数据**（半个 SQLite 比没有更糟 —— 会以「损坏」的形式暴露在别的层）；软删除的协作者·会话·消息·记忆**全部跳过**；一个协作者的多条会话**按时间合并**且空正文消息不导（Aru 的图片语音 `content` 也是空的，导进来会变成空白气泡）；`reasoning`（思考过程）保留；`memoryType` 从中文标签推断、**推不出来退回 `SEMANTIC`**（猜成 `PREFERENCE` 会拿到更高排序权重）；世界书编码成 Tavern 兼容形状；**空的 `database.sqlite` 必须拒绝**（否则 GRDB 建出空库、静默「导入成功但没有数据」）；清理真的删掉临时目录 |
| `PromptCacheTests` | 提示词缓存（第 267 轮）：**缺键默认 `5m`（开）不是关闭**（误开看得见、误关看不见）；不认识的值也退回 5m；三档往返；**`off` 必须显式下发 `"off"`**（与「回复语言」「病娇模式」相反的约定 —— 那两个是「缺键 = 关闭」，这个缺键 = 5m，不显式写就关不掉）；下发值与 Rust 逐字一致；`settings_json` 键名逐字是 `prompt_cache_policy` |
| `MemoryIndexTests` | 记忆向量索引（第 268 轮）：**字节序金标**（小端 Float32，`1.0` → `00 00 80 3F`；写成大端不报错、只让余弦相似度算出垃圾）/ 与 `AgentStores.littleEndianFloats` 往返一致 / 状态计数**排除已删除·已过期·空正文**（少排除任一条，界面就显示「永远差几条」）/ `pending` 只取缺向量的且按 `observedAt` 升序（一次跑不完时顺序要稳定，否则每次都漏同一批）/ limit 生效 / `store` 写入向量与模型名 / **无向量线路时 `runBatch` 不抛错**而是返回人话错误 / 没有待索引项时不发请求 |
| `ChatMarkdownTests` | 聊天正文的行内 Markdown（第 269 轮）：粗体标记被去掉 / **换行必须保住**（折叠成空格会让多段回复挤成一坨）/ **块级语法不解析**（`- 列表` 原样保留，否则气泡会排成文档）/ 普通中文原样通过 / **未闭合的 `**` 不吞消息** / 空串不崩 / 行内代码里的 `*` 不被当格式 / 孤立方括号不产出空串 |
| `ChatAppearanceTests` | 聊天外观（第 270 轮）：**默认值必须等于第 260 轮定稿**（圆角 18 / 内边距 1.0 / 宽度 86% / 柔和填充 —— 默认值漂了等于替老用户无声改版）/ 越界值被夹住（圆角 200 会让气泡变整圆）/ 往返 / 坏 JSON 与不认识的枚举值退回默认 / **读出来也要夹**（旧版本可能存过越界值）/ 复位 / 宽度三档递增且不重复 / 材质不透明度递减且柔和档为 1.0 |
| `MessagesListTests` | v7 消息列表（第 295 轮 P2/P6）：单聊与群聊**合并成一张表** —— 两类都在、**id 撞号也不互相吞掉**（群 id 与角色 id 都从 1 开始，前缀区分）/ **按最后消息时间倒序**、没消息的**排最后**（不能让从没聊过的群压在刚聊过的会话上面）/ 同为没消息时按名字排且**顺序稳定**（否则每次刷新列表都在跳）/ **名字排序不跟着设备语言环境漂**（`localizedStandardCompare` 会 —— 中文系统按拼音、英文系统退回码点序，同一份列表两种设备顺序不同；locale 已钉死为 zh-Hans）/ 同名项按 id 兜底（`sorted` 不保证稳定）/ 分段筛选「单聊」「群聊」不串项 / 搜索匹配**名字**与**最后一条正文**、**群预览也参与匹配**（用户找的是群里说过的那句话）/ 空白查询 = 不过滤 / **群与角色的置顶/免打扰分开存**（同一个键里会因为 id 撞号而互相带偏）、改群置顶不动角色置顶、两套键**必须不同** |
| `VoiceMessageTests` | 单聊语音消息（第 295 轮）：语音附件能从文件读出来 / **读不出来的文件 → nil**（不是造一个空附件）/ 落库 `type` = AUDIO、**正文空**、附件文件名在 linkString、读回时能认出是语音（type 写错的话重启后气泡退化成空方块）/ **空正文不进 FTS**（与图片、表情同一条口径）/ 预览文案是「[语音]」 |
| `ChatSubtitleTests` | 聊天标题「最近活跃」副行（第 275 轮）：刚刚 / 分钟 / 小时 / 天四档**逐级换单位**（不换会出现「最近活跃 1440 分前」）/ 一个月以上退回「最近活跃很久了」/ **时钟回拨导致的未来时间戳不能算出负数**（显示「刚刚」）/ 全档位扫描不得出现「-」或「0 分前」 |
| `GroupChatTests` | 群聊（第 276 轮；第 278 轮补名册下发）：成员 id 的 JSON 编解码往返（**顺序要保住**，它决定发言顺序）/ 坏 JSON 与混入非数字元素的容错 / 建群·改群·删群 / **删群必须连消息一起删**（`messages` 对 `chat_groups` 无外键，不删会留下永远出现在全局搜索里的孤儿）/ 删群不误伤别的群 / **群消息与单聊消息即使同 id 也互不串**（串了群消息会出现在某角色私聊里）/ **`senderId` 必须能读回来**（群里区分发言人的唯一依据）/ name map 的键必须是字符串（数字键会被 serde 拒绝、静默失效）/ **名册从库里现读并下发**（它曾写死 `nil`：群里角色互相看不见，而 812 个绿测试没一个发现）/ 只剩一人·群不存在·成员全被删 → `nil` 而不是空名单 / 三人组删掉一个后名册只含还在的人 / **群聊请求必须带 `group_id`、单聊绝不能带**（第 279 轮：它决定记忆归 `GROUP` 还是 `COMPANION`，写错不报错、只让群里的私房话混进某个角色的单聊记忆）/ 群聊未绑定 id 时给 `nil` 而不是 0 / 发言顺序轮转且不丢人、每人都会轮到开头 |
| `GroupPersistenceTests` | 群聊**真实落库**（第 276 轮）：建群后**换一个仓储实例**去读（同实例读到可能是缓存）/ 直接查表确认行在 / 群消息落进 `.group` 且**不串到 `.chat`** / 多个群按 `updatedAt` 倒序（同毫秒要显式错开）|
| `GroupChatMediaTests` | 群聊表情、图片与语音（第 280 / 294 轮）：表情**靠正文 `[id]` 认而不是靠 type**（表情落库 type 是 TEXT，只认 STICKER 的话群里永远显示 `[12]` 字面量）/ `[0]` 是合法 id、`[]`·`[abc]`·`[12`·`[[12]]`·句中的 `我买了[2]个` 都**不能**当表情 / 正文构造与解析往返一致 / **图片没有 `linkString` 时退回 `[图片]` 文字而不是空气泡**（旧行、备份丢文件都会到这一步）/ 小写 `image` 也认（备份来的老行）/ 空正文给可读占位而不是隐形气泡 / **附件落盘只有一份规则**：`img_` 前缀 + 扩展名跟随 + 字节写对；既无字节又无 URL 时返回 nil 而不是写 0 字节文件 / **第 294 轮**：AUDIO 分类（大小写容错、缺 link 退回 `[语音]`）、语音附件落盘 m4a、群消息删除连带附件文件 + 同回合 REASONING + FTS 且不误伤其他行、删不存在 id 无害 |
| `VoiceConversationTests` | 语音对话（第 276 轮）：**一次性朗读优先于默认关闭的全局开关**（按住说话就必须听到回复）/ 全局自动朗读仍照常工作 / 两者都没有则静默 / **历史没灌完·一次进来多条·正在朗读别的**三种门槛都挡住 / **一次性标记过门槛即消费**——即便这条是图片/表情不可朗读也不顺延（防下一轮打字回复突然出声）/ 被消费后第二轮不会外溢 |
| `MCPTests` | MCP 设置（第 289–294 轮）：配置 / 缓存 `app_meta` 往返与坏 JSON 兜底 / JSON-RPC 请求体形状 / JSON 与 SSE 响应解析（CRLF、多行 data）/ id 匹配与 error 映射 / inputSchema 归一化 / tools/call 文本拼接与 isError→`ok:false` / mock transport 完整握手（initialize → initialized → tools/list 翻页 → tools/call，含 Authorization、Mcp-Session-Id、MCP-Protocol-Version、Accept）/ 工具名清洗与 64 上限、撞名后缀、停用服务不出现 / 目录装配与 mcp 工具集可隐藏 / **第 294 轮**：单工具禁用名单持久化（刷新缓存不丢、清空删键、purge 清理）、`makeEntries` 过滤禁用工具且不占后缀名额、`sync` 关闭后定义与 handler 同时消失且调用返回未注册 |
| `CompanionReviewTests` | 对话回顾纯逻辑（第 293 轮）：按日分组（日期倒序、组内时间倒序）/ 分组标题（今天 / 昨天 / 同年 M月d日 / 跨年加年份）/ 搜索（大小写不敏感、去空白、匹配全文、空查询返回全部） |
| `VoiceCallTests` | 语音通话（第 290 轮）：流式按句朗读的切句 —— 完整句子与消费字符数 / 无标点不抢读半句 / 句末后引号跟着句子 / 小数 `1.0` 与 `example.com` 不拆、英文句点后接空白才拆 / 换行分段 / `remaining(after:)` 越界钳制 / 多次增量与一次切分结果一致 / 无标点整段兜底 |
| `ProactiveAutomationTests` | 角色主动留言·打开补发（第 277 轮）：**未启用/上次已补过不重复补** / 未到点补的是"昨天那次"而不是未来 / 到点后补今天那次 / 话题超 200 字拒绝 / **越界时分夹取**（25 点/-1 分会被 DateComponents 静默忽略→永不触发）/ **触发文本要求角色用自己口吻、不解释补发** / 空白话题不露"话题：" / **补发标注写明原本时刻 + "打开时补上"**（不说成本地推送）/ 跨天用日期而非"今天" |
| `GroupMembershipTests` | 群成员规则（第 278 轮）：**人数下限只有一处定义**（建群/加人/删人/发送闸门共用 `minimum` = 2）/ 只剩两人时不能再删 / 删人保住其余成员相对顺序 / **删不存在的 id 不报错**（连点两次的期望就是"他不在里面"）/ **合并绝不打乱顺序**（排一次序等于给老群重排发言顺序）/ 合并去重且**幂等**（重试不能造出重复 id）/ 校验放行两人、拦下一人 / 名册翻译**丢掉已被删除的角色**（否则发言顺序里多一个无名氏）/ 头像只给界面不进 name map / 删成员**真的落库**且读回来顺序不变 |

**失败说明什么**：
- 大量 `Cannot find 'X' in scope` → 第 3 步其实没成功，先修编译
- `SecuritySeedLoader` 相关失败 → test bundle 资源装载仍有问题（第 31 轮修过一次，可能不彻底）
- 金标向量失败 → **跨端不一致**，最严重，请把失败断言原文发回

## 5. 模拟器手动验证（功能冒烟）

```bash
# 先跑通 1–4，再手动开 app
open YuNian.xcodeproj   # 或第 3 步之后直接在模拟器里运行
```

按顺序验证，**每步的结果都回报**：

| # | 操作 | 预期 | 失败含义 |
|---|---|---|---|
| 1 | 启动 app | 自检面板显示 schema v45 / FTS 版本 / 默认伴侣 / 设备签名 | 启动崩溃 |
| 2 | 自检面板「数据层」 | `表/索引/外键` 计数非零，FTS 解析出 `fts4`/`fts5` | 引导逻辑问题 |
| 3 | 「伴侣」区 | 显示默认伴侣（小鱼）而非「缺失」 | `DefaultCompanionSeeder` 未生效 |
| 4 | 「凭证」区选 provider + 填 key，保存 | `credentials` 摘要变为「已配置」 | `setAPIKey` / `ensureActiveApiConfig` 失败 |
| 5 | 「进入对话」发一条消息 | 出现打字机效果，最终落地一条回复 | **核心链路**，见下 |
| 6 | 「记忆管理」 | 列表（可能为空）+ 计数 | — |
| 7 | 「技能库」 | 列出「内置聊天工具协议技能」，点进去能看到正文 | 第 39 轮的种子问题 |
| 8 | 「表情标签」区 | 显示标签数与具体标签（**全新安装下为空是正常的**，两端一致） | — |
| 9 | 「凭证」区换 provider 后保存 | `credentials` 摘要更新；对应 api_configs 行已写入 | 第 40 轮的缺口 |
| 10 | 「凭证」区点「测试连接」 | 显示「连接成功」或带原因的失败文案 | `ApiProbe.testOpenai/Anthropic` 未接（第 94–96 轮补的） |
| 11 | 「凭证」区点「拉取模型列表」 | 列出模型名（可选中复制）；服务端不支持 `/models` 时会说明 | `ApiProbe.fetchModels`（第 95 轮） |
| 12 | 「备份导入」 | 选 `.lybk` 文件 → 输密码 → 看到「导入成功 + 各分区条数」 | V8 整条链（第 121 轮补 UI）；密码错时会明确说「解密失败」而非空响应 |

**第 5 步是重点**。它一次验证：orchestrator 注入、settings/credentials 下发、
`load_companion`、历史清洗、LLM 请求、SSE 流式、`emit_bubble` 协议。
失败时请回报：自检面板当时的 `settings` / `credentials` 摘要截图，
以及界面上的错误文本（`ChatView` 会把 Rust 的错误显示出来）。

**第 5 步若涉及「打开网页 / 发通知」**（模型调用 `device_open_url` / `device_notify`）：
这两个工具用信号量把 iOS 的异步 API 桥接成同步返回值。
**若出现约 10 秒卡顿，就是这个桥接的死锁假设不成立** ——
详见 `DeviceTools.swift` 的注释，请把卡顿时长回报。

## 6. 回报的最小信息集

如果回合行为异常（该回复时没回复、回了一半、工具没执行），
**先看设备日志里的 `agent.stream` 与 `agent.tool` 分类** ——
`AgentStreamSinkImpl` / `AgentToolHostImpl` 已用 `os.Logger` 打了关键节点。

若仍无法定位，在 `ChatSession.send` 的 `runTurnStream` 返回处临时加一行：

```swift
log.error("turn outcome: \(String(describing: outcome))")
```

（`roundsUsed` / `finishedReason` / `error` 三个字段足够定位多数问题。）

⚠️ **这不是完整方案**：Android 侧每回合会写一条 `agent_dispatch_log`
（含 provider/model/起止时间/工具调用明细/事件流），iOS 侧尚未移植 ——
见 `docs/turn-path-parity.md` 第 91 轮的记录与理由。

## 6.1 真机上"界面被裁 / 位置不对"怎么查（第 224 轮沉淀）

**先记住一条**：本地没有 Mac / 模拟器，`idevicescreenshot` 又依赖 Developer Disk Image
（DDI 没常驻挂载，报 `Could not start screenshotr service`）；
但 **`idevicesyslog` 是通的，不需要 DDI** —— 所以让视图自己把几何报出来。

```bash
# ① 临时给可疑容器挂探针（View 扩展，几十行，见本轮提交历史）
#    List { ... }.ynProbe("list-sessions")
# ② 装到真机后抓日志（App 需在前台）
sudo -u dev -H bash /mnt/d/Project/YuNian-iOS-localtools/shot.sh   # 抓屏（需 DDI，常常不可用）
& wsl.exe -d Arch -u root -- bash -c \
  "timeout 600 idevicesyslog 2>&1 | grep --line-buffered -E 'probe |geometry idiom'"
```

判读（**宽度与全局原点是关键**）：

| 日志 | 含义 |
|---|---|
| `size=402x623 globalOrigin=0,168` | 正常（402 = 屏幕宽） |
| `size=520x623 globalOrigin=-59,168` | ✗ 容器被撑宽并居中 → 左右各裁 59pt |
| `origin.x` 为负但宽度正常 | ✗ 被推偏（对齐 / padding 问题） |

App 启动时还会自动打一行 `geometry idiom=… screenBounds=… windowFrame=… safeArea=…`，
用来先排除"窗口比屏幕宽 / 整屏缩放"这类系统级原因。

> 实战结论（第 224 轮的真实事故）：**"系统控件正常、内容被裁"= 容器被撑宽的指纹**。
> 那次根因是画布的光源写了固定 `520×520` 并放在与内容并列的 `ZStack` 里
> —— 见 `DESIGN.md` §3.2。


如果只能回报一样东西，**回报第 3 步的前 20 个编译错误**。

如果全部通过，请回报：
1. `xcodebuild -version` 输出
2. 每个步骤的退出码
3. 第 5 步的结果（哪怕失败 —— 错误文本）
4. `xcodebuild test` 的 `Test Suite 'All tests' ... executed N tests, with 0 failures`
   那一行

---

## 附：已知的、**预期内**的告警（不要当成新问题）

- `DEAD_CODE_STRIPPING: NO` 与 `-lc++` 是为 Rust 静态库刻意设置的
- `SecureEnclave` 在模拟器上显示「软件回退」—— 模拟器没有 SE，正常
- 「表情标签」为空 —— 第 42 轮确认这是全新安装的正常状态
- 领域工具未注入（模型没有记忆/技能之外的领域工具）—— 已记录缺口，不影响上述步骤
- 编译期的 `Sendable` / 并发警告 —— `minimal` 严格度下预期出现
