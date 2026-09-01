"use client";

import { useCallback, useEffect, useRef, useState } from "react";

// 编辑态格式工具栏: 行内记号 (B/I/U/S/code/链接) + 块级 (字号/卡片).
// 绝对定位在编辑中块的上缘, 不占文档流.
//
// 交互要点:
// - 按钮 onMouseDown preventDefault: 保持 contentEditable 的选区与焦点,
//   点击工具栏不触发块的 blur 提交 (父层另有 relatedTarget 守卫).
// - 行内记号走 document.execCommand (b/i/u/s 原生), code/link 手工实现;
//   serialize.ts 把产物统一转回 Markdown 记号.
// - 快捷键: ⌘B/⌘I/⌘U 浏览器原生; ⌘⇧X 删除线、⌘E 代码、⌘K 链接由此挂载.

const MARKS = [
  { cmd: "bold", label: "B", buttonClass: "font-bold", title: "加粗 ⌘B" },
  { cmd: "italic", label: "I", buttonClass: "italic", title: "斜体 ⌘I" },
  { cmd: "underline", label: "U", buttonClass: "underline", title: "下划线 ⌘U" },
  { cmd: "strikeThrough", label: "S", buttonClass: "line-through", title: "删除线 ⌘⇧X" },
] as const;

export const SIZE_LABELS: Record<string, string> = {
  p: "正文",
  h1: "H1",
  h2: "H2",
  h3: "H3",
  ul: "•",
  ol: "1.",
};

/** 卡片 (Callout) 类型集合 (fumadocs 支持的语义色) */
export const CALLOUT_TYPES = ["info", "warn", "error", "success"] as const;

/** afterBlockType → 编辑/待应用态的近似预览样式 (真实样式由 agent 应用后呈现) */
export function blockTypePreviewClass(type?: string): string {
  if (type?.startsWith("callout")) {
    return "rounded-xl border border-amber-400/40 bg-amber-400/[0.04] px-3 py-2";
  }
  switch (type) {
    case "h1":
      return "text-3xl font-semibold tracking-tight";
    case "h2":
      return "text-2xl font-semibold tracking-tight";
    case "h3":
      return "text-xl font-semibold";
    case "p":
      return "text-[15px] font-normal tracking-normal";
    default:
      return "";
  }
}

/** afterBlockType → 待应用徽标文案 */
export function blockTypeBadge(type?: string): string | null {
  if (type?.startsWith("callout:")) return `→ 卡片·${type.slice("callout:".length)}`;
  switch (type) {
    case "h1":
    case "h2":
    case "h3":
      return `→ ${type.toUpperCase()}`;
    case "p":
      return "→ 正文";
    case "ul":
      return "→ 列表";
    case "ol":
      return "→ 有序列表";
    case "callout":
      return "→ 卡片";
    case "uncallout":
      return "→ 移出卡片";
    default:
      return null;
  }
}

/** 选区最近的 <tag> 祖先 (限定在 host 内) */
function selectionInside(tag: string, host: HTMLElement | null): HTMLElement | null {
  const sel = window.getSelection();
  if (!sel || sel.rangeCount === 0) return null;
  let node: Node | null = sel.getRangeAt(0).commonAncestorContainer;
  if (node.nodeType === Node.TEXT_NODE) node = node.parentNode;
  const el = (node as HTMLElement | null)?.closest?.(tag) ?? null;
  return el && host && host.contains(el) ? (el as HTMLElement) : null;
}

/** 行内 code 开关: 在 code 内 → 解包 (保持选区); 有选区 → 包裹 */
export function toggleInlineCode(host: HTMLElement | null) {
  const existing = selectionInside("code", host);
  if (existing) {
    const parent = existing.parentNode;
    if (!parent) return;
    const first = existing.firstChild;
    const last = existing.lastChild;
    while (existing.firstChild) parent.insertBefore(existing.firstChild, existing);
    parent.removeChild(existing);
    // 解包后重建选区 (否则 selection 丢失, 无法继续叠加其他记号)
    if (first && last) {
      const sel = window.getSelection();
      if (sel) {
        const range = document.createRange();
        range.setStartBefore(first);
        range.setEndAfter(last);
        sel.removeAllRanges();
        sel.addRange(range);
      }
    }
    return;
  }
  const sel = window.getSelection();
  if (!sel || sel.rangeCount === 0 || sel.isCollapsed) return;
  const range = sel.getRangeAt(0);
  const code = document.createElement("code");
  try {
    range.surroundContents(code);
  } catch {
    // 跨节点选区: 提取后重新插入
    code.appendChild(range.extractContents());
    range.insertNode(code);
  }
  sel.removeAllRanges();
  const next = document.createRange();
  next.selectNodeContents(code);
  sel.addRange(next);
}

