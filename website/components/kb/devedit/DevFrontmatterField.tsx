"use client";

import { useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import { devEditStore } from "@/lib/kb/devedit/store";
import { useDevEdit } from "./DevEditProvider";
import { useDevEditPage } from "./DevEditPage";

// frontmatter (title/description) 的开发期编辑包装:
// 点击进入纯文本编辑, 记录 kind: frontmatter + field

export default function DevFrontmatterField({
  field,
  original,
  children,
}: {
  field: "title" | "description";
  original: string;
  children: ReactNode;
}) {
  const { editing: editMode, toast } = useDevEdit();
  const page = useDevEditPage();
  const ref = useRef<HTMLSpanElement>(null);
  const [isEditing, setIsEditing] = useState(false);
  useSyncExternalStore(
    (cb) => devEditStore.subscribe(cb),
    () => devEditStore.all().length,
    () => 0,
  );

  const key = page ? `frontmatter:${page.file}:${field}` : "";
  const pending = key ? devEditStore.get(key) : undefined;

  if (!page) return <>{children}</>;

  const commit = () => {
    const value = (ref.current?.textContent ?? "").replace(/\s+/g, " ").trim();
    setIsEditing(false);
    if (value.length === 0) {
      toast("内容为空已还原");
      return;
    }
    if (value === original) {
      if (pending) devEditStore.remove(pending.id);
      return;
    }
    devEditStore.upsert({
      id: key,
      kind: "frontmatter",
      file: page.file,
      lang: page.lang,
      siblingFile: page.siblingFile,
      line: 0,
      blockType: "frontmatter",
      field,
      before: original,
      after: value,
      context: { prevText: "", nextText: "" },
      url: page.url,
      ts: Date.now(),
    });
  };

  return (
    <span
      ref={ref}
      contentEditable={isEditing}
      suppressContentEditableWarning
      onClick={editMode && !isEditing ? () => {
        setIsEditing(true);
        requestAnimationFrame(() => ref.current?.focus());
      } : undefined}
      onBlur={isEditing ? commit : undefined}
      onKeyDown={(event) => {
        if (!isEditing) return;
        if (event.key === "Escape") {
          event.preventDefault();
          if (ref.current) ref.current.textContent = pending?.after ?? original;
          setIsEditing(false);
        } else if (event.key === "Enter") {
          event.preventDefault();
          commit();
        }
      }}
      className={
        pending && !isEditing
          ? "border-l-2 border-amber-400/70 bg-amber-400/5 pl-2"
          : isEditing
            ? "rounded-sm bg-amber-400/5 outline outline-1 outline-amber-400/60"
            : editMode
              ? "cursor-text"
              : undefined
      }
    >
      {pending && !isEditing ? pending.after : children}
      {pending && !isEditing && (
        <button
          type="button"
          contentEditable={false}
          onClick={(event) => {
            event.stopPropagation();
            devEditStore.remove(pending.id);
          }}
          title="回退到未编辑状态"
          className="ml-2 inline-grid h-5 w-5 place-items-center rounded border border-white/10 bg-black/70 align-middle text-[11px] font-normal leading-none text-white/50 hover:text-white"
        >
          ↩
        </button>
      )}
    </span>
  );
}
