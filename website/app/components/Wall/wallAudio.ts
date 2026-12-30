"use client";

// Procedural Nintendo-inspired spatial UI audio engine (Switch / Animal Crossing / Wii feel).
// Uses zero external audio files: warm marimba/kalimba harmonic bodies, soft silk-air
// transients, wide logarithmic velocity scaling, dual procedural stereo algorithmic reverbs
// (Warm Studio Room + Airy Shimmer Hall) driven by cursor turning curvature, and automatic
// AudioContext unlock on the first user gesture.

const SOUND_STORAGE_KEY = "wall_sound_enabled";

// C-major pentatonic frequencies (Hz) for crisp UI actions.
const PENTA_C5 = [523.25, 587.33, 659.25, 783.99, 880.0, 1046.5] as const;

// 9-step C-major pentatonic mechanical-detent register (E4 → B5).
// Wide enough for a clear slow→fast speed gradient while staying crisp and tactile.
const BRUSH_SCALE = [
  329.63, // E4
  392.0,  // G4
  440.0,  // A4
  523.25, // C5
  587.33, // D5
  659.25, // E5
  783.99, // G5
  880.0,  // A5
  987.77, // B5
] as const;

export interface BrushMotion {
  /** Uncapped screen cursor velocity in CSS px/s (typically 80..6500+). */
  speedPx: number;
  /** Smoothed cursor curvature / turning intensity in [0, 1]. */
  turn01: number;
  /** Signed turning direction in [-1, 1] (CW vs CCW) for stereo spatial bloom. */
  turnSign: number;
  /** Horizontal viewport position in [-1, 1] for subtle stereo placement. */
  panX: number;
  /** Nearby cards currently stirred by the cursor wake. */
  cardCount: number;
}

interface AudioBuses {
  ctx: AudioContext;
  master: GainNode;
  dry: GainNode;
  roomSend: GainNode;
  hallSend: GainNode;
}

function clamp(v: number, lo: number, hi: number): number {
  return v < lo ? lo : v > hi ? hi : v;
}

// Synthesize a tight warm wooden desk/room impulse response (~0.28s stereo)
// suited to crisp mechanical clicks during gentle cursor arcs.
function buildWarmRoomIR(ctx: AudioContext): AudioBuffer {
  const sr = ctx.sampleRate;
  const dur = 0.28;
  const len = Math.floor(sr * dur);
  const buf = ctx.createBuffer(2, len, sr);
  const taps = [
    { ms: 6.5, gainL: 0.36, gainR: 0.20 },
    { ms: 12.8, gainL: 0.18, gainR: 0.32 },
    { ms: 20.5, gainL: 0.22, gainR: 0.15 },
    { ms: 31.0, gainL: 0.12, gainR: 0.18 },
  ];

  for (let ch = 0; ch < 2; ch++) {
    const out = buf.getChannelData(ch);
    for (const tap of taps) {
      const idx = Math.min(len - 1, Math.floor((tap.ms / 1000) * sr));
      out[idx] += ch === 0 ? tap.gainL : tap.gainR;
    }
    let lp = 0;
    const preSamples = Math.floor(0.010 * sr);
    for (let i = preSamples; i < len; i++) {
      const t = (i - preSamples) / sr;
      const env = Math.exp(-t * 11.5) * Math.min(1, t / 0.012);
      const raw = (Math.random() * 2 - 1) * env;
      lp += (raw - lp) * 0.24;
      out[i] += lp * 0.30;
    }
  }
  return buf;
}

// Synthesize a clean, well-damped stereo plate/chamber impulse response (~0.72s stereo)
// so sharp cursor turns add crisp acoustic space without muddying mechanical ticks.
function buildShimmerHallIR(ctx: AudioContext): AudioBuffer {
  const sr = ctx.sampleRate;
  const dur = 0.72;
  const len = Math.floor(sr * dur);
  const buf = ctx.createBuffer(2, len, sr);
  const preDelayS = 0.014;
  const preSamples = Math.floor(preDelayS * sr);

  const early = [
    { ms: 16, l: 0.22, r: 0.08 },
    { ms: 28, l: 0.09, r: 0.24 },
    { ms: 44, l: 0.17, r: 0.10 },
    { ms: 64, l: 0.08, r: 0.15 },
  ];

  for (let ch = 0; ch < 2; ch++) {
    const out = buf.getChannelData(ch);
    for (const e of early) {
      const idx = Math.min(len - 1, Math.floor((e.ms / 1000) * sr));
      out[idx] += ch === 0 ? e.l : e.r;
    }
    let lp = 0;
    let hpState = 0;
    let prevIn = 0;
    for (let i = preSamples; i < len; i++) {
      const t = (i - preSamples) / sr;
      const fadeIn = Math.min(1, t / 0.028);
      const decay = Math.exp(-t * 4.8);
      const raw = (Math.random() * 2 - 1) * fadeIn * decay;
      hpState = 0.95 * (hpState + raw - prevIn);
      prevIn = raw;
      const damp = Math.max(0.14, 0.38 - t * 0.26);
      lp += (hpState - lp) * damp;
      out[i] += lp * 0.28;
    }
  }
  return buf;
}

