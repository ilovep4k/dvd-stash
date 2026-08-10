// The metadata WRITER, ported from the Mac app's MetadataImport.swift: what
// the engine parses lands as the per-source "### Site" blocks under
// "## Sources" in metadata.md. metadata.ts's parseSources is the CONTRACT —
// what renderSourceSection writes, parseSources must read back identically.
//
// The merge rule is DATA: definitions carry `priority`, release facts fall
// through the sources in that order, and the year leads with the
// credits-capable source — it parses the year out of its title heading where
// the others infer one from a full release date.

import type { SourceRecord } from './metadata.js';
import type { ScrapedMovie, ScraperDefinition } from './scraper.js';

/** One site's answers as a record, ready to render. */
export function sourceRecord(meta: ScrapedMovie, definition: ScraperDefinition,
  sourceURL?: string): SourceRecord {
  const fields: Record<string, string> = { ...meta.fields };
  if (meta.title) fields['Title'] = meta.title;
  if (meta.year > 0) fields['Year'] = String(meta.year);
  if (meta.studio) fields['Studio'] = meta.studio;
  if (sourceURL) fields['Source'] = sourceURL;
  return {
    name: definition.name,
    fields,
    // ponytail: the Mac reorders cast by favourite performers (preferOrder);
    // file order here until the favourites list exists on this side.
    cast: meta.allPerformers.map(p => p.name),
    scenes: meta.scenes.map(scene => ({
      number: scene.number,
      title: scene.title ?? '',
      performers: scene.performers?.join(', ') ?? scene.detail ?? scene.femalePerformer,
      minutes: scene.minutes ?? 0,
      ...(scene.startsBefore !== undefined ? { startsBefore: scene.startsBefore } : {}),
    })),
  };
}

/** One source's own answers as markdown lines, in the shape parseSources
 *  reads back — that parser is the contract now. */
export function renderSourceSection(record: SourceRecord): string[] {
  const lines = [`### ${record.name}`];
  // Stable field order: identity first, provenance last.
  const ordered = ['Title', 'Year', 'Released', 'Production Year', 'Runtime',
    'Studio', 'Distributor', 'Director', 'SKU', 'UPC',
    'Discs', 'Rating', 'Categories', 'Features', 'Description'];
  for (const label of ordered) {
    const value = record.fields[label];
    if (value) lines.push(`- ${label}: ${value}`);
  }
  // Anything the definition collected beyond the known labels still lands —
  // a new site's extra fact must not need a code change here.
  for (const label of Object.keys(record.fields).sort()) {
    if (ordered.includes(label) || label === 'Source') continue;
    const value = record.fields[label];
    if (value) lines.push(`- ${label}: ${value}`);
  }
  if (record.cast.length) {
    lines.push('- Cast: ' + record.cast.join('; '));
  }
  if (record.scenes.length) {
    lines.push('- Scenes:');
    for (const scene of record.scenes) {
      let bits = `  - Scene ${scene.number}`;
      if (scene.title) bits += `: ${scene.title}`;
      if (scene.performers) bits += ` — ${scene.performers}`;
      if (scene.minutes > 0) bits += ` (${scene.minutes} min)`;
      if (scene.startsBefore !== undefined) bits += ` [starts<=${scene.startsBefore}s]`;
      lines.push(bits);
    }
  }
  const source = record.fields['Source'];
  if (source) lines.push(`- Source: ${source}`);
  return lines.length > 1 ? lines : [];
}

/** Add or replace one source's section under "## Sources". Replace, not
 *  append: re-importing a page should update what that source says, not
 *  stack a second copy. Every other source's section stays byte-for-byte. */
