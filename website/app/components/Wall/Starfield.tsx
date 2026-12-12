"use client";

import { useEffect, useRef } from "react";
import { getDecodedStars } from "./stars";
import type { UseViewport } from "@/app/wall/useViewport";

// Tunables exposed by the on-screen star panel so the look can be compared live.
export interface StarfieldConfig {
  /** Real B-V stellar colour (blue-white → yellow → orange-red) vs flat white. */
  color: boolean;
  /** Diffuse glow along the galactic plane (the Milky Way band). */
  milkyWay: boolean;
  /** Magnitude curve contrast. 1 = linear; >1 makes bright stars pop, dims faint ones. */
  gamma: number;
  /** Fraction of the catalogue drawn, 0..1 (1 = all ~28k; lower = brighter stars only). */
  density: number;
}

export const DEFAULT_STAR_CONFIG: StarfieldConfig = { color: true, milkyWay: false, gamma: 0.8, density: 1 };

const CI_MIN = -0.4;
const CI_MAX = 2.0;
const CI_STEPS = 63;

// B-V colour index → RGB. Realistic stellar hues but gently saturated (real stars read
// near-white with a faint tint).
function buildPaletteRGB(): { css: string[]; rgb: Float32Array } {
  const stops: [number, number, number, number][] = [
    [-0.4, 162, 192, 255], // hot O/B — blue-white
    [0.0, 202, 220, 255], // A — white with a blue cast
    [0.3, 240, 243, 255], // F — white
    [0.58, 255, 247, 240], // G (sun-like) — warm white
    [0.81, 255, 232, 205], // early K — pale gold
    [1.2, 255, 210, 168], // K — orange
    [1.6, 255, 192, 148], // M — orange-red
    [2.0, 255, 174, 132], // coolest — red
  ];
  const css: string[] = [];
  const rgb = new Float32Array((CI_STEPS + 1) * 3);
  for (let i = 0; i <= CI_STEPS; i++) {
    const bv = CI_MIN + (i / CI_STEPS) * (CI_MAX - CI_MIN);
    let s = 0;
    while (s < stops.length - 2 && bv > stops[s + 1][0]) s++;
    const [b0, r0, g0, bl0] = stops[s];
    const [b1, r1, g1, bl1] = stops[s + 1];
    const f = Math.max(0, Math.min(1, (bv - b0) / (b1 - b0)));
    const r = Math.round(r0 + (r1 - r0) * f);
    const g = Math.round(g0 + (g1 - g0) * f);
    const bl = Math.round(bl0 + (bl1 - bl0) * f);
    css.push(`rgb(${r},${g},${bl})`);
    rgb[i * 3] = r / 255;
    rgb[i * 3 + 1] = g / 255;
    rgb[i * 3 + 2] = bl / 255;
  }
  return { css, rgb };
}

// Galactic-plane (b=0) sampled in equatorial coords, matching the star projection
// (x = ra/2π, y = (dec+90)/180). Carries a per-point intensity that peaks toward the
// galactic centre (l≈0, Sagittarius) and fades to the anticentre — like the real band.
function buildGalacticPlane(): { x: number; y: number; w: number }[] {
  const D2R = Math.PI / 180;
  const NGP_dec = 27.128336 * D2R;
  const NGP_ra = 192.859508 * D2R;
  const lNCP = 122.932 * D2R;
  const pts: { x: number; y: number; w: number }[] = [];
  for (let l = 0; l < 360; l += 2.5) {
    const lr = l * D2R;
    const dec = Math.asin(Math.cos(NGP_dec) * Math.cos(lNCP - lr));
    let ra = NGP_ra + Math.atan2(Math.sin(lNCP - lr), -Math.sin(NGP_dec) * Math.cos(lNCP - lr));
    ra = ((ra % (2 * Math.PI)) + 2 * Math.PI) % (2 * Math.PI);
    const intensity = 0.32 + 0.68 * Math.pow((1 + Math.cos(lr)) / 2, 1.6); // bright at centre
    pts.push({ x: ra / (2 * Math.PI), y: (dec / D2R + 90) / 180, w: intensity });
  }
  return pts;
}