class WallAudioEngine {
  private ctx: AudioContext | null = null;
  private buses: AudioBuses | null = null;
  private noiseBuf: AudioBuffer | null = null;
  private enabled = true;
  private volume = 0.7;
  private brushSpeedCap = 5600;
  private turnReverb = 1.0;
  private initializedPref = false;
  private lastPlayed = new Map<string, number>();

  setVolume(v: number): void {
    this.volume = clamp(v, 0, 2);
    if (this.buses && this.ctx) {
      this.buses.master.gain.setTargetAtTime(this.volume, this.ctx.currentTime, 0.015);
    }
  }

  setBrushParams(speedCapPx: number, turnReverb: number): void {
    this.brushSpeedCap = clamp(speedCapPx, 1600, 12000);
    this.turnReverb = clamp(turnReverb, 0, 2.5);
  }

  private loadPref(): void {
    if (this.initializedPref) return;
    this.initializedPref = true;
    if (typeof localStorage === "undefined") return;
    try {
      const saved = localStorage.getItem(SOUND_STORAGE_KEY);
      if (saved === "0") this.enabled = false;
      else if (saved === "1") this.enabled = true;
    } catch {
      // private mode — keep default enabled
    }
  }

  isEnabled(): boolean {
    this.loadPref();
    return this.enabled;
  }

  setEnabled(next: boolean): void {
    this.loadPref();
    this.enabled = next;
    try {
      localStorage.setItem(SOUND_STORAGE_KEY, next ? "1" : "0");
    } catch {
      // ignore
    }
    if (next) {
      this.playToggleOn();
    }
  }

