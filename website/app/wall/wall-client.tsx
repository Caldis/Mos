"use client";

import {
  AnimatePresence,
  motion,
  useMotionValue,
  useMotionValueEvent,
  useSpring,
  useTransform,
  useVelocity,
} from "framer-motion";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { StickyNote } from "@/app/components/Wall/StickyNote";
import { Magnetic } from "@/app/components/Magnetic/Magnetic";
import { Minimap } from "@/app/components/Wall/Minimap";
import {
  NotesCanvas,
  type HoveredDeletable,
  type ModeLayoutEvent,
  type NoteLaunchedEvent,
  type PendingLaunch,
} from "@/app/components/Wall/NotesCanvas";
import { CARD_W } from "@/app/components/Wall/noteLayout";
import { NOTE_RADIUS } from "@/app/components/Wall/noteSpec";
import { Starfield, DEFAULT_STAR_CONFIG, type StarfieldConfig } from "@/app/components/Wall/Starfield";
import { StarPanel } from "@/app/components/Wall/StarPanel";
import { WallTuningPanel } from "@/app/components/Wall/WallTuningPanel";
import { WallReview } from "@/app/components/Wall/WallReview";
import { WALL_TURNSTILE_ENABLED } from "@/app/components/Wall/TurnstileWidget";
import {
  WALL_MODE_KEYS,
  isStructuredMode,
  type LayoutZone,
  type TimelineTick,
  type WallMode,
} from "@/app/components/Wall/wallModes";
import {
  DEFAULT_WALL_CONFIG,
  cloneWallConfig,
  type WallConfig,
} from "@/app/components/Wall/wallConfig";
import { wallAudio } from "@/app/components/Wall/wallAudio";
import { useHydratedReducedMotion } from "@/app/hooks/useHydratedReducedMotion";
import { useWallAdmin } from "@/app/hooks/useWallAdmin";
import { useI18n } from "@/app/i18n/context";
import { format } from "@/app/i18n/format";
import { notesBounds, useViewport, type UseViewport, type Viewport, type WorldRect } from "@/app/wall/useViewport";
import {
  FIT_MAX_SCALE,
  NOTE_COLOR_KEYS,
  NOTE_COLORS,
  NOTE_SIZE,
  WORLD_H,
  WORLD_NOTE_SIZE,
  WORLD_W,
  clampToWorld,
  deleteNote,
  hideAllFlagged,
  postNote,
  restoreNote,
  rotFromId,
  sparsestSpot,
  useAdminNotes,
  useWallNotes,
  worldBounds,
  type NoteColor,
  type SafeArea,
} from "@/app/services/wall";

interface Draft {
  id: string;
  name: string;
  body: string;
  color: NoteColor;
  // World coords (0..1 of WORLD_W/H), like a placed note.
  x: number;
  y: number;
  rot: number;
  createdAt: number;
  mine: boolean;
}

const HALF = NOTE_SIZE / 2;
function randRot(): number {
  return Math.round((Math.random() * 8 - 4) * 10) / 10;
}

// Chrome that overlaps the viewport edges, kept clear when fitting/placing so a
// note never lands hidden under the header or tray.
const FIT_INSETS = { top: 76, right: 28, bottom: 128, left: 28 };
// Don't fit below this — keeps note text legible; a sprawling board overflows and
// is explored by panning / the minimap instead of being shrunk to mush.
const FIT_MIN_READABLE = 0.75;
// When a draft is placed, lean in to at least this zoom so it's comfortably
// editable even if the board was zoomed way out.
const DRAFT_FOCUS_SCALE = 0.95;

