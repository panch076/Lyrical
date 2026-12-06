// Talks to the Rust core inside Tauri, or over the local network when the
// full-screen page is opened on another device. On the Vite dev server it
// falls back to an in-page mock that plays the demo track.

import type { AppState } from "./types";

type Handler = (payload: unknown) => void;

export interface Bridge {
  getState(): Promise<AppState>;
  invoke<T = void>(command: string, args?: Record<string, unknown>): Promise<T>;
  on(event: string, handler: Handler): Promise<void>;
  startDragging(): void;
  startResizing(): void;
  /** Window position and size in physical pixels (for moving it with a finger). */
  windowFrame(): Promise<Frame>;
  setWindowPosition(x: number, y: number): void;
  setWindowSize(width: number, height: number): void;
}

export interface Frame {
  x: number;
  y: number;
  width: number;
  height: number;
}

export const inTauri = "__TAURI_INTERNALS__" in window;
/** Served to another device by the app's local network stream. */
export const inBrowser = !inTauri && !import.meta.env.DEV;

async function tauriBridge(): Promise<Bridge> {
  const [{ invoke }, { listen }, { getCurrentWindow }, { PhysicalPosition, PhysicalSize }] = await Promise.all([
    import("@tauri-apps/api/core"),
    import("@tauri-apps/api/event"),
    import("@tauri-apps/api/window"),
    import("@tauri-apps/api/dpi"),
  ]);
  const win = getCurrentWindow();
  return {
    getState: () => invoke<AppState>("get_state"),
    invoke: (command, args) => invoke(command, args),
    on: async (event, handler) => {
      await listen(event, (e) => handler(e.payload));
    },
    startDragging: () => void win.startDragging(),
    startResizing: () => void win.startResizeDragging("SouthEast"),
    windowFrame: async () => {
      const [position, size] = await Promise.all([win.outerPosition(), win.outerSize()]);
      return { x: position.x, y: position.y, width: size.width, height: size.height };
    },
    setWindowPosition: (x, y) => void win.setPosition(new PhysicalPosition(Math.round(x), Math.round(y))),
    setWindowSize: (width, height) => void win.setSize(new PhysicalSize(Math.round(width), Math.round(height))),
  };
}

let bridgePromise: Promise<Bridge> | null = null;

export function bridge(): Promise<Bridge> {
  bridgePromise ??= inTauri
    ? tauriBridge()
    : inBrowser
      ? import("./web").then((m) => m.webBridge())
      : import("./mock").then((m) => m.mockBridge());
  return bridgePromise;
}
