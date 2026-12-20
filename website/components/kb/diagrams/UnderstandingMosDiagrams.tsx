import type { ReactNode } from "react";

type Lang = "en" | "zh";

function DiagramFrame({
  caption,
  children,
}: {
  caption: string;
  children: ReactNode;
}) {
  return (
    <figure className="not-prose my-6 overflow-hidden rounded-2xl border border-white/12 bg-[#090909]">
      <div className="overflow-x-auto px-3 pt-4 pb-3 sm:px-5 sm:pt-5">{children}</div>
      <figcaption className="border-t border-white/8 px-4 py-2.5 font-mono text-[11px] tracking-wide text-white/50 sm:px-5">
        {caption}
      </figcaption>
    </figure>
  );
}

const FONT_SANS = 'var(--font-body), var(--font-cjk), system-ui, sans-serif';
const FONT_MONO = 'var(--font-mono), ui-monospace, monospace';

/**
 * 图 1: Mos 核心滚动处理管线（标准路径 + 原生直通 + 按需适配器路径）
 */
export function ScrollPipelineDiagram({ lang = "en" }: { lang?: Lang }) {
  const zh = lang === "zh";
  const caption = zh
    ? "图 1 · Mos 滚动处理管线：标准路径、原生直通与按需适配器"
    : "Fig 1 · Mos scroll pipeline: standard path, native passthrough, and on-demand adapter";

  return (
    <DiagramFrame caption={caption}>
      <svg
        viewBox="0 0 820 330"
        className="h-auto w-full min-w-[620px]"
        role="img"
        aria-label={caption}
      >
        <defs>
          <marker id="arr-muted" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
            <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="rgba(255,255,255,0.45)" />
          </marker>
          <marker id="arr-cyan" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
            <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#38bdf8" />
          </marker>
          <marker id="arr-emerald" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
            <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#34d399" />
          </marker>
          <marker id="arr-amber" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
            <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#fbbf24" />
          </marker>
        </defs>

        {/* Section label: Standard path */}
        <text x="20" y="22" fill="rgba(56,189,248,0.85)" fontFamily={FONT_MONO} fontSize="10.5" letterSpacing="0.06em">
          {zh ? "STANDARD PATH · 标准路径（默认）" : "STANDARD PATH (DEFAULT)"}
        </text>

        {/* Node 1: Input */}
        <rect x="20" y="38" width="122" height="64" rx="10" fill="rgba(255,255,255,0.03)" stroke="rgba(255,255,255,0.16)" />
        <text x="81" y="65" textAnchor="middle" fill="rgba(255,255,255,0.92)" fontFamily={FONT_SANS} fontSize="12.5" fontWeight="600">
          {zh ? "滚动输入源" : "Scroll Input"}
        </text>
        <text x="81" y="84" textAnchor="middle" fill="rgba(255,255,255,0.52)" fontFamily={FONT_MONO} fontSize="9.5">
          {zh ? "鼠标 / 触控板 / 远程" : "Mouse · Trackpad"}
        </text>

        {/* Arrow 1 -> 2 */}
        <line x1="142" y1="70" x2="170" y2="70" stroke="rgba(255,255,255,0.45)" strokeWidth="1.5" markerEnd="url(#arr-muted)" />

        {/* Node 2: Annotated Session Tap */}
        <rect x="172" y="38" width="136" height="64" rx="10" fill="rgba(56,189,248,0.06)" stroke="rgba(56,189,248,0.42)" />
        <text x="240" y="64" textAnchor="middle" fill="rgba(255,255,255,0.94)" fontFamily={FONT_MONO} fontSize="11.5" fontWeight="600">
          Annotated Tap
        </text>
        <text x="240" y="84" textAnchor="middle" fill="rgba(56,189,248,0.85)" fontFamily={FONT_SANS} fontSize="10">
          {zh ? "系统已附带目标 PID" : "Target PID attached"}
        </text>

        {/* Arrow 2 -> 3 */}
        <line x1="308" y1="70" x2="336" y2="70" stroke="#38bdf8" strokeWidth="1.5" markerEnd="url(#arr-cyan)" />

        {/* Node 3: Device Gate & Per-App Policy */}
        <rect x="338" y="38" width="136" height="64" rx="10" fill="rgba(255,255,255,0.04)" stroke="rgba(255,255,255,0.22)" />
        <text x="406" y="65" textAnchor="middle" fill="rgba(255,255,255,0.94)" fontFamily={FONT_SANS} fontSize="12.5" fontWeight="600">
          {zh ? "分流与分应用规则" : "Gate & App Policy"}
        </text>
        <text x="406" y="84" textAnchor="middle" fill="rgba(255,255,255,0.52)" fontFamily={FONT_MONO} fontSize="9.5">
          {zh ? "设备识别 · 轴翻转" : "Route · Axis Flip"}
        </text>

        {/* Arrow 3 -> 4 */}
        <line x1="474" y1="70" x2="502" y2="70" stroke="#38bdf8" strokeWidth="1.5" markerEnd="url(#arr-cyan)" />

        {/* Node 4: Buffer + Frame Clock + Lerp + Filter */}
        <rect x="504" y="38" width="144" height="64" rx="10" fill="rgba(56,189,248,0.10)" stroke="rgba(56,189,248,0.55)" />
        <text x="576" y="65" textAnchor="middle" fill="#e0f2fe" fontFamily={FONT_SANS} fontSize="12.5" fontWeight="600">
          {zh ? "缓冲 · 插值 · 滤波" : "Buffer · Lerp · Filter"}
        </text>
        <text x="576" y="84" textAnchor="middle" fill="rgba(186,230,253,0.8)" fontFamily={FONT_MONO} fontSize="9.5">
          CVDisplayLink 60/120Hz
        </text>

        {/* Arrow 4 -> 5 */}
        <line x1="648" y1="70" x2="676" y2="70" stroke="#38bdf8" strokeWidth="1.5" markerEnd="url(#arr-cyan)" />

        {/* Node 5: Direct Process Dispatch */}
        <rect x="678" y="38" width="122" height="64" rx="10" fill="rgba(56,189,248,0.06)" stroke="rgba(56,189,248,0.42)" />
        <text x="739" y="65" textAnchor="middle" fill="rgba(255,255,255,0.94)" fontFamily={FONT_SANS} fontSize="12.5" fontWeight="600">
          {zh ? "定向进程投递" : "Direct Dispatch"}
        </text>
        <text x="739" y="84" textAnchor="middle" fill="rgba(56,189,248,0.85)" fontFamily={FONT_MONO} fontSize="9.5">
          CGEventPostToPid
        </text>

        {/* Branch: Native Passthrough */}
        <path d="M 406 102 L 406 140" stroke="#34d399" strokeWidth="1.5" markerEnd="url(#arr-emerald)" />
        <rect x="292" y="142" width="228" height="46" rx="10" fill="rgba(52,211,153,0.07)" stroke="rgba(52,211,153,0.42)" />
        <text x="406" y="162" textAnchor="middle" fill="#a7f3d0" fontFamily={FONT_SANS} fontSize="12" fontWeight="600">
          {zh ? "原生原样放行（零干预）" : "Native Passthrough (Untouched)"}
        </text>
        <text x="406" y="179" textAnchor="middle" fill="rgba(167,243,208,0.72)" fontFamily={FONT_MONO} fontSize="9.5">
          {zh ? "触控板 · Magic Mouse · 远程已平滑" : "Trackpad · Magic Mouse · Remote Smooth"}
        </text>

        {/* Branch: On-demand Adapter Path */}
        <path
          d="M 81 102 L 81 268 L 166 268"
          fill="none"
          stroke="rgba(251,191,36,0.7)"
          strokeWidth="1.5"
          strokeDasharray="4 4"
          markerEnd="url(#arr-amber)"
        />

        <rect
          x="170"
          y="214"
          width="630"
          height="96"
          rx="12"
          fill="rgba(251,191,36,0.035)"
          stroke="rgba(251,191,36,0.32)"
          strokeDasharray="5 4"
        />
        <text x="186" y="234" fill="rgba(251,191,36,0.9)" fontFamily={FONT_MONO} fontSize="10" letterSpacing="0.03em">
          {zh
            ? "ON-DEMAND ADAPTER · 按需应用适配器（如 iPhone 镜像，未运行时热路径仅多读 1 个布尔值）"
            : "ON-DEMAND ADAPTER (e.g. iPhone Mirroring — 1 bool check on hot path when idle)"}
        </text>

        {/* Adapter Box 1 */}
        <rect x="186" y="248" width="184" height="46" rx="8" fill="rgba(251,191,36,0.07)" stroke="rgba(251,191,36,0.42)" />
        <text x="278" y="268" textAnchor="middle" fill="#fef3c7" fontFamily={FONT_SANS} fontSize="11.5" fontWeight="600">
          {zh ? "Session Tap 窗口闸门" : "Session Tap Gate"}
        </text>
        <text x="278" y="284" textAnchor="middle" fill="rgba(254,243,199,0.68)" fontFamily={FONT_SANS} fontSize="9.5">
          {zh ? "光标命中目标顶层窗口才开启" : "Armed only over topmost target"}
        </text>

        <line x1="370" y1="271" x2="404" y2="271" stroke="#fbbf24" strokeWidth="1.5" markerEnd="url(#arr-amber)" />

        {/* Adapter Box 2 */}
        <rect x="406" y="248" width="154" height="46" rx="8" fill="rgba(255,255,255,0.03)" stroke="rgba(251,191,36,0.35)" />
        <text x="483" y="268" textAnchor="middle" fill="rgba(255,255,255,0.9)" fontFamily={FONT_SANS} fontSize="11.5" fontWeight="600">
          {zh ? "复用插值核心" : "Shared Lerp Core"}
        </text>
        <text x="483" y="284" textAnchor="middle" fill="rgba(255,255,255,0.52)" fontFamily={FONT_MONO} fontSize="9.5">
          {zh ? "同一套手感与参数" : "Same curve & profile"}
        </text>

        <line x1="560" y1="271" x2="594" y2="271" stroke="#fbbf24" strokeWidth="1.5" markerEnd="url(#arr-amber)" />

        {/* Adapter Box 3 */}
        <rect x="596" y="248" width="188" height="46" rx="8" fill="rgba(251,191,36,0.07)" stroke="rgba(251,191,36,0.42)" />
        <text x="690" y="268" textAnchor="middle" fill="#fef3c7" fontFamily={FONT_SANS} fontSize="11.5" fontWeight="600">
          {zh ? "虚拟触控板 Phased 输出" : "Virtual Trackpad Sink"}
        </text>
        <text x="690" y="284" textAnchor="middle" fill="rgba(254,243,199,0.68)" fontFamily={FONT_MONO} fontSize="9.5">
          CoreHID · Phased Gesture
        </text>
      </svg>
    </DiagramFrame>
  );
}