export function WallClient() {
  const { t, language } = useI18n();
  const { admin } = useWallAdmin();
  const reduceMotion = useHydratedReducedMotion();
  // Debug-only: render the live production wall (read-only) instead of local seed.
  // Off by default so e2e runs never touch real notes; toggled via the dev pill.
  const isDev = process.env.NODE_ENV === "development";
  const [liveDebug, setLiveDebug] = useState(false);
  // Diagnostic: ?plain drops the starfield backdrop, to isolate its GPU/CPU cost when
  // chasing a mobile-Safari crash. Read after mount to avoid a hydration mismatch.
  const [plain, setPlain] = useState(false);
  useEffect(() => { setPlain(new URLSearchParams(window.location.search).has("plain")); }, []);
  // Live-tunable starfield look (real colour / Milky Way / magnitude curve / density).
  const [starCfg, setStarCfg] = useState<StarfieldConfig>(DEFAULT_STAR_CONFIG);
  const [wallCfg, setWallCfg] = useState<WallConfig>(() => cloneWallConfig(DEFAULT_WALL_CONFIG));
  const wallCfgRef = useRef(wallCfg);
  useEffect(() => {
    wallCfgRef.current = wallCfg;
    wallAudio.setVolume(wallCfg.visual.soundVolume);
    wallAudio.setBrushParams(wallCfg.visual.brushSpeedCap, wallCfg.visual.turnReverb);
  }, [wallCfg]);

  const [mode, setMode] = useState<WallMode>("free");
  const modeRef = useRef<WallMode>("free");
  const datasetFlipPendingRef = useRef(false);
  const [zones, setZones] = useState<LayoutZone[]>([]);
  const [timelineTicks, setTimelineTicks] = useState<TimelineTick[]>([]);
  const contentBoundsRef = useRef<WorldRect | null>(null);
  // Read persisted sound preference after mount so SSR and initial client render match.
  const [soundEnabled, setSoundEnabled] = useState(true);
  useEffect(() => {
    setSoundEnabled(wallAudio.isEnabled());
  }, []);
  const [ripples, setRipples] = useState<{ id: number; x: number; y: number }[]>([]);
  const rippleIdRef = useRef(0);
  const auraRef = useRef<HTMLDivElement | null>(null);
  const pendingLaunchRef = useRef<PendingLaunch | null>(null);
  const { data: notes, mutate, isLoading } = useWallNotes(liveDebug);
  const { data: adminNotes, mutate: mutateAdmin, isLoading: adminLoading } = useAdminNotes(admin);

  // Drop-focus undo: the viewport saved just before a place-focus, and whether the
  // user has moved the camera since (so cancelling an untouched draft glides back).
  const savedViewportRef = useRef<Viewport | null>(null);
  const cameraMovedRef = useRef(false);
  const focusTimerRef = useRef(0);

  const vp = useViewport({
    onUserInteract: () => {
      cameraMovedRef.current = true;
    },
  });
  const canvasRef = vp.containerRef;

  // Keep wheel scroll gain synced in real time when debugging timeline settings.
  useEffect(() => {
    vp.setWheelPanMode(mode === "timeline", wallCfg.timeline.wheelScrollGain);
  }, [vp, mode, wallCfg.timeline.wheelScrollGain]);

  // Zero-render compositor cursor field halo so the invisible pointer-wall / airflow
  // force field has a subtle, immediate visual presence.
  useEffect(() => {
    const aura = auraRef.current;
    const container = canvasRef.current;
    if (!aura || !container) return;
    const targetOpacity = wallCfg.visual.auraOpacity;
    if (reduceMotion || targetOpacity <= 0.001) {
      aura.style.opacity = "0";
      return;
    }
    const onMove = (e: PointerEvent) => {
      if (e.pointerType !== "mouse" || vp.panning.get() === 1) {
        aura.style.opacity = "0";
        return;
      }
      const target = e.target;
      if (target instanceof Element && target.closest("[data-no-pan]")) {
        aura.style.opacity = "0";
        return;
      }
      aura.style.transform = `translate3d(${e.clientX}px, ${e.clientY}px, 0) translate(-50%, -50%)`;
      aura.style.opacity = String(targetOpacity);
    };
    const onHide = () => {
      aura.style.opacity = "0";
    };
    container.addEventListener("pointermove", onMove, { passive: true });
    container.addEventListener("pointerdown", onHide, { passive: true });
    container.addEventListener("pointerleave", onHide, { passive: true });
    return () => {
      container.removeEventListener("pointermove", onMove);
      container.removeEventListener("pointerdown", onHide);
      container.removeEventListener("pointerleave", onHide);
      aura.style.opacity = "0";
    };
  }, [wallCfg.visual.auraOpacity, reduceMotion, canvasRef, vp]);

  // Viewport pixel size, for the minimap frame + fit math.
  const [vpSize, setVpSize] = useState({ w: 0, h: 0 });
  useEffect(() => {
    const el = canvasRef.current;
    if (!el) return;
    const measure = () => setVpSize({ w: el.clientWidth, h: el.clientHeight });
    measure();
    const ro = new ResizeObserver(measure);
    ro.observe(el);
    return () => ro.disconnect();
  }, [canvasRef]);

  const [draft, setDraft] = useState<Draft | null>(null);
  const [ghostColor, setGhostColor] = useState<NoteColor | null>(null);
  const [submitting, setSubmitting] = useState(false);
  const [turnstileToken, setTurnstileToken] = useState("");
  const verified = !WALL_TURNSTILE_ENABLED || turnstileToken.length > 0;
  const [postError, setPostError] = useState<string | null>(null);
  const dragRef = useRef<{ startX: number; startY: number; color: NoteColor; moved: boolean } | null>(null);
  const ghostBaseRot = useRef(0);

  // Single on-demand DOM overlay for the currently hovered deletable note (mine/admin).
  // Position/rotation/scale are driven directly via `deleteOverlayRef` inside NotesCanvas's
  // WebGL render loop so [×] stays frame-locked with 0 React re-render lag.
  const [hoveredDeletable, setHoveredDeletable] = useState<HoveredDeletable | null>(null);
  const [confirmingDeleteId, setConfirmingDeleteId] = useState<string | null>(null);
  const deleteButtonHoveredRef = useRef(false);
  const deleteOverlayRef = useRef<HTMLDivElement | null>(null);

  const handleHoverDeletable = useCallback((target: HoveredDeletable | null) => {
    setHoveredDeletable((prev) => {
      if (
        prev?.note.id === target?.note.id &&
        prev?.cardH === target?.cardH &&
        prev?.left === target?.left &&
        prev?.top === target?.top &&
        prev?.rot === target?.rot &&
        prev?.scale === target?.scale
      ) {
        return prev;
      }
      return target;
    });
    setConfirmingDeleteId((cur) => (target && cur === target.note.id ? cur : null));
  }, []);

  const handleShockwave = useCallback((x: number, y: number) => {
    const id = ++rippleIdRef.current;
    setRipples((cur) => [...cur.slice(-3), { id, x, y }]);
    window.setTimeout(() => {
      setRipples((cur) => cur.filter((r) => r.id !== id));
    }, 720);
  }, []);

  const frameTimelineTop = useCallback(
    (bounds: WorldRect, animate = true, preserveScrollY = false) => {
      const el = canvasRef.current;
      if (!el || !el.clientWidth || !el.clientHeight) return;
      const w = el.clientWidth;
      const showRail = w >= 640 && wallCfgRef.current.timeline.showTimelineRail;
      const rightPad = showRail ? 124 : FIT_INSETS.right;
      const availW = Math.max(200, w - FIT_INSETS.left - rightPad - 32);
      const bw = Math.max(1, bounds.maxX - bounds.minX);
      const s = Math.min(1, Math.max(0.65, availW / bw));
      const cx = (bounds.minX + bounds.maxX) * 0.5;
      const viewCenterX = FIT_INSETS.left + (w - FIT_INSETS.left - rightPad) * 0.5;
      const tx = viewCenterX - cx * s;
      const cur = vp.get();
      const topAnchor = FIT_INSETS.top + 32;
      const ty = preserveScrollY
        ? Math.min(topAnchor - bounds.minY * s, cur.ty)
        : topAnchor - bounds.minY * s;
      if (animate) vp.animateTo({ tx, ty, scale: s }, { duration: 0.58 });
      else vp.setViewport({ tx, ty, scale: s });
    },
    [canvasRef, vp],
  );

  const jumpTimelineY = useCallback(
    (worldY: number, animate = true) => {
      const el = canvasRef.current;
      if (!el || !el.clientWidth || !el.clientHeight) return;
      const cur = vp.get();
      const s = cur.scale || 1;
      const ty = FIT_INSETS.top + 32 - worldY * s;
      if (animate) vp.animateTo({ tx: cur.tx, ty, scale: s }, { duration: 0.42 });
      else vp.setViewport({ tx: cur.tx, ty, scale: s });
    },
    [canvasRef, vp],
  );

  const handleLayoutComputed = useCallback(
    (event: ModeLayoutEvent) => {
      contentBoundsRef.current = event.contentBounds;
      const cfg = wallCfgRef.current;
      vp.setWorldRect(event.worldRect);
      vp.setWheelPanMode(event.mode === "timeline", cfg.timeline.wheelScrollGain);
      setZones(event.zones);
      setTimelineTicks(event.timelineTicks);

      if (event.reason === "mode" || (event.reason === "data" && datasetFlipPendingRef.current)) {
        datasetFlipPendingRef.current = false;

        if (event.mode === "timeline") {
          frameTimelineTop(event.contentBounds, true, false);
        } else if (event.mode === "color" || event.mode === "region") {
          const minFit = event.mode === "color" ? cfg.color.minFitScale : cfg.region.minFitScale;
          vp.fitToBounds(event.contentBounds, {
            animate: true,
            insets: FIT_INSETS,
            padding: 44,
            maxScale: FIT_MAX_SCALE,
            minReadable: minFit,
            duration: 0.68,
          });
        } else {
          vp.fitToBounds(event.contentBounds, {
            animate: true,
            insets: FIT_INSETS,
            padding: 48,
            maxScale: FIT_MAX_SCALE,
            minReadable: cfg.free.minReadableScale,
            duration: 0.62,
          });
        }
      } else if (event.mode === "timeline" && (event.reason === "resize" || event.reason === "config")) {
        frameTimelineTop(event.contentBounds, event.reason === "resize", true);
      } else if ((event.mode === "color" || event.mode === "region") && event.reason === "resize") {
        const minFit = event.mode === "color" ? cfg.color.minFitScale : cfg.region.minFitScale;
        vp.fitToBounds(event.contentBounds, {
          animate: true,
          insets: FIT_INSETS,
          padding: 44,
          maxScale: FIT_MAX_SCALE,
          minReadable: minFit,
          duration: 0.45,
        });
      }
    },
    [vp, frameTimelineTop],
  );

  // Post-save camera chase: in structured modes (timeline / color / region) the newly
  // posted card launches from the exact compose position and arcs to its final slot,
  // so smoothly glide the camera along with it until it lands in view.
  const handleNoteLaunched = useCallback(
    (ev: NoteLaunchedEvent) => {
      const el = canvasRef.current;
      if (!el || !el.clientWidth || !el.clientHeight) return;
      const dist = Math.hypot(ev.toX - ev.fromX, ev.toY - ev.fromY);
      if (!isStructuredMode(ev.mode) && dist < 110) return;

      const w = el.clientWidth;
      const h = el.clientHeight;
      const cur = vp.get();

      if (ev.mode === "timeline" && contentBoundsRef.current) {
        const bounds = contentBoundsRef.current;
        const showRail = w >= 640 && wallCfgRef.current.timeline.showTimelineRail;
        const rightPad = showRail ? 124 : FIT_INSETS.right;
        const availW = Math.max(200, w - FIT_INSETS.left - rightPad - 32);
        const bw = Math.max(1, bounds.maxX - bounds.minX);
        const s = Math.min(1, Math.max(0.75, availW / bw));
        const cx = (bounds.minX + bounds.maxX) * 0.5;
        const viewCenterX = FIT_INSETS.left + (w - FIT_INSETS.left - rightPad) * 0.5;
        const tx = viewCenterX - cx * s;
        const topTy = FIT_INSETS.top + 32 - bounds.minY * s;
        const focusTy = h * 0.42 - ev.toY * s;
        // Clamp at the top of the waterfall so the newest row never leaves an awkward blank gap above it.
        vp.animateTo({ tx, ty: Math.min(topTy, focusTy), scale: s }, { duration: 0.82 });
        return;
      }

      const s = Math.min(1.02, Math.max(0.84, cur.scale));
      vp.animateTo(
        { tx: w * 0.5 - ev.toX * s, ty: h * 0.45 - ev.toY * s, scale: s },
        { duration: 0.84 },
      );
    },
    [canvasRef, vp],
  );

  const handleModeChange = useCallback((nextMode: WallMode, idx: number) => {
    setHoveredDeletable(null);
    setConfirmingDeleteId(null);
    wallAudio.playModeSwitch(idx);
    modeRef.current = nextMode;
    setMode(nextMode);
  }, []);

  const handleToggleSound = useCallback(() => {
    setSoundEnabled((prev) => {
      const next = !prev;
      wallAudio.setEnabled(next);
      return next;
    });
  }, []);

  // Ghost (sticky following the pointer while dragging from the tray) shares the
  // same velocity → spring → tilt physics as a placed note. It lives in SCREEN
  // space; only the drop point is converted to the world.
  const ghostX = useMotionValue(0);
  const ghostY = useMotionValue(0);
  const ghostVel = useVelocity(ghostX);
  const ghostSmoothVel = useSpring(ghostVel, { stiffness: 170, damping: 40, mass: 0.7 });
  const ghostTilt = useTransform(ghostSmoothVel, [-1800, 0, 1800], [-12, 0, 12], { clamp: true });
  const ghostRotate = useTransform(ghostTilt, (tilt) => ghostBaseRot.current + tilt);
  // The drag preview scales with the board, so a sticky dropped while zoomed out
  // lands at the same (small) size it previewed at — matching its neighbours.
  const ghostSize = useTransform(vp.scale, (s) => Math.round(WORLD_NOTE_SIZE * s));

  // The world rectangle (px) a click-placed note may land in: the visible region,
  // inset for chrome and clamped to the board.
  const placementRect = useCallback((): SafeArea => {
    const v = vp.visibleWorldRect();
    const s = vp.get().scale || 1;
    const b = worldBounds(HALF);
    return {
      minX: Math.max(b.minX, v.minX + FIT_INSETS.left / s),
      minY: Math.max(b.minY, v.minY + FIT_INSETS.top / s),
      maxX: Math.min(b.maxX, v.maxX - FIT_INSETS.right / s),
      maxY: Math.min(b.maxY, v.maxY - FIT_INSETS.bottom / s),
    };
  }, [vp]);

  // Open a compose draft at a world position and ease the viewport to frame it at
  // a comfortable, readable scale (the editing card should never be tiny).
  const beginDraftWorld = useCallback(
    (nx: number, ny: number, color: NoteColor, rot: number) => {
      setDraft({ id: "draft", name: "", body: "", color, x: nx, y: ny, rot, createdAt: Date.now(), mine: false });
      const el = canvasRef.current;
      if (!el) return;
      const w = el.clientWidth;
      const h = el.clientHeight;
      if (!w || !h) return;
      // Remember the camera before focusing, so cancelling an untouched draft can
      // glide back here (see cancelDraft); reset the moved flag for this draft.
      savedViewportRef.current = vp.get();
      cameraMovedRef.current = false;
      // The ghost previewed at board scale (so it matched its neighbours); now lean
      // in to a readable zoom and centre the card a little above middle, so the user
      // can actually see what they're typing even if the board was zoomed way out.
      const s = Math.max(vp.get().scale, DRAFT_FOCUS_SCALE);
      const wx = nx * WORLD_W;
      const wy = ny * WORLD_H;
      // Hold a 0.3s beat so the card lands at board scale first, then lean in.
      window.clearTimeout(focusTimerRef.current);
      focusTimerRef.current = window.setTimeout(() => {
        vp.animateTo({ tx: w / 2 - wx * s, ty: h * 0.42 - wy * s, scale: s }, { duration: 0.5 });
      }, 300);
    },
    [vp, canvasRef],
  );

  // Custom drag for the compose draft: convert the pointer to world space so the
  // sticky tracks the cursor exactly at any zoom (framer drag would drift inside
  // the scaled world layer). Keeps the tape roughly under the finger (+HALF).
  const onComposeDragStart = useCallback(
    () => {
      const el = canvasRef.current;
      if (!el) return;
      const rect = el.getBoundingClientRect();
      const move = (ev: PointerEvent) => {
        const wpt = vp.screenToWorld(ev.clientX - rect.left, ev.clientY - rect.top);
        const c = isStructuredMode(modeRef.current)
          ? { x: wpt.x, y: wpt.y + HALF }
          : clampToWorld(wpt.x, wpt.y + HALF, HALF);
        setDraft((d) => (d ? { ...d, x: c.x / WORLD_W, y: c.y / WORLD_H } : d));
      };
      const up = () => {
        window.removeEventListener("pointermove", move);
        window.removeEventListener("pointerup", up);
      };
      window.addEventListener("pointermove", move);
      window.addEventListener("pointerup", up, { once: true });
    },
    [vp, canvasRef],
  );

  const onPointerMove = useCallback(
    (e: PointerEvent) => {
      const d = dragRef.current;
      if (!d) return;
      if (!d.moved && Math.hypot(e.clientX - d.startX, e.clientY - d.startY) > 6) d.moved = true;
      if (d.moved) {
        ghostX.set(e.clientX);
        ghostY.set(e.clientY);
        setGhostColor((c) => c ?? d.color);
      }
    },
    [ghostX, ghostY],
  );

  const onPointerUp = useCallback(
    (e: PointerEvent) => {
      window.removeEventListener("pointermove", onPointerMove);
      const d = dragRef.current;
      dragRef.current = null;
      setGhostColor(null);
      if (!d) return;
      const el = canvasRef.current;
      if (!el) return;
      const rect = el.getBoundingClientRect();
      const inside =
        e.clientX >= rect.left && e.clientX <= rect.right && e.clientY >= rect.top && e.clientY <= rect.bottom;
      const rot = ghostBaseRot.current + ghostTilt.get();
      if (d.moved) {
        if (inside) {
          const wpt = vp.screenToWorld(e.clientX - rect.left, e.clientY - rect.top);
          const c = isStructuredMode(mode) ? wpt : clampToWorld(wpt.x, wpt.y, HALF);
          wallAudio.playDraftDrop();
          beginDraftWorld(c.x / WORLD_W, c.y / WORLD_H, d.color, rot);
        }
      } else {
        wallAudio.playDraftDrop();
        if (isStructuredMode(mode)) {
          // Structured views (timeline/clusters): open the compose card right in viewport center.
          const vr = vp.visibleWorldRect();
          beginDraftWorld((vr.minX + vr.maxX) * 0.5 / WORLD_W, (vr.minY + vr.maxY) * 0.44 / WORLD_H, d.color, ghostBaseRot.current);
        } else {
          // Plain click — drop into the emptiest spot currently in view.
          const spot = sparsestSpot(notes ?? [], placementRect());
          beginDraftWorld(spot.x, spot.y, d.color, ghostBaseRot.current);
        }
      }
    },
    [onPointerMove, ghostTilt, vp, canvasRef, notes, beginDraftWorld, placementRect, mode],
  );

  const startTrayDrag = useCallback(
    (e: React.PointerEvent, color: NoteColor) => {
      if (draft) return;
      e.preventDefault();
      wallAudio.playTrayPick(NOTE_COLOR_KEYS.indexOf(color));
      ghostBaseRot.current = randRot();
      ghostX.set(e.clientX);
      ghostY.set(e.clientY);
      dragRef.current = { startX: e.clientX, startY: e.clientY, color, moved: false };
      window.addEventListener("pointermove", onPointerMove);
      window.addEventListener("pointerup", onPointerUp, { once: true });
    },
    [draft, onPointerMove, onPointerUp, ghostX, ghostY],
  );

  useEffect(() => () => window.removeEventListener("pointermove", onPointerMove), [onPointerMove]);

  // Frame the wall once per dataset: snap to frame the existing notes (or the board
  // centre when empty) on first load with a Google-Earth intro, and re-fit whenever
  // the live/seed mode flips. Keying off the MODE (not every notes change) means
  // posting a note doesn't yank the viewport. (The viewport is intentionally NOT
  // synced to the URL — every visit plays the intro instead of jumping to coords.)
  const fittedMode = useRef<"seed" | "live" | null>(null);
  useEffect(() => {
    if (isLoading || notes === undefined) return; // wait for the dataset to load
    const mode = liveDebug ? "live" : "seed";
    if (fittedMode.current === mode) return;
    let raf = 0;
    const run = () => {
      const el = canvasRef.current;
      if (!el || !el.clientWidth || !el.clientHeight) {
        raf = requestAnimationFrame(run);
        return;
      }
      const firstEver = fittedMode.current === null;
      fittedMode.current = mode;
      const b = notes.length ? notesBounds(notes, WORLD_NOTE_SIZE / 2) : null;
      const opts = { animate: !firstEver, insets: FIT_INSETS, padding: 48, maxScale: FIT_MAX_SCALE, minReadable: FIT_MIN_READABLE };
      const empty = { minX: WORLD_W / 2 - 500, minY: WORLD_H / 2 - 350, maxX: WORLD_W / 2 + 500, maxY: WORLD_H / 2 + 350 };
      const box = b ?? empty;
      if (firstEver) {
        // Google-Earth style intro: snap in close on the content's centre, then pull
        // back to the fit over ~1.4s so the wall "lands" into view.
        const cx = (box.minX + box.maxX) / 2;
        const cy = (box.minY + box.maxY) / 2;
        const intro = 1.8;
        vp.setViewport({ tx: el.clientWidth / 2 - cx * intro, ty: el.clientHeight / 2 - cy * intro, scale: intro });
        vp.fitToBounds(box, { ...opts, animate: true, duration: 1.4 });
      } else if (!isStructuredMode(modeRef.current)) {
        vp.fitToBounds(box, opts);
      } else {
        datasetFlipPendingRef.current = true;
      }
    };
    run();
    return () => cancelAnimationFrame(raf);
  }, [isLoading, notes, liveDebug, vp, canvasRef]);

  const toggleLive = useCallback(() => {
    setHoveredDeletable(null);
    setConfirmingDeleteId(null);
    datasetFlipPendingRef.current = isStructuredMode(modeRef.current);
    setLiveDebug((v) => !v);
  }, []);

  const fitAll = useCallback(() => {
    cameraMovedRef.current = true;
    wallAudio.playWhoosh();
    const cfg = wallCfgRef.current;
    if (mode === "timeline" && contentBoundsRef.current) {
      frameTimelineTop(contentBoundsRef.current, true, false);
      return;
    }
    if ((mode === "color" || mode === "region") && contentBoundsRef.current) {
      vp.fitToBounds(contentBoundsRef.current, {
        insets: FIT_INSETS,
        padding: 44,
        maxScale: FIT_MAX_SCALE,
        minReadable: mode === "color" ? cfg.color.minFitScale : cfg.region.minFitScale,
      });
      return;
    }
    const b = notesBounds(notes ?? [], WORLD_NOTE_SIZE / 2);
    if (b) {
      vp.fitToBounds(b, {
        insets: FIT_INSETS,
        padding: 48,
        maxScale: FIT_MAX_SCALE,
        minReadable: cfg.free.minReadableScale,
      });
    }
  }, [mode, notes, vp, frameTimelineTop]);

  const friendlyError = useCallback(
    (message: string): string => {
      switch (message) {
        case "rate limited":
          return t.wall.errorRate;
        case "turnstile failed":
        case "missing turnstile token":
          return t.wall.errorTurnstile;
        case "no links":
          return t.wall.errorLinks;
        case "spam":
          return t.wall.errorSpam;
        default:
          return t.wall.errorGeneric;
      }
    },
    [t],
  );

  const confirmDraft = useCallback(async () => {
    if (!draft || !draft.body.trim()) return;
    setSubmitting(true);
    setPostError(null);
    try {
      // In structured layouts the draft may float outside the 0..1 classic world;
      // persist a valid emptiest spot on the real board so classic view stays clean too.
      const persistPos = isStructuredMode(mode)
        ? sparsestSpot(notes ?? [], worldBounds(HALF))
        : {
            x: Math.min(0.98, Math.max(0.02, draft.x)),
            y: Math.min(0.98, Math.max(0.02, draft.y)),
          };
      const created = await postNote({
        name: draft.name.trim(),
        body: draft.body.trim(),
        color: draft.color,
        x: persistPos.x,
        y: persistPos.y,
        turnstileToken: turnstileToken || undefined,
      });
      // Record the exact compose card origin in world space so NotesCanvas spawns the
      // newly placed card right where the user wrote it and flies it cleanly to its slot.
      pendingLaunchRef.current = {
        id: created.id,
        wx: draft.x * WORLD_W,
        wy: draft.y * WORLD_H,
        rotRad: (draft.rot * Math.PI) / 180,
        startScale: NOTE_SIZE / CARD_W,
      };
      wallAudio.playPostSuccess();
      window.clearTimeout(focusTimerRef.current);
      setDraft(null);
      setTurnstileToken("");
      savedViewportRef.current = null; // committed — stay at / chase the destination view
      await mutate((cur) => [...(cur ?? []), created], { revalidate: false });
    } catch (err) {
      const message = err instanceof Error ? err.message : "";
      setPostError(friendlyError(message));
      setTurnstileToken("");
    } finally {
      setSubmitting(false);
    }
  }, [draft, mode, notes, mutate, turnstileToken, friendlyError]);

  const cancelDraft = useCallback(() => {
    wallAudio.playCancel();
    window.clearTimeout(focusTimerRef.current);
    setDraft(null);
    setPostError(null);
    setTurnstileToken("");
    // If the user never moved the camera after the auto-focus, glide back to where
    // they were — cancelling then feels like an undo of the whole place gesture.
    if (savedViewportRef.current && !cameraMovedRef.current) {
      vp.animateTo(savedViewportRef.current, { duration: 0.45 });
    }
    savedViewportRef.current = null;
  }, [vp]);

  const removeNote = useCallback(
    (id: string) => {
      wallAudio.playDelete();
      deleteButtonHoveredRef.current = false;
      setHoveredDeletable((cur) => (cur?.note.id === id ? null : cur));
      setConfirmingDeleteId((cur) => (cur === id ? null : cur));
      mutate((cur) => (cur ?? []).filter((n) => n.id !== id), { revalidate: false });
      deleteNote(id).catch(() => mutate());
    },
    [mutate],
  );

  const hidePanelNote = useCallback(
    async (id: string) => {
      await deleteNote(id);
      setHoveredDeletable((cur) => (cur?.note.id === id ? null : cur));
      mutate((cur) => (cur ?? []).filter((n) => n.id !== id), { revalidate: false });
      mutateAdmin(
        (cur) => (cur ?? []).map((n) => (n.id === id ? { ...n, hidden: true, hideReason: "admin-del" } : n)),
        { revalidate: false },
      );
    },
    [mutate, mutateAdmin],
  );

  const restorePanelNote = useCallback(
    async (id: string) => {
      await restoreNote(id);
      const note = (adminNotes ?? []).find((n) => n.id === id);
      mutateAdmin(
        (cur) => (cur ?? []).map((n) => (n.id === id ? { ...n, hidden: false, hideReason: null } : n)),
        { revalidate: false },
      );
      if (note) {
        mutate((cur) => {
          if ((cur ?? []).some((n) => n.id === id)) return cur;
          const restored = {
            id,
            name: note.name ?? "",
            body: note.body,
            color: note.color,
            x: note.x,
            y: note.y,
            rot: rotFromId(id),
            createdAt: note.createdAt,
            mine: false,
          };
          return [...(cur ?? []), restored];
        }, { revalidate: false });
      }
    },
    [adminNotes, mutate, mutateAdmin],
  );

  const hideAllAINotes = useCallback(async () => {
    const ids = new Set(
      (adminNotes ?? []).filter((n) => !n.hidden && n.hideReason === "ai-low-quality").map((n) => n.id),
    );
    if (ids.size === 0) return;
    await hideAllFlagged();
    setHoveredDeletable((cur) => (cur && ids.has(cur.note.id) ? null : cur));
    mutate((cur) => (cur ?? []).filter((n) => !ids.has(n.id)), { revalidate: false });
    mutateAdmin(
      (cur) => (cur ?? []).map((n) => (ids.has(n.id) ? { ...n, hidden: true, hideReason: "admin-del" } : n)),
      { revalidate: false },
    );
  }, [adminNotes, mutate, mutateAdmin]);

  // Sorted once per dataset (oldest → newest) so GPU painter's order matches the
  // original DOM stacking order.
  const sortedNotes = useMemo(
    () => [...(notes ?? [])].sort((a, b) => a.createdAt - b.createdAt),
    [notes],
  );

  const hasNotes = (notes?.length ?? 0) > 0;
  // While dragging a sticky out of the tray or composing one, tuck the bottom
  // controls away (in step with the dock) so they don't crowd the placement.
  const interacting = !!draft || ghostColor !== null;
  const datasetKey = liveDebug ? "live" : "seed";
  const showDeleteOverlay = !liveDebug && hoveredDeletable && (hoveredDeletable.note.mine || admin);
  const isConfirmingHovered =
    showDeleteOverlay && confirmingDeleteId === hoveredDeletable.note.id;

  return (
    <div className="relative h-full w-full select-none overflow-hidden">
      {/* Viewport frame — captures wheel/drag/pinch via useViewport. */}
      <div
        ref={canvasRef}
        className="absolute inset-0 cursor-grab overflow-hidden bg-black active:cursor-grabbing"
        style={{ touchAction: "none" }}
      >
        {/* Screen-fixed real-star backdrop (HYG catalogue) rendered on GPU. */}
        {!plain && <Starfield vp={vp} config={starCfg} />}

        {/* Subtle tactile studio dot-grid & warm ambient vignette over the starfield. */}
        <div
          aria-hidden
          className="pointer-events-none absolute inset-0 transition-opacity duration-300"
          style={{
            opacity: wallCfg.visual.dotGridOpacity,
            backgroundImage:
              "radial-gradient(circle at 50% 44%, rgba(242, 200, 121, 0.085) 0%, rgba(156, 193, 230, 0.03) 42%, transparent 74%), radial-gradient(rgba(255, 255, 255, 0.085) 1px, transparent 1px)",
            backgroundSize: "100% 100%, 26px 26px",
            backgroundPosition: "0 0, 13px 13px",
          }}
        />

        {/* Subtle cursor magnetic force-field halo (compositor-only, 0 React re-renders). */}
        <div
          ref={auraRef}
          aria-hidden
          className="pointer-events-none fixed left-0 top-0 z-20 h-44 w-44 rounded-full opacity-0 transition-opacity duration-200"
          style={{
            background:
              "radial-gradient(circle, rgba(242,200,121,0.11) 0%, rgba(255,255,255,0.035) 48%, transparent 72%)",
            border: "1px solid rgba(255,255,255,0.06)",
            willChange: "transform, opacity",
          }}
        />

        {/* Lightweight world-space archipelago territory frames for clustered views (0–6 DOM nodes). */}
        {zones.length > 0 && (
          <motion.div
            className="pointer-events-none absolute left-0 top-0 origin-top-left"
            style={{
              x: vp.tx,
              y: vp.ty,
              scale: vp.scale,
              opacity: mode === "color" ? wallCfg.color.zoneBgOpacity : wallCfg.region.zoneBgOpacity,
            }}
            aria-hidden
          >
            {zones.map((z) => (
              <div
                key={z.id}
                className="absolute rounded-[28px] border border-dashed border-white/[0.11]"
                style={{
                  left: z.x,
                  top: z.y,
                  width: z.w,
                  height: z.h,
                  background: `radial-gradient(circle at 50% 45%, ${z.accent}10 0%, rgba(255,255,255,0.015) 68%, transparent 100%)`,
                }}
              >
                <div className="flex items-center gap-2 px-6 pt-5 font-mono text-[13px] tracking-[0.12em] text-white/55">
                  <span
                    className="h-2.5 w-2.5 shrink-0 rounded-full"
                    style={{ background: z.accent, boxShadow: `0 0 12px ${z.accent}88` }}
                  />
                  <span>{t.wall[z.labelKey]}</span>
                  <span className="text-white/30">· {z.count}</span>
                </div>
              </div>
            ))}
          </motion.div>
        )}

        {/* GPU-accelerated placed notes canvas — instanced WebGL cards with analytic
            Gaussian shadows, multi-tier LRU text atlases, spatial grid culling, and
            zero-DOM spring physics. */}
        <NotesCanvas
          vp={vp}
          notes={sortedNotes}
          mode={mode}
          config={wallCfg}
          datasetKey={datasetKey}
          language={language}
          anonymousLabel={t.wall.anonymous}
          reduceMotion={reduceMotion}
          canDeleteAny={!liveDebug && admin}
          onHoverDeletable={handleHoverDeletable}
          deleteButtonHoveredRef={deleteButtonHoveredRef}
          deleteOverlayRef={deleteOverlayRef}
          pendingLaunchRef={pendingLaunchRef}
          onLayoutComputed={handleLayoutComputed}
          onNoteLaunched={handleNoteLaunched}
          onShockwave={handleShockwave}
        />

        {/* Lightweight world overlay — holds ONLY the active compose draft (0 or 1)
            and at most 1 hovered delete button for own/admin notes. */}
        <motion.div
          className="absolute left-0 top-0 origin-top-left"
          style={{ x: vp.tx, y: vp.ty, scale: vp.scale }}
        >
          {showDeleteOverlay && (
            <div
              ref={deleteOverlayRef}
              className="pointer-events-none absolute left-0 top-0 will-change-transform"
              style={{
                width: CARD_W,
                height: hoveredDeletable.cardH,
                transformOrigin: "center center",
                transform: `translate3d(${hoveredDeletable.left}px, ${hoveredDeletable.top}px, 0) rotate(${hoveredDeletable.rot}deg) scale(${hoveredDeletable.scale ?? 1})`,
                zIndex: 30,
              }}
            >
              <button
                type="button"
                data-no-pan=""
                onPointerEnter={() => {
                  deleteButtonHoveredRef.current = true;
                }}
                onPointerLeave={() => {
                  deleteButtonHoveredRef.current = false;
                  setConfirmingDeleteId(null);
                  setHoveredDeletable(null);
                }}
                onClick={() =>
                  isConfirmingHovered
                    ? removeNote(hoveredDeletable.note.id)
                    : setConfirmingDeleteId(hoveredDeletable.note.id)
                }
                aria-label={isConfirmingHovered ? t.wall.deleteConfirm : t.wall.delete}
                className={`pointer-events-auto absolute -right-2.5 -top-2.5 z-30 grid h-6 place-items-center rounded-full shadow-md transition ${
                  isConfirmingHovered
                    ? "px-2 text-[10px] font-semibold"
                    : "w-6 text-[14px] leading-none hover:scale-110"
                }`}
                style={
                  isConfirmingHovered || (admin && !hoveredDeletable.note.mine)
                    ? { background: "#c0392b", color: "#fff" }
                    : {
                        background: NOTE_COLORS[hoveredDeletable.note.color].ink,
                        color: NOTE_COLORS[hoveredDeletable.note.color].bg,
                      }
                }
              >
                {isConfirmingHovered ? t.wall.deleteConfirm : "×"}
              </button>
            </div>
          )}

          <AnimatePresence>
            {draft && (
              <StickyNote
                key="draft"
                note={draft}
                submitting={submitting}
                verified={verified}
                errorMessage={postError}
                canvasW={WORLD_W}
                canvasH={WORLD_H}
                onComposeDragStart={onComposeDragStart}
                onBodyChange={(v) => setDraft((d) => (d ? { ...d, body: v } : d))}
                onNameChange={(v) => setDraft((d) => (d ? { ...d, name: v } : d))}
                onColorChange={(c) => setDraft((d) => (d ? { ...d, color: c } : d))}
                onTurnstileToken={setTurnstileToken}
                onConfirm={confirmDraft}
                onCancel={cancelDraft}
              />
            )}
          </AnimatePresence>
        </motion.div>

        {/* Initial load spinner (screen space). */}
        {isLoading && (
          <div className="pointer-events-none absolute inset-0 grid place-items-center">
            <motion.span
              className="h-7 w-7 rounded-full border-2 border-white/15 border-t-white/55"
              animate={{ rotate: 360 }}
              transition={{ repeat: Infinity, ease: "linear", duration: 0.8 }}
            />
          </div>
        )}

        {!isLoading && !hasNotes && !draft && (
          <div className="pointer-events-none absolute inset-0 grid place-items-center">
            <p className="font-mono text-xs uppercase tracking-[0.22em] text-white/30">{t.wall.empty}</p>
          </div>
        )}
      </div>

      {/* Sticky following the pointer while dragging from the tray (screen space). */}
      <AnimatePresence>
        {ghostColor && (
          <motion.div
            key="ghost"
            className="pointer-events-none fixed left-0 top-0 z-[90]"
            style={{ x: ghostX, y: ghostY }}
            initial={{ opacity: 0 }}
            animate={{ opacity: 1 }}
            exit={{ opacity: 0, transition: { duration: 0.14 } }}
          >
            <div className="-translate-x-1/2 -translate-y-1/2">
              <motion.div
                initial={{ scale: 0.85 }}
                animate={{ scale: 1.05 }}
                style={{
                  rotate: ghostRotate,
                  width: ghostSize,
                  height: ghostSize,
                  background: NOTE_COLORS[ghostColor].bg,
                  borderRadius: NOTE_RADIUS,
                  boxShadow: "0 22px 46px rgba(0,0,0,0.55), inset 0 1px 0 rgba(255,255,255,0.25)",
                }}
              />
            </div>
          </motion.div>
        )}
      </AnimatePresence>

      {/* Empty-desk click shockwave rings (screen space, auto-cleaned after 720ms). */}
      {ripples.map((r) => (
        <span
          key={r.id}
          aria-hidden
          className="wall-shockwave pointer-events-none fixed z-30 h-3.5 w-3.5 rounded-full border border-[#f2c879]/55"
          style={{
            left: r.x,
            top: r.y,
            boxShadow: "0 0 22px rgba(242,200,121,0.28)",
          }}
        />
      ))}

      {/* Top-center compact mode switcher capsule + Nintendo audio toggle. */}
      {!isLoading && (
        <ModeCapsule
          mode={mode}
          onChange={handleModeChange}
          soundEnabled={soundEnabled}
          onToggleSound={handleToggleSound}
          hidden={interacting}
        />
      )}

      {/* Dock waits out the initial load so it doesn't pop up over a spinner. */}
      {!isLoading && (
        <Tray onPointerDownSticky={startTrayDrag} hidden={!!draft || ghostColor !== null || liveDebug} />
      )}

      {/* Left-side debug tuning panels (starfield + mode/physics parameters) — dev only, never ships to prod. */}
      {isDev && !isLoading && (
        <div className="pointer-events-none absolute left-6 top-20 z-40 hidden flex-col items-start gap-2 sm:flex">
          {!plain && <StarPanel embedded config={starCfg} onChange={setStarCfg} />}
          <WallTuningPanel mode={mode} config={wallCfg} onChange={setWallCfg} />
        </div>
      )}

      {/* Right-side interactive chronological rail for Timeline waterfall mode. */}
      {!isLoading && mode === "timeline" && wallCfg.timeline.showTimelineRail && timelineTicks.length > 0 && (
        <TimelineRail
          vp={vp}
          ticks={timelineTicks}
          bounds={contentBoundsRef.current}
          hidden={interacting}
          onJump={jumpTimelineY}
        />
      )}

      {/* Zoom controls (bottom-left; celestial scale bar shown in free mode when enabled) + minimap. */}
      {!isLoading && (
        <ZoomControls
          vp={vp}
          onFit={fitAll}
          hidden={interacting}
          showScaleBar={mode === "free" && wallCfg.free.showScaleBar}
        />
      )}
      {!isLoading && hasNotes && (
        <Minimap
          vp={vp}
          notes={sortedNotes}
          viewportSize={vpSize}
          hidden={
            interacting ||
            (mode === "free"
              ? !wallCfg.free.showMinimap
              : mode === "timeline"
                ? !wallCfg.timeline.showMinimap
                : mode === "color"
                  ? !wallCfg.color.showMinimap
                  : !wallCfg.region.showMinimap)
          }
          onInteract={() => {
            cameraMovedRef.current = true;
            wallAudio.playWhoosh();
          }}
        />
      )}

      {/* Admin-only moderation review. */}
      {admin && (
        <WallReview
          notes={adminNotes}
          loading={adminLoading}
          onHideOne={hidePanelNote}
          onRestore={restorePanelNote}
          onHideAllAI={hideAllAINotes}
        />
      )}

      {/* Dev-only: switch between local seed and the live production wall (read-only). */}
      {isDev && (
        <div className="pointer-events-none absolute inset-x-0 top-[106px] z-50 flex justify-center sm:top-[64px]">
          <button
            type="button"
            onClick={toggleLive}
            className="wall-enter-down glass pointer-events-auto rounded-full px-3.5 py-1.5 font-mono text-[11px] tracking-wide transition hover:brightness-125"
            style={{ color: liveDebug ? "#fca5a5" : "rgba(255,255,255,0.55)" }}
          >
            {liveDebug ? "● LIVE 数据 · 只读" : "○ 用 Live 数据渲染"}
          </button>
        </div>
      )}
    </div>
  );
}

