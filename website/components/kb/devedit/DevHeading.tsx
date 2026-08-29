"use client";

import { useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import { Heading } from "fumadocs-ui/components/heading";
import { devEditStore } from "@/lib/kb/devedit/store";
import { useDevEdit } from "./DevEditProvider";
import { useDevEditPage } from "./DevEditPage";

// 标题编辑包装: 标题通常为纯文本, 编辑时以纯文本 span 替换内容
// (锚点链接不进入编辑面). agent 应用标题变更后需检查旧锚点 (skill 约定).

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
  const [isEditing, setIsEditing] = useState(false);
  useSyncExternalStore(
    (cb) => devEditStore.subscribe(cb),
    () => devEditStore.all().length,
    () => 0,
  );

  const editKey = page ? `edit:${page.file}:${line}` : "";
  const deleteKey = page ? `delete:${page.file}:${line}` : "";
  const pendingEdit = editKey ? devEditStore.get(editKey) : undefined;
  const pendingDelete = deleteKey ? devEditStore.get(deleteKey) : undefined;
  const active = editMode && page && line > 0;

  const originalText = () =>
    (ref.current?.textContent ?? "").replace(/\s+/g, " ").trim();

  const commit = () => {
    if (!page) return;
    const value = originalText();
    setIsEditing(false);
    if (value.length === 0) {
      toast("内容为空已还原;删除请用行尾 ×");
      if (ref.current) ref.current.textContent = pendingEdit?.before ?? "";
      return;
    }
    const before = pendingEdit?.before ?? value;
    if (pendingEdit && value === pendingEdit.before) {
      devEditStore.remove(pendingEdit.id);
      return;
    }
    if (!pendingEdit && value === before) return;
    devEditStore.upsert({
      id: editKey,
      kind: "edit",
      file: page.file,
      lang: page.lang,
      siblingFile: page.siblingFile,
      line,
      blockType: `h${depth}`,
      before: pendingEdit?.before ?? before,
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
      before: pendingEdit?.after ?? originalText(),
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

  return (
    <Heading
      as={`h${depth}` as "h2"}
      {...(rest as Record<string, unknown>)}
      className={`${active ? "group/kbh relative" : ""} ${stateClass}`}
    >
      <span
        ref={ref}
        contentEditable={isEditing}
        suppressContentEditableWarning
        onClick={
          active && !isEditing && !pendingDelete
            ? (event) => {
                // 避免命中锚点链接跳转
                event.preventDefault();
                setIsEditing(true);
                if (ref.current && pendingEdit) ref.current.textContent = pendingEdit.after;
                requestAnimationFrame(() => ref.current?.focus());
              }
            : undefined
        }
        onBlur={isEditing ? commit : undefined}
        onKeyDown={(event) => {
          if (!isEditing) return;
          if (event.key === "Escape") {
            event.preventDefault();
            if (ref.current) ref.current.textContent = pendingEdit?.before ?? "";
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

      {active && !isEditing && (
        <button
          type="button"
          contentEditable={false}
          onClick={(event) => {
            event.preventDefault();
            event.stopPropagation();
            toggleDelete();
          }}
          title={pendingDelete ? "恢复此行" : "标记删除"}
          className={`absolute -right-8 top-1/2 hidden h-6 w-6 -translate-y-1/2 place-items-center rounded-md border text-[12px] leading-none opacity-0 transition-opacity delay-[120ms] group-hover/kbh:grid group-hover/kbh:opacity-100 max-lg:right-0 ${
            pendingDelete
              ? "border-amber-400/50 bg-amber-400/15 text-amber-300"
              : "border-white/10 bg-black/70 text-white/50 hover:text-white"
          }`}
        >
          {pendingDelete ? "↺" : "×"}
        </button>
      )}
    </Heading>
  );
}
