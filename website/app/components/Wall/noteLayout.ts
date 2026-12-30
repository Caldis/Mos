import {
  NOTE_COLORS,
  WORLD_H,
  WORLD_W,
  type WallNote,
} from "@/app/services/wall";
import { relativeTime } from "./noteFormat";
import {
  NOTE_COLOR_RGB,
  NOTE_FOOTER,
  PLACED_METRICS,
  PLACED_QUAD_PAD,
} from "./noteSpec";

// Re-export placed-note geometry derived from noteSpec.ts (single source of truth).
export { NOTE_COLOR_RGB };
export const CARD_W = PLACED_METRICS.width;
export const CARD_HALF = PLACED_METRICS.half;
export const CARD_K = PLACED_METRICS.k;
export const PAD_X = PLACED_METRICS.padX;
export const PAD_TOP = PLACED_METRICS.padTop;
export const PAD_BOTTOM = PLACED_METRICS.padBottom;
export const CONTENT_W = PLACED_METRICS.contentW;
export const BODY_FONT_SIZE = PLACED_METRICS.bodyFontSize;
export const BODY_LINE_H = PLACED_METRICS.bodyLineH;
export const FOOTER_PAD_TOP = PLACED_METRICS.footerPadTop;
export const FOOTER_FONT_SIZE = PLACED_METRICS.footerFontSize;
export const FOOTER_LINE_H = PLACED_METRICS.footerLineH;
export const FOOTER_TIME_GAP = PLACED_METRICS.footerTimeGap;
export const MIN_CARD_H = PLACED_METRICS.minCardH;

export const TAPE_W = PLACED_METRICS.tapeW;
export const TAPE_H = PLACED_METRICS.tapeH;
export const TAPE_TOP = PLACED_METRICS.tapeTop;

export const QUAD_PAD_L = PLACED_QUAD_PAD.left;
export const QUAD_PAD_R = PLACED_QUAD_PAD.right;
export const QUAD_PAD_T = PLACED_QUAD_PAD.top;
export const QUAD_PAD_B = PLACED_QUAD_PAD.bottom;

export interface FontStacks {
  bodyFont: string;
  footerFont: string;
  rawHandFamily: string;
}

// Resolve the live computed font families from CSS variables so Canvas 2D uses the
// exact Next.js Caveat WebFont + HandCJKAdjust (75% size-adjust) + system CJK stack.
export function resolveFontStacks(): FontStacks {
  if (typeof document === "undefined") {
    return {
      bodyFont: `${BODY_FONT_SIZE}px cursive`,
      footerFont: `500 ${FOOTER_FONT_SIZE}px sans-serif`,
      rawHandFamily: "cursive",
    };
  }
  const probe = document.createElement("span");
  probe.className = "font-hand";
  probe.style.position = "fixed";
  probe.style.visibility = "hidden";
  probe.style.pointerEvents = "none";
  probe.textContent = "A";
  document.body.appendChild(probe);
  const handFamily = getComputedStyle(probe).fontFamily || "cursive";
  const bodyFamily = getComputedStyle(document.body).fontFamily || "sans-serif";
  probe.remove();
  return {
    bodyFont: `400 ${BODY_FONT_SIZE}px ${handFamily}`,
    footerFont: `500 ${FOOTER_FONT_SIZE}px ${bodyFamily}`,
    rawHandFamily: handFamily,
  };
}

// Grapheme splitter (handles surrogate pairs, emoji ZWJ, combining marks).
type SegmenterLike = { segment(input: string): Iterable<{ segment: string }> };
let graphemeSeg: SegmenterLike | null | undefined;
function splitGraphemes(s: string): string[] {
  if (graphemeSeg === undefined) {
    const IntlAny = Intl as unknown as { Segmenter?: new (loc?: string, opts?: { granularity: string }) => SegmenterLike };
    graphemeSeg = IntlAny.Segmenter ? new IntlAny.Segmenter(undefined, { granularity: "grapheme" }) : null;
  }
  if (graphemeSeg) {
    const out: string[] = [];
    for (const seg of graphemeSeg.segment(s)) out.push(seg.segment);
    return out;
  }
  return Array.from(s);
}

