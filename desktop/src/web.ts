// The full-screen page as served to other devices by the app's local network
// stream (see stream.rs). State arrives as Server-Sent Events; only playback
// commands go back. Size and visualizer changes stay on this device.

import type { Bridge } from "./bridge";
import type { AppState, Settings, Snapshot } from "./types";

type Handler = (payload: unknown) => void;

const LOCAL_KEY = "lyrical.local";
/** Settings a viewer changes for their own screen only. */
const LOCAL_SETTINGS = new Set<keyof Settings>(["fullscreenZoom", "visualizer"]);

function loadLocal(): Partial<Settings> {
  try {
    return JSON.parse(localStorage.getItem(LOCAL_KEY) ?? "{}");
  } catch {
    return {};
  }
}

function saveLocal(local: Partial<Settings>): void {
  try {
    localStorage.setItem(LOCAL_KEY, JSON.stringify(local));
  } catch {
    // Private browsing: the change still applies until the page reloads.
  }
}

let setSpectrum: (wanted: boolean) => void = () => {};

/** Asks for the visualizer's levels only while it's on screen; they arrive
 *  about 60 times a second, which a phone shouldn't have to parse for nothing. */
export function streamSpectrum(wanted: boolean): void {
  setSpectrum(wanted);
}

export function webBridge(): Bridge {
  let local = loadLocal();
  let remote: Settings | null = null;
  // A phone starts at normal size rather than the size picked for the computer's screen.
  const withLocal = (settings: Settings): Settings => ({ ...settings, fullscreenZoom: 1, ...local });
  const handlers = new Map<string, Set<Handler>>();
  const dispatch = (event: string, payload: unknown) => handlers.get(event)?.forEach((h) => h(payload));

  // How far the computer's clock is ahead of this device's. Each sample is
  // late by the network delay, so the largest recent one is the closest.
  const clockSamples: number[] = [];
  let clockOffset = 0;
  const onClock = (message: Event) => {
    clockSamples.push(Number((message as MessageEvent<string>).data) - Date.now());
    if (clockSamples.length > 20) clockSamples.shift();
    clockOffset = Math.max(...clockSamples);
  };
  const toLocalClock = (snapshot: Snapshot | null): Snapshot | null =>
    snapshot && { ...snapshot, timestampMs: snapshot.timestampMs - clockOffset };

  const fetchState = async (): Promise<AppState> => {
    const response = await fetch("/api/state", { cache: "no-store" });
    if (!response.ok) throw new Error(`Lyrical returned ${response.status}`);
    const state = (await response.json()) as AppState;
    remote = state.settings;
    return { ...state, nowPlaying: toLocalClock(state.nowPlaying), settings: withLocal(state.settings) };
  };

  const subscribed = new Set<string>();
  const listen = (source: EventSource, event: string) =>
    source.addEventListener(event, (message) => {
      let payload = JSON.parse((message as MessageEvent<string>).data);
      if (event === "settings-changed") {
        remote = payload as Settings;
        payload = withLocal(remote);
      } else if (event === "now-playing") {
        payload = toLocalClock(payload as Snapshot | null);
      }
      dispatch(event, payload);
    });

  let spectrum = false;
  let opened = false;
  let source = connect();
  setSpectrum = (wanted) => {
    if (wanted === spectrum) return;
    spectrum = wanted;
    source.close();
    source = connect();
  };

  function connect(): EventSource {
    const next = new EventSource(spectrum ? "/api/events?spectrum=1" : "/api/events");
    next.addEventListener("clock", onClock);
    next.addEventListener("open", onOpen);
    next.addEventListener("error", () => document.body.classList.add("disconnected"));
    for (const event of subscribed) listen(next, event);
    return next;
  }

  async function onOpen() {
    // After a dropped connection (Wi-Fi blip, phone asleep) catch up on
    // whatever changed in the meantime.
    if (opened) {
      const state = await fetchState().catch(() => null);
      if (state) {
        dispatch("now-playing", state.nowPlaying);
        dispatch("artwork", state.artwork);
        dispatch("lyrics", state.lyrics);
        dispatch("settings-changed", state.settings);
      }
    }
    opened = true;
    document.body.classList.remove("disconnected");
  }

  const subscribe = (event: string) => {
    if (subscribed.has(event)) return;
    subscribed.add(event);
    listen(source, event);
  };

  return {
    getState: fetchState,
    on: async (event, handler) => {
      subscribe(event);
      if (!handlers.has(event)) handlers.set(event, new Set());
      handlers.get(event)!.add(handler);
    },
    invoke: async <T>(command: string, args?: Record<string, unknown>): Promise<T> => {
      if (command === "media_command") {
        await fetch("/api/command", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(args ?? {}),
        });
      } else if (command === "update_settings" && remote) {
        const patch = args?.patch as Partial<Settings>;
        for (const key of Object.keys(patch) as (keyof Settings)[]) {
          if (LOCAL_SETTINGS.has(key)) local = { ...local, [key]: patch[key] };
        }
        saveLocal(local);
        dispatch("settings-changed", withLocal(remote));
      }
      return undefined as T;
    },
    startDragging: () => {},
    startResizing: () => {},
    windowFrame: async () => ({ x: 0, y: 0, width: innerWidth, height: innerHeight }),
    setWindowPosition: () => {},
    setWindowSize: () => {},
  };
}
