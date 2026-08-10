// Ported from MetadataImport.selfTest. The round trip is the point: what
// renderSourceSection writes, metadata.ts's parseSources must read back
// identically — that parser is the contract, not any site.

import test from 'node:test';
import assert from 'node:assert/strict';
import { parseSources } from './metadata.js';
import type { SourceRecord } from './metadata.js';
import {
  renderSourceSection, upsertSourceSection, renderFreshMetadata,
  canonicalURL, sourceRecord, definitionOrder,
} from './metadata-import.js';

function testRecord(): SourceRecord {
  return {
    name: 'TestSite',
    fields: {
      Title: 'Sample Movie 9', Year: '2001', SKU: '12345',
      Source: 'https://example.test/title/1',
    },
    cast: ['Jane Doe', 'John Smith'],
    scenes: [
      {
        number: 1, title: 'Opening', performers: 'Jane Doe, John Smith',
        minutes: 17, startsBefore: 180,
      },
      { number: 2, title: '', performers: '', minutes: 0 },
    ],
  };
}

test('round trip: the writer\'s output parses back identically', () => {
  const block = renderSourceSection(testRecord());
  const parsed = parseSources('\n## Sources\n' + block.join('\n') + '\n');
  assert.equal(parsed.length, 1);
  const back = parsed[0];
  assert.equal(back.name, 'TestSite');
  assert.equal(back.fields['Title'], 'Sample Movie 9');
  assert.equal(back.fields['SKU'], '12345');
  assert.equal(back.fields['Source'], 'https://example.test/title/1',
    'provenance must survive the round trip');
  assert.deepEqual(back.cast, ['Jane Doe', 'John Smith']);
  assert.equal(back.scenes.length, 2);
  assert.equal(back.scenes[0].title, 'Opening');
  assert.equal(back.scenes[0].minutes, 17);
  assert.equal(back.scenes[0].startsBefore, 180, 'scene detail lost');
});

const original = `# Sample Movie 9

## Release
- Title: Sample Movie 9

## Sources
### OtherSite
- Title: Sample Movie Nine
### TestSite
- Title: Old Reading

## Notes
- untouched`;

test('upsert: replace, not append; other sections stay byte-for-byte', () => {
  const block = renderSourceSection(testRecord());
  const updated = upsertSourceSection(original, 'TestSite', block);
  assert.ok(updated.includes('- Title: Sample Movie Nine'), 'the other source must survive');
  assert.ok(!updated.includes('Old Reading'), 'replace, not append');
  assert.ok(updated.includes('- SKU: 12345'), 'the new reading must land');
  assert.ok(updated.includes('## Notes\n- untouched'), 'sections after Sources stay');
  assert.equal(updated.split('### TestSite').length, 2, 'exactly one section per source');
  // Upserting again changes nothing — re-import must be idempotent.
  const again = upsertSourceSection(updated, 'TestSite', block);
  assert.equal(again, updated, 'a second identical upsert must be a no-op');
  // A file with no Sources block grows one.
  const grown = upsertSourceSection('# T\n', 'TestSite', block);
  assert.equal(parseSources(grown).length, 1);
  // An empty block changes nothing at all.
  assert.equal(upsertSourceSection(original, 'TestSite', []), original);
});

test('fresh render: priority fall-through, with the credits-year exception', () => {
  const facts: SourceRecord = {
    name: 'FactsSite',
    fields: { Studio: 'Example Studio', Year: '2003', SKU: '777' },
    cast: ['Jane Doe'], scenes: [],
  };
  const credits: SourceRecord = {
    name: 'CreditsSite', fields: { Year: '2001' }, cast: [], scenes: [],
  };
  const fresh = renderFreshMetadata('Sample Movie 9', [credits, facts],
    { FactsSite: 10, CreditsSite: 30 }, 'CreditsSite');
  assert.ok(fresh.includes('- Year: 2001'),
    "the credits source's year wins over a higher-priority facts source");
  assert.ok(fresh.includes('- Studio: Example Studio'));
  assert.ok(fresh.includes('- SKU: 777'));
  assert.ok(fresh.includes('## Cast\n- Jane Doe'));
  assert.equal(parseSources(fresh).length, 2, 'both sources render inline');
  assert.ok(fresh.startsWith('# Sample Movie 9\n'), 'the folder names the file');
});

test('canonicalURL: both attribute orders, og:url fallback', () => {
  assert.equal(canonicalURL('<link rel="canonical" href="https://a.test/movie/1">'),
    'https://a.test/movie/1');
  assert.equal(canonicalURL('<link href="https://a.test/movie/2" rel="canonical">'),
    'https://a.test/movie/2');
  assert.equal(canonicalURL('<meta property="og:url" content="https://a.test/movie/3">'),
    'https://a.test/movie/3');
  assert.equal(canonicalURL('<p>no links here</p>'), null);
});

test('sourceRecord carries what a scraped page said, scenes included', () => {
  const record = sourceRecord({
    title: 'Sample Movie 9', year: 2001, studio: 'Example Studio',
    scenes: [{
      number: 1, femalePerformer: 'Jane Doe', detail: 'Jane Doe, John Smith',
      title: 'Opening', minutes: 17, startsBefore: 180, performers: ['Jane Doe'],
    }],
    allPerformers: [
      { name: 'Jane Doe', female: true }, { name: 'John Smith', female: false },
    ],
    sourceURL: 'https://example.test/title/1', fields: { SKU: '12345' },
    scraperName: 'TestSite',
  }, { name: 'TestSite', hosts: ['example.test'] }, 'https://example.test/title/1');
  assert.equal(record.name, 'TestSite');
  assert.equal(record.fields['Title'], 'Sample Movie 9');
  assert.equal(record.fields['Year'], '2001');
  assert.equal(record.fields['SKU'], '12345');
  assert.equal(record.fields['Source'], 'https://example.test/title/1');
  assert.deepEqual(record.cast, ['Jane Doe', 'John Smith']);
  assert.equal(record.scenes[0].performers, 'Jane Doe',
    'the women, not the whole row, name a rip');
  assert.equal(record.scenes[0].startsBefore, 180);
  assert.equal(definitionOrder([{ name: 'A', hosts: [], priority: 5 },
    { name: 'B', hosts: [] }])['A'], 5);
});
