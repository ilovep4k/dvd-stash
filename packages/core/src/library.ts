// Composes the wire payloads from a scanned library — the /library project
// entries and the per-project boxes. The shapes are @dvdstash/contracts'
// fixtures; the rules are the Swift app's, ported with their reasons.

import { promises as fs } from 'node:fs';
import path from 'node:path';
import { ScannedProject } from './scan.js';
import { MovieMetadata, parseMetadata, creditedFavorite } from './metadata.js';
import { normalizeScanRecord } from './steps.js';

const VIDEO_EXTENSIONS = new Set(['mp4', 'm4v', 'mov']);
const MASTER_EXTENSIONS = new Set(['mkv']);

/** Folders that hold pictures. `contains`, not equality — "_screens" is a
 *  real folder in the reference library that an exact test missed. "Scenes"
 *  must NOT match, or an images grid would hide every rip in the project. */
export function isImagesFolder(name: string): boolean {
  const lowered = name.toLowerCase();
  return lowered.includes('photo') || lowered.includes('pic')
    || lowered.includes('screen') || lowered.includes('image');
}

/** Legacy output folders are read forever: done-markers and scene files from
 *  the era before Scenes/ was canonical. */
export const SCENE_FOLDERS = ['Scenes', 'Exported', 'Exported Scenes'];

export interface LibraryOptions {
  /** Favourite performers (the delimited-match list for favouriteVia). */
  preferred: string[];
}

export interface ProjectPayload {
  key: string; title: string; folder: string; year: number | null;
  studio: string; collection: string;
  cast: string[]; preferred: string[]; alsoStarring: string[];
  performers: string[];
  sourceBadge: string; sourceTerm: string;
  fpsClass: string; fieldCadence: string; fieldCadenceDetail: string; scanClass: string;
  exported: boolean; awaitingExport: boolean; masters: number; organized: boolean;
  discSummary: string; mainTitleVideo: string;
  breakdown: { number: number; performer: string; detail: string }[];
  cover: string; artwork: string[];
  added: number; modified: number;
  scenes: ScenePayload[];
  noBreakdown: boolean;
}

export interface ScenePayload {
  name: string; path: string; bytes: number; stream: boolean;
  favourite: boolean; favouriteVia: string;
}

async function listDir(dir: string): Promise<string[]> {
  try { return await fs.readdir(dir); } catch { return []; }
}

async function statOrNull(file: string) {
  try { return await fs.stat(file); } catch { return null; }
}

/** The per-project heart list (scenes.json), tolerated absent. */
async function heartedScenes(projectPath: string): Promise<Set<string>> {
  try {
    const raw = await fs.readFile(path.join(projectPath, 'scenes.json'), 'utf8');
    const parsed = JSON.parse(raw);
    const names: string[] = Array.isArray(parsed) ? parsed
      : Array.isArray(parsed?.favourites) ? parsed.favourites : [];
    return new Set(names.filter((n): n is string => typeof n === 'string'));
  } catch { return new Set(); }
}

/** Scene files across the canonical and legacy folders, relative paths kept
 *  project-relative so the wire never carries an absolute path. */
export async function sceneFiles(projectPath: string):
    Promise<{ name: string; rel: string; bytes: number; master: boolean }[]> {
  const out: { name: string; rel: string; bytes: number; master: boolean }[] = [];
  for (const folder of SCENE_FOLDERS) {
    const dir = path.join(projectPath, folder);
    for (const entry of await listDir(dir)) {
      const ext = path.extname(entry).slice(1).toLowerCase();
      if (!VIDEO_EXTENSIONS.has(ext) && !MASTER_EXTENSIONS.has(ext)) continue;
      const stat = await statOrNull(path.join(dir, entry));
      if (!stat?.isFile()) continue;
      out.push({
        name: entry.replace(/\.[^.]+$/, ''),
        rel: `${folder}/${entry}`,
        bytes: stat.size,
        master: MASTER_EXTENSIONS.has(ext),
      });
    }
  }
  return out;
}

