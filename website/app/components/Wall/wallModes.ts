import {
  NOTE_COLORS,
  NOTE_COLOR_KEYS,
  WORLD_H,
  WORLD_W,
  type NoteColor,
  type WallNote,
} from "@/app/services/wall";
import type { WorldRect } from "@/app/wall/useViewport";
import { CARD_HALF, CARD_W, type NoteLayout } from "./noteLayout";
import { DEFAULT_WALL_CONFIG, type ClusterModeConfig, type WallConfig } from "./wallConfig";

export type WallMode = "free" | "timeline" | "color" | "region";

export const WALL_MODE_KEYS: readonly WallMode[] = [
  "free",
  "timeline",
  "color",
  "region",
] as const;

export function isStructuredMode(mode: WallMode): boolean {
  return mode === "timeline" || mode === "color" || mode === "region";
}

export interface LayoutZone {
  id: string;
  labelKey:
    | "colorAmber"
    | "colorRose"
    | "colorSky"
    | "colorMint"
    | "colorLilac"
    | "colorBlush"
    | "groupZh"
    | "groupEn"
    | "groupJa"
    | "groupKo"
    | "groupOther";
  count: number;
  accent: string;
  x: number;
  y: number;
  w: number;
  h: number;
}

export interface NoteTarget {
  cx: number;
  cy: number;
  rotRad: number;
  delayMs: number;
}

export interface TimelineTick {
  key: string;
  label: string;
  worldY: number;
  ratio: number;
  count: number;
}

export interface ModeLayoutResult {
  /** Per-layout target geometry indexed in lockstep with `layouts[]`. */
  targets: NoteTarget[];
  /** Bounding box of all placed cards (plus zones) for fitToBounds. */
  contentBounds: WorldRect;
  /** Scroll/pan world rectangle for useViewport and SpatialGrid. */
  worldRect: WorldRect;
  /** Decorative dashed territory cards for clustered views (0 for free/timeline). */
  zones: LayoutZone[];
  /** Chronological bucket anchors for the right-side timeline rail (timeline mode only). */
  timelineTicks: TimelineTick[];
}

export type ScriptGroupKey = "zh" | "en" | "ja" | "ko" | "other";

// Classify a note into a language/script archipelago without relying on private
// backend geo data (which is stored server-side only and never emitted publicly).
const RE_KANA = /[\u3040-\u30FF\u31F0-\u31FF]/;
const RE_HANGUL = /[\uAC00-\uD7AF\u1100-\u11FF\u3130-\u318F]/;
const RE_HAN = /[\u4E00-\u9FFF\u3400-\u4DBF]/;
const RE_OTHER_SCRIPT = /[\u0400-\u052F\u0370-\u03FF\u0590-\u05FF\u0600-\u06FF\u0900-\u097F\u0E00-\u0E7F]/;
const RE_LATIN = /[A-Za-z\u00C0-\u024F]/;

export function classifyNoteGroup(note: WallNote): ScriptGroupKey {
  const sample = `${note.body} ${note.name}`;
  if (RE_KANA.test(sample)) return "ja";
  if (RE_HANGUL.test(sample)) return "ko";
  if (RE_HAN.test(sample)) return "zh";
  if (RE_OTHER_SCRIPT.test(note.body)) return "other";
  if (RE_LATIN.test(sample)) return "en";
  return "other";
}

const COLOR_LABEL_KEYS: Record<NoteColor, LayoutZone["labelKey"]> = {
  amber: "colorAmber",
  rose: "colorRose",
  sky: "colorSky",
  mint: "colorMint",
  lilac: "colorLilac",
  blush: "colorBlush",
};

