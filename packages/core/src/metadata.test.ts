// Ported from the Swift DEBUG self-tests that pin the parser's traps:
//   ProjectMetadataService.legacyFormatSelfTest / adultEmpireScenesSelfTest /
//   perSourceTitlesSelfTest, SourceSections.selfTest, FavoriteScenes.selfTest.
// Fixture documents are the Swift ones verbatim (scrubbed names as found).

import test from 'node:test';
import assert from 'node:assert/strict';
import { parseMetadata, parseSources, creditedFavorite } from './metadata.js';

test('legacy format: "## IAFD" heading and old labels parse forever', () => {
  const sample = `# Some Title

## Release
- Marketplace Title: Some Title - DVD - A Studio
- Studio: A Studio

## Cast
- Jane Doe

## Provenance
- Source: https://www.adultdvdmarketplace.com/dvd_view_1.html

## IAFD
- Title: Some Title 1
- Year: 2006
- Scenes:
  - Scene 1: Jane Doe
- Source: https://www.iafd.com/title.rme/id=abc
`;
  const meta = parseMetadata(sample);
  assert.ok(meta, 'legacy metadata.md no longer parses');
  assert.equal(meta.title, 'Some Title');
  assert.equal(meta.year, 2006);
  assert.equal(meta.studio, 'A Studio');
  assert.equal(meta.scenes.length, 1);
  // The credits section's Source URL, not the Provenance one.
  assert.equal(meta.sourceURL, 'https://www.iafd.com/title.rme/id=abc');
  assert.deepEqual(meta.cast, ['Jane Doe']);
  // A scene with a credited performer is a breakdown.
  assert.equal(meta.scenes[0].performer, 'Jane Doe');
  // The current heading must parse identically.
  const modern = sample.replace('## IAFD', '## Credits');
  assert.equal(parseMetadata(modern)?.scenes.length, 1, 'current heading does not parse');
});

test('rows that credit nobody are a scene COUNT, but keep their timings', () => {
  // Measured on Coastline 5: AE supplied six rows and credited nobody.
  const countOnly = `# Some Title

## Sources
### AdultEmpire
- Title: Some Title
- Scenes:
  - Scene 1 (18 min) [starts<=260s]
  - Scene 2 (20 min) [starts<=1410s]
- Source: https://www.adultdvdempire.com/1/x.html
`;
  const thin = parseMetadata(countOnly);
  assert.ok(thin, 'a source-only metadata.md no longer parses');
  assert.ok(thin.scenes.length > 0, 'the rows are still real — they carry timings');
  // Titleless rows must still yield their timings — reading them only inside
  // the title branch is what made every one of these blank.
  assert.equal(thin.scenes[0].startsBefore, 260);
  assert.equal(thin.scenes[0].minutes, 18);
  // Scene rows that credit nobody must not pass for a breakdown.
  assert.ok(thin.scenes.every(s => s.performer === ''));
});

test('per-field priority: AE owns timings, IAFD owns the cast', () => {
  const both = `# Some Title

## IAFD
- Scenes:
  - Scene 1: Jane Doe, John Roe

## Sources
### AdultEmpire
- Title: Some Title
- Scenes:
  - Scene 1 — Some Guy (18 min) [starts<=260s]
- Source: https://www.adultdvdempire.com/1/x.html
`;
  const merged = parseMetadata(both)?.scenes[0];
  assert.ok(merged, 'a two-source metadata.md no longer parses');
  assert.equal(merged.startsBefore, 260, 'only AdultEmpire measures where a scene starts');
  assert.equal(merged.performer, 'Jane Doe', 'the rip is named from IAFD\'s cast');
  assert.ok(merged.detail?.includes('John Roe'),
    'AdultEmpire enrichment must not cost IAFD\'s own credit line');
  assert.ok(merged.performers?.includes('Jane Doe'),
    'the cast of a scene IAFD credited is IAFD\'s');
  assert.ok(merged.performers?.includes('John Roe'), 'every name on the row, not just the lead');
  assert.ok(!merged.performers?.includes('Some Guy'),
    'AdultEmpire must not displace a cast IAFD already gave');
});

