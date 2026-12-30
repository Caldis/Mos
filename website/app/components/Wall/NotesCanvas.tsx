"use client";

import { useEffect, useRef } from "react";
import { NOTE_COLORS, type WallNote } from "@/app/services/wall";
import type { UseViewport, WorldRect } from "@/app/wall/useViewport";
import { getDtf } from "./noteFormat";
import {
  NOTE_ENTRANCE,
  NOTE_PLACED_SHADOW,
  NOTE_RADIUS,
  NOTE_TAPE,
  NOTE_TOP_HIGHLIGHT_ALPHA,
} from "./noteSpec";
import {
  BODY_FONT_SIZE,
  CARD_HALF,
  CARD_W,
  NOTE_COLOR_RGB,
  PAD_TOP,
  PAD_X,
  QUAD_PAD_B,
  QUAD_PAD_L,
  QUAD_PAD_R,
  QUAD_PAD_T,
  SpatialGrid,
  TAPE_H,
  TAPE_TOP,
  TAPE_W,
  TEXT_BLEED_X,
  TEXT_BLEED_Y,
  createNoteLayout,
  measureNoteLayout,
  rasterizeNoteText,
  resolveFontStacks,
  syncLayoutAABB,
  type FontStacks,
  type NoteLayout,
} from "./noteLayout";
import {
  computeModeLayout,
  isStructuredMode,
  type LayoutZone,
  type TimelineTick,
  type WallMode,
} from "./wallModes";
import { DEFAULT_WALL_CONFIG, type WallConfig } from "./wallConfig";
import { wallAudio } from "./wallAudio";

export interface HoveredDeletable {
  note: WallNote;
  left: number;
  top: number;
  cardH: number;
  rot: number;
  scale?: number;
}

export interface ModeLayoutEvent {
  mode: WallMode;
  contentBounds: WorldRect;
  worldRect: WorldRect;
  zones: LayoutZone[];
  timelineTicks: TimelineTick[];
  reason: "mode" | "data" | "resize" | "config";
}

export interface PendingLaunch {
  id: string;
  wx: number;
  wy: number;
  rotRad: number;
  startScale: number;
}

export interface NoteLaunchedEvent {
  id: string;
  fromX: number;
  fromY: number;
  toX: number;
  toY: number;
  mode: WallMode;
}

interface NotesCanvasProps {
  vp: UseViewport;
  notes: WallNote[];
  mode: WallMode;
  config?: WallConfig;
  datasetKey: string;
  language: string;
  anonymousLabel: string;
  reduceMotion: boolean;
  canDeleteAny: boolean; // admin mode
  onHoverDeletable: (target: HoveredDeletable | null) => void;
  /** True while the pointer is directly over the floating delete button so hover doesn't clear. */
  deleteButtonHoveredRef: React.MutableRefObject<boolean>;
  /** Floating world-space delete overlay synced imperatively at 60/120fps in renderFrame. */
  deleteOverlayRef?: React.RefObject<HTMLDivElement | null>;
  /** Optional launch origin for a just-posted note so it lifts off seamlessly from the compose card. */
  pendingLaunchRef?: React.MutableRefObject<PendingLaunch | null>;
  /** Fired whenever the active mode computes/updates its world bounds & decorative zones. */
  onLayoutComputed?: (event: ModeLayoutEvent) => void;
  /** Fired when a freshly posted note begins flying from its compose spot to its final layout slot. */
  onNoteLaunched?: (event: NoteLaunchedEvent) => void;
  /** Fired when an empty-desk click unleashes a physics shockwave (screen coordinates). */
  onShockwave?: (clientX: number, clientY: number) => void;
}

// --- Spring entrance math (exact analytical solution derived from NOTE_ENTRANCE) ---
const STAGGER_STEP = NOTE_ENTRANCE.staggerStep;
const STAGGER_TOTAL = NOTE_ENTRANCE.staggerTotal;
const ENTRANCE_INIT_SCALE = NOTE_ENTRANCE.initialScale;
const ENTRANCE_SCALE_SPAN = 1 - ENTRANCE_INIT_SCALE;
const SPRING_GAMMA = NOTE_ENTRANCE.damping / (2 * NOTE_ENTRANCE.mass);
const SPRING_DISCR = NOTE_ENTRANCE.stiffness / NOTE_ENTRANCE.mass - SPRING_GAMMA * SPRING_GAMMA;
const SPRING_WD = SPRING_DISCR > 0 ? Math.sqrt(SPRING_DISCR) : 0;
const SPRING_RATIO = SPRING_WD > 0 ? SPRING_GAMMA / SPRING_WD : 0;
const SPRING_SETTLE_S = NOTE_ENTRANCE.settleSec;

function evalSpring(t: number): number {
  if (t <= 0) return 0;
  if (t >= SPRING_SETTLE_S) return 1;
  const decay = Math.exp(-SPRING_GAMMA * t);
  if (SPRING_WD > 0) {
    const wdt = SPRING_WD * t;
    return 1 - decay * (Math.cos(wdt) + SPRING_RATIO * Math.sin(wdt));
  }
  return 1 - decay * (1 + SPRING_GAMMA * t);
}

// --- Multi-tier Shelf-Packed Texture Atlas ----------------------------------
const ATLAS_SIZE = 2048;
const ATLAS_MARGIN = 2;

interface AtlasEntry {
  page: AtlasPage;
  u0: number;
  v0: number;
  u1: number;
  v1: number;
  logicalW: number;
  logicalH: number;
  version: number;
}

interface AtlasPage {
  id: number;
  tier: number;
  texture: WebGLTexture | null;
  canvas2d: HTMLCanvasElement | null;
  ctx2d: CanvasRenderingContext2D | null;
  shelfX: number;
  shelfY: number;
  shelfH: number;
  lastUsedFrame: number;
  dirtyMip: boolean;
  dirtyMipCount: number;
  version: number;
  entries: Map<string, AtlasEntry>;
}

interface TierSpec {
  density: number;
  maxPages: number;
  mipmap: boolean;
}

const DESKTOP_TIERS: readonly TierSpec[] = [
  { density: 0.85, maxPages: 18, mipmap: true }, // LOD 0: overview & huge walls (~620 notes/page → 11k+ notes)
  { density: 1.75, maxPages: 8, mipmap: false }, // LOD 1: crisp reading @ 2x DPR (~160 notes/page → 1.2k+ notes)
  { density: 3.5, maxPages: 4, mipmap: false },  // LOD 2: deep zoom-in crisp text (~40 notes/page)
];

const MOBILE_TIERS: readonly TierSpec[] = [
  { density: 0.85, maxPages: 6, mipmap: true },
  { density: 1.5, maxPages: 3, mipmap: false },
  { density: 3.0, maxPages: 2, mipmap: false },
];

class AtlasManager {
  private pages: AtlasPage[][] = [[], [], []];
  private tiers: readonly TierSpec[];
  private nextPageId = 1;
  private isWebGL2: boolean;
  private anisoExt: EXT_texture_filter_anisotropic | null = null;
  private maxAniso = 1;
  private scratchCanvas: HTMLCanvasElement;
  private scratchCtx: CanvasRenderingContext2D;
  private saturatedFrame: [number, number, number] = [-1, -1, -1];

  constructor(private gl: WebGLRenderingContext | null, coarse: boolean) {
    this.tiers = coarse ? MOBILE_TIERS : DESKTOP_TIERS;
    this.isWebGL2 = typeof WebGL2RenderingContext !== "undefined" && gl instanceof WebGL2RenderingContext;
    if (gl) {
      this.anisoExt =
        gl.getExtension("EXT_texture_filter_anisotropic") ||
        gl.getExtension("MOZ_EXT_texture_filter_anisotropic") ||
        gl.getExtension("WEBKIT_EXT_texture_filter_anisotropic");
      if (this.anisoExt) {
        this.maxAniso = Math.min(4, gl.getParameter(this.anisoExt.MAX_TEXTURE_MAX_ANISOTROPY_EXT) || 1);
      }
    }
    this.scratchCanvas = document.createElement("canvas");
    this.scratchCanvas.width = 512;
    this.scratchCanvas.height = 512;
    const ctx = this.scratchCanvas.getContext("2d", { willReadFrequently: !this.isWebGL2 });
    if (!ctx) throw new Error("2d context unavailable for text atlas");
    this.scratchCtx = ctx;
  }

  getMeasureCtx(): CanvasRenderingContext2D {
    return this.scratchCtx;
  }

  private createPage(tier: number): AtlasPage {
    const spec = this.tiers[tier];
    let texture: WebGLTexture | null = null;
    let canvas2d: HTMLCanvasElement | null = null;
    let ctx2d: CanvasRenderingContext2D | null = null;

    if (this.gl) {
      const gl = this.gl;
      texture = gl.createTexture();
      gl.bindTexture(gl.TEXTURE_2D, texture);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
      gl.texParameteri(
        gl.TEXTURE_2D,
        gl.TEXTURE_MIN_FILTER,
        spec.mipmap ? gl.LINEAR_MIPMAP_LINEAR : gl.LINEAR,
      );
      if (spec.mipmap && this.anisoExt && this.maxAniso > 1) {
        gl.texParameterf(gl.TEXTURE_2D, this.anisoExt.TEXTURE_MAX_ANISOTROPY_EXT, this.maxAniso);
      }
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, ATLAS_SIZE, ATLAS_SIZE, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
    } else {
      canvas2d = document.createElement("canvas");
      canvas2d.width = ATLAS_SIZE;
      canvas2d.height = ATLAS_SIZE;
      ctx2d = canvas2d.getContext("2d");
    }

    const page: AtlasPage = {
      id: this.nextPageId++,
      tier,
      texture,
      canvas2d,
      ctx2d,
      shelfX: ATLAS_MARGIN,
      shelfY: ATLAS_MARGIN,
      shelfH: 0,
      lastUsedFrame: 0,
      dirtyMip: false,
      dirtyMipCount: 0,
      version: 1,
      entries: new Map(),
    };
    this.pages[tier].push(page);
    return page;
  }

  private resetPage(page: AtlasPage): void {
    page.entries.clear();
    page.shelfX = ATLAS_MARGIN;
    page.shelfY = ATLAS_MARGIN;
    page.shelfH = 0;
    page.version++;
    if (this.gl && page.texture) {
      const gl = this.gl;
      gl.bindTexture(gl.TEXTURE_2D, page.texture);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, ATLAS_SIZE, ATLAS_SIZE, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
      page.dirtyMip = this.tiers[page.tier].mipmap;
      page.dirtyMipCount = page.dirtyMip ? 64 : 0;
    } else if (page.ctx2d) {
      page.ctx2d.clearRect(0, 0, ATLAS_SIZE, ATLAS_SIZE);
    }
  }

  getEntry(L: NoteLayout, tier: number, frameId: number): AtlasEntry | null {
    const e = L.atlasSlots[tier] as AtlasEntry | null;
    if (e && e.version === e.page.version) {
      e.page.lastUsedFrame = frameId;
      return e;
    }
    return null;
  }

  getAnyEntry(L: NoteLayout, preferredTier: number, frameId: number): AtlasEntry | null {
    const exact = this.getEntry(L, preferredTier, frameId);
    if (exact) return exact;
    for (let t = this.tiers.length - 1; t >= 0; t--) {
      if (t === preferredTier) continue;
      const e = this.getEntry(L, t, frameId);
      if (e) return e;
    }
    return null;
  }

  isSaturated(tier: number, frameId: number): boolean {
    return this.saturatedFrame[tier] === frameId;
  }

  // Reserve a page BEFORE rasterizing text so a saturated tier never wastes 2D canvas work.
  private reservePage(tier: number, estW: number, estH: number, frameId: number): AtlasPage | null {
    if (this.saturatedFrame[tier] === frameId) return null;
    const spec = this.tiers[tier];
    const tierPages = this.pages[tier];
    for (let i = tierPages.length - 1; i >= 0; i--) {
      const p = tierPages[i];
      if (this.fitsInPage(p, estW, estH)) return p;
    }
    if (tierPages.length < spec.maxPages) {
      return this.createPage(tier);
    }
    let oldest: AtlasPage | null = null;
    for (let i = 0; i < tierPages.length; i++) {
      const p = tierPages[i];
      if (p.lastUsedFrame === frameId) continue;
      if (!oldest || p.lastUsedFrame < oldest.lastUsedFrame) oldest = p;
    }
    if (!oldest) {
      this.saturatedFrame[tier] = frameId;
      return null;
    }
    this.resetPage(oldest);
    return oldest;
  }