export function upsertSourceSection(text: string, name: string, block: string[]): string {
  if (!block.length) return text;
  const body = text.endsWith('\n') ? text : text + '\n';
  const rendered = block.join('\n') + '\n';
  const heading = body.indexOf('\n## Sources\n');
  if (heading < 0) return body + '\n## Sources\n' + rendered;
  const headingEnd = heading + '\n## Sources\n'.length;
  const tail = body.slice(headingEnd);
  const nextHeading = tail.indexOf('\n## ');
  const section = nextHeading >= 0 ? tail.slice(0, nextHeading) + '\n' : tail;
  const remainder = nextHeading >= 0 ? tail.slice(nextHeading) : '';
  // Split at line-leading "### ": part 0 is any preamble, every other part is
  // one source's block. Drop only this source's old block; the rest keep
  // their bytes.
  const parts: string[] = [''];
  for (const line of section.split('\n')) {
    if (line.startsWith('### ')) parts.push(line + '\n');
    else parts[parts.length - 1] += line + '\n';
  }
  const kept = parts.filter(part =>
    part.trim() !== '' && !part.startsWith(`### ${name}\n`));
  let rebuilt = kept.join('');
  while (rebuilt.endsWith('\n\n')) rebuilt = rebuilt.slice(0, -1);
  return body.slice(0, heading) + '\n## Sources\n' + rebuilt + rendered + remainder;
}

/** Definition name → priority, for renderFreshMetadata's ranking. */
export function definitionOrder(definitions: ScraperDefinition[]): Record<string, number> {
  const order: Record<string, number> = {};
  for (const d of definitions) order[d.name] = d.priority ?? Infinity;
  return order;
}

/** The merged best answer, rendered once for a project with no metadata.md
 *  yet. Release facts fall through the sources in definition priority order;
 *  the year leads with the credits source. */
export function renderFreshMetadata(title: string, records: SourceRecord[],
  order: Record<string, number>, creditsName?: string | null): string {
  const rank = (r: SourceRecord) => order[r.name] ?? Infinity;
  const ranked = [...records].sort((a, b) =>
    rank(a) - rank(b) || a.name.localeCompare(b.name));
  const yearRanked = [...ranked].sort((a, b) =>
    (a.name === creditsName ? 0 : 1) - (b.name === creditsName ? 0 : 1));
  const pick = (label: string, list: SourceRecord[]): string | undefined =>
    list.map(r => r.fields[label]).find(v => v);

  const lines = [`# ${title}`, '', '## Release', `- Title: ${title}`];
  const sourceTitle = pick('Title', ranked);
  if (sourceTitle && sourceTitle !== title) lines.push(`- Source Title: ${sourceTitle}`);
  const year = pick('Year', yearRanked);
  if (year) lines.push(`- Year: ${year}`);
  for (const label of ['Format', 'Studio', 'Distributor', 'Released', 'Runtime',
    'SKU', 'Discs', 'UPC', 'Director']) {
    const value = pick(label, ranked);
    if (value) lines.push(`- ${label}: ${value}`);
  }
  const categories = pick('Categories', ranked);
  if (categories) lines.push('', '## Classification', `- Category: ${categories}`);
  const cast = ranked.find(r => r.cast.length)?.cast;
  if (cast) lines.push('', '## Cast', ...cast.map(name => `- ${name}`));
  lines.push('', '## Sources');
  for (const record of ranked) lines.push(...renderSourceSection(record));
  return lines.join('\n') + '\n';
}

/** `<link rel="canonical">` or og:url, either attribute order — recovers the
 *  URL a file save threw away. */
export function canonicalURL(html: string): string | null {
  const patterns = [
    /<link[^>]+rel=["']canonical["'][^>]+href=["']([^"']+)["']/i,
    /<link[^>]+href=["']([^"']+)["'][^>]+rel=["']canonical["']/i,
    /property=["']og:url["'][^>]+content=["']([^"']+)["']/i,
    /content=["']([^"']+)["'][^>]+property=["']og:url["']/i,
  ];
  for (const pattern of patterns) {
    const match = pattern.exec(html);
    if (!match) continue;
    try {
      const url = new URL(match[1]);
      if (url.hostname) return url.href;
    } catch { /* keep looking */ }
  }
  return null;
}
