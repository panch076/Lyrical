import { store } from "./store";
import { fingerCount, fingerPoints, isFinger, setupTouch } from "./touch";

type ZoomKey = "floatingZoom" | "fullscreenZoom";

/** Allowed range for each window. Keep in sync with settings.rs. */
export const ZOOM_RANGE: Record<ZoomKey, [number, number]> = {
  floatingZoom: [0.6, 2],
  fullscreenZoom: [0.6, 1.6],
};

const STEP = 0.1;
/** Pinch moves in these steps so the window isn't resized on every frame. */
const PINCH_STEP = 0.05;

let pinch: { spread: number; zoom: number } | null = null;

/** True while two fingers are pinching; other gestures stand down. */
export const pinching = () => pinch !== null;

/**
 * Ctrl + mouse wheel (and touchpad pinch), Ctrl + "+" / "−", Ctrl + 0 and a
 * two-finger pinch on a touchscreen resize this window's contents, with a
 * small HUD showing the new size.
 */
export function enableZoom(key: ZoomKey): void {
  setupTouch();
  const [min, max] = ZOOM_RANGE[key];
  const set = (value: number) => {
    const next = Math.round(Math.min(Math.max(value, min), max) * 100) / 100;
    if (next === store.settings[key]) return;
    store.updateSettings({ [key]: next });
    showHud(next);
  };

  document.addEventListener(
    "wheel",
    (event) => {
      if (!event.ctrlKey) return;
      event.preventDefault();
      event.stopImmediatePropagation();
      set(store.settings[key] + (event.deltaY < 0 ? STEP : -STEP));
    },
    { passive: false, capture: true },
  );

  document.addEventListener("keydown", (event) => {
    if (!(event.ctrlKey || event.metaKey)) return;
    if (event.key === "=" || event.key === "+") set(store.settings[key] + STEP);
    else if (event.key === "-" || event.key === "_") set(store.settings[key] - STEP);
    else if (event.key === "0") set(1);
    else return;
    event.preventDefault();
  });

  // Pinch. Distances are measured in screen units, which don't change as the
  // page itself grows or shrinks under the fingers.
  const spread = () => {
    const [a, b] = fingerPoints();
    return Math.hypot(a.x - b.x, a.y - b.y);
  };
  document.addEventListener("pointerdown", (event) => {
    if (!isFinger(event) || fingerCount() !== 2) return;
    pinch = { spread: Math.max(spread(), 1), zoom: store.settings[key] };
  });
  document.addEventListener("pointermove", (event) => {
    if (!pinch || !isFinger(event) || fingerCount() < 2) return;
    const target = pinch.zoom * (spread() / pinch.spread);
    set(Math.round(target / PINCH_STEP) * PINCH_STEP);
  });
  const end = () => {
    if (fingerCount() < 2) pinch = null;
  };
  document.addEventListener("pointerup", end);
  document.addEventListener("pointercancel", end);
}

let hud: HTMLElement | null = null;
let hudTimer = 0;

function showHud(zoom: number): void {
  if (!hud) {
    hud = document.createElement("div");
    hud.className = "zoom-hud glass";
    document.body.append(hud);
  }
  hud.textContent = `${Math.round(zoom * 100)}%`;
  hud.classList.add("visible");
  clearTimeout(hudTimer);
  hudTimer = window.setTimeout(() => hud?.classList.remove("visible"), 900);
}