const MODE_LABEL_KEY: Record<WallMode, "modeFree" | "modeTimeline" | "modeColor" | "modeRegion"> = {
  free: "modeFree",
  timeline: "modeTimeline",
  color: "modeColor",
  region: "modeRegion",
};

function ModeIcon({ mode }: { mode: WallMode }) {
  switch (mode) {
    case "free":
      // Concentric physics ripple / cosmos free wall
      return (
        <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.45" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
          <circle cx="8" cy="8" r="1.5" fill="currentColor" stroke="none" />
          <circle cx="8" cy="8" r="4.1" strokeOpacity="0.85" />
          <path d="M8 1.7a6.3 6.3 0 0 1 6.3 6.3M8 14.3a6.3 6.3 0 0 1-6.3-6.3" strokeOpacity="0.55" />
        </svg>
      );
    case "timeline":
      // Asymmetric masonry waterfall columns
      return (
        <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.45" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
          <rect x="2.2" y="2.4" width="4.6" height="6.2" rx="1.1" />
          <rect x="2.2" y="10.6" width="4.6" height="3" rx="1.1" />
          <rect x="9.2" y="2.4" width="4.6" height="3.2" rx="1.1" />
          <rect x="9.2" y="7.6" width="4.6" height="6" rx="1.1" />
        </svg>
      );
    case "color":
      // Palette cluster dots arranged in a balanced ring
      return (
        <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.45" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
          <circle cx="5.2" cy="4.8" r="1.7" />
          <circle cx="10.8" cy="4.8" r="1.7" />
          <circle cx="3.8" cy="9.6" r="1.7" />
          <circle cx="8" cy="11.6" r="1.7" />
          <circle cx="12.2" cy="9.6" r="1.7" />
        </svg>
      );
    case "region":
      // Minimal globe with meridian & latitude lines (language islands)
      return (
        <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.45" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
          <circle cx="8" cy="8" r="5.8" />
          <ellipse cx="8" cy="8" rx="2.6" ry="5.8" />
          <path d="M2.5 8h11" />
        </svg>
      );
  }
}