const frac = (n: number) => {
  const v = Math.sin(n) * 43758.5453;
  return v - Math.floor(v);
};

// --- WebGL Shaders ----------------------------------------------------------

const STAR_VERT = `
precision highp float;
attribute vec2 a_pos;
attribute vec3 a_star;  // (brightness, speed, phase)
attribute vec3 a_color;

uniform vec2 u_resolution; // CSS px
uniform float u_dpr;
uniform float u_tile;      // CSS px
uniform vec2 u_offset;     // CSS px
uniform float u_time;
uniform float u_gamma;
uniform float u_bMin;
uniform float u_useColor;
uniform float u_maxPointSize;

varying vec3 v_color;
varying vec3 v_glowColor;
varying float v_alpha;
varying float v_sizePx;
varying float v_pointPx;
varying float v_hasGlow;

void main() {
  float b = a_star.x;
  if (b < u_bMin) {
    gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
    gl_PointSize = 0.0;
    return;
  }

  vec2 p = mod(a_pos * u_tile + u_offset, u_tile);
  if (p.x > u_resolution.x + 8.0 || p.y > u_resolution.y + 8.0) {
    gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
    gl_PointSize = 0.0;
    return;
  }

  float bAdj = (u_gamma == 1.0) ? b : pow(max(b, 0.0001), u_gamma);
  float alphaBase = 0.22 + bAdj * 1.05;
  float tw = 0.5 + 0.5 * sin(u_time * a_star.y + a_star.z);
  float a = min(1.0, alphaBase * tw);
  if (a < 0.04) {
    gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
    gl_PointSize = 0.0;
    return;
  }

  float sizeCss = 0.7 + bAdj * 2.6;
  float sizePx = sizeCss * u_dpr;
  float hasGlow = step(0.6, bAdj);
  float padPx = hasGlow * (11.0 * u_dpr);
  float pointPx = min(u_maxPointSize, max(1.0, ceil(sizePx + padPx) + 1.0));

  vec2 clip = (p / u_resolution) * 2.0 - 1.0;
  gl_Position = vec4(clip.x, -clip.y, 0.0, 1.0);
  gl_PointSize = pointPx;

  v_color = mix(vec3(1.0), a_color, u_useColor);
  v_glowColor = mix(vec3(0.667, 0.804, 1.0), a_color, u_useColor);
  v_alpha = a;
  v_sizePx = sizePx;
  v_pointPx = pointPx;
  v_hasGlow = hasGlow;
}
`;

const STAR_FRAG = `
precision highp float;
varying vec3 v_color;
varying vec3 v_glowColor;
varying float v_alpha;
varying float v_sizePx;
varying float v_pointPx;
varying float v_hasGlow;

uniform float u_dpr;

void main() {
  vec2 d = abs(gl_PointCoord - 0.5) * v_pointPx;
  float halfS = v_sizePx * 0.5;
  vec2 edge = clamp(halfS + 0.5 - d, 0.0, 1.0);
  float core = edge.x * edge.y;

  if (v_hasGlow > 0.5) {
    vec2 outD = max(d - halfS, 0.0);
    float dist2 = dot(outD, outD);
    float sigma = 2.0 * u_dpr;
    float halo = 0.58 * exp(-0.5 * dist2 / (sigma * sigma));
    float coreA = core * v_alpha;
    float haloA = halo * v_alpha;
    // Composite core over halo in premultiplied alpha
    vec3 rgb = v_color * coreA + v_glowColor * haloA * (1.0 - coreA);
    float outA = coreA + haloA * (1.0 - coreA);
    if (outA < 0.002) discard;
    gl_FragColor = vec4(rgb, outA);
  } else {
    float outA = core * v_alpha;
    if (outA < 0.002) discard;
    gl_FragColor = vec4(v_color * outA, outA);
  }
}
`;

