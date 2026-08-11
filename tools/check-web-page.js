#!/usr/bin/env node
//
// Check the remote viewer's page without a browser.
//
//   node tools/check-web-page.js [path/to/library.json]
//
// The page is ~34 KB of JavaScript living inside a Swift string literal in
// LibraryServer.swift. There is no build step, no bundler and no type checker
// between writing it and a phone loading it, and it has already been killed
// outright once by a single word — `blur` resolving to window.blur(), which
// threw and silently took the rest of the script with it. Nothing about that
// failure is visible from Swift: the app builds, the server serves, and the
// page is simply blank.
//
// So this is the missing compiler. It extracts the script, parses it, checks
// that every element it looks up is one something actually produces, and then
// RENDERS every project through a DOM stub — because "parses" and "draws the
// thing" are different claims, and only the second one is the feature.
//
// Pass a real /library payload to render against the whole library:
//   curl -s "http://<mac>:8971/library?token=<token>" > /tmp/lib.json
// Without one it uses the fixtures below, which are the shapes that break:
// everything present, and nothing present.

const fs = require('fs');
const path = require('path');
const vm = require('vm');

// ---- The server's contract, as two lists ----
// Lexical but cheap: the page once shipped two buttons (scrape-all, rip-all)
// whose steps the server deliberately 501s, and two fetches (/stream,
// /backlog-dismiss) to routes that didn't exist. Every step the page posts and
// every route it fetches must be named here.
// Keep STEPS in step with server.ts's runnable map.
const STEPS = ['scan', 'encode', 'encode-all', 'rip-title', 'thumbs', 'tidy',
               'scenes', 'rename', 'rename-folder', 'full'];
// Keep ROUTES in step with server.ts's router.
const ROUTES = ['/library', '/cover', '/headshot', '/scene-thumb', '/images',
  '/titles', '/chapters', '/thumb', '/plan', '/files', '/log', '/queue',
  '/notices', '/performers', '/favorites', '/scene-details', '/video',
  '/stream', '/step', '/title-kind', '/boundary', '/auto-scenes',
  '/rip-scenes', '/job-cancel', '/backlog-dismiss', '/queue-clear',
  '/metadata-search', '/metadata-import', '/scene-favorite'];

// The canonical page is the core's web/index.html now (extracted from
// LibraryServer.swift — CLAUDE.md: "edit THIS copy"). Check the copy that ships.
const SWIFT = path.join(__dirname, '..', 'packages', 'core', 'web', 'index.html');
let failures = 0;
const check = (ok, label) => {
  console.log((ok ? '  ok   ' : '  MISS ') + label);
  if (!ok) failures++;
};

const src = fs.readFileSync(SWIFT, 'utf8');
const js = (src.match(/<script>([\s\S]*?)<\/script>/) || [])[1];
if (!js) { console.error('No <script> block found in ' + SWIFT); process.exit(2); }
console.log(`page: ${js.length} chars of JS from ${path.basename(SWIFT)}\n`);

// ---- 1. It parses ----
try { new vm.Script(js); check(true, 'JavaScript parses'); }
catch (e) { check(false, 'JavaScript parses — ' + e.message); process.exit(1); }

// ---- 2. Every el('x') names something that exists ----
// Ids come from the static HTML *and* from markup the script builds itself,
// so both halves of the file count as producers.
const produced = new Set([...src.matchAll(/id="([\w-]+)"/g)].map(m => m[1]));
const looked = new Set([
  ...js.matchAll(/el\('([\w-]+)'\)/g),
  ...js.matchAll(/getElementById\('([\w-]+)'\)/g),
].map(m => m[1]));
const orphans = [...looked].filter(id => !produced.has(id));
check(orphans.length === 0, 'every el() id is produced somewhere' +
      (orphans.length ? ' — missing: ' + orphans.join(', ') : ''));