/**
 * 图 2: 触控板 / 鼠标 / 远程桌面事件甄别决策树
 */
export function DeviceRoutingDiagram({ lang = "en" }: { lang?: Lang }) {
  const zh = lang === "zh";
  const caption = zh
    ? "图 2 · 入口闸门如何甄别触控板、罗技驱动与远程桌面事件"
    : "Fig 2 · How the entry gate separates trackpad, Logitech daemon, and remote desktop events";

  return (
    <DiagramFrame caption={caption}>
      <svg
        viewBox="0 0 820 245"
        className="h-auto w-full min-w-[620px]"
        role="img"
        aria-label={caption}
      >
        <defs>
          <marker id="d2-muted" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
            <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="rgba(255,255,255,0.45)" />
          </marker>
          <marker id="d2-cyan" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
            <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#38bdf8" />
          </marker>
          <marker id="d2-emerald" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
            <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#34d399" />
          </marker>
        </defs>

        {/* Check 1: Synthetic marker */}
        <rect x="20" y="34" width="154" height="58" rx="10" fill="rgba(255,255,255,0.03)" stroke="rgba(255,255,255,0.2)" />
        <text x="97" y="59" textAnchor="middle" fill="rgba(255,255,255,0.92)" fontFamily={FONT_SANS} fontSize="12" fontWeight="600">
          {zh ? "1. Mos 合成标记?" : "1. Mos Marker?"}
        </text>
        <text x="97" y="77" textAnchor="middle" fill="rgba(255,255,255,0.5)" fontFamily={FONT_MONO} fontSize="9.5">
          eventSourceUserData
        </text>

        {/* Check 1 Yes -> Skip */}
        <line x1="97" y1="92" x2="97" y2="150" stroke="rgba(255,255,255,0.4)" strokeWidth="1.5" markerEnd="url(#d2-muted)" />
        <text x="106" y="124" fill="rgba(255,255,255,0.55)" fontFamily={FONT_MONO} fontSize="10">
          {zh ? "是" : "Yes"}
        </text>
        <rect x="24" y="154" width="146" height="54" rx="10" fill="rgba(255,255,255,0.04)" stroke="rgba(255,255,255,0.16)" />
        <text x="97" y="177" textAnchor="middle" fill="rgba(255,255,255,0.85)" fontFamily={FONT_SANS} fontSize="11.5" fontWeight="600">
          {zh ? "立即跳过" : "Bypass"}
        </text>
        <text x="97" y="195" textAnchor="middle" fill="rgba(255,255,255,0.48)" fontFamily={FONT_SANS} fontSize="9.5">
          {zh ? "防止处理自身输出" : "Prevent self-loop"}
        </text>

        {/* Check 1 No -> Check 2 */}
        <line x1="174" y1="63" x2="212" y2="63" stroke="rgba(255,255,255,0.45)" strokeWidth="1.5" markerEnd="url(#d2-muted)" />
        <text x="193" y="54" textAnchor="middle" fill="rgba(255,255,255,0.6)" fontFamily={FONT_MONO} fontSize="10">
          {zh ? "否" : "No"}
        </text>

        {/* Check 2: Trackpad signature */}
        <rect x="214" y="34" width="176" height="58" rx="10" fill="rgba(255,255,255,0.04)" stroke="rgba(255,255,255,0.22)" />
        <text x="302" y="59" textAnchor="middle" fill="rgba(255,255,255,0.94)" fontFamily={FONT_SANS} fontSize="12" fontWeight="600">
          {zh ? "2. 触控板阶段/计数 ≠ 0?" : "2. Phase / Count ≠ 0?"}
        </text>
        <text x="302" y="77" textAnchor="middle" fill="rgba(255,255,255,0.52)" fontFamily={FONT_MONO} fontSize="9.5">
          Phase · Momentum · Count
        </text>

        {/* Check 2 Yes -> Logi override check -> Passthrough */}
        <line x1="302" y1="92" x2="302" y2="150" stroke="#34d399" strokeWidth="1.5" markerEnd="url(#d2-emerald)" />
        <text x="311" y="124" fill="#34d399" fontFamily={FONT_SANS} fontSize="10">
          {zh ? "是（非罗技驱动）" : "Yes (non-Logi)"}
        </text>
        <rect x="206" y="154" width="192" height="54" rx="10" fill="rgba(52,211,153,0.08)" stroke="rgba(52,211,153,0.45)" />
        <text x="302" y="177" textAnchor="middle" fill="#a7f3d0" fontFamily={FONT_SANS} fontSize="11.5" fontWeight="600">
          {zh ? "原样放行 · 系统原生" : "Native Passthrough"}
        </text>
        <text x="302" y="195" textAnchor="middle" fill="rgba(167,243,208,0.75)" fontFamily={FONT_SANS} fontSize="9.5">
          {zh ? "触控板与 Magic Mouse" : "Trackpad & Magic Mouse"}
        </text>

        {/* Check 2 No (or Logi daemon) -> Check 3 */}
        <line x1="390" y1="63" x2="454" y2="63" stroke="rgba(255,255,255,0.45)" strokeWidth="1.5" markerEnd="url(#d2-muted)" />
        <text x="422" y="54" textAnchor="middle" fill="rgba(255,255,255,0.6)" fontFamily={FONT_MONO} fontSize="9.5">
          {zh ? "否 / Logi" : "No / Logi"}
        </text>

        {/* Check 3: Remote smoothed */}
        <rect x="456" y="34" width="170" height="58" rx="10" fill="rgba(255,255,255,0.04)" stroke="rgba(255,255,255,0.22)" />
        <text x="541" y="59" textAnchor="middle" fill="rgba(255,255,255,0.94)" fontFamily={FONT_SANS} fontSize="12" fontWeight="600">
          {zh ? "3. 远程桌面已平滑?" : "3. Remote Smoothed?"}
        </text>
        <text x="541" y="77" textAnchor="middle" fill="rgba(255,255,255,0.5)" fontFamily={FONT_MONO} fontSize="9.5">
          Remote PID + Continuous=1
        </text>

        {/* Check 3 Yes -> Skip double-smooth */}
        <line x1="541" y1="92" x2="541" y2="150" stroke="#34d399" strokeWidth="1.5" markerEnd="url(#d2-emerald)" />
        <text x="550" y="124" fill="#34d399" fontFamily={FONT_MONO} fontSize="10">
          {zh ? "是" : "Yes"}
        </text>
        <rect x="454" y="154" width="174" height="54" rx="10" fill="rgba(52,211,153,0.08)" stroke="rgba(52,211,153,0.45)" />
        <text x="541" y="177" textAnchor="middle" fill="#a7f3d0" fontFamily={FONT_SANS} fontSize="11.5" fontWeight="600">
          {zh ? "原样放行" : "Pass Through"}
        </text>
        <text x="541" y="195" textAnchor="middle" fill="rgba(167,243,208,0.72)" fontFamily={FONT_SANS} fontSize="9.5">
          {zh ? "避免两端双重平滑" : "Avoid double smoothing"}
        </text>

        {/* Check 3 No -> Mouse Pipeline */}
        <line x1="628" y1="63" x2="664" y2="63" stroke="#38bdf8" strokeWidth="1.5" markerEnd="url(#d2-cyan)" />
        <text x="646" y="55" textAnchor="middle" fill="#38bdf8" fontFamily={FONT_MONO} fontSize="10">
          {zh ? "否" : "No"}
        </text>

        {/* Destination: Mouse Pipeline */}
        <rect x="666" y="28" width="134" height="70" rx="10" fill="rgba(56,189,248,0.12)" stroke="rgba(56,189,248,0.6)" />
        <text x="733" y="58" textAnchor="middle" fill="#e0f2fe" fontFamily={FONT_SANS} fontSize="12.5" fontWeight="600">
          {zh ? "鼠标处理管线" : "Mouse Pipeline"}
        </text>
        <text x="733" y="78" textAnchor="middle" fill="rgba(186,230,253,0.82)" fontFamily={FONT_SANS} fontSize="10">
          {zh ? "分应用翻转与平滑" : "Flip & Smooth"}
        </text>
      </svg>
    </DiagramFrame>
  );
}

