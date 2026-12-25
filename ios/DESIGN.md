# 予念 iOS · 设计系统（v7）

> **这份文档对代码有约束力。** 与它冲突的实现一律视为 bug。
> 修改本文件 = 修改设计决策，必须连同 CHANGELOG 一起提交。
>
> **冲突时以 [`APPLE-DESIGN-CONSTRAINTS.md`](APPLE-DESIGN-CONSTRAINTS.md) 为准。**
>
> **每条「为什么」都能追到 Apple 原文**：见 [`_apple-docs/hig-2026-12-25.md`](_apple-docs/hig-2026-12-25.md)
> （31 页 HIG 抓取 + 62 条逐字引文，由 `ios/Tools/fetch_hig.py` 生成，可重跑复核）。
> 本文档里形如 `HIG tab-bars Q1` 的标记即指向那份摘要的条目。

---

## 0. 现行方针（v7「系统原生 · 一条松石青识别线」）

> **骨架 100% 交给系统；自有面只剩三样。**

列表、分组、导航、标签栏、工具栏、材质、字体、无障碍 —— 全部交给系统。
予念自己只保留三样东西：

| 自有面 | 是什么 | 为什么必须自有 |
|---|---|---|
| **一条识别色** | 松石青 `accent` 色族（浅 / 深 / 增强对比各一套） | App 允许有自己的 tint；系统没有"我们的颜色" |
| **聊天气泡** | 用户气泡 = accent 底白字；对方气泡 = 中性灰底 | 聊天是本产品的主场景，系统没有对应组件 |
| **设置行图标块** | `YNIconTile`：accent 符号压在 accentSoft 底上 | 系统设置行的图标块不是系统提供的 |

**不再有的东西**（v6 有、v7 删）：自绘画布渐变、自绘页头、自绘「走廊」抽屉、浮动 toast、首屏错峰入场动画、App 内外观/字号开关、第二个强调色（`warm`）。

### 0.1 三条硬规则

1. **能用系统组件就不自绘。** 列表 `List(.insetGrouped)`、导航 `NavigationStack`、
   标签 `TabView`、搜索 `.searchable`、弹层 `.sheet`、确认 `.alert` /
   `.confirmationDialog`、空态 `ContentUnavailableView`、页面大标题 `.navigationTitle` + `.large`。
2. **颜色用系统语义色；自定义色只有 accent 一族。**
   `systemGroupedBackground` / `label` / `separator` / `systemRed`……
   浅色深色由系统切换，不维护两套手写值（见 §1）。
3. **必须自绘的那几样，全 App 只有一份实现**（见 §5）。

### 0.2 v7 相对 v6 改了什么（以及为什么）

| 改动 | 依据 |
|---|---|
| 删 `YNCanvas` 冷紫渐变铺满 24 处 | HIG dark-mode Q1「Prefer the system background colors.」+「Using a custom background color can make it harder for people to perceive these system-provided visual distinctions.」 |
| 删自绘页头 `YNPageHeader` + 导航锚点 `YNNavAnchor`（30 处） | HIG toolbars Q1「Use a large title to help people stay oriented as they navigate and scroll. By default, a large title transitions to a standard title as people begin scrolling the content…」 |
| 删自绘抽屉「走廊」 | HIG sidebars Q1「Consider using a tab bar first.」+ popovers Q1「Avoid displaying popovers in compact views.」 |
| 品牌色从冷紫 `#7C5CE6` 换成松石青 `#0B534D` | v6 浅色 tint 实测只有 4.15:1（不达 4.5:1）、深色 6.33:1（不达 T5 的 7:1）；且 PRODUCT.md 明列「紫色泥浆」为反参考 |
| 删 App 内「外观与字号」页 | HIG dark-mode Q2「Avoid offering an app-specific appearance setting.」 |
| 删自动消失的 `YNToast` 浮动提示 | HIG accessibility Q1「Minimize use of time-boxed interface elements. … Prefer dismissing views with an explicit action.」 |
| 删首屏列表错峰入场动画 | HIG motion Q1「In apps, generally avoid adding motion to UI interactions that occur frequently.」 |
| 删第二个强调色 `warm` / `warmSoft` | HIG branding Q1「Apply your app's accent color judiciously. … Minimize its use on controls」 |
| 群聊并入「消息」列表（不再是抽屉里的独立入口） | HIG sidebars Q1（同上）；抽屉删除后群聊需要新入口 |
| 首个标签从「予念」改成「消息」 | HIG toolbars Q5「Don’t title windows with your app name.」（弱理由，属命名偏好）；tab-bars 只要求单词标签 |
| 单聊 / 群聊共用一套气泡与输入栏 | v6 两套并行实现（`ChatView` 1954 行 / `GroupChatView` 1074 行）是"同一契约两处维护"的典型 |