export interface FormatToolbarProps {
  /** contentEditable 文本层 */
  host: () => HTMLElement | null;
  /** 可切换的块类型集合 (含当前); undefined = 不显示字号组 */
  sizes?: string[];
  /** 列表类型组 (ul/ol, li 另含 p=移出列表); undefined = 不显示 */
  lists?: string[];
  /** 当前生效的块类型 (草稿优先, 否则天然类型) */
  size?: string;
  onSize?: (type: string) => void;
  /** 卡片开关与类型; undefined = 不显示 */
  card?: {
    active: boolean;
    type?: string;
    onToggle: () => void;
    onType: (type: string) => void;
  };
}

export default function FormatToolbar({ host, sizes, lists, size, onSize, card }: FormatToolbarProps) {
  const [, setTick] = useState(0);
  const [linkOpen, setLinkOpen] = useState(false);
  const [linkValue, setLinkValue] = useState("");
  const savedRangeRef = useRef<Range | null>(null);
  const linkInputRef = useRef<HTMLInputElement>(null);

  // 选区变化 → 刷新记号 active 态
  useEffect(() => {
    const refresh = () => setTick((value) => value + 1);
    document.addEventListener("selectionchange", refresh);
    return () => document.removeEventListener("selectionchange", refresh);
  }, []);

  const openLink = useCallback(() => {
    const sel = window.getSelection();
    const anchor = selectionInside("a", host());
    if (anchor && sel && sel.rangeCount > 0 && sel.getRangeAt(0).collapsed) {
      // 光标停在链接内: 选中整个链接便于替换
      const range = document.createRange();
      range.selectNodeContents(anchor);
      sel.removeAllRanges();
      sel.addRange(range);
    }
    if (sel && sel.rangeCount > 0) savedRangeRef.current = sel.getRangeAt(0).cloneRange();
    setLinkValue(anchor?.getAttribute("href") ?? "");
    setLinkOpen(true);
    requestAnimationFrame(() => linkInputRef.current?.focus());
  }, [host]);

  const applyLink = useCallback(() => {
    const sel = window.getSelection();
    if (sel && savedRangeRef.current) {
      sel.removeAllRanges();
      sel.addRange(savedRangeRef.current);
    }
    const url = linkValue.trim();
    if (url) document.execCommand("createLink", false, url);
    else document.execCommand("unlink");
    setLinkOpen(false);
    host()?.focus();
  }, [linkValue, host]);

  // ⌘⇧X / ⌘E / ⌘K 挂到编辑层
  useEffect(() => {
    const element = host();
    if (!element) return;
    const onKeyDown = (event: KeyboardEvent) => {
      if (!event.metaKey) return;
      const key = event.key.toLowerCase();
      if (key === "x" && event.shiftKey) {
        event.preventDefault();
        document.execCommand("strikeThrough");
      } else if (key === "e") {
        event.preventDefault();
        toggleInlineCode(element);
      } else if (key === "k") {
        event.preventDefault();
        openLink();
      }
    };
    element.addEventListener("keydown", onKeyDown);
    return () => element.removeEventListener("keydown", onKeyDown);
  }, [host, openLink]);

  const keepSelection = (event: React.MouseEvent) => event.preventDefault();

  const markActive = (cmd: string) => {
    try {
      return document.queryCommandState(cmd);
    } catch {
      return false;
    }
  };
  const codeActive = Boolean(selectionInside("code", host()));
  const linkActive = Boolean(selectionInside("a", host()));

  const buttonClass = (active: boolean) =>
    `grid h-6 min-w-6 place-items-center rounded px-1 text-[12px] leading-none transition-colors ${
      active ? "bg-amber-400/20 text-amber-200" : "text-white/60 hover:bg-white/10 hover:text-white"
    }`;

  return (
    <span
      data-kb-chrome=""
      contentEditable={false}
      className="absolute -top-9 left-0 z-30 flex items-center gap-0.5 rounded-lg border border-amber-400/30 bg-[#141210] p-1 shadow-lg shadow-black/40"
    >
      {MARKS.map((mark) => (
        <button
          key={mark.cmd}
          type="button"
          tabIndex={-1}
          title={mark.title}
          onMouseDown={keepSelection}
          onClick={() => {
            document.execCommand(mark.cmd);
            host()?.focus();
          }}
          className={`${buttonClass(markActive(mark.cmd))} ${mark.buttonClass}`}
        >
          {mark.label}
        </button>
      ))}
      <button
        type="button"
        tabIndex={-1}
        title="行内代码 ⌘E"
        onMouseDown={keepSelection}
        onClick={() => {
          toggleInlineCode(host());
          host()?.focus();
        }}
        className={`${buttonClass(codeActive)} font-mono`}
      >
        {"</>"}
      </button>
      <button
        type="button"
        tabIndex={-1}
        title="链接 ⌘K"
        onMouseDown={keepSelection}
        onClick={openLink}
        className={buttonClass(linkActive || linkOpen)}
      >
        ⌁
      </button>

      {linkOpen && (
        <span className="ml-0.5 flex items-center gap-0.5">
          <input
            ref={linkInputRef}
            value={linkValue}
            onChange={(event) => setLinkValue(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") {
                event.preventDefault();
                applyLink();
              } else if (event.key === "Escape") {
                event.preventDefault();
                setLinkOpen(false);
                host()?.focus();
              }
              event.stopPropagation();
            }}
            placeholder="https:// 或 /kb/…(留空移除链接)"
            className="h-6 w-52 rounded border border-white/10 bg-black/40 px-1.5 text-[11px] text-white/85 outline-none placeholder:text-white/25"
          />
          <button
            type="button"
            tabIndex={-1}
            onMouseDown={keepSelection}
            onClick={applyLink}
            className="h-6 rounded bg-amber-400/20 px-1.5 text-[11px] text-amber-200 hover:bg-amber-400/30"
          >
            应用
          </button>
        </span>
      )}

      {sizes && onSize && (
        <>
          <span className="mx-0.5 h-4 w-px bg-white/10" />
          {sizes.map((candidate) => (
            <button
              key={candidate}
              type="button"
              tabIndex={-1}
              title={`块类型: ${SIZE_LABELS[candidate] ?? candidate}`}
              onMouseDown={keepSelection}
              onClick={() => onSize(candidate)}
              className={`${buttonClass(size === candidate)} ${candidate === "p" ? "" : "font-semibold"}`}
            >
              {SIZE_LABELS[candidate] ?? candidate}
            </button>
          ))}
        </>
      )}

      {lists && onSize && (
        <>
          <span className="mx-0.5 h-4 w-px bg-white/10" />
          {lists.map((candidate) => (
            <button
              key={candidate}
              type="button"
              tabIndex={-1}
              title={candidate === "ul" ? "无序列表" : candidate === "ol" ? "有序列表" : "移出列表"}
              onMouseDown={keepSelection}
              onClick={() => onSize(candidate)}
              className={buttonClass(size === candidate)}
            >
              {SIZE_LABELS[candidate] ?? candidate}
            </button>
          ))}
        </>
      )}

      {card && (
        <>
          <span className="mx-0.5 h-4 w-px bg-white/10" />
          <button
            type="button"
            tabIndex={-1}
            title="卡片 (Callout)"
            onMouseDown={keepSelection}
            onClick={card.onToggle}
            className={buttonClass(card.active)}
          >
            卡片
          </button>
          {card.active &&
            CALLOUT_TYPES.map((type) => (
              <button
                key={type}
                type="button"
                tabIndex={-1}
                title={`卡片类型: ${type}`}
                onMouseDown={keepSelection}
                onClick={() => card.onType(type)}
                className={`${buttonClass(card.type === type)} text-[10px]`}
              >
                {type}
              </button>
            ))}
        </>
      )}
    </span>
  );
}
