// metadata.md parsing, ported from the Mac app's Swift services:
//   ProjectMetadataService.parse(text:)  → parseMetadata
//   SourceSections.parse / parseScene    → parseSources
//   FavoriteScenes.credits/creditedFavorite → creditedFavorite
// The Swift self-tests are the spec; metadata.test.ts pins the same traps.
// Constraints carried over:
//   - "## IAFD" is the legacy credits heading, read forever.
//   - IAFD owns a scene's cast, AdultEmpire owns the timings; AE fills the
//     cast only where IAFD credited nobody.
//   - AE minutes/[starts<=Ns] come off the WHOLE row — most rows have no
//     title, and reading them inside the title branch dropped both.
//   - "  - Scene 1:" credits nobody; without the trailing-colon check the
//     label itself became a performer called "Scene 1:".
//   - The gendered all-performers line sits at the END of the file, so men
//     are dropped from scene casts after the parse, and a row left with only
//     men stays as written (losing it would renumber every scene after).

export interface SceneCredit {
  number: number;
  /** Lead female name — what a rip is named from. */
  performer: string;
  detail?: string;
  title?: string;
  minutes?: number;
  /** AdultEmpire's upper bound on where the scene starts, seconds in. */
  startsBefore?: number;
  /** The row's full cast; absent (not []) when the row credits nobody. */
  performers?: string[];
}

export interface MovieMetadata {
  title: string;
  year: number;
  studio?: string;
  /** Display cast — the women, in file order. */
  cast: string[];
  /** Hidden `<!-- all-performers: Name|f; Name|m -->` line (or ## Cast fallback). */
  allPerformers: { name: string; female: boolean }[];
  scenes: SceneCredit[];
  sourceSite?: string;
  sourceURL?: string;
}

// Current heading first; "## IAFD" was written by 300+ files and is read forever.
const CREDITS_HEADINGS = ['## credits', '## iafd'];

function isCreditsHeading(line: string): boolean {
  return CREDITS_HEADINGS.includes(line.trim().toLowerCase());
}

interface AEScene {
  title?: string;
  minutes?: number;
  startsBefore?: number;
  performers: string[];
}

// Three shapes in the library, and only the first has a colon:
//   "Scene 1: Title — A, B (18 min) [starts<=260s]"
//   "Scene 1 — A, B (18 min) [starts<=260s]"   no title
//   "Scene 6 (24 min) [starts<=7040s]"         neither
function parseAEScene(entry: string): { number: number; scene: AEScene } | null {
  const at = entry.toLowerCase().indexOf('scene ');
  if (at < 0) return null;
  const afterScene = entry.slice(at + 'scene '.length);
  const numMatch = /^\d+/.exec(afterScene);
  if (!numMatch) return null;
  const scene: AEScene = { performers: [] };
  // Off the WHOLE entry — see the constraint block up top.
  const min = /(\d+)\s*min/.exec(entry);
  if (min) scene.minutes = parseInt(min[1], 10);
  const starts = /\[starts<=(\d+)s\]/.exec(entry);
  if (starts) scene.startsBefore = parseInt(starts[1], 10);
  const colon = entry.indexOf(': ');
  const body = colon >= 0
    ? entry.slice(colon + 2)
    : afterScene.replace(/^ */, '').replace(/^\d*/, '');
  const dash = body.indexOf(' — ');
  if (dash >= 0) {
    if (colon >= 0) scene.title = body.slice(0, dash).trim();
    const names = body.slice(dash + 3);
    const paren = names.indexOf(' (');
    scene.performers = (paren >= 0 ? names.slice(0, paren) : names)
      .split(',').map(s => s.trim()).filter(Boolean);
  } else if (colon >= 0) {
    // Title only, no cast after it. (Faithful to Swift: first word only.)
    scene.title = body.split(' ')[0];
  }
  return { number: parseInt(numMatch[0], 10), scene };
}