// Breakable token regex: CJK / fullwidth chars break individually (keeping trailing closing
// punctuation attached to avoid orphan punctuation at line start, matching UAX #14),
// whitespace separates words, and non-CJK words stay grouped unless wider than maxW.
const TOKEN_RE = /\s+|[\u3000-\u303F\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF\uFF00-\uFFEF][！。，、？：；）)】》」』!?.,:;]*|[^\s\u3000-\u303F\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF\uFF00-\uFFEF]+/g;

export function wrapText(ctx: CanvasRenderingContext2D, raw: string, maxW: number): string[] {
  // Original DOM uses default white-space: normal (collapses whitespace & newlines).
  const text = raw.replace(/\s+/g, " ").trim();
  if (!text) return [""];

  if (ctx.measureText(text).width <= maxW) return [text];

  const tokens = text.match(TOKEN_RE);
  if (!tokens) return [text];

  const lines: string[] = [];
  let line = "";

  const pushOverflowToken = (tok: string) => {
    const chars = splitGraphemes(tok);
    let chunk = "";
    for (let i = 0; i < chars.length; i++) {
      const next = chunk + chars[i];
      if (chunk && ctx.measureText(next).width > maxW) {
        lines.push(chunk);
        chunk = chars[i];
      } else {
        chunk = next;
      }
    }
    line = chunk;
  };

  for (let i = 0; i < tokens.length; i++) {
    const tok = tokens[i];
    if (tok === " ") {
      if (!line) continue; // collapse leading space on a new line
      if (ctx.measureText(line + " ").width <= maxW) {
        line += " ";
      } else {
        lines.push(line.trimEnd());
        line = "";
      }
      continue;
    }

    const candidate = line + tok;
    if (ctx.measureText(candidate).width <= maxW) {
      line = candidate;
    } else if (line) {
      lines.push(line.trimEnd());
      line = "";
      if (ctx.measureText(tok).width <= maxW) {
        line = tok;
      } else {
        pushOverflowToken(tok);
      }
    } else {
      pushOverflowToken(tok);
    }
  }
  if (line.trimEnd()) lines.push(line.trimEnd());
  return lines.length ? lines : [""];
}

function truncateText(ctx: CanvasRenderingContext2D, text: string, maxW: number): string {
  if (maxW <= 4) return "";
  if (ctx.measureText(text).width <= maxW) return text;
  const ell = "…";
  const ellW = ctx.measureText(ell).width;
  const budget = maxW - ellW;
  if (budget <= 0) return ell;
  const chars = splitGraphemes(text);
  let lo = 0;
  let hi = chars.length;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (ctx.measureText(chars.slice(0, mid).join("")).width <= budget) lo = mid;
    else hi = mid - 1;
  }
  return lo > 0 ? chars.slice(0, lo).join("") + ell : ell;
}