// Right-side chronological scrubber for Timeline mode.
// Uses direct ref updates subscribed to camera motion so scrolling triggers 0 React renders.
function TimelineRail({
  vp,
  ticks,
  bounds,
  hidden,
  onJump,
}: {
  vp: UseViewport;
  ticks: TimelineTick[];
  bounds: WorldRect | null;
  hidden: boolean;
  onJump: (worldY: number, animate?: boolean) => void;
}) {
  const trackRef = useRef<HTMLDivElement | null>(null);
  const thumbRef = useRef<HTMLDivElement | null>(null);
  const activeLabelRef = useRef<HTMLSpanElement | null>(null);
  const draggingRef = useRef(false);
  const lastBucketRef = useRef("");

  // Thin ticks so labels never collide even with years of monthly live notes.
  const displayTicks = useMemo(() => {
    if (ticks.length <= 10) return ticks;
    const picked: TimelineTick[] = [ticks[0]];
    const minRatioGap = 0.085;
    for (let i = 1; i < ticks.length - 1; i++) {
      const prev = picked[picked.length - 1];
      if (ticks[i].ratio - prev.ratio >= minRatioGap) {
        picked.push(ticks[i]);
      }
    }
    const last = ticks[ticks.length - 1];
    if (last.ratio - picked[picked.length - 1].ratio < minRatioGap * 0.6 && picked.length > 1) {
      picked[picked.length - 1] = last;
    } else {
      picked.push(last);
    }
    return picked;
  }, [ticks]);

  useEffect(() => {
    const syncThumb = () => {
      const track = trackRef.current;
      const thumb = thumbRef.current;
      if (!track || !thumb || !bounds || ticks.length === 0) return;
      const h = track.clientHeight;
      if (!h) return;
      const { ty, scale } = vp.get();
      const s = scale || 1;
      const curWorldY = (FIT_INSETS.top + 32 - ty) / s;
      const span = Math.max(1, bounds.maxY - bounds.minY);
      const ratio = Math.min(1, Math.max(0, (curWorldY - bounds.minY) / span));
      thumb.style.transform = `translate3d(0, ${(ratio * h).toFixed(1)}px, 0)`;

      // Resolve nearest chronological bucket label for the floating readout.
      let nearest = ticks[0];
      for (let i = 0; i < ticks.length; i++) {
        if (ticks[i].worldY <= curWorldY + 140) nearest = ticks[i];
        else break;
      }
      if (activeLabelRef.current && activeLabelRef.current.textContent !== nearest.label) {
        activeLabelRef.current.textContent = nearest.label;
      }
    };
    syncThumb();
    return vp.subscribeCamera(syncThumb);
  }, [vp, bounds, ticks]);

  const scrubAt = useCallback(
    (clientY: number, animate: boolean) => {
      const track = trackRef.current;
      if (!track || !bounds || ticks.length === 0) return;
      const rect = track.getBoundingClientRect();
      const ratio = Math.min(1, Math.max(0, (clientY - rect.top) / Math.max(1, rect.height)));
      const targetY = bounds.minY + ratio * Math.max(1, bounds.maxY - bounds.minY);

      // Gentle Nintendo wooden tick when crossing into a new month bucket while scrubbing.
      let bucket = ticks[0].key;
      for (let i = 0; i < ticks.length; i++) {
        if (ticks[i].worldY <= targetY + 80) bucket = ticks[i].key;
        else break;
      }
      if (bucket !== lastBucketRef.current) {
        lastBucketRef.current = bucket;
        if (!animate) wallAudio.playHoverTick(Math.round(ratio * 4));
      }
      onJump(targetY, animate);
    },
    [bounds, ticks, onJump],
  );

  return (
    <motion.aside
      data-no-pan=""
      aria-label="Timeline"
      className="pointer-events-auto absolute bottom-24 right-4 top-24 z-40 hidden select-none items-stretch sm:flex sm:right-6"
      initial={{ opacity: 0, x: 24 }}
      animate={{ opacity: hidden ? 0 : 1, x: hidden ? 32 : 0 }}
      transition={{ type: "spring", stiffness: 280, damping: 28 }}
    >
      <div
        ref={trackRef}
        onPointerDown={(e) => {
          e.preventDefault();
          draggingRef.current = true;
          try {
            e.currentTarget.setPointerCapture(e.pointerId);
          } catch {
            // ignore
          }
          wallAudio.playWhoosh();
          scrubAt(e.clientY, true);
        }}
        onPointerMove={(e) => {
          if (!draggingRef.current) return;
          scrubAt(e.clientY, false);
        }}
        onPointerUp={(e) => {
          draggingRef.current = false;
          try {
            e.currentTarget.releasePointerCapture(e.pointerId);
          } catch {
            // ignore
          }
        }}
        className="relative flex w-24 cursor-ns-resize flex-col items-end pr-2.5 touch-none"
      >
        {/* Vertical hairline spine */}
        <span aria-hidden className="pointer-events-none absolute bottom-0 right-2 top-0 w-px bg-white/[0.12]" />

        {/* Month/year anchor ticks */}
        {displayTicks.map((tick) => (
          <button
            key={tick.key}
            type="button"
            onPointerDown={(e) => e.stopPropagation()}
            onClick={(e) => {
              e.stopPropagation();
              wallAudio.playWhoosh();
              onJump(tick.worldY, true);
            }}
            onPointerEnter={() => wallAudio.playHoverTick(1)}
            className="group absolute right-0 flex -translate-y-1/2 items-center gap-2 py-1 pr-0.5 text-right"
            style={{ top: `${(tick.ratio * 100).toFixed(2)}%` }}
          >
            <span className="font-mono text-[10px] tabular-nums tracking-wider text-white/38 transition-colors group-hover:text-white/90">
              {tick.label}
            </span>
            <span
              className="h-px bg-white/30 transition-all group-hover:w-3.5 group-hover:bg-[#f2c879]"
              style={{ width: `${Math.min(12, 5 + Math.round(Math.sqrt(tick.count) * 1.4))}px` }}
            />
          </button>
        ))}

        {/* Live camera indicator dot + opaque dark readout pill (masks underlying tick cleanly) */}
        <div
          ref={thumbRef}
          className="pointer-events-none absolute right-[5px] top-0 z-10 flex -translate-y-1/2 items-center gap-2"
          style={{ willChange: "transform" }}
        >
          <span
            ref={activeLabelRef}
            className="rounded-full border border-[#f2c879]/35 bg-[#0b0e16]/95 px-2 py-0.5 font-mono text-[10px] tabular-nums text-[#f2c879] shadow-lg backdrop-blur-md"
          >
            {ticks[0]?.label ?? ""}
          </span>
          <span
            className="h-[7px] w-[7px] shrink-0 rounded-full bg-[#f2c879]"
            style={{ boxShadow: "0 0 12px rgba(242,200,121,0.9)" }}
          />
        </div>
      </div>
    </motion.aside>
  );
}

