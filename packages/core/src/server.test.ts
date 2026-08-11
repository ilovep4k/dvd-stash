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
import { thumbPath } from './thumbs.js';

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
  // The scene's lossless master, beside it — what /stream plays.
  await fs.writeFile(
    path.join(project, 'Scenes', 'River Road 1 (2001) - Rin Adler - Scene 1, 480p.mkv'),
    'mkvbytes');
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
                     '- Rin Adler\n- Sara Kowalski\n');
  // Rin has a face on disk, Sara doesn't — /performers must say so for real.
  await fs.mkdir(path.join(root, '_DVD Stash', 'Performers'), { recursive: true });
  await fs.writeFile(path.join(root, '_DVD Stash', 'Performers', 'rin-adler.jpg'), 'jpg');

  // A project whose masters still owe MP4s — the encode backlog.
  const backlog = path.join(root, 'Backlog Film');
  await fs.mkdir(path.join(backlog, 'Source', 'MKV'), { recursive: true });
  await fs.writeFile(
    path.join(backlog, 'Source', 'MKV', 'Backlog Film - Scene 1.mkv'), 'mkv');

  // Projects for the rename-folder step (one to rename, one to collide with).
  const renameMe = path.join(root, 'Rename Me');
  await fs.mkdir(renameMe, { recursive: true });
  await fs.writeFile(path.join(renameMe, 'RENAME_ME.iso'), 'iso');

  // A two-title disc in this core's own record dialect, with a LEGACY
  // choices file (no title field) — those marks belong to the main title.
  const twoTitles = path.join(root, 'Two Titles');
  await fs.mkdir(path.join(twoTitles, 'Metadata'), { recursive: true });
  await fs.writeFile(path.join(twoTitles, 'TWO_TITLES.iso'), 'iso');
  await fs.writeFile(path.join(twoTitles, 'Metadata', 'scan-TWO_TITLES.json'),
    JSON.stringify({
      disc: 'TWO_TITLES', mainTitle: 2,
      titles: [
        { index: 1, duration: 300, chapters: 3, chapterNames: [],
          chapterDurations: [100, 100, 100] },
        { index: 2, duration: 600, chapters: 6, chapterNames: [],
          chapterDurations: [100, 100, 100, 100, 100, 100] },
      ],
    }, null, 2));
  await fs.writeFile(path.join(twoTitles, 'rip-choices.json'), JSON.stringify({
    groups: [{ label: 'Scene 1', from: 1, to: 3, performers: [] },
             { label: 'Scene 2', from: 4, to: 6, performers: [] }],
  }));

  // A collection CHILD carrying a Mac-written scan record: the real library
  // is full of both, and both broke on first contact — the resolver joined
  // folder onto root (missing every collection child) and the record reader
  // assumed this core's own shape (chapters as a count, mainTitle).
  const member = path.join(root, '! RIVER COLLECTION', 'River Road 9 - Ann Example');
  await fs.mkdir(path.join(member, 'Metadata'), { recursive: true });
  await fs.writeFile(path.join(member, 'RIVER_ROAD_9.iso'), 'iso');
  await fs.writeFile(path.join(member, 'cover-front.jpg'), 'jpg');
  await fs.writeFile(path.join(member, 'Metadata', 'scan-RIVER_ROAD_9.json'),
    JSON.stringify({
      disc: { bytes: 8251539456, kind: 'iso-pvd', label: 'RR9_DVD' },
      mainFeature: 2,
      source: 'RIVER_ROAD_9.iso',
      titles: [
        { index: 1, duration: 41, role: 'extra', reason: 'not the feature',
          chapters: [{ index: 1, name: 'Chapter 1', duration: 16, start: 0 },
                     { index: 2, name: 'Chapter 2', duration: 25, start: 16 }] },
        { index: 2, duration: 5400, role: 'feature', reason: 'longest',
          chapters: Array.from({ length: 14 }, (_, i) =>
            ({ index: i + 1, name: `Chapter ${i + 1}`, duration: 385, start: i * 385 })) },
      ],
    }, null, 2));
  // Library-support folders at the root are never projects.
  await fs.mkdir(path.join(root, '_scans'), { recursive: true });
  // The Mac ripper's own choices dialect: t<N> boundaries, not groups.
  await fs.writeFile(path.join(member, 'rip-choices.json'), JSON.stringify({
    t2: { boundaries: [1, 5, 9], ignoreFrom: 12, performers: {},
          performerLists: {}, chapterCategories: {} },
  }));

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
  const rr1 = library.projects.find((p: any) => p.key === 'River Road 1');
  assert.equal(rr1.scenes[0].favouriteVia, 'Rin Adler');
});

