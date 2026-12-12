import {
  NOTE_COLORS,
  NOTE_COLOR_KEYS,
  NOTE_SIZE,
  WORLD_NOTE_SIZE,
  type NoteColor,
} from "@/app/services/wall";

// Single source of truth for sticky-note visual geometry, typography, shadows,
// tape, and entrance-spring physics.
// Consumed by:
//   - StickyNote.tsx  (DOM compose draft)
//   - noteLayout.ts   (placed-note text wrapping, card height, hit-testing)
//   - NotesCanvas.tsx (WebGL GLSL shaders & Canvas 2D fallback)

export const NOTE_BASE_SIZE = NOTE_SIZE; // 198px — compose draft reference size
export const NOTE_PLACED_SIZE = WORLD_NOTE_SIZE; // 176px — placed note world width

export const NOTE_RADIUS = 3; // card border-radius (px)
export const NOTE_TOP_HIGHLIGHT_ALPHA = 0.26; // inset 0 1px 0 rgba(255,255,255,alpha)

export const NOTE_PAD = {
  x: 16,
  top: 16,
  bottom: 14,
} as const;

export const NOTE_BODY = {
  fontSize: 23,
  lineHeight: 1.14,
  composeLineHeight: 1.12,
} as const;

export const NOTE_FOOTER = {
  padTop: 12,
  fontSize: 11,
  minFontSize: 9,
  lineHeight: 1.45, // matches Tailwind default leading-normal for 10px
  timeGap: 8,
  opacity: 0.62,
} as const;

export const NOTE_PLACED_SHADOW = {
  big: { offsetY: 12, blur: 26, alpha: 0.42 },
  small: { offsetY: 1, blur: 1, alpha: 0.18 },
} as const;

export const NOTE_COMPOSE_SHADOW = {
  small: { offsetY: 2, blur: 4, alpha: 0.2 },
  big: { offsetY: 22, blur: 48, alpha: 0.5 },
  insetEdgePx: 2,
} as const;

export const NOTE_TAPE = {
  radius: 2,
  topOffset: -10, // scaled by k
  placed: { w: 64, h: 20, alpha: 0.13 },
  compose: { w: 96, h: 28, alpha: 0.4 },
  restShadow: { offsetY: 1, blur: 2, alpha: 0.16 },
  dragShadow: { offsetY: 9, blur: 16, alpha: 0.38 },
} as const;

// Placed-note entrance stagger & underdamped spring physics.
export const NOTE_ENTRANCE = {
  staggerStep: 0.04,
  staggerTotal: 1.1,
  initialScale: 0.7,
  stiffness: 260,
  damping: 22,
  mass: 1,
  settleSec: 0.85,
} as const;

export interface NoteMetrics {
  width: number;
  half: number;
  k: number;
  padX: number;
  padTop: number;
  padBottom: number;
  contentW: number;
  bodyFontSize: number;
  bodyLineH: number;
  footerPadTop: number;
  footerFontSize: number;
  footerLineH: number;
  footerTimeGap: number;
  minCardH: number;
  tapeW: number;
  tapeH: number;
  tapeTop: number;
}

export function computeNoteMetrics(width: number): NoteMetrics {
  const k = width / NOTE_BASE_SIZE;
  const padX = NOTE_PAD.x * k;
  const padTop = NOTE_PAD.top * k;
  const padBottom = NOTE_PAD.bottom * k;
  const bodyFontSize = Math.round(NOTE_BODY.fontSize * k);
  const footerFontSize = Math.max(NOTE_FOOTER.minFontSize, Math.round(NOTE_FOOTER.fontSize * k));
  const minCardH = Math.round(
    (NOTE_PAD.top + NOTE_PAD.bottom + NOTE_FOOTER.padTop + NOTE_FOOTER.fontSize) * k +
      NOTE_BODY.fontSize * NOTE_BODY.lineHeight * k,
  );
  return {
    width,
    half: width / 2,
    k,
    padX,
    padTop,
    padBottom,
    contentW: width - padX * 2,
    bodyFontSize,
    bodyLineH: bodyFontSize * NOTE_BODY.lineHeight,
    footerPadTop: NOTE_FOOTER.padTop * k,
    footerFontSize,
    footerLineH: footerFontSize * NOTE_FOOTER.lineHeight,
    footerTimeGap: NOTE_FOOTER.timeGap * k,
    minCardH,
    tapeW: NOTE_TAPE.placed.w * k,
    tapeH: NOTE_TAPE.placed.h * k,
    tapeTop: NOTE_TAPE.topOffset * k,
  };
}

export const COMPOSE_METRICS = computeNoteMetrics(NOTE_BASE_SIZE);
export const PLACED_METRICS = computeNoteMetrics(NOTE_PLACED_SIZE);

// Derive WebGL shadow quad padding directly from NOTE_PLACED_SHADOW & NOTE_TAPE
// (~3σ spread) so widening shadow blur never clips at the quad boundary.
const BIG_SIGMA = NOTE_PLACED_SHADOW.big.blur / 2;
const SHADOW_SPREAD = Math.ceil(BIG_SIGMA * 3);
export const PLACED_QUAD_PAD = {
  left: SHADOW_SPREAD,
  right: SHADOW_SPREAD,
  top: Math.max(SHADOW_SPREAD - NOTE_PLACED_SHADOW.big.offsetY, Math.ceil(-PLACED_METRICS.tapeTop) + 8),
  bottom: SHADOW_SPREAD + NOTE_PLACED_SHADOW.big.offsetY,
} as const;

export function composeCardBoxShadow(edgeColor: string): string {
  const { small, big, insetEdgePx } = NOTE_COMPOSE_SHADOW;
  return `0 ${small.offsetY}px ${small.blur}px rgba(0,0,0,${small.alpha}), 0 ${big.offsetY}px ${big.blur}px rgba(0,0,0,${big.alpha}), 0 0 0 ${insetEdgePx}px ${edgeColor} inset`;
}

export function tapeBoxShadow(dragging: boolean): string {
  const s = dragging ? NOTE_TAPE.dragShadow : NOTE_TAPE.restShadow;
  return `0 ${s.offsetY}px ${s.blur}px rgba(0,0,0,${s.alpha})`;
}

function hexToRgb01(hex: string): readonly [number, number, number] {
  const n = parseInt(hex.slice(1), 16);
  return [((n >> 16) & 255) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255];
}

export const NOTE_COLOR_RGB = Object.fromEntries(
  NOTE_COLOR_KEYS.map((key) => [key, hexToRgb01(NOTE_COLORS[key].bg)]),
) as Record<NoteColor, readonly [number, number, number]>;
