"use client";

import { useEffect, useRef } from "react";
import { NOTE_COLORS, type WallNote } from "@/app/services/wall";
import type { UseViewport } from "@/app/wall/useViewport";
import { getDtf } from "./noteFormat";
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
  type FontStacks,
  type NoteLayout,
} from "./noteLayout";

export interface HoveredDeletable {
  note: WallNote;
  left: number;
  top: number;
  cardH: number;
  rot: number;
}

interface NotesCanvasProps {
  vp: UseViewport;
  notes: WallNote[];
  datasetKey: string;
  language: string;
  anonymousLabel: string;
  reduceMotion: boolean;
  canDeleteAny: boolean; // admin mode
  onHoverDeletable: (target: HoveredDeletable | null) => void;
  /** True while the pointer is directly over the floating delete button so hover doesn't clear. */
  deleteButtonHoveredRef: React.MutableRefObject<boolean>;
}

// --- Spring entrance math (exact analytical solution for stiffness=260, damping=22, mass=1) ---
const STAGGER_STEP = 0.04;
const STAGGER_TOTAL = 1.1;
const SPRING_GAMMA = 11; // damping / (2 * mass)
const SPRING_WD = Math.sqrt(260 - 121); // sqrt(k/m - gamma^2) ≈ 11.789826
const SPRING_RATIO = SPRING_GAMMA / SPRING_WD;
const SPRING_SETTLE_S = 0.85;