### 0.3 被废弃的做法（不要再引入）

| 已废弃 | 原因 |
|---|---|
| 暖夜画布 / 冷紫画布（任何全屏自绘渐变） | HIG dark-mode Q1 |
| 自绘页头 + 导航栏锚点 | HIG toolbars Q1/Q2 |
| 自绘抽屉 / 走廊 | HIG sidebars Q1、popovers Q1 |
| 浮动自动消失的 toast | HIG accessibility Q1 |
| 首屏逐个入场动画 | HIG motion Q1 |
| App 内浅色/深色/字号开关 | HIG dark-mode Q2 |
| 第二个强调色（`warm`）与手写两套色板 | HIG branding Q1、color Q3 |
| 紫色 tint | v6 实测不达标 + PRODUCT.md 反参考 |
| 圆角方形头像 + 头像光晕 | 系统头像一律圆形 |
| 空态的渐变圆形装饰 | 系统 `ContentUnavailableView` |
| 行内胶囊标签 | 胶囊留给真正的按钮 |
| 气泡投影 / 卡片投影 | 系统靠背景色差分层（§8 反模式 7） |
| 运行时 `.opacity()` 伪造层级 | 一律用不透明动态色（§1.4） |
| `Font.system(size:)` 与 Light/Thin 字重 | HIG typography Q1/Q2、T1/T2 |

---

## 1. 色彩

### 1.1 系统语义色映射

| 用途 | 系统色 |
|---|---|
| 列表页底 | `systemGroupedBackground` |
| 卡片 / 行底 | `secondarySystemGroupedBackground` |
| 面中之面 | `tertiarySystemGroupedBackground` |
| 次要块（思考过程 / 内联提示） | `tertiarySystemFill` |
| 聊天页底 | `systemBackground` |
| 对方气泡底 | `systemGray5` |
| 分隔线 | `separator` |
| 主文字 | `label` |
| 次级文字 | `secondaryLabel` |
| 三级文字 | `tertiaryLabel` |
| 成功 / 警告 / 危险 | `systemGreen` / `systemOrange` / `systemRed` |
| accent | 见 §1.2 |

**全部由 `UIColor` 动态解析**：浅色、深色、增强对比度、降低透明度都由系统处理，代码里不判断 `colorScheme`。

### 1.2 accent 色族（唯一的自定义色）

松石青，色相 175°（`hue 175`，与系统 `systemGreen` 140°、`systemTeal` 190° 都拉得开，
避免"又是绿色"或"又是青色"的系统既视感）。

| token | 浅色 | 深色 | 增强对比浅 | 增强对比深 |
|---|---|---|---|---|
| `accent`（文字 / 符号 / 选中态 / 链接） | `#0B534D` | `#4FD1C5` | `#05413C` | `#99F6E4` |
| `accentFill`（实底 + 白字：主按钮 / 用户气泡） | `#0B534D` | `#0D6059` | `#05413C` | `#0D6059` |
| `accentSoft`（不透明浅底：图标块 / 选中行底 / 定位高亮） | `#E2EAEA` | `#274443` | `#CFDBDA` | `#486964` |

`accentSoft` 的配方：`accent` 按 12% 混进**所在行底**（浅色 `#FFFFFF` / 深色 `#1C1C1E`），
增强对比时比例 ×1.6。**不透明**——运行时 `.opacity()` 在增强对比度下不可控，且它与
系统 `fill` 混出来的脏色无法预测。

### 1.3 对比度实测（WCAG 公式，sRGB，非估计）

