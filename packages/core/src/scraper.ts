// Declarative site scrapers, ported from the Mac app's ScraperEngine.swift +
// StashScraperImport.swift. The app ships the ENGINE; each site's knowledge
// lives in a data file under scrapers/ (JSON natively, Stash CommunityScrapers
// YAML via the importer). A definition is selectors and regexes — a bad one
// can misparse a page but can't run code.
//
// The Swift selfTests are the spec; scraper.test.ts pins the same traps:
// commas REMOVED from queries (escaping preserves the zero results), both
// shapes of a results page (server-sent and DataTables' sorting_1 decoration),
// the whole-cell year beating an embedded one ("Studio 2069"), the person
// page's div-vs-p biodata and pretty-printed labels, "No data" as an absence.

import { parseHTML, serialize } from './html.js';
import type { HElement } from './html.js';
import { evaluate, stringValue } from './xpath.js';
import type { XNode } from './xpath.js';
import { parseYAML, YNode } from './yaml.js';

// ---------------------------------------------------------------------------
// Definition types (ScraperDefinition and friends)

export interface FieldStep { regex?: string; with?: string }
export interface Field { xpath: string; postProcess?: FieldStep[] }

export interface BrowserSpec {
  searchURL?: string;
  gateURL?: string;
  gateClickSelector?: string;
  /** Regex on the URL path: this page is a DVD's own, not a search page. */
  productPath?: string;
  resultLinkSelector?: string;
}

export interface CastSpec {
  rows: string;
  name: string;
  headshot?: string;
  person?: string;
  maleMarkers?: string[];
  /** A row matching NEITHER list is unknown, not female — settled by who
   *  leads a scene breakdown. */
  femaleMarkers?: string[];
}

export interface SceneSpec {
  rows: string;
  number: string;
  performers: string;
  title?: string;
  minutes?: string;
  /** Upper bound on where the scene starts, in SECONDS. */
  startsBefore?: string;
}

export interface ArtworkSpec { front?: Field[]; back?: Field[] }

export interface MovieSpec {
  title?: Field;
  year?: Field;
  studio?: Field[];          // tried in order, first non-empty wins
  cast?: CastSpec;
  scenes?: SceneSpec;
  fields?: Record<string, Field>;
  artwork?: ArtworkSpec;
}

export interface SearchSpec {
  url: string;
  /** Applied to the raw title BEFORE encoding — a site's measured search
   *  quirks live here as data. */
  queryTransforms?: FieldStep[];
  /** Any of these in the page (case-insensitive) means results rendered. */
  readyMarkers?: string[];
  rows: string;
  title: string;
  href?: string;
  year?: string;
}

export interface PersonSpec {
  name?: Field;
  headshot?: Field;
  facts?: {
    labels: string;
    value: string;
    /** Values that mean the site has no answer — absences, not facts. */
    absentMarkers?: string[];
  };
  credits?: {
    rows: string;
    title: string;
    href?: string;
    year?: string;
    distributor?: string;
    notes?: string;
  };
}

export interface ScraperDefinition {
  name: string;
  /** Hosts this definition claims, matched as suffixes ("iafd.com"). */
  hosts: string[];
  searchURL?: string;
  landingURL?: string;
  movie?: MovieSpec;
  /** Order in an automatic run — lower first; absent sorts last. */
  priority?: number;
  search?: SearchSpec;
  person?: PersonSpec;
  slug?: string;
  icon?: string;
  summary?: string;
  missingNote?: string;
  browser?: BrowserSpec;
}

export function effectiveSlug(d: ScraperDefinition): string {
  return d.slug ?? d.name.toLowerCase().replace(/[^\p{L}\p{N}]/gu, '');
}

/** Is this URL a DVD's own page rather than a search or browse page? */
export function isProductPage(d: ScraperDefinition, url: string): boolean {
  const pattern = d.browser?.productPath;
  if (!pattern) return true;
  let path: string;
  try { path = new URL(url).pathname; } catch { return false; }
  try { return new RegExp(pattern, 'i').test(path); } catch { return false; }
}

// ---------------------------------------------------------------------------
// Parse results

export interface ScrapedPerformer {
  name: string;
  female: boolean;
  headshot?: string;
  /** The performer's own page, when the row links one. */
  personURL?: string;
}

