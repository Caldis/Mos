"use client";

import { useCallback, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import { Heading } from "fumadocs-ui/components/heading";
import { devEditStore } from "@/lib/kb/devedit/store";
import { plainText, serializeMarkdown } from "@/lib/kb/devedit/serialize";
import { useDevEdit } from "./DevEditProvider";
import { useDevEditPage } from "./DevEditPage";
import FormatToolbar, { blockTypeBadge, blockTypePreviewClass } from "./FormatToolbar";

// 标题编辑包装: 锚点链接不进入编辑面; 编辑态提供行内格式与级别切换.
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
  const snapshotSerializedRef = useRef<string>("");
  const snapshotHtmlRef = useRef<string>("");
  const [isEditing, setIsEditing] = useState(false);
  const naturalType = `h${depth}`;
  const [sizeDraft, setSizeDraft] = useState<string>(naturalType);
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

  const startEdit = (event: React.MouseEvent) => {
    if (!active || isEditing || pendingDelete || !ref.current) return;
    event.preventDefault();
    snapshotHtmlRef.current = ref.current.innerHTML;
    snapshotSerializedRef.current = serializeMarkdown(ref.current);
    setSizeDraft(pendingEdit?.afterBlockType ?? naturalType);
    setIsEditing(true);
    try {
      document.execCommand("styleWithCSS", false, "false");
    } catch {
      // 环境不支持时依赖浏览器默认标签形态
    }
    requestAnimationFrame(() => ref.current?.focus());
  };

  const cancelEdit = useCallback(() => {
    if (ref.current) ref.current.innerHTML = snapshotHtmlRef.current;
    setIsEditing(false);
  }, []);

  const commit = () => {
    const span = ref.current;
    if (!page || !span) return;
    const value = serializeMarkdown(span);
    const afterBlockType = sizeDraft !== naturalType ? sizeDraft : undefined;
    setIsEditing(false);
    if (value.length === 0) {
      toast("内容为空已还原;删除请用行尾 ×");
      cancelEdit();
      return;
    }
    const textUnchanged = value === snapshotSerializedRef.current;
    const typeUnchanged = (pendingEdit?.afterBlockType ?? undefined) === afterBlockType;
    if (textUnchanged && typeUnchanged) {
      span.innerHTML = snapshotHtmlRef.current;
      return;
    }
    if (pendingEdit && value === pendingEdit.before && !afterBlockType) {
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
      blockType: naturalType,
      before: pendingEdit?.before ?? plainTextOfHtml(snapshotHtmlRef.current),
      after: value,
      afterBlockType,
      context: { prevText: "", nextText: "" },
      url: page.url,
    });
  };

  const toggleDelete = () => {
    if (!page || !line || !ref.current) return;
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
      blockType: naturalType,
      before: pendingEdit?.before ?? plainText(ref.current),
      after: "",
      context: { prevText: "", nextText: "" },
      url: page.url,
    });
  };

  // blur 守卫: 焦点移入标题块内 (工具栏输入框等) 不算离开; currentTarget 即标题元素
  const onBlockBlur = (event: React.FocusEvent) => {
    if (!isEditing) return;
    const next = event.relatedTarget as Node | null;
    if (next && event.currentTarget.contains(next)) return;
    commit();
  };

  const previewType = isEditing
    ? (sizeDraft !== naturalType ? sizeDraft : undefined)
    : pendingEdit?.afterBlockType;
  const stateClass = pendingDelete
    ? "opacity-40 line-through decoration-white/30"
    : pendingEdit
      ? "border-l-2 border-amber-400/70 bg-amber-400/5 pl-3 -ml-3"
      : "";
  const affordanceClass =
    active && !isEditing && !pendingDelete ? "cursor-text" : "";
  const typeBadge = !isEditing ? blockTypeBadge(pendingEdit?.afterBlockType) : null;

  return (
    <Heading
      as={`h${depth}` as "h2"}
      {...(rest as Record<string, unknown>)}
      onBlur={onBlockBlur}
      className={`${active ? "group/kbh relative" : ""} ${stateClass} ${affordanceClass} ${blockTypePreviewClass(previewType)}`}
    >
      <span
        ref={ref}
        data-kb-text=""
        contentEditable={isEditing}
        suppressContentEditableWarning
        onClick={active && !isEditing && !pendingDelete ? startEdit : undefined}
        onKeyDown={(event) => {
          if (!isEditing) return;
          if (event.key === "Escape") {
            event.preventDefault();
            cancelEdit();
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
        <FormatToolbar
          host={() => ref.current}
          sizes={["p", "h1", "h2", "h3"]}
          size={sizeDraft}
          onSize={(type) => setSizeDraft(type === sizeDraft ? naturalType : type)}
        />
      )}

      {active && !isEditing && (
        <span
          data-kb-chrome=""
          contentEditable={false}
          className="absolute left-full top-1/2 flex -translate-y-1/2 items-center gap-1 pl-1.5 opacity-0 transition-opacity duration-200 group-hover/kbh:opacity-100 hover:opacity-100 max-lg:left-auto max-lg:right-0 max-lg:pl-0"
        >
          {typeBadge && (
            <span className="whitespace-nowrap rounded border border-amber-400/30 bg-amber-400/10 px-1 font-mono text-[10px] leading-4 font-normal tracking-normal text-amber-300/90">
              {typeBadge}
            </span>
          )}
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

/** HTML 字符串 → 纯文本 (快照转锚文本) */
function plainTextOfHtml(html: string): string {
  const probe = document.createElement("div");
  probe.innerHTML = html;
  return plainText(probe);
}
