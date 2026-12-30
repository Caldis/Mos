"use client";

import { motion } from "framer-motion";
import { useCallback, useEffect, useRef } from "react";
import { NOTE_COLORS, WORLD_H, WORLD_W, type WallNote } from "@/app/services/wall";
import type { UseViewport } from "@/app/wall/useViewport";

// Thumbnail of the whole world, bottom-right. Note dots are cached on an offscreen
// canvas whenever the dataset changes, and the viewport frame is composited onto a
// single canvas via demand-driven camera subscriptions — zero DOM dot nodes and
// zero per-frame layout/style recalculations. Click or drag to jump the viewport.
const MM_W = 184;
const MM_H = Math.round((MM_W * WORLD_H) / WORLD_W); // keep world aspect ratio
const SCALE = MM_W / WORLD_W; // world px → minimap px

function drawRoundedRectPath(
  ctx: CanvasRenderingContext2D,
  x: number,
  y: number,
  w: number,
  h: number,
  r: number,
) {
  const rad = Math.max(0, Math.min(r, w / 2, h / 2));
  ctx.beginPath();
  ctx.moveTo(x + rad, y);
  ctx.arcTo(x + w, y, x + w, y + h, rad);
  ctx.arcTo(x + w, y + h, x, y + h, rad);
  ctx.arcTo(x, y + h, x, y, rad);
  ctx.arcTo(x, y, x + w, y, rad);
  ctx.closePath();
}