function ModeCapsule({
  mode,
  onChange,
  soundEnabled,
  onToggleSound,
  hidden,
}: {
  mode: WallMode;
  onChange: (next: WallMode, idx: number) => void;
  soundEnabled: boolean;
  onToggleSound: () => void;
  hidden: boolean;
}) {
  const { t } = useI18n();
  return (
    <div
      data-i18n-gated=""
      className="wall-enter-down pointer-events-none absolute inset-x-0 top-[58px] z-50 flex justify-center px-3 sm:top-5"
    >
      <motion.div
        data-no-pan=""
        role="tablist"
        aria-label={t.wall.title}
        className="glass pointer-events-auto flex items-center gap-0.5 rounded-full p-1"
        initial={false}
        animate={{ y: hidden ? -72 : 0, opacity: hidden ? 0 : 1 }}
        transition={{ type: "spring", stiffness: 280, damping: 28 }}
      >
        {WALL_MODE_KEYS.map((key, idx) => {
          const active = mode === key;
          const label = t.wall[MODE_LABEL_KEY[key]];
          return (
            <button
              key={key}
              type="button"
              role="tab"
              aria-selected={active}
              aria-label={label}
              title={label}
              onClick={() => onChange(key, idx)}
              onPointerEnter={() => wallAudio.playHoverTick(idx)}
              className={`relative grid h-7 w-7 shrink-0 place-items-center rounded-full transition-colors ${
                active ? "text-white" : "text-white/50 hover:text-white/85"
              }`}
            >
              {active && (
                <motion.span
                  layoutId="wall-mode-pill"
                  className="absolute inset-0 -z-10 rounded-full bg-white/[0.15]"
                  style={{ boxShadow: "inset 0 1px 0 rgba(255,255,255,0.22)" }}
                  transition={{ type: "spring", stiffness: 420, damping: 32 }}
                />
              )}
              <ModeIcon mode={key} />
            </button>
          );
        })}

        <span aria-hidden className="mx-1 h-3.5 w-px shrink-0 bg-white/12" />

        <button
          type="button"
          onClick={onToggleSound}
          onPointerEnter={() => wallAudio.playHoverTick(5)}
          aria-label={soundEnabled ? t.wall.soundOn : t.wall.soundOff}
          title={soundEnabled ? t.wall.soundOn : t.wall.soundOff}
          className={`grid h-7 w-7 shrink-0 place-items-center rounded-full transition-colors ${
            soundEnabled ? "text-white/75 hover:bg-white/10 hover:text-white" : "text-white/32 hover:bg-white/8 hover:text-white/60"
          }`}
        >
          {soundEnabled ? (
            <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
              <path d="M2.5 6.2h2.6l3.4-2.8v9.2L5.1 9.8H2.5a.8.8 0 0 1-.8-.8V7a.8.8 0 0 1 .8-.8Z" />
              <path d="M11.3 5.5a3.5 3.5 0 0 1 0 5" />
              <path d="M13.2 3.8a6 6 0 0 1 0 8.4" />
            </svg>
          ) : (
            <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
              <path d="M2.5 6.2h2.6l3.4-2.8v9.2L5.1 9.8H2.5a.8.8 0 0 1-.8-.8V7a.8.8 0 0 1 .8-.8Z" />
              <path d="M11 6l3.5 4M14.5 6L11 10" />
            </svg>
          )}
        </button>
      </motion.div>
    </div>
  );
}