| 组合 | 实测 | 要求 | 结论 |
|---|---|---|---|
| `accent` 浅 `#0B534D` / 分组底 `#F2F2F7` | **7.98** | ≥ 7:1（HIG dark-mode Q3「strive for 7:1」） | ✅ |
| `accent` 浅 / 卡片 `#FFFFFF` | **8.90** | ≥ 7:1 | ✅ |
| `accent` 深 `#4FD1C5` / 纯黑 `#000000` | **11.26** | ≥ 7:1 | ✅ |
| `accent` 深 / 卡片 `#1C1C1E` | **9.12** | ≥ 7:1 | ✅ |
| `accent` 深 / 抬升面 `#2C2C2E` | **7.47** | ≥ 7:1 | ✅ |
| `accent` 高对比浅 `#05413C` / 分组底 | **10.30** | 显著高于常规档 | ✅ |
| `accent` 高对比深 `#99F6E4` / 纯黑 | **16.66** | 显著高于常规档 | ✅ |
| `accentFill` 浅 `#0B534D` + 白字 | **8.90** | ≥ 7:1（T5 深色正文口径，浅色同取严） | ✅ |
| `accentFill` 深 `#0D6059` + 白字 | **7.41** | ≥ 7:1（T5） | ✅ |
| `accentFill` 高对比浅 `#05413C` + 白字 | **11.49** | ≥ 7:1 | ✅ |
| `accentSoft` 浅 `#E2EAEA` 上压 `accent` 符号 | **7.29** | ≥ 3:1（非文字图形） | ✅ |
| `accentSoft` 深 `#274443` 上压 `accent` 符号 | **5.65** | ≥ 3:1 | ✅ |
| `accentSoft` 高对比浅 `#CFDBDA` / 深 `#486964` 上压 `accent` | **8.10** / **4.79** | ≥ 3:1 | ✅ |
| 对方气泡浅 `#E5E5EA` + 正文 `#000000` | **16.73** | ≥ 7:1 | ✅ |
| 对方气泡深 `#2C2C2E` + 正文 `#FFFFFF` | **13.94** | ≥ 7:1 | ✅ |
| `label` 深 `#FFFFFF` / 卡片 `#1C1C1E` | **17.01** | 系统色 | ✅ |
| `secondaryLabel` 浅 `#8A8A8E` / 卡片 | **3.44** | 系统色（Apple 自定） | ⚠️ 见下 |
| `tertiaryLabel` 浅 `#C4C4C7` / 卡片 | **1.74** | 系统色 | ⚠️ 见下 |

**两条如实记录的边界**：

1. `secondaryLabel` / `tertiaryLabel` 是 Apple 的系统色，浅色下对卡片只有 3.44 / 1.74，
   **不达 4.5:1**。这是 Apple 自己的选择（它们用于"不必读也能过"的辅助信息），
   本工程照用系统色，不自己造一套替身；但**正文与关键信息一律 `label`，
   `secondaryLabel` 只用于可跳过的说明，`tertiaryLabel` 只用于装饰性元信息**
   （时间戳、计数）。
2. `accentFill` 深色 `#0D6059` 对纯黑底只有 **2.84:1** 的边界对比（白字/黑底对比度乘积恒为 21，
   两者不可同时抬高）。这是刻意取舍：**保住白字 7:1**（正文可读性优先），
   边界由色相与所在分组区分辨。

### 1.4 合成规则

- **一切底色都不透明。** `accentSoft` 是预先混好的实色，不是 `.opacity(0.12)`。
- 混合只在 trait 闭包里做（`traits.userInterfaceStyle` + `traits.accessibilityContrast`），
  代码里不出现 `colorScheme` 判断。
- 深色下的 accent **提亮**（`#4FD1C5`），浅色下的 accent **压深**（`#0B534D`）——
  同一饱和度在不同底色上的可读性完全不同。

### 1.5 状态不得只靠颜色

未读 = 圆点 + 名字加粗；错误 = 红 + 图标 + 文字；内联提示 = 图标 + 文字；
「已删除」= 图标 + 文字。（HIG feedback Q1「Make sure all feedback is accessible. When you use multiple ways to provide feedback…」）

---

## 2. 字体