export interface ScrapedScene {
  number: number;
  /** The woman credited first — what a rip is named from. */
  femalePerformer: string;
  /** The row as written, men included, for the reader. */
  detail?: string;
  title?: string;
  minutes?: number;
  startsBefore?: number;
  /** The women on the row; absent when none are confirmed female. */
  performers?: string[];
}

export interface ScrapedMovie {
  title: string;
  year: number;
  studio?: string;
  scenes: ScrapedScene[];
  allPerformers: ScrapedPerformer[];
  sourceURL: string;
  fields: Record<string, string>;
  scraperName: string;
}

export interface ScraperSearchResult { title: string; year?: number; url: string }

/** One performer's page: facts in page order, credits, picture. */
export interface ScrapedPerson {
  name: string;
  headshot?: string;
  facts: { label: string; value: string }[];
  credits: {
    title: string;
    year?: number;
    distributor?: string;
    notes?: string;
    url?: string;
  }[];
}

export function personFact(person: ScrapedPerson, label: string): string | undefined {
  return person.facts.find(f => f.label.toLowerCase() === label.toLowerCase())?.value;
}

// ---------------------------------------------------------------------------
// Decoding — the ONE decoder for both formats, shared by disk loading and
// install validation, so the two can never disagree.

export function decodeDefinition(text: string, filename: string):
  { definition: ScraperDefinition | null; reason: string | null } {
  const ext = (filename.split('.').pop() ?? '').toLowerCase();
  if (ext === 'json') {
    try {
      const raw = JSON.parse(text) as unknown;
      const why = validate(raw);
      if (why) return { definition: null, reason: `${filename}: ${why}` };
      return { definition: raw as ScraperDefinition, reason: null };
    } catch (error) {
      return { definition: null, reason: `${filename}: ${(error as Error).message}` };
    }
  }
  return stashDefinition(text);
}

function validate(raw: unknown): string | null {
  if (typeof raw !== 'object' || raw === null) return 'not a definition object';
  const d = raw as Record<string, unknown>;
  if (typeof d.name !== 'string' || !d.name) return 'no name';
  if (!Array.isArray(d.hosts) || d.hosts.some(h => typeof h !== 'string')) return 'no hosts';
  return null;
}

/** The definition claiming a URL's host (suffix match). */
export function definitionFor(url: string, definitions: ScraperDefinition[]):
  ScraperDefinition | undefined {
  let host: string;
  try { host = new URL(url).hostname.toLowerCase(); } catch { return undefined; }
  return definitions.find(d => d.hosts.some(h => host === h || host.endsWith('.' + h)));
}

/** Which definition claims a page SAVED TO DISK, where no URL survives: the
 *  definition whose hosts appear most in the markup wins. */
export function definitionForSavedPage(html: string, candidates: ScraperDefinition[]):
  ScraperDefinition | undefined {
  const lowered = html.toLowerCase();
  let best: ScraperDefinition | undefined;
  let bestCount = 0;
  for (const definition of candidates) {
    const count = definition.hosts.reduce(
      (sum, host) => sum + lowered.split(host.toLowerCase()).length - 1, 0);
    if (count > bestCount) { best = definition; bestCount = count; }
  }
  return best;
}

/** The definition the credits lookups should use: it can search AND its movie
 *  page yields scene credits. Capability, never a name. */
export function creditsDefinition(definitions: ScraperDefinition[]):
  ScraperDefinition | undefined {
  return definitions
    .filter(d => d.search && d.movie?.scenes)
    .sort((a, b) => (a.priority ?? Infinity) - (b.priority ?? Infinity)
      || a.name.localeCompare(b.name))[0];
}

// ---------------------------------------------------------------------------
// Query building

function regexOrNull(pattern: string, flags: string): RegExp | null {
  try { return new RegExp(pattern, flags); } catch {
    try { return new RegExp(pattern, flags.replace('u', '')); } catch { return null; }
  }
}

/** The search title with queryTransforms applied and percent-encoded — the
 *  ONE place a site's measured search quirks turn into a URL query. */
export function transformedQuery(title: string, definition: ScraperDefinition): string {
  let value = title;
  for (const step of definition.search?.queryTransforms ?? []) {
    if (!step.regex) continue;
    const regex = regexOrNull(step.regex, 'gu');
    if (!regex) continue;
    value = value.replace(regex, step.with ?? '');
  }
  value = value.replace(/\s+/g, ' ').trim();
  // Query delimiters can never reach the URL raw — Swift's allowed set is
  // .urlQueryAllowed minus "&=+?;,#"; encodeURIComponent matches it after
  // restoring the four characters it over-encodes.
  return encodeURIComponent(value)
    .replace(/%24/g, '$').replace(/%3A/gi, ':')
    .replace(/%40/g, '@').replace(/%2F/gi, '/');
}