test('a full credits section: site, year, hidden cast line, all four rows', () => {
  // The Swift fixture from the rewriteBreakdown round-trip; the edit function
  // itself is not ported (write-side stays Mac-only), the parse half is.
  const before = `# Some Title

## Credits
- Source Site: IAFD
- Year: 2001
- Scenes:
  - Scene 1: Ann
  - Scene 2: Bea
  - Scene 3: WRONG
  - Scene 4: Cass
- Source: https://www.iafd.com/title.rme/id=abc
<!-- all-performers: Ann|f; Bea|f; Cass|f -->
`;
  const meta = parseMetadata(before);
  assert.ok(meta);
  assert.equal(meta.sourceSite, 'IAFD');
  assert.equal(meta.year, 2001);
  assert.deepEqual(meta.scenes.map(s => s.performer), ['Ann', 'Bea', 'WRONG', 'Cass']);
  assert.equal(meta.allPerformers.length, 3, 'the hidden cast line parsed');
  assert.equal(meta.sourceURL, 'https://www.iafd.com/title.rme/id=abc');
});

test('AE enriches IAFD scenes; IAFD keeps ownership of the lead', () => {
  const both = `# Test Title

## Credits
- Title: Test Title
- Year: 2020
- Scenes:
  - Scene 1: Lead Actress
  - Scene 2: Another Actress
- Source: https://www.iafd.com/title.rme/id=abc

## Sources

### AdultEmpire
- Scenes:
  - Scene 1: Scene One — Lead Actress, Supporting Actor (10 min) [starts<=60s]
  - Scene 2: Scene Two — Another Actress, Male Actor (15 min) [starts<=180s]
`;
  const meta = parseMetadata(both);
  assert.ok(meta, 'IAFD + AE metadata.md no longer parses');
  assert.equal(meta.scenes.length, 2);
  assert.equal(meta.scenes[0].performer, 'Lead Actress');
  assert.equal(meta.scenes[0].title, 'Scene One');
  assert.equal(meta.scenes[0].minutes, 10);
  assert.equal(meta.scenes[0].startsBefore, 60);
  // IAFD credited one person and AE credits two, and IAFD wins: a source that
  // is only here for timings does not get to add people to the cast.
  assert.deepEqual(meta.scenes[0].performers, ['Lead Actress']);
});

test('"IAFD wins" must not turn into "an empty IAFD row wins"', () => {
  const creditsBlank = `# Test Title

## Credits
- Source Site: IAFD
- Scenes:
  - Scene 1:

## Sources

### AdultEmpire
- Scenes:
  - Scene 1: Scene One — Lead Actress, Supporting Actor (10 min) [starts<=60s]
`;
  const blank = parseMetadata(creditsBlank)?.scenes[0];
  assert.ok(blank, 'an uncredited IAFD row with AE beside it no longer parses');
  assert.ok(blank.performers?.includes('Lead Actress'),
    'AdultEmpire fills a scene IAFD credited nobody on');
});

test('IAFD only: no enrichment, backward compat', () => {
  const onlyCredits = `# Test Title
## Credits
- Title: Test Title
- Year: 2020
- Scenes:
  - Scene 1: Lead Actress
- Source: https://www.iafd.com/title.rme/id=abc
`;
  const meta = parseMetadata(onlyCredits);
  assert.ok(meta, 'IAFD-only metadata.md no longer parses');
  assert.equal(meta.scenes.length, 1);
  assert.equal(meta.scenes[0].title, undefined, 'IAFD only: scene should have no title');
});