export interface NoteLayout {
  note: WallNote;
  index: number; // Z-order index (oldest → newest)
  left: number;  // world-px top-left before rotation (= note.x * WORLD_W - 88)
  top: number;   // world-px top-left before rotation (= note.y * WORLD_H - 88)
  cx: number;    // world-px rotation center X
  cy: number;    // world-px rotation center Y
  cardH: number; // exact (or initially estimated) card height in world px
  rotRad: number;
  cosR: number;
  sinR: number;
  // Conservative world-px AABB (including rotation + shadow padding) for culling
  minX: number;
  minY: number;
  maxX: number;
  maxY: number;
  // Measured text layout (lazily populated before first rasterization)
  measured: boolean;
  lines: string[];
  nameTrunc: string;
  timeText: string;
  timeW: number;
  // Content area (relative to card top-left) baked into the text atlas
  contentH: number;
  // Entrance stagger delay (seconds)
  entranceDelay: number;
  // Per-note birth timestamp (ms) for newly added single notes after initial load
  bornAt: number;
  // Direct O(1) per-LOD atlas slot cache (invalidated automatically by page.version)
  atlasSlots: [unknown, unknown, unknown];
  // GPU spring-physics state (zero per-frame heap allocations; stays dormant in classic mode)
  targetCx: number;
  targetCy: number;
  targetRotRad: number;
  pendingCx: number;
  pendingCy: number;
  pendingRotRad: number;
  morphAt: number; // performance.now() timestamp when staggered morph target activates
  inMorph: boolean; // true while transitioning between layout modes (independent of mouse wake)
  flightSoft: boolean; // true during newly-posted note launch flight for graceful camera chase
  vx: number;
  vy: number;
  vrot: number;
  physScale: number;
  vscale: number;
  lift: number; // 0..1 smooth focus elevation (drives stronger drop shadow & top sheen)
}

// Fast initial height guess (0ms for 10,000 notes) before lazy exact text measurement.
function estimateCardH(body: string): number {
  let units = 0;
  for (let i = 0; i < body.length; i++) {
    units += body.charCodeAt(i) > 255 ? 1.55 : 0.72;
  }
  const estLines = Math.max(1, Math.ceil(units / 14.5));
  return Math.max(
    MIN_CARD_H,
    Math.ceil(PAD_TOP + estLines * BODY_LINE_H + FOOTER_PAD_TOP + FOOTER_LINE_H + PAD_BOTTOM),
  );
}

export function updateLayoutBounds(L: NoteLayout): void {
  L.cx = L.left + CARD_HALF;
  L.cy = L.top + L.cardH * 0.5;
  syncLayoutAABB(L);
}

// Recompute rotated AABB & trig from current (cx, cy, rotRad, physScale) during physics motion.
export function syncLayoutAABB(L: NoteLayout): void {
  L.left = L.cx - CARD_HALF;
  L.top = L.cy - L.cardH * 0.5;
  L.cosR = Math.cos(L.rotRad);
  L.sinR = Math.sin(L.rotRad);
  const s = L.physScale || 1;
  const hw = CARD_HALF * s + Math.max(QUAD_PAD_L, QUAD_PAD_R);
  const hh = L.cardH * 0.5 * s + Math.max(QUAD_PAD_T, QUAD_PAD_B);
  const ac = Math.abs(L.cosR);
  const as = Math.abs(L.sinR);
  const extX = hw * ac + hh * as;
  const extY = hw * as + hh * ac;
  L.minX = L.cx - extX;
  L.maxX = L.cx + extX;
  L.minY = L.cy - extY;
  L.maxY = L.cy + extY;
}

export function createNoteLayout(
  note: WallNote,
  index: number,
  entranceDelay: number,
  bornAt: number,
): NoteLayout {
  const left = note.x * WORLD_W - CARD_HALF;
  const top = note.y * WORLD_H - CARD_HALF;
  const rotRad = (note.rot * Math.PI) / 180;
  const cardH = estimateCardH(note.body);
  const L: NoteLayout = {
    note,
    index,
    left,
    top,
    cx: 0,
    cy: 0,
    cardH,
    rotRad,
    cosR: Math.cos(rotRad),
    sinR: Math.sin(rotRad),
    minX: 0,
    minY: 0,
    maxX: 0,
    maxY: 0,
    measured: false,
    lines: [],
    nameTrunc: "",
    timeText: "",
    timeW: 0,
    contentH: Math.max(1, cardH - PAD_TOP - PAD_BOTTOM),
    entranceDelay,
    bornAt,
    atlasSlots: [null, null, null],
    targetCx: 0,
    targetCy: 0,
    targetRotRad: rotRad,
    pendingCx: 0,
    pendingCy: 0,
    pendingRotRad: rotRad,
    morphAt: 0,
    inMorph: false,
    flightSoft: false,
    vx: 0,
    vy: 0,
    vrot: 0,
    physScale: 1,
    vscale: 0,
    lift: 0,
  };
  updateLayoutBounds(L);
  L.targetCx = L.cx;
  L.targetCy = L.cy;
  L.pendingCx = L.cx;
  L.pendingCy = L.cy;
  return L;
}

