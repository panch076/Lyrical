import "@fontsource-variable/inter";
import { icons } from "./icons";
import { activeIndex, clearSungProgress, formatTime, renderSungText, setSungProgress, sweepProgress } from "./lyrics";
import { FALLBACK_PALETTE, extractPalette, loadImage, rgb, type RGB } from "./palette";
import { inBrowser } from "./bridge";
import { streamSpectrum } from "./web";
import { store } from "./store";
import type { Line } from "./types";
import { Visualizer } from "./visualizer";
import { fingerCount, isFinger, setupTouch } from "./touch";
import { enableZoom, pinching } from "./zoom";

const $ = <T extends HTMLElement = HTMLElement>(id: string) => document.getElementById(id) as T;
const body = document.body;

const art = $<HTMLImageElement>("art");
const column = $("column");
const lyricsPane = $("lyrics");
const bar = $("bar");
const fill = $("fill");
const elapsed = $("elapsed");
const remaining = $("remaining");
const playButton = $("play");

// MARK: Background

const canvases = [$<HTMLCanvasElement>("bg-a"), $<HTMLCanvasElement>("bg-b")];
let visibleCanvas = 0;
const BG_SIZE = 96;

/**
 * Paints the artwork, heavily blurred, into a tiny canvas. CSS scales the
 * canvas up to cover the screen, so the large blur costs almost nothing and
 * the drift animation stays on the compositor.
 */
function paintBackground(image: HTMLImageElement | null, palette: RGB[]): void {
  const next = 1 - visibleCanvas;
  const canvas = canvases[next];
  canvas.width = canvas.height = BG_SIZE;
  const context = canvas.getContext("2d")!;

  const gradient = context.createLinearGradient(0, 0, BG_SIZE, BG_SIZE);
  gradient.addColorStop(0, rgb(palette[0]));
  gradient.addColorStop(0.5, rgb(palette[4]));
  gradient.addColorStop(1, rgb(palette[8]));
  context.fillStyle = gradient;
  context.fillRect(0, 0, BG_SIZE, BG_SIZE);

  if (image) {
    // WebKitGTK only gained canvas filters recently; check before relying on them.
    if (typeof context.filter === "string") {
      context.filter = "blur(7px) saturate(1.35)";
      context.drawImage(image, -12, -12, BG_SIZE + 24, BG_SIZE + 24);
      context.filter = "none";
    } else {
      // No canvas filters: blur by repeatedly downscaling, then scaling back up.
      const small = document.createElement("canvas");
      small.width = small.height = 12;
      const s = small.getContext("2d")!;
      s.drawImage(image, 0, 0, 12, 12);
      context.imageSmoothingQuality = "high";
      context.drawImage(small, -6, -6, BG_SIZE + 12, BG_SIZE + 12);
    }
  }

  // The very first paint appears instantly; later artwork crossfades.
  if (firstPaint) canvas.classList.add("no-anim");
  canvases[visibleCanvas].classList.remove("visible");
  canvas.classList.add("visible");
  if (firstPaint) {
    void canvas.offsetHeight;
    canvas.classList.remove("no-anim");
    firstPaint = false;
  }
  visibleCanvas = next;
}

let firstPaint = true;

let artworkToken = 0;
/** What the art and background currently show; undefined before the first paint. */
let shownArtwork: string | null | undefined;

async function applyArtwork(): Promise<void> {
  // The previous artwork stays up until the new track's arrives.
  if (store.artworkUrl === undefined && shownArtwork !== undefined) return;
  const url = store.artworkUrl ?? null;
  if (url === shownArtwork) return;
  shownArtwork = url;
  const token = ++artworkToken;
  if (!url) {
    art.removeAttribute("src");
    paintBackground(null, FALLBACK_PALETTE);
    return;
  }
  try {
    const image = await loadImage(url);
    if (token !== artworkToken) return;
    art.src = url;
    paintBackground(image, extractPalette(image));
  } catch {
    paintBackground(null, FALLBACK_PALETTE);
  }
}

// MARK: Now playing