const MW_VERT = `
precision highp float;
attribute vec3 a_blob;   // (x, y, weight)
attribute vec2 a_corner; // (-1..1, -1..1)

uniform vec2 u_resolution;
uniform float u_tile;
uniform vec2 u_offset;

varying vec2 v_local;
varying float v_weight;

void main() {
  float R = u_tile * 0.055;
  vec2 center = mod(a_blob.xy * u_tile + u_offset, u_tile);
  if (center.x < -R || center.x > u_resolution.x + R || center.y < -R || center.y > u_resolution.y + R) {
    gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
    v_local = vec2(2.0);
    v_weight = 0.0;
    return;
  }
  vec2 pos = center + a_corner * R;
  vec2 clip = (pos / u_resolution) * 2.0 - 1.0;
  gl_Position = vec4(clip.x, -clip.y, 0.0, 1.0);
  v_local = a_corner;
  v_weight = a_blob.z;
}
`;

const MW_FRAG = `
precision highp float;
varying vec2 v_local;
varying float v_weight;

void main() {
  float r = length(v_local);
  if (r >= 1.0) discard;
  float a = (1.0 - r) * 0.035 * v_weight;
  // Near-neutral, a hair cool: rgb(216,214,224)
  gl_FragColor = vec4(vec3(0.847, 0.839, 0.878) * a, a);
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

function linkProgram(gl: WebGLRenderingContext, vertSrc: string, fragSrc: string): WebGLProgram | null {
  const vs = compileShader(gl, gl.VERTEX_SHADER, vertSrc);
  const fs = compileShader(gl, gl.FRAGMENT_SHADER, fragSrc);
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

export function Starfield({ vp, config = DEFAULT_STAR_CONFIG }: { vp: UseViewport; config?: StarfieldConfig }) {
  const ref = useRef<HTMLCanvasElement | null>(null);
  // Panel changes flow through this ref so toggling a setting takes effect on the next
  // frame without tearing down the rAF loop / rebuilding GPU buffers.
  const cfgRef = useRef(config);
  useEffect(() => {
    cfgRef.current = config;
  }, [config]);

  useEffect(() => {
    const canvas = ref.current;
    if (!canvas) return;

    const coarse = typeof window !== "undefined" && !!window.matchMedia?.("(pointer: coarse)").matches;
    const STEP = coarse ? 2 : 1; // phones draw a subset of the catalogue
    const dprCap = coarse ? 1.5 : 2;

    const decoded = getDecodedStars();
    const { css: paletteCss, rgb: paletteRgb } = buildPaletteRGB();
    const plane = buildGalacticPlane();

    // Try WebGL first (1 GPU draw call for all 28k stars, <0.05ms CPU/frame);
    // fall back cleanly to Canvas 2D when WebGL is unavailable.
    const glOpts: WebGLContextAttributes = {
      alpha: true,
      antialias: false,
      depth: false,
      stencil: false,
      premultipliedAlpha: true,
      preserveDrawingBuffer: false,
      powerPreference: "high-performance",
    };
    const gl =
      (canvas.getContext("webgl2", glOpts) as WebGLRenderingContext | null) ||
      (canvas.getContext("webgl", glOpts) as WebGLRenderingContext | null);

    if (gl) {
      return setupWebGLStarfield(canvas, gl, vp, cfgRef, decoded, paletteRgb, plane, STEP, dprCap);
    }

    const ctx = canvas.getContext("2d", { desynchronized: true });
    if (!ctx) return;
    return setupCanvas2DStarfield(canvas, ctx, vp, cfgRef, decoded, paletteCss, plane, STEP, dprCap);
  }, [vp]);

  return <canvas ref={ref} className="wall-stars-in pointer-events-none absolute inset-0 h-full w-full" aria-hidden />;
}

function setupWebGLStarfield(
  canvas: HTMLCanvasElement,
  gl: WebGLRenderingContext,
  vp: UseViewport,
  cfgRef: React.MutableRefObject<StarfieldConfig>,
  decoded: ReturnType<typeof getDecodedStars>,
  paletteRgb: Float32Array,
  plane: { x: number; y: number; w: number }[],
  STEP: number,
  dprCap: number,
) {
  let starProg: WebGLProgram | null = null;
  let mwProg: WebGLProgram | null = null;
  let starBuf: WebGLBuffer | null = null;
  let mwBuf: WebGLBuffer | null = null;
  let starVertexCount = 0;
  let mwVertexCount = 0;
  let maxPointSize = 64;
  let contextLost = false;

  // Attribute & uniform locations
  let locStarPos = -1, locStarAttr = -1, locStarColor = -1;
  let uStarRes: WebGLUniformLocation | null = null;
  let uStarDpr: WebGLUniformLocation | null = null;
  let uStarTile: WebGLUniformLocation | null = null;
  let uStarOff: WebGLUniformLocation | null = null;
  let uStarTime: WebGLUniformLocation | null = null;
  let uStarGamma: WebGLUniformLocation | null = null;
  let uStarBMin: WebGLUniformLocation | null = null;
  let uStarUseColor: WebGLUniformLocation | null = null;
  let uStarMaxPt: WebGLUniformLocation | null = null;

  let locMwBlob = -1, locMwCorner = -1;
  let uMwRes: WebGLUniformLocation | null = null;
  let uMwTile: WebGLUniformLocation | null = null;
  let uMwOff: WebGLUniformLocation | null = null;

  // Build CPU-side static vertex arrays once so context-restore can re-upload instantly.
  const N = decoded.count;
  const starCount = Math.ceil(N / STEP);
  const STAR_FLOATS = 8; // x, y, b, speed, phase, r, g, b
  const starVerts = new Float32Array(starCount * STAR_FLOATS);
  let vi = 0;
  for (let i = 0; i < N; i += STEP) {
    const sx = decoded.x[i];
    const sy = decoded.y[i];
    const sb = decoded.b[i];
    const ci = decoded.c[i] * 3;
    starVerts[vi] = sx;
    starVerts[vi + 1] = sy;
    starVerts[vi + 2] = sb;
    starVerts[vi + 3] = 0.5 + frac(i * 4.1414) * 1.9;
    starVerts[vi + 4] = frac(i * 12.9898 + sx * 78.233) * Math.PI * 2;
    starVerts[vi + 5] = paletteRgb[ci];
    starVerts[vi + 6] = paletteRgb[ci + 1];
    starVerts[vi + 7] = paletteRgb[ci + 2];
    vi += STAR_FLOATS;
  }
  starVertexCount = vi / STAR_FLOATS;

  const visiblePlane = plane.filter((p) => p.w >= 0.33);
  const corners = [
    [-1, -1], [1, -1], [-1, 1],
    [-1, 1], [1, -1], [1, 1],
  ];
  const MW_FLOATS = 5; // x, y, w, cx, cy
  const mwVerts = new Float32Array(visiblePlane.length * 6 * MW_FLOATS);
  let mi = 0;
  for (let i = 0; i < visiblePlane.length; i++) {
    const p = visiblePlane[i];
    for (let k = 0; k < 6; k++) {
      mwVerts[mi] = p.x;
      mwVerts[mi + 1] = p.y;
      mwVerts[mi + 2] = p.w;
      mwVerts[mi + 3] = corners[k][0];
      mwVerts[mi + 4] = corners[k][1];
      mi += MW_FLOATS;
    }
  }
  mwVertexCount = visiblePlane.length * 6;

  const initGL = () => {
    starProg = linkProgram(gl, STAR_VERT, STAR_FRAG);
    mwProg = linkProgram(gl, MW_VERT, MW_FRAG);
    if (!starProg || !mwProg) return false;

    const ptRange = gl.getParameter(gl.ALIASED_POINT_SIZE_RANGE) as Float32Array | null;
    maxPointSize = ptRange && ptRange[1] ? ptRange[1] : 64;

    locStarPos = gl.getAttribLocation(starProg, "a_pos");
    locStarAttr = gl.getAttribLocation(starProg, "a_star");
    locStarColor = gl.getAttribLocation(starProg, "a_color");
    uStarRes = gl.getUniformLocation(starProg, "u_resolution");
    uStarDpr = gl.getUniformLocation(starProg, "u_dpr");
    uStarTile = gl.getUniformLocation(starProg, "u_tile");
    uStarOff = gl.getUniformLocation(starProg, "u_offset");
    uStarTime = gl.getUniformLocation(starProg, "u_time");
    uStarGamma = gl.getUniformLocation(starProg, "u_gamma");
    uStarBMin = gl.getUniformLocation(starProg, "u_bMin");
    uStarUseColor = gl.getUniformLocation(starProg, "u_useColor");
    uStarMaxPt = gl.getUniformLocation(starProg, "u_maxPointSize");

    locMwBlob = gl.getAttribLocation(mwProg, "a_blob");
    locMwCorner = gl.getAttribLocation(mwProg, "a_corner");
    uMwRes = gl.getUniformLocation(mwProg, "u_resolution");
    uMwTile = gl.getUniformLocation(mwProg, "u_tile");
    uMwOff = gl.getUniformLocation(mwProg, "u_offset");

    starBuf = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, starBuf);
    gl.bufferData(gl.ARRAY_BUFFER, starVerts, gl.STATIC_DRAW);

    mwBuf = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, mwBuf);
    gl.bufferData(gl.ARRAY_BUFFER, mwVerts, gl.STATIC_DRAW);

    gl.disable(gl.DEPTH_TEST);
    gl.enable(gl.BLEND);
    gl.clearColor(0, 0, 0, 0);
    return true;
  };

  if (!initGL()) {
    return () => {};
  }

  let w = 0;
  let h = 0;
  let pendingPw = 1;
  let pendingPh = 1;
  let sizeDirty = false;
  let dpr = 1;
  let baseTile = 1;
  // Never mutate canvas.width/height inside ResizeObserver: resizing wipes the WebGL
  // drawing buffer immediately before the next rAF paints, causing black resize flashes.
  // Apply pending dimensions atomically right before drawing inside `draw()`.
  const resize = () => {
    dpr = Math.min(window.devicePixelRatio || 1, dprCap);
    w = canvas.clientWidth;
    h = canvas.clientHeight;
    pendingPw = Math.max(1, Math.round(w * dpr));
    pendingPh = Math.max(1, Math.round(h * dpr));
    if (canvas.width !== pendingPw || canvas.height !== pendingPh) {
      sizeDirty = true;
    }
    baseTile = Math.max(w, h) * 1.6;
  };
  const ro = new ResizeObserver(resize);
  ro.observe(canvas);
  resize();

  const onLost = (e: Event) => {
    e.preventDefault();
    contextLost = true;
  };
  const onRestored = () => {
    contextLost = false;
    initGL();
    lastDraw = 0;
  };
  canvas.addEventListener("webglcontextlost", onLost);
  canvas.addEventListener("webglcontextrestored", onRestored);

  let raf = 0;
  let startT = 0;
  let lastDraw = 0;
  let prevOffX = NaN;
  let prevOffY = NaN;
  let prevScale = NaN;
  let prevCfg = cfgRef.current;

  const draw = (now: number) => {
    raf = requestAnimationFrame(draw);
    if (contextLost || !w || !h || !starProg || !mwProg) return;
    if (!startT) startT = now;

    const cfg = cfgRef.current;
    const sScale = vp.starScale.get();
    const offX = vp.starOffX.get();
    const offY = vp.starOffY.get();
    const moving = offX !== prevOffX || offY !== prevOffY || sScale !== prevScale || cfg !== prevCfg || sizeDirty;
    // WebGL starfield draws in <0.2ms on GPU: render at full 60/120fps during ALL motion
    // (including programmatic camera follows & window resize) and drop to ~30fps only when idle.
    if (!moving && now - lastDraw < 32) return;
    if (sizeDirty) {
      canvas.width = pendingPw;
      canvas.height = pendingPh;
      sizeDirty = false;
    }
    lastDraw = now;
    prevOffX = offX;
    prevOffY = offY;
    prevScale = sScale;
    prevCfg = cfg;

    const t = (now - startT) / 1000;
    const tile = baseTile * sScale;

    gl.viewport(0, 0, canvas.width, canvas.height);
    gl.clear(gl.COLOR_BUFFER_BIT);

    // 1. Optional Milky Way band (additive blend under stars)
    if (cfg.milkyWay && mwVertexCount > 0) {
      gl.useProgram(mwProg);
      gl.blendFunc(gl.ONE, gl.ONE);
      gl.uniform2f(uMwRes, w, h);
      gl.uniform1f(uMwTile, tile);
      gl.uniform2f(uMwOff, offX, offY);
      gl.bindBuffer(gl.ARRAY_BUFFER, mwBuf);
      const stride = MW_FLOATS * 4;
      gl.enableVertexAttribArray(locMwBlob);
      gl.vertexAttribPointer(locMwBlob, 3, gl.FLOAT, false, stride, 0);
      gl.enableVertexAttribArray(locMwCorner);
      gl.vertexAttribPointer(locMwCorner, 2, gl.FLOAT, false, stride, 12);
      gl.drawArrays(gl.TRIANGLES, 0, mwVertexCount);
      gl.disableVertexAttribArray(locMwBlob);
      gl.disableVertexAttribArray(locMwCorner);
    }

    // 2. All stars in one GPU draw call
    gl.useProgram(starProg);
    gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
    gl.uniform2f(uStarRes, w, h);
    gl.uniform1f(uStarDpr, dpr);
    gl.uniform1f(uStarTile, tile);
    gl.uniform2f(uStarOff, offX, offY);
    gl.uniform1f(uStarTime, t);
    gl.uniform1f(uStarGamma, cfg.gamma);
    gl.uniform1f(uStarBMin, (1 - cfg.density) * 0.28);
    gl.uniform1f(uStarUseColor, cfg.color ? 1 : 0);
    gl.uniform1f(uStarMaxPt, maxPointSize);

    gl.bindBuffer(gl.ARRAY_BUFFER, starBuf);
    const stride = STAR_FLOATS * 4;
    gl.enableVertexAttribArray(locStarPos);
    gl.vertexAttribPointer(locStarPos, 2, gl.FLOAT, false, stride, 0);
    gl.enableVertexAttribArray(locStarAttr);
    gl.vertexAttribPointer(locStarAttr, 3, gl.FLOAT, false, stride, 8);
    gl.enableVertexAttribArray(locStarColor);
    gl.vertexAttribPointer(locStarColor, 3, gl.FLOAT, false, stride, 20);
    gl.drawArrays(gl.POINTS, 0, starVertexCount);
    gl.disableVertexAttribArray(locStarPos);
    gl.disableVertexAttribArray(locStarAttr);
    gl.disableVertexAttribArray(locStarColor);
  };
  raf = requestAnimationFrame(draw);

  const onVisibility = () => {
    if (document.hidden) {
      if (raf) {
        cancelAnimationFrame(raf);
        raf = 0;
      }
    } else if (!raf) {
      lastDraw = 0;
      raf = requestAnimationFrame(draw);
    }
  };
  document.addEventListener("visibilitychange", onVisibility);

  return () => {
    if (raf) cancelAnimationFrame(raf);
    document.removeEventListener("visibilitychange", onVisibility);
    canvas.removeEventListener("webglcontextlost", onLost);
    canvas.removeEventListener("webglcontextrestored", onRestored);
    ro.disconnect();
    if (starBuf) gl.deleteBuffer(starBuf);
    if (mwBuf) gl.deleteBuffer(mwBuf);
    if (starProg) gl.deleteProgram(starProg);
    if (mwProg) gl.deleteProgram(mwProg);
  };
}

// Canvas 2D fallback when WebGL is unavailable.
function setupCanvas2DStarfield(
  canvas: HTMLCanvasElement,
  ctx: CanvasRenderingContext2D,
  vp: UseViewport,
  cfgRef: React.MutableRefObject<StarfieldConfig>,
  decoded: ReturnType<typeof getDecodedStars>,
  palette: string[],
  plane: { x: number; y: number; w: number }[],
  STEP: number,
  dprCap: number,
) {
  const N = decoded.count;
  const BUCKETS = CI_STEPS + 1;
  const STRIDE = 6;
  let starData = new Float32Array(0);
  const bucketStart = new Int32Array(BUCKETS + 1);
  const glowEnd = new Int32Array(BUCKETS);
  let builtKey = "";

  const ensureBuilt = (cfg: StarfieldConfig) => {
    const key = `${cfg.gamma}|${cfg.density}`;
    if (key === builtKey) return;
    builtKey = key;
    const g = cfg.gamma;
    const bMin = (1 - cfg.density) * 0.28;
    const counts = new Int32Array(BUCKETS);
    const glowCounts = new Int32Array(BUCKETS);
    for (let i = 0; i < N; i += STEP) {
      const sb = decoded.b[i];
      if (sb < bMin) continue;
      const sc = decoded.c[i];
      counts[sc]++;
      const bAdj = g === 1 ? sb : Math.pow(sb, g);
      if (bAdj > 0.6) glowCounts[sc]++;
    }
    let total = 0;
    for (let c = 0; c < BUCKETS; c++) {
      bucketStart[c] = total;
      glowEnd[c] = total + glowCounts[c];
      total += counts[c];
    }
    bucketStart[BUCKETS] = total;
    starData = new Float32Array(total * STRIDE);
    const glowCursor = Int32Array.from(bucketStart.subarray(0, BUCKETS));
    const plainCursor = Int32Array.from(glowEnd);
    for (let i = 0; i < N; i += STEP) {
      const sb = decoded.b[i];
      if (sb < bMin) continue;
      const sc = decoded.c[i];
      const sx = decoded.x[i];
      const sy = decoded.y[i];
      const bAdj = g === 1 ? sb : Math.pow(sb, g);
      const at = bAdj > 0.6 ? glowCursor[sc]++ : plainCursor[sc]++;
      const p = at * STRIDE;
      starData[p] = sx;
      starData[p + 1] = sy;
      starData[p + 2] = 0.7 + bAdj * 2.6;
      starData[p + 3] = 0.22 + bAdj * 1.05;
      starData[p + 4] = 0.5 + frac(i * 4.1414) * 1.9;
      starData[p + 5] = frac(i * 12.9898 + sx * 78.233) * Math.PI * 2;
    }
  };

  const SIN_N = 1024;
  const SIN_MASK = SIN_N - 1;
  const SIN_INV = SIN_N / (Math.PI * 2);
  const SIN_LUT = new Float32Array(SIN_N);
  for (let i = 0; i < SIN_N; i++) SIN_LUT[i] = Math.sin((i / SIN_N) * Math.PI * 2);

  let w = 0;
  let h = 0;
  let pendingPw = 1;
  let pendingPh = 1;
  let sizeDirty = false;
  let dpr = 1;
  let baseTile = 1;
  const resize = () => {
    dpr = Math.min(window.devicePixelRatio || 1, dprCap);
    w = canvas.clientWidth;
    h = canvas.clientHeight;
    pendingPw = Math.max(1, Math.round(w * dpr));
    pendingPh = Math.max(1, Math.round(h * dpr));
    if (canvas.width !== pendingPw || canvas.height !== pendingPh) {
      sizeDirty = true;
    }
    baseTile = Math.max(w, h) * 1.6;
  };
  const ro = new ResizeObserver(resize);
  ro.observe(canvas);
  resize();

  let raf = 0;
  let startT = 0;
  let lastDraw = 0;
  let prevOffX = NaN;
  let prevOffY = NaN;
  let prevScale = NaN;
  let prevCfg = cfgRef.current;

  const draw = (now: number) => {
    raf = requestAnimationFrame(draw);
    if (!startT) startT = now;
    const cfg = cfgRef.current;
    const sScale = vp.starScale.get();
    const offX = vp.starOffX.get();
    const offY = vp.starOffY.get();
    const moving = offX !== prevOffX || offY !== prevOffY || sScale !== prevScale || cfg !== prevCfg || sizeDirty;
    const eased = vp.animating.get() === 1;
    if ((!moving || (eased && !sizeDirty)) && now - lastDraw < 32) return;
    if (sizeDirty) {
      canvas.width = pendingPw;
      canvas.height = pendingPh;
      sizeDirty = false;
    }
    lastDraw = now;
    prevOffX = offX;
    prevOffY = offY;
    prevScale = sScale;
    prevCfg = cfg;

    const t = (now - startT) / 1000;
    const tile = baseTile * sScale;
    const useColor = cfg.color;

    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);

    if (cfg.milkyWay) {
      const R = tile * 0.055;
      ctx.globalCompositeOperation = "lighter";
      for (let i = 0; i < plane.length; i++) {
        const p = plane[i];
        if (p.w < 0.33) continue;
        const mx = (((p.x * tile + offX) % tile) + tile) % tile;
        if (mx < -R || mx > w + R) continue;
        const my = (((p.y * tile + offY) % tile) + tile) % tile;
        if (my < -R || my > h + R) continue;
        const grad = ctx.createRadialGradient(mx, my, 0, mx, my, R);
        const al = 0.035 * p.w;
        grad.addColorStop(0, `rgba(216,214,224,${al})`);
        grad.addColorStop(1, "rgba(216,214,224,0)");
        ctx.fillStyle = grad;
        ctx.fillRect(mx - R, my - R, R * 2, R * 2);
      }
      ctx.globalCompositeOperation = "source-over";
    }

    ensureBuilt(cfg);
    if (!useColor) ctx.fillStyle = "#ffffff";
    const wLim = w + 3;
    const hLim = h + 3;
    for (let c = 0; c < BUCKETS; c++) {
      const start = bucketStart[c];
      const end = bucketStart[c + 1];
      if (start === end) continue;
      if (useColor) ctx.fillStyle = palette[c];
      const gEnd = glowEnd[c];
      for (let seg = 0; seg < 2; seg++) {
        const s0 = seg === 0 ? start : gEnd;
        const s1 = seg === 0 ? gEnd : end;
        if (s0 === s1) continue;
        let p = s0 * STRIDE;
        for (let j = s0; j < s1; j++, p += STRIDE) {
          let px = (starData[p] * tile + offX) % tile;
          if (px < 0) px += tile;
          if (px > wLim) continue;
          let py = (starData[p + 1] * tile + offY) % tile;
          if (py < 0) py += tile;
          if (py > hLim) continue;
          const tw = 0.5 + 0.5 * SIN_LUT[((t * starData[p + 4] + starData[p + 5]) * SIN_INV) & SIN_MASK];
          const a = Math.min(1, starData[p + 3] * tw);
          if (a < 0.04) continue;
          const size = starData[p + 2];
          if (seg === 0) {
            ctx.globalAlpha = a * 0.25;
            ctx.fillRect(px - size * 1.4, py - size * 1.4, size * 2.8, size * 2.8);
          }
          ctx.globalAlpha = a;
          ctx.fillRect(px - size / 2, py - size / 2, size, size);
        }
      }
    }
    ctx.globalAlpha = 1;
  };
  raf = requestAnimationFrame(draw);

  const onVisibility = () => {
    if (document.hidden) {
      if (raf) {
        cancelAnimationFrame(raf);
        raf = 0;
      }
    } else if (!raf) {
      lastDraw = 0;
      raf = requestAnimationFrame(draw);
    }
  };
  document.addEventListener("visibilitychange", onVisibility);

  return () => {
    if (raf) cancelAnimationFrame(raf);
    document.removeEventListener("visibilitychange", onVisibility);
    ro.disconnect();
  };
}