export function measureNoteLayout(
  L: NoteLayout,
  ctx: CanvasRenderingContext2D,
  fonts: FontStacks,
  language: string,
  anonymousLabel: string,
  nowMs: number,
): boolean {
  if (L.measured) return false;
  ctx.font = fonts.bodyFont;
  const lines = wrapText(ctx, L.note.body, CONTENT_W);

  ctx.font = fonts.footerFont;
  const timeText = relativeTime(L.note.createdAt, language, nowMs);
  const timeW = ctx.measureText(timeText).width;
  const rawName = L.note.name?.trim() || anonymousLabel;
  const maxNameW = Math.max(0, CONTENT_W - timeW - FOOTER_TIME_GAP);
  const nameTrunc = truncateText(ctx, rawName, maxNameW);

  const exactH = Math.max(
    MIN_CARD_H,
    Math.ceil(PAD_TOP + lines.length * BODY_LINE_H + FOOTER_PAD_TOP + FOOTER_LINE_H + PAD_BOTTOM),
  );
  const oldH = L.cardH;
  const heightChanged = exactH !== oldH;
  L.lines = lines;
  L.timeText = timeText;
  L.timeW = timeW;
  L.nameTrunc = nameTrunc;
  L.cardH = exactH;
  L.contentH = Math.max(1, exactH - PAD_TOP - PAD_BOTTOM);
  L.measured = true;
  if (heightChanged) {
    const deltaCy = (exactH - oldH) * 0.5;
    L.targetCy += deltaCy;
    L.pendingCy += deltaCy;
    updateLayoutBounds(L);
  }
  return heightChanged;
}

// Rasterize ONLY the card's text content (body + footer) onto a scratch 2D canvas
// at `density` scale (e.g. 1x / 2x / 4x) with transparent background.
// Paper fill, rounded corners, 3-layer box-shadow, top highlight, and tape are
// rendered analytically by the GPU shader at infinite resolution.
export function rasterizeNoteText(
  L: NoteLayout,
  ctx: CanvasRenderingContext2D,
  fonts: FontStacks,
  density: number,
): { pw: number; ph: number } {
  // Small horizontal/vertical bleed prevents Caveat cursive swashes from clipping.
  const BLEED_X = 4;
  const BLEED_Y = 3;
  const logicalW = CONTENT_W + BLEED_X * 2;
  const logicalH = L.contentH + BLEED_Y * 2;
  const pw = Math.max(1, Math.ceil(logicalW * density));
  const ph = Math.max(1, Math.ceil(logicalH * density));

  const canvas = ctx.canvas;
  if (canvas.width < pw) canvas.width = Math.max(pw, 512);
  if (canvas.height < ph) canvas.height = Math.max(ph, 512);

  ctx.setTransform(1, 0, 0, 1, 0, 0);
  ctx.clearRect(0, 0, pw, ph);
  ctx.setTransform(density, 0, 0, density, BLEED_X * density, BLEED_Y * density);

  const ink = NOTE_COLORS[L.note.color].ink;
  ctx.fillStyle = ink;
  ctx.globalAlpha = 1;
  ctx.textBaseline = "top";
  ctx.textAlign = "left";

  // Body lines
  ctx.font = fonts.bodyFont;
  const bodyOffsetY = (BODY_LINE_H - BODY_FONT_SIZE) * 0.45;
  for (let i = 0; i < L.lines.length; i++) {
    ctx.fillText(L.lines[i], 0, i * BODY_LINE_H + bodyOffsetY);
  }

  // Footer (pinned to bottom of content area, matching mt-auto)
  ctx.font = fonts.footerFont;
  ctx.globalAlpha = NOTE_FOOTER.opacity;
  const footerY = L.contentH - FOOTER_LINE_H + (FOOTER_LINE_H - FOOTER_FONT_SIZE) * 0.45;
  ctx.textAlign = "left";
  ctx.fillText(L.nameTrunc, 0, footerY);
  ctx.textAlign = "right";
  ctx.fillText(L.timeText, CONTENT_W, footerY);

  ctx.globalAlpha = 1;
  ctx.textAlign = "left";
  return { pw, ph };
}

