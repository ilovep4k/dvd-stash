// Pipeline tests run against a FAKE Runner scripting tool output — no
// makemkvcon/ffmpeg/HandBrakeCLI needed. Fixtures mirror the Swift services'
// measured data (The Lantern 17: HandBrake 7397 s vs MakeMKV 7377 s for the
// same 41-chapter title).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readdir, readFile, rm, stat, writeFile } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import type { Runner, RunResult } from './exec.js';
import {
  chapterRip, encodeMP4, ffmetadataForChapters,
  matchMakemkvTitle, parseMakemkvProgress, type ChapterRipSpec,
} from './pipelines.js';

// makemkvcon info output: ids in makemkv's OWN order, deliberately not the
// HandBrake title indexes the spec carries.
const INFO = [
  'TCOUNT:3',
  'TINFO:0,8,0,"2"',
  'TINFO:0,9,0,"0:05:02"',   // 302 s, 2 chapters
  'TINFO:1,8,0,"41"',
  'TINFO:1,9,0,"2:02:57"',   // 7377 s, 41 chapters
  'TINFO:1,27,0,"A1-01.mkv"',
  'TINFO:2,8,0,"1"',
  'TINFO:2,9,0,"2:03:10"',   // 7390 s, 1 chapter — closer duration, wrong chapters
  '',
].join('\n');

test('PRGV lines parse to a fraction; everything else to null', () => {
  assert.equal(parseMakemkvProgress('PRGV:100,32768,65536'), 0.5);
  assert.equal(parseMakemkvProgress('PRGV:0,65536,65536'), 1);
  assert.equal(parseMakemkvProgress('PRGV:0,0,0'), null);        // max 0: no division
  assert.equal(parseMakemkvProgress('MSG:1005,0,1,"MakeMKV started"'), null);
  assert.equal(parseMakemkvProgress('PRGV:garbage'), null);
});

test('title matching: id ≠ index, duration drift tolerated, chapter count decides', () => {
  // HandBrake says 7397 s / 41 chapters; makemkv id 1 is 20 s off but the
  // chapter count agrees — id 2's duration is CLOSER and must lose.
  assert.equal(matchMakemkvTitle(INFO, 7397, 41), 1);
  // A short extra, within a few seconds.
  assert.equal(matchMakemkvTitle(INFO, 300, 2), 0);
  // No chapter count agrees → nearest duration overall (the collapsed-scan shape).
  assert.equal(matchMakemkvTitle(INFO, 7390, 12), 2);
  // No titles at all.
  assert.equal(matchMakemkvTitle('MSG:2010,0,0,"no disc"', 7397, 41), null);
});

test('ffmetadata rebases chapter starts to the group timeline', () => {
  const out = ffmetadataForChapters([100, 160, 250], ['Sc_01', 'a=b;c', ''], 100);
  const lines = out.trim().split('\n');
  assert.equal(lines[0], ';FFMETADATA1');
  // Chapter 1: 100 → 0, END = next start rebased.
  assert.ok(out.includes('START=0\nEND=60000\ntitle=Sc_01'));
  // Chapter 2: 160 → 60 s; title escaped per ffmpeg metadata syntax.
  assert.ok(out.includes('START=60000\nEND=150000\ntitle=a\\=b\\;c'));
  // Last chapter: zero-length marker, no empty title line.
  assert.ok(out.endsWith('START=150000\nEND=150000\n'));
  // A start before the offset clamps to 0, never negative.
  assert.ok(ffmetadataForChapters([90], ['x'], 100).includes('START=0\nEND=0'));
});

// --- chapterRip against a scripted runner -----------------------------------

// ffprobe fixture: 3 chapters, 480-line video stream.
const PROBE = JSON.stringify({
  chapters: [
    { start_time: '0.000', end_time: '300.000', tags: { title: 'Sc_01' } },
    { start_time: '300.000', end_time: '600.000', tags: { title: 'Sc_02' } },
    { start_time: '600.000', end_time: '900.000', tags: { title: 'Sc_03' } },
  ],
  streams: [{ codec_type: 'audio' }, { codec_type: 'video', height: 480 }],
});

interface Call { bin: string; args: string[] }