// ---- 3. Every var(--x) is defined ----
const defined = new Set([...src.matchAll(/(--[\w-]+)\s*:/g)].map(m => m[1]));
const usedVars = new Set([...src.matchAll(/var\((--[\w-]+)\)/g)].map(m => m[1]));
const undef = [...usedVars].filter(v => !defined.has(v));
check(undef.length === 0, 'every CSS custom property is defined' +
      (undef.length ? ' — missing: ' + undef.join(', ') : ''));

// ---- 3b. Every id produced is read by something ----
// The inverse of check 2: an id nothing reads is wiring that fell off the
// other end — id="imghead" sat in the markup for months with no reader.
// Readers are el()/getElementById, '#id' strings (CSS selectors and
// closest('#x')); hex colours also match '#\w+' but no id is named like one.
const readIds = new Set([
  ...src.matchAll(/el\('([\w-]+)'\)/g),
  ...src.matchAll(/getElementById\('([\w-]+)'\)/g),
  ...src.matchAll(/#([A-Za-z][\w-]*)/g),
].map(m => m[1]));
const unread = [...produced].filter(id => !readIds.has(id));
check(unread.length === 0, 'every produced id has a reader' +
      (unread.length ? ' — orphans: ' + unread.join(', ') : ''));

// ---- 3c. Every step the page posts is one the server runs ----
// data-step attributes plus steps named inline in post() bodies.
const steps = new Set([
  ...src.matchAll(/data-step="([\w-]+)"/g),
  ...js.matchAll(/step:\s*'([\w-]+)'/g),
].map(m => m[1]));
const badSteps = [...steps].filter(s => !STEPS.includes(s));
check(badSteps.length === 0, 'every posted step is in the server registry' +
      (badSteps.length ? ' — unknown: ' + badSteps.join(', ') : ''));

// ---- 3d. Every route the page fetches is one the server serves ----
const fetched = new Set([...js.matchAll(/'(\/[a-z][a-z-]*)'/g)].map(m => m[1]));
const badRoutes = [...fetched].filter(r => !ROUTES.includes(r));
check(badRoutes.length === 0, 'every fetched route is in the server router' +
      (badRoutes.length ? ' — unknown: ' + badRoutes.join(', ') : ''));

// ---- 3e. Every CSS class selector is produced somewhere ----
// .scene and .play survived a rewrite of the section that used them; the rule
// stayed and styled nothing. Producers: class="…" segments (including ones a
// concatenation truncates), className assignments, classList calls, and the
// `cond ? ' x' : ''` append idiom. A few classes arrive from DATA (job levels,
// title kinds, pill tones) and are whitelisted by name.
const style = (src.match(/<style>([\s\S]*?)<\/style>/) || ['', ''])[1]
  .replace(/\/\*[\s\S]*?\*\//g, '');
const cssClasses = new Set([...style.matchAll(/\.([a-zA-Z][\w-]*)/g)].map(m => m[1]));
const producedCls = new Set(['warning', 'error',      // logline + e.level
                             'feature', 'junk',       // kindsel + t.kind
                             'green', 'orange']);     // pill(…, tone)
for (const m of src.matchAll(/class="([\w -]*)/g))
  m[1].split(/\s+/).forEach(t => t && producedCls.add(t));
for (const m of src.matchAll(/className\s*=\s*'([\w -]*)/g))
  m[1].split(/\s+/).forEach(t => t && producedCls.add(t));
for (const m of src.matchAll(/classList\.(?:add|remove|toggle)\(\s*'([\w-]+)'/g))
  producedCls.add(m[1]);
for (const m of src.matchAll(/\?\s*' ?([\w-]+)'/g)) producedCls.add(m[1]);
const deadCls = [...cssClasses].filter(c => !producedCls.has(c));
check(deadCls.length === 0, 'every CSS class selector is produced' +
      (deadCls.length ? ' — dead: ' + deadCls.map(c => '.' + c).join(', ') : ''));

// ---- 4. It renders ----
function mkEl(id) {
  return {
    id, _html: '', style: {}, dataset: {}, checked: false, value: '', hidden: false,
    textContent: '', scrollTop: 0,
    classList: { add() {}, remove() {}, toggle() {}, contains() { return false; } },
    get innerHTML() { return this._html; },
    set innerHTML(v) { this._html = String(v); },
    querySelectorAll() { return []; },
    // An element, not null. The page reaches into markup it has just written
    // — `sdb.querySelector('.sdplayer').innerHTML = …` — and a stub that
    // always answers null makes that path untestable by throwing in the
    // harness on code the browser runs perfectly well.
    querySelector() { return mkEl('q'); },
    addEventListener() {}, removeAttribute() {},
    // Accumulate, don't discard. The sidebar builds its rows into a fragment
    // and calls replaceChildren — with these as no-ops the list renders as
    // the empty string, and any assertion about a row passes or fails for
    // reasons that have nothing to do with the page.
    appendChild(child) { this._html += (child && child._html) || ''; },
    replaceChildren(frag) { this._html = (frag && frag._html) || ''; },
    showModal() {}, close() {}, remove() {}, focus() {},
    play() { return Promise.resolve(); }, pause() {}, load() {},
    getBoundingClientRect() { return { width: 400, height: 300, left: 0, top: 0 }; },
  };
}

const FULL = {
  key: 'Demo', title: 'Demo', folder: 'Demo', year: 2003, studio: 'S',
  cast: ['A Performer', 'B Performer'], preferred: ['A Performer'],
  alsoStarring: ['A Man', 'B Man'],
  performers: ['A Performer'], collection: '',
  sourceBadge: 'ISO', sourceTerm: 'iso', fpsClass: '60fps', fieldCadence: 'interlaced',
  fieldCadenceDetail: 'idet: TFF 502', scanClass: 'interlaced',
  exported: true, awaitingExport: false, masters: 2, organized: true,
  discSummary: '4 titles', mainTitleVideo: '29.970 fps, interlaced',
  breakdown: [{ number: 1, performer: 'A Performer', detail: 'Scene one' }],
  cover: 'Demo/cover-front.jpg', artwork: ['Demo/cover-front.jpg'],
  added: 1700000000, modified: 1700000000,
  // Two scenes, favourite for the two DIFFERENT reasons. The second is the
  // one that matters: nobody clicked its heart, it is a favourite because a
  // starred performer is in it, and it showed no star at all until the server
  // started saying so.
  scenes: [
    { name: 'Demo - Scene 1, 480p', path: 'Demo/Scenes/a.mp4', bytes: 12345678,
      favourite: true, favouriteVia: '' },
    { name: 'Demo - A Performer - Scene 2, 480p', path: 'Demo/Scenes/b.mp4', bytes: 12345678,
      favourite: false, favouriteVia: 'A Performer' },
  ],
  noBreakdown: false,
};
// The other shape that breaks things: a folder nobody has touched.
const BARE = {
  key: 'Bare', title: 'Bare', folder: 'Bare', scenes: [], cast: [], breakdown: [],
  artwork: [], preferred: [], performers: [], noBreakdown: true, masters: 0,
};

const real = process.argv[2] && fs.existsSync(process.argv[2])
  ? JSON.parse(fs.readFileSync(process.argv[2], 'utf8')).projects
  : null;

const store = {};
const sandbox = {
  console, REAL: real || [], FULL, BARE, report: { failures: 0 },
  document: {
    body: { classList: { add() {}, remove() {}, toggle() {}, contains() { return false; } } },
    getElementById(id) { return store[id] || (store[id] = mkEl(id)); },
    createElement() { return mkEl('new'); }, createDocumentFragment() { return mkEl('frag'); },
    querySelectorAll() { return []; }, querySelector() { return null; }, addEventListener() {},
  },
  window: { addEventListener() {}, blur() {}, matchMedia() { return { matches: false }; } },
  localStorage: { getItem() { return null; }, setItem() {} },
  location: { search: '?token=t', hash: '', pathname: '/' },
  history: { pushState() {}, back() {}, length: 1 },
  fetch: async () => ({ ok: true, status: 200, json: async () => ({ projects: [] }), text: async () => '' }),
  setTimeout: () => 0, setInterval: () => 0, clearTimeout: () => {}, clearInterval: () => {},
  requestAnimationFrame: () => 0,
  URLSearchParams, JSON, Math, Date, Set, Map, Object, Array, String, Number, Promise,
  encodeURIComponent, decodeURIComponent, isNaN, parseInt, parseFloat,
};

// The driver runs INSIDE the page's own scope. `let`/`const` at the top of a
// script are not globals, so assigning `current` from outside would create a
// different binding and renderDetail would quietly early-return on its own
// null — a harness that reports success while rendering nothing at all.
const driver = `
projects = REAL.length ? REAL : [FULL, BARE];
let produced = 0;
for (const p of projects) {
  try {
    current = p;
    renderDetail();
    if (el('detail').innerHTML.length > 200) produced++;
  } catch (e) {
    report.failures++;
    if (report.failures <= 3) console.log('  THREW on ' + p.title + ' → ' + e.message);
  }
}
report.rendered = produced;
report.total = projects.length;

current = FULL; renderDetail();
report.full = el('detail').innerHTML;
current = BARE; renderDetail();
report.bare = el('detail').innerHTML;

// The scene sheet, run rather than grepped for. Three shapes, because they
// take different branches: both copies, one copy, and none.
const SHEET = { name: 'Demo - Scene 2, 480p', bytes: 12345678, project: 'Demo',
  projectKey: 'Demo', favourite: true, kind: 'scene',
  breakdown: { number: 2, performer: 'A Performer', detail: 'A Performer, A Man' },
  hasMP4: true, hasMaster: true,
  mp4Path: 'Demo/Scenes/a.mp4', masterPath: 'Demo/Scenes/a.mkv' };
renderSceneDetails(SHEET, 'Demo/Scenes/a.mp4');
report.sheetBoth = el('sdbody').innerHTML;
renderSceneDetails({ ...SHEET, favourite: false, hasMaster: false, masterPath: undefined },
                   'Demo/Scenes/a.mp4');
report.sheetMP4 = el('sdbody').innerHTML;
try {
  renderSceneDetails({ ...SHEET, hasMP4: false, hasMaster: false,
                       mp4Path: undefined, masterPath: undefined }, 'Demo/Scenes/a.mov');
  report.sheetNone = el('sdbody').innerHTML;
} catch (e) { report.sheetNone = 'THREW'; }

// Images. Two folders, one with a subfolder to drill into and a non-picture
// sibling, plus a filename with an apostrophe in it — the character that
// breaks out of an attribute esc() doesn't cover.
const IMGF = [
  { name: 'Screens', sub: 'Screens', entries: [
    { name: 'Contact', dir: true, sub: 'Screens/Contact', path: 'Demo/Screens/Contact' },
    { name: "Rollin N' Thunder.jpg", dir: false, sub: "Screens/Rollin N' Thunder.jpg",
      path: "Demo/Screens/Rollin N' Thunder.jpg" },
    { name: 'b.png', dir: false, sub: 'Screens/b.png', path: 'Demo/Screens/b.png' },
  ] },
  { name: 'Pics', sub: 'Pics', entries: [] },
];
report.images = renderImages(IMGF, '');
report.imagesDrilled = renderImages([IMGF[0]], 'Screens/Contact');
report.imagesNone = renderImages([], '');

// The title Kind picker. Rendered, not grepped: this one WRITES, so a picker
// that draws but sets nothing is worse than one that doesn't draw.
const KINDS = [{ value: 'feature', label: 'Main Title' },
               { value: 'scene', label: 'Bonus Scene' },
               { value: 'junk', label: 'Ignore' }];
report.kindFeature = kindPicker({ index: 1, kind: 'feature', kindLabel: 'Main Title' }, KINDS);
report.kindJunk = kindPicker({ index: 6, kind: 'junk', kindLabel: 'Ignore' }, KINDS);
// An older Mac answering a newer page: no list in the payload.
report.kindNoList = kindPicker({ index: 2, kind: 'scene', kindLabel: 'Bonus Scene' }, undefined);

// Performers mode. Three rows: with a face and an IAFD page, with a face and
// none, and with neither — the branches that differ.
performers = [
  { name: 'Rin Adler', films: 3, hasHeadshot: true, iafdLink: 'https://iafd.example/ali' },
  { name: 'Rina Delacroix', films: 1, hasHeadshot: true },
  { name: 'Nobody Pictured', films: 2 },
];
renderPerformers();
report.performers = el('list').innerHTML;

// Favourite Scenes. One hearted, one favourite only because a favourite
// performer is credited — the derived case, which is the interesting one.
favoritesData = { page: 0, pageCount: 1, total: 2, items: [
  { name: 'Demo - Scene 1, 480p', path: 'Demo/Scenes/a.mp4', project: 'Demo',
    projectKey: 'Demo', starred: true, stream: false },
  { name: 'Demo - Scene 2, 480p', path: 'Demo/Scenes/b.mkv', project: 'Demo',
    projectKey: 'Demo', starred: false, via: 'A Performer', stream: true },
] };
renderFavorites();
report.favourites = el('favbody').innerHTML;
favoritesData = { page: 0, pageCount: 0, total: 0, items: [] };
renderFavorites();
report.favouritesEmpty = el('favbody').innerHTML;

// The activity toast, in its three shapes: running work with progress, idle,
// where it must vanish and hand the corner back to the Queue pill, and a
// cancelled job. /queue is jobs-only now — no steps, no gathered.
queueState = { jobs: [
  { id: 1, name: 'Rip River Road 2', message: 'Title 1 of 3', running: true, progress: 0.42 },
  { id: 2, name: 'Encode Other Film', message: '', running: true, progress: 0.1 },
] };
renderActivity();
report.activity = el('abar').hidden ? '' : el('abar').innerHTML;
report.activityQbtnHidden = el('qbtn').hidden;
queueState = { jobs: [] };
renderActivity();
report.activityIdle = !el('abar').hidden;
report.activityQbtnBack = el('qbtn').hidden;
// A cancelled job lingers in the queue sheet until cleared — the toast must
// not stay up calling finished work "waiting".
queueState = { jobs: [{ id: 1, name: 'Rip X', running: false, failed: true,
                        message: 'cancelled', progress: 0 }] };
renderActivity();
report.activityCancelled = !el('abar').hidden;
`;
try {
  vm.createContext(sandbox);
  new vm.Script(js + driver).runInContext(sandbox);
} catch (e) {
  check(false, 'page evaluates — ' + e.message);
  process.exit(1);
}
const r = sandbox.report;
failures += r.failures;
check(r.failures === 0, `renderDetail threw on none of ${r.total} project(s)`);
check(r.rendered === r.total, `every project produced output (${r.rendered}/${r.total})`);

// ---- 5. It renders the RIGHT things ----
// "Didn't throw" and "drew the section" are different claims.
const want = {
  'Starring box': 'boxhead">Starring<',
  'cast face button': 'class="face"',
  'Scene Plan box': 'id="planbox"',
  'Files box': 'id="doFiles"',
  'Scene Ripper button': 'data-act="ripper"',
  'sticky header': 'id="mhead"',
  'header action menu': 'id="mmenu"',
  'header eye toggle': 'id="mEye"',
  'Rename from IAFD button': 'data-step="rename"',
  'Rename Folder button': 'data-act="rename"',
  'scene card': 'class="scard"',
  'scene thumbnail request': '/scene-thumb?',
  'favourite star': 'class="sfav"',
  // Icons are the Mac's SF-symbol equivalents drawn as inline SVG — an emoji
  // here means a site regressed to the device's emoji font.
  'header collection symbol': 'ic-disc',
  'favourite drawn as heart.fill': 'ic-heart',
  'Source box': 'id="srcbody"',
  'scene card carries its path': 'data-path=',
};
for (const [label, needle] of Object.entries(want)) check(r.full.includes(needle), label);

// The scene sheet, RENDERED. `src.includes('renderSceneDetails')` proves only
// that somebody typed the name — it passes just as happily when the body
// throws. So run it, against the shapes that differ.
check(r.sheetBoth.includes('<video') && /MP4/.test(r.sheetBoth) && /Master/.test(r.sheetBoth),
      'scene sheet: both copies get a source switch');
check(/<video[^>]* muted/.test(r.sheetBoth), 'scene sheet: the player starts muted');
check(!/class="sdsource"/.test(r.sheetMP4),
      'scene sheet: one copy draws no switch to nothing');
check(r.sheetBoth.includes('Scene 2') && r.sheetBoth.includes('A Performer'),
      'scene sheet: shows the breakdown');
check(/class="sdheart on"/.test(r.sheetBoth) && !/class="sdheart on"/.test(r.sheetMP4),
      'scene sheet: the heart reflects the record');
// A .mov scene is neither an MP4 nor an MKV, so both copies are absent. This
// used to throw on undefined.endsWith and take the rest of the sheet with it.
check(r.sheetNone !== 'THREW', 'scene sheet: survives a scene with no playable copy');

// The order is the point of mirroring rather than inventing: a thing you
// looked at on the Mac must be in the same place here. Scenes lead, Source is
// reference material near the bottom, Files last — ProjectDetailView's
// `contentColumn`, in its order.
const order = ['boxhead">Scenes<', 'id="planbox"', 'id="srcbody"', 'id="doFiles"'];
const at = order.map(n => r.full.indexOf(n));
check(at.every((v, i) => v >= 0 && (i === 0 || v > at[i - 1])),
      'box order: Scenes → Plan → Source → Files');

// Starring belongs to the HEADER GRID, not to the run of boxes below it — the
// whole point of moving it. Position, not presence: it was present before too.
// (Which side of the title it lands on is grid-template-areas' job, and
// differs by width; the DOM only has to put it in the header.)
check(r.full.indexOf('class="castcol"') < r.full.indexOf('class="dmeta"')
      && r.full.indexOf('boxhead">Starring<') < r.full.indexOf('boxhead">Scenes<'),
      'Starring is in the header grid, not in the box run');

// The men are there, after the women, and folded.
check(/<details class="more"><summary>Also Starring \(2\)/.test(r.full),
      'Also Starring folds the male cast');

// Unbalanced tags. The page is built by string concatenation, so a dropped
// '</div>' is a one-character edit that swallows the rest of the layout into
// the header — and it is invisible from Swift, from the browser console, and
// from the DOM stub above (which only stores the string). It has happened.
for (const name of ['full', 'bare']) {
  const html = r[name];
  for (const tag of ['div', 'details', 'button']) {
    const open = (html.match(new RegExp('<' + tag + '\\b', 'g')) || []).length;
    const close = (html.match(new RegExp('</' + tag + '>', 'g')) || []).length;
    check(open === close, `${name}: <${tag}> balances (${open} open, ${close} close)`);
  }
}

// An untouched folder must still draw, and must not invent sections for data
// it hasn't got.
check(r.bare.includes('No scene breakdown'), 'empty project: shows the breakdown banner');
check(!r.bare.includes('boxhead">Starring<'), 'empty project: no Starring box invented');
check(r.bare.includes('Nothing ripped yet'), 'empty project: says nothing is ripped');

// Performers and Favourite Scenes, RENDERED. `js.includes('films')` passes on
// the word appearing anywhere in 46 KB and proves nothing about the row.
check(/performer-face/.test(r.performers) && r.performers.includes('Rin Adler'),
      'performers: a face and a name per row');
check(r.performers.includes('3 films') && r.performers.includes('1 film'),
      'performers: film count agrees in number with itself');
// A performer with no headshot is the common case, not an edge one.
check((r.performers.match(/performer-face/g) || []).length === 3
      && r.performers.includes('ic-person'),
      'performers: someone with no face still gets a row');
check((r.performers.match(/performer-iafd/g) || []).length === 1,
      'performers: the IAFD link appears only where there is one');

// A scene is a favourite two ways and the shelf draws both the same — that is
// the Mac's rule. Counting is the test: `includes('sfav')` passed the whole
// time the derived one was missing, because the hearted one was right there.
check((r.full.match(/class="sfav"/g) || []).length === 2,
      'scene cards: a star for the hearted scene AND the credited one');
check(/title="Stars A Performer"/.test(r.full),
      'scene cards: the derived star says whose credit put it there');

// Images: a FLOW of same-height thumbnails, not a grid of equal cells. The
// Mac rejected the grid because a 1024x6214 contact sheet in a fixed cell gets
// cropped to a letterbox, so the check is that the layout class is the flow one
// — swap in a grid and this fails.
check(/class="imgflow"/.test(r.images) && !/imggrid|grid-template/.test(r.images),
      'images: laid out as a flow, never as fixed cells');
check((r.images.match(/class="imgpic/g) || []).length === 2
      && /class="imgfolder"/.test(r.images),
      'images: a tile per picture, and a drill-in tile per subfolder');
// Indices, not paths, in the attributes — and the fixture's apostrophe is the
// reason. A single-quoted attribute anywhere in here is the bug: the name
// escapes it, and everything after is markup nobody wrote.
check(/data-f="0" data-i="0"/.test(r.images) && !/data-pics/.test(r.images),
      'images: tiles carry indices, not a JSON array of paths');
check(!/=\s*'/.test(r.images),
      'images: no single-quoted attribute for an apostrophe to break out of');
check(/class="imgback"/.test(r.imagesDrilled) && !/class="imgback"/.test(r.images),
      'images: Back appears only once you are inside a subfolder');
// A folder with nothing in it says so rather than drawing an empty flow, and a
// project with no picture folders draws nothing at all — the box stays hidden.
check(r.images.includes('Empty'), 'images: an empty folder says so');
check(r.imagesNone === null, 'images: no picture folders draws no box');

// The Kind picker WRITES, so what it renders has to be usable: exactly one
// option selected, and the title it acts on carried on the element.
check(/<select[^>]+class="kindsel [^"]*"/.test(r.kindFeature)
      && /data-title="1"/.test(r.kindFeature),
      'kind picker: a select that knows which title it sets');
check((r.kindFeature.match(/ selected>/g) || []).length === 1
      && /value="feature" selected>/.test(r.kindFeature),
      'kind picker: the title\'s own kind is the selected one, and only it');
check(/value="junk" selected>/.test(r.kindJunk)
      && (r.kindJunk.match(/<option/g) || []).length === 3,
      'kind picker: every kind the Mac offers is offered here');
// The trap: an empty <select> looks like a working control and sets nothing.
check(!/<select/.test(r.kindNoList) && /class="pill plain"/.test(r.kindNoList)
      && r.kindNoList.includes('Bonus Scene'),
      'kind picker: no list from the Mac draws a label, never an empty menu');

// The activity toast, RENDERED in its three shapes.
check(r.activity.includes('Rip River Road 2') && r.activity.includes('42%')
      && r.activity.includes('width:42%') && r.activity.includes('Title 1 of 3'),
      'activity toast: names the running rip, its stage, and its progress');
check(r.activity.includes('+1 more'),
      'activity toast: counts the work behind the lead job');
check(r.activityQbtnHidden === true,
      'activity toast: replaces the Queue pill while work runs');
check(r.activityIdle === false && r.activityQbtnBack === false,
      'activity toast: idle hides it and hands back the Queue pill');
check(r.activityCancelled === false,
      'activity toast: a cancelled job is over, not "waiting"');

check(r.favourites.includes('class="sfav"'), 'favourites: a hearted scene shows its star');
check(r.favourites.includes('via A Performer') &&
      (r.favourites.match(/class="sfav"/g) || []).length === 1,
      'favourites: a credited scene says whose credit, and gets no star');
check((r.favourites.match(/class="scard"/g) || []).length === 2,
      'favourites: one card per item');
check(r.favouritesEmpty.includes('Heart a scene'),
      'favourites: empty says how to fill it');

console.log(failures ? `\nFAILURES: ${failures}` : '\nall checks passed');
process.exit(failures ? 1 : 0);
