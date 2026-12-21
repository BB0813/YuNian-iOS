# 予念 iOS · 设计系统

> **这份文档对代码有约束力。** 与它冲突的实现一律视为 bug。
> 修改本文件 = 修改设计决策，必须连同 CHANGELOG 一起提交。
>
> **冲突时以 [`APPLE-DESIGN-CONSTRAINTS.md`](APPLE-DESIGN-CONSTRAINTS.md) 为准。**

---

## 0. 现行方针（v6「墨与紫」）

> **系统原生骨架 + 一条冷紫识别线。**

骨架（列表、分组、导航、材质、字体、无障碍）全部交给系统；
予念只留三样自己的东西：**一张带色度的画布**、**一个品牌 tint**、
**聊天气泡与抽屉这两处系统没有的面**。

### 三条硬规则

1. **能用系统组件就不自绘。** 列表 `List(.insetGrouped)`、导航 `NavigationStack`、
   标签 `TabView`、搜索 `.searchable`、弹层 `.sheet`、确认 `.alert`、
   空态 `ContentUnavailableView`。
2. **颜色用系统语义色。** `systemGroupedBackground` / `label` / `separator` /
   `systemRed`…… 浅色深色由系统切换，不维护两套手写值。
3. **必须自绘的那几样，全 App 只有一份实现。** 见 §5 组件清单。

### 自有身份线（只有这四样）

| 允许的自有 | 具体 | 为什么必须自有 |
|---|---|---|
| 画布 | `canvasTop → canvasBottom` 的冷紫渐变 | 系统没有"画布"这一层；纯分组灰会让整屏没有一个亮面 |
| 页面标题 | `YNPageHeader`（kicker + 大标题 + 副标题） | 系统大标题做不到 kicker 与副标题 |
| 品牌 tint | `brandAccent`，只用于可点元素 | App 允许有自己的 tint |
| 气泡与抽屉 | 圆角气泡、面板渐变 + 投影 | 聊天与抽屉是产品的核心场景，系统没有对应组件 |

**不在此表里的，一律用系统组件与系统语义色。**

### v6 相对 v5 改了什么（以及为什么）

| 改动 | 原因 |
|---|---|
| 删掉所有 `Font.system(size:)` 固定字号（含 `YNTheme.Display`） | **T1**：固定字号破坏动态字体 |
| 删掉所有 `weight(.light)`，**包括页头大标题** | **T2** 禁止 Light/Thin/UltraLight，无例外。v5 给自己开的"显示级例外"与硬约束冲突，按 §9 取消 |
| `accentSoft` 从运行时 `opacity` 改成**不透明动态色** | 反模式 6；且 opacity 在增强对比度下不可控 |
| 新增 `YNTheme.Size` 尺寸 token | v5 只有间距与圆角，头像尺寸在三个页面各写一个数（44 / 40 / 30 / 26 / 28 散落） |
| 新增 `Motion.enter(reduceMotion:)` | v5 由十几个调用点各写一遍 `reduceMotion ? nil : …` |
| 抽出 `YNRow` / `YNIconTile` / `YNBadge` / `YNOptionRow` / `YNToast` / `YNInlineNotice` / `YNReasoningBlock` / `YNNoticeSection` / `YNChatSkeleton` | v5 的问题是"同一件事在十几个文件里各写一遍"，不是"自绘太多" |
| 抽出 `ynPage(anchor:)` / `ynListCanvas()` / `YNPageHeaderRow` | 三十多个页面各写一遍四行外壳，漂移是必然的（漏 `.scrollContentBackground`、漏锚点、tint 不一） |
| 删除 `Views/YNSettingsRow.swift` | 它与 `Theme/YNPrimitives.swift` 里的实现重名重复；合并到 Theme |
| 删除 `MeView` 的第二份 `profileCard(_:)`、`versionText`、`diagnosticSummarySection` | 同一张卡的两份实现 / 同一段版本号格式的两份 / 25 行从未渲染的 UI |

