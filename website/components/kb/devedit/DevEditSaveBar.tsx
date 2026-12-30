"use client";

import { useEffect, useState, useSyncExternalStore } from "react";
import { devEditStore } from "@/lib/kb/devedit/store";
import { useDevEdit } from "./DevEditProvider";
import { blockTypeBadge } from "./FormatToolbar";

// 侧栏保存栏 (banner 槽位): dirty 或存在已保存草稿时出现.
// 保存 → POST /__kb-draft/save (dev rewrite → sidecar) 写 .kb-drafts/pending.json;
// GET /__kb-draft/pending 对账「已保存待应用」态; 丢弃需 3 秒内二次确认.

export default function DevEditSaveBar() {
  const { toast } = useDevEdit();
  const version = useSyncExternalStore(
    (cb) => devEditStore.subscribe(cb),
    () => JSON.stringify(devEditStore.all().map((c) => c.id + c.ts)),
    () => "[]",
  );
  const [savedAt, setSavedAt] = useState<string | null>(null);
  const [savedCount, setSavedCount] = useState(0);
  const [confirmingDiscard, setConfirmingDiscard] = useState(false);
  const [showOrphans, setShowOrphans] = useState(false);
  const [showList, setShowList] = useState(false);

  const changes = devEditStore.all();
  const orphans = devEditStore.orphanList();
  const fileCount = devEditStore.fileCount();

  // 挂载时对账既有草稿文件
  useEffect(() => {
    fetch("/__kb-draft/pending/")
      .then((res) => (res.ok ? res.json() : null))
      .then((data) => {
        if (data?.savedAt) {
          setSavedAt(data.savedAt);
          setSavedCount(Array.isArray(data.changes) ? data.changes.length : 0);
        }
      })
      .catch(() => {});
  }, []);

  useEffect(() => {
    if (!confirmingDiscard) return;
    const timer = setTimeout(() => setConfirmingDiscard(false), 3000);
    return () => clearTimeout(timer);
  }, [confirmingDiscard]);

  if (changes.length === 0 && orphans.length === 0 && !savedAt) return null;
  void version;

  const save = async () => {
    const payload = {
      version: 1,
      savedAt: new Date().toISOString(),
      changes,
    };
    try {
      const res = await fetch("/__kb-draft/save/", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      });
      if (!res.ok) throw new Error(String(res.status));
      setSavedAt(payload.savedAt);
      setSavedCount(changes.length);
      toast(`已写入草稿 ${changes.length} 条;可让 AI agent 读取 .kb-drafts/pending.json 应用`);
    } catch {
      toast("保存失败:dev sidecar 未响应(npm run dev 会自动拉起)");
    }
  };

  const discard = () => {
    if (!confirmingDiscard) {
      setConfirmingDiscard(true);
      return;
    }
    devEditStore.discardAll();
    setConfirmingDiscard(false);
  };

  const timeLabel = savedAt
    ? new Date(savedAt).toLocaleTimeString("zh-CN", { hour: "2-digit", minute: "2-digit" })
    : null;

  return (
    <div className="mb-2 rounded-lg border border-amber-400/30 bg-amber-400/5 p-2.5 text-[12px]">
      <div className="mb-1.5 flex items-center justify-between text-amber-200/90">
        <button
          type="button"
          onClick={() => setShowList((value) => !value)}
          className="text-left hover:text-amber-100"
          title="展开变更清单"
        >
          未保存变更 {changes.length} 处 · {fileCount} 个文件 {showList ? "▾" : "▸"}
        </button>
        {orphans.length > 0 && (
          <button
            type="button"
            onClick={() => setShowOrphans((value) => !value)}
            className="rounded px-1 font-mono text-[10px] uppercase tracking-wide text-amber-300/80 hover:text-amber-200"
          >
            游离 {orphans.length}
          </button>
        )}
      </div>

      {showList && changes.length > 0 && (
        <div className="mb-2 max-h-48 space-y-1 overflow-y-auto rounded-md border border-white/10 bg-black/40 p-1.5">
          {[...changes]
            .sort((a, b) => a.file.localeCompare(b.file) || a.line - b.line)
            .map((change) => (
              <div key={change.id} className="flex items-start gap-1.5">
                <span className="shrink-0 rounded bg-white/8 px-1 font-mono text-[9px] uppercase leading-4 text-white/50">
                  {change.kind === "edit" ? "改" : change.kind === "delete" ? "删" : change.kind === "insert" ? "增" : "题"}
                </span>
                {change.afterBlockType && (
                  <span className="shrink-0 rounded border border-amber-400/30 bg-amber-400/10 px-1 font-mono text-[9px] leading-4 text-amber-300/90">
                    {blockTypeBadge(change.afterBlockType)}
                  </span>
                )}
                <span className="min-w-0 flex-1">
                  <span className="block truncate font-mono text-[10px] text-white/35">
                    {change.file}:{change.kind === "insert" ? `+${change.afterLine}` : change.line}
                  </span>
                  <span className="line-clamp-2 text-white/65">
                    {change.kind === "delete" ? change.before : change.after}
                  </span>
                </span>
                <button
                  type="button"
                  onClick={() => devEditStore.remove(change.id)}
                  title="移除此变更"
                  className="shrink-0 rounded px-1 text-white/40 hover:text-white"
                >
                  ×
                </button>
              </div>
            ))}
        </div>
      )}

      {showOrphans && orphans.length > 0 && (
        <div className="mb-2 space-y-1.5 rounded-md border border-white/10 bg-black/40 p-2">
          {orphans.map((orphan) => (
            <div key={orphan.id} className="flex items-start justify-between gap-2">
              <span className="line-clamp-2 text-white/60">{orphan.after}</span>
              <button
                type="button"
                onClick={() => {
                  navigator.clipboard?.writeText(orphan.after).then(() => toast("已复制"));
                }}
                className="shrink-0 rounded border border-white/10 px-1.5 text-[10px] text-white/50 hover:text-white"
              >
                复制
              </button>
            </div>
          ))}
          <button
            type="button"
            onClick={() => devEditStore.clearOrphans()}
            className="w-full rounded border border-white/10 px-1.5 py-0.5 text-[10px] text-white/40 hover:text-white/70"
          >
            清空游离草稿
          </button>
        </div>
      )}

      <div className="flex items-center gap-1.5">
        <button
          type="button"
          onClick={save}
          disabled={changes.length === 0}
          className="h-7 flex-1 rounded-md border border-amber-400/50 bg-amber-400/15 font-medium text-amber-200 transition-colors hover:bg-amber-400/25 disabled:opacity-40"
        >
          保存草稿
        </button>
        <button
          type="button"
          onClick={discard}
          className={`h-7 rounded-md border px-2 transition-colors ${
            confirmingDiscard
              ? "border-red-400/60 bg-red-400/15 text-red-300"
              : "border-white/10 text-white/50 hover:text-white/80"
          }`}
        >
          {confirmingDiscard ? "确认丢弃?" : "丢弃全部"}
        </button>
      </div>

      {timeLabel && (
        <div className="mt-1.5 flex items-center justify-between gap-2 font-mono text-[10px] text-white/40">
          <span>已保存 {timeLabel} · {savedCount} 条待 agent 应用</span>
          <button
            type="button"
            onClick={() => {
              navigator.clipboard
                ?.writeText(
                  "请按 knowledge-sync skill 的「所见即所得草稿应用」流程, 应用 website/.kb-drafts/pending.json 中的知识库草稿;应用后必须完成 en/zh 姊妹文件的语义同步。",
                )
                .then(() => toast("已复制,可直接发给 AI agent"));
            }}
            className="shrink-0 rounded border border-white/10 px-1.5 py-0.5 text-white/50 hover:text-white"
          >
            复制 agent 指令
          </button>
        </div>
      )}
    </div>
  );
}
