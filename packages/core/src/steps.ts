// The steps a client can name. The viewer is a dumb remote: it says which
// of the CORE's own steps to run and the core runs it exactly as its own
// automation would — no layout rules, no naming, no chapter logic client-side.

import { promises as fs } from 'node:fs';
import path from 'node:path';
import { Runner } from './exec.js';
import { chapterRip, encodeMP4, RipGroup } from './pipelines.js';
import { ScannedProject } from './scan.js';

export interface ScanTitle {
  index: number; duration: number; chapters: number; chapterNames: string[];
}

/** HandBrakeCLI's --json scan of a source: the titles, their durations and
 *  chapter counts — the facts every rip decision hangs off. */
export async function scanDisc(source: string, run: Runner):
    Promise<{ titles: ScanTitle[]; mainTitle: number }> {
  const lines: string[] = [];
  await run('HandBrakeCLI', ['--json', '-i', source, '-t', '0', '--min-duration', '10'],
            line => lines.push(line));
  const text = lines.join('\n');
  // The scan payload follows a "JSON Title Set:" marker; everything after it
  // is one JSON object (HandBrake keeps its progress chatter before it).
  const marker = text.indexOf('JSON Title Set:');
  if (marker < 0) return { titles: [], mainTitle: 0 };
  const payload = extractJSON(text.slice(marker + 'JSON Title Set:'.length));
  if (!payload) return { titles: [], mainTitle: 0 };
  const titles: ScanTitle[] = (payload.TitleList ?? []).map((t: any) => ({
    index: t.Index ?? 0,
    duration: (t.Duration?.Hours ?? 0) * 3600 + (t.Duration?.Minutes ?? 0) * 60
      + (t.Duration?.Seconds ?? 0),
    chapters: (t.ChapterList ?? []).length,
    chapterNames: (t.ChapterList ?? []).map((c: any) => c.Name ?? ''),
  }));
  const main = titles.reduce((best, t) => t.duration > (best?.duration ?? 0) ? t : best,
                             titles[0]);
  return { titles, mainTitle: payload.MainFeature ?? main?.index ?? 0 };
}

function extractJSON(text: string): any | null {
  const start = text.indexOf('{');
  if (start < 0) return null;
  let depth = 0;
  for (let i = start; i < text.length; i += 1) {
    if (text[i] === '{') depth += 1;
    if (text[i] === '}') {
      depth -= 1;
      if (depth === 0) {
        try { return JSON.parse(text.slice(start, i + 1)); } catch { return null; }
      }
    }
  }
  return null;
}

/** Filename-safe and STABLE: the same disc must produce the same record name
 *  every time or the scan it points at is orphaned on the next launch. */
export function safeName(name: string): string {
  return [...name].map(ch => /[\p{L}\p{N} _-]/u.test(ch) ? ch : '-').join('').trim();
}

/** Scan records come in TWO dialects — this core's own (chapters as a count,
 *  mainTitle, disc as a string) and the Mac app's (chapters as an array of
 *  {name,duration}, mainFeature, disc as {label,bytes}). "Scan once, ever"
 *  is the promise the record exists to keep, so BOTH read back identically
 *  and every reader goes through this one normalizer — a second reader with
 *  its own shape guess is how "11 titles, 0[object Object]" shipped. */
export function normalizeScanRecord(raw: any): {
  disc: string; mainTitle: number;
  titles: (ScanTitle & { role?: string; roleReason?: string; kind?: string;
                         chapterDurations?: number[] })[];
} | null {
  const rawTitles = Array.isArray(raw?.titles) ? raw.titles : null;
  if (!rawTitles || !rawTitles.length) return null;
  const titles = rawTitles.map((t: any, i: number) => ({
    index: t.index ?? i + 1,
    duration: t.duration ?? 0,
    chapters: Array.isArray(t.chapters) ? t.chapters.length : (t.chapters ?? 0),
    chapterNames: Array.isArray(t.chapters)
      ? t.chapters.map((c: any) => String(c?.name ?? ''))
      : (t.chapterNames ?? []),
    // Real per-chapter seconds when the record has them (Mac dialect) —
    // the fade-in model's >=60 s rule needs them, an even split lies.
    chapterDurations: Array.isArray(t.chapters)
      ? t.chapters.map((c: any) => Number(c?.duration ?? 0))
      : (t.chapterDurations ?? []),
    ...(t.role ? { role: t.role } : {}),
    ...(t.reason ?? t.roleReason ? { roleReason: t.reason ?? t.roleReason } : {}),
    ...(t.kind ? { kind: t.kind } : {}),
  }));
  const longest = titles.reduce((best: any, t: any) =>
    t.duration > (best?.duration ?? 0) ? t : best, titles[0]);
  return {
    disc: typeof raw.disc === 'string' ? raw.disc
      : String(raw.disc?.label ?? raw.source ?? ''),
    mainTitle: raw.mainTitle ?? raw.mainFeature ?? longest?.index ?? 0,
    titles,
  };
}

