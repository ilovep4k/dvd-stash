// The organize steps against temp fixture projects. The constraints under
// test are the ones that protect user data: junk list is exact, nothing is
// ever overwritten, detection never replaces human-marked groups.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, writeFile, readFile, readdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { stepTidy, stepScenes, stepRename, stepFull } from './organize.js';
import type { StepContext } from './steps.js';
import type { Runner } from './exec.js';

async function project(): Promise<string> {
  return mkdtemp(path.join(tmpdir(), 'organize-test-'));
}

async function touch(root: string, ...parts: string[]) {
  const file = path.join(root, ...parts);
  await mkdir(path.dirname(file), { recursive: true });
  await writeFile(file, 'x');
}

function ctx(root: string, run?: Runner): StepContext & { logs: string[] } {
  const logs: string[] = [];
  return {
    project: {
      folder: path.basename(root), path: root, collection: '',
      discs: [{ name: 'ALPHA', kind: 'iso' as const, path: path.join(root, 'ALPHA.iso') }],
      added: 0, modified: 0,
    },
    run: run ?? (async () => ({ code: 0, stdout: '', stderr: '' })),
    presetJSON: '',
    progress: () => {},
    log: m => logs.push(m),
    logs,
  };
}

test('tidy: exact junk list removed, videos to Scenes/, ISO to Source/<stem>/, artwork stays', async () => {
  const root = await project();
  await touch(root, '.DS_Store');
  await touch(root, '._sidecar');
  await touch(root, 'Thumbs.db');
  await touch(root, '@eaDir', 'thumb.jpg');
  await touch(root, 'Scenes', '.DS_Store'); // junk sweep is recursive
  await touch(root, 'clip.mkv');
  await touch(root, 'ALPHA.iso');
  await touch(root, 'poster.jpg');

  const result = await stepTidy(ctx(root));
  const names = await readdir(root);
  assert.ok(!names.includes('.DS_Store') && !names.includes('._sidecar')
    && !names.includes('Thumbs.db') && !names.includes('@eaDir'));
  assert.deepEqual(await readdir(path.join(root, 'Scenes')), ['clip.mkv']);
  assert.deepEqual(await readdir(path.join(root, 'Source', 'ALPHA')), ['ALPHA.iso']);
  assert.ok(names.includes('poster.jpg'), 'artwork must stay put');
  assert.match(result, /5 junk item\(s\) removed, 2 file\(s\) moved/);
  await rm(root, { recursive: true, force: true });
});

test('tidy: an existing target is never overwritten — skip with log', async () => {
  const root = await project();
  await touch(root, 'clip.mkv');
  await writeFile(path.join(root, 'clip.mkv'), 'root copy');
  await touch(root, 'Scenes', 'clip.mkv');
  const c = ctx(root);
  await stepTidy(c);
  assert.equal(await readFile(path.join(root, 'clip.mkv'), 'utf8'), 'root copy',
    'the loose file stays where it was');
  assert.ok(c.logs.some(l => l.includes('target exists')));
  await rm(root, { recursive: true, force: true });
});

const scanRecord = {
  disc: 'ALPHA', mainTitle: 1,
  titles: [{
    index: 1, duration: 5000, chapters: 8,
    chapterNames: ['Intro', 'Sc_01', '1-bj', '1-miss', 'Sc_02', '2-bj', 'Sc_03', '3-bj'],
  }],
};

test('scenes: Sc_NN names become groups in rip-choices.json', async () => {
  const root = await project();
  await mkdir(path.join(root, 'Metadata'), { recursive: true });
  await writeFile(path.join(root, 'Metadata', 'scan-ALPHA.json'),
    JSON.stringify(scanRecord));
  const result = await stepScenes(ctx(root));
  assert.match(result, /3 scene group\(s\)/);
  const choices = JSON.parse(await readFile(path.join(root, 'rip-choices.json'), 'utf8'));
  assert.deepEqual(choices.groups, [
    { label: 'Scene 1', from: 2, to: 4, performers: [] },
    { label: 'Scene 2', from: 5, to: 6, performers: [] },
    { label: 'Scene 3', from: 7, to: 8, performers: [] },
  ]);
  await rm(root, { recursive: true, force: true });
});