全部使用**系统语义字号**（HIG typography Q2「Consider using the built-in text styles.」）：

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
- **禁止 `Font.system(size:)` 排任何文字**（T1）。图标块里的 SF Symbol 用语义字号 + `@ScaledMetric` 封顶 1.5×。
- **禁止 Light / Thin / UltraLight**（T2；HIG typography Q1「avoid light font weights」）。
- 层级靠**字重 + 字号 + 颜色**三者配合，不只靠颜色。
- 动态字体自动生效；大字号下改纵向堆叠、减少列数、保持层级。
- 页面标题用系统 `.large`（`prefersLargeTitles`），**不再自绘 34pt 大字**。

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
| `hairline` | 0.5 | 分隔线 |

### 3.2 尺寸

| token | 值 | 用途 |
|---|---|---|
| `avatarRow` | 44 | 列表行头像（会话 / 通讯录 / 群列表） |
| `avatarCompact` | 30 | 紧凑头像（群成员选择行 / 抽屉行 / 聊天页说话人头像） |
| `avatarProfile` | 60 | 设置页顶部个人卡 |
| `avatarHero` | 72 | 新会话开场 / 角色页大头像 |
| `iconTile` | 34 | 设置行图标块 |
| `hitTarget` | 44 | 最小命中区 |
| `unreadDot` | 8 | 未读圆点 |
| `rowSeparatorLeading` | 16+44+12 = 72 | 分隔线从文字列起笔 |

**任何页面要用这些尺寸，都从 `YNTheme.Size` 取，不要写字面量。**

### 3.3 圆角

| token | 值 | 用途 |
|---|---|---|
| `container` | 10 | 卡片、弹层 |
| `tile` | 8 | 图标块 |
| `tag` | 4 | 行内标签 |
| `bubble` | 18 | 聊天气泡（单聊与群聊同一个值） |
| `bubbleTail` | 5 | 气泡尾巴角 |
| `bubbleImage` | 14 | 气泡内的图片 |
| `notice` | 12 | 内联提示块 / 思考过程 |
| `composer` | 20 | 输入栏容器 |

**卡片圆角不超过 16**；所有圆角用 `.continuous`。
嵌套容器内的圆角用 `ConcentricRectangle` / `.rect(corners:)`（S1/S2/S3），
iOS 17–25 走 `.continuous` 固定值。

### 3.4 命中区

**44×44pt 最小**（HIG buttons / accessibility）。裸图标按钮必须加 `.contentShape(Rectangle())`，
否则命中区只有图标本身。

---

## 4. 材质

**内容层禁止玻璃**（HIG materials Q1「Don’t use Liquid Glass in the content layer.」）。

| 层 | 允许的材质 |
|---|---|
| 导航栏 / 标签栏 / 工具栏 | 系统自动（Liquid Glass） |
| 输入栏 | `.bar` 材质 + 顶部 0.5pt `separator` |
| 内容层（列表、卡片、气泡、设置行） | 实色（系统语义色 / accent 色族） |

### 4.3 有理由的偏离（如实记录，不静默）

| 偏离 | 依据 | 复核方式 |
|---|---|---|
| **聊天页隐藏标签栏**（HIG tab-bars Q2「Make sure the tab bar is visible when people navigate to different sections of your app.」） | 输入栏 + 键盘 + 标签栏三层 chrome 同时在场，纵向空间被吃掉 80pt；聊天是"沉浸"场景 | 返回上一层时标签栏自动恢复；与系统「信息」App 行为一致 |
| **输入栏不注册 `.safeAreaBar`（M4）**，用普通 `VStack` + `.safeAreaPadding(.bottom)` + `.bar` 材质 | ① `.safeAreaBar` 是 **iOS 26+ API**，而部署目标是 **iOS 17.0** —— 用它就得 `#available` 分叉，正是 CI 第二遍要验证的那条路，等于把一个装饰性收益换成两条要维护的实现；② 本仓已实测三轮失败：第 244/248/249 轮「点不开」，第 236 轮「输入栏活在 `safeAreaBar` 里，那里的按钮命中区不可靠」 | 见 `ComposerAttachButton.swift` 顶部失败史表；若上游修好命中区，可重新评估 |

---

## 5. 组件清单（v7）