const GROUP_META: ReadonlyArray<{
  key: ScriptGroupKey;
  labelKey: LayoutZone["labelKey"];
  accent: string;
}> = [
  { key: "zh", labelKey: "groupZh", accent: NOTE_COLORS.amber.bg },
  { key: "en", labelKey: "groupEn", accent: NOTE_COLORS.sky.bg },
  { key: "ja", labelKey: "groupJa", accent: NOTE_COLORS.blush.bg },
  { key: "ko", labelKey: "groupKo", accent: NOTE_COLORS.lilac.bg },
  { key: "other", labelKey: "groupOther", accent: NOTE_COLORS.mint.bg },
];

const DEFAULT_WORLD_RECT: WorldRect = { minX: 0, minY: 0, maxX: WORLD_W, maxY: WORLD_H };

function clamp(v: number, lo: number, hi: number): number {
  return Math.min(hi, Math.max(lo, v));
}

// Deterministic small organic tilt in radians for structured modes (safe inside 24px gap).
function subtleTiltRad(index: number, maxDeg = 1.8): number {
  const step = ((index * 7 + 3) % 9) - 4; // -4..4
  return ((step / 4) * maxDeg * Math.PI) / 180;
}

interface MasonryPack {
  items: { layoutIdx: number; cx: number; cy: number; rotRad: number }[];
  width: number;
  height: number;
}

// Shortest-column variable-height Masonry packer. Guarantees zero card overlap
// for any note count (15 seed notes or 800+ live production notes) by placing
// every card according to its measured `cardH` with strict gap margins.
function packMasonry(
  indices: number[],
  layouts: readonly NoteLayout[],
  cols: number,
  gapX: number,
  gapY: number,
  maxTiltDeg: number,
): MasonryPack {
  const safeCols = Math.max(1, Math.min(cols, Math.max(1, indices.length)));
  const colHeights = new Float64Array(safeCols);
  const items: MasonryPack["items"] = new Array(indices.length);

  for (let i = 0; i < indices.length; i++) {
    const layoutIdx = indices[i];
    const L = layouts[layoutIdx];
    let bestCol = 0;
    let bestY = colHeights[0];
    for (let c = 1; c < safeCols; c++) {
      if (colHeights[c] < bestY) {
        bestY = colHeights[c];
        bestCol = c;
      }
    }
    const left = bestCol * (CARD_W + gapX);
    const top = bestY;
    const cx = left + CARD_HALF;
    const cy = top + L.cardH * 0.5;
    colHeights[bestCol] = top + L.cardH + gapY;
    items[i] = { layoutIdx, cx, cy, rotRad: subtleTiltRad(layoutIdx, maxTiltDeg) };
  }

  let maxH = 0;
  for (let c = 0; c < safeCols; c++) {
    if (colHeights[c] > maxH) maxH = colHeights[c];
  }
  const height = maxH > gapY ? maxH - gapY : maxH;
  const width = safeCols * CARD_W + (safeCols - 1) * gapX;
  return { items, width, height };
}

interface ClusterInput {
  id: string;
  labelKey: LayoutZone["labelKey"];
  accent: string;
  indices: number[];
}