### 被废弃的做法（不要再引入）

| 已废弃 | 原因 |
|---|---|
| 暖夜画布（渐变 + 双光源 + 颗粒） | 系统 App 没有画布；渐变与系统底色混色发脏 |
| 手写两套色板（紫罗兰 + 蜜琥珀） | 与系统控件并置必然"不像 iOS" |
| 圆角方形头像 + 径向光晕 | 系统用圆形头像，无光晕 |
| 空态的渐变圆形光晕 | 系统用大号 SF Symbol + hierarchical |
| 行内胶囊状态标签 | 胶囊留给真正的按钮；标签用 `YNBadge(.tag)` = quaternary 底 + 4pt 圆角 |
| 把卡片色降透明度当次要块 | 叠在系统底色上混出脏色，应用 `tertiarySystemFill`（即 `Palette.fill`） |
| 自定义投影做层次 | 系统靠 `systemGroupedBackground` 与卡片色差分层次 |
| 提示条用胶囊 / 三种圆角 | 提示条不是按钮；全 App 只有 `YNToast` 一种形状 |
| 页面里手写 `.listStyle + .scrollContentBackground + .background(YNCanvas) + …` | 用 `ynPage(anchor:)` / `ynListCanvas()` |
| 页面里手写 `YNPageHeader(...).listRowSeparator(.hidden)…` | 用 `YNPageHeaderRow` |

---

## 1. 色彩

### 1.1 系统语义色映射

| 用途 | 系统色 |
|---|---|
| 页面底色 | `systemGroupedBackground` |
| 卡片 / 行 / 气泡底 | `secondarySystemGroupedBackground` |
| 面中之面 | `tertiarySystemGroupedBackground` |
| 次要块（思考过程 / 内联提示） | `tertiarySystemFill`（`Palette.fill`） |
| 分隔线 | `separator` |
| 主文字 | `label` |
| 次级文字 | `secondaryLabel` |
| 三级文字 | `tertiaryLabel` |
| 成功 / 警告 / 危险 | `systemGreen` / `systemOrange` / `systemRed` |
| 画布渐变 | `canvasTop` `#ECE8F7` → `canvasBottom` `#F5F2FB`（深色 `#13121A` → `#0B0A0F`） |
| 用户气泡 | `userBubble` `#332E3E`（深色 `#665E80`）—— 深色中性，不是品牌紫 |
| 未读 | `brandAccent` **实心圆点**（8pt）+ 名字 semibold，两者同时出现 |

**全部由 `UIColor` 动态解析**：浅色、深色、增强对比度、降低透明度
都由系统处理，代码里不判断 `colorScheme`。

### 1.2 品牌色

| token | 浅色 | 深色 | 用途 |
|---|---|---|---|
| `brandAccent` | `#7C5CE6` | `#A98CFA` | 可点元素、选中态、主按钮 |
| `accentSoft` | 品牌 × 白 12% | 品牌 × 深底 22% | 图标块底、选中行底、命中高亮（**不透明**） |
| `accentFaint` | 品牌 × 白 6% | 品牌 × 深底 12% | 极轻提示底 |

深色下提亮一档 —— 同一饱和度在深底上会显得发暗。
`accentSoft` / `accentFaint` 在 `UIAccessibility.isDarkerSystemColorsEnabled`
时多混一档，保证浅底上仍能分辨。

### 1.3 对比度

系统语义色已按 Apple 的对比度标准校准（正文 ≥ 4.5:1）。
自定义的 tint 在浅色下对白字约 5.7:1，达标。

**状态不得只靠颜色传达**（HIG T6）：未读 = 圆点 + 名字加粗；
错误 = 红色 + 图标 + 文字；内联提示 = `YNInlineNotice`（图标 + 文字）。

---

## 2. 字体

全部使用**系统语义字号**（HIG 原文数据，见 `APPLE-HIG-DATA.md`）：

