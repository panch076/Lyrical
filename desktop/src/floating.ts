import "@fontsource-variable/inter";
import { icons } from "./icons";
import { activeIndex, clearSungProgress, renderSungText, setSungProgress, sweepProgress } from "./lyrics";
import { accent, extractPalette, loadImage, rgb } from "./palette";
import { store } from "./store";
import { fingerCount, isFinger, setupTouch } from "./touch";
import type { Line } from "./types";
import { enableZoom, pinching } from "./zoom";

const $ = <T extends HTMLElement = HTMLElement>(id: string) => document.getElementById(id) as T;

const panel = $("panel");
const art = $<HTMLImageElement>("art");
const source = $("source");
const meta = $("meta");
const roller = $("roller");
const track = $("track");
const message = $("message");
const playButton = $("play");
const nextButton = $("next");

/** Row -1 is a virtual intro row shown before the first line starts. */
const INTRO = -1;
const WINDOW = 3;

let lines: Line[] = [];
let rows = new Map<number, HTMLElement>();
let focus: number | null = null;

function rowHeight(): number {
  return Math.round(32 * store.settings.fontScale);
}

// MARK: Settings

function applySettings(): void {
  const s = store.settings;
  const body = document.body;
  for (const style of ["acrylic", "frosted", "clear", "tinted"]) body.classList.toggle(`glass-${style}`, s.glass === style);
  body.classList.toggle("show-art", s.showArtwork);
  body.classList.toggle("single-line", !s.surroundingLines);
  body.style.setProperty("--scale", String(s.fontScale));
  body.style.setProperty("--row", `${rowHeight()}px`);
  body.style.setProperty("--rows", s.surroundingLines ? "3" : "1");
  rebuild();
}

// MARK: Now playing

function applyTrack(): void {
  const np = store.nowPlaying;
  meta.textContent = np ? (np.artist ? `${np.title} — ${np.artist}` : np.title) : "";
  source.textContent = np?.source ?? "";
  playButton.hidden = nextButton.hidden = !np?.canControl;
  updateMessage();
}

function applyPlayback(): void {
  playButton.innerHTML = store.isPlaying ? icons.pause : icons.play;
}

let artworkToken = 0;

async function applyArtwork(): Promise<void> {
  const url = store.artworkUrl;
  // The previous artwork stays up until the new track's arrives.
  if (url === undefined || url === art.getAttribute("src")) return;
  const token = ++artworkToken;
  if (!url) {
    art.removeAttribute("src");
    return;
  }
  art.src = url;
  try {
    const palette = extractPalette(await loadImage(url));
    if (token !== artworkToken) return;
    document.body.style.setProperty("--accent", rgb(accent(palette)));
  } catch {
    /* keep previous accent */
  }
}

function updateMessage(): void {
  const lyrics = store.lyrics;
  let text = "";
  if (!store.nowPlaying) text = "♪  Play something to see lyrics";
  else if (!lyrics || lyrics.trackId !== store.nowPlaying.trackId || lyrics.state === "loading") text = "Finding lyrics…";
  else if (lyrics.state === "plain") text = "Lyrics for this song aren't time-synced";
  else if (lyrics.state === "unavailable") text = "No lyrics found for this song";
  else if (lyrics.state === "instrumental") text = "Instrumental";
  message.textContent = text;
  document.body.classList.toggle("has-message", text !== "");
}

function applyLyrics(): void {
  const lyrics = store.lyrics;
  lines = lyrics?.state === "synced" && lyrics.trackId === store.nowPlaying?.trackId ? lyrics.lines : [];
  updateMessage();
  rebuild();
}

// MARK: Roller

function rebuild(): void {
  track.textContent = "";
  rows = new Map();
  focus = null;
}

function makeRow(index: number): HTMLElement {
  const row = document.createElement("div");
  row.className = "row";
  row.style.top = `${index * rowHeight()}px`;
  if (index === INTRO || !lines[index].text) {
    row.innerHTML = '<div class="dots"><span></span><span></span><span></span></div>';
  } else {
    const text = document.createElement("div");
    text.className = "text sung";
    renderSungText(text, lines[index].text);
    row.append(text);
  }
  return row;
}

/** Shrinks a long line (down to 55%) so it fits on one row, like a label's minimum scale factor. */
function fit(row: HTMLElement): void {
  const text = row.querySelector<HTMLElement>(".text");
  if (!text) return;
  text.style.fontSize = "";
  const available = row.clientWidth;
  const needed = text.scrollWidth;
  if (needed > available && available > 0) {
    const base = parseFloat(getComputedStyle(text).fontSize);
    text.style.fontSize = `${base * Math.max(0.55, available / needed)}px`;
  }
}

function setFocus(next: number, animate: boolean): void {
  const first = Math.max(INTRO, next - WINDOW);
  const last = Math.min(lines.length - 1, next + WINDOW);
  if (!animate) track.classList.add("no-anim");

  for (const [index, row] of rows) {
    if (index < first || index > last) {
      row.remove();
      rows.delete(index);
    }
  }
  for (let index = first; index <= last; index++) {
    let row = rows.get(index);
    if (!row) {
      row = makeRow(index);
      track.append(row);
      rows.set(index, row);
      fit(row);
    }
    row.classList.toggle("focus", index === next);
    row.classList.toggle("past", index < next);
    row.classList.toggle("future", index > next);
    if (index !== next) {
      const text = row.querySelector<HTMLElement>(".text");
      if (text) clearSungProgress(text);
    }
  }

  const height = roller.clientHeight;
  const offset = (height - rowHeight()) / 2 - next * rowHeight();
  track.style.transform = `translateY(${offset}px)`;

  if (!animate) {
    void track.offsetHeight;
    track.classList.remove("no-anim");
  }
  focus = next;
}