// A runner that behaves like the real tools: makemkv `mkv` writes the master
// into the destination dir, ffmpeg writes the `.part.` file it was told to.
function scriptedRunner(calls: Call[],
                        opts: { cutBytes?: number; cutCode?: number; metas?: string[] } = {}): Runner {
  return async (bin, args, onLine): Promise<RunResult> => {
    calls.push({ bin, args });
    if (bin === 'makemkvcon' && args.includes('info')) {
      return { code: 0, stdout: INFO, stderr: '' };
    }
    if (bin === 'makemkvcon' && args.includes('mkv')) {
      onLine?.('PRGV:0,32768,65536');
      await writeFile(path.join(args[args.length - 1]!, 'A1-01.mkv'),
                      Buffer.alloc(1_100_000));
      return { code: 0, stdout: 'MSG:5003,0,0,"Copy complete"', stderr: '' };
    }
    if (bin === 'ffprobe') return { code: 0, stdout: PROBE, stderr: '' };
    if (bin === 'ffmpeg') {
      const out = args[args.length - 1]!;
      // Staging invariant: ffmpeg only ever writes a hidden .part. file.
      assert.ok(path.basename(out).startsWith('.part.'), `ffmpeg writes staging, got ${out}`);
      // Capture the FFMETADATA now — the pipeline sweeps its temp dir on exit.
      const inputs = args.flatMap((a, i) => a === '-i' ? [args[i + 1]!] : []);
      if (inputs[1]) opts.metas?.push(await readFile(inputs[1], 'utf8'));
      await writeFile(out, Buffer.alloc(opts.cutBytes ?? 200_000));
      return { code: opts.cutCode ?? 0, stdout: '', stderr: '' };
    }
    throw new Error(`unscripted tool: ${bin}`);
  };
}

function spec(outputDir: string): ChapterRipSpec {
  return {
    source: '/library/Alpha/Source/ALPHA.iso',
    titleIndex: 1, titleDuration: 7397, titleChapters: 41,
    groups: [
      { label: 'Scene 1', from: 1, to: 2, performers: ['Ann'] },
      { label: 'Scene 2', from: 3, to: 3, performers: ['Bea', 'Cat'] },
    ],
    outputDir,
    baseName: (g, res) => `Alpha (2001) - ${g.performers.join(' & ')} - ${g.label}, ${res}p`,
  };
}

test('chapterRip: one disc pass for N groups, cuts staged then renamed', async () => {
  const out = await mkdtemp(path.join(tmpdir(), 'rip-out-'));
  try {
    const calls: Call[] = [];
    const fractions: number[] = [];
    const metas: string[] = [];
    const files = await chapterRip(spec(out), scriptedRunner(calls, { metas }),
                                   f => fractions.push(f));

    // THE invariant: exactly one makemkvcon `mkv` invocation for 2 groups.
    assert.equal(calls.filter(c => c.bin === 'makemkvcon' && c.args.includes('mkv')).length, 1);
    // ISO sources go through the iso: spec.
    assert.ok(calls[0]!.args.some(a => a === 'iso:/library/Alpha/Source/ALPHA.iso'));
    // Matched makemkv id 1 (not HandBrake index 1 by luck — id 2's duration
    // was closer; the chapter count decided).
    const ripCall = calls.find(c => c.bin === 'makemkvcon' && c.args.includes('mkv'))!;
    assert.equal(ripCall.args[ripCall.args.indexOf('mkv') + 2], '1');

    // Both scenes written, named with {res}p from the post-rip probe — and
    // deliberately no fps (an interlaced DVD probes as 29.97 while bobbing
    // to 59.94; the filename can't be corrected later).
    assert.deepEqual(files.map(f => path.basename(f)), [
      'Alpha (2001) - Ann - Scene 1, 480p.mkv',
      'Alpha (2001) - Bea & Cat - Scene 2, 480p.mkv',
    ]);
    for (const f of files) assert.ok((await stat(f)).size > 0);
    // No staging litter left behind.
    assert.deepEqual((await readdir(out)).filter(n => n.startsWith('.part.')), []);

    // Group 2 (chapters 3-3) cuts with an input-side seek at chapter 3's
    // start and a rebased chapter track.
    const cut2 = calls.filter(c => c.bin === 'ffmpeg')[1]!;
    assert.equal(cut2.args[cut2.args.indexOf('-ss') + 1], '600.000');
    assert.ok(cut2.args.includes('-map_chapters'));
    assert.ok(cut2.args.includes('copy'));
    // Group 2's chapter track is rebased to its own timeline: Sc_03 starts at
    // 600 s absolute, 0 in the cut.
    assert.equal(metas.length, 2);
    assert.ok(metas[1]!.includes('START=0\nEND=0\ntitle=Sc_03'));
    // Group 2 reaches the title's end → no -t (copy to EOF).
    assert.ok(!cut2.args.includes('-t'));
    // Group 1 does not reach the end → bounded by -t.
    const cut1 = calls.filter(c => c.bin === 'ffmpeg')[0]!;
    assert.equal(cut1.args[cut1.args.indexOf('-t') + 1], '600.000');

    assert.ok(fractions.length > 0 && fractions[fractions.length - 1]! === 1);
  } finally {
    await rm(out, { recursive: true, force: true });
  }
});

