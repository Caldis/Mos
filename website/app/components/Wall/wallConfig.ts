import type { WallMode } from "./wallModes";

export type DodgeMode = "always" | "sweep";

export interface PhysicsConfig {
  stiffness: number;
  damping: number;
  rotStiffness: number;
  rotDamping: number;
  dodgeMode: DodgeMode;
  dodgeRadius: number;
  dodgeForce: number;
  dodgeTorqueDeg: number;
  wakeDrag: number;
  wakeSpin: number;
  shockwaveRadius: number;
  shockwaveForce: number;
  peekEnabled: boolean;
  peekScale: number;
  peekPush: number;
  peekSpeedGate: number;
  morphStaggerMs: number;
}

export interface VisualAudioConfig {
  sheenStrength: number;
  dotGridOpacity: number;
  auraOpacity: number;
  soundVolume: number;
  /** Cursor speed (CSS px/s) that reaches the top of the brush pitch/timbre curve. */
  brushSpeedCap: number;
  /** Multiplier for turn-reactive room/hall reverb send on cursor brush audio. */
  turnReverb: number;
}

export interface FreeModeConfig {
  minReadableScale: number;
  showScaleBar: boolean;
  showMinimap: boolean;
}

export interface TimelineModeConfig {
  /** 0 = auto columns based on window width; >0 caps max columns. */
  maxCols: number;
  gapX: number;
  gapY: number;
  maxTiltDeg: number;
  wheelScrollGain: number;
  showTimelineRail: boolean;
  showMinimap: boolean;
}

export interface ClusterModeConfig {
  gapX: number;
  gapY: number;
  islandGap: number;
  zonePad: number;
  maxInnerCols: number;
  maxTiltDeg: number;
  minFitScale: number;
  zoneBgOpacity: number;
  showMinimap: boolean;
}

export interface WallConfig {
  physics: PhysicsConfig;
  visual: VisualAudioConfig;
  free: FreeModeConfig;
  timeline: TimelineModeConfig;
  color: ClusterModeConfig;
  region: ClusterModeConfig;
}

export const DEFAULT_WALL_CONFIG: WallConfig = {
  physics: {
    stiffness: 118,
    damping: 9.8,
    rotStiffness: 140,
    rotDamping: 10.5,
    dodgeMode: "always",
    dodgeRadius: 300,
    dodgeForce: 96,
    dodgeTorqueDeg: 8.0,
    wakeDrag: 0.45,
    wakeSpin: 4.0,
    shockwaveRadius: 640,
    shockwaveForce: 1280,
    peekEnabled: true,
    peekScale: 1.14,
    peekPush: 118,
    peekSpeedGate: 220,
    morphStaggerMs: 420,
  },
  visual: {
    sheenStrength: 0.32,
    dotGridOpacity: 0.65,
    auraOpacity: 0.75,
    soundVolume: 0.7,
    brushSpeedCap: 5600,
    turnReverb: 1.0,
  },
  free: {
    minReadableScale: 0.75,
    showScaleBar: true,
    showMinimap: true,
  },
  timeline: {
    maxCols: 0,
    gapX: 24,
    gapY: 26,
    maxTiltDeg: 1.15,
    wheelScrollGain: 1.45,
    showTimelineRail: true,
    showMinimap: false,
  },
  color: {
    gapX: 22,
    gapY: 24,
    islandGap: 96,
    zonePad: 34,
    maxInnerCols: 12,
    maxTiltDeg: 1.8,
    minFitScale: 0.36,
    zoneBgOpacity: 1.0,
    showMinimap: false,
  },
  region: {
    gapX: 22,
    gapY: 24,
    islandGap: 96,
    zonePad: 34,
    maxInnerCols: 12,
    maxTiltDeg: 1.8,
    minFitScale: 0.36,
    zoneBgOpacity: 1.0,
    showMinimap: false,
  },
};

export function cloneWallConfig(cfg: WallConfig): WallConfig {
  return {
    physics: { ...cfg.physics },
    visual: { ...cfg.visual },
    free: { ...cfg.free },
    timeline: { ...cfg.timeline },
    color: { ...cfg.color },
    region: { ...cfg.region },
  };
}

// Compute a compact diff object containing ONLY fields modified from DEFAULT_WALL_CONFIG.
export function diffWallConfig(cfg: WallConfig): Record<string, Record<string, unknown>> {
  const diff: Record<string, Record<string, unknown>> = {};
  const sections = ["physics", "visual", "free", "timeline", "color", "region"] as const;
  for (const sec of sections) {
    const cur = cfg[sec] as unknown as Record<string, unknown>;
    const def = DEFAULT_WALL_CONFIG[sec] as unknown as Record<string, unknown>;
    const changed: Record<string, unknown> = {};
    let hasAny = false;
    for (const k of Object.keys(def)) {
      if (cur[k] !== def[k]) {
        changed[k] = cur[k];
        hasAny = true;
      }
    }
    if (hasAny) diff[sec] = changed;
  }
  return diff;
}

export function formatConfigExport(cfg: WallConfig, activeMode: WallMode, diffOnly: boolean): string {
  if (diffOnly) {
    const diff = diffWallConfig(cfg);
    return JSON.stringify(
      {
        activeMode,
        changes: Object.keys(diff).length > 0 ? diff : "no changes from default",
      },
      null,
      2,
    );
  }
  return JSON.stringify({ activeMode, config: cfg }, null, 2);
}
