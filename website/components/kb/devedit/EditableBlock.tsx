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

// 可编辑块: 编辑 (点击 contentEditable) / 删除 (行尾 ×) / 回退 (undo) /
// 插入 (块下缘分隔线). 三种 pending 态统一琥珀色系.
//
// 架构要点:
// - 文本层 span (data-kb-text) 与 chrome (按钮容器) 彻底隔离:
//   快照/序列化/无变更判定只作用于文本层, chrome 不再污染 dirty 检查.
// - 无变更判定用「序列化 vs 序列化」同基准比较 (含内联标记的块不再假 dirty).
// - chrome 容器从块右缘 left-full 起、以 padding 吞掉间隙: hover 零死区.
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
  const textRef = useRef<HTMLSpanElement>(null);
  const snapshotHtmlRef = useRef<string | null>(null);
  const snapshotSerializedRef = useRef<string>("");
  const [isEditing, setIsEditing] = useState(false);
  const [showInsert, setShowInsert] = useState(false);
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
      setIsEditing(true);
      requestAnimationFrame(() => span.focus());
    },
    [active, isEditing, pendingDelete],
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
    setIsEditing(false);
    if (after.length === 0) {
      cancelEdit();
      toast("内容为空已还原;删除请用行尾 ×");
      return;
    }
    // 无变更判定: 与编辑起点的同基准序列化比较
    if (after === snapshotSerializedRef.current) {
      if (snapshotHtmlRef.current !== null) span.innerHTML = snapshotHtmlRef.current;
      return;
    }
    const before = pendingEdit?.before ?? plainTextOfHtml(snapshotHtmlRef.current ?? "");
    if (pendingEdit && after === serializeOfPlain(pendingEdit.before)) {
      // 改回了原文: 移除记录, 恢复原始 children 渲染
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
      context: contextTexts(),
      url: page.url,
      ts: Date.now(),
    });
  }, [page, pendingEdit, editKey, line, endLine, Tag, contextTexts, cancelEdit, toast]);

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
      ts: Date.now(),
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

  return (
    <>
      <BlockTag
        {...(rest as Record<string, unknown>)}
        className={`${className ?? ""} ${active ? "group/kbe relative" : ""} ${stateClass} ${editingClass} ${affordanceClass}`}
      >
        {/* 文本层: 快照/序列化/编辑只作用于此, chrome 隔离在外 */}
        <span
          ref={textRef}
          data-kb-text=""
          style={{ display: isEditing ? "inline" : "contents" }}
          contentEditable={isEditing}
          suppressContentEditableWarning
          onClick={active && !isEditing ? startEdit : undefined}
          onBlur={isEditing ? commitEdit : undefined}
          onKeyDown={onKeyDown}
          onPaste={isEditing ? onPaste : undefined}
        >
          {pendingEdit && !isEditing ? pendingEdit.after : children}
        </span>

        {/* 编辑中提示 */}
        {isEditing && (
          <span
            contentEditable={false}
            className="absolute -top-5 right-0 rounded border border-amber-400/30 bg-[#141210] px-1.5 font-mono text-[10px] leading-4 text-amber-300/80"
          >
            Enter 提交 · Esc 取消
          </span>
        )}

        {/* chrome 容器: 从块右缘 left-full 起, padding 吞掉间隙 → hover 零死区 */}
        {active && !isEditing && (
          <span
            data-kb-chrome=""
            contentEditable={false}
            className="absolute left-full top-0 flex h-full items-start gap-1 pl-1.5 opacity-0 transition-opacity duration-200 group-hover/kbe:opacity-100 hover:opacity-100 max-lg:left-auto max-lg:right-0 max-lg:pl-0"
          >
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
      </BlockTag>

      {/* 已提交待应用的插入 (常显幽灵块) */}
      {active && page && (
        <PendingInserts as={Tag} file={page.file} afterLine={endLine || line} />
      )}

      {/* 块下缘插入 affordance (li 的幽灵块同为 li, 保持 HTML 合法) */}
      {active && !isEditing && !showInsert && (
        <InsertStrip as={Tag} onOpen={() => setShowInsert(true)} />
      )}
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

/** 块间细分隔线 + 居中「+」(hover 100ms 延迟出现) */
export function InsertStrip({ as, onOpen }: { as: "p" | "li" | "blockquote"; onOpen: () => void }) {
  const StripTag = (as === "li" ? "li" : "div") as "div";
  return (
    <StripTag
      aria-hidden
      className="group/kbi relative -my-2 flex h-4 list-none cursor-pointer items-center"
      onClick={onOpen}
    >
      <span className="h-px w-full bg-amber-400/0 transition-colors delay-100 group-hover/kbi:bg-amber-400/40" />
      <span className="absolute left-1/2 -translate-x-1/2 rounded-full border border-amber-400/40 bg-[#141210] px-2 text-[11px] leading-4 text-amber-300 opacity-0 transition-opacity delay-100 group-hover/kbi:opacity-100">
        +
      </span>
    </StripTag>
  );
}