| 样式 | 字号 / 行高 | 字重 |
|---|---|---|
| Large Title | 34 / 41 | Regular（强调 Bold） |
| Title 1 | 28 / 34 | Regular |
| Title 2 | 22 / 28 | Regular |
| Title 3 | 20 / 25 | Regular |
| Headline | 17 / 22 | **Semibold** |
| Body | 17 / 22 | Regular |
| Callout | 16 / 21 | Regular |
| Subhead | 15 / 20 | Regular |
| Footnote | 13 / 18 | Regular |
| Caption 1 | 12 / 16 | Regular |
| Caption 2 | 11 / 13 | Regular |

**规则**

- iOS 正文默认 17pt，最小 11pt。
- **禁止 `Font.system(size:)` 排任何文字**（**T1**）。v6 起仓库里已无一处。
  图标块里的 SF Symbol 用语义字号 + `@ScaledMetric` 封顶 1.5×。
- **禁止 Light / Thin / UltraLight**（**T2**）。**v6 起没有例外** ——
  v5 曾允许"显示级大标题用细体"，那与 `APPLE-DESIGN-CONSTRAINTS.md` 冲突，
  按该文档 §4 取消。页头大标题用 `.largeTitle`（34pt Regular）。
- 层级靠**字重 + 字号 + 颜色**三者配合，不只靠颜色。
- 动态字体自动生效；大字号下改纵向堆叠、减少列数、保持层级。

---

## 3. 布局与间距

### 3.1 间距（4pt 基网）

| token | 值 | 用途 |
|---|---|---|
| `xs` | 4 | 图标与紧邻文字 |
| `sm` | 8 | 同组元素 |
| `md` | 12 | 行内边距 |
| `lg` | 16 | 页面左右边距 |
| `xl` | 20 | 卡片内边距 |
| `xxl` | 28 | 区块之间 |
| `section` | 40 | 大区块之间 |
| `hairline` | 0.5 | 分隔线 |

### 3.2 尺寸（v6 新增 —— 头像只有一个尺寸族）

| token | 值 | 用途 |
|---|---|---|
| `avatarRow` | 44 | 列表行头像（会话 / 通讯录 / 群成员） |
| `avatarDrawer` | 30 | 抽屉里的头像 |
| `avatarSpeaker` | 26 | 聊天页说话人头像 |
| `avatarProfile` | 60 | 设置页顶部个人卡 |
| `avatarHero` | 72 | 新会话开场 |
| `iconTile` | 34 | 列表行图标块 |
| `iconTileCompact` | 30 | 抽屉图标块 |
| `hitTarget` | 44 | 最小命中区 |
| `unreadDot` | 8 | 未读圆点 |
| `rowSeparatorLeading` | 16+44+12 = 72 | 分隔线从文字列起笔 |

**任何页面要用这些尺寸，都从 `YNTheme.Size` 取，不要写字面量。**

### 3.3 圆角

| token | 值 | 用途 |
|---|---|---|
| `container` | 10 | 卡片、弹层（与系统 insetGrouped 一致） |
| `tile` | 8 | 图标块 |
| `tag` | 4 | 行内标签 |
| `button` | 12 | 主按钮 |
| `search` | 10 | 搜索框 |
| `bubble` | 18 | 聊天气泡（单聊与群聊同一个值） |
| `bubbleTail` | 5 | 气泡尾巴角 |
| `bubbleImage` | 14 | 气泡内的图片 |
| `notice` | 12 | 内联提示块 / 思考过程 / Toast |
| `composer` | 20 | 输入框 |

**卡片圆角不超过 16**；所有圆角用 `.continuous`。

### 3.4 命中区

**44×44pt 最小**（HIG C4）。裸图标按钮必须加 `.contentShape(Rectangle())`，
否则命中区只有图标本身。

---

## 4. 材质

**内容层禁止玻璃**（HIG："Don't use Liquid Glass in the content layer."）。

