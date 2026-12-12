"use client";

import {
  AnimatePresence,
  motion,
  useMotionValue,
  useSpring,
  useTransform,
  useVelocity,
} from "framer-motion";
import { memo, useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import {
  NOTE_COLORS,
  NOTE_COLOR_KEYS,
  NOTE_MAX_BODY,
  NOTE_MAX_NAME,
  bodyHasLink,
  type NoteColor,
  type WallNote,
} from "@/app/services/wall";
import { useI18n } from "@/app/i18n/context";
import { format } from "@/app/i18n/format";
import {
  COMPOSE_METRICS,
  NOTE_BODY,
  NOTE_RADIUS,
  NOTE_TAPE,
  composeCardBoxShadow,
  tapeBoxShadow,
} from "./noteSpec";
import { TurnstileWidget, WALL_TURNSTILE_ENABLED } from "./TurnstileWidget";
import { wallAudio } from "./wallAudio";

interface StickyNoteProps {
  note: WallNote;
  submitting?: boolean;
  canvasW?: number;
  canvasH?: number;
  // Set true once a Turnstile token is in hand (or when Turnstile is disabled),
  // gating the confirm button.
  verified?: boolean;
  errorMessage?: string | null;
  // Begin a custom pointer-drag of the compose draft. Wall-client tracks the
  // pointer via the viewport's screenToWorld and updates the draft x/y, so the
  // drag stays scale-correct inside the zoomed world layer (framer drag wouldn't).
  onComposeDragStart?: (e: React.PointerEvent) => void;
  onBodyChange?: (v: string) => void;
  onNameChange?: (v: string) => void;
  onColorChange?: (c: NoteColor) => void;
  // Receives a fresh Turnstile token (or "" when it expires / errors).
  onTurnstileToken?: (token: string) => void;
  onConfirm?: () => void;
  onCancel?: () => void;
}

// DOM compose-draft sticky note (only 0 or 1 exists at a time).
// Placed notes are rendered on GPU via NotesCanvas.tsx + noteLayout.ts, and both
// paths share visual geometry and tokens from noteSpec.ts.
export const StickyNote = memo(function StickyNote({
  note,
  submitting = false,
  canvasW = 0,
  canvasH = 0,
  verified = false,
  errorMessage = null,
  onComposeDragStart,
  onBodyChange,
  onNameChange,
  onColorChange,
  onTurnstileToken,
  onConfirm,
  onCancel,
}: StickyNoteProps) {
  const { t } = useI18n();
  const palette = NOTE_COLORS[note.color];
  const m = COMPOSE_METRICS;

  const x = useMotionValue(note.x * canvasW - m.half);
  const y = useMotionValue(note.y * canvasH - m.half);
  const [dragging, setDragging] = useState(false);
  const bodyRef = useRef<HTMLTextAreaElement | null>(null);

  useEffect(() => {
    x.set(note.x * canvasW - m.half);
    y.set(note.y * canvasH - m.half);
  }, [note.x, note.y, canvasW, canvasH, m.half, x, y]);

  useEffect(() => {
    const id = window.requestAnimationFrame(() => bodyRef.current?.focus({ preventScroll: true }));
    return () => window.cancelAnimationFrame(id);
  }, []);

  // Grow the compose textarea to fit its content (collapse to measure, then set
  // to scrollHeight) so the editing card's height tracks what the placed note
  // will be — instead of being frozen at a fixed row count.
  const resizeBody = useCallback(() => {
    const el = bodyRef.current;
    if (!el) return;
    el.style.height = "auto";
    el.style.height = `${el.scrollHeight}px`;
  }, []);

  useLayoutEffect(() => {
    resizeBody();
  }, [note.body, resizeBody]);

  // Tilt against horizontal velocity, like the note lags behind the hand.
  const xVel = useVelocity(x);
  const smoothVel = useSpring(xVel, { stiffness: 170, damping: 40, mass: 0.7 });
  const sway = useTransform(smoothVel, [-1800, 0, 1800], [-12, 0, 12], { clamp: true });
  const rotate = useTransform(sway, (s) => note.rot + s);

  const hasLink = bodyHasLink(note.body);
  const canConfirm = note.body.trim().length > 0 && !submitting && verified && !hasLink;
  const onKey = (e: React.KeyboardEvent) => {
    if ((e.metaKey || e.ctrlKey) && e.key === "Enter" && canConfirm) onConfirm?.();
    if (e.key === "Escape") onCancel?.();
  };

  return (
    <motion.div
      className="group absolute left-0 top-0 will-change-transform"
      data-no-pan=""
      style={{ x, y, rotate, zIndex: 60, contain: "layout style" }}
      initial={{ opacity: 0, scale: 0.6 }}
      animate={{ opacity: 1, scale: dragging ? 1.05 : 1 }}
      exit={{ opacity: 0, scale: 0.66, transition: { duration: 0.16 } }}
      transition={{ type: "spring", stiffness: 440, damping: 24 }}
    >
      {/* Top drag-handle tape — peels up in 3D on grab. */}
      <motion.div
        aria-hidden
        onPointerDown={(e) => {
          e.preventDefault();
          setDragging(true);
          onComposeDragStart?.(e);
          window.addEventListener("pointerup", () => setDragging(false), { once: true });
        }}
        className="absolute left-1/2 z-20 -translate-x-1/2 cursor-grab touch-none active:cursor-grabbing"
        style={{
          top: m.tapeTop,
          width: NOTE_TAPE.compose.w,
          height: NOTE_TAPE.compose.h,
          borderRadius: NOTE_TAPE.radius,
          background: `rgba(255,255,255,${NOTE_TAPE.compose.alpha})`,
          transformOrigin: "bottom center",
        }}
        animate={
          dragging
            ? { rotateX: -62, y: -6, transformPerspective: 720, boxShadow: tapeBoxShadow(true) }
            : { rotateX: 0, y: 0, boxShadow: tapeBoxShadow(false) }
        }
        transition={{ type: "spring", stiffness: 380, damping: 20 }}
      />

      <div
        className="flex flex-col"
        style={{
          width: m.width,
          minHeight: m.minCardH,
          borderRadius: NOTE_RADIUS,
          paddingLeft: m.padX,
          paddingRight: m.padX,
          paddingTop: m.padTop,
          paddingBottom: m.padBottom,
          background: palette.bg,
          color: palette.ink,
          boxShadow: composeCardBoxShadow(palette.edge),
        }}
      >
        <textarea
          ref={bodyRef}
          value={note.body}
          maxLength={NOTE_MAX_BODY}
          rows={1}
          onChange={(e) => {
            onBodyChange?.(e.target.value);
            resizeBody();
          }}
          onKeyDown={onKey}
          placeholder={t.wall.bodyPlaceholder}
          className="font-hand w-full resize-none select-text bg-transparent outline-hidden placeholder:opacity-60"
          style={{
            color: palette.ink,
            fontSize: NOTE_BODY.fontSize,
            lineHeight: NOTE_BODY.composeLineHeight,
            minHeight: `${NOTE_BODY.composeLineHeight * 2}em`,
          }}
        />

        <div className="mt-2 flex items-center gap-1.5">
          {NOTE_COLOR_KEYS.map((c, idx) => (
            <button
              key={c}
              type="button"
              aria-label={format(t.wall.colorAria, { color: c })}
              onClick={() => {
                wallAudio.playColorTap(idx);
                onColorChange?.(c);
              }}
              className="h-4 w-4 rounded-full transition-transform hover:scale-110"
              style={{
                background: NOTE_COLORS[c].bg,
                outline: note.color === c ? `2px solid ${palette.ink}` : "1px solid rgba(0,0,0,0.12)",
                outlineOffset: 1,
              }}
            />
          ))}
          <span className="ml-auto text-[10px] tabular-nums" style={{ opacity: 0.5 }}>
            {note.body.length}/{NOTE_MAX_BODY}
          </span>
        </div>

        {hasLink && (
          <div
            role="status"
            className="mt-1.5 text-[11px] leading-snug"
            style={{ color: palette.ink, opacity: 0.72 }}
          >
            {t.wall.noLinksHint}
          </div>
        )}

        <input
          value={note.name}
          maxLength={NOTE_MAX_NAME}
          onChange={(e) => onNameChange?.(e.target.value)}
          onKeyDown={onKey}
          placeholder={t.wall.namePlaceholder}
          className="mt-2 w-full select-text border-b bg-transparent pb-1 text-[13px] outline-hidden placeholder:opacity-60"
          style={{ color: palette.ink, borderColor: "rgba(0,0,0,0.14)" }}
        />

        {/* Turnstile: shown only until verified, then collapses away with an
            animated height transition (no abrupt disappear). interaction-only
            keeps it invisible for passive passes; inert when no site key. */}
        <AnimatePresence initial={false}>
          {WALL_TURNSTILE_ENABLED && !verified && (
            <motion.div
              key="turnstile"
              initial={{ height: 0, opacity: 0 }}
              animate={{ height: "auto", opacity: 1 }}
              exit={{ height: 0, opacity: 0 }}
              transition={{ duration: 0.34, ease: [0.22, 1, 0.36, 1] }}
              style={{ overflow: "hidden" }}
            >
              <div className="flex flex-col items-center gap-1 pt-2.5 text-center">
                <TurnstileWidget onToken={(token) => onTurnstileToken?.(token)} />
                <div className="text-[10px] tracking-wide" style={{ color: palette.ink, opacity: 0.5 }}>
                  {t.wall.verifyHint}
                </div>
              </div>
            </motion.div>
          )}
        </AnimatePresence>

        {errorMessage && (
          <div
            role="alert"
            className="mt-2 text-[11px] leading-snug"
            style={{ color: palette.ink, opacity: 0.85 }}
          >
            {errorMessage}
          </div>
        )}

        <div className="mt-2.5 flex items-center gap-2">
          <button
            type="button"
            onClick={onCancel}
            className="rounded-md px-2 py-1 text-[12px] font-medium transition-opacity hover:opacity-70"
            style={{ color: palette.ink, opacity: 0.65 }}
          >
            {t.wall.cancel}
          </button>
          <button
            type="button"
            onClick={onConfirm}
            disabled={!canConfirm}
            className="ml-auto rounded-md px-3 py-1.5 text-[12px] font-semibold transition-transform active:scale-95"
            style={{
              background: palette.ink,
              color: palette.bg,
              opacity: canConfirm ? 1 : 0.4,
              cursor: canConfirm ? "pointer" : "not-allowed",
            }}
          >
            {submitting ? t.wall.submitting : t.wall.submit}
          </button>
        </div>
      </div>
    </motion.div>
  );
});
