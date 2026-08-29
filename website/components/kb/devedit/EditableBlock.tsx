"use client";

import {
  useCallback,
  useEffect,
  useRef,
  useState,
  useSyncExternalStore,
  type ReactNode,
} from "react";
import { devEditStore, type DraftChange } from "@/lib/kb/devedit/store";
import { plainText, serializeMarkdown } from "@/lib/kb/devedit/serialize";
import { useDevEdit } from "./DevEditProvider";
import { useDevEditPage } from "./DevEditPage";
import InsertEditor, { PendingInserts } from "./InsertEditor";

// 可编辑块: 编辑 (点击 contentEditable) / 删除 (右缘 × 置灰可恢复) /
// 插入 (块下缘 hover 分隔线). 三种 pending 态统一琥珀色系.
//
// HTML 合法性约束: li 必须是 ul/ol 直接子元素, 因此块元素自身承载
// 编辑态与定位上下文 (relative), 不引入包装 div; 插入幽灵块经
// fragment 以兄弟节点形式渲染 (li 的幽灵块同为 li).

interface EditableBlockProps {
  as: "p" | "li" | "blockquote";
  children?: ReactNode;
  className?: string;
  [key: string]: unknown;
}

function useStoreSnapshot() {
  return useSyncExternalStore(
    (cb) => devEditStore.subscribe(cb),
    () => devEditStore.all().length + ":" + devEditStore.orphanList().length,
    () => "0:0",
  );
}

export default function EditableBlock({ as: Tag, children, className, ...rest }: EditableBlockProps) {
  const { editing: editMode, toast } = useDevEdit();
  const page = useDevEditPage();
  const line = Number(rest["data-mdx-line"] ?? 0);
  const endLine = Number(rest["data-mdx-endline"] ?? line);
  const ref = useRef<HTMLElement | null>(null);
  const snapshotRef = useRef<string | null>(null);
  const [isEditing, setIsEditing] = useState(false);
  const [showInsert, setShowInsert] = useState(false);
  useStoreSnapshot();

  const editKey = page ? `edit:${page.file}:${line}` : "";
  const deleteKey = page ? `delete:${page.file}:${line}` : "";
  const pendingEdit = editKey ? devEditStore.get(editKey) : undefined;
  const pendingDelete = deleteKey ? devEditStore.get(deleteKey) : undefined;

  // stale 校验: 记录存在但 before 与当前渲染文本失配 → 清理 (插入记录另行处理)
  useEffect(() => {
    if (!ref.current || !page || !line) return;
    const current = plainText(ref.current);
    const staleIds: string[] = [];
    if (pendingEdit && pendingEdit.before !== current) staleIds.push(pendingEdit.id);
    if (pendingDelete && pendingDelete.before !== current) staleIds.push(pendingDelete.id);
    if (staleIds.length > 0) {
      const { dropped } = devEditStore.retire(staleIds);
      if (dropped > 0) toast(`源文件已更新,清理 ${dropped} 条过期变更`);
    }
    // 仅在挂载与记录变化时校验
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [pendingEdit?.id, pendingDelete?.id, page?.file]);

  const contextTexts = useCallback(() => {
    const element = ref.current;
    const prev = element?.previousElementSibling?.textContent ?? "";
    const next = element?.nextElementSibling?.textContent ?? "";
    return { prevText: prev.slice(0, 80), nextText: next.slice(0, 80) };
  }, []);

  const startEdit = useCallback(() => {
    const element = ref.current;
    if (!element || !editMode || !page || !line || isEditing || pendingDelete) return;
    if (element.closest("[data-kb-static]")) return;
    snapshotRef.current = element.innerHTML;
    setIsEditing(true);
    requestAnimationFrame(() => {
      element.focus();
    });
  }, [editMode, page, line, isEditing, pendingDelete]);

  const cancelEdit = useCallback(() => {
    const element = ref.current;
    if (element && snapshotRef.current !== null) element.innerHTML = snapshotRef.current;
    setIsEditing(false);
  }, []);

  const commitEdit = useCallback(() => {
    const element = ref.current;
    if (!element || !page) return;
    const after = serializeMarkdown(element);
    const before = pendingEdit?.before ?? plainText(
      (() => {
        const probe = document.createElement("div");
        probe.innerHTML = snapshotRef.current ?? "";
        return probe;
      })(),
    );
    setIsEditing(false);
    if (after.length === 0) {
      cancelEdit();
      toast("内容为空已还原;删除请用行尾 ×");
      return;
    }
    if (after === before) {
      // 改回原文: 移除记录
      if (pendingEdit) devEditStore.remove(pendingEdit.id);
      if (snapshotRef.current !== null) element.innerHTML = snapshotRef.current;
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

  const toggleDelete = useCallback(() => {
    const element = ref.current;
    if (!element || !page || !line) return;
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
      before: pendingEdit?.before ?? plainText(element),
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

  const active = editMode && page && line > 0;
  const stateClass = pendingDelete
    ? "opacity-40 line-through decoration-white/30"
    : pendingEdit
      ? "border-l-2 border-amber-400/70 bg-amber-400/5 pl-3 -ml-3"
      : "";
  const editingClass = isEditing
    ? "outline outline-1 outline-amber-400/60 rounded-sm bg-amber-400/5"
    : "";

  const BlockTag = Tag as "p";

  return (
    <>
      <BlockTag
        {...(rest as Record<string, unknown>)}
        ref={ref as never}
        className={`${className ?? ""} ${active ? "group/kbe relative" : ""} ${stateClass} ${editingClass}`}
        contentEditable={isEditing}
        suppressContentEditableWarning
        onClick={active && !isEditing ? startEdit : undefined}
        onBlur={isEditing ? commitEdit : undefined}
        onKeyDown={onKeyDown}
        onPaste={isEditing ? onPaste : undefined}
      >
        {/* pending edit 且未在编辑: 展示改后文本 (所见即所得) */}
        {pendingEdit && !isEditing ? pendingEdit.after : children}

        {active && !isEditing && (
          <button
            type="button"
            contentEditable={false}
            onClick={(event) => {
              event.stopPropagation();
              toggleDelete();
            }}
            title={pendingDelete ? "恢复此行" : "标记删除"}
            className={`absolute -right-8 top-0 hidden h-6 w-6 shrink-0 place-items-center rounded-md border text-[12px] leading-none opacity-0 transition-opacity delay-[120ms] group-hover/kbe:grid group-hover/kbe:opacity-100 max-lg:right-0 ${
              pendingDelete
                ? "border-amber-400/50 bg-amber-400/15 text-amber-300"
                : "border-white/10 bg-black/70 text-white/50 hover:text-white"
            }`}
          >
            {pendingDelete ? "↺" : "×"}
          </button>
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
          anchorBefore={pendingEdit?.before ?? (ref.current ? plainText(ref.current) : "")}
          context={contextTexts()}
          onClose={() => setShowInsert(false)}
        />
      )}
    </>
  );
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