| 层 | 允许的材质 |
|---|---|
| 导航栏 / 标签栏 | 系统自动（Liquid Glass） |
| 输入栏 | `.bar` 材质 + 顶部 0.5pt `separator`（单聊与群聊同一套） |
| Toast | `.regularMaterial` + `Radius.notice` |
| 内容层（列表、卡片、气泡） | 实色（系统语义色） |

`.bar` 会随下方内容做模糊，并自动响应 Reduce Transparency ——
自绘半透明色块做不到这一点。

---

## 5. 组件清单（v6）

> **规则：下面这些，全 App 只有一份实现。** 页面只组装，不许再写一份。

| 组件 | 文件 | 用它替代什么 |
|---|---|---|
| `YNCanvas` | `Theme/YNCanvas.swift` | 全 App 唯一带色度的面 |
| `YNRow` | `Theme/YNPrimitives.swift` | **全 App 唯一的行语言**（设置行 / 头像行 / 会话行 / 通讯录行） |
| `YNIconTile` | 同上 | 三处各写一遍的"图标 + 品牌浅底方块" |
| `YNBadge` | 同上 | 描边标签、纯文字徽标、胶囊标签（`.plain` / `.tinted` / `.tag`） |
| `YNUnreadDot` | 同上 | 未读圆点（含基线对齐） |
| `YNOptionRow` | 同上 | 七八个页面各写一遍的单选行 |
| `YNEmptyState` | 同上 | 包系统 `ContentUnavailableView`（v5 自绘版用 52pt 细体，违反 T1/T2） |
| `YNCard` | 同上 | 内容面容器 |
| `YNSettingsRow` / `YNAvatarRow` | 同上 | `YNRow` 的固定形状，保留旧调用点 |
| `YNPageHeader` / `YNPageHeaderRow` / `ynNavAnchor` | `Views/YNPageHeader.swift` | 页头 + 导航栏锚点 |
| `ynPage(anchor:)` | `Theme/YNPage.swift` | 三十多个页面各写一遍的四行外壳 |
| `ynListCanvas()` | 同上 | 导航标题必须常显的页面（群设置）的外壳 |
| `YNToast` / `.ynToast(_:)` | 同上 | 会话列表 / 聊天 / 群聊三种形状的提示条 |
| `YNInlineNotice` | 同上 | 聊天流里的失败提示 |
| `YNReasoningBlock` | 同上 | 思考过程（过程态与已落地两份实现合并） |
| `YNNoticeSection` | 同上 | 十七个页面各写一遍的"结果提示行" |
| `YNChatSkeleton` | 同上 | 聊天页骨架屏 |
| `CompanionAvatar` | `Views/ChatView.swift` | 圆形头像（唯一形状） |

### 5.1 页面外壳

```swift
// 二级页（有页头 + 滚走后页名接管导航栏）
List { … }
    .ynPage(anchor: "页名")

// 导航标题必须常显的页面（群设置）
List { … }
    .ynListCanvas()
    .navigationTitle("群设置")

// 页头（带 List 行修饰符）
YNPageHeaderRow(kicker: "AI 能力", title: "提示词缓存", subtitle: "…")
```

### 5.2 行语言

```swift
YNRow(leading: .avatar(url:…, name:…, size: YNTheme.Size.avatarRow),
      title: …, subtitle: …,
      titleWeight: showsUnread ? .semibold : .regular,   // 未读 = 圆点 + 加粗
      titleSymbols: ["pin.fill"],                        // 行状态小图标
      subtitleLineLimit: 1,
      topTrailing: 时间,
      trailing: .unread / .text("N 条") / .badge(…) / .checkmark)
    .ynRowSeparator()   // 分隔线从文字列起笔
    .ynRowInsets()      // 统一内边距
```

### 5.3 聊天页（唯一自绘的部分）