/** The full search URL for a title, or null when the definition can't search. */
export function searchURL(title: string, definition: ScraperDefinition): string | null {
  const spec = definition.search;
  if (!spec) return null;
  const url = spec.url.replace('{query}', transformedQuery(title, definition));
  try { new URL(url); } catch { return null; }
  return url;
}

/** Has this search page finished rendering? Only a marker from the spec can
 *  answer; no markers means "any HTML counts". */
export function searchIsReady(html: string, spec: SearchSpec): boolean {
  if (!spec.readyMarkers?.length) return true;
  const lowered = html.toLowerCase();
  return spec.readyMarkers.some(marker => lowered.includes(marker.toLowerCase()));
}

// ---------------------------------------------------------------------------
// XPath helpers (the engine's private trio)

function nodesIn(xpath: string, node: XNode): XNode[] {
  try { return evaluate(xpath, node); } catch { return []; }
}

function textIn(xpath: string, node: XNode): string | undefined {
  for (const n of nodesIn(xpath, node)) {
    const value = stringValue(n).trim();
    if (value) return value;
  }
  return undefined;
}

function firstField(spec: Field, document: HElement): string | undefined {
  let value = textIn(spec.xpath, document);
  if (value === undefined) return undefined;
  for (const step of spec.postProcess ?? []) {
    if (!step.regex) continue;
    const regex = regexOrNull(step.regex, 'gsu');
    if (!regex) continue;
    value = value.replace(regex, step.with ?? '').trim();
  }
  return value;
}

export function squashed(s: string): string {
  return s.replace(/\s+/g, ' ').trim();
}

/** A relative link opens nothing and fails silently — resolve every href
 *  against the page before it leaves the engine. */
export function absolute(href: string, base: string | undefined): string {
  const trimmed = href.trim();
  if (trimmed.toLowerCase().startsWith('http')) return trimmed;
  if (!base) return trimmed;
  try { return new URL(trimmed, base).href; } catch { return trimmed; }
}

/** The first standalone 4-digit year in the named cell(s). A cell that IS a
 *  year wins over one that merely CONTAINS a year — with a loose "./td" the
 *  title cell ("Studio 2069") comes first and would otherwise be read as the
 *  release year. */
function yearIn(xpath: string | undefined, row: XNode): number | undefined {
  if (!xpath) return undefined;
  let embedded: number | undefined;
  for (const node of nodesIn(xpath, row)) {
    const value = stringValue(node).trim();
    if (/^(19|20)\d{2}$/.test(value)) return parseInt(value, 10);
    if (embedded === undefined) {
      const match = /\b(19|20)\d{2}\b/.exec(value);
      if (match) embedded = parseInt(match[0], 10);
    }
  }
  return embedded;
}

// ---------------------------------------------------------------------------
// Search results

export function parseSearch(html: string, definition: ScraperDefinition,
  base?: string): ScraperSearchResult[] {
  const spec = definition.search;
  if (!spec) return [];
  const document = parseHTML(html);
  const results: ScraperSearchResult[] = [];
  const seen = new Set<string>();
  for (const row of nodesIn(spec.rows, document)) {
    const rawTitle = textIn(spec.title, row);
    if (!rawTitle) continue;
    const title = squashed(rawTitle);
    if (!title) continue;
    const href = spec.href ? textIn(spec.href, row) : undefined;
    const url = href ? absolute(href, base ?? spec.url) : '';
    if (!seen.has(url || title)) {
      seen.add(url || title);
      const year = yearIn(spec.year, row);
      results.push(year === undefined ? { title, url } : { title, year, url });
    }
  }
  return results;
}

// ---------------------------------------------------------------------------
// Movie pages