> **规则：下面这些，全 App 只有一份实现。** 页面只组装，不许再写一份。

| 组件 | 文件 | 用它替代什么 |
|---|---|---|
| `YNRow` | `Theme/YNPrimitives.swift` | **全 App 唯一的行语言**（设置行 / 头像行 / 会话行 / 通讯录行 / 群行） |
| `YNIconTile` | 同上 | 设置行图标块（accentSoft 底 + accent 符号） |
| `YNBadge` | 同上 | 行内文字徽标（`.plain` / `.tinted` / `.tag`） |
| `YNUnreadDot` | 同上 | 未读圆点 |
| `YNOptionRow` | 同上 | 单选行 |
| `YNSettingsRow` / `YNAvatarRow` | 同上 | `YNRow` 的固定形状 |
| `CompanionAvatar` | `Theme/CompanionAvatar.swift` | 圆形头像（唯一形状，唯一尺寸来源） |
| `ynPage(_ title:)` | `Theme/YNPage.swift` | 二级页外壳：`.insetGrouped` + 系统大标题 + tint |
| `YNNoticeSection` | 同上 | 内联状态行（**可关闭**：传 `Binding<String?>`，关闭按钮写回 `nil`） |
| `YNInlineNotice` | 同上 | 聊天流里的内联提示（图标 + 文字 + 动作 + 关闭） |
| `YNReasoningBlock` | 同上 | 思考过程 |
| `YNChatSkeleton` | 同上 | 聊天页骨架屏 |
| `Views/Chat/*` | `Views/Chat/` | 单聊与群聊共用的气泡 / 列表 / 输入栏 / 选择条 / 确认卡 / 工具栏 |

### 5.1 页面外壳

