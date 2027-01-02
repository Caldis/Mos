import { spawnSync } from "node:child_process";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { hasStableRelease, stageKnowledgeBase } from "./kb-publication.mjs";

const website = fileURLToPath(new URL("../", import.meta.url));
const sceneCommit = "7d0049448465ab04d0696e0700121b5f68afd490";

// Only a published stable tag containing the implementation can expose the docs.
const git = spawnSync("git", ["tag", "--contains", sceneCommit], { cwd: website, encoding: "utf8" });
if (git.status !== 0) console.warn("[kb] Release history unavailable, keeping CLI and scenes hidden");
const tags = git.status === 0 ? git.stdout.trim().split("\n").filter(Boolean) : [];
const released = await hasStableRelease(tags);
stageKnowledgeBase(join(website, ".kb-public"), released);
console.log("[kb] CLI and scroll scenes:", released ? "published" : "hidden");