  private ensureContext(): AudioContext | null {
    this.loadPref();
    if (!this.enabled || typeof window === "undefined") return null;
    if (!this.ctx) {
      const Ctx =
        window.AudioContext ||
        (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext;
      if (!Ctx) return null;
      try {
        this.ctx = new Ctx();
      } catch {
        return null;
      }
    }
    if (this.ctx.state === "suspended") {
      // Best-effort resume; browsers ignore if outside a user gesture.
      void this.ctx.resume().catch(() => {});
    }
    return this.ctx.state === "running" || this.ctx.state === "suspended" ? this.ctx : null;
  }

  // Only emit sound when AudioContext is actually running (avoids queuing stale
  // sounds during passive pointer moves before the user's first click/tap).
  private getActiveContext(requireRunning = false): AudioContext | null {
    const ctx = this.ensureContext();
    if (!ctx) return null;
    if (requireRunning && ctx.state !== "running") return null;
    return ctx;
  }

  private ensureBuses(ctx: AudioContext): AudioBuses {
    if (this.buses && this.buses.ctx === ctx) return this.buses;

    const master = ctx.createGain();
    master.gain.value = this.volume;

    // Gentle safety limiter keeps lush layered sweeps + reverb tails warm and clip-free.
    const limiter = ctx.createDynamicsCompressor();
    limiter.threshold.value = -10;
    limiter.knee.value = 12;
    limiter.ratio.value = 4;
    limiter.attack.value = 0.005;
    limiter.release.value = 0.12;
    master.connect(limiter);
    limiter.connect(ctx.destination);

    const dry = ctx.createGain();
    dry.gain.value = 1;
    dry.connect(master);

    // Warm Wooden Room send bus
    const roomSend = ctx.createGain();
    roomSend.gain.value = 1;
    const roomConv = ctx.createConvolver();
    roomConv.buffer = buildWarmRoomIR(ctx);
    const roomReturn = ctx.createGain();
    roomReturn.gain.value = 0.62;
    roomSend.connect(roomConv);
    roomConv.connect(roomReturn);
    roomReturn.connect(master);

    // Airy Shimmer Hall send bus
    const hallSend = ctx.createGain();
    hallSend.gain.value = 1;
    const hallConv = ctx.createConvolver();
    hallConv.buffer = buildShimmerHallIR(ctx);
    const hallReturn = ctx.createGain();
    hallReturn.gain.value = 0.72;
    hallSend.connect(hallConv);
    hallConv.connect(hallReturn);
    hallReturn.connect(master);

    this.buses = { ctx, master, dry, roomSend, hallSend };
    return this.buses;
  }

  private throttle(key: string, minGapMs: number): boolean {
    const now = performance.now();
    const prev = this.lastPlayed.get(key) ?? 0;
    if (now - prev < minGapMs) return false;
    this.lastPlayed.set(key, now);
    return true;
  }

  private getNoiseBuffer(ctx: AudioContext): AudioBuffer {
    if (this.noiseBuf && this.noiseBuf.sampleRate === ctx.sampleRate) {
      return this.noiseBuf;
    }
    const len = Math.floor(ctx.sampleRate * 0.22);
    const buf = ctx.createBuffer(1, len, ctx.sampleRate);
    const data = buf.getChannelData(0);
    for (let i = 0; i < len; i++) {
      data[i] = Math.random() * 2 - 1;
    }
    this.noiseBuf = buf;
    return buf;
  }

  private connectSpatial(
    ctx: AudioContext,
    source: AudioNode,
    pan: number,
    dryLevel: number,
    roomLevel: number,
    hallLevel: number,
  ): void {
    const buses = this.ensureBuses(ctx);
    let out: AudioNode = source;
    if (Math.abs(pan) > 0.01 && typeof ctx.createStereoPanner === "function") {
      const panner = ctx.createStereoPanner();
      panner.pan.value = clamp(pan, -0.9, 0.9);
      source.connect(panner);
      out = panner;
    }
    if (dryLevel > 0.001) {
      if (dryLevel >= 0.999) {
        out.connect(buses.dry);
      } else {
        const g = ctx.createGain();
        g.gain.value = dryLevel;
        out.connect(g);
        g.connect(buses.dry);
      }
    }
    if (roomLevel > 0.002) {
      const g = ctx.createGain();
      g.gain.value = roomLevel;
      out.connect(g);
      g.connect(buses.roomSend);
    }
    if (hallLevel > 0.002) {
      const g = ctx.createGain();
      g.gain.value = hallLevel;
      out.connect(g);
      g.connect(buses.hallSend);
    }
  }

  private tone(
    ctx: AudioContext,
    opts: {
      type?: OscillatorType;
      f0: number;
      f1?: number;
      startOffset?: number;
      attack?: number;
      duration: number;
      gain: number;
      lowpass?: number;
      lowpassQ?: number;
      pan?: number;
      dry?: number;
      room?: number;
      hall?: number;
    },
  ): void {
    const t0 = ctx.currentTime + (opts.startOffset ?? 0);
    const attack = opts.attack ?? 0.006;
    const end = t0 + opts.duration;

    const osc = ctx.createOscillator();
    osc.type = opts.type ?? "sine";
    osc.frequency.setValueAtTime(opts.f0, t0);
    if (opts.f1 !== undefined && opts.f1 !== opts.f0) {
      osc.frequency.exponentialRampToValueAtTime(Math.max(20, opts.f1), end);
    }

    const peak = Math.max(0.0002, opts.gain);
    const g = ctx.createGain();
    g.gain.setValueAtTime(0.0001, t0);
    g.gain.linearRampToValueAtTime(peak, t0 + attack);
    g.gain.exponentialRampToValueAtTime(0.0001, end);

    if (opts.lowpass) {
      const filt = ctx.createBiquadFilter();
      filt.type = "lowpass";
      filt.frequency.setValueAtTime(opts.lowpass, t0);
      if (opts.lowpassQ !== undefined) filt.Q.setValueAtTime(opts.lowpassQ, t0);
      osc.connect(filt);
      filt.connect(g);
    } else {
      osc.connect(g);
    }

    this.connectSpatial(
      ctx,
      g,
      opts.pan ?? 0,
      opts.dry ?? 1,
      opts.room ?? 0,
      opts.hall ?? 0,
    );
    osc.start(t0);
    osc.stop(end + 0.02);
  }

  private airBurst(
    ctx: AudioContext,
    opts: {
      startOffset?: number;
      attack?: number;
      duration: number;
      gain: number;
      freqStart: number;
      freqEnd?: number;
      q?: number;
      pan?: number;
      dry?: number;
      room?: number;
      hall?: number;
    },
  ): void {
    const t0 = ctx.currentTime + (opts.startOffset ?? 0);
    const attack = opts.attack ?? 0.008;
    const end = t0 + opts.duration;

    const src = ctx.createBufferSource();
    src.buffer = this.getNoiseBuffer(ctx);

    const filt = ctx.createBiquadFilter();
    filt.type = "bandpass";
    filt.Q.setValueAtTime(opts.q ?? 1.8, t0);
    filt.frequency.setValueAtTime(opts.freqStart, t0);
    if (opts.freqEnd !== undefined) {
      filt.frequency.exponentialRampToValueAtTime(Math.max(80, opts.freqEnd), end);
    }

    const peak = Math.max(0.0002, opts.gain);
    const g = ctx.createGain();
    g.gain.setValueAtTime(0.0001, t0);
    g.gain.linearRampToValueAtTime(peak, t0 + attack);
    g.gain.exponentialRampToValueAtTime(0.0001, end);

    src.connect(filt);
    filt.connect(g);
    this.connectSpatial(
      ctx,
      g,
      opts.pan ?? 0,
      opts.dry ?? 1,
      opts.room ?? 0,
      opts.hall ?? 0,
    );
    src.start(t0);
    src.stop(end + 0.02);
  }

  // Warm confirmation chime when enabling audio.
  private playToggleOn(): void {
    const ctx = this.getActiveContext(false);
    if (!ctx) return;
    this.tone(ctx, { type: "triangle", f0: 783.99, duration: 0.095, gain: 0.075, lowpass: 2600, room: 0.18 });
    this.tone(ctx, { type: "sine", f0: 1046.5, startOffset: 0.055, duration: 0.16, gain: 0.08, room: 0.24 });
  }

  // Switch-style tiny wooden cursor tick on button / capsule hover.
  playHoverTick(pitchOffset = 0): void {
    if (!this.throttle("hover", 48)) return;
    const ctx = this.getActiveContext(true);
    if (!ctx) return;
    const base = 760 * Math.pow(1.045, pitchOffset);
    this.tone(ctx, { type: "triangle", f0: base, f1: base * 1.16, duration: 0.032, gain: 0.036, lowpass: 2300, room: 0.1 });
  }

  // Mode capsule switch: crisp ascending marimba interval unique per mode index.
  playModeSwitch(modeIndex: number): void {
    if (!this.throttle("mode", 70)) return;
    const ctx = this.getActiveContext(false);
    if (!ctx) return;
    const root = PENTA_C5[clamp(modeIndex, 0, PENTA_C5.length - 1)];
    this.tone(ctx, { type: "triangle", f0: root * 0.75, f1: root * 0.78, duration: 0.08, gain: 0.07, lowpass: 2400, room: 0.22 });
    this.tone(ctx, { type: "sine", f0: root, startOffset: 0.045, duration: 0.15, gain: 0.08, room: 0.26, hall: 0.1 });
    this.tone(ctx, { type: "sine", f0: root * 1.5, startOffset: 0.085, duration: 0.19, gain: 0.044, room: 0.24, hall: 0.16 });
    this.airBurst(ctx, { duration: 0.06, gain: 0.018, freqStart: 1200, freqEnd: 2400, q: 1.5, room: 0.2 });
  }

  // Crisp mechanical detent tick (precision dial / Switch menu ratchet):
  // - Preserves the original snappy short tick DNA with a machined micro-click transient
  // - Wide logarithmic speed dynamic range (90 px/s → 5600+ px/s) so normal sweeps never saturate
  // - Clean turn-reactive acoustic reverb: straight lines stay dry & tight, gentle arcs add
  //   short wooden room warmth, and sharp corners trail cleanly into a stereo chamber/plate tail.
  playCardBrush(input: BrushMotion | number): void {
    const motion: BrushMotion =
      typeof input === "number"
        ? { speedPx: 90 + input * 4200, turn01: 0, turnSign: 0, panX: 0, cardCount: 1 }
        : input;

    const minSpd = 90;
    const maxSpd = Math.max(1800, this.brushSpeedCap);
    const speedPx = Math.max(minSpd, motion.speedPx);
    const s = clamp(Math.log(speedPx / minSpd) / Math.log(maxSpd / minSpd), 0, 1);
    const turn = clamp(motion.turn01, 0, 1);

    // Responsive mechanical cadence: calm slow ticks (~90ms) accelerating cleanly (~48ms) on flicks.
    const minGapMs = Math.round(92 - s * 44);
    if (!this.throttle("brush", minGapMs)) return;

    const ctx = this.getActiveContext(true);
    if (!ctx) return;

    // Monotonic velocity-mapped pentatonic register with tiny organic pitch jitter.
    const idx = Math.min(BRUSH_SCALE.length - 1, Math.floor(s * BRUSH_SCALE.length));
    const jitter = 0.988 + Math.random() * 0.024;
    const f = BRUSH_SCALE[idx] * jitter;
    const pan = clamp(motion.panX * 0.38 + motion.turnSign * turn * 0.22, -0.75, 0.75);

    // Turn-reactive acoustic space strictly on the tick itself (dry always stays 1.0 & crisp).
    const rev = this.turnReverb;
    const roomSend = rev * (0.04 + Math.sin(Math.min(1, turn * 1.15) * Math.PI * 0.85) * 0.36);
    const hallSend = rev * (Math.pow(turn, 1.5) * 0.64);

    // 1) Solid machined-housing low knock (adds tactile physical weight to each notch)
    this.tone(ctx, {
      type: "sine",
      f0: f * 0.54,
      f1: f * 0.42,
      attack: 0.0012,
      duration: 0.026 - s * 0.006,
      gain: 0.014 + (1 - s) * 0.008,
      pan,
      dry: 1,
      room: roomSend * 0.7,
      hall: hallSend * 0.45,
    });

    // 2) Tight pitch-carrying detent body (snappier 30-42ms envelope preserves clear speed gradient)
    const bodyDur = 0.042 - s * 0.012;
    this.tone(ctx, {
      type: "sine",
      f0: f * 0.88,
      f1: f * 1.09,
      attack: 0.0015,
      duration: bodyDur,
      gain: 0.018 + s * 0.024,
      pan,
      dry: 1,
      room: roomSend,
      hall: hallSend,
    });

    // 3) Machined gear-pawl snap (crisp 12ms downward transient for unmistakable mechanical click)
    this.tone(ctx, {
      type: "triangle",
      f0: f * 2.9,
      f1: f * 1.35,
      attack: 0.001,
      duration: 0.012,
      gain: 0.014 + s * 0.022,
      lowpass: 3400 + s * 3400,
      lowpassQ: 1.4,
      pan,
      dry: 1,
      room: roomSend * 0.9,
      hall: hallSend * 0.85,
    });

    // 4) Razor-tight ceramic/metal detent impulse burst
    this.airBurst(ctx, {
      attack: 0.001,
      duration: 0.011 + (1 - s) * 0.006,
      gain: 0.016 + s * 0.022,
      freqStart: 2400 + s * 2800,
      freqEnd: 1100 + s * 600,
      q: 3.0,
      pan,
      dry: 1,
      room: roomSend * 0.85,
      hall: hallSend * 0.9,
    });
  }

  // Stack Peek: soft upward bubble pop + subtle paper slip when focusing a card.
  playCardPeek(): void {
    if (!this.throttle("peek", 75)) return;
    const ctx = this.getActiveContext(true);
    if (!ctx) return;
    this.tone(ctx, { type: "sine", f0: 440, f1: 680, duration: 0.068, gain: 0.044, room: 0.18 });
    this.tone(ctx, { type: "triangle", f0: 880, startOffset: 0.018, duration: 0.055, gain: 0.022, lowpass: 2200, room: 0.22 });
    this.airBurst(ctx, { duration: 0.042, gain: 0.013, freqStart: 1900, freqEnd: 1100, q: 1.6, room: 0.15 });
  }

  // Empty-desk shockwave click: bouncy low-mid water-ripple thump + bright droplet.
  playShockwave(): void {
    if (!this.throttle("shockwave", 100)) return;
    const ctx = this.getActiveContext(false);
    if (!ctx) return;
    this.tone(ctx, { type: "sine", f0: 210, f1: 92, duration: 0.17, gain: 0.10, room: 0.22 });
    this.tone(ctx, { type: "triangle", f0: 460, f1: 740, startOffset: 0.02, duration: 0.13, gain: 0.052, lowpass: 2400, room: 0.28, hall: 0.14 });
    this.tone(ctx, { type: "sine", f0: 987.77, startOffset: 0.05, duration: 0.16, gain: 0.032, room: 0.26, hall: 0.22 });
  }

  // 6-color sticky tray hover: plays a cute C5 pentatonic xylophone scale across the 6 swatches!
  playTrayHover(colorIndex: number): void {
    if (!this.throttle("trayHover", 36)) return;
    const ctx = this.getActiveContext(true);
    if (!ctx) return;
    const f = PENTA_C5[clamp(colorIndex, 0, PENTA_C5.length - 1)];
    this.tone(ctx, { type: "triangle", f0: f, f1: f * 1.02, duration: 0.088, gain: 0.05, lowpass: 2800, room: 0.18 });
  }

  // Peeling a sticky off the tray: Nintendo Switch icon pick-up elastic pop + tape peel.
  playTrayPick(colorIndex: number): void {
    if (!this.throttle("trayPick", 60)) return;
    const ctx = this.getActiveContext(false);
    if (!ctx) return;
    const f = PENTA_C5[clamp(colorIndex, 0, PENTA_C5.length - 1)];
    this.tone(ctx, { type: "sine", f0: f * 0.56, f1: f * 1.05, duration: 0.085, gain: 0.08, room: 0.18 });
    this.airBurst(ctx, { duration: 0.065, gain: 0.022, freqStart: 1600, freqEnd: 3200, q: 1.4, room: 0.15 });
  }

  // Landing a compose draft onto the board.
  playDraftDrop(): void {
    if (!this.throttle("drop", 60)) return;
    const ctx = this.getActiveContext(false);
    if (!ctx) return;
    this.tone(ctx, { type: "sine", f0: 360, f1: 230, duration: 0.075, gain: 0.072, room: 0.18 });
    this.tone(ctx, { type: "triangle", f0: 660, startOffset: 0.025, duration: 0.085, gain: 0.044, lowpass: 2200, room: 0.2 });
  }

  // Swatch tap inside compose card.
  playColorTap(colorIndex: number): void {
    if (!this.throttle("colorTap", 35)) return;
    const ctx = this.getActiveContext(false);
    if (!ctx) return;
    const f = PENTA_C5[clamp(colorIndex, 0, PENTA_C5.length - 1)];
    this.tone(ctx, { type: "sine", f0: f * 0.9, f1: f * 1.04, duration: 0.058, gain: 0.058, room: 0.15 });
  }

  // Posting a note succeeds: joyous Nintendo-style C major triad arpeggio chime!
  playPostSuccess(): void {
    const ctx = this.getActiveContext(false);
    if (!ctx) return;
    const chord = [523.25, 659.25, 783.99, 1046.5];
    chord.forEach((f, i) => {
      const last = i === chord.length - 1;
      this.tone(ctx, {
        type: last ? "sine" : "triangle",
        f0: f,
        startOffset: i * 0.052,
        duration: last ? 0.32 : 0.15,
        gain: last ? 0.09 : 0.072,
        lowpass: 3400,
        room: 0.26,
        hall: last ? 0.34 : 0.12,
      });
    });
  }

  // Cancelling a draft: gentle descending two-note sigh.
  playCancel(): void {
    if (!this.throttle("cancel", 60)) return;
    const ctx = this.getActiveContext(false);
    if (!ctx) return;
    this.tone(ctx, { type: "triangle", f0: 659.25, f1: 587.33, duration: 0.072, gain: 0.058, lowpass: 2200, room: 0.16 });
    this.tone(ctx, { type: "sine", f0: 523.25, f1: 440, startOffset: 0.055, duration: 0.105, gain: 0.052, room: 0.2 });
  }

  // Deleting a note: snappy playful shrink-pop.
  playDelete(): void {
    if (!this.throttle("delete", 60)) return;
    const ctx = this.getActiveContext(false);
    if (!ctx) return;
    this.tone(ctx, { type: "sine", f0: 620, f1: 210, duration: 0.11, gain: 0.08, room: 0.16 });
    this.airBurst(ctx, { duration: 0.05, gain: 0.018, freqStart: 2200, freqEnd: 700, q: 1.5, room: 0.12 });
  }

  // Fit-to-content or minimap glide: light breezy whoosh + tiny landing bell.
  playWhoosh(): void {
    if (!this.throttle("whoosh", 130)) return;
    const ctx = this.getActiveContext(false);
    if (!ctx) return;
    this.airBurst(ctx, { duration: 0.115, gain: 0.024, freqStart: 700, freqEnd: 1900, q: 1.3, room: 0.22, hall: 0.16 });
    this.tone(ctx, { type: "sine", f0: 587.33, f1: 783.99, startOffset: 0.04, duration: 0.12, gain: 0.04, room: 0.22, hall: 0.15 });
  }
}

export const wallAudio = new WallAudioEngine();
