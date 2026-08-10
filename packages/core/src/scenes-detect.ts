// Scene-start detection, ported from ChapterRipSession (ChapterGroup.swift):
//   detectScenes / blackThreshold / suggestedBoundaries.
// The fade-in model: ONLY a black first frame on a chapter >= 60 s starts a
// scene — duration alone never does (a long chapter that opens bright is
// mid-action, and marking it is exactly the false positive the user hit).
// A trailing run of short black-starting chapters is the credits → ignore
// point. Constraints carried over:
//   - Encoders disagree about the black floor (measured: fade-ins read YAVG
//     ~1, 16, 32, 53 across this library); the frames themselves say where
//     the line is — widest gap below the ceiling splits fade-ins from content.
//   - A flat 26 threshold silently found NOTHING on two real discs.
//   - Sc_NN chapter names pre-suggest boundaries; per-scene position names
//     ("1-bj", "2-bj") suggest where the leading number changes, and only
//     when no explicit markers exist. "Chapter N" names suggest nothing.

export interface DetectChapter {
  index: number;
  duration: number;
  name: string;
  /** First decoded frame is mostly black (already thresholded). */
  blackStart?: boolean;
}

// ponytail: constants, not settings — revisit only if a disc family disagrees.
export const blackLevel = 26.0;        // YAVG at/below = always black
export const blackCeiling = 60.0;      // nothing brighter is a fade-in
export const blackSeparation = 20.0;   // gap that makes a dark cluster real
export const minStartLength = 60.0;    // shorter chapters never start a scene
export const creditsMaxLength = 120.0; // trailing short black chapters = credits

/** What counts as black ON THIS DISC: sort the first-frame YAVGs and the
 *  widest gap below `blackCeiling` splits fade-ins from content. No gap —
 *  an all-bright disc — falls back to the absolute floor. */
export function blackThreshold(values: number[]): number {
  const sorted = [...values].sort((a, b) => a - b);
  if (sorted.length <= 2) return blackLevel;
  let widest = { gap: 0, low: 0 };
  for (let i = 0; i < sorted.length - 1; i += 1) {
    if (sorted[i] > blackCeiling) continue;
    const gap = sorted[i + 1] - sorted[i];
    if (gap > widest.gap) widest = { gap, low: sorted[i] };
  }
  return widest.gap >= blackSeparation ? Math.max(widest.low, blackLevel) : blackLevel;
}

/** Boundary suggestions from DVD chapter names. Explicit Sc_NN markers win;
 *  otherwise a boundary lands where a "1-bj"-style leading number changes. */
export function suggestedBoundaries(chapters: DetectChapter[]): number[] {
  const explicit: number[] = [];
  for (const ch of chapters) {
    if (/^sc(ene)?[_ ]?\d+$/i.test(ch.name.trim())) explicit.push(ch.index);
  }
  if (explicit.length) return explicit;

  const starts: number[] = [];
  let lastLeading: number | null = null;
  for (const ch of chapters) {
    const m = /^\d+/.exec(ch.name);
    if (!m) continue;
    const n = parseInt(m[0], 10);
    if (lastLeading !== null && n !== lastLeading) starts.push(ch.index);
    lastLeading = n;
  }
  return starts;
}

/** Scene starts + ignore point. With black-frame flags present the fade-in
 *  model decides; without any (a scan record carries names but no frames)
 *  the name suggestions stand in — never both, so a marked disc is not
 *  second-guessed by its chapter labels. */
export function detectScenes(chapters: DetectChapter[]):
    { starts: number[]; ignoreFrom: number | null } {
  const hasFlags = chapters.some(ch => ch.blackStart !== undefined);
  if (!hasFlags) {
    return { starts: suggestedBoundaries(chapters), ignoreFrom: null };
  }
  const starts = chapters
    .filter(ch => ch.blackStart === true && ch.duration >= minStartLength)
    .map(ch => ch.index);
  let ignore: number | null = null;
  for (let i = chapters.length - 1; i >= 0; i -= 1) {
    const ch = chapters[i];
    if (ch.duration <= creditsMaxLength && ch.blackStart === true) ignore = ch.index;
    else break;
  }
  return {
    starts: ignore === null ? starts : starts.filter(s => s < (ignore as number)),
    ignoreFrom: ignore,
  };
}