test('AE only becomes the breakdown (measured: Night Shift 34)', () => {
  const onlyAE = `# Test Title

## Sources

### AdultEmpire
- Scenes:
  - Scene 1: First Scene — Performer One (8 min) [starts<=45s]
  - Scene 2: Second Scene — Performer Two (12 min) [starts<=150s]
`;
  const meta = parseMetadata(onlyAE);
  assert.ok(meta, 'AE-only metadata.md no longer parses');
  assert.equal(meta.scenes.length, 2);
  assert.equal(meta.scenes[0].performer, 'Performer One');
  assert.equal(meta.scenes[0].title, 'First Scene');
});

test('AE has more scenes than IAFD (5 vs 4): keep both', () => {
  const aeMore = `# Test Title

## Credits
- Title: Test Title
- Year: 2020
- Scenes:
  - Scene 1: Actress One
  - Scene 2: Actress Two
  - Scene 3: Actress Three
  - Scene 4: Actress Four
- Source: https://www.iafd.com/title.rme/id=abc

## Sources

### AdultEmpire
- Scenes:
  - Scene 1: First — Actress One (10 min) [starts<=60s]
  - Scene 2: Second — Actress Two (12 min) [starts<=150s]
  - Scene 3: Third — Actress Three (11 min) [starts<=200s]
  - Scene 4: Fourth — Actress Four (13 min) [starts<=260s]
  - Scene 5: Fifth — Actress Five (9 min) [starts<=310s]
`;
  const meta = parseMetadata(aeMore);
  assert.ok(meta, 'AE > IAFD metadata.md no longer parses');
  assert.equal(meta.scenes.length, 5);
  assert.equal(meta.scenes[3].performer, 'Actress Four');
  assert.equal(meta.scenes[4].performer, 'Actress Five', 'scene 5 lead from AE');
  assert.equal(meta.scenes[4].title, 'Fifth', 'scene 5 title from AE');
});

test('"## Disc" between Sources and Credits swallows neither', () => {
  // The portable half of the Swift perSourceTitlesSelfTest (the per-site
  // rename-title fields depend on the Mac's ScraperEngine and are not ported).
  const sample = `# Folder Name

## Release
- Title: Folder Name
- Source Title: Five - DVD - A Studio

## Sources
### AdultEmpire
- Title: Five #5
- Source: https://www.adultempire.com/1167251/x.html
### Adult DVD Marketplace
- Title: Five - DVD - A Studio
- Source: https://www.adultdvdmarketplace.com/dvd_view_1.html

## Disc
- Summary: 11 titles

## Credits
- Scenes:
  - Scene 1: Lead Actress
- Source: https://www.iafd.com/title.rme/id=abc
`;
  const meta = parseMetadata(sample);
  assert.ok(meta, 'per-source metadata.md no longer parses');
  assert.equal(meta.scenes.length, 1);
  assert.equal(meta.scenes[0].performer, 'Lead Actress');
});

test('the gendered line drops men from scene casts; all-men rows stay as written', () => {
  const sample = `# T

## Credits
- Scenes:
  - Scene 1: Jane Doe, John Roe
  - Scene 2: John Roe
- Source: https://www.iafd.com/title.rme/id=abc
<!-- all-performers: Jane Doe|f; John Roe|m -->
`;
  const meta = parseMetadata(sample);
  assert.ok(meta);
  assert.deepEqual(meta.scenes[0].performers, ['Jane Doe']);
  assert.equal(meta.scenes[0].performer, 'Jane Doe');
  // A row left with only men keeps its cast — losing it would renumber.
  assert.deepEqual(meta.scenes[1].performers, ['John Roe']);
  // Display cast is the women only.
  assert.deepEqual(meta.cast, ['Jane Doe']);
  assert.equal(meta.allPerformers.length, 2);
});