// Pack multiple variable-sized groups into a balanced 2D archipelago where each
// island scales dynamically to its note count (zero overlap inside or across islands).
function packClusters(
  clusters: ClusterInput[],
  layouts: readonly NoteLayout[],
  viewW: number,
  stagger: boolean,
  clusterCfg: ClusterModeConfig,
  morphStaggerMs: number,
): ModeLayoutResult {
  const n = layouts.length;
  const targets: NoteTarget[] = new Array(n);
  const nonEmpty = clusters.filter((c) => c.indices.length > 0);
  if (nonEmpty.length === 0) {
    return {
      targets,
      contentBounds: { minX: WORLD_W / 2 - 500, minY: WORLD_H / 2 - 350, maxX: WORLD_W / 2 + 500, maxY: WORLD_H / 2 + 350 },
      worldRect: DEFAULT_WORLD_RECT,
      zones: [],
      timelineTicks: [],
    };
  }

  const GAP_X = clusterCfg.gapX;
  const GAP_Y = clusterCfg.gapY;
  const ZONE_PAD_X = clusterCfg.zonePad;
  const ZONE_PAD_TOP = Math.max(54, clusterCfg.zonePad + 30);
  const ZONE_PAD_BOTTOM = clusterCfg.zonePad;
  const ISLAND_GAP_X = clusterCfg.islandGap;
  const ISLAND_GAP_Y = clusterCfg.islandGap;

  // Pack each island internally using a ~4:3 target aspect ratio so 2 notes and
  // 200 notes both form clean, legible islands with zero card overlap.
  const packedIslands = nonEmpty.map((cl) => {
    // Newest notes first inside each cluster for better browsing.
    const sorted = [...cl.indices].sort((a, b) => layouts[b].note.createdAt - layouts[a].note.createdAt);
    const m = sorted.length;
    const gCols = clamp(Math.ceil(Math.sqrt(m * 1.25)), 1, Math.max(1, Math.round(clusterCfg.maxInnerCols)));
    const pack = packMasonry(sorted, layouts, gCols, GAP_X, GAP_Y, clusterCfg.maxTiltDeg);
    const w = Math.max(CARD_W + ZONE_PAD_X * 2, pack.width + ZONE_PAD_X * 2);
    const h = pack.height + ZONE_PAD_TOP + ZONE_PAD_BOTTOM;
    return { cl, pack, w, h };
  });

  const islandCols =
    nonEmpty.length <= 2
      ? nonEmpty.length
      : nonEmpty.length === 4
        ? 2
        : viewW > 0 && viewW < 760
          ? 2
          : 3;

  // Arrange islands in rows, centering each row horizontally for visual balance.
  const rows: (typeof packedIslands)[] = [];
  for (let i = 0; i < packedIslands.length; i += islandCols) {
    rows.push(packedIslands.slice(i, i + islandCols));
  }

  const rowWidths: number[] = [];
  const rowHeights: number[] = [];
  let totalW = 0;
  let totalH = 0;
  for (let r = 0; r < rows.length; r++) {
    const row = rows[r];
    let rw = 0;
    let rh = 0;
    for (let c = 0; c < row.length; c++) {
      rw += row[c].w + (c > 0 ? ISLAND_GAP_X : 0);
      if (row[c].h > rh) rh = row[c].h;
    }
    rowWidths.push(rw);
    rowHeights.push(rh);
    if (rw > totalW) totalW = rw;
    totalH += rh + (r > 0 ? ISLAND_GAP_Y : 0);
  }

  // Center the entire archipelago around the world's center so transitions from
  // classic/free feel spatially grounded.
  const originX = WORLD_W * 0.5 - totalW * 0.5;
  const originY = WORLD_H * 0.5 - totalH * 0.5;

  const zones: LayoutZone[] = [];
  const totalStaggerMs = stagger ? Math.min(morphStaggerMs, n * 4) : 0;
  let cursorY = originY;
  let orderCounter = 0;

  for (let r = 0; r < rows.length; r++) {
    const row = rows[r];
    const rh = rowHeights[r];
    let cursorX = originX + (totalW - rowWidths[r]) * 0.5;

    for (let c = 0; c < row.length; c++) {
      const { cl, pack, w, h } = row[c];
      const zx = cursorX;
      const zy = cursorY + (rh - h) * 0.5;
      zones.push({
        id: cl.id,
        labelKey: cl.labelKey,
        count: cl.indices.length,
        accent: cl.accent,
        x: zx,
        y: zy,
        w,
        h,
      });

      const innerX = zx + (w - pack.width) * 0.5;
      const innerY = zy + ZONE_PAD_TOP;
      for (let i = 0; i < pack.items.length; i++) {
        const it = pack.items[i];
        const delayMs = n > 1 ? (orderCounter / (n - 1)) * totalStaggerMs : 0;
        orderCounter++;
        targets[it.layoutIdx] = {
          cx: innerX + it.cx,
          cy: innerY + it.cy,
          rotRad: it.rotRad,
          delayMs,
        };
      }
      cursorX += w + ISLAND_GAP_X;
    }
    cursorY += rh + ISLAND_GAP_Y;
  }

  const contentBounds: WorldRect = {
    minX: originX,
    minY: originY,
    maxX: originX + totalW,
    maxY: originY + totalH,
  };
  const margin = Math.max(600, Math.min(1400, Math.max(totalW, totalH) * 0.25));
  const worldRect: WorldRect = {
    minX: Math.min(0, contentBounds.minX - margin),
    minY: Math.min(0, contentBounds.minY - margin),
    maxX: Math.max(WORLD_W, contentBounds.maxX + margin),
    maxY: Math.max(WORLD_H, contentBounds.maxY + margin),
  };

  return { targets, contentBounds, worldRect, zones, timelineTicks: [] };
}