function evalSpring(t: number): number {
  if (t <= 0) return 0;
  if (t >= SPRING_SETTLE_S) return 1;
  const decay = Math.exp(-SPRING_GAMMA * t);
  const wdt = SPRING_WD * t;
  return 1 - decay * (Math.cos(wdt) + SPRING_RATIO * Math.sin(wdt));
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
attribute vec2 a_textSize;   // rasterized logical (w, h)

uniform vec2 u_resolution;   // viewport CSS px
uniform vec2 u_vpTrans;      // (tx, ty)
uniform float u_vpScale;     // scale
uniform float u_dpr;

varying vec2 v_local;        // card-local world px, top-left = (0,0)
varying vec2 v_cardSize;     // (cardW, cardH)
varying vec3 v_bg;
varying vec4 v_uv;
varying vec2 v_textSize;
varying float v_alpha;
varying float v_texSlot;
varying float v_aa;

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
  v_cardSize = cardSize;
  v_bg = a_bg;
  v_uv = a_uv;
  v_textSize = a_textSize;
  v_alpha = a_xform.z;
  v_texSlot = a_xform.w;
  v_aa = 1.0 / max(0.001, u_vpScale * a_xform.y * u_dpr);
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

varying vec2 v_local;
varying vec2 v_cardSize;
varying vec3 v_bg;
varying vec4 v_uv;
varying vec2 v_textSize;
varying float v_alpha;
varying float v_texSlot;
varying float v_aa;

const float PAD_X = ${PAD_X.toFixed(4)};
const float PAD_TOP = ${PAD_TOP.toFixed(4)};
const float BLEED_X = ${TEXT_BLEED_X.toFixed(4)};
const float BLEED_Y = ${TEXT_BLEED_Y.toFixed(4)};
const float TAPE_W = ${TAPE_W.toFixed(4)};
const float TAPE_H = ${TAPE_H.toFixed(4)};
const float TAPE_TOP = ${TAPE_TOP.toFixed(4)};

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

  // 1. Card drop shadows:
  //    0 12px 26px rgba(0,0,0,0.42)  (sigma = 13)
  //    0  1px  1px rgba(0,0,0,0.18)  (sigma = 0.7)
  float shBig = rectShadow(vec2(0.0, 12.0), vec2(sz.x, sz.y + 12.0), p, 13.0) * 0.42;
  float shSm  = rectShadow(vec2(0.0,  1.0), vec2(sz.x, sz.y +  1.0), p, max(0.7, v_aa)) * 0.18;
  float shA = shBig + shSm * (1.0 - shBig);
  vec4 outCol = vec4(0.0, 0.0, 0.0, shA);

  // 2. Rounded paper body (border-radius: 3px) + 1px top inset highlight + text atlas
  vec2 halfSz = sz * 0.5;
  float cardSd = sdRoundBox(p, halfSz, halfSz, 3.0);
  float cardA = clamp(0.5 - cardSd / v_aa, 0.0, 1.0);
  if (cardA > 0.001) {
    vec3 rgb = v_bg;
    // inset 0 1px 0 rgba(255,255,255,0.26)
    float topHi = clamp((1.0 - p.y) / max(0.8, v_aa) + 0.5, 0.0, 1.0) * step(0.0, p.y);
    rgb = mix(rgb, vec3(1.0), 0.26 * topHi);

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

  // 3. Top translucent tape (width 64k, height 20k, top -10k, radius 2px,
  //    bg rgba(255,255,255,0.13), shadow 0 1px 2px rgba(0,0,0,0.16))
  vec2 tapeLo = vec2((sz.x - TAPE_W) * 0.5, TAPE_TOP);
  vec2 tapeHi = tapeLo + vec2(TAPE_W, TAPE_H);
  if (p.y >= tapeLo.y - 6.0 && p.y <= tapeHi.y + 6.0 && p.x >= tapeLo.x - 6.0 && p.x <= tapeHi.x + 6.0) {
    float tShA = rectShadow(tapeLo + vec2(0.0, 1.0), tapeHi + vec2(0.0, 1.0), p, max(1.0, v_aa)) * 0.16;
    if (tShA > 0.001) outCol = over(vec4(0.0, 0.0, 0.0, tShA), outCol);

    float tapeSd = sdRoundBox(p, (tapeLo + tapeHi) * 0.5, vec2(TAPE_W * 0.5, TAPE_H * 0.5), 2.0);
    float tapeA = clamp(0.5 - tapeSd / v_aa, 0.0, 1.0) * 0.13;
    if (tapeA > 0.001) outCol = over(vec4(vec3(tapeA), tapeA), outCol);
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

// Instance layout: 17 floats = 68 bytes per note instance
//   [0..3]   a_rect     (cx, cy, cardW, cardH)
//   [4..7]   a_xform    (rotRad, animScale, animAlpha, texSlot)
//   [8..10]  a_bg       (r, g, b)
//   [11..14] a_uv       (u0, v0, u1, v1)
//   [15..16] a_textSize (logicalW, logicalH)
const INST_FLOATS = 17;
const INST_STRIDE = INST_FLOATS * 4;

export function NotesCanvas({
  vp,
  notes,
  datasetKey,
  language,
  anonymousLabel,
  reduceMotion,
  canDeleteAny,
  onHoverDeletable,
  deleteButtonHoveredRef,
}: NotesCanvasProps) {
  const canvasRef = useRef<HTMLCanvasElement | null>(null);

  // Latest props in refs so the imperative GPU engine never tears down its context.
  const propsRef = useRef({
    notes,
    datasetKey,
    language,
    anonymousLabel,
    reduceMotion,
    canDeleteAny,
    onHoverDeletable,
  });

  // Engine sync callback populated by the main WebGL/2D effect.
  const syncDataRef = useRef<(() => void) | null>(null);
  const invalidateTextRef = useRef<(() => void) | null>(null);

  useEffect(() => {
    propsRef.current = {
      notes,
      datasetKey,
      language,
      anonymousLabel,
      reduceMotion,
      canDeleteAny,
      onHoverDeletable,
    };
  }, [notes, datasetKey, language, anonymousLabel, reduceMotion, canDeleteAny, onHoverDeletable]);

  useEffect(() => {
    syncDataRef.current?.();
  }, [notes, datasetKey, reduceMotion]);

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

    // Resize tracking
    let viewW = 0;
    let viewH = 0;
    let containerLeft = 0;
    let containerTop = 0;
    let dpr = 1;
    let dirty = true;
    let raf = 0;

    const scheduleRender = () => {
      dirty = true;
      if (!raf && !document.hidden) {
        raf = requestAnimationFrame(renderFrame);
      }
    };

    const resize = () => {
      dpr = Math.min(window.devicePixelRatio || 1, dprCap);
      const r = container.getBoundingClientRect();
      containerLeft = r.left;
      containerTop = r.top;
      viewW = canvas.clientWidth;
      viewH = canvas.clientHeight;
      const pw = Math.max(1, Math.round(viewW * dpr));
      const ph = Math.max(1, Math.round(viewH * dpr));
      if (canvas.width !== pw || canvas.height !== ph) {
        canvas.width = pw;
        canvas.height = ph;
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
      scheduleRender();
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
            // Newly posted or restored single note: play its own immediate entrance spring.
            const L = createNoteLayout(n, i, 0, reduce ? now - 10_000 : now);
            nextLayouts[i] = L;
            nextMap.set(n.id, L);
          }
        }
      }

      layouts = nextLayouts;
      layoutById = nextMap;
      grid.rebuild(layouts);
      scheduleRender();
    };
    syncDataRef.current = syncNotes;

    const invalidateText = () => {
      for (let i = 0; i < layouts.length; i++) layouts[i].measured = false;
      atlas.clearAll();
      scheduleRender();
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
      setInstAttrib(locTextSize, 2, 60);

      if (isGL2) {
        (gl as WebGL2RenderingContext).drawArraysInstanced(gl.TRIANGLES, 0, 6, count);
      } else if (instExt) {
        instExt.drawArraysInstancedANGLE(gl.TRIANGLES, 0, 6, count);
      }
    };

    const renderFrame = (now: number) => {
      raf = 0;
      if (contextLost || !viewW || !viewH) return;
      if (!dirty) return;
      dirty = false;

      frameId++;
      const { tx, ty, scale } = vp.get();
      const { language: lang, anonymousLabel: anon, reduceMotion: reduce } = propsRef.current;

      // Visible world rect padded generously so rotating cards & shadows never pop at screen edges.
      const padWorld = 80 / Math.max(0.1, scale);
      const vMinX = -tx / scale - padWorld;
      const vMinY = -ty / scale - padWorld;
      const vMaxX = (viewW - tx) / scale + padWorld;
      const vMaxY = (viewH - ty) / scale + padWorld;

      grid.queryVisible(layouts, vMinX, vMinY, vMaxX, vMaxY, visibleIndices);

      const effScale = scale * dpr;
      const visCountNow = visibleIndices.length;
      // Adapt max LOD when thousands of notes are simultaneously on screen so atlas
      // pages stay hot and never thrash under extreme crowds.
      let targetTier = effScale > 2.1 ? 2 : effScale > 1.05 ? 1 : 0;
      if (visCountNow > 1200) targetTier = 0;
      else if (visCountNow > 220 && targetTier > 1) targetTier = 1;

      // Progressive per-frame baking budget: generous on first batch frame so visible notes
      // land crisp immediately, tight (4ms) on subsequent frames to stay locked at 60/120fps.
      const bakeBudgetMs = firstFrameForBatch ? 16 : 4.0;
      firstFrameForBatch = false;
      const bakeDeadline = performance.now() + bakeBudgetMs;
      const nowEpoch = Date.now();
      const measureCtx = atlas.getMeasureCtx();
      let gridNeedsRebuild = false;
      let pendingBake = false;
      let anyAnimating = false;

      // Resolve or bake text atlas for a visible note. Once a higher tier is saturated
      // for the current frame, check lower tiers immediately without re-rasterizing or
      // requesting endless follow-up frames.
      const resolveAtlasEntry = (L: NoteLayout): AtlasEntry | null => {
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
          const animScale = 0.7 + 0.3 * p;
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
          const animScale = 0.7 + 0.3 * p;
          const animAlpha = p < 0 ? 0 : p > 1 ? 1 : p;
          const entry = resolveAtlasEntry(L);

          ctx2d.save();
          ctx2d.globalAlpha = animAlpha;
          ctx2d.translate(L.cx, L.cy);
          ctx2d.rotate(L.rotRad);
          if (animScale !== 1) ctx2d.scale(animScale, animScale);
          ctx2d.translate(-CARD_HALF, -L.cardH * 0.5);

          // Lightweight shadow + paper body
          ctx2d.fillStyle = "rgba(0,0,0,0.34)";
          ctx2d.fillRect(0, 8, CARD_W, L.cardH);
          ctx2d.fillStyle = NOTE_COLORS[L.note.color].bg;
          ctx2d.fillRect(0, 0, CARD_W, L.cardH);
          ctx2d.fillStyle = "rgba(255,255,255,0.26)";
          ctx2d.fillRect(0, 0, CARD_W, 1);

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

          // Translucent tape
          ctx2d.fillStyle = "rgba(255,255,255,0.13)";
          ctx2d.fillRect((CARD_W - TAPE_W) * 0.5, TAPE_TOP, TAPE_W, TAPE_H);
          ctx2d.restore();
        }
        ctx2d.restore();
      }

      if (gridNeedsRebuild) grid.rebuild(layouts);

      // Keep ticking ONLY while entrance animations or progressive atlas bakes remain.
      // At rest, zero rAF callbacks run (0% CPU).
      if (anyAnimating || pendingBake) {
        scheduleRender();
      }
    };

    resize();
    syncNotes();

    const unsubCamera = vp.subscribeCamera(scheduleRender);

    // --- Pointer hover hit-testing (timestamp tooltip + mine/admin delete affordance) ---
    let lastTitleNoteId = "";
    let lastDeletableId = "";

    const clearTitle = () => {
      if (lastTitleNoteId) {
        lastTitleNoteId = "";
        container.removeAttribute("title");
      }
    };

    const onPointerMove = (e: PointerEvent) => {
      if (vp.panning.get() === 1) {
        clearTitle();
        return;
      }
      if (deleteButtonHoveredRef.current) return;
      const target = e.target;
      if (target instanceof Element && target.closest("[data-no-pan]")) {
        clearTitle();
        if (lastDeletableId) {
          lastDeletableId = "";
          propsRef.current.onHoverDeletable(null);
        }
        return;
      }

      const wpt = vp.screenToWorld(e.clientX - containerLeft, e.clientY - containerTop);
      const hit = grid.hitTest(layouts, wpt.x, wpt.y, propsRef.current.canDeleteAny || lastDeletableId !== "");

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
        if (lastDeletableId !== L.note.id) {
          lastDeletableId = L.note.id;
          // Ensure exact cardH before placing the delete button overlay
          if (!L.measured) {
            if (measureNoteLayout(L, atlas.getMeasureCtx(), fonts, propsRef.current.language, propsRef.current.anonymousLabel, Date.now())) {
              grid.rebuild(layouts);
              scheduleRender();
            }
          }
          propsRef.current.onHoverDeletable({
            note: L.note,
            left: L.left,
            top: L.top,
            cardH: L.cardH,
            rot: L.note.rot,
          });
        }
      } else if (lastDeletableId) {
        lastDeletableId = "";
        propsRef.current.onHoverDeletable(null);
      }
    };

    const onPointerLeave = () => {
      clearTitle();
      if (!deleteButtonHoveredRef.current && lastDeletableId) {
        lastDeletableId = "";
        propsRef.current.onHoverDeletable(null);
      }
    };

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
      unsubCamera();
      ro.disconnect();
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
      invalidateTextRef.current = null;
    };
  }, [vp, deleteButtonHoveredRef]);

  return (
    <canvas
      ref={canvasRef}
      className="pointer-events-none absolute inset-0 h-full w-full"
      aria-hidden
    />
  );
}
