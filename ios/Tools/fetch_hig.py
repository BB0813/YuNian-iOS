#!/usr/bin/env python3
# -*- coding: utf-8 -*-
r"""
fetch_hig.py — 抓取 Apple HIG 原文，生成 v7 设计系统的依据摘要。

## 为什么需要

`ios/DESIGN.md`（v7）的每一条"删掉画布 / 删掉抽屉 / 删掉浮动提示"都要能追到
Apple 官方原文，而不是"我记得 HIG 这么说过"。上一轮（v6）就是这么写的：
文档里断言 tint 达标，实际浅色只有 4.15:1 —— 断言没有被复核的路径。

本脚本把"抓取 → 抽取 → 落盘"固化成一条命令，并且**每条引文都是断言**：
`QUOTES` 里的 needle 必须在当次抓到的原文里找得到，找不到就以非零退出码失败。
于是"文档里的英文句子"与"Apple 现在写的句子"之间有了一条可重跑的核对路径，
Apple 改了原文时会立刻暴露，而不是等到下一次有人读文档。

## 用法

    python3 ios/Tools/fetch_hig.py                 # 抓取 + 重新生成摘要
    python3 ios/Tools/fetch_hig.py --date 2026-12-25   # 固定落款日期（避免无谓 diff）
    python3 ios/Tools/fetch_hig.py --offline       # 只用本地已抓到的 JSON 重生成

## 产物

| 路径 | 是否入库 | 内容 |
|---|---|---|
| `ios/_apple-docs/hig-2026-12-25.md` | ✅ 入库 | 摘要：逐条原文 + 来源 + 中文要点 |
| `ios/_apple-docs/raw-hig/<slug>.json` | ❌ gitignore | 抓到的原始 JSON（取证用） |
| `ios/_apple-docs/raw-hig/<slug>.txt` | ❌ gitignore | 该页全部段落（人工复核用） |

原始 JSON 不入库：仓库是公开的，不做整份复制（与 `.gitignore` 里
`_apple-docs/raw*/` 的既有约定一致）。入库的只有**被设计决策引用的那些段落**。

## 摘要里"原文"的边界

- 原文段落**逐字照抄**，只做两件事：把 Apple 的弯引号（U+2019）统一成 ASCII
  以便比对、以及按 Markdown 引用块缩进。**不改写、不翻译、不截断。**
- 「要点」是本仓的中文归纳，属于我们自己的判断，不是 Apple 的话。
- 抓取失败（HTTP != 200）的页面会如实列在「抓取结果」表里，**不编造内容**。
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from datetime import date
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
DOCS_DIR = REPO_ROOT / "ios/_apple-docs"
RAW_DIR = DOCS_DIR / "raw-hig"
DIGEST = DOCS_DIR / "hig-2026-12-25.md"

BASE = "https://developer.apple.com/tutorials/data/design/human-interface-guidelines"
UA = "curl/8"

# 摘要里出现的页面。顺序即摘要里的章节顺序。
PAGES: list[str] = [
    "dark-mode",
    "color",
    "branding",
    "materials",
    "tab-bars",
    "sidebars",
    "popovers",
    "toolbars",
    "buttons",
    "layout",
    "lists-and-tables",
    "sheets",
    "alerts",
    "action-sheets",
    "menus",
    "motion",
    "accessibility",
    "feedback",
    "playing-haptics",
    "loading",
    "progress-indicators",
    "writing",
    "onboarding",
    "typography",
    "text-fields",
    "search-fields",
    "icons",
    "sf-symbols",
    "gestures",
    "app-icons",
    "designing-for-ios",
]


@dataclass(frozen=True)
class Quote:
    """一条被设计决策引用的原文。

    `needle` 是原文中的一段连续文字（大小写与引号形态不敏感），
    用来在抓到的段落里定位；摘要里落的是**命中 needle 的整段原文**，
    不是 needle 本身 —— 免得断章取义。
    """

    page: str
    needle: str
    topic: str
    note: str


QUOTES: list[Quote] = [
    # ── 背景与外观 ────────────────────────────────────────────────
    Quote("dark-mode", "Prefer the system background colors.",
          "背景用系统色",
          "v7 删掉自绘画布：页面底色回到 systemGroupedBackground，"
          "让系统的前台/抬升底色区分继续可见。"),
    Quote("dark-mode", "Avoid offering an app-specific appearance setting.",
          "不做 App 内外观开关",
          "v7 删掉「外观与字号」页：浅色/深色/字号全部跟随系统。"),
    Quote("dark-mode", "Aim for sufficient color contrast in all appearances.",
          "对比度下限与目标",
          "自定义色最低 4.5:1、争取 7:1。v6 的 tint 浅色 4.15 / 深色 6.33 两边都没到 7，"
          "v7 的 accent 按 7:1 取值（见 DESIGN.md §1.3 实测表）。"),
    Quote("dark-mode", "Test your content to make sure that it remains comfortably legible",
          "深色 + 增强对比要一起测",
          "验收矩阵里「深色 × 增强对比 × 降低透明度」是独立一轮，不是深色那一轮的附属。"),

    # ── 颜色 ─────────────────────────────────────────────────────
    Quote("color", "Make sure all your app’s colors work well in light, dark, and increased contrast contexts.",
          "自定义色必须三套",
          "accent / accentFill / accentSoft 各有浅、深、增强对比三套值，全部动态解析。"),
    Quote("color", "Be aware of the placement of color in the content layer.",
          "内容层里的颜色不要与控件撞色",
          "accent 不铺在内容层做底色；只有用户气泡与主按钮用 accentFill。"),
    Quote("color", "Apply color sparingly to the Liquid Glass material",
          "玻璃上少用颜色",
          "工具栏与标签栏保持系统默认外观，不自绘底色、不给控件批量上色。"),
    Quote("branding", "Apply your app’s accent color judiciously.",
          "品牌色只给主动作与状态",
          "accent 只用于可点元素、选中态、主按钮、未读点、选中标签；不给每个分类配色。"),

    # ── 材质 ─────────────────────────────────────────────────────
    Quote("materials", "Don’t use Liquid Glass in the content layer.",
          "内容层禁止玻璃",
          "列表、气泡、设置行、页面底色一律实色或标准材质。"),

    # ── 导航 ─────────────────────────────────────────────────────
    Quote("tab-bars", "Use a tab bar to support navigation, not to provide actions.",
          "标签栏只做导航",
          "三个标签都是目的地；「新建对话」「搜索」是工具栏动作，不做成标签。"),
    Quote("tab-bars", "Make sure the tab bar is visible when people navigate to different sections",
          "标签栏应当可见",
          "**本仓偏离**：单聊/群聊页隐藏标签栏（输入栏 + 键盘 + 标签栏三层 chrome 太挤）。"
          "理由与复核方式记在 DESIGN.md §4.3。"),
    Quote("tab-bars", "Don’t disable or hide tab bar buttons",
          "不禁用、不隐藏标签",
          "三个标签任何时候都可点；某个分区为空时在页面里解释原因，不 disable 标签。"),
    Quote("tab-bars", "Include tab labels to help with navigation.",
          "标签要有文字，尽量单词",
          "「消息 / 通讯录 / 我」。第一个标签从 App 名「予念」改成描述内容的「消息」"
          "（弱理由，属命名偏好）。"),
    Quote("tab-bars", "Avoid overflow tabs.",
          "标签数不超过可见上限",
          "三个标签，不会出现 More。"),
    Quote("sidebars", "Consider using a tab bar first.",
          "优先标签栏而不是侧栏",
          "v7 删掉自绘「走廊」抽屉：群聊并入消息列表，抽屉不再承担任何入口。"),
    Quote("popovers", "Avoid displaying popovers in compact views.",
          "紧凑视图不要浮层",
          "抽屉在 iPhone 上是紧凑视图里的浮层，删。"),
    Quote("toolbars", "Use a large title to help people stay oriented",
          "用系统大标题",
          "v7 删掉自绘页头与导航锚点：`.navigationTitle` + `.large` 已经解决"
          "「滚走后页名接管导航栏」。"),
    Quote("toolbars", "Reduce the use of toolbar backgrounds and tinted controls.",
          "工具栏少加底色与染色",
          "不加 `.toolbarBackground`、不批量 tint 控件。"),
    Quote("toolbars", "Minimize the number of groups.",
          "工具栏分组 ≤ 3",
          "消息页工具栏：左 无（抽屉已删）、右 新建 + 搜索。"),
    Quote("toolbars", "Only specify one primary action",
          "主操作唯一且在右侧",
          "每页最多一个 prominent 动作。"),
    Quote("toolbars", "Don’t title windows with your app name.",
          "标题不用 App 名",
          "页面标题写内容（「消息」「模型渠道」），不写「予念」。"),
    Quote("toolbars", "Write a concise title.",
          "标题简洁、< 15 字符",
          "二级页标题保持短；副标题说明放页面内的 Section footer，不进标题。"),
    Quote("toolbars", "Prefer using standard components in a toolbar.",
          "工具栏里用系统组件（圆角与栏同心）",
          "工具栏内不自绘圆角控件。`ConcentricRectangle` 是 iOS 26+，"
          "部署目标 17 的旧路径用 `.continuous`（见 APPLE-DESIGN-CONSTRAINTS.md S1 补注）。"),
    Quote("buttons", "Keep the number of prominent buttons to one or two per view.",
          "每屏 prominent ≤ 2",
          "空态与首次使用卡只给一个主动作。"),
    Quote("buttons", "Don’t assign the primary role to a button that performs a destructive action",
          "破坏性动作不用主按钮",
          "删除/清空一律 `.destructive` 或普通样式，且先确认。"),
    Quote("layout", "Differentiate controls from content.",
          "控件与内容靠滚动边缘效果区分",
          "不用半透明色块伪造层级；全屏背景延伸到栏之下。"),
    Quote("layout", "Use progressive disclosure to make layouts cleaner",
          "渐进披露",
          "低频能力（置顶/免打扰/多选/删除）放长按菜单与滑动手势，不常驻在行上。"),
    Quote("layout", "Avoid placing more than two or three controls side by side",
          "一行最多 2–3 个控件",
          "输入栏：附件 / 语音 / 文本框 / 发送（文本框占满其余宽度）。"),
    Quote("layout", "respecting system-defined safe areas",
          "尊重安全区",
          "输入栏在普通 VStack 里要自己补 `.safeAreaPadding(.bottom)`。"),
    Quote("lists-and-tables", "Choose a table or list style that coordinates with your data and platform.",
          "列表样式与数据匹配",
          "全 App 只有 `.insetGrouped` 一种列表样式；聊天消息流用 ScrollView + LazyVStack。"),

    # ── 弹层与反馈 ────────────────────────────────────────────────
    Quote("sheets", "Use a sheet only when your modal task requires a custom title or custom content presentation.",
          "sheet 只用于自定义内容的模态任务",
          "选项与确认用 `.alert` / `confirmationDialog`，不用 sheet 装。"),
    Quote("sheets", "Keep sheet interactions brief and occasional.",
          "sheet 要短、要少",
          "不用 sheet 做导航；二级页一律 push。"),
    Quote("alerts", "Use alerts sparingly.",
          "少用 alert",
          "失败与状态用内联提示，不弹窗打断。"),
    Quote("alerts", "Avoid displaying alerts for common, undoable actions",
          "可撤销的常见动作不弹窗",
          "删除消息/会话这类不可撤销的才确认。"),
    Quote("action-sheets", "Use an action sheet — not an alert — to offer choices related to an intentional action.",
          "主动作后的选择用操作表",
          "「删除这一条？」这类由用户动作引出的选择用 `confirmationDialog`。"),
    Quote("menus", "For each menu item, write a label that clearly and succinctly describes it.",
          "菜单项用动词",
          "长按菜单与 `+` 菜单的文案都用动词短语。"),
    Quote("motion", "In apps, generally avoid adding motion to UI interactions that occur frequently.",
          "高频交互不加装饰动效",
          "v7 删掉首屏列表错峰入场；动效只留给有信息意义的瞬间。"),
    Quote("accessibility", "Minimize use of time-boxed interface elements.",
          "少用会自动消失的元素",
          "v7 删掉浮动 toast：结果提示改成可关闭的内联状态行。"),
    Quote("accessibility", "Strive to meet color contrast minimum standards.",
          "对比度要实测",
          "DESIGN.md §1.3 的每个数字都由 WCAG 公式实算，不写「约」「达标」。"),
    Quote("feedback", "Make sure all feedback is accessible.",
          "反馈要多通道",
          "状态不只靠颜色：图标 + 文字 + 可选触觉。"),
    Quote("playing-haptics", "Use system-provided haptic patterns according to their documented meanings.",
          "触觉用系统语义",
          "发送成功/失败用 `.sensoryFeedback` 的系统模式，不自造。"),

    # ── 加载与空态 ────────────────────────────────────────────────
    Quote("loading", "Show something as soon as possible.",
          "尽快显示内容",
          "读历史时先给骨架屏，不让用户看空白。"),
    Quote("loading", "Clearly communicate that content is loading",
          "明确告知正在加载",
          "生成中/加载中用系统 `ProgressView` 或明确的流式占位。"),
    Quote("progress-indicators", "All progress indicators are transient",
          "进度指示是瞬时的",
          "进度指示只在进行中出现，结束后消失，不常驻。"),
    Quote("writing", "Be clear.",
          "文案要清楚",
          "错误文案说清发生了什么、下一步做什么。"),
    Quote("writing", "Be action oriented.",
          "按钮用动词",
          "空态与内联卡的按钮写动作（「去配置渠道」），不写「确定」。"),
    Quote("writing", "Provide clear next steps on any blank screens.",
          "空态必须给出路",
          "每个空态至少一个可点动作；无出路的空态视为缺陷。"),
    Quote("onboarding", "design a flow that’s fast, fun, and optional",
          "引导要快、可跳过",
          "首次使用不做全屏引导：只在空聊天页给一张可操作的内联卡。"),
    Quote("onboarding", "Consider providing a collection of context-specific tips",
          "用情境提示代替统一引导",
          "「先配渠道」这类提示出现在需要它的那一页，不在启动时。"),
    Quote("onboarding", "Postpone nonessential setup flows or customization steps.",
          "非必要设置往后放",
          "渠道没配时只提示配渠道；其余设置等用户用到再出现。"),

    # ── 字体 ─────────────────────────────────────────────────────
    Quote("typography", "In general, avoid light font weights.",
          "不用细体",
          "Regular / Medium / Semibold / Bold。"),
    Quote("typography", "Consider using the built-in text styles.",
          "用语义字号",
          "禁止 `Font.system(size:)` 排文字；层级靠字重 + 字号 + 颜色。"),
    Quote("text-fields", "Display a Clear button in the trailing end of a text field",
          "文本框带清除按钮",
          "搜索框用系统 `.searchable`，自带清除按钮。"),
    Quote("search-fields", "If possible, start search immediately when a person types.",
          "边输入边搜",
          "搜索是纯函数过滤，输入即出结果，不等回车。"),

    # ── 图标与符号 ────────────────────────────────────────────────
    Quote("icons", "Maintain visual consistency across all interface icons in your app.",
          "界面图标要一致",
          "界面图标只用 SF Symbols，尺寸/字重/细节层级统一。"),
    Quote("icons", "match the weights of interface icons and adjacent text",
          "图标字重与相邻文字匹配",
          "行内 SF Symbol 用语义字号 + 与文字相同的字重。"),
    Quote("sf-symbols", "Each of the nine symbol weights",
          "符号字重与缩放",
          "符号随动态字体缩放；不写死 pt。"),
    Quote("gestures", "Use shortcut gestures to supplement standard gestures, not replace them.",
          "手势是补充不是替代",
          "滑动删除/长按菜单之外，必须有可点的等价入口（无障碍）。"),

    # ── App 图标 ─────────────────────────────────────────────────
    Quote("app-icons", "Produce appropriately shaped, unmasked layers.",
          "图标交付未遮罩方形",
          "机械合规部分由本仓完成（全出血、不预切圆角、不加描边/高光/投影）；"
          "去文字与分层变体需要美术稿。"),
    Quote("app-icons", "Include text only when it’s essential to your experience or brand.",
          "图标内文字只在品牌必需时出现",
          "这是**限制而非绝对禁止**。现有图标含「予念」二字：是否去掉由美术稿决定，"
          "本仓不擅自把文字糊掉。"),
    Quote("app-icons", "Let the system handle blurring and other visual effects.",
          "视觉效果交给系统",
          "图标源文件里不内置高光、投影、模糊、发光。"),

    # ── 平台适配 ─────────────────────────────────────────────────
    Quote("designing-for-ios", "Adapt seamlessly to appearance changes",
          "适配外观变化",
          "深色、动态字体、方向变化都由系统组件自动适配。"),
]


# ───────────────────────────── 抓取 ─────────────────────────────


def fetch(slug: str, *, offline: bool) -> tuple[dict | None, int]:
    """返回 (JSON, HTTP 状态码)。抓不到就返回 (None, 状态码)，不抛。"""
    cached = RAW_DIR / f"{slug}.json"
    if offline:
        if not cached.exists():
            return None, 0
        return json.loads(cached.read_text(encoding="utf-8")), 200

    url = f"{BASE}/{slug}.json"
    last = 0
    for attempt in range(3):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=30) as resp:
                raw = resp.read()
                status = resp.status
            cached.parent.mkdir(parents=True, exist_ok=True)
            cached.write_bytes(raw)
            return json.loads(raw.decode("utf-8")), status
        except urllib.error.HTTPError as e:
            last = e.code
            if e.code == 404:
                return None, 404
            time.sleep(1.0 + attempt)
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as e:
            print(f"  [warn] {slug} 第 {attempt + 1} 次失败：{e}", file=sys.stderr)
            last = 0
            time.sleep(1.0 + attempt)
    return None, last


# ───────────────────────────── 抽取 ─────────────────────────────


def inline_text(nodes) -> str:
    """把 DocC 的 inlineContent 数组拼成纯文本（保留 codeVoice 的反引号）。"""
    if not nodes:
        return ""
    out: list[str] = []
    for n in nodes:
        if not isinstance(n, dict):
            continue
        t = n.get("type")
        if t == "text":
            out.append(n.get("text", ""))
        elif t == "codeVoice":
            out.append("`" + n.get("code", "") + "`")
        elif t == "emphasis":
            out.append("*" + inline_text(n.get("inlineContent")) + "*")
        elif t == "strong":
            out.append("**" + inline_text(n.get("inlineContent")) + "**")
        elif t == "reference":
            # 链接标题：优先 overridingTitle，其次取 identifier 末段。
            out.append(n.get("overridingTitle") or n.get("identifier", "").split("/")[-1])
        elif t in ("image", "video"):
            out.append(" ")
        else:
            out.append(inline_text(n.get("inlineContent")))
    return "".join(out)


def paragraphs(node) -> list[str]:
    """深度优先取出所有 paragraph 的文本。

    DocC 的正文在 `primaryContentSections[].content[]` 里，节点类型有
    heading / paragraph / aside / unorderedList / orderedList / table / row /
    tabNavigator 等；表格单元格与列表项里也有 paragraph，必须一并取到，
    否则「Specifications 表」这类内容会整段丢失。
    """
    if isinstance(node, list):
        out: list[str] = []
        for c in node:
            out.extend(paragraphs(c))
        return out
    if not isinstance(node, dict):
        return []
    if node.get("type") == "paragraph":
        s = inline_text(node.get("inlineContent"))
        return [s] if s.strip() else []
    out = []
    for key in ("content", "columns", "tabs", "items", "rows"):
        v = node.get(key)
        if v:
            out.extend(paragraphs(v))
    return out


def page_paragraphs(doc: dict) -> list[str]:
    out: list[str] = []
    for sec in doc.get("primaryContentSections", []) or []:
        out.extend(paragraphs(sec.get("content", []) or []))
    return out


def norm(s: str) -> str:
    """比对用的归一化：弯引号 → ASCII、空白折叠、小写。"""
    s = s.replace("\u2019", "'").replace("\u2018", "'")
    s = s.replace("\u201c", '"').replace("\u201d", '"')
    return re.sub(r"\s+", " ", s).strip().lower()


# ───────────────────────────── 生成 ─────────────────────────────


def main() -> int:
    ap = argparse.ArgumentParser(description="抓取 Apple HIG 原文并生成 v7 依据摘要")
    ap.add_argument("--date", default=date.today().isoformat(), help="落款日期（默认今天）")
    ap.add_argument("--offline", action="store_true", help="只用 ios/_apple-docs/raw-hig/ 里已抓到的 JSON")
    args = ap.parse_args()

    pages: dict[str, dict] = {}
    stats: list[tuple[str, str, int, int, str]] = []  # slug, title, http, 段落数, sha
    for slug in PAGES:
        doc, status = fetch(slug, offline=args.offline)
        if doc is None:
            stats.append((slug, "—", status, 0, "—"))
            continue
        pages[slug] = doc
        paras = page_paragraphs(doc)
        title = doc.get("metadata", {}).get("title", slug)
        raw_path = RAW_DIR / f"{slug}.json"
        sha = hashlib.sha256(raw_path.read_bytes()).hexdigest()[:12] if raw_path.exists() else "—"
        stats.append((slug, title, status, len(paras), sha))
        # 人工复核用的全文（gitignore）
        RAW_DIR.mkdir(parents=True, exist_ok=True)
        (RAW_DIR / f"{slug}.txt").write_text("\n\n".join(paras), encoding="utf-8")

    # 逐条定位引文。找不到就是失败 —— 摘要不允许出现"原文里没有的句子"。
    resolved: list[tuple[Quote, str, int]] = []
    missing: list[Quote] = []
    for q in QUOTES:
        doc = pages.get(q.page)
        if doc is None:
            missing.append(q)
            continue
        needle = norm(q.needle)
        hits = [p for p in page_paragraphs(doc) if needle in norm(p)]
        if not hits:
            missing.append(q)
            continue
        # 命中多段时取最短的那段：同一句话在页面里重复出现时，短的那段更聚焦。
        hits.sort(key=len)
        resolved.append((q, hits[0], len(hits)))

    lines: list[str] = []
    lines.append(f"# Apple HIG 依据摘要（v7 · {args.date}）")
    lines.append("")
    lines.append("> **本文件由 `ios/Tools/fetch_hig.py` 生成，不要手改。**")
    lines.append("> 要改内容就改脚本里的 `QUOTES`，重跑后核对 diff。")
    lines.append(">")
    lines.append("> - 抓取接口：`https://developer.apple.com/tutorials/data/design/human-interface-guidelines/<slug>.json`")
    lines.append("> - 原文段落**逐字照抄**（只统一了引号形态与缩进），未改写、未翻译、未截断。")
    lines.append("> - 「要点」是本仓的中文归纳，属于我们自己的判断，不是 Apple 的话。")
    lines.append("> - 每条引文都由脚本在当次抓到的原文里定位过；定位不到时脚本以非零退出码失败，"
                 "所以这里不会出现「原文里没有的句子」。")
    lines.append("> - 原始 JSON 与每页全文落在 `ios/_apple-docs/raw-hig/`（gitignore，不入库）。")
    lines.append("")
    lines.append("## 抓取结果")
    lines.append("")
    lines.append("| 页面 | 标题 | HTTP | 段落数 | JSON SHA-256（前 12 位） |")
    lines.append("|---|---|---:|---:|---|")
    for slug, title, status, count, sha in stats:
        lines.append(f"| `{slug}` | {title} | {status if status else '—'} | {count} | `{sha}` |")
    lines.append("")

    lines.append("## 逐条依据")
    lines.append("")
    current = ""
    index = 0
    for q, para, hits in resolved:
        if q.page != current:
            current = q.page
            index = 0
            title = pages[q.page].get("metadata", {}).get("title", q.page)
            lines.append(f"### {q.page} — {title}")
            lines.append("")
        index += 1
        lines.append(f"#### {q.page} Q{index} · {q.topic}")
        lines.append("")
        lines.append(f"- 来源：`{BASE}/{q.page}.json`")
        if hits > 1:
            lines.append(f"- 定位：needle 命中 {hits} 段，取最短的一段")
        lines.append("- 原文：")
        for pl in para.splitlines() or [""]:
            lines.append(f"  > {pl}" if pl.strip() else "  >")
        lines.append(f"- 要点：{q.note}")
        lines.append("")

    DIGEST.parent.mkdir(parents=True, exist_ok=True)
    DIGEST.write_text("\n".join(lines) + "\n", encoding="utf-8")

    failed_pages = [s for s in stats if s[2] != 200]
    print(f"页面 {len(stats)} 个，抓取失败 {len(failed_pages)} 个；"
          f"引文 {len(QUOTES)} 条，定位成功 {len(resolved)} 条，失败 {len(missing)} 条")
    for slug, _t, status, _c, _s in failed_pages:
        print(f"  [FAIL] 页面 {slug}：HTTP {status if status else '网络错误'}")
    for q in missing:
        print(f"  [FAIL] 引文未定位：{q.page} / {q.needle!r}")
    print(f"已写入 {DIGEST.relative_to(REPO_ROOT)}")
    return 1 if (missing or failed_pages) else 0


if __name__ == "__main__":
    raise SystemExit(main())
