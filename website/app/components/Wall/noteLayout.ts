import {
  NOTE_COLORS,
  NOTE_SIZE,
  WORLD_H,
  WORLD_NOTE_SIZE,
  WORLD_W,
  type NoteColor,
  type WallNote,
} from "@/app/services/wall";
import { relativeTime } from "./noteFormat";

// All card dimensions derived from the exact formulas in StickyNote.tsx so the
// GPU-rendered placed notes match the original DOM layout pixel for pixel.
export const CARD_W = WORLD_NOTE_SIZE; // 176
export const CARD_HALF = CARD_W / 2; // 88
export const CARD_K = CARD_W / NOTE_SIZE; // 176 / 198 = 0.888888...
export const PAD_X = 16 * CARD_K;
export const PAD_TOP = 16 * CARD_K;
export const PAD_BOTTOM = 14 * CARD_K;
export const CONTENT_W = CARD_W - PAD_X * 2;
export const BODY_FONT_SIZE = Math.round(23 * CARD_K); // 20
export const BODY_LINE_H = BODY_FONT_SIZE * 1.14; // 22.8
export const FOOTER_PAD_TOP = 12 * CARD_K;
export const FOOTER_FONT_SIZE = Math.max(9, Math.round(11 * CARD_K)); // 10
export const FOOTER_LINE_H = FOOTER_FONT_SIZE * 1.45; // 14.5 (matches default leading-normal)
export const FOOTER_TIME_GAP = 8 * CARD_K;
export const MIN_CARD_H = Math.round((16 + 14 + 12 + 11) * CARD_K + 23 * 1.14 * CARD_K); // 70

export const TAPE_W = 64 * CARD_K;
export const TAPE_H = 20 * CARD_K;
export const TAPE_TOP = -10 * CARD_K;

// Extra world-px quad padding around the card box to encompass box-shadow + tape.
// Card shadow is `0 12px 26px rgba(0,0,0,0.42)` (sigma=13, 3σ≈39px).
export const QUAD_PAD_L = 38;
export const QUAD_PAD_R = 38;
export const QUAD_PAD_T = 30;
export const QUAD_PAD_B = 50;

export const NOTE_COLOR_RGB: Record<NoteColor, readonly [number, number, number]> = {
  amber: hexToRgb01(NOTE_COLORS.amber.bg),
  rose: hexToRgb01(NOTE_COLORS.rose.bg),
  sky: hexToRgb01(NOTE_COLORS.sky.bg),
  mint: hexToRgb01(NOTE_COLORS.mint.bg),
  lilac: hexToRgb01(NOTE_COLORS.lilac.bg),
  blush: hexToRgb01(NOTE_COLORS.blush.bg),
};

function hexToRgb01(hex: string): readonly [number, number, number] {
  const n = parseInt(hex.slice(1), 16);
  return [((n >> 16) & 255) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255];
}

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
  const hw = CARD_HALF + Math.max(QUAD_PAD_L, QUAD_PAD_R);
  const hh = L.cardH * 0.5 + Math.max(QUAD_PAD_T, QUAD_PAD_B);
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
  };
  updateLayoutBounds(L);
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
  const heightChanged = exactH !== L.cardH;
  L.lines = lines;
  L.timeText = timeText;
  L.timeW = timeW;
  L.nameTrunc = nameTrunc;
  L.cardH = exactH;
  L.contentH = Math.max(1, exactH - PAD_TOP - PAD_BOTTOM);
  L.measured = true;
  if (heightChanged) updateLayoutBounds(L);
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
  ctx.globalAlpha = 0.62;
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

// --- Uniform Grid Spatial Index ---------------------------------------------
// O(1) hit-testing and fast viewport culling for thousands of notes.
const CELL_SIZE = 360;
const GRID_COLS = Math.ceil(WORLD_W / CELL_SIZE); // 20
const GRID_ROWS = Math.ceil(WORLD_H / CELL_SIZE); // 13
const GRID_TOTAL = GRID_COLS * GRID_ROWS; // 260