  bake(L: NoteLayout, tier: number, fonts: FontStacks, frameId: number): AtlasEntry | null {
    const spec = this.tiers[tier];
    const estW = Math.ceil((CARD_W - PAD_X * 2 + TEXT_BLEED_X * 2) * spec.density);
    const estH = Math.ceil((L.contentH + TEXT_BLEED_Y * 2) * spec.density);
    if (estW + ATLAS_MARGIN * 2 > ATLAS_SIZE || estH + ATLAS_MARGIN * 2 > ATLAS_SIZE) return null;

    const target = this.reservePage(tier, estW, estH, frameId);
    if (!target) return null;

    const { pw, ph } = rasterizeNoteText(L, this.scratchCtx, fonts, spec.density);
    if (pw + ATLAS_MARGIN * 2 > ATLAS_SIZE || ph + ATLAS_MARGIN * 2 > ATLAS_SIZE) return null;
    if (!this.fitsInPage(target, pw, ph)) {
      const retry = this.reservePage(tier, pw, ph, frameId);
      if (!retry) return null;
      return this.uploadToPage(L, tier, spec, retry, pw, ph, frameId);
    }
    return this.uploadToPage(L, tier, spec, target, pw, ph, frameId);
  }

  private uploadToPage(
    L: NoteLayout,
    tier: number,
    spec: TierSpec,
    target: AtlasPage,
    pw: number,
    ph: number,
    frameId: number,
  ): AtlasEntry {
    if (target.shelfX + pw + ATLAS_MARGIN > ATLAS_SIZE) {
      target.shelfX = ATLAS_MARGIN;
      target.shelfY += target.shelfH + ATLAS_MARGIN;
      target.shelfH = 0;
    }
    const px = target.shelfX;
    const py = target.shelfY;
    target.shelfX += pw + ATLAS_MARGIN;
    if (ph > target.shelfH) target.shelfH = ph;
    target.lastUsedFrame = frameId;

    if (this.gl && target.texture) {
      const gl = this.gl;
      gl.bindTexture(gl.TEXTURE_2D, target.texture);
      gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, 1);
      gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, 0);
      if (this.isWebGL2) {
        (gl as WebGL2RenderingContext).texSubImage2D(
          gl.TEXTURE_2D,
          0,
          px,
          py,
          pw,
          ph,
          gl.RGBA,
          gl.UNSIGNED_BYTE,
          this.scratchCanvas,
        );
      } else {
        const img = this.scratchCtx.getImageData(0, 0, pw, ph);
        gl.texSubImage2D(gl.TEXTURE_2D, 0, px, py, gl.RGBA, gl.UNSIGNED_BYTE, img);
      }
      if (spec.mipmap) {
        target.dirtyMip = true;
        target.dirtyMipCount++;
      }
    } else if (target.ctx2d) {
      target.ctx2d.drawImage(this.scratchCanvas, 0, 0, pw, ph, px, py, pw, ph);
    }

    const entry: AtlasEntry = {
      page: target,
      u0: px / ATLAS_SIZE,
      v0: py / ATLAS_SIZE,
      u1: (px + pw) / ATLAS_SIZE,
      v1: (py + ph) / ATLAS_SIZE,
      logicalW: pw / spec.density,
      logicalH: ph / spec.density,
      version: target.version,
    };
    target.entries.set(L.note.id, entry);
    L.atlasSlots[tier] = entry;
    return entry;
  }

  private fitsInPage(p: AtlasPage, pw: number, ph: number): boolean {
    if (p.shelfX + pw + ATLAS_MARGIN <= ATLAS_SIZE && p.shelfY + Math.max(p.shelfH, ph) + ATLAS_MARGIN <= ATLAS_SIZE) {
      return true;
    }
    return p.shelfY + p.shelfH + ATLAS_MARGIN + ph + ATLAS_MARGIN <= ATLAS_SIZE;
  }

  // Batch mipmap generation: while progressive baking is still streaming notes into a
  // page, only regenerate mipmaps every 64 notes (or immediately once baking settles),
  // switching filter to LINEAR in between so WebGL never samples an incomplete mip chain.
  flushMipmaps(forceAll: boolean): void {
    const gl = this.gl;
    if (!gl) return;
    const lod0 = this.pages[0];
    for (let i = 0; i < lod0.length; i++) {
      const p = lod0[i];
      if (!p.dirtyMip || !p.texture) continue;
      gl.bindTexture(gl.TEXTURE_2D, p.texture);
      if (forceAll || p.dirtyMipCount >= 64) {
        gl.generateMipmap(gl.TEXTURE_2D);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
        p.dirtyMip = false;
        p.dirtyMipCount = 0;
      } else {
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
      }
    }
  }

  clearAll(): void {
    for (let t = 0; t < this.pages.length; t++) {
      for (let i = 0; i < this.pages[t].length; i++) {
        this.resetPage(this.pages[t][i]);
      }
    }
    this.saturatedFrame = [-1, -1, -1];
  }

  // After WebGL context restore, old WebGLTexture handles are invalid — discard all
  // pages so fresh textures are created on demand.
  resetForContextRestore(): void {
    for (let t = 0; t < this.pages.length; t++) {
      for (let i = 0; i < this.pages[t].length; i++) {
        this.pages[t][i].version++;
      }
    }
    this.pages = [[], [], []];
    this.saturatedFrame = [-1, -1, -1];
  }

  dispose(): void {
    const gl = this.gl;
    if (gl) {
      for (let t = 0; t < this.pages.length; t++) {
        for (let i = 0; i < this.pages[t].length; i++) {
          const tex = this.pages[t][i].texture;
          if (tex) gl.deleteTexture(tex);
        }
      }
    }
    this.pages = [[], [], []];
  }
}

// --- WebGL Instanced Card Shaders -------------------------------------------
// Renders card drop-shadows (analytic Evan Wallace Gaussian), rounded paper body,
// 1px top inset highlight, premultiplied multi-atlas text, and translucent tape
// in a single instanced draw call while preserving strict oldest→newest Z-order.

const NOTE_VERT = `
precision highp float;

attribute vec2 a_quad;       // [0..1] x [0..1]
attribute vec4 a_rect;       // (cx, cy, cardW, cardH)
attribute vec4 a_xform;      // (rotRad, animScale, animAlpha, texSlot)
attribute vec3 a_bg;         // paper RGB [0..1]
attribute vec4 a_uv;         // atlas (u0, v0, u1, v1)
attribute vec3 a_textSize;   // rasterized logical (w, h) + own-note flag (0/1)

uniform vec2 u_resolution;   // viewport CSS px
uniform vec2 u_vpTrans;      // (tx, ty)
uniform float u_vpScale;     // scale
uniform float u_dpr;

varying vec2 v_local;        // card-local world px, top-left = (0,0)
varying vec2 v_worldPos;     // fragment world position (for cursor specular sheen)
varying vec2 v_cardSize;     // (cardW, cardH)
varying vec3 v_bg;
varying vec4 v_uv;
varying vec2 v_textSize;
varying float v_alpha;
varying float v_texSlot;
varying float v_aa;
varying float v_lift;        // 0..1 elevation factor when physics-focused above scale 1.0
varying float v_isMine;      // 1.0 when note.mine === true

const float PAD_L = ${QUAD_PAD_L.toFixed(1)};
const float PAD_R = ${QUAD_PAD_R.toFixed(1)};
const float PAD_T = ${QUAD_PAD_T.toFixed(1)};
const float PAD_B = ${QUAD_PAD_B.toFixed(1)};

void main() {
  vec2 cardSize = a_rect.zw;
  vec2 qMin = vec2(-PAD_L, -PAD_T);
  vec2 qMax = vec2(cardSize.x + PAD_R, cardSize.y + PAD_B);
  vec2 cardLocal = mix(qMin, qMax, a_quad);

  vec2 center = cardSize * 0.5;
  vec2 rel = (cardLocal - center) * a_xform.y;
  float c = cos(a_xform.x);
  float s = sin(a_xform.x);
  vec2 worldPos = a_rect.xy + vec2(rel.x * c - rel.y * s, rel.x * s + rel.y * c);

  vec2 screenPos = worldPos * u_vpScale + u_vpTrans;
  vec2 clip = (screenPos / u_resolution) * 2.0 - 1.0;
  gl_Position = vec4(clip.x, -clip.y, 0.0, 1.0);

  v_local = cardLocal;
  v_worldPos = worldPos;
  v_cardSize = cardSize;
  v_bg = a_bg;
  v_uv = a_uv;
  v_textSize = a_textSize.xy;
  v_alpha = a_xform.z;
  v_texSlot = a_xform.w;
  v_aa = 1.0 / max(0.001, u_vpScale * a_xform.y * u_dpr);
  v_lift = clamp((a_xform.y - 1.0) * 7.5, 0.0, 1.0);
  v_isMine = a_textSize.z;
}
`;

