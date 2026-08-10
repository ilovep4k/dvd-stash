// The route fixtures, ported from tools/preview-web-page.js — one place both
// the contract tests and any preview harness draw from. Names are the
// repo's scrubbed placeholders; shapes mirror what the Mac app's
// LibraryServer serves, which is the contract every backend must keep.

export const cast = [
  'Rin Adler', 'Rina Delacroix', 'Marina Kessler', 'Jenna Hayle',
  'Sara Kowalski', 'Kelly Devlin', 'Nadia Frost', 'Lisa Marchetti', 'Mia Rider',
];

export function project(i: number, over: Record<string, unknown> = {}) {
  return {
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
    breakdown: [
      { number: 1, performer: 'Rin Adler', detail: 'Rin Adler, Mark Hollis' },
      { number: 2, performer: 'Sara Kowalski', detail: 'Sara Kowalski, Erik Everly' },
    ],
    cover: 'cover.jpg', artwork: ['cover.jpg', 'back.jpg'],
    added: 1700000000, modified: 1730000000,
    scenes: [1, 2, 3].map(n => ({
      name: `River Road ${i} (200${i}) - Rin Adler - Scene ${n}, 480p`,
      path: `scene${n}.mp4`, bytes: 812345678, stream: false, favourite: n === 1,
      // The other way a scene is a favourite: credited, never hearted.
      favouriteVia: n === 2 ? 'Rin Adler' : '',
    })),
    metadataIssue: i === 1 ? 'Nothing found for this title' : '',
    noBreakdown: false,
    ...over,
  };
}

export const library = {
  projects: [...Array(9)].map((_, i) => project(i + 1)).concat([
    project(10, {
      title: 'Bare Folder', key: 'Bare', scenes: [], cast: [],
      castPics: [], preferred: [], alsoStarring: [], breakdown: [],
      artwork: [], cover: '', masters: 0, organized: false,
      noBreakdown: true, metadataIssue: '',
    }),
  ]),
};

export const titles = {
  project: 'River Road 1',
  scanning: false,
  error: '',
  // The eleven kinds travel in the payload, so adding one to the enum adds
  // it to every client; a payload without them draws the label instead.
  kinds: [
    { value: 'feature', label: 'Main Title' }, { value: 'scene', label: 'Bonus Scene' },
    { value: 'bts', label: 'BTS' }, { value: 'interview', label: 'Interview' },
    { value: 'trailer', label: 'Trailer' }, { value: 'intro', label: 'Intro' },
    { value: 'outro', label: 'Outro' }, { value: 'credits', label: 'Credits' },
    { value: 'slideshow', label: 'Slide Show' }, { value: 'menu', label: 'Menu' },
    { value: 'junk', label: 'Ignore' },
  ],
  discs: [{
    name: 'RIVER_ROAD_1', badge: 'ISO', scanned: true, main: 1, active: true,
    titles: [
      { index: 1, duration: 7200, chapters: 22, kind: 'feature', kindLabel: 'Main Title',
        role: 'feature', roleReason: 'longest title', chapterNames: ['Sc_01', 'Sc_02', 'Sc_03'] },
      { index: 3, duration: 640, chapters: 2, kind: 'interview', kindLabel: 'Interview',
        role: 'extra', roleReason: 'not the longest title', chapterNames: [] },
      { index: 2, duration: 61, chapters: 1, kind: 'junk', kindLabel: 'Ignore',
        role: 'junk', roleReason: 'under the floor', chapterNames: [] },
    ],
  }],
};

export const images = {
  folders: [
    { name: 'Screens', sub: 'Screens', entries: [
      { name: 'Contact', dir: true, sub: 'Screens/Contact', path: 'River Road 1/Screens/Contact' },
      { name: 'contact-sheet.jpg', dir: false, sub: 'Screens', path: 'River Road 1/Screens/contact-sheet.jpg' },
      { name: 'panorama.jpg', dir: false, sub: 'Screens', path: 'River Road 1/Screens/panorama.jpg' },
      ...[1, 2, 3, 4, 5, 6].map(n => ({
        name: `still-0${n}.jpg`, dir: false, sub: 'Screens',
        path: `River Road 1/Screens/still-0${n}.jpg`,
      })),
    ] },
    { name: 'Pics', sub: 'Pics', entries: [
      { name: "Rollin N' Thunder.jpg", dir: false, sub: 'Pics',
        path: "River Road 1/Pics/Rollin N' Thunder.jpg" },
    ] },
  ],
};