test('chapterRip: a failed cut leaves no final file and no .part. litter', async () => {
  const out = await mkdtemp(path.join(tmpdir(), 'rip-fail-'));
  try {
    const calls: Call[] = [];
    // ffmpeg "succeeds" but writes 12 bytes — the full-disk-mid-mux shape.
    await assert.rejects(
      chapterRip(spec(out), scriptedRunner(calls, { cutBytes: 12 }), () => {}),
      /12 bytes/);
    assert.deepEqual(await readdir(out), []);
  } finally {
    await rm(out, { recursive: true, force: true });
  }
});

// --- encodeMP4 --------------------------------------------------------------

// Preset nested inside a Folder, like a real UserPresets.json.
const PRESET = JSON.stringify({
  PresetList: [{ Folder: true, ChildrenArray: [{ PresetName: 'DVD TO MP4 final' }] }],
});

test('encodeMP4: imports the preset by name, stages .part., renames on success', async () => {
  const dir = await mkdtemp(path.join(tmpdir(), 'enc-'));
  try {
    const master = path.join(dir, 'Alpha - Scene 1, 480p.mkv');
    await writeFile(master, 'x');
    const calls: Call[] = [];
    const fractions: number[] = [];
    let importedPreset = '';
    const runner: Runner = async (bin, args, onLine) => {
      calls.push({ bin, args });
      assert.equal(bin, 'HandBrakeCLI');
      const out = args[args.indexOf('-o') + 1]!;
      assert.ok(path.basename(out).startsWith('.part.'));
      assert.ok(!existsSync(path.join(dir, 'out', 'Alpha - Scene 1, 480p.mp4')),
                'final must not exist while encoding');
      // Read now — the pipeline sweeps its preset temp dir on exit.
      importedPreset = await readFile(args[args.indexOf('--preset-import-file') + 1]!, 'utf8');
      onLine?.('Encoding: task 1 of 1, 45.23 % (12.3 fps)');
      await writeFile(out, Buffer.alloc(1_100_000));
      return { code: 0, stdout: '', stderr: '' };
    };
    const final = await encodeMP4(master, path.join(dir, 'out'), PRESET, runner,
                                  f => fractions.push(f));
    assert.equal(path.basename(final), 'Alpha - Scene 1, 480p.mp4');
    assert.ok((await stat(final)).size > 1_000_000);
    assert.deepEqual((await readdir(path.join(dir, 'out'))).filter(n => n.startsWith('.part.')), []);

    const args = calls[0]!.args;
    assert.equal(args[args.indexOf('-Z') + 1], 'DVD TO MP4 final');   // found through the Folder nesting
    assert.equal(args[args.indexOf('-t') + 1], '1');                  // plain file = title 1
    assert.ok(args.includes('-m') && args.includes('--cfr') && args.includes('--no-multi-pass'));
    // The imported preset file really contained the preset JSON.
    assert.equal(importedPreset, PRESET);
    assert.equal(fractions.length, 1);
    assert.ok(Math.abs(fractions[0]! - 0.4523) < 1e-9);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test('encodeMP4: a failed encode leaves no final file', async () => {
  const dir = await mkdtemp(path.join(tmpdir(), 'enc-fail-'));
  try {
    const master = path.join(dir, 'scene.mkv');
    await writeFile(master, 'x');
    const runner: Runner = async (_bin, args) => {
      // Dies mid-encode leaving a partial staging file behind.
      await writeFile(args[args.indexOf('-o') + 1]!, Buffer.alloc(500));
      return { code: 1, stdout: '', stderr: 'boom' };
    };
    await assert.rejects(
      encodeMP4(master, path.join(dir, 'out'), PRESET, runner, () => {}),
      /exit 1/);
    // Neither a final MP4 nor staging litter.
    assert.deepEqual(await readdir(path.join(dir, 'out')), []);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