const NOTE_FRAG = `
precision highp float;

uniform sampler2D u_tex0;
uniform sampler2D u_tex1;
uniform sampler2D u_tex2;
uniform sampler2D u_tex3;
uniform sampler2D u_tex4;
uniform sampler2D u_tex5;
uniform sampler2D u_tex6;
uniform sampler2D u_tex7;
uniform vec3 u_pointer;      // (worldX, worldY, specularStrength)

varying vec2 v_local;
varying vec2 v_worldPos;
varying vec2 v_cardSize;
varying vec3 v_bg;
varying vec4 v_uv;
varying vec2 v_textSize;
varying float v_alpha;
varying float v_texSlot;
varying float v_aa;
varying float v_lift;
varying float v_isMine;

const float PAD_X = ${PAD_X.toFixed(4)};
const float PAD_TOP = ${PAD_TOP.toFixed(4)};
const float BLEED_X = ${TEXT_BLEED_X.toFixed(4)};
const float BLEED_Y = ${TEXT_BLEED_Y.toFixed(4)};
const float CARD_RADIUS = ${NOTE_RADIUS.toFixed(4)};
const float TOP_HI_ALPHA = ${NOTE_TOP_HIGHLIGHT_ALPHA.toFixed(4)};
const float SH_BIG_Y = ${NOTE_PLACED_SHADOW.big.offsetY.toFixed(4)};
const float SH_BIG_SIGMA = ${(NOTE_PLACED_SHADOW.big.blur / 2).toFixed(4)};
const float SH_BIG_ALPHA = ${NOTE_PLACED_SHADOW.big.alpha.toFixed(4)};
const float SH_SM_Y = ${NOTE_PLACED_SHADOW.small.offsetY.toFixed(4)};
const float SH_SM_SIGMA = ${Math.max(0.7, NOTE_PLACED_SHADOW.small.blur / 2).toFixed(4)};
const float SH_SM_ALPHA = ${NOTE_PLACED_SHADOW.small.alpha.toFixed(4)};
const float TAPE_W = ${TAPE_W.toFixed(4)};
const float TAPE_H = ${TAPE_H.toFixed(4)};
const float TAPE_TOP = ${TAPE_TOP.toFixed(4)};
const float TAPE_RADIUS = ${NOTE_TAPE.radius.toFixed(4)};
const float TAPE_ALPHA = ${NOTE_TAPE.placed.alpha.toFixed(4)};
const float TAPE_SH_Y = ${NOTE_TAPE.restShadow.offsetY.toFixed(4)};
const float TAPE_SH_SIGMA = ${(NOTE_TAPE.restShadow.blur / 2).toFixed(4)};
const float TAPE_SH_ALPHA = ${NOTE_TAPE.restShadow.alpha.toFixed(4)};

// Fast erf approximation (Abramowitz & Stegun / Evan Wallace, error < 5e-4)
vec4 erf4(vec4 x) {
  vec4 s = sign(x);
  vec4 a = abs(x);
  x = 1.0 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
  x *= x;
  return s - s / (x * x);
}

// Analytic Gaussian shadow for an axis-aligned rectangle [lo, hi]
float rectShadow(vec2 lo, vec2 hi, vec2 p, float sigma) {
  vec4 q = vec4(p - hi, p - lo);
  vec4 i = 0.5 + 0.5 * erf4(q * (0.70710678118 / sigma));
  return (i.z - i.x) * (i.w - i.y);
}

float sdRoundBox(vec2 p, vec2 c, vec2 b, float r) {
  vec2 d = abs(p - c) - b + vec2(r);
  return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
}

vec4 sampleAtlas(float slot, vec2 uv) {
  if (slot < 0.5) return texture2D(u_tex0, uv);
  if (slot < 1.5) return texture2D(u_tex1, uv);
  if (slot < 2.5) return texture2D(u_tex2, uv);
  if (slot < 3.5) return texture2D(u_tex3, uv);
  if (slot < 4.5) return texture2D(u_tex4, uv);
  if (slot < 5.5) return texture2D(u_tex5, uv);
  if (slot < 6.5) return texture2D(u_tex6, uv);
  return texture2D(u_tex7, uv);
}

// Premultiplied source-over composite
vec4 over(vec4 src, vec4 dst) {
  return src + dst * (1.0 - src.a);
}

void main() {
  vec2 p = v_local;
  vec2 sz = v_cardSize;

  // 1. Card drop shadows (parameters compiled from noteSpec.ts + dynamic focus lift)
  float shBigY = SH_BIG_Y + v_lift * 8.0;
  float shBigA = SH_BIG_ALPHA + v_lift * 0.24;
  float shBig = rectShadow(vec2(0.0, shBigY), vec2(sz.x, sz.y + shBigY), p, SH_BIG_SIGMA + v_lift * 3.0) * shBigA;
  float shSm  = rectShadow(vec2(0.0, SH_SM_Y), vec2(sz.x, sz.y + SH_SM_Y), p, max(SH_SM_SIGMA, v_aa)) * SH_SM_ALPHA;
  float shA = shBig + shSm * (1.0 - shBig);
  vec4 outCol = vec4(0.0, 0.0, 0.0, shA);

  // 2. Rounded paper body + own-note champagne halo & inner rim + cursor specular + text atlas
  vec2 halfSz = sz * 0.5;
  float cardSd = sdRoundBox(p, halfSz, halfSz, CARD_RADIUS);
  if (v_isMine > 0.5 && cardSd > -1.0) {
    float halo = exp(-max(0.0, cardSd) * 0.24) * 0.36;
    vec3 haloCol = vec3(1.0, 0.86, 0.52);
    outCol = over(vec4(haloCol * halo, halo), outCol);
  }
  float cardA = clamp(0.5 - cardSd / v_aa, 0.0, 1.0);
  if (cardA > 0.001) {
    vec3 rgb = v_bg;
    float topHi = clamp((1.0 - p.y) / max(0.8, v_aa) + 0.5, 0.0, 1.0) * step(0.0, p.y);
    rgb = mix(rgb, vec3(1.0), (TOP_HI_ALPHA + v_lift * 0.18) * topHi);

    if (v_isMine > 0.5) {
      float rim = smoothstep(-2.4, -0.35, cardSd);
      rgb = mix(rgb, vec3(1.0, 0.94, 0.72), rim * 0.58);
    }

    if (u_pointer.z > 0.001) {
      vec2 pd = v_worldPos - u_pointer.xy;
      float sheen = exp(-dot(pd, pd) / 36000.0) * u_pointer.z;
      rgb = mix(rgb, vec3(1.0), sheen);
    }

    if (v_texSlot >= 0.0) {
      vec2 tMin = vec2(PAD_X - BLEED_X, PAD_TOP - BLEED_Y);
      vec2 tRel = (p - tMin) / v_textSize;
      if (tRel.x >= 0.0 && tRel.x <= 1.0 && tRel.y >= 0.0 && tRel.y <= 1.0) {
        vec2 uv = mix(v_uv.xy, v_uv.zw, tRel);
        vec4 tex = sampleAtlas(v_texSlot, uv);
        rgb = tex.rgb + rgb * (1.0 - tex.a);
      }
    }
    outCol = over(vec4(rgb * cardA, cardA), outCol);
  }

  // 3. Top fastener: sculpted brass-gold thumbtack pin for user's own notes (visually
  //    signaling that own cards stay pinned and exempt from cursor dodge), translucent tape otherwise.
  if (v_isMine > 0.5) {
    vec2 pinC = vec2(sz.x * 0.5, 5.0);
    float pinR = 5.4;
    if (abs(p.x - pinC.x) <= pinR + 8.0 && abs(p.y - pinC.y) <= pinR + 9.0) {
      float shD = length(p - (pinC + vec2(1.4, 2.5)));
      float pinSh = exp(-max(0.0, shD - pinR * 0.82) * 0.55) * 0.44 * smoothstep(pinR + 6.5, pinR - 1.0, shD);
      if (pinSh > 0.001) outCol = over(vec4(0.0, 0.0, 0.0, pinSh), outCol);

      float dPin = length(p - pinC);
      float pinA = clamp((pinR - dPin) / v_aa + 0.5, 0.0, 1.0);
      if (pinA > 0.001) {
        vec2 n2 = (p - pinC) / pinR;
        float nz = sqrt(max(0.0, 1.0 - dot(n2, n2)));
        vec3 lightDir = normalize(vec3(-0.42, -0.52, 0.74));
        float diff = clamp(dot(vec3(n2, nz), lightDir), 0.0, 1.0);
        vec3 bronze = vec3(0.58, 0.38, 0.12);
        vec3 gold = vec3(0.95, 0.76, 0.34);
        vec3 bright = vec3(1.0, 0.96, 0.80);
        vec3 pinRgb = mix(bronze, gold, smoothstep(0.08, 0.72, diff));
        pinRgb = mix(pinRgb, bright, pow(diff, 4.5) * 0.85);
        float bevel = smoothstep(0.68, 0.88, dPin / pinR) * (1.0 - smoothstep(0.90, 1.0, dPin / pinR));
        pinRgb = mix(pinRgb, bronze * 0.78, bevel * 0.45);
        float specD = length(p - (pinC + vec2(-1.8, -1.9)));
        float spec = smoothstep(1.9, 0.35, specD);
        pinRgb = mix(pinRgb, vec3(1.0), spec * 0.88);
        outCol = over(vec4(pinRgb * pinA, pinA), outCol);
      }
    }
  } else {
    vec2 tapeLo = vec2((sz.x - TAPE_W) * 0.5, TAPE_TOP);
    vec2 tapeHi = tapeLo + vec2(TAPE_W, TAPE_H);
    if (p.y >= tapeLo.y - 6.0 && p.y <= tapeHi.y + 6.0 && p.x >= tapeLo.x - 6.0 && p.x <= tapeHi.x + 6.0) {
      float tShA = rectShadow(tapeLo + vec2(0.0, TAPE_SH_Y), tapeHi + vec2(0.0, TAPE_SH_Y), p, max(TAPE_SH_SIGMA, v_aa)) * TAPE_SH_ALPHA;
      if (tShA > 0.001) outCol = over(vec4(0.0, 0.0, 0.0, tShA), outCol);

      float tapeSd = sdRoundBox(p, (tapeLo + tapeHi) * 0.5, vec2(TAPE_W * 0.5, TAPE_H * 0.5), TAPE_RADIUS);
      float tapeA = clamp(0.5 - tapeSd / v_aa, 0.0, 1.0) * TAPE_ALPHA;
      if (tapeA > 0.001) outCol = over(vec4(vec3(tapeA), tapeA), outCol);
    }
  }

  outCol *= v_alpha;
  if (outCol.a < 0.002) discard;
  gl_FragColor = outCol;
}
`;

function compileShader(gl: WebGLRenderingContext, type: number, src: string): WebGLShader | null {
  const sh = gl.createShader(type);
  if (!sh) return null;
  gl.shaderSource(sh, src);
  gl.compileShader(sh);
  if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
    gl.deleteShader(sh);
    return null;
  }
  return sh;
}

function createProgram(gl: WebGLRenderingContext): WebGLProgram | null {
  const vs = compileShader(gl, gl.VERTEX_SHADER, NOTE_VERT);
  const fs = compileShader(gl, gl.FRAGMENT_SHADER, NOTE_FRAG);
  if (!vs || !fs) {
    if (vs) gl.deleteShader(vs);
    if (fs) gl.deleteShader(fs);
    return null;
  }
  const prog = gl.createProgram();
  if (!prog) {
    gl.deleteShader(vs);
    gl.deleteShader(fs);
    return null;
  }
  gl.attachShader(prog, vs);
  gl.attachShader(prog, fs);
  gl.linkProgram(prog);
  gl.deleteShader(vs);
  gl.deleteShader(fs);
  if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
    gl.deleteProgram(prog);
    return null;
  }
  return prog;
}

// Instance layout: 18 floats = 72 bytes per note instance
//   [0..3]   a_rect     (cx, cy, cardW, cardH)
//   [4..7]   a_xform    (rotRad, animScale, animAlpha, texSlot)
//   [8..10]  a_bg       (r, g, b)
//   [11..14] a_uv       (u0, v0, u1, v1)
//   [15..17] a_textSize (logicalW, logicalH, isMine)
const INST_FLOATS = 18;
const INST_STRIDE = INST_FLOATS * 4;