export function computeModeLayout(
  mode: WallMode,
  layouts: readonly NoteLayout[],
  viewW: number,
  viewH: number,
  stagger: boolean,
  config: WallConfig = DEFAULT_WALL_CONFIG,
): ModeLayoutResult {
  const n = layouts.length;
  const morphStaggerMs = config.physics.morphStaggerMs;

  // Physics Free (default): preserve the author's original normalized (x, y) coordinates.
  if (mode === "free") {
    const targets: NoteTarget[] = new Array(n);
    const totalStaggerMs = stagger ? Math.min(morphStaggerMs, n * 3.5) : 0;
    let minX = Infinity;
    let minY = Infinity;
    let maxX = -Infinity;
    let maxY = -Infinity;

    for (let i = 0; i < n; i++) {
      const L = layouts[i];
      const cx = L.note.x * WORLD_W;
      const cy = L.note.y * WORLD_H - CARD_HALF + L.cardH * 0.5;
      const rotRad = (L.note.rot * Math.PI) / 180;
      const delayMs = n > 1 ? (i / (n - 1)) * totalStaggerMs : 0;
      targets[i] = { cx, cy, rotRad, delayMs };
      if (cx - CARD_HALF < minX) minX = cx - CARD_HALF;
      if (cx + CARD_HALF > maxX) maxX = cx + CARD_HALF;
      if (cy - L.cardH * 0.5 < minY) minY = cy - L.cardH * 0.5;
      if (cy + L.cardH * 0.5 > maxY) maxY = cy + L.cardH * 0.5;
    }

    const contentBounds: WorldRect =
      n > 0
        ? { minX, minY, maxX, maxY }
        : { minX: WORLD_W / 2 - 500, minY: WORLD_H / 2 - 350, maxX: WORLD_W / 2 + 500, maxY: WORLD_H / 2 + 350 };

    return { targets, contentBounds, worldRect: DEFAULT_WORLD_RECT, zones: [], timelineTicks: [] };
  }

  // Timeline Waterfall: newest-first variable-height Masonry with zero overlap.
  // Column count adapts automatically to viewport width (unless capped via debug maxCols > 0).
  if (mode === "timeline") {
    const tl = config.timeline;
    const sorted = Array.from({ length: n }, (_, i) => i).sort(
      (a, b) => layouts[b].note.createdAt - layouts[a].note.createdAt,
    );
    const gapX = tl.gapX;
    const gapY = tl.gapY;
    const railReserve = viewW >= 640 && tl.showTimelineRail ? 188 : 56;
    const usableW = Math.max(CARD_W, (viewW || 1280) - railReserve);
    const autoCols = Math.max(1, Math.floor((usableW + gapX) / (CARD_W + gapX)));
    const cols = tl.maxCols > 0 ? Math.min(autoCols, Math.max(1, Math.round(tl.maxCols))) : autoCols;
    const pack = packMasonry(sorted, layouts, cols, gapX, gapY, tl.maxTiltDeg);

    const originX = WORLD_W * 0.5 - pack.width * 0.5;
    const originY = 120;
    const targets: NoteTarget[] = new Array(n);
    const totalStaggerMs = stagger ? Math.min(morphStaggerMs, n * 4) : 0;

    // Collect chronological YYYY-MM buckets with their earliest (highest) worldY.
    const buckets = new Map<string, { label: string; worldY: number; count: number }>();
    for (let i = 0; i < pack.items.length; i++) {
      const it = pack.items[i];
      const worldX = originX + it.cx;
      const worldY = originY + it.cy;
      targets[it.layoutIdx] = {
        cx: worldX,
        cy: worldY,
        rotRad: it.rotRad,
        delayMs: n > 1 ? (i / (n - 1)) * totalStaggerMs : 0,
      };
      const L = layouts[it.layoutIdx];
      const d = new Date(L.note.createdAt);
      const yr = d.getFullYear();
      const mo = d.getMonth() + 1;
      const key = `${yr}-${String(mo).padStart(2, "0")}`;
      const cardTopY = worldY - L.cardH * 0.5;
      const existing = buckets.get(key);
      if (!existing) {
        buckets.set(key, { label: `${yr}.${String(mo).padStart(2, "0")}`, worldY: cardTopY, count: 1 });
      } else {
        existing.count++;
        if (cardTopY < existing.worldY) existing.worldY = cardTopY;
      }
    }

    const contentBounds: WorldRect =
      n > 0
        ? {
            minX: originX,
            minY: originY,
            maxX: originX + pack.width,
            maxY: originY + pack.height,
          }
        : { minX: WORLD_W / 2 - 420, minY: originY, maxX: WORLD_W / 2 + 420, maxY: originY + 500 };

    const spanH = Math.max(1, contentBounds.maxY - contentBounds.minY);
    const timelineTicks: TimelineTick[] = Array.from(buckets.entries())
      .map(([key, b]) => ({
        key,
        label: b.label,
        worldY: b.worldY,
        ratio: clamp((b.worldY - contentBounds.minY) / spanH, 0, 1),
        count: b.count,
      }))
      .sort((a, b) => a.worldY - b.worldY);

    const padSide = Math.max(360, (viewW || 1280) * 0.35);
    const padBottom = Math.max(220, (viewH || 800) * 0.25);
    const worldRect: WorldRect = {
      minX: Math.min(0, contentBounds.minX - padSide),
      minY: 0,
      maxX: Math.max(WORLD_W, contentBounds.maxX + padSide),
      maxY: Math.max(contentBounds.maxY + padBottom, (viewH || 800) + 120),
    };

    return { targets, contentBounds, worldRect, zones: [], timelineTicks };
  }

  // Color Clusters: 6 palette islands sized proportionally to each color's note count.
  if (mode === "color") {
    const byColor = new Map<NoteColor, number[]>();
    for (const k of NOTE_COLOR_KEYS) byColor.set(k, []);
    for (let i = 0; i < n; i++) {
      const c = layouts[i].note.color;
      byColor.get(c)?.push(i);
    }
    const clusters: ClusterInput[] = NOTE_COLOR_KEYS.map((k) => ({
      id: `color-${k}`,
      labelKey: COLOR_LABEL_KEYS[k],
      accent: NOTE_COLORS[k].bg,
      indices: byColor.get(k) ?? [],
    }));
    return packClusters(clusters, layouts, viewW, stagger, config.color, morphStaggerMs);
  }

  // Language / Script Islands: auto-grouped cultural archipelagos (works on both seed & live API).
  const byGroup = new Map<ScriptGroupKey, number[]>();
  for (const g of GROUP_META) byGroup.set(g.key, []);
  for (let i = 0; i < n; i++) {
    const g = classifyNoteGroup(layouts[i].note);
    byGroup.get(g)?.push(i);
  }
  const clusters: ClusterInput[] = GROUP_META.map((g) => ({
    id: `group-${g.key}`,
    labelKey: g.labelKey,
    accent: g.accent,
    indices: byGroup.get(g.key) ?? [],
  }));
  return packClusters(clusters, layouts, viewW, stagger, config.region, morphStaggerMs);
}