export const plan = {
  title: 1, ignored: [21, 22],
  scenes: [1, 2, 3].map(n => ({
    label: 'Scene ' + n, from: n * 5, to: n * 5 + 4, duration: 1400,
    performer: cast[n], poster: n * 5, hasThumb: true,
  })),
};

export const files = {
  entries: [
    { name: 'Scenes', sub: 'Scenes', dir: true },
    { name: 'metadata.md', path: 'metadata.md', ext: 'md', bytes: 4096 },
    { name: 'cover-front.jpg', path: 'cover.jpg', ext: 'jpg', bytes: 220000 },
  ],
};

export const chapters = {
  scanned: true, title: 1, thumbsReady: true,
  titles: [{ index: 1, duration: 7200, chapters: 22 }],
  chapters: [...Array(14)].map((_, i) => ({
    index: i + 1, duration: 300, start: i % 5 === 0, ignored: i > 11,
    hasThumb: true, name: 'Sc_' + String(Math.floor(i / 5) + 1).padStart(2, '0'),
  })),
  groups: [1, 2, 3].map(n => ({
    label: 'Scene ' + n, from: n * 5 - 4, to: n * 5,
    duration: 1400, performer: cast[n],
  })),
};

export const sceneDetails = {
  name: 'River Road 1 (2001) - Rin Adler - Scene 1, 480p',
  bytes: 812345678,
  project: 'River Road 1',
  projectKey: 'Demo 1',
  favourite: false,
  kind: 'scene',
  breakdown: { number: 1, performer: 'Rin Adler', detail: 'Rin Adler, Mark Hollis' },
  hasMP4: true,
  hasMaster: true,
  mp4Path: 'River Road 1 (2001) - Rin Adler - Scene 1, 480p.mp4',
  masterPath: 'River Road 1 (2001) - Rin Adler - Scene 1, 480p.mkv',
};

export const performers = {
  performers: [
    { name: 'Rin Adler', films: 12, hasHeadshot: true },
    { name: 'Sara Kowalski', films: 8, hasHeadshot: true },
    { name: 'Marina Kessler', films: 5, hasHeadshot: false },
    { name: 'Jenna Hayle', films: 3 },
    { name: 'Lisa Marchetti', films: 15, hasHeadshot: true },
  ],
};

export const favorites = {
  items: [...Array(30).keys()].map(i => ({
    name: `River Road ${Math.floor(i / 7 + 1)} (200${Math.floor(i / 7 + 1) % 10}) - `
      + `${cast[i % cast.length]} - Scene ${(i % 3) + 1}, 480p`,
    path: `scene${i}.mp4`,
    project: 'River Road ' + Math.floor(i / 7 + 1),
    projectKey: 'Demo ' + Math.floor(i / 7 + 1),
    // Every item is here for ONE of the two reasons — hearted, or credited.
    starred: i % 5 === 0,
    via: i % 5 === 0 ? null : cast[i % cast.length],
    stream: i % 4 === 0,
  })),
  page: 0,
  pageCount: 3,
  total: 70,
};

export const queue = {
  jobs: [{ id: '1', name: 'Ripping title 1', running: true, progress: 0.42,
           message: 'makemkvcon · 42%' }],
  gathered: 0, steps: {}, backlog: 3, backlogMasters: 7,
  backlogNames: ['River Road 2', 'River Road 4'],
};

export const notices = {
  notices: [
    { kind: 'metadata', title: 'Metadata needs you', advice: 'Run Find Metadata',
      project: 'River Road 1', key: 'Demo 1' },
    { kind: 'encode', title: 'Waiting on an encode', advice: 'Encode All',
      project: 'River Road 2', key: 'Demo 2' },
  ],
};

export const log = {
  entries: [
    { level: 'info', message: 'Scanned RIVER_ROAD_1 — 6 titles' },
    { level: 'warning', message: 'HandBrake read the ISO as one title' },
    { level: 'error', message: 'makemkvcon exited 1' },
  ],
};

/** Every GET route's fixture, keyed by path. */
export const routes: Record<string, unknown> = {
  '/library': library,
  '/titles': titles,
  '/images': images,
  '/plan': plan,
  '/files': files,
  '/chapters': chapters,
  '/scene-details': sceneDetails,
  '/performers': performers,
  '/favorites': favorites,
  '/queue': queue,
  '/notices': notices,
  '/log': log,
};
