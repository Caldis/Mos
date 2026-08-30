"use client";

import { useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import { Heading } from "fumadocs-ui/components/heading";
import { devEditStore } from "@/lib/kb/devedit/store";
import { useDevEdit } from "./DevEditProvider";
import { useDevEditPage } from "./DevEditPage";

// 标题编辑包装: 标题按纯文本编辑 (锚点链接不进入编辑面).
// 编辑起点在进入编辑时快照 (提交后取值会读到编辑后文本, 那是一个真实踩过的坑).

export default function DevHeading({
  depth,
  children,
  ...rest
}: {
  depth: 1 | 2 | 3 | 4 | 5 | 6;
  children?: ReactNode;
  [key: string]: unknown;
}) {
  const { editing: editMode, toast } = useDevEdit();
  const page = useDevEditPage();
  const line = Number(rest["data-mdx-line"] ?? 0);
  const ref = useRef<HTMLSpanElement>(null);
  const snapshotRef = useRef<string>("");
  const [isEditing, setIsEditing] = useState(false);
  useSyncExternalStore(
    (cb) => devEditStore.subscribe(cb),
    () => devEditStore.all().reduce((acc, c) => acc + c.ts, 0),
    () => 0,
  );

  const editKey = page ? `edit:${page.file}:${line}` : "";
  const deleteKey = page ? `delete:${page.file}:${line}` : "";
  const pendingEdit = editKey ? devEditStore.get(editKey) : undefined;
  const pendingDelete = deleteKey ? devEditStore.get(deleteKey) : undefined;
  const active = Boolean(editMode && page && line > 0);

  const currentText = () => (ref.current?.textContent ?? "").replace(/\s+/g, " ").trim();

  const startEdit = (event: React.MouseEvent) => {
    if (!active || isEditing || pendingDelete) return;
    event.preventDefault();
    snapshotRef.current = currentText();
    setIsEditing(true);
    requestAnimationFrame(() => ref.current?.focus());
  };

  const commit = () => {
    if (!page) return;
    const value = currentText();
    setIsEditing(false);
    if (value.length === 0) {
      toast("内容为空已还原;删除请用行尾 ×");
      if (ref.current) ref.current.textContent = snapshotRef.current;
      return;
    }
    // 无变更: 与编辑起点快照比较
    if (value === snapshotRef.current) return;
    if (pendingEdit && value === pendingEdit.before) {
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
      blockType: `h${depth}`,
      before: pendingEdit?.before ?? snapshotRef.current,
      after: value,
      context: { prevText: "", nextText: "" },
      url: page.url,
      ts: Date.now(),
    });
  };

  const toggleDelete = () => {
    if (!page || !line) return;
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
      blockType: `h${depth}`,
      before: pendingEdit?.before ?? currentText(),
      after: "",
      context: { prevText: "", nextText: "" },
      url: page.url,
      ts: Date.now(),
    });
  };

  const stateClass = pendingDelete
    ? "opacity-40 line-through decoration-white/30"
    : pendingEdit
      ? "border-l-2 border-amber-400/70 bg-amber-400/5 pl-3 -ml-3"
      : "";
  const affordanceClass =
    active && !isEditing && !pendingDelete ? "cursor-text" : "";

  return (
    <Heading
      as={`h${depth}` as "h2"}
      {...(rest as Record<string, unknown>)}
      className={`${active ? "group/kbh relative" : ""} ${stateClass} ${affordanceClass}`}
    >
      <span
        ref={ref}
        contentEditable={isEditing}
        suppressContentEditableWarning
        onClick={active && !isEditing && !pendingDelete ? startEdit : undefined}
        onBlur={isEditing ? commit : undefined}
        onKeyDown={(event) => {
          if (!isEditing) return;
          if (event.key === "Escape") {
            event.preventDefault();
            if (ref.current) ref.current.textContent = snapshotRef.current;
            setIsEditing(false);
          } else if (event.key === "Enter") {
            event.preventDefault();
            commit();
          }
        }}
        className={isEditing ? "rounded-sm bg-amber-400/5 outline outline-1 outline-amber-400/60" : undefined}
      >
        {pendingEdit && !isEditing ? pendingEdit.after : children}
      </span>

      {isEditing && (
        <span
          contentEditable={false}
          className="absolute -top-5 right-0 rounded border border-amber-400/30 bg-[#141210] px-1.5 font-mono text-[10px] leading-4 font-normal tracking-normal text-amber-300/80"
        >
          Enter 提交 · Esc 取消
        </span>
      )}

      {active && !isEditing && (
        <span
          data-kb-chrome=""
          contentEditable={false}
          className="absolute left-full top-1/2 flex -translate-y-1/2 items-center gap-1 pl-1.5 opacity-0 transition-opacity duration-200 group-hover/kbh:opacity-100 hover:opacity-100 max-lg:left-auto max-lg:right-0 max-lg:pl-0"
        >
          {pendingEdit && !pendingDelete && (
            <button
              type="button"
              onClick={(event) => {
                event.preventDefault();
                event.stopPropagation();
                devEditStore.remove(pendingEdit.id);
              }}
              title="回退到未编辑状态"
              className="grid h-6 w-6 place-items-center rounded-md border border-white/10 bg-black/70 text-[12px] font-normal leading-none text-white/50 hover:text-white"
            >
              ↩
            </button>
          )}
          <button
            type="button"
            onClick={(event) => {
              event.preventDefault();
              event.stopPropagation();
              toggleDelete();
            }}
            title={pendingDelete ? "恢复此行" : "标记删除"}
            className={`grid h-6 w-6 place-items-center rounded-md border text-[12px] font-normal leading-none ${
              pendingDelete
                ? "border-amber-400/50 bg-amber-400/15 text-amber-300"
                : "border-white/10 bg-black/70 text-white/50 hover:text-white"
            }`}
          >
            {pendingDelete ? "↺" : "×"}
          </button>
        </span>
      )}
    </Heading>
  );
}
