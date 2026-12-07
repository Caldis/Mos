"use client";

import { useMemo, useState } from "react";
import presetsData from "@/lib/kb/presets.json";

type Locale = "en" | "zh";

type FeelPreset = (typeof presetsData.feelPresets)[number];
type AppPreset = (typeof presetsData.appPresets)[number];

const CATEGORY_LABELS: Record<string, { en: string; zh: string }> = {
  all: { en: "All", zh: "全部" },
  design: { en: "Design & Media", zh: "设计与音视频" },
  remote: { en: "Remote & VMs", zh: "远控与虚拟机" },
  presentation: { en: "Presentation", zh: "演示文稿" },
  dev: { en: "Dev & Terminals", zh: "开发与终端" },
};

function formatAssignment(key: string, value: unknown): string {
  return `${key}=${String(value)}`;
}

function buildFeelCommand(preset: FeelPreset): string {
  const args = Object.entries(preset.apply).map(([k, v]) => formatAssignment(k, v));
  return `mos set ${args.join(" ")}`;
}

function buildFeelDeeplink(preset: FeelPreset, locale: Locale): string {
  const params = new URLSearchParams();
  params.set("label", preset.name[locale]);
  for (const [k, v] of Object.entries(preset.apply)) {
    params.set(k, String(v));
  }
  return `mos://set?${params.toString()}`;
}

function buildAppCommand(preset: AppPreset): string {
  const quotedPath = preset.defaultPath.includes(" ") ? `"${preset.defaultPath}"` : preset.defaultPath;
  const args = Object.entries(preset.apply).map(([k, v]) => formatAssignment(k, v));
  return `mos app add ${quotedPath} ${args.join(" ")}`;
}

function buildAppDeeplink(preset: AppPreset): string {
  const params = new URLSearchParams();
  params.set("path", preset.defaultPath);
  params.set("label", preset.name);
  for (const [k, v] of Object.entries(preset.apply)) {
    params.set(k, String(v));
  }
  return `mos://app/add?${params.toString()}`;
}

