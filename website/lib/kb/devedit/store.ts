// 开发期编辑草稿的全局脏存储 (模块单例).
// - localStorage 持久化: 跨页面切换与刷新存续
// - storage 事件合并: 多标签按 (file+line+kind) 新时间戳 last-writer-wins
// - 订阅接口驱动保存栏与块级 overlay

export type ChangeKind = "edit" | "delete" | "insert" | "frontmatter";

export interface DraftChange {
  id: string;
  kind: ChangeKind;
  /** 内容目录相对路径, e.g. "faq/index.zh.mdx" */
  file: string;
  lang: string;
  siblingFile: string;
  /** edit/delete: 块起始行; insert: 无意义 (用 afterLine) */
  line: number;
  endLine?: number;
  blockType: string;
  /** 渲染后的纯文本 (定位校验锚) */
  before: string;
  /** Markdown 风味的目标文本 */
  after: string;
  /**
   * edit 专用: 块类型变更目标.
   * h1|h2|h3 = 改写为对应级别标题; p = 标题降为正文;
   * callout = 包裹进 <Callout>; uncallout = 移出所在 <Callout> 包裹.
   * 缺省 = 块类型不变.
   */
  afterBlockType?: string;
  context: { prevText: string; nextText: string };
  /** insert 专用: 锚块起始行, 文首为 0 */
  afterLine?: number;
  /** insert 专用: 同锚多次插入的次序 */
  seq?: number;
  /** frontmatter 专用: title | description */
  field?: string;
  url: string;
  ts: number;
}

const STORAGE_KEY = "kb-devedit-drafts";

type Listener = () => void;

class DevEditStore {
  private changes = new Map<string, DraftChange>();
  private orphans: DraftChange[] = [];
  private listeners = new Set<Listener>();
  private loaded = false;

  private load() {
    if (this.loaded || typeof window === "undefined") return;
    this.loaded = true;
    try {
      const raw = window.localStorage.getItem(STORAGE_KEY);
      if (raw) {
        const parsed = JSON.parse(raw) as { changes?: DraftChange[]; orphans?: DraftChange[] };
        for (const change of parsed.changes ?? []) this.changes.set(change.id, change);
        this.orphans = parsed.orphans ?? [];
      }
    } catch {
      // 损坏的草稿直接丢弃
    }
    window.addEventListener("storage", (event) => {
      if (event.key !== STORAGE_KEY) return;
      this.mergeFromStorage(event.newValue);
    });
  }

  private mergeFromStorage(raw: string | null) {
    if (!raw) return;
    try {
      const parsed = JSON.parse(raw) as { changes?: DraftChange[]; orphans?: DraftChange[] };
      for (const incoming of parsed.changes ?? []) {
        const existing = this.changes.get(incoming.id);
        if (!existing || incoming.ts >= existing.ts) this.changes.set(incoming.id, incoming);
      }
      this.orphans = parsed.orphans ?? this.orphans;
      this.emit();
    } catch {
      // 忽略异常快照
    }
  }

  private persist() {
    if (typeof window === "undefined") return;
    try {
      window.localStorage.setItem(
        STORAGE_KEY,
        JSON.stringify({ changes: [...this.changes.values()], orphans: this.orphans }),
      );
    } catch {
      // 存储不可用时保持内存态
    }
  }

  private emit() {
    for (const listener of this.listeners) listener();
  }

  subscribe(listener: Listener): () => void {
    this.load();
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  /** 编辑/frontmatter/删除 记录键: 同块唯一 */
  static keyFor(kind: ChangeKind, file: string, line: number, field?: string): string {
    return `${kind}:${file}:${field ?? line}`;
  }

  all(): DraftChange[] {
    this.load();
    return [...this.changes.values()];
  }

  orphanList(): DraftChange[] {
    this.load();
    return [...this.orphans];
  }

  get(id: string): DraftChange | undefined {
    this.load();
    return this.changes.get(id);
  }

  /** ts 由 store 落章 (调用方不传, 保持 React 组件事件链免于时间副作用) */
  upsert(change: Omit<DraftChange, "ts"> & { ts?: number }) {
    this.load();
    this.changes.set(change.id, { ...change, ts: change.ts ?? Date.now() });
    this.persist();
    this.emit();
  }

  remove(id: string) {
    this.load();
    if (this.changes.delete(id)) {
      this.persist();
      this.emit();
    }
  }

  /** stale 编辑/删除记录清理; 插入记录移入游离草稿 (用户手写内容永不静默丢弃) */
  retire(ids: string[]): { dropped: number; orphaned: number } {
    this.load();
    let dropped = 0;
    let orphaned = 0;
    for (const id of ids) {
      const change = this.changes.get(id);
      if (!change) continue;
      this.changes.delete(id);
      if (change.kind === "insert") {
        this.orphans.push(change);
        orphaned += 1;
      } else {
        dropped += 1;
      }
    }
    if (dropped + orphaned > 0) {
      this.persist();
      this.emit();
    }
    return { dropped, orphaned };
  }

  clearOrphans() {
    this.load();
    this.orphans = [];
    this.persist();
    this.emit();
  }

  discardAll() {
    this.load();
    this.changes.clear();
    this.orphans = [];
    this.persist();
    this.emit();
  }

  fileCount(): number {
    return new Set(this.all().map((change) => change.file)).size;
  }
}

export const devEditStore = new DevEditStore();