export class SpatialGrid {
  private cells: number[][] = Array.from({ length: GRID_TOTAL }, () => []);
  private stamps = new Int32Array(0);
  private stamp = 0;

  rebuild(layouts: NoteLayout[]): void {
    for (let i = 0; i < GRID_TOTAL; i++) this.cells[i].length = 0;
    if (this.stamps.length < layouts.length) {
      this.stamps = new Int32Array(Math.max(layouts.length, 64));
    }
    for (let i = 0; i < layouts.length; i++) {
      this.insertIndex(layouts[i], i);
    }
  }

  insertIndex(L: NoteLayout, idx: number): void {
    const c0 = Math.max(0, Math.min(GRID_COLS - 1, Math.floor(L.minX / CELL_SIZE)));
    const c1 = Math.max(0, Math.min(GRID_COLS - 1, Math.floor(L.maxX / CELL_SIZE)));
    const r0 = Math.max(0, Math.min(GRID_ROWS - 1, Math.floor(L.minY / CELL_SIZE)));
    const r1 = Math.max(0, Math.min(GRID_ROWS - 1, Math.floor(L.maxY / CELL_SIZE)));
    for (let r = r0; r <= r1; r++) {
      const rowOff = r * GRID_COLS;
      for (let c = c0; c <= c1; c++) {
        this.cells[rowOff + c].push(idx);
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

    const c0 = Math.max(0, Math.min(GRID_COLS - 1, Math.floor(minX / CELL_SIZE)));
    const c1 = Math.max(0, Math.min(GRID_COLS - 1, Math.floor(maxX / CELL_SIZE)));
    const r0 = Math.max(0, Math.min(GRID_ROWS - 1, Math.floor(minY / CELL_SIZE)));
    const r1 = Math.max(0, Math.min(GRID_ROWS - 1, Math.floor(maxY / CELL_SIZE)));

    const coveredCells = (c1 - c0 + 1) * (r1 - r0 + 1);
    // When zoomed way out (>45% of grid visible), a linear scan preserves Z-order with zero sorting.
    if (coveredCells > GRID_TOTAL * 0.45) {
      for (let i = 0; i < n; i++) {
        const L = layouts[i];
        if (L.maxX >= minX && L.minX <= maxX && L.maxY >= minY && L.minY <= maxY) {
          out.push(i);
        }
      }
      return;
    }

    const st = ++this.stamp;
    if (st >= 0x7fffffff) {
      this.stamps.fill(0);
      this.stamp = 1;
    }
    const stampVal = this.stamp;
    const stamps = this.stamps;

    for (let r = r0; r <= r1; r++) {
      const rowOff = r * GRID_COLS;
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
  // Returns the topmost NoteLayout and whether the pointer is over its footer timestamp.
  hitTest(
    layouts: NoteLayout[],
    wx: number,
    wy: number,
    includeDeleteCorner = false,
  ): { layout: NoteLayout; overTime: boolean } | null {
    const c = Math.floor(wx / CELL_SIZE);
    const r = Math.floor(wy / CELL_SIZE);
    if (c < 0 || c >= GRID_COLS || r < 0 || r >= GRID_ROWS) return null;

    const cell = this.cells[r * GRID_COLS + c];
    // Iterate backwards so newest (highest Z-order) wins.
    for (let k = cell.length - 1; k >= 0; k--) {
      const L = layouts[cell[k]];
      if (wx < L.minX || wx > L.maxX || wy < L.minY || wy > L.maxY) continue;
      // Inverse rotate pointer into card-local coords centered at (cx, cy).
      const dx = wx - L.cx;
      const dy = wy - L.cy;
      const lx = dx * L.cosR + dy * L.sinR + CARD_HALF;
      const ly = -dx * L.sinR + dy * L.cosR + L.cardH * 0.5;

      const insideCard = lx >= 0 && lx <= CARD_W && ly >= 0 && ly <= L.cardH;
      // Slightly generous top-right corner hit zone when the delete button is visible
      // (button sits at -right-2.5 -top-2.5, protruding 10px outside the card).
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
    }
    return null;
  }
}