function applyTrack(): void {
  const np = store.nowPlaying;
  $("title").textContent = np?.title ?? "Not Playing";
  $("artist").textContent = np?.artist ?? "";
  $("badge").textContent = np?.source ?? "";
  $("transport").hidden = !np?.canControl;
  $("progress").classList.toggle("static", !np?.canSeek);
  updateEmpty();
}

function applyPlayback(): void {
  playButton.innerHTML = store.isPlaying ? icons.pause : icons.play;
  body.classList.toggle("paused", !!store.nowPlaying && !store.isPlaying);
}

function updateEmpty(): void {
  const lyrics = store.lyrics;
  const current = lyrics && lyrics.trackId === store.nowPlaying?.trackId ? lyrics : null;
  let text = "";
  if (!store.nowPlaying) text = "Play a song in any app to see lyrics";
  else if (!current || current.state === "loading") text = "Finding lyrics…";
  else if (current.state === "unavailable") text = "Lyrics aren't available for this song";
  else if (current.state === "instrumental") text = "Instrumental";
  $("empty").textContent = text;
  const hasLyrics = current?.state === "synced" || current?.state === "plain";
  body.classList.toggle("no-lyrics", !hasLyrics);
  syncSpectrum();
  body.classList.toggle("plain-lyrics", current?.state === "plain");
}

// MARK: Lyrics column

const INTRO = -1;
let lines: Line[] = [];
let rowElements: HTMLElement[] = [];
let rowIndices: number[] = [];
let focusPosition = -1;
let userShift = 0;
let scrollTimer = 0;

function applyLyrics(): void {
  const lyrics = store.lyrics;
  const current = lyrics && lyrics.trackId === store.nowPlaying?.trackId ? lyrics : null;
  updateEmpty();

  const plain = $("plain");
  plain.textContent = "";
  if (current?.state === "plain") {
    const note = document.createElement("p");
    note.className = "note";
    note.textContent = "These lyrics aren't time-synced";
    plain.append(note);
    for (const text of current.plain) {
      const p = document.createElement("p");
      p.textContent = text || " ";
      plain.append(p);
    }
  }

  lines = current?.state === "synced" ? current.lines : [];
  column.textContent = "";
  rowElements = [];
  rowIndices = [];
  focusPosition = -1;
  userShift = 0;

  const hasIntro = (lines[0]?.time ?? 0) > 3;
  const indices = [...(hasIntro ? [INTRO] : []), ...lines.map((_, i) => i)];
  for (const index of indices) {
    const row = document.createElement("div");
    row.className = "line future";
    if (index === INTRO || !lines[index].text) {
      row.innerHTML = '<div class="dots"><span></span><span></span><span></span></div>';
    } else {
      const text = document.createElement("div");
      text.className = "text sung";
      renderSungText(text, lines[index].text);
      row.append(text);
      row.addEventListener("click", () => {
        if (store.nowPlaying?.canSeek) store.seek(lines[index].time - store.settings.syncOffset + 0.02);
      });
    }
    column.append(row);
    rowElements.push(row);
    rowIndices.push(index);
  }
  if (rowElements.length) layoutRows(0, false);
}

/** Positions every row relative to the focused one. */
function layoutRows(position: number, animate: boolean): void {
  const previous = focusPosition;
  focusPosition = position;
  const anchor = lyricsPane.clientHeight * 0.3;
  const offset = anchor - (rowElements[position]?.offsetTop ?? 0) + userShift;

  rowElements.forEach((row, i) => {
    const distance = i - position;
    const isActive = distance === 0 && (rowIndices[i] !== INTRO || activeLineIndex === -1);
    // Lines from just above the focus downward start progressively later.
    const delay = animate ? Math.min(Math.max(distance + 1, 0), 8) * 40 : 0;
    row.style.transitionDelay = `${delay}ms, 0ms, 0ms, 0ms, 0ms`;
    row.style.transform = `translateY(${offset}px) scale(${isActive ? 1 : 0.95})`;
    row.style.setProperty("--blur", isActive ? "0px" : `${Math.min(Math.abs(distance) * 0.8, 4.5)}px`);
    row.classList.toggle("active", isActive);
    row.classList.toggle("past", distance < 0);
    row.classList.toggle("future", distance > 0);
    if (!isActive && i === previous) {
      const text = row.querySelector<HTMLElement>(".text");
      if (text) clearSungProgress(text);
    }
  });

  if (!animate) {
    column.classList.add("no-anim");
    void column.offsetHeight;
    column.classList.remove("no-anim");
  }
}

