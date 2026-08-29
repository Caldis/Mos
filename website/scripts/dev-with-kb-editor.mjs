// `npm run dev` 入口: 同时拉起 KB 草稿 sidecar 与 next dev, 信号联动退出.
import { spawn } from "node:child_process";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const websiteDir = join(dirname(fileURLToPath(import.meta.url)), "..");

const sidecar = spawn(process.execPath, [join(websiteDir, "scripts", "kb-dev-sidecar.mjs")], {
  cwd: websiteDir,
  stdio: "inherit",
});

const next = spawn("npx", ["next", "dev", "--turbopack"], {
  cwd: websiteDir,
  stdio: "inherit",
});

function shutdown(code) {
  sidecar.kill("SIGTERM");
  next.kill("SIGTERM");
  process.exit(code ?? 0);
}

next.on("exit", (code) => shutdown(code ?? 0));
sidecar.on("exit", (code) => {
  if (code && code !== 0) console.warn(`[kb-sidecar] exited with code ${code}`);
});
process.on("SIGINT", () => shutdown(0));
process.on("SIGTERM", () => shutdown(0));
