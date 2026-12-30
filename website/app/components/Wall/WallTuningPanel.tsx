"use client";

import { useMemo, useState } from "react";
import {
  DEFAULT_WALL_CONFIG,
  cloneWallConfig,
  diffWallConfig,
  formatConfigExport,
  type ClusterModeConfig,
  type DodgeMode,
  type FreeModeConfig,
  type PhysicsConfig,
  type TimelineModeConfig,
  type VisualAudioConfig,
  type WallConfig,
} from "./wallConfig";
import type { WallMode } from "./wallModes";

type PanelTab = "mode" | "physics" | "visual" | "all";

const MODE_TITLES: Record<WallMode, string> = {
  free: "自由物理",
  timeline: "时间瀑布",
  color: "色谱星簇",
  region: "语言群岛",
};

// Dev-only live tuning panel on the left side. Never shipped to production builds.
export function WallTuningPanel({
  mode,
  config,
  onChange,
}: {
  mode: WallMode;
  config: WallConfig;
  onChange: (next: WallConfig) => void;
}) {
  const [open, setOpen] = useState(false);
  const [tab, setTab] = useState<PanelTab>("mode");
  const [copiedKind, setCopiedKind] = useState<"diff" | "all" | null>(null);

  const changeCount = useMemo(() => {
    const diff = diffWallConfig(config);
    return Object.values(diff).reduce((acc, group) => acc + Object.keys(group).length, 0);
  }, [config]);

  const setPhysics = (patch: Partial<PhysicsConfig>) =>
    onChange({ ...config, physics: { ...config.physics, ...patch } });
  const setVisual = (patch: Partial<VisualAudioConfig>) =>
    onChange({ ...config, visual: { ...config.visual, ...patch } });
  const setFree = (patch: Partial<FreeModeConfig>) =>
    onChange({ ...config, free: { ...config.free, ...patch } });
  const setTimeline = (patch: Partial<TimelineModeConfig>) =>
    onChange({ ...config, timeline: { ...config.timeline, ...patch } });
  const setColor = (patch: Partial<ClusterModeConfig>) =>
    onChange({ ...config, color: { ...config.color, ...patch } });
  const setRegion = (patch: Partial<ClusterModeConfig>) =>
    onChange({ ...config, region: { ...config.region, ...patch } });

  const copyJson = async (diffOnly: boolean) => {
    const text = formatConfigExport(config, mode, diffOnly);
    try {
      await navigator.clipboard.writeText(text);
    } catch {
      const ta = document.createElement("textarea");
      ta.value = text;
      ta.style.position = "fixed";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      try {
        document.execCommand("copy");
      } finally {
        ta.remove();
      }
    }
    setCopiedKind(diffOnly ? "diff" : "all");
    window.setTimeout(() => setCopiedKind((cur) => (cur === (diffOnly ? "diff" : "all") ? null : cur)), 1600);
  };

  const renderModeSection = (target: WallMode) => {
    if (target === "free") {
      const c = config.free;
      return (
        <Group title="自由物理 · 参数">
          <Slider
            label="Fit 最小可读缩放"
            value={c.minReadableScale}
            min={0.3}
            max={1.0}
            step={0.05}
            fmt={(v) => v.toFixed(2)}
            onChange={(v) => setFree({ minReadableScale: v })}
          />
          <Toggle
            label="显示天球比例尺"
            hint="左下角天球角距与 HYG 来源"
            on={c.showScaleBar}
            onClick={() => setFree({ showScaleBar: !c.showScaleBar })}
          />
          <Toggle
            label="显示右下小地图"
            hint="Minimap 全局缩略导航"
            on={c.showMinimap}
            onClick={() => setFree({ showMinimap: !c.showMinimap })}
          />
        </Group>
      );
    }

    if (target === "timeline") {
      const c = config.timeline;
      return (
        <Group title="时间瀑布 · 参数">
          <Slider
            label="最大列数上限"
            hint="0 = 随窗口宽度完全自适应"
            value={c.maxCols}
            min={0}
            max={12}
            step={1}
            fmt={(v) => (v === 0 ? "自动" : `${v} 列`)}
            onChange={(v) => setTimeline({ maxCols: v })}
          />
          <Slider
            label="列间距 (gapX)"
            value={c.gapX}
            min={8}
            max={64}
            step={2}
            fmt={(v) => `${v}px`}
            onChange={(v) => setTimeline({ gapX: v })}
          />
          <Slider
            label="行间距 (gapY)"
            value={c.gapY}
            min={8}
            max={64}
            step={2}
            fmt={(v) => `${v}px`}
            onChange={(v) => setTimeline({ gapY: v })}
          />
          <Slider
            label="卡片微倾角"
            value={c.maxTiltDeg}
            min={0}
            max={6}
            step={0.15}
            fmt={(v) => `${v.toFixed(2)}°`}
            onChange={(v) => setTimeline({ maxTiltDeg: v })}
          />
          <Slider
            label="滚轮滚动速度倍率"
            value={c.wheelScrollGain}
            min={0.5}
            max={3.0}
            step={0.05}
            fmt={(v) => `${v.toFixed(2)}x`}
            onChange={(v) => setTimeline({ wheelScrollGain: v })}
          />
          <Toggle
            label="右侧时间轴导航"
            hint="拖动或点击按月份跳转"
            on={c.showTimelineRail}
            onClick={() => setTimeline({ showTimelineRail: !c.showTimelineRail })}
          />
          <Toggle
            label="显示右下小地图"
            hint="瀑布模式下默认隐藏"
            on={c.showMinimap}
            onClick={() => setTimeline({ showMinimap: !c.showMinimap })}
          />
        </Group>
      );
    }

    const isColor = target === "color";
    const c = isColor ? config.color : config.region;
    const setter = isColor ? setColor : setRegion;
    return (
      <Group title={`${MODE_TITLES[target]} · 参数`}>
        <Slider
          label="岛内横向间距"
          value={c.gapX}
          min={8}
          max={56}
          step={2}
          fmt={(v) => `${v}px`}
          onChange={(v) => setter({ gapX: v })}
        />
        <Slider
          label="岛内纵向间距"
          value={c.gapY}
          min={8}
          max={56}
          step={2}
          fmt={(v) => `${v}px`}
          onChange={(v) => setter({ gapY: v })}
        />
        <Slider
          label="岛屿间距"
          value={c.islandGap}
          min={32}
          max={240}
          step={8}
          fmt={(v) => `${v}px`}
          onChange={(v) => setter({ islandGap: v })}
        />
        <Slider
          label="岛屿内边距"
          value={c.zonePad}
          min={16}
          max={80}
          step={2}
          fmt={(v) => `${v}px`}
          onChange={(v) => setter({ zonePad: v })}
        />
        <Slider
          label="单岛最大列数"
          value={c.maxInnerCols}
          min={2}
          max={16}
          step={1}
          fmt={(v) => `${v} 列`}
          onChange={(v) => setter({ maxInnerCols: v })}
        />
        <Slider
          label="卡片微倾角"
          value={c.maxTiltDeg}
          min={0}
          max={8}
          step={0.2}
          fmt={(v) => `${v.toFixed(1)}°`}
          onChange={(v) => setter({ maxTiltDeg: v })}
        />
        <Slider
          label="全览最小缩放"
          value={c.minFitScale}
          min={0.15}
          max={0.85}
          step={0.02}
          fmt={(v) => v.toFixed(2)}
          onChange={(v) => setter({ minFitScale: v })}
        />
        <Slider
          label="岛屿底框可见度"
          value={c.zoneBgOpacity}
          min={0}
          max={1}
          step={0.05}
          fmt={(v) => `${Math.round(v * 100)}%`}
          onChange={(v) => setter({ zoneBgOpacity: v })}
        />
        <Toggle
          label="显示右下小地图"
          hint="群岛模式下默认隐藏"
          on={c.showMinimap}
          onClick={() => setter({ showMinimap: !c.showMinimap })}
        />
      </Group>
    );
  };

  const renderPhysicsSection = () => {
    const p = config.physics;
    return (
      <>
        <Group title="鼠标壁避让 (扫掠分海)">
          <Segmented<DodgeMode>
            label="避让触发方式"
            value={p.dodgeMode}
            options={[
              { value: "always", label: "始终避让" },
              { value: "sweep", label: "扫掠时避让" },
            ]}
            onChange={(v) => setPhysics({ dodgeMode: v })}
          />
          <Slider
            label="避让半径 (dodgeRadius)"
            value={p.dodgeRadius}
            min={0}
            max={520}
            step={10}
            fmt={(v) => `${v}px`}
            onChange={(v) => setPhysics({ dodgeRadius: v })}
          />
          <Slider
            label="避让推开距离 (dodgeForce)"
            value={p.dodgeForce}
            min={0}
            max={240}
            step={4}
            fmt={(v) => `${v}px`}
            onChange={(v) => setPhysics({ dodgeForce: v })}
          />
          <Slider
            label="避让侧倾角度"
            value={p.dodgeTorqueDeg}
            min={0}
            max={22}
            step={0.5}
            fmt={(v) => `${v.toFixed(1)}°`}
            onChange={(v) => setPhysics({ dodgeTorqueDeg: v })}
          />
          <Slider
            label="气流顺流牵引 (wakeDrag)"
            value={p.wakeDrag}
            min={0}
            max={1.4}
            step={0.05}
            fmt={(v) => v.toFixed(2)}
            onChange={(v) => setPhysics({ wakeDrag: v })}
          />
          <Slider
            label="气流纸片旋涡 (wakeSpin)"
            value={p.wakeSpin}
            min={0}
            max={10}
            step={0.2}
            fmt={(v) => v.toFixed(1)}
            onChange={(v) => setPhysics({ wakeSpin: v })}
          />
        </Group>

        <Group title="弹簧与阻尼">
          <Slider
            label="位移刚度 (stiffness)"
            value={p.stiffness}
            min={40}
            max={320}
            step={4}
            fmt={(v) => `${v}`}
            onChange={(v) => setPhysics({ stiffness: v })}
          />
          <Slider
            label="位移阻尼 (damping)"
            value={p.damping}
            min={4}
            max={28}
            step={0.4}
            fmt={(v) => v.toFixed(1)}
            onChange={(v) => setPhysics({ damping: v })}
          />
          <Slider
            label="旋转刚度 (rotStiffness)"
            value={p.rotStiffness}
            min={40}
            max={280}
            step={5}
            fmt={(v) => `${v}`}
            onChange={(v) => setPhysics({ rotStiffness: v })}
          />
          <Slider
            label="旋转阻尼 (rotDamping)"
            value={p.rotDamping}
            min={4}
            max={26}
            step={0.5}
            fmt={(v) => v.toFixed(1)}
            onChange={(v) => setPhysics({ rotDamping: v })}
          />
          <Slider
            label="切模式波浪错峰"
            value={p.morphStaggerMs}
            min={0}
            max={900}
            step={20}
            fmt={(v) => `${v}ms`}
            onChange={(v) => setPhysics({ morphStaggerMs: v })}
          />
        </Group>

        <Group title="点击冲击波 & 叠放退让">
          <Slider
            label="冲击波半径"
            value={p.shockwaveRadius}
            min={0}
            max={1100}
            step={20}
            fmt={(v) => `${v}px`}
            onChange={(v) => setPhysics({ shockwaveRadius: v })}
          />
          <Slider
            label="冲击波力度"
            value={p.shockwaveForce}
            min={0}
            max={2600}
            step={40}
            fmt={(v) => `${v}`}
            onChange={(v) => setPhysics({ shockwaveForce: v })}
          />
          <Toggle
            label="启用悬停 / 点击聚焦置顶"
            hint="Stack Peek 置顶放大并推开重叠邻卡"
            on={p.peekEnabled}
            onClick={() => setPhysics({ peekEnabled: !p.peekEnabled })}
          />
          <Slider
            label="聚焦放大倍率"
            value={p.peekScale}
            min={1.0}
            max={1.35}
            step={0.01}
            fmt={(v) => `${v.toFixed(2)}x`}
            onChange={(v) => setPhysics({ peekScale: v })}
          />
          <Slider
            label="重叠邻卡推开距离"
            value={p.peekPush}
            min={0}
            max={220}
            step={4}
            fmt={(v) => `${v}px`}
            onChange={(v) => setPhysics({ peekPush: v })}
          />
          <Slider
            label="聚焦锁定速度阈值"
            hint="高于此速度时不锁焦点, 纯扫掠避让"
            value={p.peekSpeedGate}
            min={0}
            max={800}
            step={20}
            fmt={(v) => `${v}`}
            onChange={(v) => setPhysics({ peekSpeedGate: v })}
          />
        </Group>
      </>
    );
  };

  const renderVisualSection = () => {
    const v = config.visual;
    return (
      <Group title="视觉氛围 & 音效">
        <Slider
          label="卡片光标高光强度"
          value={v.sheenStrength}
          min={0}
          max={0.65}
          step={0.02}
          fmt={(n) => n.toFixed(2)}
          onChange={(n) => setVisual({ sheenStrength: n })}
        />
        <Slider
          label="背景点阵质感透明度"
          value={v.dotGridOpacity}
          min={0}
          max={1}
          step={0.05}
          fmt={(n) => `${Math.round(n * 100)}%`}
          onChange={(n) => setVisual({ dotGridOpacity: n })}
        />
        <Slider
          label="光标气场光晕透明度"
          value={v.auraOpacity}
          min={0}
          max={1}
          step={0.05}
          fmt={(n) => `${Math.round(n * 100)}%`}
          onChange={(n) => setVisual({ auraOpacity: n })}
        />
        <Slider
          label="任天堂音效总音量"
          value={v.soundVolume}
          min={0}
          max={2.0}
          step={0.05}
          fmt={(n) => `${Math.round(n * 100)}%`}
          onChange={(n) => setVisual({ soundVolume: n })}
        />
        <Slider
          label="扫掠速度音高上限"
          hint="越大越不容易顶满，动态范围越宽"
          value={v.brushSpeedCap}
          min={1800}
          max={9000}
          step={200}
          fmt={(n) => `${n} px/s`}
          onChange={(n) => setVisual({ brushSpeedCap: n })}
        />
        <Slider
          label="拐弯空间混响强度"
          hint="直滑干爽机械刻度，弧线短木屋反射，急转清脆板式混响"
          value={v.turnReverb}
          min={0}
          max={2.0}
          step={0.05}
          fmt={(n) => `${Math.round(n * 100)}%`}
          onChange={(n) => setVisual({ turnReverb: n })}
        />
      </Group>
    );
  };

  return (
    <div data-no-pan="" className="pointer-events-auto">
      <button
        type="button"
        onClick={() => setOpen((o) => !o)}
        className="glass flex items-center gap-1.5 rounded-full px-3 py-1.5 text-xs text-white/75 shadow-lg transition-colors hover:text-white"
      >
        <span aria-hidden>⚙</span>
        <span>参数</span>
        {changeCount > 0 && (
          <span className="ml-0.5 rounded-full bg-[#f2c879]/25 px-1.5 py-0.5 font-mono text-[10px] leading-none text-[#f2c879]">
            {changeCount}
          </span>
        )}
      </button>

      {open && (
        <div
          className="mt-2 flex w-[286px] max-h-[calc(100dvh-235px)] flex-col overflow-hidden rounded-2xl border border-white/14 bg-[#0a0c12]/90 text-white/85 shadow-2xl backdrop-blur-xl"
          onWheel={(e) => e.stopPropagation()}
        >
          {/* Sticky top action bar: Copy Diff / Copy All / Reset */}
          <div className="shrink-0 border-b border-white/10 px-3.5 py-2.5">
            <div className="flex items-center justify-between gap-2">
              <span className="font-mono text-[10px] uppercase tracking-[0.14em] text-white/45">
                {MODE_TITLES[mode]}
              </span>
              <div className="flex items-center gap-1">
                <button
                  type="button"
                  onClick={() => void copyJson(true)}
                  className="rounded-md bg-white/10 px-2 py-1 text-[10.5px] font-medium text-white/85 transition hover:bg-white/18"
                >
                  {copiedKind === "diff" ? "✓ 已复制" : "复制改动"}
                </button>
                <button
                  type="button"
                  onClick={() => void copyJson(false)}
                  className="rounded-md border border-white/12 px-2 py-1 text-[10.5px] text-white/65 transition hover:border-white/25 hover:text-white"
                >
                  {copiedKind === "all" ? "✓ 全部" : "全部"}
                </button>
              </div>
            </div>

            {/* Panel section tabs */}
            <div className="mt-2 grid grid-cols-4 gap-1 rounded-lg bg-white/[0.04] p-0.5 text-[11px]">
              {(
                [
                  ["mode", "当前"],
                  ["physics", "物理"],
                  ["visual", "视听"],
                  ["all", "全模式"],
                ] as const
              ).map(([k, lbl]) => (
                <button
                  key={k}
                  type="button"
                  onClick={() => setTab(k)}
                  className={`rounded-md py-1 transition-colors ${
                    tab === k ? "bg-white/14 text-white" : "text-white/50 hover:text-white/80"
                  }`}
                >
                  {lbl}
                </button>
              ))}
            </div>
          </div>

          {/* Scrollable sliders body */}
          <div className="flex-1 overflow-y-auto px-3.5 py-3">
            {tab === "mode" && (
              <>
                {renderModeSection(mode)}
                {renderPhysicsSection()}
              </>
            )}
            {tab === "physics" && renderPhysicsSection()}
            {tab === "visual" && renderVisualSection()}
            {tab === "all" && (
              <>
                {renderModeSection("free")}
                {renderModeSection("timeline")}
                {renderModeSection("color")}
                {renderModeSection("region")}
                {renderVisualSection()}
              </>
            )}
          </div>

          <div className="shrink-0 border-t border-white/10 px-3.5 py-2">
            <button
              type="button"
              onClick={() => onChange(cloneWallConfig(DEFAULT_WALL_CONFIG))}
              className="w-full rounded-lg border border-white/10 py-1.5 text-[11px] text-white/55 transition-colors hover:border-white/20 hover:text-white/85"
            >
              重置全部默认参数
            </button>
          </div>
        </div>
      )}
    </div>
  );
}

