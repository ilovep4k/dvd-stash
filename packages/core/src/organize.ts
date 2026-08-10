// The organize-family steps, ported from organize-dvd.zsh (tidy mechanics)
// and the Mac app's SourceMigration / SceneRename / ChapterRipSession.
// Constraints carried over:
//   - NEVER delete user files. The junk list is exactly .DS_Store, ._*,
//     @eaDir, Thumbs.db — AppleDouble files and Finder/Synology caches.
//   - Artwork stays put; only loose VIDEO files move into Scenes/.
//   - Originals live in Source/<disc>/, the disc name from the file's OWN
//     stem, never a generic "Disc 1". A rename on the same volume, so a
//     7 GB ISO moves instantly.
//   - Never overwrite: any conflict is a skip WITH a log line.
//   - Detected scene starts never overwrite user-marked groups — if
//     rip-choices.json already has groups, refuse with the reason.

import { promises as fs } from 'node:fs';
import path from 'node:path';
import { StepContext, stepScan, ScanTitle, safeName } from './steps.js';
import { detectScenes } from './scenes-detect.js';
import { sceneNumber, newName } from './rename.js';
import { parseMetadata } from './metadata.js';

const JUNK_FILES = new Set(['.ds_store', 'thumbs.db']);
const isJunkFile = (name: string) =>
  JUNK_FILES.has(name.toLowerCase()) || name.startsWith('._');

// The zsh script's is_video list.
const VIDEO_EXTS = new Set(['mp4', 'm4v', 'mkv', 'avi', 'mov', 'webm', 'wmv', 'mpeg', 'mpg']);

/** Junk cleanup + Scenes//Source layout: loose root videos → Scenes/,
 *  a root-level ISO → Source/<iso-stem>/. Conservative on purpose. */
export async function stepTidy(ctx: StepContext): Promise<string> {
  const root = ctx.project.path;
  let junk = 0;
  let moved = 0;
  let skipped = 0;

  // Junk, recursively; @eaDir directories go whole (Synology thumbnails only).
  async function sweep(dir: string): Promise<void> {
    for (const entry of await fs.readdir(dir, { withFileTypes: true }).catch(() => [])) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        if (entry.name.toLowerCase() === '@eadir') {
          await fs.rm(full, { recursive: true, force: true });
          junk += 1;
        } else {
          await sweep(full);
        }
      } else if (isJunkFile(entry.name)) {
        await fs.rm(full, { force: true });
        junk += 1;
      }
    }
  }
  await sweep(root);

  // Same-volume rename; a conflict or failure is a skip, never an overwrite.
  async function move(from: string, toDir: string): Promise<void> {
    const target = path.join(toDir, path.basename(from));
    try {
      await fs.access(target);
      ctx.log(`tidy: ${path.basename(from)} — target exists, left in place`);
      skipped += 1;
      return;
    } catch { /* target free */ }
    try {
      await fs.mkdir(toDir, { recursive: true });
      await fs.rename(from, target);
      moved += 1;
    } catch (error) {
      ctx.log(`tidy: ${path.basename(from)} — move failed (${error}), left in place`);
      skipped += 1;
    }
  }

  for (const entry of await fs.readdir(root, { withFileTypes: true }).catch(() => [])) {
    if (!entry.isFile()) continue;
    const ext = entry.name.replace(/^.*\./, '').toLowerCase();
    if (VIDEO_EXTS.has(ext)) {
      await move(path.join(root, entry.name), path.join(root, 'Scenes'));
    } else if (ext === 'iso') {
      // Source/<disc>/ named from the Original's own filename.
      const stem = entry.name.slice(0, -4);
      await move(path.join(root, entry.name), path.join(root, 'Source', stem));
    }
    // Everything else — artwork above all — stays put.
  }

  return `${junk} junk item(s) removed, ${moved} file(s) moved`
    + (skipped ? `, ${skipped} skipped (see log)` : '');
}

// ponytail: local copy of steps.ts's private scan-record reader — the task
// forbids touching steps.ts beyond what it exports.
async function readScanRecord(projectPath: string, disc: string): Promise<any | null> {
  const dir = path.join(projectPath, 'Metadata');
  for (const entry of await fs.readdir(dir).catch(() => [])) {
    if (!entry.startsWith('scan-') || !entry.endsWith('.json')) continue;
    try {
      const record = JSON.parse(await fs.readFile(path.join(dir, entry), 'utf8'));
      if (record.disc === disc || entry.includes(safeName(disc))) return record;
    } catch { /* unreadable record — keep looking */ }
  }
  return null;
}