| 元素 | 做法 |
|---|---|
| 用户气泡 | `userBubble` 深色底 + 白字（不是品牌紫：满屏紫气泡太吵，深色=我说的那一边） |
| 角色气泡 | `secondarySystemGroupedBackground` 底 + `label` 字 + `Elevation.bubble` |
| 气泡圆角 | 18，尾巴角 5（仅同组最后一条） |
| 气泡最大宽度 | 约屏宽 75%（`appearance.width` 可调） |
| 思考过程 | `YNReasoningBlock`：`tertiarySystemFill` 底 + `.caption` + 三级色 |
| 输入栏 | `.bar` 材质 + 顶部分隔线（单聊群聊一致） |
| 骨架屏 | `YNChatSkeleton`（主色 7% 透明度，不是卡片色） |
| 失败提示 | `YNInlineNotice`（内联，不弹窗） |

---

## 6. 动效

| 场景 | 曲线 |
|---|---|
| 状态切换 | `spring(response: 0.35, dampingFraction: 0.85)` |
| 元素进出 | `easeOut(0.25)` |
| 列表入场 | 只给首屏第一组，步进 0.03s，上限 0.24s |

**尊重 Reduce Motion**：用 `YNTheme.Motion.enter(reduceMotion)`
（为真时返回 `nil`，`withAnimation(nil)` 即直接终态）——
不要在每个调用点再写一遍三元表达式。

---

## 7. 屏幕清单与验收

每一屏都要过这张表：

- [ ] 用系统组件，没有自绘列表/卡片/按钮
- [ ] 颜色全部来自系统语义色（除品牌 tint / 画布 / 用户气泡）
- [ ] 字号用语义字号，**无 `Font.system(size:)`、无 Light/Thin**
- [ ] 头像与图标块尺寸来自 `YNTheme.Size`
- [ ] 页面外壳用 `ynPage(anchor:)` / `ynListCanvas()`，页头用 `YNPageHeaderRow`
- [ ] 命中区 ≥ 44pt
- [ ] 深色模式正常（不是把浅色反相）
- [ ] 大字号下布局不破（纵向堆叠、不截断）
- [ ] 空态有出路
- [ ] Reduce Motion / Reduce Transparency 下可用
- [ ] 没有胶囊状态标签、没有自造光晕、没有渐变装饰

### 7.1 全 App 级的五条硬约定

单屏看不出，两屏并排就露馅 —— 这五条必须**所有页面一致**：

1. **头像只有一个尺寸族**：`YNTheme.Size.avatarRow / avatarDrawer / avatarSpeaker`。
   同一个角色在三处不能是三张不同大小的脸。
2. **头像只有一种形状**：圆形。圆角方块只允许出现在"图标"上，不允许出现在人身上。
3. **列表只有一种行语言**：`YNRow` + `.ynRowSeparator()` + `.ynRowInsets()`。
   禁止某张列表单独用卡片、另一张用裸行。
4. **导航栏必须有锚点**：任何**可滚动**的页面，内容里那行大字滚走之后，
   页名要在导航栏里接上（二级页用 `ynPage(anchor:)`）。
   静止时不显示 —— 导航栏与内容里同时出现同一个页名是"标题写两遍"，是 bug。
   已经用 `.navigationTitle(真实页名)` 常显的页面（群设置）不叠加锚点。
5. **时间是同一件事，只有一种写法**：同一个消息时间点，不管出现在聊天分隔线
   还是搜索结果行，都必须走 `MessageTimeFormat.label(for:)` —
   今天 / 昨天 / 今年只写月日 / 跨年才带年，时间恒为 24 小时制。