/**
 * 图 3: 离散滚轮跳变 vs Mos Lerp + 峰值滤波曲线（含连续叠加与反向瞬时清零）
 */
export function LerpCurveDiagram({ lang = "en" }: { lang?: Lang }) {
  const zh = lang === "zh";
  const caption = zh
    ? "图 3 · 离散滚轮跳变（虚线）vs Mos 逐帧 Lerp + 峰值滤波轨迹（实线）"
    : "Fig 3 · Raw discrete wheel jumps (dashed) vs. Mos frame-synced Lerp + peak filter (solid)";

  return (
    <DiagramFrame caption={caption}>
      <svg
        viewBox="0 0 820 278"
        className="h-auto w-full min-w-[620px]"
        role="img"
        aria-label={caption}
      >
        {/* Plot grid */}
        <g stroke="rgba(255,255,255,0.07)" strokeWidth="1">
          <line x1="64" y1="54" x2="788" y2="54" />
          <line x1="64" y1="104" x2="788" y2="104" />
          <line x1="64" y1="154" x2="788" y2="154" />
          <line x1="64" y1="204" x2="788" y2="204" />
        </g>

        {/* Axes */}
        <line x1="64" y1="40" x2="64" y2="232" stroke="rgba(255,255,255,0.22)" strokeWidth="1.2" />
        <line x1="64" y1="232" x2="792" y2="232" stroke="rgba(255,255,255,0.22)" strokeWidth="1.2" />

        {/* Axis titles */}
        <text x="54" y="46" textAnchor="end" fill="rgba(255,255,255,0.5)" fontFamily={FONT_MONO} fontSize="10">
          {zh ? "页面位移" : "Position"}
        </text>
        <text x="790" y="252" textAnchor="end" fill="rgba(255,255,255,0.5)" fontFamily={FONT_MONO} fontSize="10">
          {zh ? "时间 t →" : "Time t →"}
        </text>

        {/* Tick markers on x-axis */}
        {[
          { x: 120, label: zh ? "滚轮 +1" : "Tick +1", color: "rgba(255,255,255,0.5)" },
          { x: 250, label: zh ? "滚轮 +1" : "Tick +1", color: "rgba(255,255,255,0.5)" },
          { x: 340, label: zh ? "滚轮 +1" : "Tick +1", color: "rgba(255,255,255,0.5)" },
          { x: 540, label: zh ? "反向 -1" : "Reverse -1", color: "#fbbf24" },
        ].map((tick) => (
          <g key={tick.x}>
            <line x1={tick.x} y1="46" x2={tick.x} y2="232" stroke={tick.color} strokeOpacity="0.22" strokeDasharray="3 4" />
            <circle cx={tick.x} cy="232" r="3" fill={tick.color} />
            <text x={tick.x} y="250" textAnchor="middle" fill={tick.color} fontFamily={FONT_MONO} fontSize="10">
              {tick.label}
            </text>
          </g>
        ))}

        {/* Raw discrete staircase (5-10Hz jumps) */}
        <path
          d="M 64 232 L 120 232 L 120 176 L 250 176 L 250 120 L 340 120 L 340 64 L 540 64 L 540 120 L 780 120"
          fill="none"
          stroke="rgba(255,255,255,0.34)"
          strokeWidth="1.6"
          strokeDasharray="6 4"
        />

        {/* Mos Lerp + Peak-Filter continuous trajectory */}
        <path
          d="M 64 232 L 120 232
             C 138 232, 156 196, 198 184
             C 220 178, 236 177, 250 177
             C 272 177, 294 142, 340 129
             C 368 121, 396 84, 448 72
             C 482 65, 512 64, 540 64
             C 560 64, 578 96, 616 109
             C 652 119, 694 120, 780 120"
          fill="none"
          stroke="#38bdf8"
          strokeWidth="2.6"
          strokeLinecap="round"
        />

        {/* Highlight dots on curve */}
        <circle cx="144" cy="218" r="3.5" fill="#38bdf8" />
        <circle cx="340" cy="129" r="3.5" fill="#38bdf8" />
        <circle cx="540" cy="64" r="4" fill="#fbbf24" />

        {/* Annotations */}
        <g fontFamily={FONT_SANS} fontSize="10.5">
          {/* Annotation 1: Peak filter soft onset */}
          <line x1="147" y1="215" x2="178" y2="215" stroke="rgba(56,189,248,0.55)" strokeWidth="1" />
          <text x="184" y="219" fill="#bae6fd">
            {zh ? "峰值滤波削平起步尖峰" : "Peak filter softens onset"}
          </text>

          {/* Annotation 2: Mid-flight stacking */}
          <line x1="344" y1="129" x2="376" y2="146" stroke="rgba(56,189,248,0.55)" strokeWidth="1" />
          <text x="382" y="150" fill="#bae6fd">
            {zh ? "同向滚轮滑行中无缝累加" : "Seamless mid-flight stacking"}
          </text>

          {/* Annotation 3: Instant reversal */}
          <line x1="544" y1="61" x2="574" y2="47" stroke="rgba(251,191,36,0.75)" strokeWidth="1" />
          <text x="580" y="51" fill="#fde68a">
            {zh ? "反向瞬时清零缓冲并转向" : "Instant buffer reset on reversal"}
          </text>
        </g>

        {/* Legend */}
        <g transform="translate(496, 14)">
          <line x1="0" y1="8" x2="22" y2="8" stroke="rgba(255,255,255,0.4)" strokeWidth="1.6" strokeDasharray="5 3" />
          <text x="28" y="12" fill="rgba(255,255,255,0.65)" fontFamily={FONT_MONO} fontSize="10.5">
            {zh ? "原始滚轮 5–10Hz" : "Raw wheel 5–10Hz"}
          </text>
          <line x1="164" y1="8" x2="186" y2="8" stroke="#38bdf8" strokeWidth="2.6" />
          <text x="192" y="12" fill="#e0f2fe" fontFamily={FONT_MONO} fontSize="10.5">
            {zh ? "Mos 60/120Hz" : "Mos 60/120Hz"}
          </text>
        </g>
      </svg>
    </DiagramFrame>
  );
}