```swift
List { … }
    .ynPage("模型渠道")     // .listStyle(.insetGrouped) + .navigationTitle + .large + tint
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

### 5.3 聊天页（唯一自绘的场景）

| 元素 | 做法 |
|---|---|
| 用户气泡 | `accentFill` 底 + `onAccent`（白）字，**无投影** |
| 对方气泡 | `systemGray5` 底 + `label` 字，**无投影** |
| 气泡圆角 | 18，尾巴角 5（仅同组最后一条） |
| 气泡最大宽度 | 约屏宽 86%（`ChatAppearance.width` 可调） |
| 思考过程 | `YNReasoningBlock`：`tertiarySystemFill` 底 + `.caption` + 三级色 |
| 输入栏 | `.bar` 材质 + 顶部分隔线；附件 / 语音 / 文本框 / 发送 四件套 |
| 骨架屏 | `YNChatSkeleton` |
| 失败提示 | `YNInlineNotice`（内联，不弹窗） |

---

## 6. 动效

**只保留有信息意义的动效**（PRODUCT.md「Every motion communicates state」、
HIG motion Q1「avoid adding motion to UI interactions that occur frequently」）：

| 场景 | 曲线 |
|---|---|
| 状态切换 | `spring(response: 0.35, dampingFraction: 0.85)` |
| 元素进出 | `easeOut(0.25)` |

**尊重 Reduce Motion**：动效入口统一走 `Motion.enter(reduceMotion)`（为真时返回 `nil`，
即直接终态），不要在每个调用点再写一遍三元表达式。

**没有**入场错峰动画、没有装饰性弹跳、没有自绘 loading 旋转（用系统 `ProgressView`）。

---

## 7. 屏幕清单与验收

每一屏都要过这张表：

- [ ] 用系统组件，没有自绘列表/卡片/按钮
- [ ] 颜色全部来自系统语义色 + accent 色族
- [ ] 字号用语义字号，**无 `Font.system(size:)`、无 Light/Thin**
- [ ] 头像与图标块尺寸来自 `YNTheme.Size`
- [ ] 页面外壳用 `ynPage(_:)`，标题走系统大标题
- [ ] 命中区 ≥ 44pt
- [ ] 深色模式正常（不是把浅色反相）
- [ ] 大字号下布局不破（纵向堆叠、不截断）
- [ ] 空态有出路
- [ ] Reduce Motion / Reduce Transparency 下可用
- [ ] 增强对比度下逐屏实测（不是只测浅色深色）
- [ ] 没有胶囊状态标签、没有自造光晕、没有渐变装饰

### 7.1 全 App 级的五条硬约定

单屏看不出，两屏并排就露馅 —— 这五条必须**所有页面一致**：

1. **头像只有一个尺寸族**：`YNTheme.Size.avatar*`（行 44 / 紧凑 30 / 资料 60 / 开场 72）。
   同一个角色在三处不能是三张不同大小的脸。
   ⚠️ v6 的文档写着这条、代码里却有 **7 种**尺寸（26/28/30/44/60/72/76）逐个写死 —— v7 才真正落地。
2. **头像只有一种形状**：圆形。圆角方块只允许出现在"图标"上，不允许出现在人身上。
3. **列表只有一种行语言**：`YNRow` + `.ynRowSeparator()` + `.ynRowInsets()`。
   禁止某张列表单独用卡片、另一张用裸行。
4. **提示只有一种形态**：内联状态行（`YNNoticeSection` / `YNInlineNotice`），
   **没有会自动消失的浮层提示**。
5. **时间是同一件事，只有一种写法**：同一个消息时间点，不管出现在聊天分隔线
   还是搜索结果行，都必须走 `MessageTimeFormat.label(for:)` ——
   今天 / 昨天 / 今年只写月日 / 跨年才带年，时间恒为 24 小时制。

### 7.2 屏幕表

| # | 屏幕 | v7 状态 |
|---|---|---|
| 1 | 消息列表（单聊 + 群聊合并） | ✅ 第 295 轮：分段筛选 + 单一路由 + 群/单聊置顶免打扰分键 |
| 2 | 通讯录 | ✅ 第 295 轮：系统大标题、三个 sheet 合并为一个枚举锚点 |
| 3 | 我 | ✅ 第 295 轮：重排为 对话 / AI 能力 / 系统 / 数据 / 关于 五段（诊断并入「系统」—— 两者回答的是同一个问题：「这个 App 在这台设备上是什么状态」），删「外观与字号」 |
| 4 | 聊天（单聊 / 群聊，共用组件） | ✅ 第 295 轮：气泡几何与配色共用 `ChatBubbleStyle`，多选条与确认卡共用 |
| 5 | 全局搜索 | ✅ 第 295 轮：群/单聊分流不变，命中仍落到那条消息 |
| 6 | 角色页 / 聊天外观 | ✅ 第 295 轮：角色页技能与世界书按角色作用域过滤；外观页换系统 `Form` |
| 7 | 二级设置页（统一外壳） | ✅ 第 295 轮：`ynPage(_:)` 统一外壳，标题交给系统的 `.automatic` |
| 8 | App 图标 | ⏳ **等用户重做**（现有图标预切了圆角，不合规；见 BACKLOG §0） |

### 7.3 验收矩阵（第 295 轮实测）

| 维度 | 怎么测 | 结果 |
|---|---|---|
| 浅色 | `simctl ui <udid> appearance light` | ✅ 系统分组底色 + 松石青 accent |
| 深色 | `appearance dark` | ✅ 同一套 accent 自动换档（深色是亮青 `#4FD1C5`） |
| 增强对比度 | `increase_contrast enabled` | ✅ accentSoft 混色实测由 `#B6CBC9` 变 `#A6BBB9` —— 档位真的生效了 |
| AX5 字号 | `content_size accessibility-extra-large` | ✅ 布局纵向堆叠，无截断、无破版 |
| 减少动态效果 | 模拟器无 `simctl ui` 开关 | ⚠️ **靠代码保证**：v7 已删掉全部装饰性入场动画；`ChatView.scrollToBottom` 读 `accessibilityReduceMotion` 决定是否 `withAnimation` |
| 降低透明度 | 同上 | ✅ **不再有需要降级的半透明底**：v7 把内容层的运行时 `.opacity()` 全换成系统不透明 fill（见 §8 反模式 6） |

> ⚠️ 增强对比那一栏的实测方法值得记一笔：**看像素，不看"感觉"**。
> 取 `accentSoft` 的实际混色值对比两轮截图，才能确认档位真的被读到了 ——
> 只看界面"好像更浓了"是判断不出 `traits.accessibilityContrast` 有没有生效的。