/** Detected scene starts → rip-choices.json groups. The scan record carries
 *  chapter NAMES but no decoded frames, so detection here is the name-
 *  suggestion path (Sc_NN / leading-number conventions); the fade-in model
 *  needs the Mac's chapter thumbnails. Refuses to touch user-marked groups. */
export async function stepScenes(ctx: StepContext): Promise<string> {
  const disc = ctx.project.discs[0];
  if (!disc) return 'no disc — nothing to detect scenes on';
  const record = await readScanRecord(ctx.project.path, disc.name);
  if (!record) return 'scan the disc first — detection needs its chapter names';
  const main: ScanTitle | undefined = (record.titles as ScanTitle[])
    .find(t => t.index === record.mainTitle) ?? (record.titles as ScanTitle[])[0];
  if (!main) return 'the scan record lists no titles';

  const choicesPath = path.join(ctx.project.path, 'rip-choices.json');
  let existing: any = {};
  try { existing = JSON.parse(await fs.readFile(choicesPath, 'utf8')); } catch { /* none yet */ }
  if (Array.isArray(existing.groups) && existing.groups.length) {
    // A person marked these; detection never overwrites a human.
    return `rip-choices.json already has ${existing.groups.length} group(s) — not overwriting`;
  }

  const chapters = main.chapterNames.map((name, i) => ({
    index: i + 1, duration: 0, name: name ?? '',
  }));
  const { starts } = detectScenes(chapters);
  if (!starts.length) return 'no scene boundaries suggested by the chapter names';

  const sorted = [...starts].sort((a, b) => a - b);
  const groups = sorted.map((from, i) => ({
    label: `Scene ${i + 1}`,
    from,
    to: (i + 1 < sorted.length ? sorted[i + 1] - 1 : main.chapters),
    performers: [],
  }));
  await fs.writeFile(choicesPath, JSON.stringify({ ...existing, groups }, null, 2));
  return `${groups.length} scene group(s) written to rip-choices.json`;
}

/** Rename Scenes/ files whose "Scene N" joins to the metadata.md breakdown,
 *  to the library convention. The whole plan is built first (the dry run),
 *  then applied; an existing target is never overwritten. */
export async function stepRename(ctx: StepContext): Promise<string> {
  const metaText = await fs.readFile(
    path.join(ctx.project.path, 'metadata.md'), 'utf8').catch(() => null);
  const meta = metaText ? parseMetadata(metaText) : null;
  if (!meta || !meta.scenes.length) {
    return 'metadata.md has no scene breakdown — nothing to join on';
  }

  const scenesDir = path.join(ctx.project.path, 'Scenes');
  const plan: { from: string; to: string }[] = [];
  for (const file of (await fs.readdir(scenesDir).catch(() => [])).sort()) {
    const n = sceneNumber(file);
    if (n === null) continue;
    const scene = meta.scenes.find(s => s.number === n);
    if (!scene || !scene.performer) continue;
    // Keep the resolution the old name carried, if any.
    const res = /\b(\d{3,4})p\b/.exec(file)?.[1] ?? '';
    const ext = /\.([^./]+)$/.exec(file)?.[1] ?? '';
    const target = newName(meta.title, meta.year || null, scene.performer, n, res, ext);
    if (target !== file) plan.push({ from: file, to: target });
  }
  if (!plan.length) return 'every joinable scene file already carries its name';

  let renamed = 0;
  const lines: string[] = [];
  for (const { from, to } of plan) {
    const target = path.join(scenesDir, to);
    try {
      await fs.access(target);
      ctx.log(`rename: ${to} already exists — ${from} left as-is`);
      lines.push(`SKIPPED ${from} → ${to}`);
      continue;
    } catch { /* target free */ }
    await fs.rename(path.join(scenesDir, from), target);
    renamed += 1;
    lines.push(`${from} → ${to}`);
  }
  return `${renamed} of ${plan.length} renamed: ${lines.join('; ')}`;
}

/** The whole pass: tidy → scan → scenes, each step's answer in the report. */
export async function stepFull(ctx: StepContext): Promise<string> {
  const tidy = await stepTidy(ctx);
  const scan = await stepScan(ctx);
  const scenes = await stepScenes(ctx);
  return `tidy: ${tidy} | scan: ${scan} | scenes: ${scenes}`;
}