/** Scrape a movie page. Throws when the page yields no title. */
export function parseMovie(html: string, url: string,
  definition: ScraperDefinition): ScrapedMovie | null {
  const spec = definition.movie;
  if (!spec) return null;
  const document = parseHTML(html);

  const title = spec.title ? (firstField(spec.title, document) ?? '') : '';
  const yearText = spec.year ? firstField(spec.year, document) : undefined;
  const year = yearText !== undefined && /^\d+$/.test(yearText) ? parseInt(yearText, 10) : 0;
  const studio = (spec.studio ?? [])
    .map(f => firstField(f, document))
    .find(v => v !== undefined && v !== '');
  if (!title) throw new Error('Could not parse the page: no title matched');

  const cast: ScrapedPerformer[] = [];
  const unknownGender = new Set<string>();
  if (spec.cast) {
    const castSpec = spec.cast;
    for (const row of nodesIn(castSpec.rows, document)) {
      const name = textIn(castSpec.name, row);
      if (!name || cast.some(p => p.name === name)) continue;
      const markup = serialize(row.kind === 'attr' ? row.owner : row).toLowerCase();
      const marked = (markers?: string[]) =>
        (markers ?? []).some(m => markup.includes(m.toLowerCase()));
      const male = marked(castSpec.maleMarkers);
      if (!male && !marked(castSpec.femaleMarkers) && castSpec.femaleMarkers) {
        unknownGender.add(name);
      }
      const headshot = castSpec.headshot ? textIn(castSpec.headshot, row) : undefined;
      const personHref = castSpec.person ? textIn(castSpec.person, row) : undefined;
      const performer: ScrapedPerformer = { name, female: !male };
      if (headshot) performer.headshot = headshot;
      if (personHref) performer.personURL = absolute(personHref, url);
      cast.push(performer);
    }
  }
  // Unknowns still count as female for the scene heuristic (the woman is
  // credited first either way); they get settled afterwards.
  const females = new Set(cast.filter(p => p.female).map(p => p.name));

  const scenes: ScrapedScene[] = [];
  if (spec.scenes) {
    const sceneSpec = spec.scenes;
    let sequence = 0;
    for (const row of nodesIn(sceneSpec.rows, document)) {
      const numberText = textIn(sceneSpec.number, row);
      const names = textIn(sceneSpec.performers, row);
      if (numberText === undefined || names === undefined) continue;
      sequence += 1;
      // Labels are not always "Scene N" — a trailing "Bonus" row is a real
      // scene; fall back to the row's position.
      const digits = numberText.replace(/\D/g, '');
      const number = digits ? parseInt(digits, 10) : sequence;
      const people = names.split(',').map(s => s.trim()).filter(Boolean);
      if (!people.length) continue;
      const female = people.find(p => females.has(p)) ?? people[0];
      const minutesText = sceneSpec.minutes ? textIn(sceneSpec.minutes, row) : undefined;
      const minutes = minutesText?.replace(/\D/g, '');
      const startsText = sceneSpec.startsBefore ? textIn(sceneSpec.startsBefore, row) : undefined;
      const starts = startsText?.replace(/\D/g, '');
      const sceneTitle = sceneSpec.title ? textIn(sceneSpec.title, row) : undefined;
      const women = people.filter(p => females.has(p));
      const scene: ScrapedScene = {
        number, femalePerformer: female, detail: people.join(', '),
      };
      if (sceneTitle) scene.title = sceneTitle;
      if (minutes) scene.minutes = parseInt(minutes, 10);
      if (starts) scene.startsBefore = parseInt(starts, 10);
      if (women.length) scene.performers = women;
      scenes.push(scene);
    }
  }

  const extras: Record<string, string> = {};
  for (const [label, field] of Object.entries(spec.fields ?? {})) {
    const value = firstField(field, document);
    if (value) extras[label] = value;
  }

  // Settle the unmarked: leading a scene breakdown proves female; whoever is
  // left stays out of the cast list but keeps their place in allPerformers.
  const sceneLeads = new Set(scenes.map(s => s.femalePerformer));
  const settled = cast.map(p =>
    unknownGender.has(p.name) ? { ...p, female: sceneLeads.has(p.name) } : p);

  return {
    title, year, scenes, allPerformers: settled, sourceURL: url,
    fields: extras, scraperName: definition.name,
    ...(studio ? { studio } : {}),
  };
}

/** Cover URLs off a movie page, resolved absolute. */
export function artworkURLs(html: string, url: string,
  definition: ScraperDefinition): { front?: string; back?: string } {
  const spec = definition.movie?.artwork;
  if (!spec) return {};
  const document = parseHTML(html);
  const pick = (fields?: Field[]): string | undefined => {
    for (const field of fields ?? []) {
      const value = firstField(field, document);
      if (value) return absolute(value, url);
    }
    return undefined;
  };
  const front = pick(spec.front);
  const back = pick(spec.back);
  return { ...(front ? { front } : {}), ...(back ? { back } : {}) };
}