function frame(): void {
  if (lines.length) {
    const time = store.lyricTime();
    const index = activeIndex(lines, time);
    const next = index === -1 ? INTRO : index;
    if (next !== focus) setFocus(next, focus !== null);

    const text = rows.get(next)?.querySelector<HTMLElement>(".text");
    if (text) {
      const progress = store.settings.sweep && index >= 0 ? sweepProgress(lines, index, time) : 1;
      setSungProgress(text, progress);
    }
  }
  requestAnimationFrame(frame);
}

// MARK: Interaction

setupTouch();

panel.addEventListener("pointerdown", (event) => {
  const target = event.target as HTMLElement;
  if (target.closest("button, .grip")) return;
  if (isFinger(event)) followFinger(event, "move");
  else if (event.button === 0) store.startDragging();
});

$("grip").addEventListener("pointerdown", (event) => {
  event.preventDefault();
  event.stopPropagation();
  if (isFinger(event)) followFinger(event, "resize");
  else store.startResizing();
});

/** Finger slop before a touch counts as a drag rather than a tap. */
const SLOP = 8;

/**
 * Moves or resizes the window with a finger. The system drag only follows the
 * mouse, so the window is positioned by hand, once per frame. A touch that
 * doesn't travel is a tap, which shows or hides the controls.
 */
function followFinger(start: PointerEvent, mode: "move" | "resize"): void {
  const id = start.pointerId;
  const frame = store.windowFrame();
  let dx = 0;
  let dy = 0;
  let moving = mode === "resize";
  let queued = 0;
  if (moving) reveal(true);

  const apply = async () => {
    queued = 0;
    const f = await frame;
    if (mode === "move") store.setWindowPosition(f.x + dx, f.y + dy);
    else store.setWindowSize(f.width + dx, f.height + dy);
  };
  const move = (event: PointerEvent) => {
    if (event.pointerId !== id) return;
    // A second finger turns this into a pinch (handled by zoom.ts).
    if (fingerCount() > 1 || pinching()) return finish(event, true);
    // Screen coordinates stay put while the window moves under the finger.
    // They're in display units (not affected by the box's zoom); the window
    // is placed in physical pixels.
    const scale = devicePixelRatio / store.settings.floatingZoom;
    const sx = event.screenX - start.screenX;
    const sy = event.screenY - start.screenY;
    if (!moving && Math.hypot(sx, sy) < SLOP) return;
    dx = sx * scale;
    dy = sy * scale;
    moving = true;
    queued ||= requestAnimationFrame(() => void apply());
  };
  const finish = (event: PointerEvent, cancelled = event.type === "pointercancel") => {
    if (event.pointerId !== id) return;
    panel.removeEventListener("pointermove", move);
    panel.removeEventListener("pointerup", finish);
    panel.removeEventListener("pointercancel", finish);
    if (!moving && !cancelled && !pinching()) reveal(!document.body.classList.contains("revealed"));
    else if (mode === "resize") reveal(true);
  };
  panel.setPointerCapture(id);
  panel.addEventListener("pointermove", move);
  panel.addEventListener("pointerup", finish);
  panel.addEventListener("pointercancel", finish);
}

// On a touchscreen there is no hover: a tap shows the controls for a while.
let revealTimer = 0;
function reveal(show: boolean): void {
  document.body.classList.toggle("revealed", show);
  clearTimeout(revealTimer);
  if (show) revealTimer = window.setTimeout(() => document.body.classList.remove("revealed"), 4000);
}
$("controls").addEventListener("pointerdown", (event) => {
  if (isFinger(event)) reveal(true);
});

playButton.addEventListener("click", () => store.playPause());
nextButton.addEventListener("click", () => store.next());
$("fullscreen").addEventListener("click", () => void store.invoke("show_fullscreen"));
$("hide").addEventListener("click", () => void store.invoke("set_floating_visible", { visible: false }));

nextButton.innerHTML = icons.next;
$("fullscreen").innerHTML = icons.expand;
$("hide").innerHTML = icons.close;

let resizeTimer = 0;
new ResizeObserver(() => {
  clearTimeout(resizeTimer);
  resizeTimer = window.setTimeout(() => {
    rows.forEach(fit);
    if (focus !== null) setFocus(focus, false);
  }, 60);
}).observe(roller);

// MARK: Start

await store.init();
store.on("settings", applySettings);
enableZoom("floatingZoom");
store.on("track", () => {
  applyTrack();
  void applyArtwork();
});
store.on("playback", applyPlayback);
store.on("artwork", () => void applyArtwork());
store.on("lyrics", applyLyrics);

// Apply the initial look without transitions, then enable them.
document.body.classList.add("no-anim");
applySettings();
applyTrack();
applyPlayback();
void applyArtwork();
applyLyrics();
requestAnimationFrame(() => document.body.classList.remove("no-anim"));
requestAnimationFrame(frame);