test('a Mac-written scan record reads back: titles, chapters, main, kind', async () => {
  const key = encodeURIComponent('River Road 9 - Ann Example');
  const titles = await (await fetch(`${base}/titles?key=${key}`)).json() as any;
  const disc = titles.discs[0];
  assert.equal(disc.scanned, true, JSON.stringify(disc));
  assert.equal(disc.main, 2);                       // mainFeature, not mainTitle
  assert.equal(disc.titles[0].chapters, 2);         // array → count, never concat
  assert.deepEqual(disc.titles[0].chapterNames, ['Chapter 1', 'Chapter 2']);
  assert.equal(disc.titles[0].kind, 'scene');       // role extra → Bonus Scene
  assert.equal(disc.titles[1].kind, 'feature');
  // And the /library summary is a sentence, not an [object Object] spill.
  const library = await (await fetch(`${base}/library`)).json() as any;
  const nine = library.projects.find((p: any) => p.key === 'River Road 9 - Ann Example');
  assert.equal(nine.discSummary, '2 titles, 16 chapters');
  assert.equal(nine.collection, '! RIVER COLLECTION');
});

test('the Mac ripper\'s choices dialect reads back as groups', async () => {
  const key = encodeURIComponent('River Road 9 - Ann Example');
  const chapters = await (await fetch(`${base}/chapters?key=${key}`)).json() as any;
  // t2 boundaries [1,5,9], ignoreFrom 12 → three scenes, credits dropped.
  assert.deepEqual(chapters.groups.map((g: any) => [g.from, g.to]),
                   [[1, 4], [5, 8], [9, 11]], JSON.stringify(chapters.groups));
  assert.equal(chapters.chapters[0].start, true);
  assert.equal(chapters.chapters[4].start, true);
  assert.equal(chapters.chapters[1].start, false);
  // Real per-chapter seconds from the record, not an even split of a guess.
  assert.equal(chapters.chapters[0].duration, 385);
  const plan = await (await fetch(`${base}/plan?key=${key}`)).json() as any;
  assert.equal(plan.scenes.length, 3);
  assert.equal(plan.scenes[0].duration, 385 * 4);
});

test('a collection child serves its files — the folder is a lookup, not a join', async () => {
  const res = await fetch(`${base}/cover?path=${
    encodeURIComponent('River Road 9 - Ann Example/cover-front.jpg')}`);
  assert.equal(res.status, 200);
});

