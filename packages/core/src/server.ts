// The DVD Stash core server: the same contracts the Mac app's LibraryServer
// serves, from a headless process any OS can run. The web page is a dumb
// remote — it names one of the core's steps and the core runs it — so the
// two surfaces cannot drift into doing the same job differently.

import http from 'node:http';
import { promises as fs, createReadStream } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { scanLibrary, ScannedProject } from './scan.js';
import { composeProject, readPreferred, isImagesFolder, ProjectPayload } from './library.js';
import { JobQueue } from './jobs.js';
import { Runner, spawnRunner } from './exec.js';
import { stepScan, stepEncode, stepRipTitle, StepContext, safeName, probeCadence,
         normalizeScanRecord, choiceGroups } from './steps.js';
import { resolveVideoTS, planThumbs, generateThumbs, thumbPath } from './thumbs.js';
import { ScraperDefinition, decodeDefinition, creditsDefinition, definitionFor,
         searchURL, searchIsReady, parseSearch, parseMovie, effectiveSlug } from './scraper.js';
import { sourceRecord, renderSourceSection, upsertSourceSection,
         renderFreshMetadata, definitionOrder, canonicalURL } from './metadata-import.js';
import { detectScenes, blackThreshold, DetectChapter } from './scenes-detect.js';

/** The eleven kinds, value + label — they TRAVEL in the /titles payload so
 *  adding one here adds it to every client. */
export const TITLE_KINDS = [
  { value: 'feature', label: 'Main Title' }, { value: 'scene', label: 'Bonus Scene' },
  { value: 'bts', label: 'BTS' }, { value: 'interview', label: 'Interview' },
  { value: 'trailer', label: 'Trailer' }, { value: 'intro', label: 'Intro' },
  { value: 'outro', label: 'Outro' }, { value: 'credits', label: 'Credits' },
  { value: 'slideshow', label: 'Slide Show' }, { value: 'menu', label: 'Menu' },
  { value: 'junk', label: 'Ignore' },
];

export interface CoreOptions {
  roots: string[];
  port?: number;
  token?: string;
  /** Off makes the server read-only again (mutating routes 403). */
  remoteControl?: boolean;
  /** Injectable for tests; defaults to real child processes. */
  runner?: Runner;
  /** HandBrake preset JSON (content). */
  presetJSON?: string;
  /** Scraper definitions folder(s); installed plugins live here. */
  scrapers?: string[];
  /** Injectable for tests; defaults to global fetch. */
  fetcher?: typeof fetch;
  /** Derived-data home (thumb cache, logs) — /config in docker. What the
   *  Mac app kept in its vault lives here; privacy at rest is the HOST's
   *  job (volume encryption), portability is "copy the folder". */
  dataDir?: string;
}

interface LogEntry { level: 'info' | 'warning' | 'error'; message: string }

async function readBody(req: http.IncomingMessage): Promise<Record<string, unknown>> {
  const chunks: Buffer[] = [];
  for await (const chunk of req) chunks.push(chunk as Buffer);
  try { return JSON.parse(Buffer.concat(chunks).toString('utf8')); } catch { return {}; }
}

export class Core {
  private projects: ScannedProject[] = [];
  private payloads: ProjectPayload[] = [];
  private preferred: string[] = [];
  private logRing: LogEntry[] = [];
  readonly queue = new JobQueue();
  private definitions: ScraperDefinition[] = [];
  readonly options: CoreOptions;

  constructor(options: CoreOptions) {
    this.options = options;
  }

  log(level: LogEntry['level'], message: string) {
    this.logRing.push({ level, message });
    if (this.logRing.length > 500) this.logRing.shift();
    // eslint-disable-next-line no-console
    console.log(`[${level}] ${message}`);
  }

  async reload() {
    const all: ScannedProject[] = [];
    for (const root of this.options.roots) {
      try {
        all.push(...await scanLibrary(root));
      } catch (error) {
        // Loud, and in /log where a browser can see it: an unreadable root
        // costs the whole library and must never look like an empty one.
        this.log('error', `library root failed: ${(error as Error).message}`);
        continue;
      }
      const preferred = await readPreferred(root);
      if (preferred.length) this.preferred = preferred;
    }
    this.projects = all;
    this.payloads = [];
    for (const project of all) {
      this.payloads.push(await composeProject(project, { preferred: this.preferred }));
    }
    this.log('info', `Scanned ${this.projects.length} project(s) across ${this.options.roots.length} root(s)`);
    await this.loadDefinitions();
  }

  /** Definitions load from the configured folders — the product ships
   *  EMPTY; a folder that fails to decode is logged with its reason, never
   *  silently absent. */
  private async loadDefinitions() {
    const loaded: ScraperDefinition[] = [];
    for (const dir of this.options.scrapers ?? []) {
      for (const entry of await fs.readdir(dir).catch(() => [])) {
        if (!/\.(json|ya?ml)$/i.test(entry) || entry === 'index.json') continue;
        try {
          const text = await fs.readFile(path.join(dir, entry), 'utf8');
          const { definition, reason } = decodeDefinition(text, entry);
          if (definition) loaded.push(definition);
          else this.log('warning', `plugin ${entry} skipped: ${reason}`);
        } catch (error) {
          this.log('warning', `plugin ${entry} unreadable: ${error}`);
        }
      }
    }
    this.definitions = loaded;
    if (loaded.length) {
      this.log('info', `${loaded.length} metadata plugin(s) loaded`);
    }
  }

  /** Projects resolve by LOOKUP against the loaded library, never by
   *  building a path from the request — no traversal surface. */
  project(key: string | null): { scanned: ScannedProject; payload: ProjectPayload } | null {
    if (!key) return null;
    const index = this.payloads.findIndex(p => p.key === key || p.folder === key);
    if (index < 0) return null;
    return { scanned: this.projects[index], payload: this.payloads[index] };
  }

  /** A client-relative library path resolves inside a root or not at all.
   *  The guard is separator-aware: "Night Shift 3" must not admit
   *  "Night Shift 34", and ".." must never survive resolution. */
  resolveLibraryPath(rel: string): string | null {
    if (!rel || rel.includes('\0')) return null;
    // The wire names files as <project folder>/<path inside it>. The folder
    // is looked up against the LOADED library, never string-joined onto a
    // root: a collection child lives at <root>/<! collection>/<folder>, so
    // the join misses every project inside a collection.
    const slash = rel.indexOf('/');
    if (slash > 0) {
      const project = this.projects.find(p => p.folder === rel.slice(0, slash));
      if (project) {
        const resolved = path.resolve(project.path, rel.slice(slash + 1));
        if (resolved.startsWith(project.path + path.sep)) return resolved;
        return null;   // '..' walked out of the project — refuse, don't retry
      }
    }
    for (const root of this.options.roots) {
      const resolved = path.resolve(root, rel);
      if (resolved === root) return null;
      if (resolved.startsWith(root.endsWith(path.sep) ? root : root + path.sep)) {
        return resolved;
      }
    }
    return null;
  }

