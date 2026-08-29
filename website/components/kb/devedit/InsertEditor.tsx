"use client";

import { useEffect, useRef } from "react";
import { devEditStore } from "@/lib/kb/devedit/store";
import type { DevEditPageInfo } from "./DevEditPage";

// 插入编辑器: 虚线琥珀幽灵块, 内容按 Markdown 解释 (## 标题 / - 列表项).
// Enter 换行 (支持多段), Cmd+Enter 提交, Esc 取消.

/** 已提交待应用的插入记录: 虚线幽灵块常显, 附移除按钮 */
export function PendingInserts({
  as,
  file,
  afterLine,
}: {
  as: "p" | "li" | "blockquote";
  file: string;
  afterLine: number;
}) {
  const inserts = devEditStore
    .all()
    .filter((c) => c.kind === "insert" && c.file === file && c.afterLine === afterLine)
    .sort((a, b) => (a.seq ?? 0) - (b.seq ?? 0));
  if (inserts.length === 0) return null;
  const WrapTag = (as === "li" ? "li" : "div") as "div";
  return (
    <>
      {inserts.map((change) => (
        <WrapTag
          key={change.id}
          className="my-2 list-none rounded-lg border border-dashed border-amber-400/40 bg-amber-400/5 px-3 py-2"
        >
          <div className="mb-0.5 flex items-center justify-between font-mono text-[10px] uppercase tracking-[0.18em] text-amber-300/70">
            <span>待插入</span>
            <button
              type="button"
              onClick={() => devEditStore.remove(change.id)}
              className="rounded px-1 text-[12px] normal-case tracking-normal text-white/50 hover:text-white"
              title="移除此插入"
            >
              ×
            </button>
          </div>
          <div className="whitespace-pre-wrap text-sm text-amber-100/85">{change.after}</div>
        </WrapTag>
      ))}
    </>
  );
}

export default function InsertEditor({
  as,
  page,
  afterLine,
  anchorBefore,
  context,
  onClose,
}: {
  as: "p" | "li" | "blockquote";
  page: DevEditPageInfo;
  afterLine: number;
  anchorBefore: string;
  context: { prevText: string; nextText: string };
  onClose: () => void;
}) {
  const textareaRef = useRef<HTMLTextAreaElement>(null);

  useEffect(() => {
    textareaRef.current?.focus();
  }, []);

  const commit = () => {
    const value = textareaRef.current?.value.trim() ?? "";
    if (value.length === 0) {
      onClose();
      return;
    }
    const seq = devEditStore
      .all()
      .filter((c) => c.kind === "insert" && c.file === page.file && c.afterLine === afterLine)
      .length;
    devEditStore.upsert({
      id: `insert:${page.file}:${afterLine}:${seq}:${Date.now()}`,
      kind: "insert",
      file: page.file,
      lang: page.lang,
      siblingFile: page.siblingFile,
      line: afterLine,
      afterLine,
      seq,
      blockType: as === "li" ? "li" : "markdown",
      before: anchorBefore,
      after: as === "li" && !value.startsWith("-") ? `- ${value}` : value,
      context,
      url: page.url,
      ts: Date.now(),
    });
    onClose();
  };

  const WrapTag = (as === "li" ? "li" : "div") as "div";

  return (
    <WrapTag className="my-2 list-none rounded-lg border border-dashed border-amber-400/50 bg-amber-400/5 p-2">
      <div className="mb-1 flex items-center justify-between font-mono text-[10px] uppercase tracking-[0.18em] text-amber-300/70">
        <span>待插入</span>
        <span className="normal-case tracking-normal">Cmd+Enter 提交 · Esc 取消</span>
      </div>
      <textarea
        ref={textareaRef}
        rows={2}
        placeholder={
          as === "li"
            ? "输入列表项内容"
            : "输入要插入的内容;支持 Markdown(## 标题、- 列表项),允许多段"
        }
        className="w-full resize-y rounded-md border border-white/10 bg-black/40 p-2 text-sm text-white/85 outline-hidden placeholder:text-white/30"
        onKeyDown={(event) => {
          if (event.key === "Escape") {
            event.preventDefault();
            onClose();
          } else if (event.key === "Enter" && event.metaKey) {
            event.preventDefault();
            commit();
          }
        }}
        onBlur={commit}
      />
    </WrapTag>
  );
}