export function Minimap({
  vp,
  notes,
  viewportSize,
  hidden,
  onInteract,
}: {
  vp: UseViewport;
  notes: WallNote[];
  viewportSize: { w: number; h: number };
  // Tucks the minimap out toward the bottom-right corner while placing a sticky.
  hidden?: boolean;
  // Fired whenever the user navigates via the minimap, so callers can note that
  // the camera was moved.
  onInteract?: () => void;
}) {
  const boxRef = useRef<HTMLDivElement | null>(null);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const dotsCanvasRef = useRef<HTMLCanvasElement | null>(null);
  const vpSizeRef = useRef(viewportSize);
  const scheduleDrawRef = useRef<(() => void) | null>(null);

  // Redraw offscreen note dots only when the notes array changes.
  useEffect(() => {
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    let dotsCanvas = dotsCanvasRef.current;
    if (!dotsCanvas) {
      dotsCanvas = document.createElement("canvas");
      dotsCanvasRef.current = dotsCanvas;
    }
    const pw = Math.round(MM_W * dpr);
    const ph = Math.round(MM_H * dpr);
    if (dotsCanvas.width !== pw || dotsCanvas.height !== ph) {
      dotsCanvas.width = pw;
      dotsCanvas.height = ph;
    }
    const ctx = dotsCanvas.getContext("2d");
    if (!ctx) return;

    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, MM_W, MM_H);

    // Pre-render one crisp 6×6 dot sprite per palette color so drawing thousands of
    // dots in strict oldest→newest Z-order takes <1ms instead of thousands of arc paths.
    const spriteSize = Math.ceil(7 * dpr);
    const halfSprite = spriteSize / (2 * dpr);
    const sprites: Partial<Record<keyof typeof NOTE_COLORS, HTMLCanvasElement>> = {};
    for (const key of Object.keys(NOTE_COLORS) as (keyof typeof NOTE_COLORS)[]) {
      const sc = document.createElement("canvas");
      sc.width = spriteSize;
      sc.height = spriteSize;
      const sctx = sc.getContext("2d");
      if (sctx) {
        sctx.setTransform(dpr, 0, 0, dpr, 0, 0);
        sctx.beginPath();
        sctx.arc(halfSprite, halfSprite, 2.5, 0, Math.PI * 2);
        sctx.fillStyle = NOTE_COLORS[key].bg;
        sctx.fill();
        sctx.lineWidth = 0.5;
        sctx.strokeStyle = "rgba(0,0,0,0.25)";
        sctx.stroke();
      }
      sprites[key] = sc;
    }

    for (let i = 0; i < notes.length; i++) {
      const n = notes[i];
      const sp = sprites[n.color];
      if (!sp) continue;
      ctx.drawImage(sp, n.x * MM_W - halfSprite, n.y * MM_H - halfSprite, halfSprite * 2, halfSprite * 2);
    }
    scheduleDrawRef.current?.();
  }, [notes]);

  // Demand-driven composite of cached dots + current viewport frame.
  useEffect(() => {
    const canvas = canvasRef.current;
    if (!canvas) return;
    const ctx = canvas.getContext("2d");
    if (!ctx) return;

    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    const pw = Math.round(MM_W * dpr);
    const ph = Math.round(MM_H * dpr);
    if (canvas.width !== pw || canvas.height !== ph) {
      canvas.width = pw;
      canvas.height = ph;
    }

    let raf = 0;
    const draw = () => {
      raf = 0;
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      ctx.clearRect(0, 0, MM_W, MM_H);

      const dotsCanvas = dotsCanvasRef.current;
      if (dotsCanvas) {
        ctx.drawImage(dotsCanvas, 0, 0, MM_W, MM_H);
      }

      const { tx, ty, scale } = vp.get();
      const { w: vw, h: vh } = vpSizeRef.current;
      if (!scale || !vw || !vh) return;

      const left = (-tx / scale) * SCALE;
      const top = (-ty / scale) * SCALE;
      const width = (vw / scale) * SCALE;
      const height = (vh / scale) * SCALE;

      // Viewport frame matching original:
      // border: 1.5px solid rgba(255,255,255,0.85), bg rgba(255,255,255,0.10),
      // outer hairline ring rgba(0,0,0,0.35), radius 7px.
      ctx.save();
      drawRoundedRectPath(ctx, left + 0.75, top + 0.75, Math.max(2, width - 1.5), Math.max(2, height - 1.5), 7);
      ctx.fillStyle = "rgba(255,255,255,0.10)";
      ctx.fill();
      ctx.lineWidth = 3;
      ctx.strokeStyle = "rgba(0,0,0,0.35)";
      ctx.stroke();
      ctx.lineWidth = 1.5;
      ctx.strokeStyle = "rgba(255,255,255,0.85)";
      ctx.stroke();
      ctx.restore();
    };

    const schedule = () => {
      if (!raf) raf = requestAnimationFrame(draw);
    };
    scheduleDrawRef.current = schedule;

    const unsub = vp.subscribeCamera(schedule);
    draw();

    return () => {
      if (raf) cancelAnimationFrame(raf);
      unsub();
      scheduleDrawRef.current = null;
    };
  }, [vp]);

  useEffect(() => {
    vpSizeRef.current = viewportSize;
    scheduleDrawRef.current?.();
  }, [viewportSize]);

  const jumpTo = useCallback(
    (clientX: number, clientY: number, animate: boolean) => {
      const rect = boxRef.current?.getBoundingClientRect();
      if (!rect) return;
      onInteract?.();
      // Use the rendered rect (which already reflects the hover scale-down), so the
      // click maps correctly whether the minimap is at 60% or full size.
      const wx = ((clientX - rect.left) / rect.width) * WORLD_W;
      const wy = ((clientY - rect.top) / rect.height) * WORLD_H;
      const s = vp.get().scale;
      const { w: vw, h: vh } = vpSizeRef.current;
      const target = { tx: vw / 2 - wx * s, ty: vh / 2 - wy * s, scale: s };
      if (animate) vp.animateTo(target, { duration: 0.45 });
      else vp.setViewport(target);
    },
    [vp, onInteract],
  );

  const dragging = useRef(false);
  const onPointerDown = useCallback(
    (e: React.PointerEvent) => {
      e.preventDefault();
      dragging.current = true;
      try { boxRef.current?.setPointerCapture(e.pointerId); } catch { /* capture is best-effort */ }
      // A click leaps (animated); a drag is taken over by onPointerMove and tracks
      // the pointer instantly.
      jumpTo(e.clientX, e.clientY, true);
    },
    [jumpTo],
  );
  const onPointerMove = useCallback(
    (e: React.PointerEvent) => {
      if (!dragging.current) return;
      jumpTo(e.clientX, e.clientY, false);
    },
    [jumpTo],
  );
  const onPointerUp = useCallback((e: React.PointerEvent) => {
    dragging.current = false;
    try { boxRef.current?.releasePointerCapture(e.pointerId); } catch { /* ignore */ }
  }, []);

  return (
    <div className="wall-enter-br pointer-events-none absolute bottom-6 right-6 z-40 hidden sm:block">
      <motion.div
        animate={{ x: hidden ? 120 : 0, y: hidden ? 120 : 0, opacity: hidden ? 0 : 1 }}
        transition={{ type: "spring", stiffness: 260, damping: 26 }}
      >
        {/* Idles at 60% to stay out of the way; springs to full size on hover. */}
        <div className="glass pointer-events-auto origin-bottom-right scale-[0.6] rounded-[14px] p-2 shadow-xl transition-transform duration-200 ease-out hover:scale-100">
          <div
            ref={boxRef}
            onPointerDown={onPointerDown}
            onPointerMove={onPointerMove}
            onPointerUp={onPointerUp}
            onPointerCancel={onPointerUp}
            className="relative cursor-pointer overflow-hidden rounded-[8px]"
            style={{
              width: MM_W,
              height: MM_H,
              background: "radial-gradient(120% 120% at 50% 30%, rgba(255,255,255,0.05), rgba(255,255,255,0.02))",
              boxShadow: "inset 0 0 0 1px rgba(255,255,255,0.08)",
              touchAction: "none",
            }}
          >
            <canvas
              ref={canvasRef}
              className="pointer-events-none block h-full w-full"
              aria-hidden
            />
          </div>
        </div>
      </motion.div>
    </div>
  );
}