export interface StepContext {
  project: ScannedProject;
  run: Runner;
  presetJSON: string;
  progress: (fraction: number, message: string) => void;
  log: (message: string) => void;
}

/** Scan every disc and store the record WITH the project — "scan once,
 *  ever": the record survives the project moving machines. */
export async function stepScan(ctx: StepContext): Promise<string> {
  const dir = path.join(ctx.project.path, 'Metadata');
  await fs.mkdir(dir, { recursive: true });
  let scanned = 0;
  for (const disc of ctx.project.discs) {
    ctx.progress(scanned / ctx.project.discs.length, `Scanning ${disc.name}…`);
    const result = await scanDisc(disc.path, ctx.run);
    if (!result.titles.length) {
      ctx.log(`${disc.name}: scan produced no titles — record not written`);
      continue;
    }
    await fs.writeFile(path.join(dir, `scan-${safeName(disc.name)}.json`),
                       JSON.stringify({ disc: disc.name, ...result }, null, 2));
    scanned += 1;
  }
  return `${scanned} disc(s) scanned`;
}

/** Encode every master still owing an MP4 — the backlog is derived from
 *  disk, so "what still needs doing" is answered by name, not by a list. */
export async function stepEncode(ctx: StepContext): Promise<string> {
  const masters = await mastersOwingMP4(ctx.project.path);
  let done = 0;
  for (const master of masters) {
    ctx.progress(done / masters.length, `Encoding ${path.basename(master)}…`);
    await encodeMP4(master, path.join(ctx.project.path, 'Scenes'), ctx.presetJSON,
                    ctx.run, (f, m) => ctx.progress((done + f) / masters.length, m));
    done += 1;
  }
  return done ? `${done} MP4(s) encoded` : 'nothing owed an encode';
}

async function mastersOwingMP4(projectPath: string): Promise<string[]> {
  const owed: string[] = [];
  const scenes = new Set(
    (await fs.readdir(path.join(projectPath, 'Scenes')).catch(() => []))
      .filter(f => f.toLowerCase().endsWith('.mp4'))
      .map(f => f.replace(/\.[^.]+$/, '')));
  const source = path.join(projectPath, 'Source');
  const roots = [path.join(source, 'MKV')];
  for (const entry of await fs.readdir(source).catch(() => [])) {
    roots.push(path.join(source, entry, 'MKV'));
  }
  for (const root of roots) {
    for (const file of await fs.readdir(root).catch(() => [])) {
      if (!file.toLowerCase().endsWith('.mkv')) continue;
      if (!scenes.has(file.replace(/\.[^.]+$/, ''))) owed.push(path.join(root, file));
    }
  }
  return owed;
}

/** rip-choices.json has two dialects, like the scan records: this core
 *  writes {title, ignoreFrom, groups:[{label,from,to,performers}]}, the
 *  Mac's ripper writes {"t<N>": {boundaries:[...], ignoreFrom, performers}}.
 *  Both read back as groups — a hand-marked disc must not show "Rip 0
 *  scenes" — and the Mac's keys are never clobbered on write.
 *
 *  Groups are SCOPED to the title they were marked on: `title` names it, and
 *  a legacy file without one means the main title — so boundaries set on
 *  title 3 never silently apply to title 1. `mainTitle` defaults to `title`
 *  for callers that only ever ask about the main title. */
export function choiceGroups(raw: any, title: number, chapterCount: number,
                             mainTitle: number = title):
    { label: string; from: number; to: number; performers: string[] }[] {
  if (Array.isArray(raw?.groups) && raw.groups.length
      && (raw.title ?? mainTitle) === title) {
    return raw.groups.map((g: any, i: number) => ({
      label: g.label ?? `Scene ${i + 1}`,
      from: g.from ?? 1, to: g.to ?? chapterCount,
      performers: Array.isArray(g.performers) ? g.performers
        : g.performer ? [g.performer] : [],
    }));
  }
  const t = raw?.[`t${title}`];
  const bounds: number[] = Array.isArray(t?.boundaries)
    ? [...t.boundaries].sort((a: number, b: number) => a - b) : [];
  if (!bounds.length) return [];
  const stop = typeof t.ignoreFrom === 'number' ? t.ignoreFrom - 1 : chapterCount;
  return bounds.map((from: number, i: number) => ({
    label: `Scene ${i + 1}`,
    from,
    to: Math.min((bounds[i + 1] ?? stop + 1) - 1, stop),
    performers: [t.performers?.[String(from)]].filter(Boolean) as string[],
  }));
}

/** Rip the marked title: groups from rip-choices.json when the ripper has
 *  marked scene starts, else the whole title as one group. One disc pass
 *  either way. The title ripped is the one the CHOICES were made on
 *  (choices.title, legacy files meaning the main title) — then the caller's
 *  requested title, then the main title. */
