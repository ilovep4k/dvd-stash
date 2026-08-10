// The milestone test: a real (fixture) library on disk, the real server on a
// port, and the SAME contract suite the Mac app's payloads satisfy.
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import { promises as fs } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type http from 'node:http';
import { checkServer } from '@dvdstash/contracts';
import { Core } from './server.js';

let root: string;
let server: http.Server;
let base: string;

before(async () => {
  root = await fs.mkdtemp(path.join(os.tmpdir(), 'stash-lib-'));
  const project = path.join(root, 'River Road 1');
  await fs.mkdir(path.join(project, 'Scenes'), { recursive: true });
  await fs.mkdir(path.join(project, 'Screens'), { recursive: true });
  await fs.mkdir(path.join(project, 'Metadata'), { recursive: true });
  await fs.writeFile(path.join(project, 'RIVER_ROAD_1.iso'), 'iso');
  await fs.writeFile(path.join(project, 'cover-front.jpg'), 'jpg');
  await fs.writeFile(path.join(project, 'Screens', 'contact-sheet.jpg'), 'jpg');
  await fs.writeFile(
    path.join(project, 'Scenes', 'River Road 1 (2001) - Rin Adler - Scene 1, 480p.mp4'),
    'mp4bytes');
  await fs.writeFile(path.join(project, 'metadata.md'), `# River Road 1

## Release
- Title: River Road 1
- Year: 2001
- Studio: Northgate Pictures

## Cast
- Rin Adler
- Sara Kowalski

## Scene Breakdown
- Source Site: TestSite
- Year: 2001
- Performers: Rin Adler
- Scenes:
  - Scene 1: Rin Adler
<!-- all-performers: Rin Adler|f; Sara Kowalski|f; Mark Hollis|m -->
`);
  await fs.mkdir(path.join(root, '_DVD Stash'), { recursive: true });
  await fs.writeFile(path.join(root, '_DVD Stash', 'favorite-performers.md'),
                     '- Rin Adler\n');

  const core = new Core({ roots: [root] });
  await core.reload();
  server = core.serve();
  await new Promise<void>(resolve => server.listen(0, () => resolve()));
  const address = server.address();
  base = `http://127.0.0.1:${typeof address === 'object' && address ? address.port : 0}`;
});

after(async () => {
  server?.close();
  await fs.rm(root, { recursive: true, force: true });
});

test('the core passes the same contract as the fixtures', async () => {
  const failures = await checkServer(base, { key: 'River Road 1', path: 'River Road 1/Scenes/River Road 1 (2001) - Rin Adler - Scene 1, 480p.mp4' });
  assert.deepEqual(failures, [],
    failures.map(f => `${f.route}: ${f.problem}`).join('\n'));
});

test('favouriteVia is derived on the server, delimited', async () => {
  const library = await (await fetch(`${base}/library`)).json() as any;
  const scene = library.projects[0].scenes[0];
  assert.equal(scene.favouriteVia, 'Rin Adler');
});

test('the path guard refuses the sibling-prefix trap and dot-dot', async () => {
  for (const bad of ['../etc/passwd', 'River Road 1/../../x',
                     '..', 'River Road 12345/x.mp4']) {
    const res = await fetch(`${base}/video?path=${encodeURIComponent(bad)}`);
    assert.equal(res.status, 404, `must refuse: ${bad}`);
  }
});

test('video streams with Range', async () => {
  const rel = 'River Road 1/Scenes/River Road 1 (2001) - Rin Adler - Scene 1, 480p.mp4';
  const res = await fetch(`${base}/video?path=${encodeURIComponent(rel)}`,
                          { headers: { Range: 'bytes=0-3' } });
  assert.equal(res.status, 206);
  assert.equal(await res.text(), 'mp4b');
});

test('title-kind persists, refuses the unknown, and reads back', async () => {
  // Refusal first: a bad kind must not write anything.
  const bad = await fetch(`${base}/title-kind`, {
    method: 'POST', body: JSON.stringify({ key: 'River Road 1', title: 1, kind: 'nonsense' }),
  });
  assert.equal(bad.status, 400);
  // A GET must never mutate — drive-by <img src> protection.
  const get = await fetch(`${base}/title-kind?key=River%20Road%201&title=1&kind=junk`);
  assert.equal(get.status, 405);
  // The real set lands in rip-choices.json and the /titles payload follows.
  const ok = await fetch(`${base}/title-kind`, {
    method: 'POST', body: JSON.stringify({ key: 'River Road 1', title: 1, kind: 'junk' }),
  });
  assert.equal(ok.status, 200);
  const choices = JSON.parse(await fs.readFile(
    path.join(root, 'River Road 1', 'rip-choices.json'), 'utf8'));
  assert.equal(choices.kinds['1'], 'junk');
});

test('the web page is served', async () => {
  const res = await fetch(`${base}/`);
  const text = await res.text();
  assert.ok(text.startsWith('<!doctype html>'), 'page must be the extracted html');
});

test('POST /step scan runs through the queue and writes the record', async () => {
  // A fake HandBrakeCLI: the scripted JSON Title Set a real scan emits.
  const scanCore = new Core({
    roots: [root],
    runner: async (bin, _args, onLine) => {
      if (bin === 'HandBrakeCLI') {
        const payload = JSON.stringify({
          MainFeature: 1,
          TitleList: [
            { Index: 1, Duration: { Hours: 2, Minutes: 0, Seconds: 0 },
              ChapterList: [...Array(8)].map((_, i) => ({ Name: `Sc_0${i + 1}` })) },
            { Index: 2, Duration: { Hours: 0, Minutes: 1, Seconds: 1 }, ChapterList: [{}] },
          ],
        });
        for (const line of ('JSON Title Set: ' + payload).split('\n')) onLine?.(line);
      }
      return { code: 0, stdout: '', stderr: '' };
    },
  });
  await scanCore.reload();
  const scanServer = scanCore.serve();
  await new Promise<void>(resolve => scanServer.listen(0, () => resolve()));
  const addr = scanServer.address();
  const scanBase = `http://127.0.0.1:${typeof addr === 'object' && addr ? addr.port : 0}`;
  try {
    const res = await fetch(`${scanBase}/step`, {
      method: 'POST', body: JSON.stringify({ key: 'River Road 1', step: 'scan' }),
    });
    assert.equal(res.status, 200);
    // The step runs async behind the queue; poll briefly for the record.
    let record: any = null;
    for (let i = 0; i < 50 && !record; i += 1) {
      await new Promise(r => setTimeout(r, 20));
      record = await fs.readFile(
        path.join(root, 'River Road 1', 'Metadata', 'scan-RIVER_ROAD_1.json'), 'utf8')
        .then(JSON.parse).catch(() => null);
    }
    assert.ok(record, 'scan record must be written');
    assert.equal(record.titles.length, 2);
    assert.equal(record.mainTitle, 1);
    // And /titles now reads it back: scanned, with the kinds travelling.
    const titles = await (await fetch(`${scanBase}/titles?key=River%20Road%201`)).json() as any;
    assert.equal(titles.discs[0].scanned, true);
    assert.equal(titles.discs[0].titles.length, 2);
  } finally {
    scanServer.close();
  }
});

test('an unknown step refuses loudly', async () => {
  const res = await fetch(`${base}/step`, {
    method: 'POST', body: JSON.stringify({ key: 'River Road 1', step: 'summon' }),
  });
  assert.equal(res.status, 501);
});
