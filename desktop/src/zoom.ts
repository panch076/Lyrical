import { store } from "./store";

type ZoomKey = "floatingZoom" | "fullscreenZoom";

/** Allowed range for each window. Keep in sync with settings.rs. */
export const ZOOM_RANGE: Record<ZoomKey, [number, number]> = {
  floatingZoom: [0.6, 2],
  fullscreenZoom: [0.6, 1.6],
};

const STEP = 0.1;

/**
 * Ctrl + mouse wheel, Ctrl + "+" / "−" and Ctrl + 0 resize this window's
 * contents, with a small HUD showing the new size.
 */
export function enableZoom(key: ZoomKey): void {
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
