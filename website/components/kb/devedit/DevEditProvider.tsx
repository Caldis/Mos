"use client";

import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";

// 开发期编辑模式的全局上下文: 右下角常驻开关胶囊 (⌘⇧E)、toast 通道.
// 仅在 development 构建被挂载 (layout 侧做条件渲染, 生产死代码消除).

interface DevEditContextValue {
  editing: boolean;
  toast: (message: string) => void;
}

const DevEditContext = createContext<DevEditContextValue>({
  editing: false,
  toast: () => {},
});

export function useDevEdit() {
  return useContext(DevEditContext);
}

const MODE_KEY = "kb-devedit-mode";

export default function DevEditProvider({ children }: { children: ReactNode }) {
  const [editing, setEditing] = useState(false);
  const [toastMessage, setToastMessage] = useState<string | null>(null);
  const toastTimer = useRef<ReturnType<typeof setTimeout> | null>(null);

  // 挂载后恢复保存的编辑模式 (帧回调内落地, 避免 effect 体内同步 setState 的级联渲染)
  useEffect(() => {
    let saved = false;
    try {
      saved = window.localStorage.getItem(MODE_KEY) === "1";
    } catch {
      // 保持默认关闭
    }
    if (!saved) return;
    const frame = requestAnimationFrame(() => setEditing(true));
    return () => cancelAnimationFrame(frame);
  }, []);

  const toggle = useCallback(() => {
    setEditing((value) => {
      const next = !value;
      try {
        window.localStorage.setItem(MODE_KEY, next ? "1" : "0");
      } catch {
        // 忽略
      }
      return next;
    });
  }, []);

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (!(event.metaKey && event.shiftKey && event.key.toLowerCase() === "e")) return;
      const target = event.target as HTMLElement | null;
      if (
        target &&
        (target.isContentEditable ||
          target.tagName === "INPUT" ||
          target.tagName === "TEXTAREA")
      ) {
        return;
      }
      event.preventDefault();
      toggle();
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [toggle]);

  const toast = useCallback((message: string) => {
    setToastMessage(message);
    if (toastTimer.current) clearTimeout(toastTimer.current);
    toastTimer.current = setTimeout(() => setToastMessage(null), 3200);
  }, []);

  return (
    <DevEditContext.Provider value={{ editing, toast }}>
      {children}

      {/* 编辑模式开关: 常驻浮动胶囊 */}
      <button
        type="button"
        onClick={toggle}
        title="编辑模式 (⌘⇧E)"
        aria-pressed={editing}
        className={`fixed bottom-4 right-4 z-[70] flex h-9 items-center gap-1.5 rounded-full border px-3.5 font-mono text-[11px] tracking-wide transition-colors ${
          editing
            ? "border-amber-400/50 bg-amber-400/15 text-amber-300"
            : "border-white/10 bg-black/60 text-white/50 hover:border-white/20 hover:text-white/80"
        }`}
      >
        <svg aria-hidden viewBox="0 0 24 24" className="h-3.5 w-3.5" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round">
          <path d="M17 3a2.85 2.83 0 1 1 4 4L7.5 20.5 2 22l1.5-5.5Z" />
        </svg>
        {editing ? "编辑中" : "编辑"}
      </button>

      {toastMessage && (
        <div className="fixed bottom-16 right-4 z-[70] max-w-xs rounded-lg border border-amber-400/30 bg-[#141210] px-3.5 py-2.5 text-[12px] leading-relaxed text-amber-100/90 shadow-elevated">
          {toastMessage}
        </div>
      )}
    </DevEditContext.Provider>
  );
}
