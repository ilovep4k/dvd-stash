// The fixture library exercises every layout the Swift scanner reads: the
// five disc layouts, multi-disc Source/, a Disc N container, both collection
// prefixes, junk folders, and ripped-only.
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { scanLibrary, type ScannedProject } from './scan.js';

let root: string;
let projects: ScannedProject[];

async function touch(...parts: string[]) {
  const file = path.join(root, ...parts);
  await mkdir(path.dirname(file), { recursive: true });
  await writeFile(file, '');
}

before(async () => {
  root = await mkdtemp(path.join(tmpdir(), 'scan-test-'));

  // Layout 1: ISO at root.
  await touch('Alpha', 'ALPHA_DISC.iso');
  // Layout 2: ISO in Source/.
  await touch('Bravo', 'Source', 'bravo.iso');
  // Layout 3: VIDEO_TS/ subfolder.
  await touch('Charlie', 'VIDEO_TS', 'VIDEO_TS.IFO');
  // Layout 4: loose IFO + VOB at the project root.
  await touch('Delta', 'VIDEO_TS.IFO');
  await touch('Delta', 'VTS_01_1.VOB');
  // Layout 5 (ripped-only): scenes, no disc.
  await touch('Echo', 'Scenes', 'Echo - Scene 1.mp4');

  // Multi-disc Source/: per-disc folders each holding an Original + MKV/
  // Masters. A stray ISO inside MKV/ must not read as a disc.
  await touch('Foxtrot', 'Source', 'FOX_D1', 'FOX_D1.iso');
  await touch('Foxtrot', 'Source', 'FOX_D1', 'MKV', 'Title 1, 5580s.mkv');
  await touch('Foxtrot', 'Source', 'FOX_D2', 'FOX_D2.iso');
  await touch('Foxtrot', 'Source', 'FOX_D2', 'MKV', 'stray.iso');

  // Disc N containers: one with an ISO, one with a VIDEO_TS tree.
  await touch('Golf', 'Disc 1', 'GOLF_ONE.iso');
  await touch('Golf', 'Disc 2', 'VIDEO_TS', 'VIDEO_TS.IFO');

  // "!" collection with two children plus a leftover Source/ a split
  // left behind — never a project.
  await touch('! River Road', 'River Road 2', 'RIVER_ROAD_2.iso');
  await touch('! River Road', 'River Road 3', 'RIVER_ROAD_3.iso');
  await touch('! River Road', 'Source', 'leftover.iso');

  // "~" collection.
  await touch('~ Night Shift', 'Night Shift 3', 'NIGHT_SHIFT_3.iso');

  // Junk at the root: never projects.
  await touch('_DVD Stash', 'Performers', 'face.jpg');
  await touch('.recycle', 'gone.iso');
  await touch('@eaDir', 'thumb.jpg');
  await touch('.hidden', 'x.iso');

  projects = await scanLibrary(root);
});

after(async () => { await rm(root, { recursive: true, force: true }); });

function project(folder: string): ScannedProject {
  const p = projects.find(p => p.folder === folder);
  assert.ok(p, `no project for ${folder}`);
  return p;
}

test('project count and junk skipping', () => {
  assert.deepEqual(projects.map(p => p.folder).sort(), [
    'Alpha', 'Bravo', 'Charlie', 'Delta', 'Echo', 'Foxtrot', 'Golf',
    'Night Shift 3', 'River Road 2', 'River Road 3',
  ]);
});

test('ISO at root', () => {
  assert.deepEqual(project('Alpha').discs, [
    { name: 'ALPHA_DISC', kind: 'iso', path: path.join(root, 'Alpha', 'ALPHA_DISC.iso') },
  ]);
});

test('ISO in Source/', () => {
  assert.deepEqual(project('Bravo').discs, [
    { name: 'bravo', kind: 'iso', path: path.join(root, 'Bravo', 'Source', 'bravo.iso') },
  ]);
});

test('VIDEO_TS subfolder, named after the project', () => {
  assert.deepEqual(project('Charlie').discs, [
    { name: 'Charlie', kind: 'video_ts', path: path.join(root, 'Charlie', 'VIDEO_TS') },
  ]);
});

test('loose VIDEO_TS.IFO + VOB at root', () => {
  assert.deepEqual(project('Delta').discs, [
    { name: 'Delta', kind: 'loose_vts', path: path.join(root, 'Delta') },
  ]);
});

test('ripped-only has no discs', () => {
  assert.deepEqual(project('Echo').discs, []);
});

test('multi-disc Source/ folders; MKV/ Masters never a disc', () => {
  assert.deepEqual(project('Foxtrot').discs.map(d => [d.name, d.kind]), [
    ['FOX_D1', 'iso'],
    ['FOX_D2', 'iso'],
  ]);
});

test('Disc N containers: ISO stem or container name', () => {
  assert.deepEqual(project('Golf').discs, [
    { name: 'GOLF_ONE', kind: 'iso', path: path.join(root, 'Golf', 'Disc 1', 'GOLF_ONE.iso') },
    { name: 'Disc 2', kind: 'video_ts', path: path.join(root, 'Golf', 'Disc 2', 'VIDEO_TS') },
  ]);
});

test('collections: children are the projects, parent is not', () => {
  assert.equal(project('River Road 2').collection, '! River Road');
  assert.equal(project('River Road 3').collection, '! River Road');
  assert.equal(project('Night Shift 3').collection, '~ Night Shift');
  assert.ok(!projects.some(p => p.folder.startsWith('!') || p.folder.startsWith('~')));
  // The Source/ a split left behind in the collection root is not a project.
  assert.ok(!projects.some(p => p.folder === 'Source'));
  assert.equal(project('Alpha').collection, '');
});

test('folder stat dates are unix seconds', () => {
  const now = Math.floor(Date.now() / 1000);
  for (const p of projects) {
    assert.ok(p.added > 0 && p.added <= now + 1, `${p.folder} added`);
    assert.ok(p.modified > 0 && p.modified <= now + 1, `${p.folder} modified`);
  }
});