// ---------------------------------------------------------------------------
// Person pages

/** A performer page. null when the page has no name on it — a challenge page
 *  must be refused rather than stored as a performer with no name. */
export function parsePerson(html: string, url: string,
  definition: ScraperDefinition): ScrapedPerson | null {
  const spec = definition.person;
  if (!spec) return null;
  const document = parseHTML(html);

  const rawName = spec.name ? firstField(spec.name, document) : undefined;
  const name = rawName ? squashed(rawName) : '';
  if (!name) return null;

  const facts: { label: string; value: string }[] = [];
  if (spec.facts) {
    const factSpec = spec.facts;
    for (const labelNode of nodesIn(factSpec.labels, document)) {
      // The label can be pretty-printed across lines and the value can be a
      // different ELEMENT than its siblings (a div where every other row is
      // a p) — both cost a whole field when the reading assumes one shape.
      const rawLabel = textIn('.', labelNode);
      const label = rawLabel ? squashed(rawLabel) : '';
      if (!label) continue;
      const rawValue = textIn(factSpec.value, labelNode);
      const value = rawValue ? squashed(rawValue) : '';
      if (!value) continue;
      // "No data" is the site saying it doesn't know: an absence, not a fact.
      if ((factSpec.absentMarkers ?? [])
        .some(m => m.toLowerCase() === value.toLowerCase())) continue;
      facts.push({ label, value });
    }
  }

  const credits: ScrapedPerson['credits'] = [];
  if (spec.credits) {
    const creditSpec = spec.credits;
    for (const row of nodesIn(creditSpec.rows, document)) {
      const rawTitle = textIn(creditSpec.title, row);
      const title = rawTitle ? squashed(rawTitle) : '';
      if (!title) continue;
      const href = creditSpec.href ? textIn(creditSpec.href, row) : undefined;
      const year = yearIn(creditSpec.year, row);
      const distributor = creditSpec.distributor
        ? textIn(creditSpec.distributor, row) : undefined;
      const notes = creditSpec.notes ? textIn(creditSpec.notes, row) : undefined;
      const credit: ScrapedPerson['credits'][number] = { title };
      if (year !== undefined) credit.year = year;
      if (distributor) credit.distributor = squashed(distributor) || undefined;
      if (notes) credit.notes = squashed(notes) || undefined;
      if (href) credit.url = absolute(href, url);
      credits.push(credit);
    }
  }

  const headshot = spec.headshot ? firstField(spec.headshot, document) : undefined;
  return { name, facts, credits, ...(headshot ? { headshot } : {}) };
}

// ---------------------------------------------------------------------------
// Stash CommunityScrapers YAML import — a runtime reader, not a converter, so
// a file from github.com/stashapp/CommunityScrapers works as downloaded.

