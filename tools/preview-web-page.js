#!/usr/bin/env node
//
// Serve the embedded web viewer against fake data, so it can be LOOKED AT.
//
// The page lives inside a Swift string with no build step, and the real server
// only runs when the Mac app is unlocked — so the usual way to see a CSS change
// is to unlock the Mac, launch the app, turn remote access on and reach for a
// phone. That is too much friction to iterate on a layout, and the alternative
// is editing colours blind.
//
// check-web-page.js proves the page WORKS. This one shows what it LOOKS like.
// Same extraction, so neither can drift from the file that ships.
//
//   node tools/preview-web-page.js            # fixtures, port 8788
//   node tools/preview-web-page.js lib.json   # a real /library payload
//
const fs = require('fs');
const path = require('path');
const http = require('http');

const SWIFT = path.join(__dirname, '..', 'DVDtoMP4', 'DVDtoMP4', 'Services', 'LibraryServer.swift');
const PORT = +(process.env.PORT || 8788);

// Re-read PER REQUEST, not once at startup. The whole job of this harness is
// to see an edit; a cached copy means reload shows the previous version, and
// the CSS you are staring at is one you already changed.
function readPage() {
  const src = fs.readFileSync(SWIFT, 'utf8');
  const page = (src.match(/private static let webPage = #"""\r?\n([\s\S]*?)\r?\n"""#/) || [])[1];
  if (!page) throw new Error('could not find webPage in LibraryServer.swift');
  return page;
}
readPage();   // fail at startup rather than on the first request

// Two performers with a face and two without, so both branches render.
const cast = ['Rin Adler', 'Rina Delacroix', 'Marina Kessler', 'Jenna Hayle',
              'Sara Kowalski', 'Kelly Devlin', 'Nadia Frost', 'Lisa Marchetti', 'Mia Rider'];

const project = (i, over = {}) => ({
  key: 'Demo ' + i, title: 'River Road ' + i, folder: 'River Road ' + i,
  year: 2000 + i, studio: 'Northgate Pictures', collection: i > 6 ? '! River Road' : '',
  cast, castPics: cast.slice(0, 5), preferred: ['Rin Adler', 'Sara Kowalski'],
  alsoStarring: ['Mark Hollis', 'Erik Everly'],
  performers: ['Rin Adler'], tags: ['sample'],
  sourceBadge: 'ISO', sourceTerm: 'iso', fpsClass: '60fps',
  fieldCadence: 'interlaced', fieldCadenceDetail: 'idet: TFF 502 of 512 frames',
  scanClass: 'interlaced', exported: i % 2 === 0, awaitingExport: i % 2 === 1,
  masters: i % 2, organized: true,
  discSummary: '6 titles, 41 chapters', mainTitleVideo: '29.970 fps, interlaced',
  breakdown: [{ number: 1, performer: 'Rin Adler', detail: 'Rin Adler, Mark Hollis' },
              { number: 2, performer: 'Sara Kowalski', detail: 'Sara Kowalski, Erik Everly' }],
  cover: 'cover.jpg', artwork: ['cover.jpg', 'back.jpg'],
  added: 1700000000, modified: 1730000000,
  scenes: [1, 2, 3].map(n => ({
    name: 'River Road ' + i + ' (200' + i + ') - Rin Adler - Scene ' + n + ', 480p',
    path: 'scene' + n + '.mp4', bytes: 812345678, stream: false, favourite: n === 1,
    // The other way a scene is a favourite: credited, never hearted.
    favouriteVia: n === 2 ? 'Rin Adler' : '',
  })),
  metadataIssue: i === 1 ? 'IAFD found nothing for this title' : '',
  noBreakdown: false,
  ...over,
});

const LIBRARY = process.argv[2] && fs.existsSync(process.argv[2])
  ? JSON.parse(fs.readFileSync(process.argv[2], 'utf8'))
  : { projects: [...Array(9)].map((_, i) => project(i + 1))
        .concat([project(10, { title: 'Bare Folder', key: 'Bare', scenes: [], cast: [],
                               castPics: [], preferred: [], alsoStarring: [], breakdown: [],
                               artwork: [], cover: '', masters: 0, organized: false,
                               noBreakdown: true, metadataIssue: '' })]) };

// A placeholder rather than a real still: this harness is about layout, and a
// coloured rectangle with its own name on it makes a wrong <img> obvious.
const svg = (label, w, h, hue) =>
  `<svg xmlns="http://www.w3.org/2000/svg" width="${w}" height="${h}">`
  + `<rect width="100%" height="100%" fill="hsl(${hue},38%,72%)"/>`
  + `<text x="50%" y="50%" font-family="sans-serif" font-size="${Math.round(w / 12)}"`
  + ` fill="#33333399" text-anchor="middle" dominant-baseline="middle">${label}</text></svg>`;

let hue = 0;
const FIXTURES = {
  '/library': () => LIBRARY,
  '/queue': () => ({ jobs: [{ id: '1', name: 'Ripping title 1', running: true, progress: 0.42,
                              message: 'makemkvcon · 42%' }],
                     gathered: 0, steps: {}, backlog: 3, backlogMasters: 7,
                     backlogNames: ['River Road 2', 'River Road 4'] }),
  '/notices': () => ({ notices: [
    { kind: 'metadata', title: 'Metadata needs you', advice: 'Run Find Metadata',
      project: 'River Road 1', key: 'Demo 1' },
    { kind: 'encode', title: 'Waiting on an encode', advice: 'Encode All',
      project: 'River Road 2', key: 'Demo 2' }] }),
  // Kinds come from the Mac, so the fixture has to supply them or the picker
  // correctly falls back to a plain label and the layout is never seen.
  '/titles': () => ({ kinds: [
      { value: 'feature', label: 'Main Title' }, { value: 'scene', label: 'Bonus Scene' },
      { value: 'bts', label: 'BTS' }, { value: 'interview', label: 'Interview' },
      { value: 'trailer', label: 'Trailer' }, { value: 'intro', label: 'Intro' },
      { value: 'outro', label: 'Outro' }, { value: 'credits', label: 'Credits' },
      { value: 'slideshow', label: 'Slide Show' }, { value: 'menu', label: 'Menu' },
      { value: 'junk', label: 'Ignore' }],
    discs: [{ name: 'RIVER_ROAD_1', badge: 'ISO', scanned: true, main: 1,
    active: true, titles: [
      { index: 1, duration: 7200, chapters: 22, kind: 'feature', kindLabel: 'Main Title',
        role: 'feature', roleReason: 'longest title',
        chapterNames: ['Sc_01', 'Sc_02', 'Sc_03'] },
      { index: 3, duration: 640, chapters: 2, kind: 'interview', kindLabel: 'Interview',
        role: 'extra', roleReason: 'not the longest title', chapterNames: [] },
      { index: 2, duration: 61, chapters: 1, kind: 'junk', kindLabel: 'Ignore',
        role: 'junk', roleReason: 'under the floor',
        chapterNames: [] }] }] }),

  // Two picture folders, a subfolder to drill into, and shapes that stress the
  // flow: a tall contact sheet, a wide panorama, and ordinary stills. This is
  // the whole reason the layout is a flow and not a grid, so the fixture has to
  // contain the thing that settled it.
  '/images': (u) => (u.searchParams.get('sub') ? { folders: [
      { name: 'Contact', sub: 'Screens/Contact', entries: [
        { name: 'sheet-01.jpg', path: 'img/sheet.svg' },
        { name: 'sheet-02.jpg', path: 'img/sheet.svg' }] }] } : { folders: [
      { name: 'Screens', sub: 'Screens', entries: [
        { name: 'Contact', dir: true, sub: 'Screens/Contact' },
        { name: 'contact-sheet.jpg', path: 'img/sheet.svg' },
        { name: 'panorama.jpg', path: 'img/pano.svg' },
        ...[1, 2, 3, 4, 5, 6].map(n => ({ name: 'still-0' + n + '.jpg', path: 'img/still.svg' }))] },
      { name: 'Pics', sub: 'Pics', entries: [
        { name: "Rollin N' Thunder.jpg", path: 'img/still.svg' }] }] }),
  '/plan': () => ({ title: 1, ignored: [21, 22], scenes: [1, 2, 3].map(n => ({
    label: 'Scene ' + n, from: n * 5, to: n * 5 + 4, duration: 1400,
    performer: cast[n], poster: n * 5, hasThumb: true })) }),
  '/files': (u) => ({ entries: u.searchParams.get('sub') ? [
      { name: 'Scene 1.mp4', sub: '', path: 'scene1.mp4', ext: 'mp4', bytes: 812345678 }] : [
      { name: 'Scenes', sub: 'Scenes', dir: true },
      { name: 'metadata.md', path: 'metadata.md', ext: 'md', bytes: 4096 },
      { name: 'cover-front.jpg', path: 'cover.jpg', ext: 'jpg', bytes: 220000 }] }),
  '/log': () => ({ entries: [
    { level: 'info', message: 'Scanned RIVER_ROAD_1 — 6 titles' },
    { level: 'warning', message: 'HandBrake read the ISO as one title' },
    { level: 'error', message: 'makemkvcon exited 1' }] }),
  '/chapters': () => ({ scanned: true, title: 1, thumbsReady: true,
    titles: [{ index: 1, duration: 7200, chapters: 22 }],
    chapters: [...Array(14)].map((_, i) => ({
      index: i + 1, duration: 300, start: i % 5 === 0, ignored: i > 11,
      hasThumb: true, name: 'Sc_' + String(Math.floor(i / 5) + 1).padStart(2, '0') })),
    groups: [1, 2, 3].map(n => ({ label: 'Scene ' + n, from: n * 5 - 4, to: n * 5,
                                  duration: 1400, performer: cast[n] })) }),
  '/scene-details': (u) => {
    const path = u.searchParams.get('path') || 'River Road 1 (2001) - Rin Adler - Scene 1, 480p.mp4';
    return {
      name: path.replace(/\.mp4$/i, ''),
      bytes: 812345678,
      project: 'River Road 1',
      projectKey: 'Demo 1',
      favourite: false,
      kind: 'scene',
      breakdown: { number: 1, performer: 'Rin Adler', detail: 'Rin Adler, Mark Hollis' },
      hasMP4: true,
      hasMaster: true,
      mp4Path: path,
      masterPath: path.replace(/\.mp4$/i, '.mkv')
    };
  },
  '/performers': () => ({
    performers: [
      { name: 'Rin Adler', films: 12, hasHeadshot: true, iafdLink: 'https://iafd.com/cgi-bin/person.cgi?name=Ali+Rae' },
      { name: 'Sara Kowalski', films: 8, hasHeadshot: true },
      { name: 'Marina Kessler', films: 5, hasHeadshot: false },
      { name: 'Jenna Hayle', films: 3 },
      { name: 'Lisa Marchetti', films: 15, hasHeadshot: true, iafdLink: 'https://iafd.com/cgi-bin/person.cgi?name=Lisa+Marchetti' }
    ]
  }),
  '/favorites': (u) => {
    const page = +(u.searchParams.get('page') || 0);
    const allItems = [
      ...Array(70).keys()
    ].map(i => ({
      name: 'River Road ' + Math.floor(i / 7 + 1) + ' (200' + (Math.floor(i / 7 + 1) % 10) + ') - ' + cast[i % cast.length] + ' - Scene ' + (i % 3 + 1) + ', 480p',
      path: 'scene' + i + '.mp4',
      project: 'River Road ' + Math.floor(i / 7 + 1),
      projectKey: 'Demo ' + Math.floor(i / 7 + 1),
      // Every item is here for ONE of the two reasons — hearted, or credited
      // to a favourite. An item with neither cannot come out of /favorites,
      // and a fixture that produces one teaches the page's reader wrong.
      starred: i % 5 === 0,
      via: i % 5 === 0 ? null : cast[i % cast.length],
      stream: i % 4 === 0
    }));
    const pageSize = 30;
    return {
      items: allItems.slice(page * pageSize, (page + 1) * pageSize),
      page: page,
      pageCount: Math.ceil(allItems.length / pageSize),
      total: allItems.length
    };
  },
};

http.createServer((req, res) => {
  const u = new URL(req.url, 'http://x');
  const send = (body, type) => {
    res.writeHead(200, { 'Content-Type': type, 'Cache-Control': 'no-store' });
    res.end(body);
  };
  if (u.pathname === '/' || u.pathname === '/index.html') return send(readPage(), 'text/html');
  if (FIXTURES[u.pathname]) return send(JSON.stringify(FIXTURES[u.pathname](u)), 'application/json');
  if (u.pathname === '/headshot') {
    return send(svg((u.searchParams.get('name') || '?')[0], 120, 120, (hue += 47) % 360),
                'image/svg+xml');
  }
  // Covers are one shape; PICTURES are not, and the Images flow exists because
  // of that. A harness that hands every <img> the same 400x556 rectangle can
  // only ever show a tidy row, which is precisely the layout that was wrong.
  // So the fixture path picks the shape — the 1024x6214 contact sheet is a real
  // measurement from this library, not a dramatic number.
  if (u.pathname === '/cover') {
    const p = u.searchParams.get('path') || '';
    if (p.includes('sheet')) return send(svg('sheet', 1024, 6214, 275), 'image/svg+xml');
    if (p.includes('pano')) return send(svg('panorama', 2400, 700, 95), 'image/svg+xml');
    if (p.includes('still')) return send(svg('still', 720, 480, 40), 'image/svg+xml');
    return send(svg('cover', 400, 556, 210), 'image/svg+xml');
  }
  if (u.pathname === '/scene-thumb') return send(svg('scene', 480, 270, 30), 'image/svg+xml');
  if (u.pathname === '/thumb') return send(svg('ch', 320, 240, 140), 'image/svg+xml');
  // Every mutation succeeds, loudly enough to see the toast.
  if (req.method === 'POST') return send(JSON.stringify({ ok: true, results: [] }), 'application/json');
  res.writeHead(404); res.end('no fixture for ' + u.pathname);
}).listen(PORT, () => {
  console.log('preview: http://127.0.0.1:' + PORT + '/?token=preview');
});
