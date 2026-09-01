"use client";

import {
  useCallback,
  useEffect,
  useRef,
  useState,
  useSyncExternalStore,
  type ReactNode,
} from "react";
import { devEditStore } from "@/lib/kb/devedit/store";
import { plainText, serializeMarkdown } from "@/lib/kb/devedit/serialize";
import { useDevEdit } from "./DevEditProvider";
import { useDevEditPage } from "./DevEditPage";
import InsertEditor, { PendingInserts } from "./InsertEditor";
import FormatToolbar, { blockTypeBadge, blockTypePreviewClass } from "./FormatToolbar";

// 可编辑块: 编辑 (点击 contentEditable) / 删除 (行尾 ×) / 回退 (undo) /
// 插入 (块下缘悬停热区) / 行内格式与块类型 (编辑态工具栏).
//
// 架构要点:
// - 文本层 span (data-kb-text) 与 chrome (按钮/工具栏) 彻底隔离:
//   快照/序列化/无变更判定只作用于文本层, chrome 不污染 dirty 检查.
// - 无变更判定用「序列化 vs 序列化」同基准比较 (含内联标记的块不假 dirty).
// - 所有编辑期附属 UI (chrome / 插入热区 / 工具栏) 一律绝对定位:
//   进出编辑模式不改变文档流, 页面布局零位移.
// - blur 提交带 relatedTarget 守卫: 焦点移入本块内 (工具栏) 不算离开.
// - li 必须是 ul/ol 直接子元素: 块元素自身承载定位上下文, 无包装 div.

interface EditableBlockProps {
  as: "p" | "li" | "blockquote";
  children?: ReactNode;
  className?: string;
  [key: string]: unknown;
}

function useStoreVersion() {
  return useSyncExternalStore(
    (cb) => devEditStore.subscribe(cb),
    () => devEditStore.all().reduce((acc, c) => acc + c.ts, 0),
    () => 0,
  );
}