let activeLineIndex = -1;

function setText(element: HTMLElement, text: string): void {
  if (element.textContent !== text) element.textContent = text;
}

function frame(): void {
  const np = store.nowPlaying;
  const now = performance.now();

  // Progress bar
  const duration = np?.duration ?? 0;
  const time = store.time(now);
  const fraction = dragFraction ?? (duration > 0 ? Math.min(time / duration, 1) : 0);
  // A clip and unchanged text don't make the browser lay out the page
  // again every frame, which phones notice.
  fill.style.clipPath = `inset(0 ${((1 - fraction) * 100).toFixed(3)}% 0 0 round 999px)`;
  const shown = duration > 0 ? fraction * duration : time;
  setText(elapsed, formatTime(shown));
  setText(remaining, duration > 0 ? `-${formatTime(duration - shown)}` : "");

  // Lyrics
  if (lines.length) {
    const lyricTime = store.lyricTime(now);
    activeLineIndex = activeIndex(lines, lyricTime);
    const position = Math.max(0, rowIndices.indexOf(activeLineIndex === -1 ? INTRO : activeLineIndex));
    if (position !== focusPosition) layoutRows(position, true);

    if (activeLineIndex >= 0) {
      const text = rowElements[focusPosition]?.querySelector<HTMLElement>(".text");
      if (text) {
        const progress = store.settings.sweep ? sweepProgress(lines, activeLineIndex, lyricTime) : 1;
        setSungProgress(text, progress);
      }
    }
  }
  requestAnimationFrame(frame);
}

// MARK: Interaction

setupTouch();

let dragFraction: number | null = null;

bar.addEventListener("pointerdown", (event) => {
  if (!store.nowPlaying?.canSeek || !store.nowPlaying.duration) return;
  bar.setPointerCapture(event.pointerId);
  bar.classList.add("dragging");
  const update = (e: PointerEvent) => {
    const rect = bar.getBoundingClientRect();
    dragFraction = Math.min(Math.max((e.clientX - rect.left) / rect.width, 0), 1);
  };
  update(event);
  const move = (e: PointerEvent) => update(e);
  const end = (e: PointerEvent) => {
    bar.removeEventListener("pointermove", move);
    bar.removeEventListener("pointerup", end);
    bar.removeEventListener("pointercancel", end);
    bar.classList.remove("dragging");
    if (e.type === "pointerup" && dragFraction !== null && store.nowPlaying?.duration) {
      store.seek(dragFraction * store.nowPlaying.duration);
    }
    dragFraction = null;
  };
  bar.addEventListener("pointermove", move);
  bar.addEventListener("pointerup", end);
  bar.addEventListener("pointercancel", end);
});

/** Scrolls the lyrics by hand; auto-follow resumes after a pause, like Apple Music. */
function scrollLyrics(delta: number): void {
  if (!rowElements.length) return;
  userShift -= delta;
  column.classList.add("scrolling");
  layoutRows(focusPosition, false);
  clearTimeout(scrollTimer);
  scrollTimer = window.setTimeout(() => {
    userShift = 0;
    column.classList.remove("scrolling");
    layoutRows(focusPosition, true);
  }, 2500);
}

lyricsPane.addEventListener(
  "wheel",
  (event) => {
    if (!rowElements.length) return;
    event.preventDefault();
    cancelAnimationFrame(glide);
    scrollLyrics(event.deltaY);
  },
  { passive: false },
);

// MARK: Touch

/** Finger slop before a touch counts as a swipe rather than a tap. */
const SLOP = 8;
let glide = 0;
let lastSwipe = 0;