function ZoomControls({
  vp,
  onFit,
  hidden,
  showScaleBar,
}: {
  vp: UseViewport;
  onFit: () => void;
  hidden: boolean;
  showScaleBar: boolean;
}) {
  const { t } = useI18n();
  return (
    <div className="wall-enter-bl pointer-events-none absolute bottom-6 left-6 z-40 hidden sm:block">
      <motion.div
        className="flex items-end gap-3"
        animate={{ x: hidden ? -90 : 0, y: hidden ? 90 : 0, opacity: hidden ? 0 : 1 }}
        transition={{ type: "spring", stiffness: 260, damping: 26 }}
      >
        <Magnetic strength={14} className="pointer-events-auto">
          <button
            type="button"
            aria-label={t.wall.zoomFit}
            onClick={onFit}
            onPointerEnter={() => wallAudio.playHoverTick(0)}
            className="glass pointer-events-auto grid h-9 w-9 shrink-0 place-items-center rounded-[14px] text-white/70 transition hover:bg-white/10 hover:text-white"
          >
            <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
              <path d="M5.5 2.5h-3v3M10.5 2.5h3v3M5.5 13.5h-3v-3M10.5 13.5h3v-3" />
            </svg>
          </button>
        </Magnetic>
        <AnimatePresence initial={false}>
          {showScaleBar && (
            <motion.div
              key="scale-bar"
              initial={{ opacity: 0, x: -10 }}
              animate={{ opacity: 1, x: 0 }}
              exit={{ opacity: 0, x: -10 }}
              transition={{ duration: 0.2 }}
            >
              <ScaleBar vp={vp} />
            </motion.div>
          )}
        </AnimatePresence>
      </motion.div>
    </div>
  );
}