test('underscore folders at the root are library support, not projects', async () => {
  const library = await (await fetch(`${base}/library`)).json() as any;
  assert.ok(!library.projects.some((p: any) => p.key === '_scans'));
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

test('POST /job-cancel kills the running work, and the queue says cancelled', async () => {
  // A runner that behaves like a long rip: it holds until its abort signal
  // fires. If cancel never reaches the signal, this test times out — which is
  // exactly the bug it pins (the job read "cancelled" while the child ran on).
  let sawAbort = false;
  const core = new Core({
    roots: [root],
    runner: (_bin, _args, _onLine, signal) => new Promise((_resolve, reject) => {
      if (signal?.aborted) { sawAbort = true; return reject(new Error('aborted')); }
      signal?.addEventListener('abort', () => { sawAbort = true; reject(new Error('aborted')); });
    }),
  });
  await core.reload();
  const server = core.serve();
  await new Promise<void>(resolve => server.listen(0, () => resolve()));
  const addr = server.address();
  const b = `http://127.0.0.1:${typeof addr === 'object' && addr ? addr.port : 0}`;
  try {
    const res = await fetch(`${b}/step`, {
      method: 'POST', body: JSON.stringify({ key: 'River Road 1', step: 'scan' }),
    });
    assert.equal(res.status, 200);
    // The job is up and running behind the queue.
    let job: any = null;
    for (let i = 0; i < 50 && !job; i += 1) {
      await new Promise(r => setTimeout(r, 20));
      const q = await (await fetch(`${b}/queue`)).json() as any;
      job = q.jobs.find((j: any) => j.running);
    }
    assert.ok(job, 'the step must appear as a running job');

    const cancel = await fetch(`${b}/job-cancel`, {
      method: 'POST', body: JSON.stringify({ id: job.id }),
    });
    assert.equal(cancel.status, 200);

    // The child was actually told to die…
    for (let i = 0; i < 50 && !sawAbort; i += 1) await new Promise(r => setTimeout(r, 20));
    assert.equal(sawAbort, true, 'cancel must abort the running child');
    // …and the queue reports the truth, not the exit code the kill caused.
    let done: any = null;
    for (let i = 0; i < 50 && !done; i += 1) {
      await new Promise(r => setTimeout(r, 20));
      const q = await (await fetch(`${b}/queue`)).json() as any;
      done = q.jobs.find((j: any) => j.id === job.id && !j.running);
    }
    assert.ok(done, 'the job must stop running');
    assert.equal(done.message, 'cancelled');
    assert.equal(done.failed, true);

    // Cancelling nothing in particular fails gracefully, not loudly.
    const ghost = await fetch(`${b}/job-cancel`, {
      method: 'POST', body: JSON.stringify({ id: '999' }),
    });
    assert.equal(ghost.status, 200);
    const bad = await fetch(`${b}/job-cancel`, { method: 'POST', body: JSON.stringify({}) });
    assert.equal(bad.status, 400);
  } finally {
    server.close();
  }
});

test('metadata search + import run through a plugin end to end', async () => {
  // A synthetic plugin folder + a fake fetcher serving both pages.
  const scrapers = await fs.mkdtemp(path.join(os.tmpdir(), 'stash-scrapers-'));
  await fs.writeFile(path.join(scrapers, 'testsite.json'), JSON.stringify({
    name: 'TestSite', hosts: ['example.test'], priority: 30,
    search: {
      url: 'https://www.example.test/results?q={query}',
      queryTransforms: [{ regex: ',', with: '' }],
      readyMarkers: ['id="titleresult"'],
      rows: "//table[@id='titleresult']//tr",
      title: './/a', href: './/a/@href', year: './td[2]',
    },
    movie: {
      title: { xpath: '//h1' },
      cast: { rows: "//div[@class='castbox']", name: './/a' },
      scenes: { rows: "//table[@id='scenes']//tr", number: './td[1]', performers: './td[2]' },
    },
  }));
  const pages: Record<string, string> = {
    'https://www.example.test/results?q=River%20Road%201': `
      <table id="titleresult"><tr><td><a href="https://www.example.test/m/1">River Road 1</a></td><td>2001</td></tr></table>`,
    'https://www.example.test/m/1': `
      <h1>River Road 1</h1>
      <div class="castbox"><a>Rin Adler</a></div>
      <table id="scenes"><tr><td>1</td><td>Rin Adler</td></tr></table>`,
  };
  const metaCore = new Core({
    roots: [root], scrapers: [scrapers],
    fetcher: (async (input: any) => new Response(pages[String(input)] ?? '',
      { status: pages[String(input)] ? 200 : 404 })) as typeof fetch,
  });
  await metaCore.reload();
  const metaServer = metaCore.serve();
  await new Promise<void>(resolve => metaServer.listen(0, () => resolve()));
  const addr = metaServer.address();
  const metaBase = `http://127.0.0.1:${typeof addr === 'object' && addr ? addr.port : 0}`;
  try {
    const search = await (await fetch(`${metaBase}/metadata-search`, {
      method: 'POST', body: JSON.stringify({ key: 'River Road 1' }),
    })).json() as any;
    assert.equal(search.results?.length, 1, JSON.stringify(search));
    assert.equal(search.results[0].year, 2001);

    const imported = await (await fetch(`${metaBase}/metadata-import`, {
      method: 'POST',
      body: JSON.stringify({ key: 'River Road 1', url: search.results[0].url }),
    })).json() as any;
    assert.equal(imported.ok, true, JSON.stringify(imported));
    const recordText = await fs.readFile(
      path.join(root, 'River Road 1', 'Metadata', 'scraper-testsite.md'), 'utf8');
    assert.ok(recordText.includes('### TestSite'), 'per-source record written');
    // metadata.md existed already, so it was UPSERTED, never rewritten.
    const md = await fs.readFile(path.join(root, 'River Road 1', 'metadata.md'), 'utf8');
    assert.ok(md.includes('## Sources'), 'sources section upserted');
    assert.ok(md.includes('# River Road 1'), 'the original heading survives');

    // searchOn travels with every answer: when the site walls off the
    // server's fetch, the human's own browser is the fallback session.
    assert.ok(String(search.searchOn ?? '').includes('example.test'),
      JSON.stringify(search));

    // The human fallback end to end: a page saved from the user's own
    // browser imports with NO url — the canonical link names the address
    // the file save threw away.
    const savedPage = '<link rel="canonical" href="https://www.example.test/m/1">'
      + pages['https://www.example.test/m/1'];
    const pasted = await (await fetch(`${metaBase}/metadata-import`, {
      method: 'POST',
      body: JSON.stringify({ key: 'River Road 1', html: savedPage }),
    })).json() as any;
    assert.equal(pasted.ok, true, JSON.stringify(pasted));

    // And a paste with no canonical link fails with the reason, not a crash.
    const blind = await (await fetch(`${metaBase}/metadata-import`, {
      method: 'POST',
      body: JSON.stringify({ key: 'River Road 1', html: '<h1>No links here</h1>' }),
    })).json() as any;
    assert.equal(blind.ok, false);
    assert.ok(String(blind.error).includes('canonical'), JSON.stringify(blind));
  } finally {
    metaServer.close();
    await fs.rm(scrapers, { recursive: true, force: true });
  }
});

test('zero plugins is a clean error, not a crash', async () => {
  const res = await (await fetch(`${base}/metadata-search`, {
    method: 'POST', body: JSON.stringify({ key: 'River Road 1' }),
  })).json() as any;
  assert.ok(String(res.error ?? '').includes('No metadata plugins'),
    JSON.stringify(res));
});

test('/stream serves an MKV master with ranges and its real content-type', async () => {
  const rel = 'River Road 1/Scenes/River Road 1 (2001) - Rin Adler - Scene 1, 480p.mkv';
  const res = await fetch(`${base}/stream?path=${encodeURIComponent(rel)}`,
                          { headers: { Range: 'bytes=0-3' } });
  assert.equal(res.status, 206);
  assert.equal(res.headers.get('content-type'), 'video/x-matroska');
  assert.equal(await res.text(), 'mkvb');
});

test('the dead stubs are gone from the wire', async () => {
  const q = await (await fetch(`${base}/queue`)).json() as any;
  assert.ok(!('steps' in q), 'steps was a hardcoded {} nothing filled');
  assert.ok(!('gathered' in q), 'gathered was a hardcoded 0');
  const library = await (await fetch(`${base}/library`)).json() as any;
  const p = library.projects[0];
  for (const dead of ['castPics', 'tags', 'metadataIssue']) {
    assert.ok(!(dead in p), `${dead} was an always-empty constant`);
  }
});

test('hasHeadshot is computed from the face files, not hardcoded', async () => {
  const payload = await (await fetch(`${base}/performers`)).json() as any;
  const rin = payload.performers.find((p: any) => p.name === 'Rin Adler');
  const sara = payload.performers.find((p: any) => p.name === 'Sara Kowalski');
  assert.equal(rin?.hasHeadshot, true, JSON.stringify(payload));
  assert.equal(sara?.hasHeadshot, false, JSON.stringify(payload));
});

test('backlog-dismiss writes .no-encode markers and the count stays down', async () => {
  const before = await (await fetch(`${base}/queue`)).json() as any;
  assert.equal(before.backlog, 1, JSON.stringify(before));
  // POST only — a GET fires from any page's <img src>.
  const get = await fetch(`${base}/backlog-dismiss`);
  assert.equal(get.status, 405);
  const res = await (await fetch(`${base}/backlog-dismiss`, {
    method: 'POST', body: JSON.stringify({}),
  })).json() as any;
  assert.equal(res.ok, true);
  assert.equal(res.dismissed, 1);
  // The marker lives with the FOLDER; the masters stay.
  await fs.stat(path.join(root, 'Backlog Film', '.no-encode'));
  await fs.stat(path.join(root, 'Backlog Film', 'Source', 'MKV',
                          'Backlog Film - Scene 1.mkv'));
  const after = await (await fetch(`${base}/queue`)).json() as any;
  assert.equal(after.backlog, 0);
  // And it survives a full recompute from disk.
  await fetch(`${base}/reload`);
  const recomputed = await (await fetch(`${base}/queue`)).json() as any;
  assert.equal(recomputed.backlog, 0);
});

test('a legacy choices file (no title field) reads as the main title', async () => {
  const key = encodeURIComponent('Two Titles');
  const main = await (await fetch(`${base}/chapters?key=${key}`)).json() as any;
  assert.equal(main.title, 2);                       // mainTitle by default
  assert.equal(main.chapters.length, 6);
  assert.equal(main.groups.length, 2);
  assert.equal(main.chapters[0].start, true);
  // The same marks must NOT apply to another title.
  const other = await (await fetch(`${base}/chapters?key=${key}&title=1`)).json() as any;
  assert.equal(other.title, 1);
  assert.equal(other.chapters.length, 3);
  assert.deepEqual(other.groups, []);
  assert.ok(other.chapters.every((c: any) => !c.start));
});

test('a boundary set on one title never leaks into another\'s plan', async () => {
  const key = 'Two Titles';
  const res = await fetch(`${base}/boundary`, {
    method: 'POST', body: JSON.stringify({ key, title: 1, chapter: 2 }),
  });
  assert.equal(res.status, 200);
  const choices = JSON.parse(await fs.readFile(
    path.join(root, 'Two Titles', 'rip-choices.json'), 'utf8'));
  assert.equal(choices.title, 1, 'choices carry the title they were made on');
  assert.deepEqual(choices.groups.map((g: any) => [g.from, g.to]), [[2, 3]]);
  // Title 2's view carries none of title 1's marks…
  const t2 = await (await fetch(`${base}/chapters?key=Two%20Titles&title=2`)).json() as any;
  assert.deepEqual(t2.groups, []);
  assert.ok(t2.chapters.every((c: any) => !c.start));
  // …and the plan shows the title the choices were made on.
  const plan = await (await fetch(`${base}/plan?key=Two%20Titles`)).json() as any;
  assert.equal(plan.title, 1);
  assert.deepEqual(plan.scenes.map((s: any) => [s.from, s.to]), [[2, 3]]);
});

test('rename-folder renames the project and the new key resolves', async () => {
  // Bad names are refused loudly, before anything queues.
  for (const [name, status] of [['', 400], ['a/b', 400], ['.hidden', 400],
                                ['River Road 1', 409]] as [string, number][]) {
    const res = await fetch(`${base}/step`, {
      method: 'POST',
      body: JSON.stringify({ key: 'Rename Me', step: 'rename-folder', name }),
    });
    assert.equal(res.status, status, `"${name}" must be refused with ${status}`);
  }
  await fs.stat(path.join(root, 'Rename Me'));       // refusals renamed nothing

  const ok = await fetch(`${base}/step`, {
    method: 'POST',
    body: JSON.stringify({ key: 'Rename Me', step: 'rename-folder', name: 'Renamed Film' }),
  });
  assert.equal(ok.status, 200);
  // The step runs behind the queue and reloads the library; poll for the key.
  let found = false;
  for (let i = 0; i < 50 && !found; i += 1) {
    await new Promise(r => setTimeout(r, 20));
    const library = await (await fetch(`${base}/library`)).json() as any;
    found = library.projects.some((p: any) => p.key === 'Renamed Film');
  }
  assert.ok(found, 'the renamed key must resolve after the step');
  await fs.stat(path.join(root, 'Renamed Film'));
  await assert.rejects(fs.stat(path.join(root, 'Rename Me')));
  // The queue job's message carries the new key so the page can navigate.
  const q = await (await fetch(`${base}/queue`)).json() as any;
  const job = q.jobs.find((j: any) => j.name?.includes('rename-folder'));
  assert.ok(String(job?.message ?? '').includes('Renamed Film'), JSON.stringify(q.jobs));
});

test('auto-detect persists its ignore point; plan and chips honor it after reload', async () => {
  // A five-chapter disc: black fade-ins on 1, 3 and a short black tail on 5.
  const dataDir = await fs.mkdtemp(path.join(os.tmpdir(), 'stash-data-'));
  const fade = path.join(root, 'Fade Film');
  await fs.mkdir(path.join(fade, 'Metadata'), { recursive: true });
  await fs.writeFile(path.join(fade, 'FADE_FILM.iso'), 'iso');
  await fs.writeFile(path.join(fade, 'Metadata', 'scan-FADE_FILM.json'),
    JSON.stringify({
      disc: 'FADE_FILM', mainTitle: 1,
      titles: [{ index: 1, duration: 1290, chapters: 5, chapterNames: [],
                 chapterDurations: [300, 300, 300, 300, 90] }],
    }));
  const yavg: Record<string, number> = { '1': 1, '2': 50, '3': 1, '4': 50, '5': 1 };
  for (const c of Object.keys(yavg)) {
    const file = thumbPath(dataDir, 'FADE_FILM', 1, Number(c));
    await fs.mkdir(path.dirname(file), { recursive: true });
    await fs.writeFile(file, 'png');
  }
  const core = new Core({
    roots: [root], dataDir,
    // ffmpeg signalstats, scripted: each thumb reads back its YAVG.
    runner: async (_bin, args, onLine) => {
      const file = String(args[args.indexOf('-i') + 1] ?? '');
      const m = /t1-c(\d+)\.png$/.exec(file);
      const v = m ? yavg[m[1]] : undefined;
      if (v !== undefined) onLine?.(`YAVG=${v}`);
      return { code: 0, stdout: '', stderr: '' };
    },
  });
  await core.reload();
  const server = core.serve();
  await new Promise<void>(resolve => server.listen(0, () => resolve()));
  const addr = server.address();
  const b = `http://127.0.0.1:${typeof addr === 'object' && addr ? addr.port : 0}`;
  try {
    const auto = await (await fetch(`${b}/auto-scenes`, {
      method: 'POST', body: JSON.stringify({ key: 'Fade Film' }),
    })).json() as any;
    assert.equal(auto.ok, true, JSON.stringify(auto));
    assert.deepEqual(auto.starts, [1, 3]);
    assert.equal(auto.ignoreFrom, 5);
    // Persisted, not just returned: the file carries the ignore point…
    const choices = JSON.parse(await fs.readFile(
      path.join(fade, 'rip-choices.json'), 'utf8'));
    assert.equal(choices.ignoreFrom, 5);
    assert.equal(choices.title, 1);
    assert.deepEqual(choices.groups.map((g: any) => [g.from, g.to]), [[1, 2], [3, 4]]);
    // …so a fresh read after reload still excludes the tail.
    await fetch(`${b}/reload`);
    const plan = await (await fetch(`${b}/plan?key=Fade%20Film`)).json() as any;
    assert.deepEqual(plan.ignored, [5]);
    assert.deepEqual(plan.scenes.map((s: any) => [s.from, s.to]), [[1, 2], [3, 4]]);
    // /plan answers hasThumb from the same cache /chapters reads.
    assert.equal(plan.scenes[0].hasThumb, true);
    // And the chips: chapters at/after the ignore point are marked.
    const chapters = await (await fetch(`${b}/chapters?key=Fade%20Film`)).json() as any;
    assert.equal(chapters.chapters[4].ignored, true);
    assert.equal(chapters.chapters[0].ignored, false);
  } finally {
    server.close();
    await fs.rm(dataDir, { recursive: true, force: true });
  }
});