function Group({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <div className="mb-3.5 last:mb-0">
      <div className="mb-2 border-b border-white/[0.07] pb-1 font-mono text-[10px] tracking-[0.12em] text-white/45">
        {title}
      </div>
      {children}
    </div>
  );
}

function Segmented<T extends string>({
  label,
  value,
  options,
  onChange,
}: {
  label: string;
  value: T;
  options: readonly { value: T; label: string }[];
  onChange: (v: T) => void;
}) {
  return (
    <div className="mb-3">
      <div className="mb-1.5 text-[11.5px] text-white/80">{label}</div>
      <div className="grid grid-cols-2 gap-1 rounded-lg bg-white/[0.06] p-0.5 text-[11px]">
        {options.map((opt) => (
          <button
            key={opt.value}
            type="button"
            onClick={() => onChange(opt.value)}
            className={`rounded-md py-1 transition-colors ${
              value === opt.value ? "bg-white/16 text-white" : "text-white/50 hover:text-white/80"
            }`}
          >
            {opt.label}
          </button>
        ))}
      </div>
    </div>
  );
}

function Toggle({
  label,
  hint,
  on,
  onClick,
}: {
  label: string;
  hint?: string;
  on: boolean;
  onClick: () => void;
}) {
  return (
    <button type="button" onClick={onClick} className="mb-2.5 flex w-full items-center justify-between gap-3 text-left">
      <span>
        <span className="block text-[11.5px] text-white/82">{label}</span>
        {hint && <span className="block text-[10px] text-white/38">{hint}</span>}
      </span>
      <span
        className="relative h-4.5 w-8 shrink-0 rounded-full transition-colors"
        style={{ background: on ? "rgba(242,200,121,0.78)" : "rgba(255,255,255,0.14)" }}
      >
        <span
          className="absolute top-0.5 h-3.5 w-3.5 rounded-full bg-white shadow-sm transition-transform"
          style={{ transform: on ? "translateX(16px)" : "translateX(2px)" }}
        />
      </span>
    </button>
  );
}

function Slider({
  label,
  hint,
  value,
  min,
  max,
  step,
  fmt,
  onChange,
}: {
  label: string;
  hint?: string;
  value: number;
  min: number;
  max: number;
  step: number;
  fmt: (v: number) => string;
  onChange: (v: number) => void;
}) {
  return (
    <label className="mb-2.5 block">
      <span className="mb-0.5 flex items-center justify-between text-[11.5px] text-white/82">
        <span>{label}</span>
        <span className="font-mono text-[10px] tabular-nums text-[#f2c879]/85">{fmt(value)}</span>
      </span>
      {hint && <span className="mb-1 block text-[9.5px] text-white/38">{hint}</span>}
      <input
        type="range"
        min={min}
        max={max}
        step={step}
        value={value}
        onChange={(e) => onChange(parseFloat(e.target.value))}
        className="h-1 w-full cursor-pointer appearance-none rounded-full bg-white/15 accent-[#f2c879]"
      />
    </label>
  );
}