/** Master files under Source/<disc>/MKV plus the legacy Source/MKV. */
async function masterCount(projectPath: string): Promise<number> {
  let count = 0;
  const source = path.join(projectPath, 'Source');
  const roots = [path.join(source, 'MKV')];
  for (const entry of await listDir(source)) {
    roots.push(path.join(source, entry, 'MKV'));
  }
  for (const root of roots) {
    for (const file of await listDir(root)) {
      if (file.toLowerCase().endsWith('.mkv')) count += 1;
    }
  }
  return count;
}

async function coverArt(projectPath: string): Promise<{ cover: string; artwork: string[] }> {
  const entries = await listDir(projectPath);
  const covers = entries.filter(e => /^cover-(front|back)\.[a-z]+$/i.test(e));
  // Directory order is alphabetical, and "back" sorts before "front" — the
  // viewer's deck opens on artwork[0], which put the back cover first.
  covers.sort((a, b) => Number(/back/i.test(a)) - Number(/back/i.test(b)));
  const front = covers.find(e => /front/i.test(e)) ?? '';
  return { cover: front, artwork: covers };
}

function yearFrom(meta: MovieMetadata | null, folder: string): number | null {
  if (meta && meta.year > 0) return meta.year;
  const m = folder.match(/\((19|20)\d{2}\)/);
  return m ? Number(m[0].slice(1, 5)) : null;
}

/** One scanned folder → one wire project. Reads metadata.md (either home:
 *  root or Metadata/), the scene folders, covers, and the scan record's
 *  stored facts when present. */
export async function composeProject(project: ScannedProject,
                                     options: LibraryOptions): Promise<ProjectPayload> {
  const metadataText = await Promise.any([
    fs.readFile(path.join(project.path, 'Metadata', 'metadata.md'), 'utf8'),
    fs.readFile(path.join(project.path, 'metadata.md'), 'utf8'),
  ]).catch(() => null);
  const meta = metadataText ? parseMetadata(metadataText) : null;

  const hearts = await heartedScenes(project.path);
  const files = await sceneFiles(project.path);
  const mp4s = files.filter(f => !f.master);
  const scenes: ScenePayload[] = mp4s.map(f => ({
    name: f.name,
    path: `${project.folder}/${f.rel}`,
    bytes: f.bytes,
    stream: true,
    favourite: hearts.has(f.name),
    // Derived, never written: the delimited filename match, answered by the
    // SERVER so no client grows its own copy of the rule.
    favouriteVia: creditedFavorite(f.name, options.preferred) ?? '',
  }));

  const women = meta?.allPerformers.filter(p => p.female).map(p => p.name)
    ?? meta?.cast ?? [];
  const men = meta?.allPerformers.filter(p => !p.female).map(p => p.name) ?? [];
  const masters = await masterCount(project.path);
  const art = await coverArt(project.path);

  // The scan record travels with the project ("scan once, ever"); its facts
  // fill the pills when present and stay empty-string honest when not.
  const scanFacts = await readScanFacts(project.path);

  return {
    key: project.folder,
    title: project.folder.replace(/\s*\((19|20)\d{2}\)\s*$/, ''),
    folder: project.folder,
    year: yearFrom(meta, project.folder),
    studio: meta?.studio ?? '',
    collection: project.collection,
    cast: women,
    preferred: options.preferred.filter(name =>
      women.some(w => w.toLowerCase() === name.toLowerCase())),
    alsoStarring: men,
    performers: women.slice(0, 1),
    sourceBadge: project.discs[0]?.kind === 'iso' ? 'ISO'
      : project.discs[0]?.kind === 'video_ts' ? 'VIDEO_TS'
      : project.discs[0]?.kind === 'loose_vts' ? 'VIDEO_TS' : '',
    sourceTerm: project.discs[0]?.kind === 'iso' ? 'iso'
      : project.discs.length ? 'video_ts' : '',
    fpsClass: scanFacts.fpsClass, fieldCadence: scanFacts.fieldCadence,
    fieldCadenceDetail: scanFacts.fieldCadenceDetail, scanClass: scanFacts.scanClass,
    exported: mp4s.length > 0,
    // The backlog is DERIVED from disk, so "dismiss" can only mean "stop
    // counting these" — .no-encode lives with the FOLDER, surviving a rescan
    // and being seen from another machine. Nothing is deleted; masters stay.
    awaitingExport: masters > mp4s.length
      && (await statOrNull(path.join(project.path, '.no-encode'))) == null,
    masters,
    organized: (await statOrNull(path.join(project.path, 'Source'))) != null
      || (await statOrNull(path.join(project.path, 'Scenes'))) != null,
    discSummary: scanFacts.discSummary, mainTitleVideo: scanFacts.mainTitleVideo,
    breakdown: (meta?.scenes ?? []).map(s => ({
      number: s.number, performer: s.performer, detail: s.detail ?? s.performer,
    })),
    // Project-relative like every scene path — /cover resolves the first
    // segment by project LOOKUP, so a bare basename resolves nowhere.
    cover: art.cover ? `${project.folder}/${art.cover}` : '',
    artwork: art.artwork.map(a => `${project.folder}/${a}`),
    added: project.added, modified: project.modified,
    scenes,
    noBreakdown: (meta?.scenes ?? []).length === 0,
  };
}