export default function EditableBlock({ as: Tag, children, className, ...rest }: EditableBlockProps) {
  const { editing: editMode, toast } = useDevEdit();
  const page = useDevEditPage();
  const line = Number(rest["data-mdx-line"] ?? 0);
  const endLine = Number(rest["data-mdx-endline"] ?? line);
  const blockRef = useRef<HTMLElement>(null);
  const textRef = useRef<HTMLSpanElement>(null);
  const snapshotHtmlRef = useRef<string | null>(null);
  const snapshotSerializedRef = useRef<string>("");
  const [isEditing, setIsEditing] = useState(false);
  const [showInsert, setShowInsert] = useState(false);
  // 块类型草稿 (编辑会话内): 与天然类型一致 = 不变更
  const [sizeDraft, setSizeDraft] = useState<string>(Tag);
  const [inCallout, setInCallout] = useState(false);
  useStoreVersion();

  const editKey = page ? `edit:${page.file}:${line}` : "";
  const deleteKey = page ? `delete:${page.file}:${line}` : "";
  const pendingEdit = editKey ? devEditStore.get(editKey) : undefined;
  const pendingDelete = deleteKey ? devEditStore.get(deleteKey) : undefined;
  const active = Boolean(editMode && page && line > 0);

  // stale 校验: before 与当前渲染文本失配 → 清理 (插入记录另行处理)
  useEffect(() => {
    if (!textRef.current || !page || !line || isEditing) return;
    const current = pendingEdit && !isEditing ? pendingEdit.before : plainText(textRef.current);
    const staleIds: string[] = [];
    if (pendingEdit && pendingEdit.before !== current) staleIds.push(pendingEdit.id);
    if (pendingDelete && pendingDelete.before !== current && (!pendingEdit || pendingDelete.before !== pendingEdit.before)) {
      staleIds.push(pendingDelete.id);
    }
    if (staleIds.length > 0) {
      const { dropped } = devEditStore.retire(staleIds);
      if (dropped > 0) toast(`源文件已更新,清理 ${dropped} 条过期变更`);
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [pendingEdit?.id, pendingDelete?.id, page?.file]);

  const contextTexts = useCallback(() => {
    const host = textRef.current?.closest("[data-mdx-line]");
    const prev = host?.previousElementSibling?.textContent ?? "";
    const next = host?.nextElementSibling?.textContent ?? "";
    return { prevText: prev.slice(0, 80), nextText: next.slice(0, 80) };
  }, []);

  const startEdit = useCallback(
    (event?: React.MouseEvent) => {
      const span = textRef.current;
      if (!span || !active || isEditing || pendingDelete) return;
      if (span.closest("[data-kb-static]")) return;
      // 含块级子元素的 li/blockquote 不进入自身编辑 (其内部段落各自可编辑)
      if (span.querySelector("p,ul,ol,pre,blockquote,table")) return;
      // 编辑模式下点击链接以编辑为先, 阻止跳转
      if (event?.target instanceof Element && event.target.closest("a")) {
        event.preventDefault();
      }
      snapshotHtmlRef.current = span.innerHTML;
      snapshotSerializedRef.current = serializeMarkdown(span);
      setSizeDraft(pendingEdit?.afterBlockType ?? Tag);
      setInCallout(Boolean(span.closest("[data-kb-callout]")));
      setIsEditing(true);
      try {
        document.execCommand("styleWithCSS", false, "false");
      } catch {
        // 环境不支持时依赖浏览器默认 (b/i/u 标签形态)
      }
      requestAnimationFrame(() => span.focus());
    },
    [active, isEditing, pendingDelete, pendingEdit, Tag],
  );

  const cancelEdit = useCallback(() => {
    const span = textRef.current;
    if (span && snapshotHtmlRef.current !== null) span.innerHTML = snapshotHtmlRef.current;
    setIsEditing(false);
  }, []);

  const commitEdit = useCallback(() => {
    const span = textRef.current;
    if (!span || !page) return;
    const after = serializeMarkdown(span);
    const afterBlockType = sizeDraft !== Tag ? sizeDraft : undefined;
    setIsEditing(false);
    if (after.length === 0) {
      cancelEdit();
      toast("内容为空已还原;删除请用行尾 ×");
      return;
    }
    const textUnchanged = after === snapshotSerializedRef.current;
    const typeUnchanged = (pendingEdit?.afterBlockType ?? undefined) === afterBlockType;
    // 无变更判定: 与编辑起点的同基准序列化比较 + 块类型草稿比较
    if (textUnchanged && typeUnchanged) {
      if (snapshotHtmlRef.current !== null) span.innerHTML = snapshotHtmlRef.current;
      return;
    }
    const before = pendingEdit?.before ?? plainTextOfHtml(snapshotHtmlRef.current ?? "");
    if (pendingEdit && after === serializeOfPlain(pendingEdit.before) && !afterBlockType) {
      // 文本改回原文且块类型还原: 移除记录, 恢复原始 children 渲染
      devEditStore.remove(pendingEdit.id);
      return;
    }
    devEditStore.upsert({
      id: editKey,
      kind: "edit",
      file: page.file,
      lang: page.lang,
      siblingFile: page.siblingFile,
      line,
      endLine,
      blockType: Tag,
      before,
      after,
      afterBlockType,
      context: contextTexts(),
      url: page.url,
    });
  }, [page, pendingEdit, editKey, line, endLine, Tag, sizeDraft, contextTexts, cancelEdit, toast]);

  const undoEdit = useCallback(() => {
    if (pendingEdit) devEditStore.remove(pendingEdit.id);
  }, [pendingEdit]);

  const toggleDelete = useCallback(() => {
    const span = textRef.current;
    if (!span || !page || !line) return;
    if (pendingDelete) {
      devEditStore.remove(pendingDelete.id);
      return;
    }
    devEditStore.upsert({
      id: deleteKey,
      kind: "delete",
      file: page.file,
      lang: page.lang,
      siblingFile: page.siblingFile,
      line,
      endLine,
      blockType: Tag,
      before: pendingEdit?.before ?? plainText(span),
      after: "",
      context: contextTexts(),
      url: page.url,
    });
  }, [page, line, endLine, Tag, pendingDelete, pendingEdit, deleteKey, contextTexts]);

  const onKeyDown = useCallback(
    (event: React.KeyboardEvent) => {
      if (!isEditing) return;
      if (event.key === "Escape") {
        event.preventDefault();
        cancelEdit();
      } else if (event.key === "Enter") {
        // 块内禁换行, Enter 即提交
        event.preventDefault();
        commitEdit();
      }
    },
    [isEditing, cancelEdit, commitEdit],
  );

  const onPaste = useCallback((event: React.ClipboardEvent) => {
    event.preventDefault();
    const text = event.clipboardData.getData("text/plain").replace(/\s+/g, " ");
    document.execCommand("insertText", false, text);
  }, []);

  // 块级 blur 守卫: 焦点移入块内 (工具栏输入框等) 不算离开
  const onBlockBlur = useCallback(
    (event: React.FocusEvent) => {
      if (!isEditing) return;
      const next = event.relatedTarget as Node | null;
      if (next && blockRef.current?.contains(next)) return;
      commitEdit();
    },
    [isEditing, commitEdit],
  );

  const previewType = isEditing
    ? (sizeDraft !== Tag ? sizeDraft : undefined)
    : pendingEdit?.afterBlockType;
  const stateClass = pendingDelete
    ? "opacity-40 line-through decoration-white/30"
    : pendingEdit
      ? "border-l-2 border-amber-400/70 bg-amber-400/5 pl-3 -ml-3"
      : "";
  const editingClass = isEditing
    ? "outline outline-1 outline-amber-400/60 rounded-sm bg-amber-400/5"
    : "";
  const affordanceClass =
    active && !isEditing && !pendingDelete ? "cursor-text hover:bg-white/[0.03]" : "";

  const BlockTag = Tag as "p";
  const typeBadge = !isEditing ? blockTypeBadge(pendingEdit?.afterBlockType) : null;

  return (
    <>
      <BlockTag
        {...(rest as Record<string, unknown>)}
        ref={blockRef as React.RefObject<HTMLParagraphElement>}
        onBlur={onBlockBlur}
        className={`${className ?? ""} ${active ? "group/kbe relative" : ""} ${stateClass} ${editingClass} ${affordanceClass} ${blockTypePreviewClass(previewType)}`}
      >
        {/* 文本层: 快照/序列化/编辑只作用于此, chrome 隔离在外 */}
        <span
          ref={textRef}
          data-kb-text=""
          style={{ display: isEditing ? "inline" : "contents" }}
          contentEditable={isEditing}
          suppressContentEditableWarning
          onClick={active && !isEditing ? startEdit : undefined}
          onKeyDown={onKeyDown}
          onPaste={isEditing ? onPaste : undefined}
        >
          {pendingEdit && !isEditing ? pendingEdit.after : children}
        </span>

        {/* 编辑态工具栏 (Enter 提交 / Esc 取消) */}
        {isEditing && (
          <FormatToolbar
            host={() => textRef.current}
            sizes={Tag === "p" ? ["p", "h1", "h2", "h3"] : undefined}
            lists={Tag === "p" ? ["ul", "ol"] : Tag === "li" ? ["ul", "ol", "p"] : undefined}
            size={sizeDraft.startsWith("callout") || sizeDraft === "uncallout" ? Tag : sizeDraft}
            onSize={(type) => setSizeDraft(type === sizeDraft ? Tag : type)}
            card={
              Tag === "p"
                ? inCallout
                  ? {
                      active: sizeDraft !== "uncallout",
                      type: sizeDraft.startsWith("callout:") ? sizeDraft.split(":")[1] : undefined,
                      onToggle: () => setSizeDraft(sizeDraft === "uncallout" ? "p" : "uncallout"),
                      onType: (type) => setSizeDraft(`callout:${type}`),
                    }
                  : {
                      active: sizeDraft.startsWith("callout"),
                      type: sizeDraft.startsWith("callout:") ? sizeDraft.split(":")[1] : undefined,
                      onToggle: () => setSizeDraft(sizeDraft.startsWith("callout") ? "p" : "callout:info"),
                      onType: (type) => setSizeDraft(`callout:${type}`),
                    }
                : undefined
            }
          />
        )}

        {/* chrome 容器: 从块右缘 left-full 起, padding 吞掉间隙 → hover 零死区 */}
        {active && !isEditing && (
          <span
            data-kb-chrome=""
            contentEditable={false}
            className="absolute left-full top-0 flex h-full items-start gap-1 pl-1.5 opacity-0 transition-opacity duration-200 group-hover/kbe:opacity-100 hover:opacity-100 max-lg:left-auto max-lg:right-0 max-lg:pl-0"
          >
            {typeBadge && (
              <span className="mt-1 whitespace-nowrap rounded border border-amber-400/30 bg-amber-400/10 px-1 font-mono text-[10px] leading-4 text-amber-300/90">
                {typeBadge}
              </span>
            )}
            {pendingEdit && !pendingDelete && (
              <button
                type="button"
                onClick={(event) => {
                  event.stopPropagation();
                  undoEdit();
                }}
                title="回退到未编辑状态"
                className="grid h-6 w-6 place-items-center rounded-md border border-white/10 bg-black/70 text-[12px] leading-none text-white/50 hover:text-white"
              >
                ↩
              </button>
            )}
            <button
              type="button"
              onClick={(event) => {
                event.stopPropagation();
                toggleDelete();
              }}
              title={pendingDelete ? "恢复此行" : "标记删除"}
              className={`grid h-6 w-6 place-items-center rounded-md border text-[12px] leading-none ${
                pendingDelete
                  ? "border-amber-400/50 bg-amber-400/15 text-amber-300"
                  : "border-white/10 bg-black/70 text-white/50 hover:text-white"
              }`}
            >
              {pendingDelete ? "↺" : "×"}
            </button>
          </span>
        )}

        {/* 块下缘插入热区: 绝对定位覆盖在块间自然间距上, 不占文档流 */}
        {active && !isEditing && !showInsert && (
          <InsertStrip onOpen={() => setShowInsert(true)} />
        )}
      </BlockTag>

      {/* 已提交待应用的插入 (常显幽灵块) */}
      {active && page && (
        <PendingInserts as={Tag} file={page.file} afterLine={endLine || line} />
      )}

      {/* 展开中的插入编辑器 (主动输入时才占位) */}
      {active && showInsert && page && (
        <InsertEditor
          as={Tag}
          page={page}
          afterLine={endLine || line}
          anchorBefore={pendingEdit?.before ?? (textRef.current ? plainText(textRef.current) : "")}
          context={contextTexts()}
          onClose={() => setShowInsert(false)}
        />
      )}
    </>
  );
}

/** HTML 字符串 → 纯文本 (快照转锚文本) */
function plainTextOfHtml(html: string): string {
  const probe = document.createElement("div");
  probe.innerHTML = html;
  return plainText(probe);
}

/** 纯文本 → 序列化基准 (无内联标记时二者等价) */
function serializeOfPlain(text: string): string {
  return text.replace(/\s+/g, " ").trim();
}

/**
 * 块间插入热区: 绝对定位覆盖在块下缘的自然间距上 (零占位).
 * hover 短延迟浮现细线与「+」; offsetClass 允许文首热区改挂上缘.
 */
export function InsertStrip({
  onOpen,
  offsetClass = "top-full",
}: {
  onOpen: () => void;
  offsetClass?: string;
}) {
  return (
    <span
      aria-hidden
      contentEditable={false}
      onClick={(event) => {
        event.stopPropagation();
        onOpen();
      }}
      className={`group/kbi absolute inset-x-0 z-10 flex h-5 cursor-pointer items-center ${offsetClass}`}
    >
      <span className="h-px w-full bg-amber-400/0 transition-colors delay-75 group-hover/kbi:bg-amber-400/40" />
      <span className="absolute left-1/2 -translate-x-1/2 rounded-full border border-amber-400/40 bg-[#141210] px-2 text-[11px] leading-4 text-amber-300 opacity-0 transition-opacity delay-75 group-hover/kbi:opacity-100">
        +
      </span>
    </span>
  );
}