export function stashDefinition(text: string):
  { definition: ScraperDefinition | null; reason: string | null } {
  const root = parseYAML(text);
  const top = root?.map;
  if (!top) return { definition: null, reason: 'not YAML this reader understands' };
  const name = top.get('name')?.string;
  if (!name) return { definition: null, reason: 'no name:' };

  // Which xPathScraper describes a movie, and which entry point points at it.
  // Stash renamed movie -> group; both spellings are in the wild.
  const scrapers = top.get('xPathScrapers')?.map ?? new Map<string, YNode>();
  const entries = (top.get('groupByURL') ?? top.get('movieByURL'))?.asList ?? [];
  if (!entries.length) {
    return { definition: null, reason: 'no groupByURL/movieByURL — not a movie scraper' };
  }
  for (const entry of entries) {
    const action = entry.get('action')?.string ?? 'scrapeXPath';
    if (action !== 'scrapeXPath') {
      return { definition: null, reason: `action ${action} is not supported` };
    }
  }

  const scraperName = entries.map(e => e.get('scraper')?.string).find(Boolean);
  const body = scraperName ? scrapers.get(scraperName)?.map : undefined;
  const specNode = body ? (body.get('group') ?? body.get('movie')) : undefined;
  if (!scraperName || !body || !specNode?.map) {
    return {
      definition: null,
      reason: `no group:/movie: block in ${scraperName ?? 'the named scraper'}`,
    };
  }
  const spec = new Map(specNode.map);

  // `common:` declares $variables that the selectors below expand.
  const variables = new Map<string, string>();
  for (const [key, value] of body.get('common')?.map ?? new Map<string, YNode>()) {
    if (key.startsWith('$')) variables.set(key, value.string ?? '');
  }

  // Cast comes off the SCENE scraper, not the group one. Measured across
  // CommunityScrapers: not one group/movie block carries Performers — Stash
  // hangs the people on scenes. For a DVD those are the same people.
  if (!spec.get('Performers')) {
    for (const [, other] of scrapers) {
      const scene = other.get('scene')?.map;
      const performers = scene?.get('Performers');
      if (!performers) continue;
      spec.set('Performers', performers);
      for (const [key, value] of other.get('common')?.map ?? new Map<string, YNode>()) {
        if (key.startsWith('$') && !variables.has(key)) variables.set(key, value.string ?? '');
      }
      break;
    }
  }

  const hosts = entries
    .flatMap(e => e.get('url')?.asList ?? [])
    .map(n => n.string)
    .filter((s): s is string => Boolean(s))
    .map(hostFrom)
    .filter((s): s is string => s !== null);
  if (!hosts.length) return { definition: null, reason: 'no url: to claim a host with' };

  const definition: ScraperDefinition = {
    name,
    hosts: [...new Set(hosts)].sort(),
    movie: stashMovieSpec(spec, variables),
  };
  const search = stashSearchURL(top);
  if (search) definition.searchURL = search;
  // Not a Stash key, but Stash ignores keys it doesn't know — so a vendored
  // community file can claim its place in the merge order.
  const priority = top.get('priority')?.string;
  if (priority !== undefined && /^-?\d+$/.test(priority)) {
    definition.priority = parseInt(priority, 10);
  }
  // A driver that clicks through an age gate maps onto the one thing we
  // already do for that: load a page first so the session carries its cookie.
  const click = top.get('driver')?.get('clicks')?.asList[0]?.get('xpath')?.string;
  if (click) definition.landingURL = 'https://' + (definition.hosts[0] ?? '');
  const slug = top.get('slug')?.string;
  if (slug) definition.slug = slug;
  const icon = top.get('icon')?.string;
  if (icon) definition.icon = icon;
  const summary = top.get('summary')?.string;
  if (summary) definition.summary = summary;
  const missingNote = top.get('missingNote')?.string;
  if (missingNote) definition.missingNote = missingNote;
  const browser = top.get('browser')?.map;
  if (browser && browser.size) {
    const b: BrowserSpec = {};
    const searchURLValue = browser.get('searchURL')?.string;
    if (searchURLValue) b.searchURL = searchURLValue;
    const gateURL = browser.get('gateURL')?.string;
    if (gateURL) b.gateURL = gateURL;
    const gateClick = browser.get('gateClickSelector')?.string;
    if (gateClick) b.gateClickSelector = gateClick;
    const productPath = browser.get('productPath')?.string;
    if (productPath) b.productPath = productPath;
    const resultLink = browser.get('resultLinkSelector')?.string;
    if (resultLink) b.resultLinkSelector = resultLink;
    definition.browser = b;
  }
  return { definition, reason: null };
}

/** Stash lists hosts as URL SUBSTRINGS ("adultdvdmarketplace.com/dvd_view");
 *  ours matches host suffixes, so everything from the first slash goes. */
export function hostFrom(urlFragment: string): string | null {
  let s = urlFragment;
  for (const prefix of ['https://', 'http://']) {
    if (s.startsWith(prefix)) s = s.slice(prefix.length);
  }
  const cut = s.split(/[/?]/, 1)[0];
  let host = cut;
  if (host.startsWith('www.')) host = host.slice(4);
  return host.includes('.') ? host.toLowerCase() : null;
}

/** `queryURL: …search={}` becomes `…search={query}`. */
export function stashSearchURL(top: Map<string, YNode>): string | null {
  for (const key of ['groupByName', 'movieByName', 'sceneByName']) {
    const url = top.get(key)?.asList[0]?.get('queryURL')?.string;
    if (url?.includes('{}')) return url.replace('{}', '{query}');
  }
  return null;
}