export function parseMetadata(text: string): MovieMetadata | null {
  let title = '';
  let year = 0;
  let studio: string | undefined;
  let scenes: SceneCredit[] = [];
  let allPerformers: { name: string; female: boolean }[] = [];
  let sourceSite: string | undefined;
  let sourceURL: string | undefined;
  const visibleCast: string[] = [];

  let inScenes = false;
  let inCast = false;
  let inCredits = false;
  let inSources = false;
  let inAE = false;
  let inAEScenes = false;
  const aeScenes = new Map<number, AEScene>();

  for (const raw of text.split('\n')) {
    const line = raw.trim();
    // Section state (the Swift parser's first chain — both chains run per line).
    if (line.startsWith('## ')) {
      inCast = line.toLowerCase() === '## cast';
      inCredits = isCreditsHeading(line);
      inSources = line.toLowerCase() === '## sources';
      inAE = false;
      inAEScenes = false;
      inScenes = false;
    } else if (line.startsWith('### ') && inSources) {
      inAE = line.toLowerCase() === '### adultempire';
      inAEScenes = false;
    } else if (inCredits && line.startsWith('- Source Site: ')) {
      sourceSite = line.slice('- Source Site: '.length);
    } else if (inCast && line.startsWith('- ')) {
      const name = line.slice(2).trim();
      if (name && !visibleCast.includes(name)) visibleCast.push(name);
    }
    // Facts (the second chain).
    if (raw.startsWith('# ') && !title) {
      title = raw.slice(2).trim();
    } else if (line.startsWith('- Year: ') && year === 0) {
      const digits = line.slice('- Year: '.length, '- Year: '.length + 4);
      year = /^\d+$/.test(digits) ? parseInt(digits, 10) : 0;
    } else if (line.startsWith('- Studio: ')) {
      studio = line.slice('- Studio: '.length);
    } else if (line.startsWith('- Source: ')) {
      if (inCredits) sourceURL = line.slice('- Source: '.length);
    } else if (line.startsWith('<!-- all-performers: ')) {
      const body = line.slice('<!-- all-performers: '.length).replace(' -->', '');
      allPerformers = body.split('; ').flatMap(pair => {
        const parts = pair.split('|');
        const name = (parts[0] ?? '').trim();
        return name ? [{ name, female: parts.length < 2 || parts[1] !== 'm' }] : [];
      });
    } else if (line === '- Scenes:') {
      if (inCredits) inScenes = true;
      else if (inAE) inAEScenes = true;
    } else if (inScenes) {
      if (raw.startsWith('  - ')) {
        // IAFD format: "  - {scene title}: {performers}" — names after the LAST ": ".
        const entry = raw.slice(4);
        const sep = entry.lastIndexOf(': ');
        const performers = sep >= 0 ? entry.slice(sep + 2)
          : entry.endsWith(':') ? ''  // "  - Scene 1:" — a row that credits nobody
          : entry;
        // ALL the names on the row, in credited order — keeping only the first
        // left the second woman credited to no scene at all.
        const names = performers.split(/[;,]/).map(s => s.trim()).filter(Boolean);
        scenes.push({
          number: scenes.length + 1,
          performer: names[0] ?? '',
          detail: entry,
          // undefined, not [], when nobody is credited — the AE merge tests for it.
          performers: names.length ? names : undefined,
        });
      } else if (!raw.startsWith('  ') && line !== '') {
        inScenes = false;
      }
    } else if (inAEScenes && raw.startsWith('  - ')) {
      const parsed = parseAEScene(raw.slice(4));
      if (parsed) aeScenes.set(parsed.number, parsed.scene);
    } else if (inAEScenes && !raw.startsWith('  ') && line !== '') {
      inAEScenes = false;
    }
  }

  // IAFD is the BASELINE for the breakdown; AdultEmpire enriches it.
  // Per-field, not per-source: AE alone measures timings, IAFD alone reliably
  // has the per-scene cast a rip is named from.
  if (aeScenes.size > 0) {
    const sortedAE = [...aeScenes.entries()].sort((a, b) => a[0] - b[0]);
    if (scenes.length === 0) {
      // AE only becomes the breakdown when IAFD brought none at all.
      scenes = sortedAE.map(([number, ae]) => ({
        number,
        performer: ae.performers[0] ?? '',
        title: ae.title,
        minutes: ae.minutes,
        startsBefore: ae.startsBefore,
        performers: ae.performers,
      }));
    } else {
      for (const scene of scenes) {
        const ae = aeScenes.get(scene.number);
        if (!ae) continue;
        if (ae.title !== undefined) scene.title = ae.title;
        if (ae.minutes !== undefined) scene.minutes = ae.minutes;
        if (ae.startsBefore !== undefined) scene.startsBefore = ae.startsBefore;
        // The cast stays IAFD's; AE fills only where IAFD credited nobody.
        if (!scene.performers || scene.performers.length === 0) {
          scene.performers = ae.performers;
        }
      }
      // Add AE scenes IAFD doesn't have (measured: AE 5, IAFD 4).
      const have = new Set(scenes.map(s => s.number));
      for (const [number, ae] of sortedAE) {
        if (have.has(number)) continue;
        scenes.push({
          number,
          performer: ae.performers[0] ?? '',
          title: ae.title,
          minutes: ae.minutes,
          startsBefore: ae.startsBefore,
          performers: ae.performers,
        });
      }
      scenes.sort((a, b) => a.number - b.number);
    }
  }

  if (!title) return null;

  // No hidden gendered line (older file) → visible ## Cast, assumed female.
  // ponytail: the Mac's PerformerStore manual-gender overrides stay Mac-side.
  if (allPerformers.length === 0 && visibleCast.length > 0) {
    allPerformers = visibleCast.map(name => ({ name, female: true }));
  }
  // Genders are only known NOW (the hidden line is at the end of the file):
  // drop the men from each scene's cast; a row left with only men stays as
  // written, or every scene after it would renumber.
  const males = new Set(allPerformers.filter(p => !p.female).map(p => p.name.toLowerCase()));
  if (males.size > 0) {
    for (const scene of scenes) {
      if (!scene.performers) continue;
      const women = scene.performers.filter(n => !males.has(n.toLowerCase()));
      if (women.length === 0) continue;
      scene.performers = women;
      scene.performer = women[0];
    }
  }

  return {
    title,
    year,
    studio,
    cast: allPerformers.filter(p => p.female).map(p => p.name),
    allPerformers,
    scenes,
    sourceSite,
    sourceURL,
  };
}

