// Chapter thumbnails: one decoded frame per chapter, cached under the data
// dir so a disc is read once, ever. ffmpeg timestamp seeks are unusable on
// VOBs, so frames come from the IFO's exact cell byte offsets (ifo.ts).
//
// Sources resolve per platform: a VIDEO_TS folder is read directly; an ISO
// is MOUNTED (hdiutil on macOS, loop mount on Linux — the same call the Mac
// app made, kept alive and reused so scrubbing never pays a second mount).
// Where mounting isn't permitted (an unprivileged container), thumbnails
// skip WITH the reason — a feature that can't run must say so, not hang.

import { promises as fs } from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { Runner } from './exec.js';
import { parseVMG, parseVTS, frameArgs } from './ifo.js';
import { DiscSource } from './scan.js';
import { safeName } from './steps.js';

const liveMounts = new Map<string, string>();

/** The VIDEO_TS directory for a source, mounting when the source is an ISO.
 *  Returns null with a reason when the platform can't provide one. */
export async function resolveVideoTS(disc: DiscSource, run: Runner):
    Promise<{ dir: string } | { error: string }> {
  if (disc.kind !== 'iso') {
    const dir = disc.kind === 'video_ts' ? disc.path : path.dirname(disc.path);
    return { dir };
  }
  const existing = liveMounts.get(disc.path);
  if (existing) return { dir: existing };
  if (process.platform === 'darwin') {
    const mount = await fs.mkdtemp(path.join(os.tmpdir(), 'stash-iso-'));
    const result = await run('hdiutil',
      ['attach', disc.path, '-readonly', '-nobrowse', '-mountpoint', mount]);
    if (result.code !== 0) return { error: `hdiutil refused: ${result.stderr.slice(0, 200)}` };
    const dir = path.join(mount, 'VIDEO_TS');
    liveMounts.set(disc.path, dir);
    return { dir };
  }
  if (process.platform === 'linux') {
    const mount = await fs.mkdtemp('/tmp/stash-iso-');
    const result = await run('mount', ['-o', 'loop,ro', disc.path, mount]);
    if (result.code !== 0) {
      return { error: 'loop mount refused — run the container with '
        + 'SYS_ADMIN + /dev/loop* or use VIDEO_TS sources for thumbnails' };
    }
    const dir = path.join(mount, 'VIDEO_TS');
    liveMounts.set(disc.path, dir);
    return { dir };
  }
  return { error: `no ISO mount strategy for ${process.platform}` };
}

export interface ThumbPlan {
  title: number;
  chapters: { chapter: number; file: string; sector: number; vobs: string[] }[];
}

/** Where a title/chapter's cached frame lives. Existence == hasThumb. */
export function thumbPath(dataDir: string, disc: string, title: number, chapter: number): string {
  return path.join(dataDir, 'thumbs', safeName(disc), `t${title}-c${chapter}.png`);
}

/** Read the disc's IFOs and plan every chapter frame for one title. */
export async function planThumbs(videoTS: string, dataDir: string, discName: string,
                                 titleNumber: number): Promise<ThumbPlan | { error: string }> {
  const entries = await fs.readdir(videoTS).catch(() => [] as string[]);
  const vmgName = entries.find(e => e.toUpperCase() === 'VIDEO_TS.IFO');
  if (!vmgName) return { error: 'no VIDEO_TS.IFO in the source' };
  const vmg = parseVMG(new Uint8Array(await fs.readFile(path.join(videoTS, vmgName))));
  const title = vmg.find(t => t.titleNumber === titleNumber) ?? vmg[0];
  if (!title) return { error: 'the VMG lists no titles' };
  const vtsName = entries.find(e =>
    e.toUpperCase() === `VTS_${String(title.vtsNumber).padStart(2, '0')}_0.IFO`);
  if (!vtsName) return { error: `no IFO for VTS ${title.vtsNumber}` };
  const vts = parseVTS(new Uint8Array(await fs.readFile(path.join(videoTS, vtsName))));
  const sectors = vts.find(t => t.vtsTitleNumber === title.vtsTitleNumber)?.chapterSectors
    ?? vts[0]?.chapterSectors ?? [];
  if (!sectors.length) return { error: 'the VTS lists no chapter cells' };
  const vobs = entries
    .filter(e => new RegExp(`^VTS_${String(title.vtsNumber).padStart(2, '0')}_[1-9]\\.VOB$`, 'i').test(e))
    .sort()
    .map(e => path.join(videoTS, e));
  if (!vobs.length) return { error: 'no VOBs for the title set' };
  return {
    title: title.titleNumber,
    chapters: sectors.map((sector, i) => ({
      chapter: i + 1,
      file: thumbPath(dataDir, discName, title.titleNumber, i + 1),
      sector,
      vobs,
    })),
  };
}

/** Decode every missing frame in the plan. Incremental by existence — the
 *  cache is the record of work already paid for. */
export async function generateThumbs(plan: ThumbPlan, run: Runner,
                                     progress: (fraction: number, message: string) => void):
    Promise<{ made: number; failed: number }> {
  let made = 0;
  let failed = 0;
  for (const [i, chapter] of plan.chapters.entries()) {
    progress(i / plan.chapters.length, `Frame ${i + 1} of ${plan.chapters.length}`);
    if (await fs.stat(chapter.file).then(() => true).catch(() => false)) continue;
    await fs.mkdir(path.dirname(chapter.file), { recursive: true });
    const result = await run('ffmpeg', frameArgs(chapter.vobs, chapter.sector, chapter.file));
    const wrote = await fs.stat(chapter.file).then(s => s.size > 500).catch(() => false);
    if (result.code === 0 && wrote) made += 1;
    else {
      failed += 1;
      await fs.rm(chapter.file, { force: true });
    }
  }
  return { made, failed };
}