  serve(): http.Server {
    const server = http.createServer((req, res) => {
      this.handle(req, res).catch(error => {
        res.writeHead(500, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: String(error?.message ?? error) }));
      });
    });
    return server;
  }

  private async handle(req: http.IncomingMessage, res: http.ServerResponse) {
    const url = new URL(req.url ?? '/', 'http://x');
    const json = (status: number, payload: unknown) => {
      // no-store, or the browser heuristic-caches /library and the page
      // keeps rendering a payload the server stopped serving days ago.
      res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8',
                              'Cache-Control': 'no-store' });
      res.end(JSON.stringify(payload));
    };

    if (this.options.token && url.searchParams.get('token') !== this.options.token
        && url.pathname !== '/') {
      return json(401, { error: 'bad token' });
    }

    // Mutating routes are POST ONLY — a GET fires from any page's <img src>,
    // so a drive-by page could start an organize.
    // /rip-masters lands with its handler — listing it early made a 501 look
    // like a wired route.
    const control = ['/step', '/title-kind', '/queue-clear', '/job-cancel',
                     '/metadata-search', '/metadata-import', '/backlog-dismiss',
                     '/scene-favorite', '/boundary', '/auto-scenes', '/rip-scenes'];
    if (control.includes(url.pathname)) {
      if (req.method !== 'POST') return json(405, { error: 'POST only' });
      if (this.options.remoteControl === false) return json(403, { error: 'remote control is off' });
      const body = await readBody(req);
      switch (url.pathname) {
        case '/title-kind': {
          const found = this.project(typeof body.key === 'string' ? body.key : null);
          if (!found) return json(404, { ok: false, error: 'unknown project' });
          const title = Number(body.title);
          const kind = String(body.kind ?? '');
          if (!Number.isInteger(title) || !TITLE_KINDS.some(k => k.value === kind)) {
            return json(400, { ok: false, error: 'title + a known kind required' });
          }
          await this.setTitleKind(found.scanned, title, kind);
          return json(200, { ok: true });
        }
        case '/queue-clear':
          this.queue.clearFinished();
          return json(200, { ok: true });
        case '/backlog-dismiss': {
          // The backlog is DERIVED from disk, so "dismiss" can only mean
          // "stop counting these": a .no-encode marker in each waiting
          // project's folder. Nothing is deleted; the masters stay.
          let dismissed = 0;
          for (let i = 0; i < this.payloads.length; i += 1) {
            if (!this.payloads[i].awaitingExport) continue;
            await fs.writeFile(path.join(this.projects[i].path, '.no-encode'), '');
            // Recompose THIS project so the count drops without a full
            // library walk — same reasoning as /scene-favorite.
            this.payloads[i] = await composeProject(this.projects[i],
              { preferred: this.preferred });
            dismissed += 1;
          }
          return json(200, { ok: true, dismissed });
        }
        case '/boundary': {
          // Toggle one chapter as a scene start; groups are DERIVED from the
          // start set, and each start keeps its performers across a rebuild.
          const found = this.project(typeof body.key === 'string' ? body.key : null);
          if (!found) return json(404, { ok: false, error: 'unknown project' });
          const chapter = Number(body.chapter);
          if (!Number.isInteger(chapter) || chapter < 1) {
            return json(400, { ok: false, error: 'chapter required' });
          }
          const choices = await this.readChoicesFile(found.scanned) ?? {};
          // Seed from BOTH dialects — toggling one chapter on a Mac-marked
          // disc must keep the Mac's other marks, not wipe them. The title
          // scopes the read AND the write: marks on title 3 stay on title 3.
          const disc0 = found.scanned.discs[0];
          const rec = disc0 ? await this.scanRecord(found.scanned, disc0.name) : null;
          const titleIndex = Number(body.title) || rec?.mainTitle || 0;
          const mainT = (rec?.titles ?? []).find((t: any) => t.index === titleIndex)
            ?? rec?.titles?.[0];
          const starts = new Set<number>(
            choiceGroups(choices, mainT?.index ?? 0, mainT?.chapters ?? 0,
                         rec?.mainTitle ?? 0).map(g => g.from));
          if (starts.has(chapter)) starts.delete(chapter); else starts.add(chapter);
          await this.writeGroups(found.scanned, [...starts], choices, mainT?.index);
          return json(200, { ok: true });
        }
        case '/auto-scenes': {
          const found = this.project(typeof body.key === 'string' ? body.key : null);
          if (!found) return json(404, { ok: false, error: 'unknown project' });
          const result = await this.autoScenes(found.scanned,
            Number(body.title) || undefined);
          if ('error' in result) return json(200, { ok: false, error: result.error });
          return json(200, { ok: true, starts: result.starts,
                             ignoreFrom: result.ignoreFrom });
        }
        case '/rip-scenes': {
          // The picker's Rip: same job as step rip-title — the groups it
          // reads are the ones /boundary and /auto-scenes just saved.
          const found = this.project(typeof body.key === 'string' ? body.key : null);
          if (!found) return json(404, { ok: false, error: 'unknown project' });
          // The rip lands on the title the CHOICES were made on; the body's
          // title only decides when no choices name one.
          const ripTitle = Number(body.title) || undefined;
          return json(200, { ok: true,
            job: this.queueStep(found, 'rip-title',
                                ctx => stepRipTitle(ctx, ripTitle)) });
        }
        case '/scene-favorite': {
          // The heart lands in the project's own scenes.json — the same file
          // the Mac writes, keyed by the scene's basename-without-extension,
          // which is how heartedScenes reads it back for /library.
          const found = this.project(typeof body.key === 'string' ? body.key : null);
          if (!found) return json(404, { ok: false, error: 'unknown project' });
          const rel = typeof body.path === 'string' ? body.path : '';
          const name = path.basename(rel).replace(/\.[^.]+$/, '');
          if (!name) return json(400, { ok: false, error: 'path required' });
          const on = body.on === true || body.on === 'true';
          const file = path.join(found.scanned.path, 'scenes.json');
          let names: string[] = [];
          try {
            const parsed = JSON.parse(await fs.readFile(file, 'utf8'));
            names = Array.isArray(parsed) ? parsed
              : Array.isArray(parsed?.favourites) ? parsed.favourites : [];
          } catch { /* fresh */ }
          const next = names.filter(n => n !== name);
          if (on) next.push(name);
          await fs.writeFile(file, JSON.stringify({ favourites: next }, null, 2));
          // Recompose THIS project only — a full reload walks every project
          // over SMB, ten seconds to save one heart.
          const index = this.payloads.findIndex(p => p.key === found.payload.key);
          if (index >= 0) {
            this.payloads[index] = await composeProject(found.scanned,
              { preferred: this.preferred });
          }
          return json(200, { ok: true, favourite: on });
        }
        case '/job-cancel': {
          if (typeof body.id !== 'string') return json(400, { ok: false, error: 'id required' });
          this.queue.cancel(body.id);
          return json(200, { ok: true });
        }
        case '/step': {
          const found = this.project(typeof body.key === 'string' ? body.key : null);
          if (!found) return json(404, { ok: false, error: 'unknown project' });
          const step = String(body.step ?? '');
          const newName = typeof body.name === 'string' ? body.name.trim() : '';
          if (step === 'rename-folder') {
            // Reject loudly BEFORE queueing — a 400 here beats a failed job
            // the page has to go digging in the queue for.
            const bad = !newName ? 'a folder name is required'
              : /[/\\]/.test(newName) ? 'a folder name cannot contain path separators'
              : newName.startsWith('.') ? 'a folder name cannot start with a dot'
              : null;
            if (bad) return json(400, { ok: false, error: bad });
            if (newName !== found.scanned.folder) {
              const sibling = path.join(path.dirname(found.scanned.path), newName);
              if (await fs.stat(sibling).then(() => true).catch(() => false)) {
                return json(409, { ok: false,
                  error: `"${newName}" already exists beside this project` });
              }
            }
          }
          const runnable: Record<string, (ctx: StepContext) => Promise<string>> = {
            'scan': stepScan,
            'encode': stepEncode,
            'encode-all': stepEncode,
            'rip-title': stepRipTitle,
            'thumbs': (ctx: StepContext) => this.stepThumbs(ctx),
            // Renames the PROJECT FOLDER (the folder name drives title,
            // metadata and organize). Distinct from 'rename', which renames
            // scene FILES from the IAFD breakdown.
            'rename-folder': ctx => this.stepRenameFolder(ctx, newName),
            // Organize family — dynamic imports keep the registration inside
            // this one block (the map is the single place steps are named).
            'tidy': ctx => import('./organize.js').then(m => m.stepTidy(ctx)),
            'scenes': ctx => import('./organize.js').then(m => m.stepScenes(ctx)),
            'rename': ctx => import('./organize.js').then(m => m.stepRename(ctx)),
            'full': ctx => import('./organize.js').then(m => m.stepFull(ctx)),
          };
          const action = runnable[step];
          if (!action) {
            // Refusing loudly beats pretending: these land with their phases.
            return json(501, { ok: false,
              error: `step "${step}" is not in this build yet` });
          }
          return json(200, { ok: true, job: this.queueStep(found, step, action) });
        }
        case '/metadata-search': {
          // The CORE searches — the client only picks. Zero plugins is a
          // clean error, the same message every surface shows.
          const credits = creditsDefinition(this.definitions);
          if (!credits) {
            return json(200, { error: 'No metadata plugins installed — point '
              + 'STASH_SCRAPERS at your scrapers folder.' });
          }
          const found = this.project(typeof body.key === 'string' ? body.key : null);
          const query = typeof body.q === 'string' && body.q
            ? body.q : (found?.payload.title ?? '');
          const target = searchURL(query, credits);
          if (!target) return json(200, { error: 'the plugin cannot build a search URL' });
          // searchOn travels in EVERY answer, including failures: when the
          // site walls off the headless fetch, the human's own browser is the
          // challenge-solving session — the page offers this URL in a new tab
          // and takes the solved page back via /metadata-import { html }.
          try {
            const doFetch = this.options.fetcher ?? fetch;
            const page = await (await doFetch(target)).text();
            if (credits.search && !searchIsReady(page, credits.search)) {
              return json(200, { query, results: [], searchOn: target,
                error: 'the results page never rendered' });
            }
            const results = parseSearch(page, credits, target);
            return json(200, { query, results, searchOn: target });
          } catch (error) {
            // A walled site is an EXPECTED answer, not a server fault — a 502
            // makes the client throw and lose the searchOn URL that IS the
            // fallback. 200 with the error and the URL to open by hand.
            return json(200, { query, results: [], searchOn: target,
              error: `the site refused the server (${String((error as Error)?.message ?? error)})`
                + ' — open it yourself and import the page below' });
          }
        }
        case '/metadata-import': {
          const found = this.project(typeof body.key === 'string' ? body.key : null);
          if (!found) return json(404, { ok: false, error: 'unknown project' });
          const pasted = typeof body.html === 'string' ? body.html : '';
          // A pasted page (saved from the user's own browser, which passed
          // whatever challenge the site set) names its own address via the
          // canonical link — the URL a file save throws away.
          let pageURL = typeof body.url === 'string' ? body.url : '';
          if (!pageURL && pasted) pageURL = canonicalURL(pasted) ?? '';
          const definition = definitionFor(pageURL, this.definitions);
          if (!definition) {
            return json(200, { ok: false, error: pasted && !pageURL
              ? 'the pasted page names no canonical URL — send the page address too'
              : `no installed plugin claims ${pageURL || 'that page'}` });
          }
          try {
            const doFetch = this.options.fetcher ?? fetch;
            const html = pasted || await (await doFetch(pageURL)).text();
            const movie = parseMovie(html, pageURL, definition);
            if (!movie || !movie.title) {
              return json(200, { ok: false,
                error: `${definition.name} matched the page but read no title` });
            }
            const messages = await this.writeImport(found.scanned, definition, movie, pageURL);
            await this.reload();
            return json(200, { ok: true, messages });
          } catch (error) {
            return json(502, { ok: false, error: String((error as Error)?.message ?? error) });
          }
        }
        default:
          return json(501, { ok: false, error: `${url.pathname} lands with the pipeline wiring` });
      }
    }

    const key = url.searchParams.get('key');
    switch (url.pathname) {
      case '/':
      case '/index.html': {
        const here = path.dirname(fileURLToPath(import.meta.url));
        const page = await fs.readFile(path.join(here, '..', 'web', 'index.html'));
        res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
        return res.end(page);
      }
      case '/library':
        return json(200, { projects: this.payloads });
      case '/reload':
        // NOT a duplicate of /library: that serves the cached payloads, this
        // rescans the roots from disk — the headless "Rescan Collection".
        await this.reload();
        return json(200, { ok: true, projects: this.payloads.length });
      case '/titles': {
        const found = this.project(key);
        if (!found) return json(404, { error: 'unknown project' });
        return json(200, {
          project: found.payload.folder,
          scanning: false,
          error: '',
          kinds: TITLE_KINDS,
          discs: await this.discsFor(found.scanned),
        });
      }
      case '/plan': {
        const found = this.project(key);
        if (!found) return json(404, { error: 'unknown project' });
        return json(200, await this.planFor(found.scanned));
      }
      case '/images': {
        const found = this.project(key);
        if (!found) return json(404, { error: 'unknown project' });
        return json(200, await this.imagesFor(found.scanned, url.searchParams.get('sub')));
      }
      case '/files': {
        const found = this.project(key);
        if (!found) return json(404, { error: 'unknown project' });
        return json(200, await this.filesFor(found.scanned, url.searchParams.get('sub') ?? ''));
      }
      case '/chapters': {
        const found = this.project(key);
        if (!found) return json(404, { error: 'unknown project' });
        // Never GENERATES frames — a minute of disc work is the wrong thing
        // for a page-load to start. Says what exists; POST /step thumbs makes.
        return json(200, await this.chaptersFor(found.scanned,
          Number(url.searchParams.get('title')) || undefined));
      }
      case '/thumb': {
        const found = this.project(key);
        const disc = found?.scanned.discs[0];
        if (!found || !disc || !this.options.dataDir) return json(404, { error: 'no thumb' });
        const file = thumbPath(this.options.dataDir, disc.name,
                               Number(url.searchParams.get('title') ?? 1),
                               Number(url.searchParams.get('chapter') ?? 1));
        return this.sendFile(res, file);
      }
      case '/scene-details':
        return json(200, await this.sceneDetails(url.searchParams.get('path') ?? ''));
      case '/performers':
        return json(200, await this.performersPayload());
      case '/favorites':
        return json(200, this.favoritesPayload(Number(url.searchParams.get('page') ?? 0)));
      case '/queue':
        return json(200, this.queuePayload());
      case '/notices':
        return json(200, this.noticesPayload());
      case '/log':
        return json(200, { entries: this.logRing.slice(-100) });
      case '/video':
      case '/stream':
        // Same handler, both names: /video is the page's MP4 route, /stream
        // its MKV-master route — the content-type comes off the extension
        // either way, so there is nothing for the two to disagree about.
        return this.streamVideo(req, res, url.searchParams.get('path') ?? '');
      case '/cover': {
        const resolved = this.resolveLibraryPath(url.searchParams.get('path') ?? '');
        if (!resolved) return json(404, { error: 'no such file' });
        return this.sendFile(res, resolved);
      }
      case '/headshot': {
        const face = await this.headshotFile(url.searchParams.get('name') ?? '');
        if (!face) return json(404, { error: 'no such face' });
        return this.sendFile(res, face);
      }
      case '/scene-thumb': {
        // A poster frame per scene MP4, decoded once and cached under the
        // data dir — the library lives on a NAS, so the one ffmpeg pass is
        // paid per scene ever, not per render.
        const rel = url.searchParams.get('path') ?? '';
        const source = this.resolveLibraryPath(rel);
        if (!source || !this.options.dataDir) return json(404, { error: 'no such file' });
        const still = path.join(this.options.dataDir, 'scene-stills',
                                safeName(rel).slice(-180) + '.jpg');
        await this.ensureStill(source, still);
        return this.sendFile(res, still);
      }
      default:
        return json(404, { error: 'unknown route', path: url.pathname });
    }
  }

  /** The one setter: kind choices persist in rip-choices.json beside the
   *  film, so a phone's change and the ripper read the same file. */
  private async setTitleKind(project: ScannedProject, title: number, kind: string) {
    const file = path.join(project.path, 'rip-choices.json');
    let choices: any = {};
    try { choices = JSON.parse(await fs.readFile(file, 'utf8')); } catch { /* fresh */ }
    choices.kinds = { ...(choices.kinds ?? {}), [String(title)]: kind };
    await fs.writeFile(file, JSON.stringify(choices, null, 2));
    this.log('info', `${project.folder}: title ${title} kind set to ${kind}`);
  }

  /** The writer's contract, unchanged from the Mac app: per-source record
   *  overwritten on re-scrape; metadata.md never rewritten — Sources
   *  upserted, a fresh file rendered whole from every record on disk. */
  private async writeImport(project: ScannedProject, definition: ScraperDefinition,
                            movie: import('./scraper.js').ScrapedMovie,
                            pageURL: string): Promise<string[]> {
    const messages: string[] = [];
    const record = sourceRecord(movie, definition, pageURL);
    const metadataDir = path.join(project.path, 'Metadata');
    await fs.mkdir(metadataDir, { recursive: true });
    const block = renderSourceSection(record);
    await fs.writeFile(
      path.join(metadataDir, `scraper-${effectiveSlug(definition)}.md`),
      block.join('\n') + '\n');
    messages.push(`${definition.name}: ${record.cast.length} cast, `
      + `${record.scenes.length} scene(s)`);
    const file = path.join(project.path, 'metadata.md');
    const fileAlt = path.join(metadataDir, 'metadata.md');
    const existingPath = await fs.stat(fileAlt).then(() => fileAlt)
      .catch(() => fs.stat(file).then(() => file).catch(() => null));
    if (existingPath) {
      const existing = await fs.readFile(existingPath, 'utf8');
      const updated = upsertSourceSection(existing, record.name, block);
      if (updated !== existing) {
        await fs.writeFile(existingPath, updated);
        messages.push(`Sources: updated ${record.name}`);
      }
    } else {
      const text = renderFreshMetadata(
        project.folder.replace(/\s*\((19|20)\d{2}\)\s*$/, ''),
        [record], definitionOrder(this.definitions),
        creditsDefinition(this.definitions)?.name ?? null);
      await fs.writeFile(file, text);
      messages.push('Metadata created: metadata.md');
    }
    return messages;
  }

  private async discsFor(project: ScannedProject) {
    // Titles come from the stored scan record when one exists; a disc
    // without one is listed unscanned rather than invented.
    const discs = [];
    // A human override is sticky and never re-proposed over.
    let choices: any = null;
    try {
      choices = JSON.parse(await fs.readFile(
        path.join(project.path, 'rip-choices.json'), 'utf8'));
    } catch { /* none saved */ }
    for (const disc of project.discs) {
      const record = await this.scanRecord(project, disc.name);
      discs.push({
        name: disc.name,
        badge: disc.kind === 'iso' ? 'ISO' : 'VIDEO_TS',
        scanned: record != null,
        main: record?.mainTitle ?? 0,
        active: true,
        titles: (record?.titles ?? []).map((t: any) => {
          // A Mac record stores the ROLE (feature/extra/junk); the Kind is
          // derived on read, as the Mac itself does. 'extra' → Bonus Scene,
          // the same default the Mac's TitleKind derivation lands on.
          const roleKind = t.role === 'extra' ? 'scene' : t.role;
          const kind = choices?.kinds?.[String(t.index)] ?? t.kind ?? roleKind ?? 'feature';
          return {
            index: t.index ?? 0,
            duration: t.duration ?? 0,
            chapters: t.chapters ?? 0,
            kind,
            kindLabel: TITLE_KINDS.find(k => k.value === kind)?.label ?? 'Main Title',
            role: t.role ?? 'feature',
            roleReason: t.roleReason ?? '',
            chapterNames: t.chapterNames ?? [],
          };
        }),
      });
    }
    return discs;
  }

  private async scanRecord(project: ScannedProject, disc: string): Promise<any | null> {
    const dir = path.join(project.path, 'Metadata');
    try {
      for (const entry of await fs.readdir(dir)) {
        if (!entry.startsWith('scan-') || !entry.endsWith('.json')) continue;
        try {
          const record = normalizeScanRecord(
            JSON.parse(await fs.readFile(path.join(dir, entry), 'utf8')));
          if (!record) continue;
          // The record's filename is safeName(disc)'s spelling, never the
          // raw one — "110% Natural 17" is on disk as "scan-110- Natural 17".
          if (!disc || entry.includes(safeName(disc)) || record.disc === disc) return record;
        } catch (error) {
          // A record that exists but won't parse is logged LOUDLY — silence
          // there costs a whole disc pass.
          this.log('error', `scan record ${entry} in ${project.folder} won't parse: ${error}`);
        }
      }
    } catch { /* no Metadata dir */ }
    return null;
  }

  /** The ripper's data: titles from the scan record, chapter rows with
   *  hasThumb answered by the CACHE (existence = paid for), groups from
   *  rip-choices. */
  /** Start a queue job for one of the core's own steps. The request returns
   *  immediately; the queue reports progress — the same shape the Mac app
   *  gives the phone. */
  private queueStep(found: { scanned: ScannedProject; payload: ProjectPayload },
                    step: string, action: (ctx: StepContext) => Promise<string>): string {
    const job = this.queue.start(`${step}: ${found.payload.title}`);
    // Every child process this job spawns carries the job's abort signal —
    // ONE wrap here and cancel reaches makemkvcon/ffmpeg/HandBrakeCLI in
    // every step, instead of each call site remembering to thread it.
    const base = this.options.runner ?? spawnRunner;
    const signal = this.queue.signal(job.id);
    const ctx: StepContext = {
      project: found.scanned,
      run: (bin, args, onLine) => base(bin, args, onLine, signal),
      presetJSON: this.options.presetJSON ?? '',
      progress: (fraction, message) => this.queue.update(job.id, fraction, message),
      log: message => this.log('info', message),
    };
    action(ctx).then(async result => {
      this.queue.finish(job.id, false, result);
      this.log('info', `${found.payload.title}: ${step} — ${result}`);
      await this.reload();
    }).catch(error => {
      // finish() reports a cancelled job as "cancelled" whatever error the
      // killed child surfaced; only the log keeps the raw reason.
      this.queue.finish(job.id, true, String(error?.message ?? error));
      this.log(this.queue.isCancelled(job.id) ? 'info' : 'error',
               `${found.payload.title}: ${step} `
               + (this.queue.isCancelled(job.id) ? 'cancelled' : `failed — ${error}`));
    });
    return job.id;
  }

  /** Renames the PROJECT FOLDER — the folder name drives title, metadata and
   *  organize. The route validated the name; the collision re-check here
   *  covers the gap between request and queue turn. */
  private async stepRenameFolder(ctx: StepContext, name: string): Promise<string> {
    if (name === ctx.project.folder) return `already named "${name}"`;
    const target = path.join(path.dirname(ctx.project.path), name);
    if (await fs.stat(target).then(() => true).catch(() => false)) {
      throw new Error(`"${name}" already exists beside this project`);
    }
    await fs.rename(ctx.project.path, target);
    // queueStep reloads the library after every step, so the new key
    // resolves as soon as this message lands; the message CARRIES the key
    // so the page can navigate to it.
    return `renamed to ${name}`;
  }

  /** Groups derived from a start set: each start owns the chapters up to the
   *  next start (capped at the ignore point when one is saved). Performers
   *  survive a rebuild by their start chapter — but only on the SAME title;
   *  marks are scoped by choices.title, so starts on title 3 replace title
   *  3's plan and never bleed into title 1's. */
  private async writeGroups(project: ScannedProject, starts: number[], choices: any,
                            title?: number) {
    const disc = project.discs[0];
    const record = disc ? await this.scanRecord(project, disc.name) : null;
    const titleIndex = title ?? choices.title ?? record?.mainTitle;
    const main = (record?.titles ?? []).find((t: any) => t.index === titleIndex)
      ?? record?.titles?.[0];
    const count = main?.chapters ?? 0;
    const durations: number[] = main?.chapterDurations ?? [];
    const kept: Record<number, string[]> = {};
    if ((choices.title ?? record?.mainTitle) === titleIndex) {
      for (const g of choices.groups ?? []) {
        if (Array.isArray(g.performers)) kept[g.from] = g.performers;
      }
    } else {
      // A different title: its ignore point belongs to the old plan too.
      delete choices.ignoreFrom;
    }
    choices.title = titleIndex;
    const ignore = typeof choices.ignoreFrom === 'number' ? choices.ignoreFrom : count + 1;
    const ordered = [...starts].filter(s => s >= 1 && s < ignore && s <= count)
      .sort((a, b) => a - b);
    choices.groups = ordered.map((from, i) => {
      const to = Math.min((ordered[i + 1] ?? count + 1) - 1, ignore - 1);
      const duration = durations.length
        ? durations.slice(from - 1, to).reduce((n, d) => n + d, 0)
        : count ? Math.round((main?.duration ?? 0) / count) * (to - from + 1) : 0;
      return { label: `Scene ${i + 1}`, from, to, duration,
               performers: kept[from] ?? [] };
    });
    await fs.writeFile(path.join(project.path, 'rip-choices.json'),
                       JSON.stringify(choices, null, 2));
  }

  /** The saved ignore point for one title, from EITHER dialect — this core's
   *  own (choices.ignoreFrom, scoped by choices.title) or the Mac ripper's
   *  (t<N>.ignoreFrom). Chapters at/after it are credits, not scenes. */
  private ignorePoint(choices: any, title: number, mainTitle: number): number | null {
    if (typeof choices?.ignoreFrom === 'number'
        && (choices.title ?? mainTitle) === title) {
      return choices.ignoreFrom;
    }
    const t = choices?.[`t${title}`];
    return typeof t?.ignoreFrom === 'number' ? t.ignoreFrom : null;
  }

  /** The fade-in model against this disc's own chapters: durations from the
   *  scan record, black-start flags measured off the cached chapter frames
   *  (ffmpeg signalstats YAVG; the disc's own frames say where "black" is).
   *  No frames yet → the chapter-name suggestions stand in. */
  private async autoScenes(project: ScannedProject, title?: number):
      Promise<{ starts: number[]; ignoreFrom: number | null } | { error: string }> {
    const disc = project.discs[0];
    const record = disc ? await this.scanRecord(project, disc.name) : null;
    if (!disc || !record) return { error: 'scan the disc first' };
    const titleIndex = title ?? record.mainTitle;
    const main = (record.titles ?? []).find((t: any) => t.index === titleIndex)
      ?? record.titles[0];
    const count = main?.chapters ?? 0;
    if (!count) return { error: 'the scan record lists no chapters' };
    const durations: number[] = main.chapterDurations ?? [];
    const run = this.options.runner ?? spawnRunner;

    // First-frame brightness per chapter, from the cached thumbs.
    const yavg = new Map<number, number>();
    if (this.options.dataDir) {
      for (let i = 1; i <= count; i += 1) {
        const file = thumbPath(this.options.dataDir, disc.name, main.index, i);
        if (!await fs.stat(file).then(s => s.size > 0).catch(() => false)) continue;
        const lines: string[] = [];
        await run('ffmpeg', ['-hide_banner', '-i', file,
                             '-vf', 'signalstats,metadata=print', '-f', 'null', '-'],
                  line => lines.push(line));
        const m = /YAVG=([\d.]+)/.exec(lines.join('\n'));
        if (m) yavg.set(i, Number(m[1]));
      }
    }
    const threshold = blackThreshold([...yavg.values()]);
    const chapters: DetectChapter[] = Array.from({ length: count }, (_, i) => ({
      index: i + 1,
      duration: durations[i] ?? (count ? (main.duration ?? 0) / count : 0),
      name: main.chapterNames?.[i] ?? '',
      ...(yavg.has(i + 1) ? { blackStart: (yavg.get(i + 1) ?? 99) <= threshold } : {}),
    }));
    const result = detectScenes(chapters);
    const choices = await this.readChoicesFile(project) ?? {};
    // Detecting on a different title starts a fresh plan — its performers
    // are keyed by start CHAPTER and would otherwise leak across titles.
    if ((choices.title ?? record.mainTitle) !== main.index) delete choices.groups;
    // The ignore point PERSISTS with the choices — returning it and saving
    // only the groups made reload forget the tail it had just excluded.
    choices.title = main.index;
    if (result.ignoreFrom === null) delete choices.ignoreFrom;
    else choices.ignoreFrom = result.ignoreFrom;
    await this.writeGroups(project, result.starts, choices, main.index);
    this.log('info', `${project.folder}: auto-detect marked ${result.starts.length} `
      + `scene start(s) (${yavg.size}/${count} frames measured)`);
    return result;
  }

  private async chaptersFor(project: ScannedProject, title?: number) {
    const disc = project.discs[0];
    const record = disc ? await this.scanRecord(project, disc.name) : null;
    if (!disc || !record) {
      return { scanned: false, title: 0, thumbsReady: false,
               titles: [], chapters: [], groups: [] };
    }
    const titleIndex = title ?? record.mainTitle;
    const main = (record.titles ?? []).find((t: any) => t.index === titleIndex)
      ?? record.titles?.[0];
    const choices = await this.readChoicesFile(project);
    const count = main?.chapters ?? 0;
    // choiceGroups reads BOTH dialects — this core's groups and the Mac
    // ripper's t<N> boundaries — so a hand-marked disc shows its marks.
    const groups = choiceGroups(choices, main?.index ?? 0, count, record.mainTitle);
    const starts = new Set<number>(groups.map(g => g.from));
    const ignoreFrom = this.ignorePoint(choices, main?.index ?? 0, record.mainTitle);
    const chapters = [];
    let thumbs = 0;
    for (let i = 1; i <= count; i += 1) {
      const hasThumb = this.options.dataDir
        ? await fs.stat(thumbPath(this.options.dataDir, disc.name, main.index, i))
            .then(() => true).catch(() => false)
        : false;
      if (hasThumb) thumbs += 1;
      chapters.push({
        index: i,
        // The record's own per-chapter seconds when it has them (Mac
        // dialect); the even split only stands in for a record without.
        duration: main.chapterDurations?.[i - 1]
          ?? (count ? Math.round((main.duration ?? 0) / count) : 0),
        start: starts.has(i),
        ignored: ignoreFrom !== null && i >= ignoreFrom,
        hasThumb,
        name: main.chapterNames?.[i - 1] ?? '',
      });
    }
    return {
      scanned: true,
      title: main?.index ?? 0,
      thumbsReady: count > 0 && thumbs === count,
      titles: (record.titles ?? []).map((t: any) => ({
        index: t.index, duration: t.duration, chapters: t.chapters,
      })),
      chapters,
      groups: groups.map(g => ({
        label: g.label, from: g.from, to: g.to,
        duration: main?.chapterDurations?.length
          ? main.chapterDurations.slice(g.from - 1, g.to).reduce((n: number, d: number) => n + d, 0)
          : 0,
        performer: g.performers.join(' & '),
      })),
    };
  }

  private async readChoicesFile(project: ScannedProject): Promise<any | null> {
    try {
      return JSON.parse(await fs.readFile(
        path.join(project.path, 'rip-choices.json'), 'utf8'));
    } catch { return null; }
  }

  /** Generate the chapter-frame cache for the main title — the step a
   *  client names; /chapters then reports what exists. */
  async stepThumbs(ctx: StepContext): Promise<string> {
    const disc = ctx.project.discs[0];
    if (!disc) return 'no disc';
    if (!this.options.dataDir) return 'no data dir configured (STASH_DATA)';
    const record = await this.scanRecord(ctx.project, disc.name);
    if (!record) return 'scan the disc first';
    const resolved = await resolveVideoTS(disc, ctx.run);
    if ('error' in resolved) return `source unavailable: ${resolved.error}`;
    // Cadence rides the same resolution — probed once, stored in the record.
    if (!record.fieldCadence) {
      const cadence = await probeCadence(resolved.dir, ctx.run);
      if (cadence) {
        Object.assign(record, cadence);
        await fs.writeFile(
          path.join(ctx.project.path, 'Metadata', `scan-${safeName(disc.name)}.json`),
          JSON.stringify(record, null, 2));
      }
    }
    const plan = await planThumbs(resolved.dir, this.options.dataDir, disc.name,
                                  record.mainTitle ?? 1);
    if ('error' in plan) return `no thumbnails: ${plan.error}`;
    const made = await generateThumbs(plan, ctx.run, ctx.progress);
    return `${made.made} frame(s) decoded, ${made.failed} failed`;
  }

  private async planFor(project: ScannedProject) {
    try {
      const raw = await fs.readFile(path.join(project.path, 'rip-choices.json'), 'utf8');
      const choices = JSON.parse(raw);
      const disc = project.discs[0];
      const record = disc ? await this.scanRecord(project, disc.name) : null;
      // The plan shows the title the choices were MADE on — a legacy file
      // without one means the main title.
      const titleIndex = typeof choices.title === 'number'
        ? choices.title : record?.mainTitle;
      const main = (record?.titles ?? []).find((t: any) => t.index === titleIndex)
        ?? record?.titles?.[0];
      // Both dialects again — a disc the Mac's ripper marked has a plan.
      const groups = choiceGroups(choices, main?.index ?? 0, main?.chapters ?? 0,
                                  record?.mainTitle ?? 0);
      const ignoreFrom = this.ignorePoint(choices, main?.index ?? 0,
                                          record?.mainTitle ?? 0);
      const scenes = [];
      for (const g of groups) {
        scenes.push({
          label: g.label,
          from: g.from, to: g.to,
          duration: main?.chapterDurations?.length
            ? main.chapterDurations.slice(g.from - 1, g.to)
                .reduce((n: number, d: number) => n + d, 0)
            : 0,
          performer: g.performers.join(' & '),
          poster: g.from,
          // The thumb cache is the answer /chapters gives — same check here,
          // never a constant.
          hasThumb: disc && this.options.dataDir
            ? await fs.stat(thumbPath(this.options.dataDir, disc.name,
                                      main?.index ?? 0, g.from))
                .then(() => true).catch(() => false)
            : false,
        });
      }
      return {
        title: main?.index ?? 0,
        // Derived from the saved ignore point, not a key nothing writes.
        ignored: ignoreFrom === null ? []
          : Array.from({ length: Math.max(0, (main?.chapters ?? 0) - ignoreFrom + 1) },
                       (_, i) => ignoreFrom + i),
        scenes,
      };
    } catch {
      return { title: 0, ignored: [], scenes: [] };
    }
  }

  private async imagesFor(project: ScannedProject, sub: string | null) {
    const base = sub ? path.join(project.path, sub) : project.path;
    if (sub && !path.resolve(base).startsWith(project.path + path.sep)) {
      return { folders: [] };
    }
    const folders = [];
    const names = sub ? ['.'] : (await fs.readdir(project.path).catch(() => []))
      .filter(isImagesFolder);
    for (const name of names) {
      const dir = name === '.' ? base : path.join(project.path, name);
      const entries = [];
      for (const entry of await fs.readdir(dir).catch(() => [])) {
        if (entry.startsWith('.')) continue;
        const full = path.join(dir, entry);
        const stat = await fs.stat(full).catch(() => null);
        if (!stat) continue;
        const relDir = path.relative(project.path, dir);
        if (stat.isDirectory()) {
          entries.push({ name: entry, dir: true,
                         sub: path.join(relDir === '.' ? '' : relDir, entry),
                         path: `${project.folder}/${path.relative(project.path, full)}` });
        } else if (/\.(jpe?g|png|gif|webp)$/i.test(entry)) {
          entries.push({ name: entry, dir: false,
                         sub: relDir === '.' ? (sub ?? '') : relDir,
                         path: `${project.folder}/${path.relative(project.path, full)}` });
        }
      }
      if (entries.length) {
        folders.push({ name: name === '.' ? path.basename(base) : name,
                       sub: name === '.' ? (sub ?? '') : name, entries });
      }
    }
    return { folders };
  }

  private async filesFor(project: ScannedProject, sub: string) {
    // Lazy, one folder at a time — a whole-tree walk is an SMB stall.
    const dir = sub ? path.join(project.path, sub) : project.path;
    if (sub && !path.resolve(dir).startsWith(project.path + path.sep)) {
      return { entries: [] };
    }
    const entries = [];
    for (const entry of (await fs.readdir(dir).catch(() => [])).sort()) {
      if (entry.startsWith('.')) continue;
      const full = path.join(dir, entry);
      const stat = await fs.stat(full).catch(() => null);
      if (!stat) continue;
      if (stat.isDirectory()) {
        entries.push({ name: entry, dir: true,
                       sub: sub ? `${sub}/${entry}` : entry });
      } else {
        entries.push({ name: entry,
                       path: `${project.folder}/${sub ? `${sub}/` : ''}${entry}`,
                       ext: path.extname(entry).slice(1).toLowerCase(),
                       bytes: stat.size });
      }
    }
    return { entries };
  }

  private async sceneDetails(rel: string) {
    // Addressed BY FILE — a scene it can be asked about has been cut by
    // definition, so there is deliberately no hasDisc here.
    const resolved = this.resolveLibraryPath(rel);
    const name = path.basename(rel).replace(/\.[^.]+$/, '');
    const projectFolder = rel.split('/')[0] ?? '';
    const found = this.project(projectFolder);
    const stat = resolved ? await fs.stat(resolved).catch(() => null) : null;
    const masterPath = rel.replace(/\.mp4$/i, '.mkv');
    const master = this.resolveLibraryPath(masterPath);
    const breakdown = found?.payload.breakdown.find(b =>
      name.toLowerCase().includes(`scene ${b.number}`)) ?? null;
    return {
      name,
      bytes: stat?.size ?? 0,
      project: found?.payload.title ?? projectFolder,
      projectKey: found?.payload.key ?? projectFolder,
      favourite: found?.payload.scenes.find(s => s.name === name)?.favourite ?? false,
      kind: 'scene',
      breakdown,
      hasMP4: stat != null,
      hasMaster: master ? (await fs.stat(master).catch(() => null)) != null : false,
      mp4Path: rel,
      masterPath,
    };
  }

  /** Takes what the thing IS — a NAME — and looks it up: faces live in
   *  <root>/_DVD Stash/Performers as slugged filenames ("Lela Star" →
   *  lela-star.jpg), outside any project, so no path resolver applies.
   *  The one resolver serves /headshot AND answers hasHeadshot. */
  private async headshotFile(name: string): Promise<string | null> {
    const slug = name.toLowerCase().normalize('NFD')
      .replace(/[̀-ͯ]/g, '')
      .replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
    if (!slug) return null;
    for (const root of this.options.roots) {
      for (const ext of ['jpg', 'jpeg', 'png', 'webp']) {
        const face = path.join(root, '_DVD Stash', 'Performers', `${slug}.${ext}`);
        if (await fs.stat(face).then(s => s.isFile()).catch(() => false)) return face;
      }
    }
    return null;
  }

  private async performersPayload() {
    const films = new Map<string, number>();
    for (const p of this.payloads) {
      for (const name of p.cast) films.set(name, (films.get(name) ?? 0) + 1);
    }
    const listed = this.preferred.length
      ? this.preferred.filter(n => films.has(n))
      : [...films.keys()];
    const performers = [];
    for (const name of listed) {
      performers.push({
        name, films: films.get(name) ?? 0,
        // One stat per performer per call — this is one route call, not a
        // render loop, and the resolver is the same one /headshot serves.
        hasHeadshot: await this.headshotFile(name) !== null,
      });
    }
    return { performers };
  }

  private favoritesPayload(page: number) {
    // An item is here for ONE of the two reasons — hearted, or credited to a
    // favourite. An item with neither cannot come out of /favorites.
    const items = [];
    for (const p of this.payloads) {
      for (const s of p.scenes) {
        if (!s.favourite && !s.favouriteVia) continue;
        items.push({
          name: s.name, path: s.path,
          project: p.title, projectKey: p.key,
          starred: s.favourite,
          via: s.favourite ? null : s.favouriteVia,
          stream: s.stream,
        });
      }
    }
    const pageSize = 30;
    return {
      items: items.slice(page * pageSize, (page + 1) * pageSize),
      page,
      pageCount: Math.max(1, Math.ceil(items.length / pageSize)),
      total: items.length,
    };
  }

  private queuePayload() {
    // The backlog is DERIVED, recomputed from what is on disk — it is not a
    // list with removable items.
    const owing = this.payloads.filter(p => p.awaitingExport);
    return {
      jobs: this.queue.list(),
      backlog: owing.length,
      backlogMasters: owing.reduce((n, p) => n + p.masters, 0),
      backlogNames: owing.map(p => p.title).slice(0, 10),
    };
  }

  private noticesPayload() {
    const notices = [];
    for (const p of this.payloads) {
      if (p.noBreakdown && p.scenes.length === 0 && p.breakdown.length === 0) {
        notices.push({ kind: 'metadata', title: 'Metadata needs you',
                       advice: 'Run Find Metadata', project: p.title, key: p.key });
      }
      if (p.awaitingExport) {
        notices.push({ kind: 'encode', title: 'Waiting on an encode',
                       advice: 'Encode All', project: p.title, key: p.key });
      }
    }
    return { notices };
  }

  private async streamVideo(req: http.IncomingMessage, res: http.ServerResponse, rel: string) {
    const resolved = this.resolveLibraryPath(rel);
    const stat = resolved ? await fs.stat(resolved).catch(() => null) : null;
    if (!resolved || !stat?.isFile()) {
      res.writeHead(404); return res.end();
    }
    // Range requests, 4 MB at a time — players stream, nothing downloads up
    // front.
    const CHUNK = 4 * 1024 * 1024;
    const range = /bytes=(\d+)-(\d*)/.exec(req.headers.range ?? '');
    const start = range ? Number(range[1]) : 0;
    const end = Math.min(range?.[2] ? Number(range[2]) : start + CHUNK - 1, stat.size - 1);
    const mimes: Record<string, string> = {
      '.mp4': 'video/mp4', '.m4v': 'video/mp4', '.mov': 'video/quicktime',
      '.mkv': 'video/x-matroska',
    };
    res.writeHead(range ? 206 : 200, {
      'Content-Type': mimes[path.extname(resolved).toLowerCase()] ?? 'application/octet-stream',
      'Accept-Ranges': 'bytes',
      'Content-Length': end - start + 1,
      ...(range ? { 'Content-Range': `bytes ${start}-${end}/${stat.size}` } : {}),
    });
    createReadStream(resolved, { start, end }).pipe(res);
  }

  // One decode per still even under a burst — a page render asks for every
  // scene at once, and 13 concurrent ffmpegs against an SMB share is a
  // stampede. The memo makes the burst wait on the first decode.
  private stills = new Map<string, Promise<void>>();

  private async ensureStill(source: string, still: string) {
    if (await fs.stat(still).then(s => s.size > 500).catch(() => false)) return;
    const pending = this.stills.get(still) ?? (async () => {
      await fs.mkdir(path.dirname(still), { recursive: true });
      const run = this.options.runner ?? spawnRunner;
      // 45 s in for a real frame past any title card; a scene shorter than
      // that falls back to its opening seconds.
      for (const seek of ['45', '2']) {
        await run('ffmpeg', ['-hide_banner', '-y', '-ss', seek, '-i', source,
                             '-frames:v', '1', '-vf', 'scale=480:-2', still]);
        if (await fs.stat(still).then(s => s.size > 500).catch(() => false)) return;
        await fs.rm(still, { force: true });
      }
    })();
    this.stills.set(still, pending);
    try { await pending; } finally { this.stills.delete(still); }
  }

  private async sendFile(res: http.ServerResponse, file: string) {
    const stat = await fs.stat(file).catch(() => null);
    // The 404 must not be cacheable — a browser that heuristic-caches one
    // keeps a cover broken long after the server can serve it.
    if (!stat?.isFile()) {
      res.writeHead(404, { 'Cache-Control': 'no-store' });
      return res.end();
    }
    const types: Record<string, string> = {
      '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.png': 'image/png',
      '.gif': 'image/gif', '.webp': 'image/webp',
    };
    res.writeHead(200, {
      'Content-Type': types[path.extname(file).toLowerCase()] ?? 'application/octet-stream',
      'Content-Length': stat.size,
      // Images may cache briefly — a cover is asked for once per row per
      // render, and a five-minute window still lets fixes land same-session.
      'Cache-Control': 'max-age=300',
    });
    createReadStream(file).pipe(res);
  }
}