// Swipe the lyrics up and down; a flick keeps them gliding.
lyricsPane.addEventListener("pointerdown", (start) => {
  if (!isFinger(start) || fingerCount() > 1) return;
  cancelAnimationFrame(glide);
  const id = start.pointerId;
  let moving = false;
  let lastY = start.clientY;
  let lastTime = start.timeStamp;
  let velocity = 0; // px per ms, positive = finger moving down

  const move = (event: PointerEvent) => {
    if (event.pointerId !== id) return;
    if (fingerCount() > 1 || pinching()) return end(event);
    if (!moving) {
      if (Math.abs(event.clientY - start.clientY) < SLOP) return;
      moving = true;
      lyricsPane.setPointerCapture(id);
      lastY = event.clientY;
      lastTime = event.timeStamp;
      return;
    }
    const dy = event.clientY - lastY;
    const dt = Math.max(event.timeStamp - lastTime, 1);
    velocity = 0.8 * (dy / dt) + 0.2 * velocity;
    lastY = event.clientY;
    lastTime = event.timeStamp;
    scrollLyrics(-dy);
  };
  const end = (event: PointerEvent) => {
    if (event.pointerId !== id) return;
    lyricsPane.removeEventListener("pointermove", move);
    lyricsPane.removeEventListener("pointerup", end);
    lyricsPane.removeEventListener("pointercancel", end);
    if (!moving) return;
    lastSwipe = performance.now();
    // Held still before lifting: no flick.
    if (event.type === "pointerup" && event.timeStamp - lastTime < 80) glideFrom(velocity);
  };
  lyricsPane.addEventListener("pointermove", move);
  lyricsPane.addEventListener("pointerup", end);
  lyricsPane.addEventListener("pointercancel", end);
});

function glideFrom(velocity: number): void {
  let last = performance.now();
  const step = (now: number) => {
    const dt = now - last;
    last = now;
    velocity *= Math.exp(-dt / 325);
    if (Math.abs(velocity) < 0.03) return;
    scrollLyrics(-velocity * dt);
    glide = requestAnimationFrame(step);
  };
  glide = requestAnimationFrame(step);
}

// A swipe that ends over a line isn't a tap on it.
column.addEventListener(
  "click",
  (event) => {
    if (performance.now() - lastSwipe < 350) event.stopPropagation();
  },
  true,
);

// Swipe the artwork sideways for the next or previous track, or down to leave
// full screen. It follows the finger and springs back.
const artFrame = $("art-frame");
artFrame.addEventListener("pointerdown", (start) => {
  if (!isFinger(start) || fingerCount() > 1) return;
  const id = start.pointerId;
  let axis: "x" | "y" | null = null;
  let dx = 0;
  let dy = 0;
  const follow = (x: number, y: number) => {
    artFrame.style.transition = "none";
    artFrame.style.translate = `${x}px ${y}px`;
  };
  const move = (event: PointerEvent) => {
    if (event.pointerId !== id) return;
    if (fingerCount() > 1 || pinching()) return end(event);
    dx = event.clientX - start.clientX;
    dy = event.clientY - start.clientY;
    if (!axis) {
      if (Math.hypot(dx, dy) < SLOP) return;
      axis = Math.abs(dx) > Math.abs(dy) ? "x" : "y";
      artFrame.setPointerCapture(id);
    }
    if (axis === "x") follow(dx * 0.45, 0);
    else follow(0, Math.max(dy, 0) * 0.45);
  };
  const end = (event: PointerEvent) => {
    if (event.pointerId !== id) return;
    artFrame.removeEventListener("pointermove", move);
    artFrame.removeEventListener("pointerup", end);
    artFrame.removeEventListener("pointercancel", end);
    artFrame.style.transition = "";
    artFrame.style.translate = "";
    if (event.type !== "pointerup" || !axis) return;
    const reach = artFrame.clientWidth * 0.18;
    if (axis === "x" && dx < -reach) store.next();
    else if (axis === "x" && dx > reach) store.previous();
    else if (axis === "y" && dy > reach * 1.4) close();
  };
  artFrame.addEventListener("pointermove", move);
  artFrame.addEventListener("pointerup", end);
  artFrame.addEventListener("pointercancel", end);
});

const close = () => void (inBrowser ? undefined : store.invoke("hide_fullscreen"));

// In a browser on another device there's nothing to close; the button fills
// the screen instead (where the browser allows it; iPhones don't).
const canFill = inBrowser && document.fullscreenEnabled;
function toggleFill(): void {
  if (document.fullscreenElement) void document.exitFullscreen();
  else void document.documentElement.requestFullscreen().catch(() => {});
}
if (inBrowser) {
  body.classList.add("web");
  $("close").hidden = !canFill;
  $("close").title = "Full Screen";
}

