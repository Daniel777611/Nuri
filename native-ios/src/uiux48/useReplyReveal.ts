import { useEffect, useMemo, useState } from "react";
import { keyboardGraphemes } from "../keyboard/editingModel";

/** A reply bubble keeps this cursor across stream chunks and the final saved
 * message. Schedule the next character after each render, so large buffered
 * chunks never show up as a single block. */
export function useReplyReveal(text: string, enabled: boolean, live: boolean) {
  const characters = useMemo(() => enabled ? keyboardGraphemes(text) : [], [text, enabled]);
  const [shown, setShown] = useState(0);
  // The last grapheme of a still-open stream may receive a combining mark
  // or an emoji continuation in the next chunk. Wait for its boundary.
  const available = Math.max(0, characters.length - (live ? 1 : 0));
  const complete = !enabled || (!live && shown >= characters.length);
  const canAdvance = enabled && shown < available;
  const delay = shown === 0 ? 0 : available - shown > 120 ? 16 : 22;
  useEffect(() => {
    if (!canAdvance) return;
    const timer = setTimeout(() => setShown(shown + 1), delay);
    return () => clearTimeout(timer);
  }, [canAdvance, shown, delay]);

  return { text: complete ? text : characters.slice(0, Math.min(shown, available)).join(""), complete };
}