// The world's x axis spans RA 0–360° across WORLD_W px, so the horizontal scale is a
// real ANGLE on the sky. Pick a round angular length (1/2/5 ×10ⁿ in °, ′ or ″ — the
// astronomical units of arc) spanning ~96 screen px at this zoom. Approximate: it's
// the equatorial RA degree (no cos δ term), like a map scale bar.
function computeScaleBar(s: number): { w: number; label: string } {
  if (!s) return { w: 96, label: "" };
  const pxPerDeg = WORLD_W / 360; // 20 world px per degree
  const targetPx = 96 / s; // world px spanning ~96 screen px
  let perUnit: number;
  let unit: string;
  if (targetPx >= pxPerDeg) {
    perUnit = pxPerDeg;
    unit = "°";
  } else if (targetPx >= pxPerDeg / 60) {
    perUnit = pxPerDeg / 60;
    unit = "′"; // arcminute
  } else {
    perUnit = pxPerDeg / 3600;
    unit = "″"; // arcsecond
  }
  const targetInUnit = targetPx / perUnit;
  const pow = Math.pow(10, Math.floor(Math.log10(targetInUnit)));
  const n = targetInUnit / pow;
  const nice = (n >= 5 ? 5 : n >= 2 ? 2 : 1) * pow;
  return { w: Math.max(28, Math.round(nice * perUnit * s)), label: `${nice}${unit}` };
}

