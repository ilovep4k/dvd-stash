// Scraper plugin installs from a GitHub repo folder, ported from the Mac
// app's ScraperPluginManager.swift. Data files only: a plugin is selectors
// and regexes, so installing one from the internet can misparse a page but
// can't run code. The listing's git blob sha doubles as the update check —
// no index file, no version numbers to forget to bump.

import { createHash } from 'node:crypto';
import { decodeDefinition } from './scraper.js';
import type { ScraperDefinition } from './scraper.js';

export interface AvailablePlugin {
  file: string;
  downloadURL: string;
  /** Git blob sha from the listing — compared against the installed file's
   *  own blob sha to say "update available" without a version key. */
  sha: string;
  size: number;
  /** Decoded from the definition itself, for display. */
  name?: string;
  summary?: string;
  state: 'notInstalled' | 'installed' | 'updateAvailable';
}

/** The GitHub contents-API URL for whatever shape the user pasted:
 *  "owner/repo", a repo URL, a /tree/branch/folder URL, or an api URL
 *  already. The folder defaults to "scrapers". */
export function contentsAPI(source: string): string | null {
  const trimmed = source.trim();
  if (!trimmed) return null;
  if (trimmed.includes('api.github.com')) {
    try { new URL(trimmed); return trimmed; } catch { return null; }
  }
  let path = trimmed;
  for (const prefix of ['https://', 'http://']) {
    if (path.startsWith(prefix)) path = path.slice(prefix.length);
  }
  if (path.startsWith('github.com/')) path = path.slice('github.com/'.length);
  const parts = path.split('/').filter(Boolean);
  if (parts.length < 2) return null;
  const [owner, repo] = parts;
  let api = `https://api.github.com/repos/${owner}/${repo}/contents/`;
  if (parts.length >= 4 && parts[2] === 'tree') {
    // github.com/o/r/tree/<branch>/<folder...>
    const branch = parts[3];
    const folder = parts.slice(4).join('/');
    api += (folder || 'scrapers') + `?ref=${branch}`;
  } else {
    api += 'scrapers';
  }
  return api;
}

/** Git's blob sha: sha1("blob <len>\0" + content). It is what the contents
 *  API reports per file, so computing it locally answers "update available?"
 *  with no version bookkeeping at all. */
export function blobSHA(data: string | Uint8Array): string {
  const body = typeof data === 'string' ? Buffer.from(data, 'utf8') : Buffer.from(data);
  return createHash('sha1')
    .update(Buffer.concat([Buffer.from(`blob ${body.length}\0`, 'utf8'), body]))
    .digest('hex');
}

export function installedState(local: string | Uint8Array | null,
  remoteSHA: string): AvailablePlugin['state'] {
  if (local === null) return 'notInstalled';
  return blobSHA(local) === remoteSHA ? 'installed' : 'updateAvailable';
}

/** Validate BEFORE landing: the SAME decoder the engine's disk loading uses,
 *  so install validation and loading can never disagree. Throws with its
 *  reason — a file that looks installed and does nothing is the failure this
 *  exists to prevent. */
export function validateInstall(text: string, filename: string): ScraperDefinition {
  const { definition, reason } = decodeDefinition(text, filename);
  if (!definition) {
    throw new Error(`Refused to install: ${reason ?? `${filename} is not a scraper definition`}`);
  }
  return definition;
}

interface ListingEntry {
  name: string;
  sha: string;
  size: number;
  download_url?: string | null;
  type: string;
}

const PLUGIN_EXTENSIONS = new Set(['json', 'yml', 'yaml']);

/** The plugins a source folder offers, each with its installed state. Every
 *  definition is fetched and decoded so the list can show what a plugin IS.
 *  Network rides an injectable fetch; installed files ride a reader callback. */
export async function listAvailable(
  source: string,
  fetchImpl: typeof fetch,
  readInstalled: (file: string) => string | Uint8Array | null,
): Promise<AvailablePlugin[]> {
  const api = contentsAPI(source);
  if (!api) {
    throw new Error(source.trim()
      ? `Could not read "${source}" as a GitHub repo or folder URL.`
      : 'No plugin source set.');
  }
  const response = await fetchImpl(api, {
    headers: { Accept: 'application/vnd.github+json' },
  });
  if (response.status !== 200) {
    throw new Error(`Could not list the plugin folder: HTTP ${response.status}`);
  }
  let entries: ListingEntry[];
  try {
    entries = await response.json() as ListingEntry[];
    if (!Array.isArray(entries)) throw new Error('not an array');
  } catch {
    throw new Error('Could not list the plugin folder: the listing would not decode');
  }
  const plugins: AvailablePlugin[] = [];
  for (const entry of entries) {
    const ext = (entry.name.split('.').pop() ?? '').toLowerCase();
    if (entry.type !== 'file' || !PLUGIN_EXTENSIONS.has(ext)
      || entry.name === 'index.json' || !entry.download_url) continue;
    const plugin: AvailablePlugin = {
      file: entry.name,
      downloadURL: entry.download_url,
      sha: entry.sha,
      size: entry.size,
      state: installedState(readInstalled(entry.name), entry.sha),
    };
    // Small files; fetching each lets the list say what a plugin is FOR.
    // A fetch that fails still lists the file.
    try {
      const file = await fetchImpl(entry.download_url);
      if (file.status === 200) {
        const { definition } = decodeDefinition(await file.text(), entry.name);
        if (definition) {
          plugin.name = definition.name;
          if (definition.summary) plugin.summary = definition.summary;
        }
      }
    } catch { /* still listed */ }
    plugins.push(plugin);
  }
  return plugins.sort((a, b) => a.file.localeCompare(b.file));
}

/** Download one plugin and validate it. Returns the file body to write plus
 *  the decoded definition; throws (with the decode reason) on a bad one. */
export async function downloadAndValidate(
  plugin: Pick<AvailablePlugin, 'file' | 'downloadURL'>,
  fetchImpl: typeof fetch,
): Promise<{ text: string; definition: ScraperDefinition }> {
  const response = await fetchImpl(plugin.downloadURL);
  const text = response.status === 200 ? await response.text() : '';
  if (!text) throw new Error(`download failed for ${plugin.file}`);
  return { text, definition: validateInstall(text, plugin.file) };
}