test('scenes: user-marked groups are refused, file untouched', async () => {
  const root = await project();
  await mkdir(path.join(root, 'Metadata'), { recursive: true });
  await writeFile(path.join(root, 'Metadata', 'scan-ALPHA.json'),
    JSON.stringify(scanRecord));
  const marked = { groups: [{ label: 'My Scene', from: 3, to: 8, performers: ['Jane'] }] };
  await writeFile(path.join(root, 'rip-choices.json'), JSON.stringify(marked));
  const result = await stepScenes(ctx(root));
  assert.match(result, /not overwriting/);
  assert.deepEqual(
    JSON.parse(await readFile(path.join(root, 'rip-choices.json'), 'utf8')), marked);
  await rm(root, { recursive: true, force: true });
});

test('scenes: no record → asks for a scan instead of guessing', async () => {
  const root = await project();
  assert.match(await stepScenes(ctx(root)), /scan the disc first/);
  await rm(root, { recursive: true, force: true });
});

const metadataMD = `# Rolling Thunder 5

## Release
- Year: 2007

## Credits
- Scenes:
  - Scene 1: Jane Doe
  - Scene 2: Beth Cyan
  - Scene 3: Amy Blue
`;

test('rename: "Scene N" joins to the breakdown; BTS claims nothing', async () => {
  const root = await project();
  await writeFile(path.join(root, 'metadata.md'), metadataMD);
  await touch(root, 'Scenes', 'Rolling Thunder 5 - Scene 1.mp4');
  await touch(root, 'Scenes', 'Old Export Scene 3, 480p.mkv');
  await touch(root, 'Scenes', 'Rolling Thunder 5 - Jane Doe - BTS.mp4');
  const result = await stepRename(ctx(root));
  const names = (await readdir(path.join(root, 'Scenes'))).sort();
  assert.deepEqual(names, [
    'Rolling Thunder 5 (2007) - Amy Blue - Scene 3, 480p.mkv',
    'Rolling Thunder 5 (2007) - Jane Doe - Scene 1.mp4',
    'Rolling Thunder 5 - Jane Doe - BTS.mp4',
  ]);
  assert.match(result, /2 of 2 renamed/);
  await rm(root, { recursive: true, force: true });
});

test('rename: an existing target is never overwritten', async () => {
  const root = await project();
  await writeFile(path.join(root, 'metadata.md'), metadataMD);
  const taken = 'Rolling Thunder 5 (2007) - Jane Doe - Scene 1.mp4';
  await touch(root, 'Scenes', 'RT5 Scene 1.mp4');
  await touch(root, 'Scenes', taken);
  await writeFile(path.join(root, 'Scenes', taken), 'the finished encode');
  const c = ctx(root);
  const result = await stepRename(c);
  assert.equal(await readFile(path.join(root, 'Scenes', taken), 'utf8'),
    'the finished encode', 'the existing file survives');
  assert.ok((await readdir(path.join(root, 'Scenes'))).includes('RT5 Scene 1.mp4'));
  assert.match(result, /SKIPPED/);
  await rm(root, { recursive: true, force: true });
});

test('rename: no breakdown → nothing moves', async () => {
  const root = await project();
  await touch(root, 'Scenes', 'A Scene 1.mp4');
  assert.match(await stepRename(ctx(root)), /no scene breakdown/);
  assert.deepEqual(await readdir(path.join(root, 'Scenes')), ['A Scene 1.mp4']);
  await rm(root, { recursive: true, force: true });
});

test('full: tidy → scan → scenes, each answer in the report', async () => {
  const root = await project();
  await touch(root, '.DS_Store');
  await touch(root, 'ALPHA.iso');
  // Scripted HandBrake scan, the same shape scanDisc parses for real.
  const payload = JSON.stringify({
    MainFeature: 1,
    TitleList: [{
      Index: 1, Duration: { Hours: 1, Minutes: 0, Seconds: 0 },
      ChapterList: [{ Name: 'Intro' }, { Name: 'Sc_01' }, { Name: 'Sc_02' }],
    }],
  });
  const run: Runner = async (_bin, _args, onLine) => {
    onLine?.('JSON Title Set: ' + payload);
    return { code: 0, stdout: '', stderr: '' };
  };
  const result = await stepFull(ctx(root, run));
  assert.match(result, /tidy: .* \| scan: 1 disc\(s\) scanned \| scenes: 2 scene group\(s\)/);
  const choices = JSON.parse(await readFile(path.join(root, 'rip-choices.json'), 'utf8'));
  assert.deepEqual(choices.groups.map((g: any) => [g.from, g.to]), [[2, 2], [3, 3]]);
  await rm(root, { recursive: true, force: true });
});