// Google-Maps-style scale bar (snaps to a round world-unit length as you zoom) with
// the star-catalogue attribution beneath it. Uses compositor-only transforms inside
// a fixed-size slot so continuous zoom incurs zero DOM layouts and zero React renders.
function ScaleBar({ vp }: { vp: UseViewport }) {
  const initial = useMemo(() => computeScaleBar(vp.scale.get()), [vp.scale]);
  const labelRef = useRef<HTMLDivElement | null>(null);
  const lineRef = useRef<HTMLSpanElement | null>(null);
  const rightTickRef = useRef<HTMLSpanElement | null>(null);
  const lastRef = useRef(initial);

  useMotionValueEvent(vp.scale, "change", (s) => {
    const next = computeScaleBar(s);
    const prev = lastRef.current;
    if (next.w === prev.w && next.label === prev.label) return;
    lastRef.current = next;
    if (labelRef.current) {
      if (next.label !== prev.label) labelRef.current.textContent = next.label;
      if (next.w !== prev.w) labelRef.current.style.transform = `translate3d(${next.w * 0.5}px, 0, 0) translateX(-50%)`;
    }
    if (next.w !== prev.w) {
      if (lineRef.current) lineRef.current.style.transform = `scaleX(${next.w})`;
      if (rightTickRef.current) rightTickRef.current.style.transform = `translate3d(${next.w - 1}px, 0, 0)`;
    }
  });

  return (
    <div className="pointer-events-none select-none pb-1" style={{ contain: "layout style" }}>
      <div className="relative mb-1 h-[10px]">
        <div
          ref={labelRef}
          className="absolute left-0 top-0 whitespace-nowrap font-mono text-[10px] leading-none text-white/55"
          style={{ transform: `translate3d(${initial.w * 0.5}px, 0, 0) translateX(-50%)` }}
        >
          {initial.label}
        </div>
      </div>
      <div className="relative h-[6px] w-[160px]">
        <span
          ref={lineRef}
          className="absolute bottom-0 left-0 h-px w-px origin-left bg-white/40"
          style={{ transform: `scaleX(${initial.w})` }}
        />
        <span className="absolute bottom-0 left-0 h-1.5 w-px bg-white/40" />
        <span
          ref={rightTickRef}
          className="absolute bottom-0 left-0 h-1.5 w-px bg-white/40"
          style={{ transform: `translate3d(${initial.w - 1}px, 0, 0)` }}
        />
      </div>
      <div className="mt-1.5 text-[9px] leading-none text-white/35">
        Stellar data:{" "}
        <a
          href="https://codeberg.org/astronexus/hyg"
          target="_blank"
          rel="noopener noreferrer"
          className="pointer-events-auto underline decoration-white/20 underline-offset-2 transition-colors hover:text-white/65"
        >
          HYG Database
        </a>
      </div>
    </div>
  );
}

function Tray({
  onPointerDownSticky,
  hidden,
}: {
  onPointerDownSticky: (e: React.PointerEvent, color: NoteColor) => void;
  hidden: boolean;
}) {
  const { t } = useI18n();
  const reduceMotion = useHydratedReducedMotion();
  const mid = (NOTE_COLOR_KEYS.length - 1) / 2;
  const [hovering, setHovering] = useState(false);
  const paused = hidden || hovering || reduceMotion;

  return (
    <div className="wall-enter-up pointer-events-none absolute inset-x-0 bottom-6 z-40 flex justify-center">
      <motion.div
        className="glass pointer-events-auto flex flex-col items-center rounded-[14px] px-5 py-4"
        data-no-pan=""
        initial={false}
        animate={{ y: hidden ? 130 : 0, opacity: hidden ? 0 : 1 }}
        // CSS (wall-enter-up on the wrapper) plays the entrance; framer only drives
        // the quick show/hide while composing.
        transition={{ type: "spring", stiffness: 260, damping: 26 }}
        onPointerEnter={() => setHovering(true)}
        onPointerLeave={() => setHovering(false)}
      >
        <div className="flex items-end gap-2.5">
          {NOTE_COLOR_KEYS.map((c, i) => (
            <div
              key={c}
              className={paused ? undefined : "wall-tray-wave"}
              style={paused ? undefined : { animationDelay: `${3 + i * 0.2}s` }}
            >
              <motion.button
                type="button"
                onPointerDown={(e) => onPointerDownSticky(e, c)}
                onPointerEnter={() => wallAudio.playTrayHover(i)}
                aria-label={format(t.wall.trayDragAria, { color: c })}
                whileHover={{ y: -8, scale: 1.08 }}
                transition={{ type: "spring", stiffness: 320, damping: 17 }}
                style={{
                  rotate: (i - mid) * 4,
                  background: NOTE_COLORS[c].bg,
                  boxShadow: "0 5px 12px rgba(0,0,0,0.42), inset 0 1px 0 rgba(255,255,255,0.3)",
                  touchAction: "none",
                }}
                className="relative h-[46px] w-[46px] shrink-0 cursor-grab rounded-[4px] active:cursor-grabbing"
              >
                <span
                  aria-hidden
                  className="absolute -top-[5px] left-1/2 h-2.5 w-7 -translate-x-1/2 rounded-[1px]"
                  style={{ background: "rgba(255,255,255,0.32)" }}
                />
              </motion.button>
            </div>
          ))}
        </div>
      </motion.div>
    </div>
  );
}
