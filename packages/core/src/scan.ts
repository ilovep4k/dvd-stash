// Library scanner, ported from DVDtoMP4/Services/DVDLibraryScanner.swift.
// Reads the five real-world layouts as-is, forever — a scanner never
// migrates, renames, or writes anything.

import { readdir, stat } from 'node:fs/promises';
import path from 'node:path';

export interface DiscSource {
  name: string;
  kind: 'iso' | 'video_ts' | 'loose_vts';
  path: string;
}

export interface ScannedProject {
  folder: string;      // folder name (drives the title)
  path: string;        // absolute path
  collection: string;  // '' or the raw collection folder name, e.g. "! River Road"
  discs: DiscSource[]; // may be empty (ripped-only)
  added: number;       // unix seconds, folder birthtime
  modified: number;    // unix seconds, folder mtime
}

// Library-owned folders that are never a project at the root.
const SKIP_NAMES = new Set(['_dvd stash', '.recycle', '@eadir']);

// Folder names the library gives its own meaning — never a film, wherever
// they turn up: a collection split leaves the old Source/ and Metadata/
// behind in the collection root, and they were being read as projects.
const CONVENTION_FOLDERS = new Set([
  'source', 'sources', 'scenes', 'screens', 'exported', 'exported scenes',
  'video_ts', 'audio_ts', 'pics', 'photos', 'images', '@eadir', 'metadata',
  '_dvd stash',
]);

// "Disc 1", "DVD 2", "Volume 3", "Part 1", "Disc One", or a bare number.
const DISC_CONTAINER = /^(?:(?:disc|dvd|volume|part)[\s_-]*)?(?:\d+|one|two|three|four|five|six|seven|eight|nine|ten)$/i;

// Source/<disc>/MKV holds Masters, never an Original — a stray file there
// must not read as a source.
const MASTER_FOLDER = 'mkv';

async function entries(dir: string, loud = false) {
  try {
    return (await readdir(dir, { withFileTypes: true }))
      .filter(e => !e.name.startsWith('.') && e.name.toLowerCase() !== '@eadir');
  } catch (error) {
    // An unreadable SUBFOLDER scans as empty; an unreadable ROOT must throw —
    // "library empty" and "library unreadable" are different answers and
    // only one of them should ever be silent.
    if (loud) throw new Error(`cannot read ${dir}: ${(error as Error).message}`);
    return [];
  }
}

async function subdirNames(dir: string): Promise<string[]> {
  return (await entries(dir)).filter(e => e.isDirectory()).map(e => e.name);
}

async function fileNames(dir: string): Promise<string[]> {
  return (await entries(dir)).filter(e => e.isFile()).map(e => e.name);
}

function isoDiscs(dir: string, names: string[]): DiscSource[] {
  return names
    .filter(n => n.toLowerCase().endsWith('.iso'))
    .sort()
    .map(n => ({ name: n.slice(0, -4), kind: 'iso' as const, path: path.join(dir, n) }));
}

// dir/VIDEO_TS/ with a VIDEO_TS.IFO inside — one disc.
async function videoTSDisc(dir: string, discName: string): Promise<DiscSource | null> {
  const vts = path.join(dir, 'VIDEO_TS');
  const inside = await fileNames(vts);
  return inside.some(n => n.toUpperCase() === 'VIDEO_TS.IFO')
    ? { name: discName, kind: 'video_ts', path: vts }
    : null;
}

// Loose VIDEO_TS.IFO (or VTS_01_0.IFO) + at least one VOB directly in dir.
function looseVTSDisc(dir: string, discName: string, names: string[]): DiscSource | null {
  const upper = names.map(n => n.toUpperCase());
  const hasIFO = upper.includes('VIDEO_TS.IFO') || upper.includes('VTS_01_0.IFO');
  const hasVOB = upper.some(n => n.endsWith('.VOB'));
  return hasIFO && hasVOB ? { name: discName, kind: 'loose_vts', path: dir } : null;
}

// All discs in one project folder, in layout-priority order.
async function detectDiscs(folder: string, folderName: string): Promise<DiscSource[]> {
  const discs: DiscSource[] = [];
  const rootFiles = await fileNames(folder);
  const rootDirs = await subdirNames(folder);

  // 1. ISOs at the project root.
  discs.push(...isoDiscs(folder, rootFiles));

  // 2. ISOs under Source/ — Source/*.iso, then Source/<disc name>/*.iso one
  //    level down (where a disc lives beside its MKV/ Masters).
  for (const sourceName of rootDirs.filter(n => /^sources?$/i.test(n))) {
    const sourceDir = path.join(folder, sourceName);
    discs.push(...isoDiscs(sourceDir, await fileNames(sourceDir)));
    for (const sub of (await subdirNames(sourceDir)).sort()) {
      if (sub.toLowerCase() === MASTER_FOLDER) continue;
      const subDir = path.join(sourceDir, sub);
      discs.push(...isoDiscs(subDir, await fileNames(subDir)));
      const vts = await videoTSDisc(subDir, sub);
      if (vts) discs.push(vts);
    }
  }

  // 3. VIDEO_TS/ subfolder — one disc named after the project.
  const vts = await videoTSDisc(folder, folderName);
  if (vts) discs.push(vts);

  // 4. Loose VIDEO_TS.IFO + VOBs at the project root.
  const loose = looseVTSDisc(folder, folderName, rootFiles);
  if (loose) discs.push(loose);

  // 5. "Disc N" containers, each checked for the layouts above.
  for (const container of rootDirs.filter(n => DISC_CONTAINER.test(n)).sort()) {
    const containerDir = path.join(folder, container);
    const containerFiles = await fileNames(containerDir);
    discs.push(...isoDiscs(containerDir, containerFiles));
    const cVts = await videoTSDisc(containerDir, container);
    if (cVts) discs.push(cVts);
    const cLoose = looseVTSDisc(containerDir, container, containerFiles);
    if (cLoose) discs.push(cLoose);
  }

  return discs;
}

async function scanProject(folder: string, collection: string): Promise<ScannedProject> {
  const folderName = path.basename(folder);
  const st = await stat(folder);
  return {
    folder: folderName,
    path: folder,
    collection,
    discs: await detectDiscs(folder, folderName),
    added: Math.floor(st.birthtimeMs / 1000),
    modified: Math.floor(st.mtimeMs / 1000),
  };
}

/// One project per immediate child folder of the root. A child whose name
/// starts with "!" or "~" is a COLLECTION parent — its own children become
/// the projects, tagged with the raw parent folder name.
export async function scanLibrary(root: string): Promise<ScannedProject[]> {
  const projects: ScannedProject[] = [];
  const rootEntries = await entries(root, true);   // the ROOT is loud
  for (const name of rootEntries.filter(e => e.isDirectory()).map(e => e.name)) {
    // Underscore-prefixed folders are library support (_scans, _screens,
    // _DVD Stash), never a film — wherever they turn up.
    if (SKIP_NAMES.has(name.toLowerCase()) || name.startsWith('_')) continue;
    const child = path.join(root, name);
    if (name.startsWith('!') || name.startsWith('~')) {
      for (const member of await subdirNames(child)) {
        if (CONVENTION_FOLDERS.has(member.toLowerCase()) || member.startsWith('_')) continue;
        projects.push(await scanProject(path.join(child, member), name));
      }
    } else {
      projects.push(await scanProject(child, ''));
    }
  }
  return projects.sort((a, b) =>
    a.folder.localeCompare(b.folder, undefined, { numeric: true, sensitivity: 'base' }));
}