export const TEXT_BLEED_X = 4;
export const TEXT_BLEED_Y = 3;

// --- Dynamic Uniform Grid Spatial Index -------------------------------------
// O(1) hit-testing, O(k) physics neighborhood queries, and fast viewport culling
// for thousands of notes across both the default board and expanded layout modes.
const BASE_CELL_SIZE = 360;
const MAX_GRID_CELLS = 4096;

export class SpatialGrid {
  private originX = 0;
  private originY = 0;
  private cellSize = BASE_CELL_SIZE;
  private cols = Math.ceil(WORLD_W / BASE_CELL_SIZE);
  private rows = Math.ceil(WORLD_H / BASE_CELL_SIZE);
  private total = Math.ceil(WORLD_W / BASE_CELL_SIZE) * Math.ceil(WORLD_H / BASE_CELL_SIZE);
  private cells: number[][] = Array.from(
    { length: Math.ceil(WORLD_W / BASE_CELL_SIZE) * Math.ceil(WORLD_H / BASE_CELL_SIZE) },
    () => [],
  );
  private stamps = new Int32Array(0);
  private stamp = 0;

  rebuild(layouts: NoteLayout[], useTargets = false): void {
    let minX = 0;
    let minY = 0;
    let maxX = WORLD_W;
    let maxY = WORLD_H;
    const padX = CARD_HALF + Math.max(QUAD_PAD_L, QUAD_PAD_R);
    const padYBase = Math.max(QUAD_PAD_T, QUAD_PAD_B);
    for (let i = 0; i < layouts.length; i++) {
      const L = layouts[i];
      const x0 = useTargets ? L.pendingCx - padX : L.minX;
      const x1 = useTargets ? L.pendingCx + padX : L.maxX;
      const y0 = useTargets ? L.pendingCy - L.cardH * 0.5 - padYBase : L.minY;
      const y1 = useTargets ? L.pendingCy + L.cardH * 0.5 + padYBase : L.maxY;
      if (x0 < minX) minX = x0;
      if (y0 < minY) minY = y0;
      if (x1 > maxX) maxX = x1;
      if (y1 > maxY) maxY = y1;
    }

    const spanW = Math.max(WORLD_W, maxX - minX + BASE_CELL_SIZE);
    const spanH = Math.max(WORLD_H, maxY - minY + BASE_CELL_SIZE);
    let cellSize = BASE_CELL_SIZE;
    let cols = Math.ceil(spanW / cellSize);
    let rows = Math.ceil(spanH / cellSize);
    if (cols * rows > MAX_GRID_CELLS) {
      const scale = Math.sqrt((cols * rows) / MAX_GRID_CELLS);
      cellSize = Math.ceil(cellSize * scale);
      cols = Math.max(1, Math.ceil(spanW / cellSize));
      rows = Math.max(1, Math.ceil(spanH / cellSize));
    }

    this.originX = minX;
    this.originY = minY;
    this.cellSize = cellSize;
    this.cols = cols;
    this.rows = rows;
    const total = cols * rows;
    if (total > this.cells.length) {
      for (let i = this.cells.length; i < total; i++) this.cells.push([]);
    }
    this.total = total;
    for (let i = 0; i < total; i++) this.cells[i].length = 0;

    if (this.stamps.length < layouts.length) {
      this.stamps = new Int32Array(Math.max(layouts.length, 64));
    }
    for (let i = 0; i < layouts.length; i++) {
      this.insertIndex(layouts[i], i, useTargets);
    }
  }