export function NotesCanvas({
  vp,
  notes,
  mode,
  config = DEFAULT_WALL_CONFIG,
  datasetKey,
  language,
  anonymousLabel,
  reduceMotion,
  canDeleteAny,
  onHoverDeletable,
  deleteButtonHoveredRef,
  deleteOverlayRef,
  pendingLaunchRef,
  onLayoutComputed,
  onNoteLaunched,
  onShockwave,
}: NotesCanvasProps) {
  const canvasRef = useRef<HTMLCanvasElement | null>(null);

  // Latest props in refs so the imperative GPU engine never tears down its context.
  const propsRef = useRef({
    notes,
    mode,
    config,
    datasetKey,
    language,
    anonymousLabel,
    reduceMotion,
    canDeleteAny,
    onHoverDeletable,
    onLayoutComputed,
    onNoteLaunched,
    onShockwave,
  });

  // Engine sync callbacks populated by the main WebGL/2D effect.
  const syncDataRef = useRef<(() => void) | null>(null);
  const syncModeRef = useRef<((reason: "mode" | "resize" | "config") => void) | null>(null);
  const invalidateTextRef = useRef<(() => void) | null>(null);

  useEffect(() => {
    propsRef.current = {
      notes,
      mode,
      config,
      datasetKey,
      language,
      anonymousLabel,
      reduceMotion,
      canDeleteAny,
      onHoverDeletable,
      onLayoutComputed,
      onNoteLaunched,
      onShockwave,
    };
  }, [notes, mode, config, datasetKey, language, anonymousLabel, reduceMotion, canDeleteAny, onHoverDeletable, onLayoutComputed, onNoteLaunched, onShockwave]);

  useEffect(() => {
    syncDataRef.current?.();
  }, [notes, datasetKey, reduceMotion]);

  useEffect(() => {
    syncModeRef.current?.("mode");
  }, [mode]);

  // Live-relayout smoothly whenever mode-specific layout parameters change in the debug panel
  // (ignore mode changes themselves, which are already handled by the `mode` effect above).
  const layoutKey =
    mode === "timeline"
      ? `${config.timeline.maxCols}|${config.timeline.gapX}|${config.timeline.gapY}|${config.timeline.maxTiltDeg}|${config.timeline.showTimelineRail}`
      : mode === "color"
        ? `${config.color.gapX}|${config.color.gapY}|${config.color.islandGap}|${config.color.zonePad}|${config.color.maxInnerCols}|${config.color.maxTiltDeg}`
        : mode === "region"
          ? `${config.region.gapX}|${config.region.gapY}|${config.region.islandGap}|${config.region.zonePad}|${config.region.maxInnerCols}|${config.region.maxTiltDeg}`
          : "free";
  const prevLayoutRef = useRef({ mode, layoutKey });
  useEffect(() => {
    const prev = prevLayoutRef.current;
    prevLayoutRef.current = { mode, layoutKey };
    if (prev.mode === mode && prev.layoutKey !== layoutKey) {
      syncModeRef.current?.("config");
    }
  }, [mode, layoutKey]);

  useEffect(() => {
    invalidateTextRef.current?.();
  }, [language, anonymousLabel]);

  useEffect(() => {
    const canvas = canvasRef.current;
    const container = vp.containerRef.current;
    if (!canvas || !container) return;

    const coarse = typeof window !== "undefined" && !!window.matchMedia?.("(pointer: coarse)").matches;
    const dprCap = coarse ? 2 : Math.min(window.devicePixelRatio || 1, 2);

    // Attempt WebGL2 → WebGL1+ANGLE_instanced_arrays → Canvas 2D fallback.
    const glOpts: WebGLContextAttributes = {
      alpha: true,
      antialias: false,
      depth: false,
      stencil: false,
      premultipliedAlpha: true,
      preserveDrawingBuffer: false,
      powerPreference: "high-performance",
    };
    let gl: WebGLRenderingContext | null =
      (canvas.getContext("webgl2", glOpts) as WebGLRenderingContext | null) ||
      (canvas.getContext("webgl", glOpts) as WebGLRenderingContext | null);
    const isGL2 = typeof WebGL2RenderingContext !== "undefined" && gl instanceof WebGL2RenderingContext;
    let instExt: ANGLE_instanced_arrays | null = null;
    if (gl && !isGL2) {
      instExt = gl.getExtension("ANGLE_instanced_arrays");
      if (!instExt) gl = null; // fall back to Canvas 2D if WebGL1 lacks instancing
    }

    let ctx2d: CanvasRenderingContext2D | null = null;
    if (!gl) {
      ctx2d = canvas.getContext("2d");
      if (!ctx2d) return;
    }

    let prog: WebGLProgram | null = null;
    let quadBuf: WebGLBuffer | null = null;
    let instBuf: WebGLBuffer | null = null;
    let maxTexUnits = 8;
    let locQuad = -1, locRect = -1, locXform = -1, locBg = -1, locUv = -1, locTextSize = -1;
    let uRes: WebGLUniformLocation | null = null;
    let uVpTrans: WebGLUniformLocation | null = null;
    let uVpScale: WebGLUniformLocation | null = null;
    let uDpr: WebGLUniformLocation | null = null;
    let uPointer: WebGLUniformLocation | null = null;
    let contextLost = false;

    const initWebGLState = () => {
      if (!gl) return false;
      prog = createProgram(gl);
      if (!prog) return false;
      maxTexUnits = Math.min(8, gl.getParameter(gl.MAX_TEXTURE_IMAGE_UNITS) || 8);

      locQuad = gl.getAttribLocation(prog, "a_quad");
      locRect = gl.getAttribLocation(prog, "a_rect");
      locXform = gl.getAttribLocation(prog, "a_xform");
      locBg = gl.getAttribLocation(prog, "a_bg");
      locUv = gl.getAttribLocation(prog, "a_uv");
      locTextSize = gl.getAttribLocation(prog, "a_textSize");

      uRes = gl.getUniformLocation(prog, "u_resolution");
      uVpTrans = gl.getUniformLocation(prog, "u_vpTrans");
      uVpScale = gl.getUniformLocation(prog, "u_vpScale");
      uDpr = gl.getUniformLocation(prog, "u_dpr");
      uPointer = gl.getUniformLocation(prog, "u_pointer");

      gl.useProgram(prog);
      for (let i = 0; i < 8; i++) {
        const loc = gl.getUniformLocation(prog, `u_tex${i}`);
        if (loc) gl.uniform1i(loc, i);
      }

      quadBuf = gl.createBuffer();
      gl.bindBuffer(gl.ARRAY_BUFFER, quadBuf);
      gl.bufferData(
        gl.ARRAY_BUFFER,
        new Float32Array([0, 0, 1, 0, 0, 1, 0, 1, 1, 0, 1, 1]),
        gl.STATIC_DRAW,
      );

      instBuf = gl.createBuffer();
      gl.disable(gl.DEPTH_TEST);
      gl.enable(gl.BLEND);
      gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
      gl.clearColor(0, 0, 0, 0);
      return true;
    };

    if (gl && !initWebGLState()) {
      gl = null;
      ctx2d = canvas.getContext("2d");
      if (!ctx2d) return;
    }

    const atlas = new AtlasManager(gl, coarse);
    const grid = new SpatialGrid();
    let fonts: FontStacks = resolveFontStacks();

    // Scene state
    let layouts: NoteLayout[] = [];
    let layoutById = new Map<string, NoteLayout>();
    let prevDatasetKey = "";
    let batchStartMs = 0;
    let frameId = 0;
    let firstFrameForBatch = true;
    let instanceData = new Float32Array(1024 * INST_FLOATS);
    const visibleIndices: number[] = [];

    // GPU physics state (active-set only → 0% CPU at rest, O(k) during mouse interaction)
    let activeFlags = new Uint8Array(64);
    const activeIndices: number[] = [];
    const scratchIndices: number[] = [];
    const peekPushX = new Map<number, number>();
    const peekPushY = new Map<number, number>();
    const peekPushRot = new Map<number, number>();
    // Continuous Cursor Dodge Wall offsets (parts every unpinned card around the cursor across ALL modes).
    const dodgePushX = new Map<number, number>();
    const dodgePushY = new Map<number, number>();
    const dodgePushRot = new Map<number, number>();
    let dodgeClearTimer = 0;
    let morphCount = 0;
    let lastPhysMs = 0;
    let hoveredIdx = -1;
    let pinnedIdx = -1;
    let lastFocusedIdx = -1;
    let lastDeletableId = "";
    const ptr = {
      active: false,
      wx: 0,
      wy: 0,
      sx: 0,
      sy: 0,
      svx: 0,
      svy: 0,
      dirX: 0,
      dirY: 0,
      hasDir: false,
      turnEnergy: 0,
      turnSign: 0,
      brushDist: 0,
      lastMoveMs: 0,
    };

    const wakeIndex = (idx: number) => {
      if (idx < 0 || idx >= layouts.length) return;
      if (activeFlags.length < layouts.length) {
        const next = new Uint8Array(Math.max(layouts.length, activeFlags.length * 2));
        next.set(activeFlags);
        activeFlags = next;
      }
      if (activeFlags[idx] === 0) {
        activeFlags[idx] = 1;
        activeIndices.push(idx);
      }
    };

    // Ensure every layout has an exact measured `cardH` before computing non-overlapping
    // structured layouts (Masonry waterfall / Color & Language islands). For 800 notes
    // this costs ~2-4ms once and is permanently cached on L.measured.
    const ensureAllMeasured = () => {
      const { language: lang, anonymousLabel: anon } = propsRef.current;
      const mctx = atlas.getMeasureCtx();
      const nowEpoch = Date.now();
      for (let i = 0; i < layouts.length; i++) {
        const L = layouts[i];
        if (!L.measured) {
          measureNoteLayout(L, mctx, fonts, lang, anon, nowEpoch);
        }
      }
    };

    // Recompute continuous Cursor Dodge Wall offsets around (wx, wy).
    // Works identically in free / timeline / color / region modes via O(k) SpatialGrid query.
    const clearDodgeOffsets = () => {
      if (dodgePushX.size === 0) return;
      for (const prevIdx of dodgePushX.keys()) wakeIndex(prevIdx);
      dodgePushX.clear();
      dodgePushY.clear();
      dodgePushRot.clear();
      lastPhysMs = performance.now();
      scheduleRender();
    };

    const updateDodgeOffsets = (wx: number, wy: number, sweepMoving: boolean) => {
      const pcfg = propsRef.current.config.physics;
      const prevKeys = dodgePushX.size > 0 ? Array.from(dodgePushX.keys()) : null;
      dodgePushX.clear();
      dodgePushY.clear();
      dodgePushRot.clear();

      const active =
        !propsRef.current.reduceMotion &&
        pcfg.dodgeRadius > 0 &&
        pcfg.dodgeForce > 0 &&
        (pcfg.dodgeMode === "always" || sweepMoving);

      if (active) {
        const effRadius = pcfg.dodgeRadius;
        const torqueRad = (pcfg.dodgeTorqueDeg * Math.PI) / 180;
        grid.queryRadius(layouts, wx, wy, effRadius + 180, scratchIndices);
        for (let k = 0; k < scratchIndices.length; k++) {
          const idx = scratchIndices[k];
          if (idx === pinnedIdx) continue;
          const L = layouts[idx];
          if (L.inMorph || L.flightSoft) continue;
          // User's own cards stay pinned (never dodge the cursor); also freeze any
          // admin-hovered deletable card while the user targets its [×] delete button.
          if (L.note.mine || (lastDeletableId && L.note.id === lastDeletableId)) continue;
          if (pcfg.dodgeMode === "sweep" && idx === hoveredIdx && !sweepMoving) continue;
          const dx = L.targetCx - wx;
          const dy = L.targetCy - wy;
          const d = Math.hypot(dx, dy);
          if (d < effRadius) {
            const t = 1 - d / effRadius;
            // Cubic smoothstep yields silky, zero-jitter equilibrium parting around the cursor.
            const st = t * t * (3 - 2 * t);
            const dirX = d > 1 ? dx / d : Math.cos(idx * 2.39996);
            const dirY = d > 1 ? dy / d : Math.sin(idx * 2.39996);
            const push = st * pcfg.dodgeForce;
            dodgePushX.set(idx, dirX * push);
            dodgePushY.set(idx, dirY * push);
            dodgePushRot.set(idx, (dirX >= 0 ? 1 : -1) * st * torqueRad);
            wakeIndex(idx);
          }
        }
      }

      if (prevKeys) {
        for (let i = 0; i < prevKeys.length; i++) wakeIndex(prevKeys[i]);
      }
      if (dodgePushX.size > 0 || (prevKeys && prevKeys.length > 0)) {
        lastPhysMs = performance.now();
        scheduleRender();
      }
    };

    // Recompute Stack-Peek radial fan-out offsets for neighbors overlapping `focusIdx`.
    // Handles dense real-world piles cleanly by fanning stacked neighbors evenly around a circle.
    const updatePeekOffsets = (focusIdx: number) => {
      // Wake any previously pushed neighbors so they spring smoothly back home.
      for (const prevIdx of peekPushX.keys()) wakeIndex(prevIdx);
      peekPushX.clear();
      peekPushY.clear();
      peekPushRot.clear();

      const pcfg = propsRef.current.config.physics;
      if (focusIdx < 0 || focusIdx >= layouts.length || !pcfg.peekEnabled) return;
      wakeIndex(focusIdx);
      if (pcfg.peekPush <= 0) return;

      const A = layouts[focusIdx];
      const padX = CARD_W * 1.16;
      const baseH = A.cardH;
      grid.queryRadius(layouts, A.targetCx, A.targetCy, Math.max(CARD_W, baseH) * 1.6 + 64, scratchIndices);

      const overlaps: { idx: number; dx: number; dy: number; dist: number; ovX: number; ovY: number; ang: number }[] = [];
      for (let k = 0; k < scratchIndices.length; k++) {
        const idx = scratchIndices[k];
        if (idx === focusIdx) continue;
        const B = layouts[idx];
        const dx = B.targetCx - A.targetCx;
        const dy = B.targetCy - A.targetCy;
        const needY = (baseH + B.cardH) * 0.5 * 1.12;
        const ovX = padX - Math.abs(dx);
        const ovY = needY - Math.abs(dy);
        if (ovX > 0 && ovY > 0) {
          const dist = Math.hypot(dx, dy);
          const ang = dist > 4 ? Math.atan2(dy, dx) : ((idx * 2.39996) % (Math.PI * 2)) - Math.PI;
          overlaps.push({ idx, dx, dy, dist, ovX, ovY, ang });
        }
      }

      if (overlaps.length === 0) return;

      overlaps.sort((a, b) => a.ang - b.ang);
      const count = overlaps.length;
      const minGapAng = count > 1 ? (Math.PI * 2) / Math.max(count, 5) : 0;
      const maxPush = pcfg.peekPush;

      for (let i = 0; i < count; i++) {
        const o = overlaps[i];
        let dirAng = o.ang;
        if (count >= 3 && o.dist < 64) {
          const fanAng = -Math.PI + ((i + 0.5) / count) * Math.PI * 2;
          dirAng = o.dist < 24 ? fanAng : o.ang * 0.4 + fanAng * 0.6;
        } else if (i > 0 && dirAng - overlaps[i - 1].ang < minGapAng * 0.45) {
          dirAng = overlaps[i - 1].ang + minGapAng * 0.55;
        }
        const push = Math.min(maxPush, Math.max(28, Math.max(o.ovX, o.ovY) * 0.78 + 20));
        const px = Math.cos(dirAng) * push;
        const py = Math.sin(dirAng) * push;
        const pRot = (px >= 0 ? 1 : -1) * 0.065;
        peekPushX.set(o.idx, px);
        peekPushY.set(o.idx, py);
        peekPushRot.set(o.idx, pRot);
        wakeIndex(o.idx);
      }
    };

    // Resize tracking — defer canvas.width/height mutation until renderFrame draws so
    // window drags never wipe the WebGL framebuffer before the next paint (zero flicker).
    let viewW = 0;
    let viewH = 0;
    let pendingPw = 1;
    let pendingPh = 1;
    let sizeDirty = false;
    let containerLeft = 0;
    let containerTop = 0;
    let dpr = 1;
    let dirty = true;
    let raf = 0;
    let renderingNow = false;

    const scheduleRender = () => {
      dirty = true;
      if (!raf && !document.hidden) {
        raf = requestAnimationFrame(renderFrame);
      }
    };

    const nudgeNeighborsAt = (wx: number, wy: number, excludeIdx: number, strength = 440) => {
      if (propsRef.current.reduceMotion) return;
      grid.queryRadius(layouts, wx, wy, 340, scratchIndices);
      for (let k = 0; k < scratchIndices.length; k++) {
        const idx = scratchIndices[k];
        if (idx === excludeIdx) continue;
        const o = layouts[idx];
        const dx = o.cx - wx;
        const dy = o.cy - wy;
        const d = Math.hypot(dx, dy) + 1;
        if (d < 340) {
          const falloff = 1 - d / 340;
          o.vx += (dx / d) * falloff * strength;
          o.vy += (dy / d) * falloff * strength;
          o.vrot += (dx >= 0 ? 1 : -1) * falloff * 1.6;
          wakeIndex(idx);
        }
      }
    };

    const applyModeLayout = (reason: "mode" | "data" | "resize" | "config", animateTransition: boolean) => {
      const { mode: curMode, config: curCfg, reduceMotion: reduce } = propsRef.current;
      if (isStructuredMode(curMode)) {
        ensureAllMeasured();
      }
      const stagger = animateTransition && reason === "mode" && !reduce;
      const res = computeModeLayout(curMode, layouts, viewW || 1280, viewH || 800, stagger, curCfg);

      if (reason === "mode") {
        hoveredIdx = -1;
        pinnedIdx = -1;
        lastFocusedIdx = -1;
        peekPushX.clear();
        peekPushY.clear();
        peekPushRot.clear();
        dodgePushX.clear();
        dodgePushY.clear();
        dodgePushRot.clear();
      }

      const now = performance.now();
      const shouldMorph = animateTransition && !reduce && layouts.length > 0;
      morphCount = 0;
      let anyAwake = false;

      for (let i = 0; i < layouts.length; i++) {
        const L = layouts[i];
        const t = res.targets[i];
        if (!t) continue;
        if (shouldMorph) {
          const dist = Math.hypot(t.cx - L.cx, t.cy - L.cy);
          const scaleDiff = Math.abs(1 - (L.physScale || 1));
          L.pendingCx = t.cx;
          L.pendingCy = t.cy;
          L.pendingRotRad = t.rotRad;
          if (dist > 0.8 || Math.abs(t.rotRad - L.rotRad) > 0.003 || scaleDiff > 0.004) {
            anyAwake = true;
            if (dist > 12) {
              L.inMorph = true;
              morphCount++;
            } else {
              L.inMorph = false;
            }
            if (t.delayMs > 0 && !L.flightSoft) {
              L.morphAt = now + t.delayMs;
            } else {
              L.targetCx = t.cx;
              L.targetCy = t.cy;
              L.targetRotRad = t.rotRad;
              L.morphAt = 0;
            }
            wakeIndex(i);
          } else {
            L.targetCx = t.cx;
            L.targetCy = t.cy;
            L.targetRotRad = t.rotRad;
            L.morphAt = 0;
            L.inMorph = false;
          }
        } else {
          L.cx = t.cx;
          L.cy = t.cy;
          L.rotRad = t.rotRad;
          L.targetCx = t.cx;
          L.targetCy = t.cy;
          L.targetRotRad = t.rotRad;
          L.pendingCx = t.cx;
          L.pendingCy = t.cy;
          L.pendingRotRad = t.rotRad;
          L.morphAt = 0;
          L.inMorph = false;
          L.flightSoft = false;
          L.vx = 0;
          L.vy = 0;
          L.vrot = 0;
          L.physScale = 1;
          L.vscale = 0;
          syncLayoutAABB(L);
        }
      }

      // Immediately index destination anchors in SpatialGrid so mouse dodge & hit-testing
      // are 100% accurate from frame 1 after switching modes (never stale!).
      grid.rebuild(layouts, shouldMorph);
      if (shouldMorph && anyAwake) {
        lastPhysMs = now;
      } else {
        morphCount = 0;
        activeIndices.length = 0;
        activeFlags.fill(0);
      }

      propsRef.current.onLayoutComputed?.({
        mode: curMode,
        contentBounds: res.contentBounds,
        worldRect: res.worldRect,
        zones: res.zones,
        timelineTicks: res.timelineTicks,
        reason,
      });
      scheduleRender();
    };
    syncModeRef.current = (reason) => applyModeLayout(reason, reason === "mode" || reason === "config");

    let resizeLayoutTimer = 0;
    const resize = () => {
      dpr = Math.min(window.devicePixelRatio || 1, dprCap);
      const r = container.getBoundingClientRect();
      containerLeft = r.left;
      containerTop = r.top;
      const prevW = viewW;
      viewW = canvas.clientWidth;
      viewH = canvas.clientHeight;
      pendingPw = Math.max(1, Math.round(viewW * dpr));
      pendingPh = Math.max(1, Math.round(viewH * dpr));
      if (canvas.width !== pendingPw || canvas.height !== pendingPh) {
        sizeDirty = true;
      }
      // Smooth trailing debounce (240ms) so dragging a window border stays completely steady
      // and cards gracefully reflow only after the user settles the new window size.
      if (prevW > 0 && Math.abs(prevW - viewW) > 16 && isStructuredMode(propsRef.current.mode) && layouts.length > 0) {
        window.clearTimeout(resizeLayoutTimer);
        resizeLayoutTimer = window.setTimeout(() => applyModeLayout("resize", true), 240);
      }
      scheduleRender();
    };
    const ro = new ResizeObserver(resize);
    ro.observe(canvas);

    // Ensure Caveat WebFont loads (no placed-note DOM elements exist to trigger it automatically)
    // and invalidate cached text once fonts settle.
    let fontsInvalidatedAfterLoad = false;
    const triggerFontRefresh = () => {
      fonts = resolveFontStacks();
      for (let i = 0; i < layouts.length; i++) layouts[i].measured = false;
      atlas.clearAll();
      if (isStructuredMode(propsRef.current.mode) && layouts.length > 0) {
        applyModeLayout("resize", false);
      } else {
        scheduleRender();
      }
    };
    if (typeof document !== "undefined" && document.fonts) {
      void document.fonts.load(`400 ${BODY_FONT_SIZE}px ${fonts.rawHandFamily}`, "Mos").then(() => {
        if (!fontsInvalidatedAfterLoad) {
          fontsInvalidatedAfterLoad = true;
          triggerFontRefresh();
        }
      });
      void document.fonts.ready.then(() => {
        triggerFontRefresh();
      });
      document.fonts.addEventListener("loadingdone", triggerFontRefresh);
    }

    // Sync notes dataset (full batch on initial load / dataset flip, incremental on post/delete).
    const syncNotes = () => {
      const { notes: nextNotes, datasetKey: nextKey, reduceMotion: reduce } = propsRef.current;
      const now = performance.now();
      const fullReset = nextKey !== prevDatasetKey || layouts.length === 0;
      prevDatasetKey = nextKey;

      const nextLayouts: NoteLayout[] = new Array(nextNotes.length);
      const nextMap = new Map<string, NoteLayout>();
      const count = nextNotes.length;
      const step = count > 1 ? Math.min(STAGGER_STEP, STAGGER_TOTAL / (count - 1)) : 0;

      let launchedNote: { layout: NoteLayout; fromX: number; fromY: number } | null = null;
      const newlyAddedIndices: number[] = [];
      if (fullReset) {
        batchStartMs = now;
        firstFrameForBatch = true;
        for (let i = 0; i < count; i++) {
          const n = nextNotes[i];
          const delay = reduce ? 0 : i * step;
          const L = createNoteLayout(n, i, delay, reduce ? now - 10_000 : batchStartMs);
          nextLayouts[i] = L;
          nextMap.set(n.id, L);
        }
      } else {
        const pendingLaunch = pendingLaunchRef?.current ?? null;
        for (let i = 0; i < count; i++) {
          const n = nextNotes[i];
          const existing = layoutById.get(n.id);
          if (existing && existing.note === n) {
            existing.index = i;
            nextLayouts[i] = existing;
            nextMap.set(n.id, existing);
          } else if (existing) {
            // Same id, updated fields (e.g. mine flag)
            existing.note = n;
            existing.index = i;
            nextLayouts[i] = existing;
            nextMap.set(n.id, existing);
          } else {
            // Newly posted or restored single note. If launched from the live compose card,
            // spawn at the compose card's exact visual center & scale for zero-jump continuity!
            const matchLaunch = pendingLaunch && pendingLaunch.id === n.id ? pendingLaunch : null;
            const L = createNoteLayout(n, i, 0, reduce || matchLaunch ? now - 10_000 : now);
            if (matchLaunch) {
              if (pendingLaunchRef) pendingLaunchRef.current = null;
              measureNoteLayout(
                L,
                atlas.getMeasureCtx(),
                fonts,
                propsRef.current.language,
                propsRef.current.anonymousLabel,
                Date.now(),
              );
              L.cx = matchLaunch.wx;
              L.cy = matchLaunch.wy;
              L.rotRad = matchLaunch.rotRad;
              L.physScale = matchLaunch.startScale;
              L.flightSoft = !reduce;
              syncLayoutAABB(L);
              launchedNote = { layout: L, fromX: matchLaunch.wx, fromY: matchLaunch.wy };
            }
            nextLayouts[i] = L;
            nextMap.set(n.id, L);
            newlyAddedIndices.push(i);
          }
        }
      }

      layouts = nextLayouts;
      layoutById = nextMap;
      if (lastDeletableId && !nextMap.has(lastDeletableId)) {
        lastDeletableId = "";
      }
      hoveredIdx = -1;
      pinnedIdx = -1;
      lastFocusedIdx = -1;
      peekPushX.clear();
      peekPushY.clear();
      peekPushRot.clear();
      dodgePushX.clear();
      dodgePushY.clear();
      dodgePushRot.clear();

      applyModeLayout("data", !fullReset && (isStructuredMode(propsRef.current.mode) || launchedNote !== null));

      if (launchedNote) {
        const L = launchedNote.layout;
        propsRef.current.onNoteLaunched?.({
          id: L.note.id,
          fromX: launchedNote.fromX,
          fromY: launchedNote.fromY,
          toX: L.targetCx,
          toY: L.targetCy,
          mode: propsRef.current.mode,
        });
        // If staying right where it was composed (free mode), nudge neighbors immediately on drop;
        // if flying to a distant structured slot, nudge upon arrival when flightSoft clears!
        if (Math.hypot(L.targetCx - launchedNote.fromX, L.targetCy - launchedNote.fromY) < 40) {
          L.flightSoft = false;
          nudgeNeighborsAt(L.targetCx, L.targetCy, L.index, 420);
        }
      } else if (!fullReset && !reduce && newlyAddedIndices.length > 0) {
        for (let j = 0; j < newlyAddedIndices.length; j++) {
          const added = layouts[newlyAddedIndices[j]];
          nudgeNeighborsAt(added.targetCx, added.targetCy, added.index, 420);
        }
      }
      if (!fullReset && !reduce && newlyAddedIndices.length > 0) {
        lastPhysMs = now;
        scheduleRender();
      }
    };
    syncDataRef.current = syncNotes;

    const invalidateText = () => {
      for (let i = 0; i < layouts.length; i++) layouts[i].measured = false;
      atlas.clearAll();
      if (isStructuredMode(propsRef.current.mode) && layouts.length > 0) {
        applyModeLayout("resize", false);
      } else {
        scheduleRender();
      }
    };
    invalidateTextRef.current = invalidateText;

    // Initial sync happens below after renderFrame is declared.

    const setInstAttrib = (loc: number, size: number, offsetBytes: number) => {
      if (!gl || loc < 0) return;
      gl.enableVertexAttribArray(loc);
      gl.vertexAttribPointer(loc, size, gl.FLOAT, false, INST_STRIDE, offsetBytes);
      if (isGL2) {
        (gl as WebGL2RenderingContext).vertexAttribDivisor(loc, 1);
      } else if (instExt) {
        instExt.vertexAttribDivisorANGLE(loc, 1);
      }
    };

    const drawBatchWebGL = (
      count: number,
      boundPages: AtlasPage[],
      tx: number,
      ty: number,
      scale: number,
    ) => {
      if (!gl || !prog || count === 0) return;
      for (let s = 0; s < boundPages.length; s++) {
        gl.activeTexture(gl.TEXTURE0 + s);
        gl.bindTexture(gl.TEXTURE_2D, boundPages[s].texture);
      }
      gl.useProgram(prog);
      gl.uniform2f(uRes, viewW, viewH);
      gl.uniform2f(uVpTrans, tx, ty);
      gl.uniform1f(uVpScale, scale);
      gl.uniform1f(uDpr, dpr);
      const sheenStrength = ptr.active ? propsRef.current.config.visual.sheenStrength : 0;
      gl.uniform3f(uPointer, ptr.wx, ptr.wy, sheenStrength);

      gl.bindBuffer(gl.ARRAY_BUFFER, quadBuf);
      gl.enableVertexAttribArray(locQuad);
      gl.vertexAttribPointer(locQuad, 2, gl.FLOAT, false, 0, 0);
      if (isGL2) (gl as WebGL2RenderingContext).vertexAttribDivisor(locQuad, 0);
      else if (instExt) instExt.vertexAttribDivisorANGLE(locQuad, 0);

      gl.bindBuffer(gl.ARRAY_BUFFER, instBuf);
      gl.bufferData(gl.ARRAY_BUFFER, instanceData.subarray(0, count * INST_FLOATS), gl.STREAM_DRAW);
      setInstAttrib(locRect, 4, 0);
      setInstAttrib(locXform, 4, 16);
      setInstAttrib(locBg, 3, 32);
      setInstAttrib(locUv, 4, 44);
      setInstAttrib(locTextSize, 3, 60);

      if (isGL2) {
        (gl as WebGL2RenderingContext).drawArraysInstanced(gl.TRIANGLES, 0, 6, count);
      } else if (instExt) {
        instExt.drawArraysInstancedANGLE(gl.TRIANGLES, 0, 6, count);
      }
    };

    const renderFrame = (now: number) => {
      raf = 0;
      if (contextLost || !viewW || !viewH) return;
      if (!dirty && !sizeDirty) return;
      dirty = false;
      renderingNow = true;

      // Apply pending backing-store dimensions atomically right before drawing (zero resize flicker).
      if (sizeDirty) {
        canvas.width = pendingPw;
        canvas.height = pendingPh;
        sizeDirty = false;
      }

      frameId++;
      const { tx, ty, scale } = vp.get();
      const { language: lang, anonymousLabel: anon, reduceMotion: reduce, config: curCfg } = propsRef.current;
      const pcfg = curCfg.physics;
      const allowHoverFocus = pcfg.peekEnabled && (pcfg.dodgeMode === "sweep" || pcfg.dodgeForce <= 0);
      const focusedIdx = pcfg.peekEnabled ? (pinnedIdx >= 0 ? pinnedIdx : allowHoverFocus ? hoveredIdx : -1) : -1;

      // --- Step GPU spring physics ONLY for currently awake cards (O(active), 0% CPU at rest) ---
      let anyAnimating = false;
      let launchedTopIdx = -1;
      if (activeIndices.length > 0) {
        const dt = lastPhysMs > 0 ? Math.min(0.032, Math.max(0.004, (now - lastPhysMs) / 1000)) : 0.016;
        lastPhysMs = now;
        ptr.svx *= Math.pow(0.025, dt);
        ptr.svy *= Math.pow(0.025, dt);

        const wr = vp.getWorldRect();
        const boundMinX = wr.minX + CARD_HALF;
        const boundMaxX = wr.maxX - CARD_HALF;
        const boundMinY = wr.minY + 80;
        const boundMaxY = wr.maxY - 80;

        let writePos = 0;
        for (let k = 0; k < activeIndices.length; k++) {
          const idx = activeIndices[k];
          const L = layouts[idx];
          if (!L) continue;

          if (L.morphAt > 0) {
            if (now >= L.morphAt) {
              L.targetCx = L.pendingCx;
              L.targetCy = L.pendingCy;
              L.targetRotRad = L.pendingRotRad;
              L.morphAt = 0;
            } else {
              // Still waiting for staggered wave release.
              activeIndices[writePos++] = idx;
              anyAnimating = true;
              continue;
            }
          }

          const isFocus = idx === focusedIdx;
          const isFlyingNew = L.flightSoft;
          if (isFlyingNew) launchedTopIdx = idx;

          // Keep dodge & Stack Peek mutually consistent across all modes (no double-stacking in dense views).
          const pushX = isFocus || isFlyingNew ? 0 : (peekPushX.get(idx) ?? 0) + (dodgePushX.get(idx) ?? 0);
          const pushY = isFocus || isFlyingNew ? 0 : (peekPushY.get(idx) ?? 0) + (dodgePushY.get(idx) ?? 0);
          const pushRot = isFocus || isFlyingNew ? 0 : (peekPushRot.get(idx) ?? 0) + (dodgePushRot.get(idx) ?? 0);

          const goalX = L.targetCx + pushX;
          const goalY = L.targetCy + pushY;
          const goalRot = isFocus ? 0 : L.targetRotRad + pushRot;
          const goalScale = isFocus ? pcfg.peekScale : 1;

          const stiff = isFlyingNew
            ? 84
            : isFocus
              ? Math.max(pcfg.stiffness * 1.4, 180)
              : L.inMorph
                ? 128
                : pcfg.stiffness;
          const damp = isFlyingNew
            ? 14.8
            : isFocus
              ? Math.max(pcfg.damping * 1.5, 16)
              : L.inMorph
                ? 14.5
                : pcfg.damping;
          L.vx += ((goalX - L.cx) * stiff - L.vx * damp) * dt;
          L.vy += ((goalY - L.cy) * stiff - L.vy * damp) * dt;
          L.vrot += ((goalRot - L.rotRad) * pcfg.rotStiffness - L.vrot * pcfg.rotDamping) * dt;
          L.vscale += ((goalScale - L.physScale) * (isFlyingNew ? 120 : 210) - L.vscale * (isFlyingNew ? 16 : 16.5)) * dt;

          L.cx += L.vx * dt;
          L.cy += L.vy * dt;
          L.rotRad += L.vrot * dt;
          L.physScale += L.vscale * dt;

          // Soft elastic boundary wall (skip while a newly posted card is flying across views).
          if (!isFlyingNew) {
            if (L.cx < boundMinX) {
              L.cx = boundMinX;
              L.vx = Math.abs(L.vx) * 0.45;
            } else if (L.cx > boundMaxX) {
              L.cx = boundMaxX;
              L.vx = -Math.abs(L.vx) * 0.45;
            }
            if (L.cy < boundMinY) {
              L.cy = boundMinY;
              L.vy = Math.abs(L.vy) * 0.45;
            } else if (L.cy > boundMaxY) {
              L.cy = boundMaxY;
              L.vy = -Math.abs(L.vy) * 0.45;
            }
          }

          syncLayoutAABB(L);

          // Per-card morph completion: moving the mouse mid-morph NEVER locks morph state!
          const distToGoal = Math.hypot(goalX - L.cx, goalY - L.cy);
          if (L.inMorph && L.morphAt === 0 && distToGoal < 14) {
            L.inMorph = false;
            morphCount = Math.max(0, morphCount - 1);
          }

          // Trigger arrival neighbor bounce + subtle landing ripple when a freshly posted card lands.
          if (isFlyingNew && distToGoal < 24) {
            L.flightSoft = false;
            nudgeNeighborsAt(L.targetCx, L.targetCy, idx, 420);
            const spt = vp.worldToScreen(L.targetCx, L.targetCy);
            propsRef.current.onShockwave?.(containerLeft + spt.x, containerTop + spt.y);
          }

          const settled =
            Math.abs(goalX - L.cx) < 0.2 &&
            Math.abs(goalY - L.cy) < 0.2 &&
            Math.abs(L.vx) < 0.5 &&
            Math.abs(L.vy) < 0.5 &&
            Math.abs(goalRot - L.rotRad) < 0.0015 &&
            Math.abs(L.vrot) < 0.005 &&
            Math.abs(goalScale - L.physScale) < 0.0015 &&
            Math.abs(L.vscale) < 0.005;

          if (settled) {
            L.cx = goalX;
            L.cy = goalY;
            L.rotRad = goalRot;
            L.physScale = goalScale;
            L.vx = 0;
            L.vy = 0;
            L.vrot = 0;
            L.vscale = 0;
            if (L.inMorph) {
              L.inMorph = false;
              morphCount = Math.max(0, morphCount - 1);
            }
            L.flightSoft = false;
            syncLayoutAABB(L);
            activeFlags[idx] = 0;
          } else {
            activeIndices[writePos++] = idx;
            anyAnimating = true;
          }
        }
        activeIndices.length = writePos;

        if (activeIndices.length === 0) {
          lastPhysMs = 0;
          morphCount = 0;
        }
      } else {
        lastPhysMs = 0;
      }

      // Visible world rect padded generously so rotating cards, physics displacements,
      // and shadows never pop at screen edges.
      const padWorld = 80 / Math.max(0.1, scale) + Math.max(180, pcfg.dodgeForce + 60);
      const vMinX = -tx / scale - padWorld;
      const vMinY = -ty / scale - padWorld;
      const vMaxX = (viewW - tx) / scale + padWorld;
      const vMaxY = (viewH - ty) / scale + padWorld;

      if (morphCount > 0 || launchedTopIdx >= 0) {
        // While cards cross spatial grid cells mid-flight, a direct AABB scan preserves
        // strict Z-order with ~0.015ms cost for 800 cards and guarantees zero pop-in.
        visibleIndices.length = 0;
        for (let i = 0; i < layouts.length; i++) {
          const L = layouts[i];
          if (L.maxX >= vMinX && L.minX <= vMaxX && L.maxY >= vMinY && L.minY <= vMaxY) {
            visibleIndices.push(i);
          }
        }
      } else {
        grid.queryVisible(layouts, vMinX, vMinY, vMaxX, vMaxY, visibleIndices);
      }

      // Promote focused Stack-Peek card or in-flight newly posted card to top of painter's order.
      const topPromoIdx = launchedTopIdx >= 0 ? launchedTopIdx : focusedIdx;
      if (topPromoIdx >= 0 && visibleIndices.length > 1) {
        const pos = visibleIndices.indexOf(topPromoIdx);
        if (pos >= 0 && pos !== visibleIndices.length - 1) {
          visibleIndices.splice(pos, 1);
          visibleIndices.push(topPromoIdx);
        }
      }

      const cameraAnimating = vp.animating.get() === 1;
      const effScale = scale * dpr;
      const visCountNow = visibleIndices.length;
      // Adapt max LOD when thousands of notes are simultaneously on screen so atlas
      // pages stay hot and never thrash under extreme crowds.
      let targetTier = effScale > 2.1 ? 2 : effScale > 1.05 ? 1 : 0;
      if (visCountNow > 1200) targetTier = 0;
      else if (visCountNow > 220 && targetTier > 1) targetTier = 1;

      // Progressive per-frame baking budget: during programmatic camera glides (e.g. click-to-place
      // focus or post-save chase), reuse existing cached LOD entries so 2D text rasterization &
      // texSubImage2D never cause a frame drop; crisp-upgrade immediately when the camera settles.
      const bakeBudgetMs = firstFrameForBatch ? 16 : cameraAnimating ? 1.0 : 4.0;
      firstFrameForBatch = false;
      const bakeDeadline = performance.now() + bakeBudgetMs;
      const nowEpoch = Date.now();
      const measureCtx = atlas.getMeasureCtx();
      let gridNeedsRebuild = false;
      let pendingBake = false;

      // Resolve or bake text atlas for a visible note. Once a higher tier is saturated
      // for the current frame, check lower tiers immediately without re-rasterizing or
      // requesting endless follow-up frames.
      const resolveAtlasEntry = (L: NoteLayout): AtlasEntry | null => {
        if (cameraAnimating) {
          const existing = atlas.getAnyEntry(L, targetTier, frameId);
          if (existing) {
            if (!atlas.getEntry(L, targetTier, frameId)) pendingBake = true;
            return existing;
          }
        }
        for (let t = targetTier; t >= 0; t--) {
          const hit = atlas.getEntry(L, t, frameId);
          if (hit) return hit;
          if (atlas.isSaturated(t, frameId)) continue;

          if (performance.now() < bakeDeadline) {
            if (!L.measured) {
              if (measureNoteLayout(L, measureCtx, fonts, lang, anon, nowEpoch)) {
                gridNeedsRebuild = true;
              }
            }
            const baked = atlas.bake(L, t, fonts, frameId);
            if (baked) return baked;
            // Tier just saturated — loop cascades to t - 1 automatically.
            continue;
          }

          pendingBake = true;
          return atlas.getAnyEntry(L, t, frameId);
        }
        return atlas.getAnyEntry(L, 0, frameId);
      };

      // Check whether any off-screen note in the dataset is still mid-entrance so the stagger
      // completes cleanly even if the user pans immediately.
      if (!reduce && layouts.length > 0) {
        const last = layouts[layouts.length - 1];
        if ((now - last.bornAt) * 0.001 < last.entranceDelay + SPRING_SETTLE_S) {
          anyAnimating = true;
        }
      }

      if (gl && prog) {
        gl.viewport(0, 0, canvas.width, canvas.height);
        gl.clear(gl.COLOR_BUFFER_BIT);

        const visCount = visibleIndices.length;
        if (instanceData.length < visCount * INST_FLOATS) {
          instanceData = new Float32Array(Math.max(visCount, 1024) * INST_FLOATS);
        }

        // First pass: resolve/bake top-down (newest first) so visible foreground cards always
        // get first claim on the frame bake budget and high-res LOD pages.
        const resolvedEntries: (AtlasEntry | null)[] = new Array(visCount);
        for (let k = visCount - 1; k >= 0; k--) {
          const L = layouts[visibleIndices[k]];
          const elapsed = reduce ? SPRING_SETTLE_S + 1 : (now - L.bornAt) * 0.001 - L.entranceDelay;
          if (elapsed < 0) {
            anyAnimating = true;
            resolvedEntries[k] = null;
            continue;
          }
          if (elapsed < SPRING_SETTLE_S) anyAnimating = true;
          resolvedEntries[k] = resolveAtlasEntry(L);
        }

        atlas.flushMipmaps(!pendingBake);

        // Second pass: pack instances preserving strict oldest→newest Z-order, batching up to
        // `maxTexUnits` (8) atlas pages per draw call.
        const boundPages: AtlasPage[] = [];
        let batchCount = 0;

        for (let k = 0; k < visCount; k++) {
          const L = layouts[visibleIndices[k]];
          const elapsed = reduce ? SPRING_SETTLE_S + 1 : (now - L.bornAt) * 0.001 - L.entranceDelay;
          if (elapsed < 0) continue;

          const p = elapsed >= SPRING_SETTLE_S ? 1 : evalSpring(elapsed);
          const animScale = (ENTRANCE_INIT_SCALE + ENTRANCE_SCALE_SPAN * p) * (L.physScale || 1);
          const animAlpha = p < 0 ? 0 : p > 1 ? 1 : p;

          const entry = resolvedEntries[k];
          let slot = -1;
          if (entry) {
            slot = boundPages.indexOf(entry.page);
            if (slot === -1) {
              if (boundPages.length >= maxTexUnits) {
                drawBatchWebGL(batchCount, boundPages, tx, ty, scale);
                boundPages.length = 0;
                batchCount = 0;
              }
              slot = boundPages.length;
              boundPages.push(entry.page);
            }
          }

          const o = batchCount * INST_FLOATS;
          const rgb = NOTE_COLOR_RGB[L.note.color];
          instanceData[o] = L.cx;
          instanceData[o + 1] = L.cy;
          instanceData[o + 2] = CARD_W;
          instanceData[o + 3] = L.cardH;
          instanceData[o + 4] = L.rotRad;
          instanceData[o + 5] = animScale;
          instanceData[o + 6] = animAlpha;
          instanceData[o + 7] = slot;
          instanceData[o + 8] = rgb[0];
          instanceData[o + 9] = rgb[1];
          instanceData[o + 10] = rgb[2];
          if (entry) {
            instanceData[o + 11] = entry.u0;
            instanceData[o + 12] = entry.v0;
            instanceData[o + 13] = entry.u1;
            instanceData[o + 14] = entry.v1;
            instanceData[o + 15] = entry.logicalW;
            instanceData[o + 16] = entry.logicalH;
          } else {
            instanceData[o + 11] = 0;
            instanceData[o + 12] = 0;
            instanceData[o + 13] = 0;
            instanceData[o + 14] = 0;
            instanceData[o + 15] = 1;
            instanceData[o + 16] = 1;
          }
          instanceData[o + 17] = L.note.mine ? 1 : 0;
          batchCount++;
        }

        if (batchCount > 0) {
          drawBatchWebGL(batchCount, boundPages, tx, ty, scale);
        }
      } else if (ctx2d) {
        // Canvas 2D fallback (same spatial culling, atlas text sprites, and spring entrance)
        ctx2d.setTransform(dpr, 0, 0, dpr, 0, 0);
        ctx2d.clearRect(0, 0, viewW, viewH);
        ctx2d.save();
        ctx2d.translate(tx, ty);
        ctx2d.scale(scale, scale);

        const visCount = visibleIndices.length;
        for (let k = 0; k < visCount; k++) {
          const L = layouts[visibleIndices[k]];
          const elapsed = reduce ? SPRING_SETTLE_S + 1 : (now - L.bornAt) * 0.001 - L.entranceDelay;
          if (elapsed < 0) {
            anyAnimating = true;
            continue;
          }
          if (elapsed < SPRING_SETTLE_S) anyAnimating = true;
          const p = elapsed >= SPRING_SETTLE_S ? 1 : evalSpring(elapsed);
          const animScale = (ENTRANCE_INIT_SCALE + ENTRANCE_SCALE_SPAN * p) * (L.physScale || 1);
          const animAlpha = p < 0 ? 0 : p > 1 ? 1 : p;
          const entry = resolveAtlasEntry(L);

          ctx2d.save();
          ctx2d.globalAlpha = animAlpha;
          ctx2d.translate(L.cx, L.cy);
          ctx2d.rotate(L.rotRad);
          if (animScale !== 1) ctx2d.scale(animScale, animScale);
          ctx2d.translate(-CARD_HALF, -L.cardH * 0.5);

          // Lightweight shadow + paper body
          ctx2d.fillStyle = `rgba(0,0,0,${(NOTE_PLACED_SHADOW.big.alpha * 0.8).toFixed(2)})`;
          ctx2d.fillRect(0, Math.round(NOTE_PLACED_SHADOW.big.offsetY * 0.67), CARD_W, L.cardH);
          ctx2d.fillStyle = NOTE_COLORS[L.note.color].bg;
          ctx2d.fillRect(0, 0, CARD_W, L.cardH);
          ctx2d.fillStyle = `rgba(255,255,255,${NOTE_TOP_HIGHLIGHT_ALPHA})`;
          ctx2d.fillRect(0, 0, CARD_W, 1);
          if (L.note.mine) {
            ctx2d.strokeStyle = "rgba(255, 234, 168, 0.78)";
            ctx2d.lineWidth = 2;
            ctx2d.strokeRect(1, 1, CARD_W - 2, L.cardH - 2);
          }

          if (entry && entry.page.canvas2d) {
            const sx = entry.u0 * ATLAS_SIZE;
            const sy = entry.v0 * ATLAS_SIZE;
            const sw = (entry.u1 - entry.u0) * ATLAS_SIZE;
            const sh = (entry.v1 - entry.v0) * ATLAS_SIZE;
            ctx2d.drawImage(
              entry.page.canvas2d,
              sx,
              sy,
              sw,
              sh,
              PAD_X - TEXT_BLEED_X,
              PAD_TOP - TEXT_BLEED_Y,
              entry.logicalW,
              entry.logicalH,
            );
          }

          if (L.note.mine) {
            // Warm-gold pinned thumbtack indicator
            ctx2d.fillStyle = "rgba(0,0,0,0.3)";
            ctx2d.beginPath();
            ctx2d.arc(CARD_W * 0.5 + 1.4, 7.2, 5.4, 0, Math.PI * 2);
            ctx2d.fill();
            ctx2d.fillStyle = "#e8bc52";
            ctx2d.beginPath();
            ctx2d.arc(CARD_W * 0.5, 5.0, 5.4, 0, Math.PI * 2);
            ctx2d.fill();
            ctx2d.fillStyle = "rgba(255,255,255,0.85)";
            ctx2d.beginPath();
            ctx2d.arc(CARD_W * 0.5 - 1.7, 3.3, 1.5, 0, Math.PI * 2);
            ctx2d.fill();
          } else {
            // Translucent tape
            ctx2d.fillStyle = `rgba(255,255,255,${NOTE_TAPE.placed.alpha})`;
            ctx2d.fillRect((CARD_W - TAPE_W) * 0.5, TAPE_TOP, TAPE_W, TAPE_H);
          }
          ctx2d.restore();
        }
        ctx2d.restore();
      }

      // Frame-lock the floating [×] delete overlay to the exact card transform drawn this frame
      // (0-frame lag & 0 React re-renders during physics bounce, Stack Peek, or mode morphs).
      const overlayEl = deleteOverlayRef?.current;
      if (overlayEl && lastDeletableId) {
        const DL = layoutById.get(lastDeletableId);
        if (DL) {
          const dElapsed = reduce ? SPRING_SETTLE_S + 1 : (now - DL.bornAt) * 0.001 - DL.entranceDelay;
          const dP = dElapsed >= SPRING_SETTLE_S ? 1 : dElapsed < 0 ? 0 : evalSpring(dElapsed);
          const dScale = (ENTRANCE_INIT_SCALE + ENTRANCE_SCALE_SPAN * dP) * (DL.physScale || 1);
          overlayEl.style.height = `${DL.cardH}px`;
          overlayEl.style.transform = `translate3d(${DL.left}px, ${DL.top}px, 0) rotate(${DL.rotRad}rad) scale(${dScale})`;
        }
      }

      if (gridNeedsRebuild) grid.rebuild(layouts, morphCount > 0);
      renderingNow = false;

      // Keep ticking ONLY while entrance animations, spring physics, or progressive atlas
      // bakes remain. At rest, zero rAF callbacks run (0% CPU).
      if (anyAnimating || (pendingBake && !cameraAnimating)) {
        scheduleRender();
      }
    };

    resize();
    syncNotes();

    // Render synchronously inside the camera rAF tick when animating so WebGL placed notes
    // stay phase-locked to the exact same vsync as DOM overlays (compose draft) and Starfield!
    const onCameraUpdate = () => {
      if (vp.animating.get() === 1 && !renderingNow && !document.hidden) {
        dirty = true;
        if (raf) {
          cancelAnimationFrame(raf);
          raf = 0;
        }
        renderFrame(performance.now());
      } else {
        scheduleRender();
      }
    };
    const unsubCamera = vp.subscribeCamera(onCameraUpdate);

    // --- Pointer hover hit-testing, physics airflow/wall, Stack Peek & click shockwave ---
    let lastTitleNoteId = "";
    let downPt: { x: number; y: number; valid: boolean } | null = null;

    const clearTitle = () => {
      if (lastTitleNoteId) {
        lastTitleNoteId = "";
        container.removeAttribute("title");
      }
    };

    const setFocused = (nextHover: number, nextPin: number) => {
      hoveredIdx = nextHover;
      pinnedIdx = nextPin;
      const pcfg = propsRef.current.config.physics;
      const allowHoverFocus = pcfg.peekEnabled && (pcfg.dodgeMode === "sweep" || pcfg.dodgeForce <= 0);
      const nextFocus = pcfg.peekEnabled ? (pinnedIdx >= 0 ? pinnedIdx : allowHoverFocus ? hoveredIdx : -1) : -1;
      if (nextFocus !== lastFocusedIdx) {
        if (nextFocus >= 0 && pcfg.peekEnabled) {
          wallAudio.playCardPeek();
        }
        lastFocusedIdx = nextFocus;
        updatePeekOffsets(nextFocus);
        lastPhysMs = performance.now();
        scheduleRender();
      }
    };

    // Hit-test active displaced cards first (in case dodge pushed a card across a grid cell edge),
    // then fall back to O(1) SpatialGrid lookup.
    const hitTestSmart = (wx: number, wy: number, includeDeleteCorner: boolean) => {
      if (activeIndices.length > 0 && activeIndices.length <= 80) {
        let best: NoteLayout | null = null;
        for (let k = activeIndices.length - 1; k >= 0; k--) {
          const L = layouts[activeIndices[k]];
          if (!L || wx < L.minX || wx > L.maxX || wy < L.minY || wy > L.maxY) continue;
          const invS = 1 / (L.physScale || 1);
          const dx = (wx - L.cx) * invS;
          const dy = (wy - L.cy) * invS;
          const lx = dx * L.cosR + dy * L.sinR + CARD_HALF;
          const ly = -dx * L.sinR + dy * L.cosR + L.cardH * 0.5;
          const insideCard = lx >= 0 && lx <= CARD_W && ly >= 0 && ly <= L.cardH;
          const insideDelete =
            includeDeleteCorner && lx >= CARD_W - 22 && lx <= CARD_W + 16 && ly >= -16 && ly <= 22;
          if (insideCard || insideDelete) {
            if (!best || L.index > best.index || L.index === lastFocusedIdx) {
              best = L;
              if (L.index === lastFocusedIdx) break;
            }
          }
        }
        if (best) {
          const invS = 1 / (best.physScale || 1);
          const dx = (wx - best.cx) * invS;
          const dy = (wy - best.cy) * invS;
          const lx = dx * best.cosR + dy * best.sinR + CARD_HALF;
          const ly = -dx * best.sinR + dy * best.cosR + best.cardH * 0.5;
          const insideCard = lx >= 0 && lx <= CARD_W && ly >= 0 && ly <= best.cardH;
          const overTime = insideCard && ly >= best.cardH - 36 && lx >= CARD_W - 64;
          return { layout: best, overTime };
        }
      }
      return grid.hitTest(layouts, wx, wy, includeDeleteCorner, lastFocusedIdx);
    };

    const onPointerDown = (e: PointerEvent) => {
      if (e.pointerType === "mouse" && e.button !== 0) return;
      const target = e.target;
      const blocked = target instanceof Element && !!target.closest("[data-no-pan]");
      downPt = { x: e.clientX, y: e.clientY, valid: !blocked };
    };

    const onPointerUp = (e: PointerEvent) => {
      const start = downPt;
      downPt = null;
      if (!start || !start.valid) return;
      if (Math.hypot(e.clientX - start.x, e.clientY - start.y) > 6) return;
      const { reduceMotion: reduce, config: curCfg } = propsRef.current;
      const pcfg = curCfg.physics;

      const wpt = vp.screenToWorld(e.clientX - containerLeft, e.clientY - containerTop);
      const hit = hitTestSmart(wpt.x, wpt.y, false);
      if (hit) {
        // Click a card to toggle pinned Stack-Peek reading focus.
        const idx = hit.layout.index;
        setFocused(hoveredIdx, pinnedIdx === idx ? -1 : idx);
        updateDodgeOffsets(wpt.x, wpt.y, false);
        return;
      }

      // Clicked empty space: release pin + unleash radial shockwave pulse!
      if (pinnedIdx >= 0) setFocused(hoveredIdx, -1);
      if (pcfg.shockwaveForce <= 0 || pcfg.shockwaveRadius <= 0) return;
      wallAudio.playShockwave();
      propsRef.current.onShockwave?.(e.clientX, e.clientY);
      if (reduce) return;

      const radius = pcfg.shockwaveRadius;
      const maxForce = pcfg.shockwaveForce;
      grid.queryRadius(layouts, wpt.x, wpt.y, radius, scratchIndices);
      for (let k = 0; k < scratchIndices.length; k++) {
        const idx = scratchIndices[k];
        const L = layouts[idx];
        const dx = L.cx - wpt.x;
        const dy = L.cy - wpt.y;
        const dist = Math.hypot(dx, dy) + 1;
        if (dist < radius) {
          const falloff = 1 - dist / radius;
          const force = falloff * maxForce;
          L.vx += (dx / dist) * force;
          L.vy += (dy / dist) * force;
          L.vrot += (dx >= 0 ? 1 : -1) * falloff * (maxForce / 280);
          L.vscale += falloff * 1.1;
          wakeIndex(idx);
        }
      }
      lastPhysMs = performance.now();
      scheduleRender();
    };

    const onPointerMove = (e: PointerEvent) => {
      const pcfg = propsRef.current.config.physics;
      if (vp.panning.get() === 1) {
        clearTitle();
        ptr.active = false;
        ptr.hasDir = false;
        ptr.turnEnergy = 0;
        ptr.brushDist = 0;
        clearDodgeOffsets();
        return;
      }
      if (deleteButtonHoveredRef.current) return;
      const target = e.target;
      if (target instanceof Element && target.closest("[data-no-pan]")) {
        clearTitle();
        ptr.active = false;
        ptr.hasDir = false;
        ptr.turnEnergy = 0;
        ptr.brushDist = 0;
        clearDodgeOffsets();
        if (hoveredIdx >= 0) setFocused(-1, pinnedIdx);
        if (lastDeletableId) {
          lastDeletableId = "";
          propsRef.current.onHoverDeletable(null);
        }
        return;
      }

      const sx = e.clientX - containerLeft;
      const sy = e.clientY - containerTop;
      const wpt = vp.screenToWorld(sx, sy);
      const now = performance.now();
      const prevActive = ptr.active;
      const prevSx = ptr.sx;
      const prevSy = ptr.sy;
      const dtMove = Math.max(0.008, Math.min(0.06, (now - ptr.lastMoveMs) / 1000));
      ptr.wx = wpt.x;
      ptr.wy = wpt.y;
      ptr.sx = sx;
      ptr.sy = sy;
      ptr.active = true;
      ptr.lastMoveMs = now;

      // Measure cursor velocity in CSS screen px/s so sweep force, audio dynamics, and focus
      // speed gate behave identically across all 4 modes regardless of camera zoom scale!
      let screenSpeed = 0;
      if (prevActive && !propsRef.current.reduceMotion) {
        const stepDx = sx - prevSx;
        const stepDy = sy - prevSy;
        const stepDist = Math.hypot(stepDx, stepDy);
        const rawSvx = stepDx / dtMove;
        const rawSvy = stepDy / dtMove;
        const rawSpeed = Math.hypot(rawSvx, rawSvy);
        const prevSpeed = Math.hypot(ptr.svx, ptr.svy);
        // Fast attack / gentler release preserves peak flick speed for audio dynamic range.
        const velAlpha = rawSpeed > prevSpeed ? 0.68 : 0.42;
        ptr.svx = ptr.svx * (1 - velAlpha) + rawSvx * velAlpha;
        ptr.svy = ptr.svy * (1 - velAlpha) + rawSvy * velAlpha;
        screenSpeed = Math.hypot(ptr.svx, ptr.svy);

        // Track cursor angular curvature (turning energy + signed CW/CCW direction) for
        // turn-reactive room/hall spatial reverb.
        ptr.turnEnergy *= Math.pow(0.035, dtMove);
        if (stepDist > 3.5 && screenSpeed > 90) {
          const curDirX = stepDx / stepDist;
          const curDirY = stepDy / stepDist;
          if (ptr.hasDir) {
            const cross = ptr.dirX * curDirY - ptr.dirY * curDirX;
            const dot = ptr.dirX * curDirX + ptr.dirY * curDirY;
            const dAngle = Math.atan2(cross, dot);
            const absAngle = Math.abs(dAngle);
            if (absAngle > 0.045) {
              const speedFactor = Math.min(1.25, screenSpeed / 650);
              ptr.turnEnergy = Math.min(1.35, ptr.turnEnergy + absAngle * 0.72 * speedFactor);
              ptr.turnSign = ptr.turnSign * 0.45 + Math.sign(dAngle) * 0.55;
            }
          }
          ptr.dirX = curDirX;
          ptr.dirY = curDirY;
          ptr.hasDir = true;
        }

        // 1) Continuous Cursor Dodge Wall (uniform across free / timeline / color / region)
        updateDodgeOffsets(wpt.x, wpt.y, screenSpeed > 24);
        if (pcfg.dodgeMode === "sweep") {
          window.clearTimeout(dodgeClearTimer);
          dodgeClearTimer = window.setTimeout(clearDodgeOffsets, 180);
        }

        // 2) Velocity Airflow Wake + Paper Vortex Torque (O(k) via SpatialGrid)
        if (screenSpeed > 32 && (pcfg.wakeDrag > 0 || pcfg.wakeSpin > 0)) {
          const wakeR = Math.max(240, pcfg.dodgeRadius);
          grid.queryRadius(layouts, wpt.x, wpt.y, wakeR + 120, scratchIndices);
          let brushedCount = 0;
          const clampedSpeed = Math.min(2600, screenSpeed);
          const vxNorm = ptr.svx / screenSpeed;
          const vyNorm = ptr.svy / screenSpeed;

          for (let k = 0; k < scratchIndices.length; k++) {
            const idx = scratchIndices[k];
            if (idx === pinnedIdx) continue;
            const L = layouts[idx];
            if (L.inMorph || L.flightSoft) continue;
            if (L.note.mine || (lastDeletableId && L.note.id === lastDeletableId)) continue;
            if (pcfg.dodgeMode === "sweep" && idx === hoveredIdx && screenSpeed < pcfg.peekSpeedGate) continue;
            const dx = L.cx - wpt.x;
            const dy = L.cy - wpt.y;
            const dist = Math.hypot(dx, dy);
            if (dist < wakeR && dist > 1) {
              const w = 1 - dist / wakeR;
              const drag = w * clampedSpeed * pcfg.wakeDrag;
              L.vx += vxNorm * drag * dtMove * 18;
              L.vy += vyNorm * drag * dtMove * 18;
              const cross = dx * vyNorm - dy * vxNorm;
              L.vrot += (cross / wakeR) * w * (clampedSpeed / 600) * pcfg.wakeSpin * dtMove * 30;
              wakeIndex(idx);
              brushedCount++;
            }
          }
          if (brushedCount > 0) {
            ptr.brushDist += stepDist;
            // Tight mechanical-notch distance gate (filters tiny tremor while preserving crisp ticks).
            if (ptr.brushDist >= 20) {
              ptr.brushDist = 0;
              const turn01 = Math.min(1, ptr.turnEnergy);
              const panX = viewW > 0 ? Math.max(-1, Math.min(1, (sx / viewW) * 2 - 1)) : 0;
              wallAudio.playCardBrush({
                speedPx: Math.max(screenSpeed, rawSpeed * 0.85),
                turn01,
                turnSign: ptr.turnSign,
                panX,
                cardCount: brushedCount,
              });
            }
            lastPhysMs = now;
            scheduleRender();
          }
        }
        // Keep cursor specular sheen responsive on nearby cards.
        scheduleRender();
      } else if (!propsRef.current.reduceMotion) {
        updateDodgeOffsets(wpt.x, wpt.y, false);
      }

      const hit = hitTestSmart(
        wpt.x,
        wpt.y,
        propsRef.current.canDeleteAny || lastDeletableId !== "",
      );

      if (pcfg.peekEnabled) {
        if (screenSpeed <= pcfg.peekSpeedGate || !hit) {
          setFocused(hit ? hit.layout.index : -1, pinnedIdx);
        }
      } else if (hoveredIdx >= 0 || pinnedIdx >= 0) {
        setFocused(-1, -1);
      }

      if (!hit) {
        clearTitle();
        if (lastDeletableId) {
          lastDeletableId = "";
          propsRef.current.onHoverDeletable(null);
        }
        return;
      }

      const L = hit.layout;
      if (hit.overTime) {
        if (lastTitleNoteId !== L.note.id) {
          lastTitleNoteId = L.note.id;
          container.title = getDtf(propsRef.current.language).format(L.note.createdAt);
        }
      } else {
        clearTitle();
      }

      const deletable = L.note.mine || propsRef.current.canDeleteAny;
      if (deletable) {
        const overlayMissing = deleteOverlayRef ? !deleteOverlayRef.current : true;
        const needsEmit = lastDeletableId !== L.note.id || overlayMissing;
        if (dodgePushX.has(L.index)) {
          dodgePushX.delete(L.index);
          dodgePushY.delete(L.index);
          dodgePushRot.delete(L.index);
          wakeIndex(L.index);
          lastPhysMs = now;
          scheduleRender();
        }
        if (!L.measured) {
          if (measureNoteLayout(L, atlas.getMeasureCtx(), fonts, propsRef.current.language, propsRef.current.anonymousLabel, Date.now())) {
            grid.rebuild(layouts, morphCount > 0);
            scheduleRender();
          }
        }
        if (needsEmit) {
          lastDeletableId = L.note.id;
          const rotDeg = (L.rotRad * 180) / Math.PI;
          propsRef.current.onHoverDeletable({
            note: L.note,
            left: L.left,
            top: L.top,
            cardH: L.cardH,
            rot: rotDeg,
            scale: L.physScale || 1,
          });
        }
      } else if (lastDeletableId) {
        lastDeletableId = "";
        propsRef.current.onHoverDeletable(null);
      }
    };

    const onPointerLeave = () => {
      clearTitle();
      ptr.active = false;
      ptr.hasDir = false;
      ptr.turnEnergy = 0;
      ptr.brushDist = 0;
      window.clearTimeout(dodgeClearTimer);
      clearDodgeOffsets();
      if (hoveredIdx >= 0) setFocused(-1, pinnedIdx);
      scheduleRender();
      if (!deleteButtonHoveredRef.current && lastDeletableId) {
        lastDeletableId = "";
        propsRef.current.onHoverDeletable(null);
      }
    };

    container.addEventListener("pointerdown", onPointerDown, { passive: true });
    container.addEventListener("pointerup", onPointerUp, { passive: true });
    container.addEventListener("pointermove", onPointerMove, { passive: true });
    container.addEventListener("pointerleave", onPointerLeave, { passive: true });

    const onVisibility = () => {
      if (!document.hidden && dirty) scheduleRender();
    };
    document.addEventListener("visibilitychange", onVisibility);

    const onContextLost = (e: Event) => {
      e.preventDefault();
      contextLost = true;
    };
    const onContextRestored = () => {
      contextLost = false;
      if (gl && initWebGLState()) {
        atlas.resetForContextRestore();
        scheduleRender();
      }
    };
    canvas.addEventListener("webglcontextlost", onContextLost);
    canvas.addEventListener("webglcontextrestored", onContextRestored);

    scheduleRender();

    return () => {
      if (raf) cancelAnimationFrame(raf);
      window.clearTimeout(resizeLayoutTimer);
      window.clearTimeout(dodgeClearTimer);
      unsubCamera();
      ro.disconnect();
      container.removeEventListener("pointerdown", onPointerDown);
      container.removeEventListener("pointerup", onPointerUp);
      container.removeEventListener("pointermove", onPointerMove);
      container.removeEventListener("pointerleave", onPointerLeave);
      document.removeEventListener("visibilitychange", onVisibility);
      canvas.removeEventListener("webglcontextlost", onContextLost);
      canvas.removeEventListener("webglcontextrestored", onContextRestored);
      if (typeof document !== "undefined" && document.fonts) {
        document.fonts.removeEventListener("loadingdone", triggerFontRefresh);
      }
      clearTitle();
      atlas.dispose();
      if (gl) {
        if (quadBuf) gl.deleteBuffer(quadBuf);
        if (instBuf) gl.deleteBuffer(instBuf);
        if (prog) gl.deleteProgram(prog);
      }
      syncDataRef.current = null;
      syncModeRef.current = null;
      invalidateTextRef.current = null;
    };
  }, [vp, deleteButtonHoveredRef, deleteOverlayRef, pendingLaunchRef]);

  return (
    <canvas
      ref={canvasRef}
      className="pointer-events-none absolute inset-0 h-full w-full"
      aria-hidden
    />
  );
}