// ---------------------------------------------------------------------------
// "## Sources" — each site's UNMERGED record. Sources disagree in ways worth
// seeing (aliases, AE's measured scene starts), so nothing here is merged.

export interface SourceRecord {
  name: string;
  fields: Record<string, string>;
  cast: string[];
  scenes: {
    number: number;
    title: string;
    performers: string;
    minutes: number;
    /** Upper bound on where this scene starts, seconds into the title. */
    startsBefore?: number;
  }[];
}

// "Scene 1: Fashion with Passion — Anna, John Smith (17 min) [starts<=180s]"
function parseSourceScene(line: string): SourceRecord['scenes'][number] | null {
  const num = /^Scene\s+(\d+)/.exec(line);
  if (!num) return null;
  const scene: SourceRecord['scenes'][number] = {
    number: parseInt(num[1], 10), title: '', performers: '', minutes: 0,
  };
  let rest = line.slice(num[0].length);
  const bound = /\[starts<=(\d+)s\]/.exec(rest);
  if (bound) {
    scene.startsBefore = parseInt(bound[1], 10);
    rest = rest.replace(bound[0], '');
  }
  const mins = /\((\d+) min\)/.exec(rest);
  if (mins) {
    scene.minutes = parseInt(mins[1], 10);
    rest = rest.replace(mins[0], '');
  }
  rest = rest.replace(/^[: ]+|[: ]+$/g, '');
  // "<title> — <performers>", where either half can be absent.
  const dash = rest.indexOf(' — ');
  if (dash >= 0) {
    scene.title = rest.slice(0, dash).trim();
    scene.performers = rest.slice(dash + 3).trim();
  } else {
    scene.title = rest.trim();
  }
  return scene;
}

export function parseSources(text: string): SourceRecord[] {
  const start = text.indexOf('\n## Sources\n');
  if (start < 0) return [];
  const rest = text.slice(start + '\n## Sources\n'.length);
  // Stops at the next top-level heading; Sources is not always last.
  const end = rest.indexOf('\n## ');
  const body = end >= 0 ? rest.slice(0, end) : rest;

  const records: SourceRecord[] = [];
  let current: SourceRecord | null = null;
  let inScenes = false;

  for (const line of body.split('\n')) {
    if (line.startsWith('### ')) {
      if (current) records.push(current);
      current = { name: line.slice(4).trim(), fields: {}, cast: [], scenes: [] };
      inScenes = false;
      continue;
    }
    if (!current) continue;
    if (line.startsWith('  - ')) {
      if (inScenes) {
        const scene = parseSourceScene(line.slice(4));
        if (scene) current.scenes.push(scene);
      }
    } else if (line.startsWith('- ')) {
      const entry = line.slice(2);
      if (entry.startsWith('Scenes:')) {
        inScenes = true;
        continue;
      }
      inScenes = false;
      const colon = entry.indexOf(':');
      if (colon < 0) continue;
      const key = entry.slice(0, colon).trim();
      const value = entry.slice(colon + 1).trim();
      if (key === 'Cast') {
        current.cast = value.split(';').map(s => s.trim()).filter(Boolean);
      } else {
        current.fields[key] = value;
      }
    }
  }
  if (current) records.push(current);
  return records;
}

// ---------------------------------------------------------------------------
// Favourite-by-cast: does this scene FILENAME credit a favourite performer?

// Delimited, not `contains` — a bare substring test makes "Ali" match Alice
// and Natalia, and a library this size has both.
function creditsName(filename: string, favorite: string): boolean {
  const stem = filename.replace(/\.[^./]+$/, '').toLowerCase();
  const needle = favorite.trim().toLowerCase();
  if (!needle || !stem) return false;
  const isLetter = (ch: string) => /\p{L}/u.test(ch);
  let from = 0;
  let found: number;
  while ((found = stem.indexOf(needle, from)) !== -1) {
    const beforeOK = found === 0 || !isLetter(stem[found - 1]);
    const after = found + needle.length;
    const afterOK = after === stem.length || !isLetter(stem[after]);
    if (beforeOK && afterOK) return true;
    // A repeated near-miss must not stop the scan before the real hit.
    from = found + 1;
  }
  return false;
}

/** Which favourite name a scene filename credits, if any. */
export function creditedFavorite(filename: string, favorites: string[]): string | null {
  return favorites.find(f => creditsName(filename, f)) ?? null;
}