  insertIndex(L: NoteLayout, idx: number, useTargets = false): void {
    const inv = 1 / this.cellSize;
    const padX = CARD_HALF + Math.max(QUAD_PAD_L, QUAD_PAD_R);
    const padY = L.cardH * 0.5 + Math.max(QUAD_PAD_T, QUAD_PAD_B);
    const loX = useTargets ? L.pendingCx - padX : L.minX;
    const hiX = useTargets ? L.pendingCx + padX : L.maxX;
    const loY = useTargets ? L.pendingCy - padY : L.minY;
    const hiY = useTargets ? L.pendingCy + padY : L.maxY;
    const c0 = Math.max(0, Math.min(this.cols - 1, Math.floor((loX - this.originX) * inv)));
    const c1 = Math.max(0, Math.min(this.cols - 1, Math.floor((hiX - this.originX) * inv)));
    const r0 = Math.max(0, Math.min(this.rows - 1, Math.floor((loY - this.originY) * inv)));
    const r1 = Math.max(0, Math.min(this.rows - 1, Math.floor((hiY - this.originY) * inv)));
    for (let r = r0; r <= r1; r++) {
      const rowOff = r * this.cols;
      for (let c = c0; c <= c1; c++) {
        this.cells[rowOff + c].push(idx);
      }
    }
  }

  private nextStamp(): number {
    const st = ++this.stamp;
    if (st >= 0x7fffffff) {
      this.stamps.fill(0);
      this.stamp = 1;
    }
    return this.stamp;
  }

  // O(k) query for all note indices whose AABB intersects a radius around (wx, wy).
  queryRadius(
    layouts: NoteLayout[],
    wx: number,
    wy: number,
    radius: number,
    out: number[],
  ): void {
    out.length = 0;
    const n = layouts.length;
    if (n === 0) return;

    const minX = wx - radius;
    const maxX = wx + radius;
    const minY = wy - radius;
    const maxY = wy + radius;
    const inv = 1 / this.cellSize;
    const c0 = Math.max(0, Math.min(this.cols - 1, Math.floor((minX - this.originX) * inv)));
    const c1 = Math.max(0, Math.min(this.cols - 1, Math.floor((maxX - this.originX) * inv)));
    const r0 = Math.max(0, Math.min(this.rows - 1, Math.floor((minY - this.originY) * inv)));
    const r1 = Math.max(0, Math.min(this.rows - 1, Math.floor((maxY - this.originY) * inv)));

    const stampVal = this.nextStamp();
    const stamps = this.stamps;
    for (let r = r0; r <= r1; r++) {
      const rowOff = r * this.cols;
      for (let c = c0; c <= c1; c++) {
        const cell = this.cells[rowOff + c];
        for (let k = 0; k < cell.length; k++) {
          const idx = cell[k];
          if (stamps[idx] === stampVal) continue;
          stamps[idx] = stampVal;
          const L = layouts[idx];
          if (L.maxX >= minX && L.minX <= maxX && L.maxY >= minY && L.minY <= maxY) {
            out.push(idx);
          }
        }
      }
    }
  }