---

## 8. 反模式（明令禁止）

1. 自造全屏画布 / 渐变 / 光源 / 颗粒（HIG dark-mode Q1）
2. 手写色板；除 accent 色族外一律系统语义色（HIG color Q3、branding Q1）
3. 圆角方形头像、头像光晕
4. 自绘空态（用 `ContentUnavailableView`）
5. 行内胶囊标签（用 `YNBadge`）
6. 用透明度伪造层级（用系统 `fill` / 不透明 `accentSoft`）
7. 自绘阴影做层次（应用系统背景色差）；气泡与卡片一律无投影
8. 内容层用玻璃（HIG materials Q1）
9. 渐变文字、侧边彩条
10. 固定字号排文字（`Font.system(size:)`）、Light/Thin 字重
11. **在页面里重复实现 §5 已有的组件**（新写一份图标块 / 单选行 / 状态行 / 页头外壳）
12. 会自动消失的浮动提示（HIG accessibility Q1）
13. 装饰性入场动画（HIG motion Q1）
14. 自绘页头 / 导航栏锚点 / 抽屉（HIG toolbars Q1、sidebars Q1）
15. App 内浅色/深色/字号开关（HIG dark-mode Q2）
16. 高对比度下不重新取色（accent 每种外观都要有独立值）

---

## 9. 与其它文档的关系

| 文档 | 回答的问题 |
|---|---|
| **本文档** | 本产品要什么 —— 在 Apple 约束内的自主决策 |
| [`APPLE-DESIGN-CONSTRAINTS.md`](APPLE-DESIGN-CONSTRAINTS.md) | Apple 允许什么、要求什么 —— 不可协商 |
| [`APPLE-HIG-DATA.md`](APPLE-HIG-DATA.md) | 从 developer.apple.com 抓取的官方数值（字号阶梯、材质规则） |
| [`_apple-docs/hig-2026-12-25.md`](_apple-docs/hig-2026-12-25.md) | v7 每条决定的原文出处（由 `ios/Tools/fetch_hig.py` 生成） |

**冲突时以 `APPLE-DESIGN-CONSTRAINTS.md` 为准。**

---

## 变更记录

| 版本 | 轮次 | 改了什么 | 为什么 |
|---|---|---|---|
| **v7「系统原生 · 一条松石青识别线」** | 第 295 轮 | 删自绘画布 / 页头 / 抽屉 / 浮动 toast / 入场动画 / 外观开关 / 第二强调色；品牌色改松石青并按 WCAG 逐项实测；群聊并入消息列表；单聊与群聊共用聊天组件 | v6 的"冷紫 + 画布 + 页头 + 抽屉"是一套自绘系统，与系统语义色并置，观感与 HIG 冲突（dark-mode、toolbars、sidebars、motion、accessibility 各有明文）；且 tint 实测不达标。新版把每条决定挂到可重跑复核的原文摘录上。**本次同时确立：设计文档里的每个颜色数字都必须实算，不许写「约」「达标」** |
| v6「墨与紫」 | 第 290 轮 | 取消细体例外与全部固定字号；新增 `Size` token；`accentSoft` 改不透明；抽出 10 个共用组件与 2 个页面外壳修饰符 | v5 的文档与实现互相打脸，且同一件事在十几个文件里各写一遍 |
| v5「锚点」 | 第 285 轮 | 二级页在页头滚走后把页名接进导航栏 | 二级页滚动后只剩一个返回按钮，用户失去"我在哪"的锚点 |
| v4「细节」 | 第 284 轮 | 承认一条自有身份线；补「头像一形状一尺寸」「列表一种行语言」两条硬约定 | 前几轮改完代码没回写文档，文档与实现互相打脸 |
| v3「系统原生」 | 第 260 轮 | 全面改为系统语义色与系统组件；废弃暖夜画布、自造色板、光晕头像、胶囊标签、自造阴影 | 用户反馈「根本到不了 iOS 真实的美感」 |
| v2「暖夜」 | 第 220 轮 | 内容面改暖灰、新增暖色第二强调、恢复双光源画布 | 当时反馈「单调 / 无聊 / 没有使用欲望」 |