document.addEventListener("keydown", (event) => {
  if (event.key === "Escape") close();
  else if (canFill && event.key.toLowerCase() === "f" && !event.ctrlKey && !event.metaKey) toggleFill();
  else if (event.key === " ") {
    event.preventDefault();
    store.playPause();
  } else if (event.key === "ArrowRight" && (event.ctrlKey || event.metaKey)) store.next();
  else if (event.key === "ArrowLeft" && (event.ctrlKey || event.metaKey)) store.previous();
  else if (event.key.toLowerCase() === "v" && !event.ctrlKey && !event.metaKey) toggleVisualizer();
});

const visualizer = new Visualizer($<HTMLCanvasElement>("viz"));
const vizToggle = $("vizToggle");
vizToggle.innerHTML = icons.waveform;
vizToggle.addEventListener("click", () => toggleVisualizer());

function toggleVisualizer(): void {
  store.updateSettings({ visualizer: !store.settings.visualizer });
}

$("close").addEventListener("click", () => (inBrowser ? toggleFill() : close()));
$("previous").addEventListener("click", () => store.previous());
$("next").addEventListener("click", () => store.next());
playButton.addEventListener("click", () => store.playPause());

$("close").innerHTML = inBrowser ? icons.expand : icons.chevronDown;
$("previous").innerHTML = icons.previous;
$("next").innerHTML = icons.next;

// Hide the close button and cursor after 3 s without movement or touch.
let idleTimer = 0;
const wake = () => {
  body.classList.remove("idle");
  clearTimeout(idleTimer);
  idleTimer = window.setTimeout(() => body.classList.add("idle"), 3000);
};
document.addEventListener("pointermove", (event) => {
  if (event.pointerType !== "mouse" || event.movementX || event.movementY) wake();
});
// A tap while the controls are hidden only brings them back. Its click
// arrives after they've reappeared under the finger, so it's dropped.
let wokeAt = -Infinity;
document.addEventListener(
  "pointerdown",
  (event) => {
    if (body.classList.contains("idle")) wokeAt = event.timeStamp;
    wake();
  },
  true,
);
document.addEventListener(
  "click",
  (event) => {
    if (event.timeStamp - wokeAt < 800 && (event.target as Element).closest(".close, .viz-toggle")) {
      event.stopPropagation();
      event.preventDefault();
    }
  },
  true,
);
wake();

/** In a browser, only take the visualizer's levels while it's showing. */
function syncSpectrum(): void {
  if (inBrowser) streamSpectrum(store.settings.visualizer && getComputedStyle($("viz")).display !== "none");
}

window.addEventListener("resize", () => {
  syncSpectrum();
  if (rowElements.length) layoutRows(focusPosition, false);
});

function applySettings(): void {
  // The app zooms its own window; in a browser, size changes the lyrics instead.
  const zoom = inBrowser ? store.settings.fullscreenZoom : 1;
  body.style.setProperty("--scale", String(Math.min(Math.max(store.settings.fontScale, 0.8), 1.4) * zoom));
  column.classList.toggle("seekable", !!store.nowPlaying?.canSeek);
  visualizer.setVisible(store.settings.visualizer);
  syncSpectrum();
  vizToggle.setAttribute("aria-pressed", String(store.settings.visualizer));
  if (rowElements.length) requestAnimationFrame(() => layoutRows(focusPosition, false));
}

// MARK: Start

await store.init();
store.on("track", () => {
  applyTrack();
  applySettings();
  void applyArtwork();
});
store.on("playback", applyPlayback);
store.on("artwork", () => void applyArtwork());
store.on("lyrics", applyLyrics);
store.on("settings", applySettings);
void store.listen("spectrum", (levels) => visualizer.push(levels as number[]));
void store.listen("spectrum-unavailable", () => visualizer.unavailable());
enableZoom("fullscreenZoom");

applyTrack();
applyPlayback();
applySettings();
void applyArtwork();
applyLyrics();
requestAnimationFrame(frame);
