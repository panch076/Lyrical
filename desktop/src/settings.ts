import "@fontsource-variable/inter";
import { store } from "./store";
import { setupTouch } from "./touch";

setupTouch();
import type { GlassStyle, Settings } from "./types";

const $ = <T extends HTMLElement = HTMLElement>(id: string) => document.getElementById(id) as T;

type BooleanKey = "showArtwork" | "surroundingLines" | "clickThrough" | "floatingVisible" | "sweep" | "visualizer" | "stream";
const toggles: BooleanKey[] = ["showArtwork", "surroundingLines", "clickThrough", "floatingVisible", "sweep", "visualizer", "stream"];
const zooms = ["floatingZoom", "fullscreenZoom"] as const;

const glassOptions: { value: GlassStyle; label: string }[] = [
  { value: "acrylic", label: "Acrylic" },
  { value: "frosted", label: "Frosted" },
  { value: "clear", label: "Clear" },
  { value: "tinted", label: "Album Tint" },
];

function render(settings: Settings): void {
  for (const key of toggles) $<HTMLInputElement>(key).checked = settings[key];
  $<HTMLInputElement>("fontScale").value = String(settings.fontScale);
  for (const key of zooms) {
    $<HTMLInputElement>(key).value = String(settings[key]);
    $(`${key}Value`).textContent = `${Math.round(settings[key] * 100)}%`;
  }
  $<HTMLInputElement>("syncOffset").value = String(settings.syncOffset);
  $("syncValue").textContent = `${settings.syncOffset >= 0 ? "+" : ""}${settings.syncOffset.toFixed(2)}s`;
  $<HTMLButtonElement>("syncReset").disabled = settings.syncOffset === 0;
  for (const button of $("glass").querySelectorAll("button")) {
    button.setAttribute("aria-checked", String(button.dataset.value === settings.glass));
  }
}

await store.init();

const glass = $("glass");
for (const option of glassOptions) {
  // Acrylic is a Windows compositor effect.
  if (option.value === "acrylic" && store.platform !== "windows") continue;
  const button = document.createElement("button");
  button.type = "button";
  button.role = "radio";
  button.dataset.value = option.value;
  button.textContent = option.label;
  button.addEventListener("click", () => store.updateSettings({ glass: option.value }));
  glass.append(button);
}

for (const key of toggles) {
  $<HTMLInputElement>(key).addEventListener("change", (event) => {
    const checked = (event.target as HTMLInputElement).checked;
    if (key === "floatingVisible") void store.invoke("set_floating_visible", { visible: checked });
    else store.updateSettings({ [key]: checked });
  });
}

$<HTMLInputElement>("fontScale").addEventListener("change", (e) =>
  store.updateSettings({ fontScale: Number((e.target as HTMLInputElement).value) }),
);
for (const key of zooms) {
  $<HTMLInputElement>(key).addEventListener("change", (e) =>
    store.updateSettings({ [key]: Number((e.target as HTMLInputElement).value) }),
  );
  $<HTMLInputElement>(key).addEventListener("input", (e) => {
    $(`${key}Value`).textContent = `${Math.round(Number((e.target as HTMLInputElement).value) * 100)}%`;
  });
}
$<HTMLInputElement>("syncOffset").addEventListener("input", (e) =>
  store.updateSettings({ syncOffset: Number((e.target as HTMLInputElement).value) }),
);
$("syncReset").addEventListener("click", () => store.updateSettings({ syncOffset: 0 }));
$("openFullscreen").addEventListener("click", () => void store.invoke("show_fullscreen"));

const autostart = $<HTMLInputElement>("autostart");
autostart.checked = await store.invoke<boolean>("get_autostart");
autostart.addEventListener("change", async () => {
  autostart.checked = await store.invoke<boolean>("set_autostart", { enabled: autostart.checked });
});

$("platformHint").textContent =
  store.platform === "linux"
    ? "Works with any player that supports MPRIS: Spotify, Chrome, Firefox, Rhythmbox and more. On GNOME, if the floating box doesn't stay above other windows, click it, press Alt+Space and choose Always on Top."
    : "Works with any app that shows up in the Windows media controls: Spotify, Chrome or Edge (including YouTube Music), Apple Music, Media Player and more.";

// MARK: Stream to a browser

interface StreamInfo {
  running: boolean;
  url: string | null;
  qr: string | null;
  viewers: number;
  error: string | null;
}

let streamError: string | null = null;

function renderStream(info: StreamInfo | null): void {
  if (info?.error) streamError = info.error;
  else if (info?.running) streamError = null;
  const running = !!info?.running && !!info.url;
  $("streamShare").hidden = !running && !streamError;
  $("streamQr").hidden = !running;
  $("streamCopy").hidden = !running;
  // The QR code is an SVG drawn by the core from the address.
  $("streamQr").innerHTML = running ? (info!.qr ?? "") : "";
  $("streamUrl").textContent = running ? info!.url : "";
  const viewers = $("streamViewers");
  viewers.classList.toggle("error", !running && !!streamError);
  viewers.textContent = !running
    ? (streamError ?? "")
    : info!.viewers === 0
      ? "No one is watching yet"
      : info!.viewers === 1
        ? "1 browser watching"
        : `${info!.viewers} browsers watching`;
}

const refreshStream = async () => renderStream(await store.invoke<StreamInfo | null>("get_stream_info").catch(() => null));
void store.listen("stream-changed", (info) => renderStream(info as StreamInfo));
$("streamCopy").addEventListener("click", async () => {
  const url = $("streamUrl").textContent;
  if (!url) return;
  await navigator.clipboard.writeText(url).catch(() => {});
  $("streamCopy").textContent = "Copied";
  setTimeout(() => ($("streamCopy").textContent = "Copy Address"), 1500);
});
void refreshStream();

store.on("settings", () => render(store.settings));
render(store.settings);