test('SourceSections: each site keeps its own unmerged record', () => {
  const sample = `# Night Shift 34

## Release
- Title: Night Shift 34

## Sources
### Adult DVD Marketplace
- Released: 04/2003
- SKU: 49316
- Cast: Jane Doe; Sally; Pat Jones
### AdultEmpire
- Released: Apr 08 2003
- Production Year: 2002
- Runtime: 1 hrs. 26 mins.
- Features: Interactive Menus; Slide Show; Behind the Scenes
- Cast: Jane Doe; Lil Miss Sally; Pat Jones
- Scenes:
  - Scene 1: Fashion with Passion — Anna, John Smith (17 min) [starts<=180s]
  - Scene 5: Dr. Strangelust — Lil Miss Sally, Pat Jones (17 min) [starts<=4130s]

## Credits
- Source Site: IAFD
`;
  const records = parseSources(sample);
  assert.equal(records.length, 2, records.map(r => r.name).join(', '));

  const adm = records.find(r => r.name.toLowerCase().includes('marketplace'));
  assert.ok(adm);
  assert.equal(adm.fields['Released'], '04/2003');
  assert.equal(adm.fields['SKU'], '49316');
  assert.deepEqual(adm.cast, ['Jane Doe', 'Sally', 'Pat Jones']);
  assert.equal(adm.scenes.length, 0);

  const empire = records.find(r => r.name === 'AdultEmpire');
  assert.ok(empire);
  // The disagreement is the whole point — both dates survive.
  assert.equal(empire.fields['Released'], 'Apr 08 2003');
  assert.equal(empire.fields['Production Year'], '2002');
  assert.ok(empire.cast.includes('Lil Miss Sally'));
  assert.equal(empire.scenes.length, 2);
  assert.equal(empire.scenes[0].title, 'Fashion with Passion');
  assert.equal(empire.scenes[0].performers, 'Anna, John Smith');
  assert.equal(empire.scenes[0].minutes, 17);
  assert.equal(empire.scenes[0].startsBefore, 180);
  assert.equal(empire.scenes[1].number, 5, 'numbers come from the line, not the order');
  assert.equal(empire.scenes[1].startsBefore, 4130);

  // A section AFTER Sources is not swallowed into it.
  assert.equal(records[records.length - 1].fields['Source Site'], undefined);
  // No Sources block is no records, not a crash.
  assert.deepEqual(parseSources('# X\n\n## Release\n- Title: X\n'), []);
});

test('SourceSections: a scene line with only a title still parses', () => {
  const titleOnly = `# X

## Sources
### AdultEmpire
- Scenes:
  - Scene 2: Just A Title
  - not a scene
`;
  const scenes = parseSources(titleOnly)[0]?.scenes ?? [];
  assert.equal(scenes.length, 1, 'a non-scene row is skipped, not crashed on');
  assert.equal(scenes[0].title, 'Just A Title');
  assert.equal(scenes[0].performers, '');
});

test('creditedFavorite: delimited name matching, never contains', () => {
  // Real names from the library's own filename convention.
  const scene = 'Coastline 10 (2008) - Nadia Frost - Scene 2, 480p.mp4';
  assert.equal(creditedFavorite(scene, ['Nadia Frost']), 'Nadia Frost');
  assert.equal(creditedFavorite(scene, ['nadia frost']), 'nadia frost',
    'matching is case-insensitive');
  assert.equal(creditedFavorite(scene, ['Nadia Kell']), null);

  // The whole reason this isn't `contains`: "Rin" is a strict PREFIX of Rina
  // and sits INSIDE Marina — only the standalone name counts.
  assert.equal(creditedFavorite('Night Shift 3 (2004) - Rina Delacroix - Scene 1.mp4', ['Rin']), null);
  assert.equal(creditedFavorite('Whatever - Marina Kessler - Scene 1.mp4', ['Rin']), null);
  assert.equal(creditedFavorite('Whatever - Rin Adler - Scene 1.mp4', ['Rin']), 'Rin');
  // A repeated near-miss must not stop the scan before the real hit.
  assert.equal(creditedFavorite('Rina and Rin - Scene 1.mp4', ['Rin']), 'Rin');

  // The extension is not part of the name, and a name is never empty.
  assert.equal(creditedFavorite('Scene 1.mp4', ['']), null);
  assert.equal(creditedFavorite('', ['Rin']), null);
});