| # | 屏幕 | v6 状态 |
|---|---|---|
| 1 | 会话列表 | ✅ 行改 `YNRow`（头像 44）、分隔线与内边距统一、Toast 统一 |
| 2 | 通讯录 | ✅ 行改 `YNRow`、页头 `YNPageHeaderRow` |
| 3 | 我 | ✅ 删掉重复的 `profileCard` / `versionText` / `diagnosticSummarySection`、页头统一 |
| 4 | 聊天 | ✅ 思考过程 / 骨架 / 失败提示 / Toast 全部收进共用组件；固定字号与浅色点已清 |
| 5 | 群聊 / 群列表 / 群设置 | ✅ 气泡圆角与投影、输入栏材质、空态、Toast 与单聊统一 |
| 6 | 抽屉「走廊」 | ✅ 图标块改 `YNIconTile`、投影走 `Elevation.drawer`、固定字号已清 |
| 7 | 全局搜索 | ✅ 「群」标签改 `YNBadge(.tag)`（不再自绘描边） |
| 8 | 二级页（21 个） | ✅ 全部接 `ynPage(anchor:)` + `YNPageHeaderRow` + `YNNoticeSection` |

---

## 8. 反模式（明令禁止）

1. 除 `YNCanvas` 之外的自造画布 / 渐变 / 光源 / 颗粒
2. 手写色板（包括"暖色第二强调"）；画布与用户气泡两项 token 除外，见 §0
3. 圆角方形头像（头像**一律圆形**）、头像光晕
4. 空态的渐变圆形装饰、自绘空态（用 `YNEmptyState` / `ContentUnavailableView`）
5. 行内胶囊标签（用 `YNBadge`）
6. 用透明度伪造层级（应用系统 fill / `accentSoft`）
7. 自绘阴影做层次（应用系统背景色差）；例外是抽屉面板、气泡与输入栏的轻投影
8. 内容层用玻璃
9. 渐变文字、侧边彩条
10. 固定字号排文字（`Font.system(size:)`）、Light/Thin 字重
11. **在页面里重复实现 §5 已有的组件**（新写一份图标块 / 单选行 / 提示条 / 页头外壳）
12. 提示条用胶囊

---

## 9. 与其它文档的关系

| 文档 | 回答的问题 |
|---|---|
| **本文档** | 本产品要什么 —— 在 Apple 约束内的自主决策 |
| [`APPLE-DESIGN-CONSTRAINTS.md`](APPLE-DESIGN-CONSTRAINTS.md) | Apple 允许什么、要求什么 —— 不可协商 |
| [`APPLE-HIG-DATA.md`](APPLE-HIG-DATA.md) | 从 developer.apple.com 抓取的官方数值（字号阶梯、材质规则） |

**冲突时以 `APPLE-DESIGN-CONSTRAINTS.md` 为准。**
v5 的"显示级大标题允许细体"就是一条被本文档 §2 取消的产品偏好。

---

## 变更记录

| 版本 | 轮次 | 改了什么 | 为什么 |
|---|---|---|---|
| **v6「墨与紫」** | 本轮 | 取消细体例外与全部固定字号；新增 `Size` token；`accentSoft` 改不透明；抽出 10 个共用组件与 2 个页面外壳修饰符；删掉 `Views/YNSettingsRow.swift` 与三处重复/死 UI | v5 的文档与实现互相打脸（文档写着"禁止渐变与投影"，代码里全是），且同一件事在十几个文件里各写一遍 —— 三张列表各长各的样、提示条三种形状、图标块三套尺寸。**根因不是缺组件，是组件没有被强制收口** |
| v5「锚点」 | 第 285 轮 | 二级页在页头滚走后把页名接进导航栏；同时把栏底色打开 | D9：二级页滚动后只剩一个返回按钮，用户失去"我在哪"的锚点 |
| v4「细节」 | 第 284 轮 | 承认一条自有身份线（画布 / 页头 / 气泡 / 抽屉）；补「头像一形状一尺寸」「列表一种行语言」两条硬约定 | 前几轮改完代码没回写文档，文档与实现互相打脸 |
| v3「系统原生」 | 第 260 轮 | 全面改为系统语义色与系统组件；废弃暖夜画布、自造色板、光晕头像、胶囊标签、自造阴影 | 用户反馈「根本到不了 iOS 真实的美感」 |
| v2「暖夜」 | 第 220 轮 | 内容面改暖灰、新增暖色第二强调、恢复双光源画布 | 当时反馈「单调 / 无聊 / 没有使用欲望」 |
