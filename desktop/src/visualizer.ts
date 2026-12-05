import { store } from "./store";

/**
 * Full-screen audio visualizer: soft rounded bars that grow up and down from a
 * centre line, low notes in the middle and highs towards the edges, so it reads
 * as one symmetrical shape. Levels arrive from the core (~60/s); each bar eases
 * towards its level on its own clock, rising quickly and falling slowly, so the
 * motion stays fluid at any refresh rate.
 */

/** Bars on each side of the centre; the core sends 48 bands. */
const HALF = 16;
/** Seconds to cover ~63% of the way to a new level. */
const RISE = 0.045;
const FALL = 0.24;

export class Visualizer {
  private readonly context: CanvasRenderingContext2D;
  private targets = new Float32Array(HALF);
  private values = new Float32Array(HALF);
  private lastFrame = 0;
  private lastData = 0;
  private running = false;
  private available = true;

  constructor(private readonly canvas: HTMLCanvasElement) {
    this.context = canvas.getContext("2d")!;
  }

  /** Raw band levels 0–255, lowest frequency first. */
  push(levels: number[]): void {
    if (!levels.length) return;
    // Fold the bands into HALF bars. Lows get one band each; highs are averaged
    // over wider groups, roughly how loudness is heard.
    for (let bar = 0; bar < HALF; bar++) {
      const from = Math.floor(levels.length * Math.pow(bar / HALF, 1.35));
      const to = Math.max(from + 1, Math.floor(levels.length * Math.pow((bar + 1) / HALF, 1.35)));
      let sum = 0;
      for (let i = from; i < to; i++) sum += levels[i];
      // Ease the curve so quiet passages still move and loud ones don't clip.
      this.targets[bar] = Math.pow(sum / (to - from) / 255, 1.4);
    }
    this.lastData = performance.now();
    this.start();
  }

  unavailable(): void {
    this.available = false;
    this.canvas.classList.add("unavailable");
  }

  setVisible(visible: boolean): void {
    this.canvas.classList.toggle("off", !visible || !this.available);
    if (visible) this.start();
  }

  private start(): void {
    if (this.running) return;
    this.running = true;
    this.lastFrame = performance.now();
    requestAnimationFrame(this.frame);
  }

  private frame = (now: number): void => {
    const dt = Math.min((now - this.lastFrame) / 1000, 0.1);
    this.lastFrame = now;
    // Paused or silent: settle to the resting dots.
    const live = store.isPlaying && now - this.lastData < 300;
    let moving = false;
    for (let i = 0; i < HALF; i++) {
      const target = live ? this.targets[i] : 0;
      const tau = target > this.values[i] ? RISE : FALL;
      this.values[i] += (target - this.values[i]) * (1 - Math.exp(-dt / tau));
      if (Math.abs(target - this.values[i]) > 0.002 || target > 0.002) moving = true;
    }
    this.draw();
    if (moving) requestAnimationFrame(this.frame);
    else this.running = false;
  };

  private draw(): void {
    const { canvas, context } = this;
    const ratio = window.devicePixelRatio || 1;
    const width = Math.round(canvas.clientWidth * ratio);
    const height = Math.round(canvas.clientHeight * ratio);
    if (!width || !height) return;
    if (canvas.width !== width || canvas.height !== height) {
      canvas.width = width;
      canvas.height = height;
    }
    context.clearRect(0, 0, width, height);

    const count = HALF * 2;
    const slot = width / count;
    const bar = Math.max(2 * ratio, slot * 0.56);
    const mid = height / 2;
    context.shadowColor = "rgb(255 255 255 / 0.35)";
    context.shadowBlur = 10 * ratio;

    for (let i = 0; i < count; i++) {
      // Mirror: the two centre bars are the lowest band.
      const band = i < HALF ? HALF - 1 - i : i - HALF;
      // A light blend with neighbours keeps the outline smooth.
      const left = this.values[Math.max(band - 1, 0)];
      const right = this.values[Math.min(band + 1, HALF - 1)];
      const value = this.values[band] * 0.7 + (left + right) * 0.15;
      const h = Math.max(bar, value * height * 0.96);
      const x = i * slot + (slot - bar) / 2;
      context.globalAlpha = 0.55 + 0.4 * Math.min(value * 1.6, 1);
      context.fillStyle = "#fff";
      context.beginPath();
      context.roundRect(x, mid - h / 2, bar, h, bar / 2);
      context.fill();
    }
    context.globalAlpha = 1;
  }
}
