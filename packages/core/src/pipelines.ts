// Rip/encode pipelines, ported from the Swift app:
//   chapterRip  ← ConversionViewModel.runChapterRip + MakeMKVService
//   encodeMP4   ← ConversionViewModel.runMP4Encode  + HandBrakeService
//
// Load-bearing rules carried over verbatim:
// - The disc is read ONCE regardless of group count: one makemkvcon `mkv`
//   pass into a local temp MKV, then every scene group is an ffmpeg -c copy
//   cut out of that intermediate.
// - Never trust an exit code alone: every output must exist at plausible
//   size (ffmpeg can report success after a full disk mid-mux; a preset can
//   silently produce nothing).
// - `.part.<name>` staging, renamed into place only after the size check —
//   an interrupted encode is never mistaken for a finished scene.
// - Output names carry `{res}p` from an ffprobe of the RIPPED master, and
//   deliberately NO fps: ffprobe reports an interlaced DVD as 29.97 (its
//   frame rate) when the content is 60 fields/sec and bobs to 59.94, so real
//   60fps material would get stamped "30fps". Cadence lives in metadata.md,
//   where it can be corrected; a filename can't be.

import { mkdir, mkdtemp, readdir, rename, rm, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import type { Runner } from './exec.js';

export interface RipGroup { label: string; from: number; to: number; performers: string[] }

export interface ChapterRipSpec {
  source: string;          // iso or VIDEO_TS path
  titleIndex: number;      // HandBrake title index (for messages only)
  titleDuration: number;   // seconds, from the HandBrake scan
  titleChapters: number;   // for makemkv id matching — makemkv ids ≠ HandBrake indexes
  groups: RipGroup[];      // 1-based inclusive chapter ranges
  outputDir: string;       // project Scenes/
  baseName: (group: RipGroup, res: number) => string;
}

export interface Progress { (fraction: number, message: string): void }

// ---------------------------------------------------------------------------
// makemkvcon robot-output parsing (verified against a real library ISO in the
// Swift service, 2026-07-31):
//   TINFO:<id>,8,0,"41"       attr 8 = chapter count
//   TINFO:<id>,9,0,"2:03:17"  attr 9 = duration
//   PRGV:current,total,65536  total/max = whole-operation fraction
// ---------------------------------------------------------------------------

export function parseMakemkvProgress(line: string): number | null {
  if (!line.startsWith('PRGV:')) return null;
  const nums = line.slice('PRGV:'.length).split(',').map(Number);
  if (nums.length !== 3 || !nums.every(Number.isFinite) || nums[2]! <= 0) return null;
  return Math.min(nums[1]! / nums[2]!, 1);
}

function parseClock(value: string): number {
  // "2:19:10" or "1:40"
  return value.split(':').reverse()
    .reduce((sum, part, i) => sum + Number(part) * 60 ** i, 0);
}

/** Find the makemkvcon title id matching a HandBrake-scanned title. Chapter
 *  count must agree (both tools read it straight out of the IFO); duration
 *  may drift a few seconds between the two scanners' cell counting, so the
 *  nearest duration wins within the chapter-count pool. Falls back to
 *  nearest duration overall if no chapter count lines up — exactly the shape
 *  of a HandBrake ISO scan that collapsed the disc into one title. */
export function matchMakemkvTitle(infoOutput: string, duration: number, chapters: number): number | null {
  const byId = new Map<number, { duration: number; chapters: number }>();
  for (const line of infoOutput.split('\n')) {
    if (!line.startsWith('TINFO:')) continue;
    const parts = line.slice('TINFO:'.length).split(',');
    if (parts.length < 4) continue;
    const id = Number(parts[0]);
    const attr = Number(parts[1]);
    if (!Number.isInteger(id) || !Number.isInteger(attr)) continue;
    const value = parts.slice(3).join(',').replace(/^"|"$/g, '');
    const title = byId.get(id) ?? { duration: 0, chapters: 0 };
    if (attr === 8) title.chapters = Number(value) || 0;
    else if (attr === 9) title.duration = parseClock(value);
    else continue;
    byId.set(id, title);
  }
  const titles = [...byId.entries()];
  if (titles.length === 0) return null;
  const byChapters = titles.filter(([, t]) => t.chapters === chapters);
  const pool = byChapters.length ? byChapters : titles;
  return pool.reduce((best, cur) =>
    Math.abs(cur[1].duration - duration) < Math.abs(best[1].duration - duration) ? cur : best)[0];
}

/** FFMETADATA chapter track rebased to a cut's own timeline: absolute start
 *  times minus `offset`, clamped at 0. A chapter's END is the next chapter's
 *  rebased start; the last one is a zero-length marker (players seek to
 *  marks, not spans — same behaviour the Swift path produces at a cut's
 *  trailing edge). Title escaping per ffmpeg's metadata syntax. */
export function ffmetadataForChapters(starts: number[], names: string[], offset: number): string {
  const lines = [';FFMETADATA1'];
  starts.forEach((start, i) => {
    const s = Math.max(0, start - offset);
    const next = starts[i + 1];
    const e = next === undefined ? s : Math.max(s, next - offset);
    lines.push('[CHAPTER]', 'TIMEBASE=1/1000',
               `START=${Math.round(s * 1000)}`, `END=${Math.round(e * 1000)}`);
    const name = names[i];
    if (name) {
      lines.push('title=' + name
        .replace(/\\/g, '\\\\').replace(/=/g, '\\=')
        .replace(/;/g, '\\;').replace(/#/g, '\\#').replace(/\n/g, ' '));
    }
  });
  return lines.join('\n') + '\n';
}

// makemkvcon source spec: ISO files via `iso:`, DVD folders via `file:`.
// ponytail: the Swift service also builds a VIDEO_TS symlink shim for folders
// of loose VTS files; add that when a headless host actually has one.
function sourceSpec(source: string): string {
  return source.toLowerCase().endsWith('.iso') ? `iso:${source}` : `file:${source}`;
}

async function fileSize(file: string): Promise<number> {
  try { return (await stat(file)).size; } catch { return 0; }
}

interface Chapter { start: number; end: number; title?: string }

const clamp = (n: number, lo: number, hi: number) => Math.min(Math.max(n, lo), hi);

/** One lossless makemkvcon pass over the title, then each group cut out with
 *  ffmpeg -c copy into `outputDir`. Returns the written files. */
export async function chapterRip(spec: ChapterRipSpec, run: Runner, progress: Progress): Promise<string[]> {
  const source = sourceSpec(spec.source);

  progress(0.01, 'Scanning disc with MakeMKV');
  const info = await run('makemkvcon', ['-r', '--minlength=0', '--cache=1', 'info', source]);
  const id = matchMakemkvTitle(info.stdout, spec.titleDuration, spec.titleChapters);
  if (id === null) {
    throw new Error(`MakeMKV disc scan failed: no title matches `
      + `${Math.round(spec.titleDuration)}s / ${spec.titleChapters} chapters`
      + (info.code !== 0 ? ` (exit ${info.code})` : ''));
  }

  // Rip locally, cut to the (possibly SMB) library: the big file's one write
  // and one read stay on local disk.
  const tempDir = await mkdtemp(path.join(tmpdir(), 'makemkv-'));
  try {
    // The one disc pass, no matter how many groups follow.
    const rip = await run('makemkvcon',
      ['-r', '--minlength=0', '--progress=-same', 'mkv', source, String(id), tempDir],
      line => {
        const f = parseMakemkvProgress(line);
        if (f !== null) progress(0.02 + f * 0.78, `Lossless MKV rip — ${Math.round(f * 100)}%`);
      });

    // Never trust the exit code alone: success is an actual MKV of plausible
    // size (largest, if makemkvcon wrote extras).
    const mkvs = (await readdir(tempDir)).filter(n => n.toLowerCase().endsWith('.mkv'));
    let master = '';
    let masterSize = 0;
    for (const name of mkvs) {
      const size = await fileSize(path.join(tempDir, name));
      if (size > masterSize) { master = path.join(tempDir, name); masterSize = size; }
    }
    if (masterSize <= 1_000_000) {
      throw new Error(`MakeMKV rip failed: ${rip.code !== 0 ? `exit ${rip.code}` : 'no MKV produced'}`);
    }

    // The ripped master's own chapter marks are the authoritative cut points,
    // and its stream height names the outputs ({res}p — never fps, see top).
    const probe = await run('ffprobe',
      ['-v', 'quiet', '-print_format', 'json', '-show_chapters', '-show_streams', master]);
    const parsed = JSON.parse(probe.stdout || '{}') as {
      chapters?: { start_time: string; end_time: string; tags?: { title?: string } }[];
      streams?: { codec_type?: string; height?: number }[];
    };
    const chapters: Chapter[] = (parsed.chapters ?? []).map(c => ({
      start: Number(c.start_time), end: Number(c.end_time), title: c.tags?.title,
    }));
    if (chapters.length === 0) throw new Error('ripped MKV has no chapter marks to cut at');
    const res = parsed.streams?.find(s => s.codec_type === 'video')?.height ?? 0;
    const total = chapters[chapters.length - 1]!.end;

    await mkdir(spec.outputDir, { recursive: true });
    const written: string[] = [];
    for (const [idx, group] of spec.groups.entries()) {
      const base = spec.baseName(group, res);
      const finalPath = path.join(spec.outputDir, `${base}.mkv`);
      // Hidden staging name: a killed run never leaves a file that looks like
      // a finished scene.
      const partPath = path.join(spec.outputDir, `.part.${base}.mkv`);

      // 1-based inclusive range, clamped to what the MKV really has.
      const startIdx = clamp(group.from, 1, chapters.length) - 1;
      const endIdx = clamp(group.to, 1, chapters.length) - 1;
      const segStart = chapters[startIdx]!.start;
      const segEnd = chapters[endIdx]!.end;

      // Chapters rebased to the clip's own timeline.
      const contained = chapters.filter(c => c.end > segStart && c.start < segEnd - 0.001);
      let metaPath: string | null = null;
      if (contained.length) {
        metaPath = path.join(tempDir, `chapters-${idx}.txt`);
        await writeFile(metaPath, ffmetadataForChapters(
          contained.map(c => c.start), contained.map(c => c.title ?? ''), segStart));
      }

      // -ss BEFORE -i: input-side seek starts the output timeline at 0,
      // matching the rebased chapters — output-side -ss keeps source
      // timestamps and the matroska muxer drops the chapter track entirely.
      const args: string[] = [];
      if (segStart > 0) args.push('-ss', segStart.toFixed(3));
      args.push('-i', master);
      if (metaPath) args.push('-i', metaPath);
      if (segEnd < total - 0.001) args.push('-t', (segEnd - segStart).toFixed(3));
      if (metaPath) args.push('-map_metadata', '1', '-map_chapters', '1');
      args.push('-c', 'copy', '-y', partPath);

      const cut = await run('ffmpeg', args);
      const size = await fileSize(partPath);
      if (cut.code !== 0 || size <= 100_000) {
        await rm(partPath, { force: true });
        throw new Error(`${base}: cut produced ${size} bytes (ffmpeg exit ${cut.code})`);
      }
      await rm(finalPath, { force: true });
      await rename(partPath, finalPath);
      written.push(finalPath);
      progress(0.8 + ((idx + 1) / spec.groups.length) * 0.2, `Cut ${base}`);
    }
    return written;
  } finally {
    await rm(tempDir, { recursive: true, force: true });
  }
}

// First real preset in a HandBrake UserPresets.json — presets nest inside
// Folder entries' ChildrenArray.
function firstPresetName(node: unknown): string | null {
  if (Array.isArray(node)) {
    for (const item of node) {
      const found = firstPresetName(item);
      if (found) return found;
    }
    return null;
  }
  if (typeof node !== 'object' || node === null) return null;
  const o = node as { PresetName?: string; Folder?: boolean; PresetList?: unknown; ChildrenArray?: unknown };
  if (typeof o.PresetName === 'string' && !o.Folder) return o.PresetName;
  return firstPresetName(o.PresetList) ?? firstPresetName(o.ChildrenArray);
}

/** Master MKV → `<outputDir>/<same name>.mp4` with the imported HandBrake
 *  preset. `presetJSON` is the UserPresets.json CONTENT (written to a temp
 *  file for --preset-import-file; the preset name is read out of it, so the
 *  encode is the GUI's, with zero parameter translation). HandBrake treats a
 *  plain file as title 1, so there is no second encoder config. */
export async function encodeMP4(masterPath: string, outputDir: string, presetJSON: string,
                                run: Runner, progress: Progress): Promise<string> {
  const presetName = firstPresetName(JSON.parse(presetJSON));
  if (!presetName) throw new Error('no preset found in preset JSON');

  const base = path.basename(masterPath).replace(/\.[^.]+$/, '');
  const finalPath = path.join(outputDir, `${base}.mp4`);
  const partPath = path.join(outputDir, `.part.${base}.mp4`);

  const tempDir = await mkdtemp(path.join(tmpdir(), 'hb-preset-'));
  try {
    const presetFile = path.join(tempDir, 'preset.json');
    await writeFile(presetFile, presetJSON);
    await mkdir(outputDir, { recursive: true });
    await rm(partPath, { force: true });

    const result = await run('HandBrakeCLI', [
      '--preset-import-file', presetFile,
      '-Z', presetName,
      '-i', masterPath,
      '-t', '1',
      '-m',            // chapter markers survive into the MP4
      // Preset runs verbatim with two corrections (see HandBrakeService):
      // CFR — the preset's PFR mode drops frames wherever comb-detect calls
      // one progressive, visible stutter; single pass — multi-pass is moot
      // in constant-quality mode.
      '--cfr', '--no-multi-pass',
      '-o', partPath,
    ], line => {
      // "Encoding: task 1 of 1, 45.23 % (...)"
      const m = line.match(/(\d+\.\d+) %/);
      if (m) progress(Math.min(Number(m[1]) / 100, 1), `Encoding — ${m[1]}%`);
    });

    // Per repo convention: never trust the CLI's exit code alone.
    const size = await fileSize(partPath);
    if (result.code !== 0 || size <= 1_000_000) {
      await rm(partPath, { force: true });
      throw new Error(`HandBrakeCLI exit ${result.code}: output was ${size} bytes`);
    }
    await rm(finalPath, { force: true });
    await rename(partPath, finalPath);
    return finalPath;
  } finally {
    await rm(tempDir, { recursive: true, force: true });
  }
}
