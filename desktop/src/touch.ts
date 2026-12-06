/**
 * Shared touchscreen plumbing. Every window calls `setupTouch()`; the gesture
 * code in each window uses `isFinger` and `fingerCount` to tell a one-finger
 * drag from a two-finger pinch.
 */

/** Pen counts as a finger: it can't hover reliably either. */
export const isFinger = (event: PointerEvent) => event.pointerType === "touch" || event.pointerType === "pen";

const fingers = new Map<number, { x: number; y: number }>();

/** Fingers currently on the screen in this window. */
export const fingerCount = () => fingers.size;

/** Screen positions of the fingers. Screen units ignore page zoom, so these
 *  stay put while the page grows or shrinks under a pinch. */
export const fingerPoints = () => [...fingers.values()];

const track = (event: PointerEvent) => {
  if (isFinger(event)) fingers.set(event.pointerId, { x: event.screenX, y: event.screenY });
};
const release = (event: PointerEvent) => void fingers.delete(event.pointerId);

let ready = false;

export function setupTouch(): void {
  if (ready) return;
  ready = true;
  const body = document.body;
  document.addEventListener("pointerdown", (event) => {
    track(event);
    // `touch` switches hover-only UI to tap; any real mouse movement switches back.
    body.classList.toggle("touch", isFinger(event));
  }, true);
  document.addEventListener("pointermove", (event) => {
    if (fingers.has(event.pointerId)) track(event);
    else if (event.pointerType === "mouse" && (event.movementX || event.movementY)) body.classList.remove("touch");
  }, true);
  document.addEventListener("pointerup", release, true);
  document.addEventListener("pointercancel", release, true);
  // A long press would open the browser's context menu (Back, Reload, …).
  document.addEventListener("contextmenu", (event) => {
    if (!(event.target as HTMLElement).closest("input[type=text], textarea")) event.preventDefault();
  });
}