export function KBPresetsView({ lang }: { lang: Locale }) {
  const isZh = lang === "zh";
  const [selectedCategory, setSelectedCategory] = useState<string>("all");
  const [copiedId, setCopiedId] = useState<string | null>(null);

  const categories = useMemo(() => {
    const present = new Set(presetsData.appPresets.map((item) => item.category));
    return ["all", ...Array.from(present)];
  }, []);

  const filteredApps = useMemo(() => {
    if (selectedCategory === "all") return presetsData.appPresets;
    return presetsData.appPresets.filter((item) => item.category === selectedCategory);
  }, [selectedCategory]);

  const handleCopy = (id: string, command: string) => {
    navigator.clipboard?.writeText(command);
    setCopiedId(id);
    window.setTimeout(() => {
      setCopiedId((current) => (current === id ? null : current));
    }, 1500);
  };

  return (
    <div className="not-prose space-y-10">
      {/* 全局手感配方 */}
      <section className="space-y-4">
        <div className="space-y-1">
          <h2 className="text-lg font-semibold text-white">
            {isZh ? "全局手感配方" : "Global Scroll Feel Presets"}
          </h2>
          <p className="text-sm text-white/60">
            {isZh
              ? "点击「在 Mos 中应用」会在 Mos 内弹出确认窗口，不会静默改动配置。"
              : "Clicking Apply in Mos opens a confirmation dialog in Mos before anything is changed."}
          </p>
        </div>

        <div className="grid gap-3 md:grid-cols-3">
          {presetsData.feelPresets.map((preset) => {
            const cmd = buildFeelCommand(preset);
            const deeplink = buildFeelDeeplink(preset, lang);
            const copyKey = `feel-${preset.id}`;
            return (
              <div
                key={preset.id}
                className="flex flex-col justify-between rounded-xl border border-white/12 bg-white/[0.03] p-4"
              >
                <div className="space-y-2">
                  <div className="text-sm font-semibold text-white">{preset.name[lang]}</div>
                  <p className="text-xs leading-relaxed text-white/60">{preset.summary[lang]}</p>
                  <div className="flex flex-wrap gap-1.5 pt-1">
                    {Object.entries(preset.apply).map(([k, v]) => (
                      <code
                        key={k}
                        className="rounded-md border border-white/10 bg-white/[0.04] px-1.5 py-0.5 text-[11px] text-white/80"
                      >
                        {formatAssignment(k, v)}
                      </code>
                    ))}
                  </div>
                </div>

                <div className="mt-4 flex flex-wrap items-center gap-2 border-t border-white/8 pt-3">
                  <a
                    href={deeplink}
                    className="inline-flex items-center rounded-lg bg-white px-2.5 py-1 text-xs font-medium text-black transition-opacity hover:opacity-85"
                  >
                    {isZh ? "在 Mos 中应用" : "Apply in Mos"}
                  </a>
                  <button
                    type="button"
                    onClick={() => handleCopy(copyKey, cmd)}
                    className="inline-flex items-center rounded-lg border border-white/15 bg-white/[0.04] px-2.5 py-1 text-xs text-white/80 transition-colors hover:bg-white/[0.1]"
                  >
                    {copiedId === copyKey
                      ? isZh
                        ? "已复制"
                        : "Copied"
                      : isZh
                        ? "复制命令"
                        : "Copy command"}
                  </button>
                </div>
              </div>
            );
          })}
        </div>
      </section>

      {/* 按应用例外预设 */}
      <section className="space-y-4">
        <div className="space-y-1">
          <h2 className="text-lg font-semibold text-white">
            {isZh ? "常见应用例外预设" : "Per-App Exception Presets"}
          </h2>
          <p className="text-sm text-white/60">
            {isZh
              ? "新建例外规则会自动继承你当前的全局滚动设置（Copy-on-Fork），仅覆写列出的开关，不会打乱方向与速度。"
              : "New exception entries copy your current global scroll settings first (Copy-on-Fork) and override only the listed keys."}
          </p>
        </div>

        <div className="flex flex-wrap gap-2">
          {categories.map((cat) => {
            const active = selectedCategory === cat;
            const label = CATEGORY_LABELS[cat]?.[lang] ?? cat;
            return (
              <button
                key={cat}
                type="button"
                onClick={() => setSelectedCategory(cat)}
                className={
                  active
                    ? "rounded-full bg-white px-3 py-1 text-xs font-medium text-black"
                    : "rounded-full border border-white/15 bg-white/[0.03] px-3 py-1 text-xs text-white/70 transition-colors hover:bg-white/[0.08] hover:text-white"
                }
              >
                {label}
              </button>
            );
          })}
        </div>

        <div className="grid gap-3 md:grid-cols-2">
          {filteredApps.map((preset) => {
            const cmd = buildAppCommand(preset);
            const deeplink = buildAppDeeplink(preset);
            const copyKey = `app-${preset.id}`;
            const categoryLabel = CATEGORY_LABELS[preset.category]?.[lang] ?? preset.category;
            return (
              <div
                key={preset.id}
                className="flex flex-col justify-between rounded-xl border border-white/12 bg-white/[0.03] p-4"
              >
                <div className="space-y-2">
                  <div className="flex items-center justify-between gap-2">
                    <span className="text-sm font-semibold text-white">{preset.name}</span>
                    <span className="rounded-full border border-white/10 px-2 py-0.5 text-[10px] text-white/55">
                      {categoryLabel}
                    </span>
                  </div>
                  <p className="text-xs leading-relaxed text-white/60">{preset.symptom[lang]}</p>
                  <div className="flex flex-wrap gap-1.5 pt-1">
                    {Object.entries(preset.apply).map(([k, v]) => (
                      <code
                        key={k}
                        className="rounded-md border border-white/10 bg-white/[0.04] px-1.5 py-0.5 text-[11px] text-white/80"
                      >
                        {formatAssignment(k, v)}
                      </code>
                    ))}
                  </div>
                </div>

                <div className="mt-4 flex flex-wrap items-center gap-2 border-t border-white/8 pt-3">
                  <a
                    href={deeplink}
                    className="inline-flex items-center rounded-lg bg-white px-2.5 py-1 text-xs font-medium text-black transition-opacity hover:opacity-85"
                  >
                    {isZh ? "在 Mos 中应用" : "Apply in Mos"}
                  </a>
                  <button
                    type="button"
                    onClick={() => handleCopy(copyKey, cmd)}
                    className="inline-flex items-center rounded-lg border border-white/15 bg-white/[0.04] px-2.5 py-1 text-xs text-white/80 transition-colors hover:bg-white/[0.1]"
                  >
                    {copiedId === copyKey
                      ? isZh
                        ? "已复制"
                        : "Copied"
                      : isZh
                        ? "复制命令"
                        : "Copy command"}
                  </button>
                </div>
              </div>
            );
          })}
        </div>
      </section>
    </div>
  );
}