function stashMovieSpec(spec: Map<string, YNode>, variables: Map<string, string>): MovieSpec {
  const field = (key: string): Field | undefined => {
    const node = spec.get(key);
    return node ? stashField(node, variables) : undefined;
  };
  const extras: Record<string, Field> = {};
  // Everything else worth keeping, under the label this app already uses.
  const mapping: [string, string][] = [
    ['Synopsis', 'Description'], ['Details', 'Description'],
    ['Director', 'Director'], ['Duration', 'Duration'],
    ['FrontImage', 'Front Cover'], ['BackImage', 'Back Cover'],
    ['Code', 'SKU'], ['Date', 'Released'],
    ['Features', 'Features'], ['Categories', 'Category'],
    ['ProductionYear', 'Production Year'],
    ['Discs', 'Discs'], ['UPC', 'UPC'],
    ['NewPrice', 'Lowest New Price'],
    ['UsedPrice', 'Lowest Used Price'],
  ];
  for (const [stash, ours] of mapping) {
    if (!extras[ours]) {
      const found = field(stash);
      if (found) extras[ours] = found;
    }
  }
  const tagsName = spec.get('Tags')?.get('Name');
  if (tagsName) {
    const tags = stashField(tagsName, variables);
    if (tags) extras['Category'] = tags;
  }

  let cast: CastSpec | undefined;
  const performersName = spec.get('Performers')?.get('Name');
  if (performersName) {
    const selector = stashSelector(performersName, variables);
    // Stash's performer selector already resolves to the name nodes, so the
    // row IS the name — "." reads the node's own text.
    if (selector) cast = { rows: selector, name: '.' };
  }

  // Scenes: NOT a standard Stash field — this reads a `Scenes:` block in our
  // own shape so the per-scene timing capability survives the YAML import.
  let scenes: SceneSpec | undefined;
  const block = spec.get('Scenes')?.map;
  if (block) {
    const sel = (key: string) => {
      const node = block.get(key);
      return node ? stashSelector(node, variables) : undefined;
    };
    const rows = sel('rows');
    const number = sel('number');
    const performers = sel('performers');
    if (rows && number && performers) {
      scenes = { rows, number, performers };
      const title = sel('title');
      if (title) scenes.title = title;
      const minutes = sel('minutes');
      if (minutes) scenes.minutes = minutes;
      const startsBefore = sel('startsBefore');
      if (startsBefore) scenes.startsBefore = startsBefore;
    }
  }

  const out: MovieSpec = {};
  const title = field('Name') ?? field('Title');
  if (title) out.title = title;
  // Stash dates are full dates; ours wants the year, and every definition in
  // the wild writes it as four consecutive digits.
  const date = field('Date');
  if (date) {
    out.year = {
      xpath: date.xpath,
      postProcess: [...(date.postProcess ?? []), { regex: '^.*?(\\d{4}).*$', with: '$1' }],
    };
  }
  const studioName = spec.get('Studio')?.get('Name');
  if (studioName) {
    const studio = stashField(studioName, variables);
    if (studio) out.studio = [studio];
  }
  if (cast) out.cast = cast;
  if (scenes) out.scenes = scenes;
  if (Object.keys(extras).length) out.fields = extras;
  return out;
}

function stashField(node: YNode, variables: Map<string, string>): Field | undefined {
  const xpath = stashSelector(node, variables);
  if (!xpath) return undefined;
  const steps = stashSteps(node);
  return steps ? { xpath, postProcess: steps } : { xpath };
}

/** A field is either a bare selector string or `{selector:, postProcess:}`. */
function stashSelector(node: YNode, variables: Map<string, string>): string | undefined {
  let xpath = node.string ?? node.get('selector')?.string;
  if (!xpath) return undefined;
  for (const [name, value] of variables) {
    xpath = xpath.split(name).join(value);
  }
  return xpath;
}

/** Only `replace` translates — it is ours exactly. parseDate is dropped
 *  deliberately: the one thing this app wants from a date is the year. */
function stashSteps(node: YNode): FieldStep[] | undefined {
  const post = node.get('postProcess')?.asList ?? [];
  const out: FieldStep[] = [];
  for (const step of post) {
    for (const pair of step.get('replace')?.asList ?? []) {
      const regex = pair.get('regex')?.string;
      if (regex === undefined) continue;
      out.push({ regex, with: pair.get('with')?.string ?? '' });
    }
  }
  return out.length ? out : undefined;
}
