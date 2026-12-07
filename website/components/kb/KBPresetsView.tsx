"use client";

import { useState } from "react";
import presetsData from "@/lib/kb/presets.json";

type Locale = "en" | "zh";

type FeelPreset = (typeof presetsData.feelPresets)[number];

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

export function KBPresetsView({ lang }: { lang: Locale }) {
  const isZh = lang === "zh";
  const [copiedId, setCopiedId] = useState<string | null>(null);

  const handleCopy = (id: string, command: string) => {
    navigator.clipboard?.writeText(command);
    setCopiedId(id);
    window.setTimeout(() => {
      setCopiedId((current) => (current === id ? null : current));
    }, 1500);
  };

  return (
    <div className="not-prose space-y-6">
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
    </div>
  );
}