  // Collect visible note indices in strict ascending Z-order into `out`.
  queryVisible(
    layouts: NoteLayout[],
    minX: number,
    minY: number,
    maxX: number,
    maxY: number,
    out: number[],
  ): void {
    out.length = 0;
    const n = layouts.length;
    if (n === 0) return;

    const inv = 1 / this.cellSize;
    const c0 = Math.max(0, Math.min(this.cols - 1, Math.floor((minX - this.originX) * inv)));
    const c1 = Math.max(0, Math.min(this.cols - 1, Math.floor((maxX - this.originX) * inv)));
    const r0 = Math.max(0, Math.min(this.rows - 1, Math.floor((minY - this.originY) * inv)));
    const r1 = Math.max(0, Math.min(this.rows - 1, Math.floor((maxY - this.originY) * inv)));

    const coveredCells = (c1 - c0 + 1) * (r1 - r0 + 1);
    // When zoomed way out (>45% of grid visible), a linear scan preserves Z-order with zero sorting.
    if (coveredCells > this.total * 0.45) {
      for (let i = 0; i < n; i++) {
        const L = layouts[i];
        if (L.maxX >= minX && L.minX <= maxX && L.maxY >= minY && L.minY <= maxY) {
          out.push(i);
        }
      }
      return;
    }

    const stampVal = this.nextStamp();
    const stamps = this.stamps;

    for (let r = r0; r <= r1; r++) {
      const rowOff = r * this.cols;
      for (let c = c0; c <= c1; c++) {
        const cell = this.cells[rowOff + c];
        for (let k = 0; k < cell.length; k++) {
          const idx = cell[k];
          if (stamps[idx] === stampVal) continue;
          stamps[idx] = stampVal;
          const L = layouts[idx];
          if (L.maxX >= minX && L.minX <= maxX && L.maxY >= minY && L.minY <= maxY) {
            out.push(idx);
          }
        }
      }
    }
    // Restore strict oldest→newest painter's order.
    if (out.length > 1) out.sort((a, b) => a - b);
  }

  // O(1) topmost hit-test at world coordinates (wx, wy).
  // `topmostIdx` optionally promotes the currently focused Stack-Peek card to be tested first.
  hitTest(
    layouts: NoteLayout[],
    wx: number,
    wy: number,
    includeDeleteCorner = false,
    topmostIdx = -1,
  ): { layout: NoteLayout; overTime: boolean } | null {
    const testOne = (L: NoteLayout): { layout: NoteLayout; overTime: boolean } | null => {
      if (wx < L.minX || wx > L.maxX || wy < L.minY || wy > L.maxY) return null;
      const invS = 1 / (L.physScale || 1);
      const dx = (wx - L.cx) * invS;
      const dy = (wy - L.cy) * invS;
      const lx = dx * L.cosR + dy * L.sinR + CARD_HALF;
      const ly = -dx * L.sinR + dy * L.cosR + L.cardH * 0.5;

      const insideCard = lx >= 0 && lx <= CARD_W && ly >= 0 && ly <= L.cardH;
      const insideDelete =
        includeDeleteCorner &&
        lx >= CARD_W - 22 &&
        lx <= CARD_W + 16 &&
        ly >= -16 &&
        ly <= 22;

      if (insideCard || insideDelete) {
        const footerTop = L.cardH - PAD_BOTTOM - FOOTER_LINE_H - 4;
        const timeLeft = CARD_W - PAD_X - Math.max(L.timeW, 32) - 4;
        const overTime =
          insideCard &&
          ly >= footerTop &&
          ly <= L.cardH &&
          lx >= timeLeft &&
          lx <= CARD_W - PAD_X + 4;
        return { layout: L, overTime };
      }
      return null;
    };

    if (topmostIdx >= 0 && topmostIdx < layouts.length) {
      const topHit = testOne(layouts[topmostIdx]);
      if (topHit) return topHit;
    }

    const inv = 1 / this.cellSize;
    const c = Math.floor((wx - this.originX) * inv);
    const r = Math.floor((wy - this.originY) * inv);
    if (c < 0 || c >= this.cols || r < 0 || r >= this.rows) return null;

    const cell = this.cells[r * this.cols + c];
    // Iterate backwards so newest (highest Z-order) wins.
    for (let k = cell.length - 1; k >= 0; k--) {
      const idx = cell[k];
      if (idx === topmostIdx) continue;
      const hit = testOne(layouts[idx]);
      if (hit) return hit;
    }
    return null;
  }
}