interface ScanFacts {
  fpsClass: string; fieldCadence: string; fieldCadenceDetail: string;
  scanClass: string; discSummary: string; mainTitleVideo: string;
}

/** Metadata/scan-<disc>.json — read before any per-machine cache, loudly
 *  tolerant: a record that exists but won't parse costs a whole disc pass,
 *  so the failure is surfaced by the caller's logs, not swallowed here. */
async function readScanFacts(projectPath: string): Promise<ScanFacts> {
  const empty: ScanFacts = { fpsClass: '', fieldCadence: '', fieldCadenceDetail: '',
                             scanClass: '', discSummary: '', mainTitleVideo: '' };
  const dir = path.join(projectPath, 'Metadata');
  for (const entry of await listDir(dir)) {
    if (!/^scan-.*\.json$/.test(entry)) continue;
    try {
      const record = JSON.parse(await fs.readFile(path.join(dir, entry), 'utf8'));
      // The Mac's records store chapters as ARRAYS — the normalizer reads
      // both dialects; a raw `t.chapters` here once rendered
      // "11 titles, 0[object Object],[object Object]…" on a real project.
      const normalized = normalizeScanRecord(record);
      const titles = normalized?.titles ?? [];
      const chapters = titles.reduce((n: number, t) => n + t.chapters, 0);
      return {
        fpsClass: record.fpsClass ?? '',
        fieldCadence: record.fieldCadence ?? '',
        fieldCadenceDetail: record.fieldCadenceDetail ?? '',
        scanClass: record.scanClass ?? record.fieldCadence ?? '',
        discSummary: titles.length ? `${titles.length} titles, ${chapters} chapters` : '',
        mainTitleVideo: record.mainTitleVideo ?? '',
      };
    } catch { /* surfaced by the route's log, not here */ }
  }
  return empty;
}

/** The favourite performers list — one name per line, Markdown tolerated,
 *  kept beside the library because it is user data. */
export async function readPreferred(libraryRoot: string): Promise<string[]> {
  for (const candidate of [
    path.join(libraryRoot, '_DVD Stash', 'favorite-performers.md'),
    path.join(libraryRoot, '_DVD Stash', 'preferred-performers.txt'),
  ]) {
    try {
      const text = await fs.readFile(candidate, 'utf8');
      return text.split(/\r?\n/)
        .map(line => line.replace(/^[-*#\s]+/, '').trim())
        .filter(line => line && !line.startsWith('<!--'));
    } catch { /* next candidate */ }
  }
  return [];
}
