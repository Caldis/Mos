// KB 开发期草稿写入 sidecar (零依赖, 仅绑 127.0.0.1).
// dev-with-kb-editor.mjs 随 `npm run dev` 拉起; 浏览器经 Next dev rewrite
// (/__kb-draft/*) 同源访问.
//   POST /save    → 全量快照写 .kb-drafts/pending.json (文件分组、组内行号降序)
//   GET  /pending → 返回当前草稿 (保存栏对账「已保存待应用」态)
import { createServer } from "node:http";
import { mkdirSync, readFileSync, writeFileSync, existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const websiteDir = join(dirname(fileURLToPath(import.meta.url)), "..");
const draftDir = join(websiteDir, ".kb-drafts");
const pendingPath = join(draftDir, "pending.json");
const PORT = 3210;

function sortChanges(changes) {
  // agent 自底向上应用: 文件分组、组内行号降序 (前面的修改不漂移后面的行号)
  return [...changes].sort((a, b) => {
    if (a.file !== b.file) return a.file.localeCompare(b.file);
    const lineA = a.kind === "insert" ? (a.afterLine ?? 0) : a.line;
    const lineB = b.kind === "insert" ? (b.afterLine ?? 0) : b.line;
    if (lineB !== lineA) return lineB - lineA;
    return (b.seq ?? 0) - (a.seq ?? 0);
  });
}

const server = createServer((req, res) => {
  res.setHeader("Content-Type", "application/json");
  // Next 的 trailingSlash 规范化会带来尾斜杠, 统一剥除
  const url = (req.url ?? "/").replace(/\/+$/, "") || "/";
  if (req.method === "GET" && url === "/pending") {
    if (!existsSync(pendingPath)) {
      res.end(JSON.stringify({ savedAt: null, changes: [] }));
      return;
    }
    try {
      res.end(readFileSync(pendingPath, "utf8"));
    } catch {
      res.statusCode = 500;
      res.end(JSON.stringify({ error: "read failed" }));
    }
    return;
  }
  if (req.method === "POST" && url === "/save") {
    let body = "";
    req.on("data", (chunk) => {
      body += chunk;
    });
    req.on("end", () => {
      try {
        const payload = JSON.parse(body);
        payload.changes = sortChanges(payload.changes ?? []);
        mkdirSync(draftDir, { recursive: true });
        writeFileSync(pendingPath, JSON.stringify(payload, null, 2) + "\n");
        res.end(JSON.stringify({ ok: true, count: payload.changes.length }));
        console.log(`[kb-sidecar] saved ${payload.changes.length} change(s) → .kb-drafts/pending.json`);
      } catch (error) {
        res.statusCode = 400;
        res.end(JSON.stringify({ ok: false, error: String(error) }));
      }
    });
    return;
  }
  res.statusCode = 404;
  res.end(JSON.stringify({ error: "not found" }));
});

server.listen(PORT, "127.0.0.1", () => {
  console.log(`[kb-sidecar] listening on 127.0.0.1:${PORT}`);
});