export async function stepRipTitle(ctx: StepContext,
                                   requestedTitle?: number): Promise<string> {
  const disc = ctx.project.discs[0];
  if (!disc) return 'no disc to rip';
  const record = await readScan(ctx.project, disc.name);
  if (!record) return 'scan the disc first — the rip needs its title facts';
  const choices = await readChoices(ctx.project);
  const titleIndex = (typeof choices?.title === 'number' ? choices.title : undefined)
    ?? requestedTitle ?? record.mainTitle;
  const main = (record.titles as ScanTitle[])
    .find((t: ScanTitle) => t.index === titleIndex)
    ?? (record.titles as ScanTitle[])[0];
  if (!main) return 'the scan record lists no titles';

  const marked = choiceGroups(choices, main.index, main.chapters, record.mainTitle);
  const groups: RipGroup[] = marked.length ? marked
    : [{ label: 'Full Title', from: 1, to: main.chapters, performers: [] }];

  const files = await chapterRip({
    source: disc.path,
    titleIndex: main.index,
    titleDuration: main.duration,
    titleChapters: main.chapters,
    groups,
    outputDir: path.join(ctx.project.path, 'Scenes'),
    baseName: (group, res) => {
      const year = ctx.project.folder.match(/\((19|20)\d{2}\)/)?.[0] ?? '';
      const names = group.performers.join(' & ');
      return [ctx.project.folder.replace(/\s*\((19|20)\d{2}\)\s*$/, ''),
              year ? year.slice(1, -1) : '', names, group.label]
        .filter(Boolean).join(' - ') + `, ${res}p`;
    },
  }, ctx.run, ctx.progress);
  return `${files.length} file(s) ripped`;
}

async function readScan(project: ScannedProject, disc: string): Promise<any | null> {
  const dir = path.join(project.path, 'Metadata');
  for (const entry of await fs.readdir(dir).catch(() => [])) {
    if (!entry.startsWith('scan-') || !entry.endsWith('.json')) continue;
    try {
      const record = normalizeScanRecord(
        JSON.parse(await fs.readFile(path.join(dir, entry), 'utf8')));
      if (record && (record.disc === disc || entry.includes(safeName(disc)))) return record;
    } catch { /* logged by the route */ }
  }
  return null;
}

async function readChoices(project: ScannedProject): Promise<any | null> {
  try {
    return JSON.parse(await fs.readFile(
      path.join(project.path, 'rip-choices.json'), 'utf8'));
  } catch { return null; }
}

// MARK: cadence + thumbnails

/** The idet probe: ~500 frames classified by ffmpeg answer the real 60fps
 *  question the disc header lies about — interlaced (true 60fps on
 *  deinterlace), telecine (3:2 pulldown film, 24p content), or progressive.
 *  Probed once, stored in the scan record where a wrong answer can be
 *  corrected; a filename can't be. */
export async function probeCadence(videoTS: string, run: Runner):
    Promise<{ fieldCadence: string; fpsClass: string; fieldCadenceDetail: string } | null> {
  const { promises: pfs } = await import('node:fs');
  const entries = await pfs.readdir(videoTS).catch(() => [] as string[]);
  const vob = entries.filter(e => /^VTS_\d\d_[1-9]\.VOB$/i.test(e)).sort()[0];
  if (!vob) return null;
  const lines: string[] = [];
  await run('ffmpeg', ['-hide_banner', '-i', path.join(videoTS, vob),
                       '-vf', 'idet', '-frames:v', '500', '-an', '-f', 'null', '-'],
            line => lines.push(line));
  const text = lines.join('\n');
  const multi = /Multi frame detection: TFF:\s*(\d+)\s*BFF:\s*(\d+)\s*Progressive:\s*(\d+)/.exec(text);
  const repeated = /Repeated Fields: Neither:\s*(\d+)\s*Top:\s*(\d+)\s*Bottom:\s*(\d+)/.exec(text);
  if (!multi) return null;
  const tff = Number(multi[1]); const bff = Number(multi[2]); const prog = Number(multi[3]);
  const frames = tff + bff + prog || 1;
  const repeats = repeated ? Number(repeated[2]) + Number(repeated[3]) : 0;
  const detail = `idet: TFF ${tff}, BFF ${bff}, progressive ${prog}`
    + (repeats ? `, repeated ${repeats}` : '');
  // Telecine shows repeated fields; true interlace dominates the multi count.
  if (repeats > frames * 0.12) {
    return { fieldCadence: 'telecine', fpsClass: '24p', fieldCadenceDetail: detail };
  }
  if (tff + bff > prog) {
    return { fieldCadence: 'interlaced', fpsClass: '60fps', fieldCadenceDetail: detail };
  }
  return { fieldCadence: 'progressive', fpsClass: '30fps', fieldCadenceDetail: detail };
}
