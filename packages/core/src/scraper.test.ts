// Ported from the Swift DEBUG self-tests: ScraperEngine.selfTest and
// StashScraperImport.selfTest. The markup fixtures' SHAPES were captured from
// live pages (names scrubbed) — each once cost a whole feature when a parser
// assumed the simpler shape. The real scrapers/*.json|yml files are decoded
// at the end, so the port is pinned to the definitions actually shipped.

import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import {
  decodeDefinition, definitionForSavedPage, creditsDefinition,
  transformedQuery, searchURL, searchIsReady, parseSearch, parseMovie,
  parsePerson, personFact, absolute, artworkURLs, hostFrom, stashDefinition,
  effectiveSlug, isProductPage,
} from './scraper.js';
import type { ScraperDefinition } from './scraper.js';

const syntheticJSON = `
{
  "name": "TestSite",
  "hosts": ["example.test"],
  "search": {
    "url": "https://www.example.test/results.asp?searchstring={query}",
    "queryTransforms": [
      { "regex": "&", "with": " and " },
      { "regex": "[^\\\\p{L}\\\\p{N} '-]", "with": " " }
    ],
    "readyMarkers": ["comprehensive search results", "id=\\"titleresult\\""],
    "rows": "//table[@id='titleresult']//tr[.//a[contains(@href,'title.rme')]]",
    "title": ".//a[contains(@href,'title.rme')]",
    "href": ".//a[contains(@href,'title.rme')]/@href",
    "year": "./td"
  },
  "person": {
    "name": { "xpath": "//h1" },
    "headshot": { "xpath": "//img[contains(@src,'/headshots/')]/@src" },
    "facts": {
      "labels": "//p[@class='bioheading']",
      "value": "./following-sibling::*[1][self::p or self::div][@class='biodata']",
      "absentMarkers": ["No data"]
    },
    "credits": {
      "rows": "//table[@id='personal']//tr[.//a[contains(@href,'title.rme')]]",
      "title": ".//a[contains(@href,'title.rme')]",
      "href": ".//a[contains(@href,'title.rme')]/@href",
      "year": "./td[2]",
      "distributor": ".//a[contains(@href,'distrib')]",
      "notes": ".//i"
    }
  },
  "movie": {
    "title": { "xpath": "//h1" },
    "cast": { "rows": "//span[@class='perf']", "name": "." },
    "scenes": {
      "rows": "//table[@id='scenes']//tr",
      "number": "./td[1]",
      "performers": "./td[2]",
      "title": "./td[3]",
      "minutes": "./td[4]",
      "startsBefore": "./td[5]"
    }
  }
}
`;

function definition(): ScraperDefinition {
  const { definition, reason } = decodeDefinition(syntheticJSON, 'test.json');
  assert.equal(reason, null);
  assert.ok(definition, 'the synthetic definition must decode');
  return definition;
}

test('a definition written before search/person existed still decodes', () => {
  const { definition: old } = decodeDefinition(
    '{ "name": "Old", "hosts": ["old.test"], "movie": { "title": { "xpath": "//h1" } } }',
    'old.json');
  assert.ok(old);
  assert.equal(old.search, undefined);
  assert.equal(old.person, undefined);
});

test('query building: commas REMOVED, ampersand spelled out, apostrophes stay', () => {
  const def = definition();
  const query = (title: string) =>
    (searchURL(title, def) ?? '').split('searchstring=').pop() ?? '';
  assert.equal(query('Games, Gags, and Giggles 2'), 'Games%20Gags%20and%20Giggles%202');
  assert.ok(!query('A, B').includes('%2C'), 'a comma must be gone, not escaped');
  assert.equal(query('Atlas Rising!'), 'Atlas%20Rising', 'trailing punctuation goes');
  assert.equal(query('Bramble & Vine 5'), 'Bramble%20and%20Vine%205', 'spelled out, not dropped');
  assert.ok(query("Rollin N' Thunder").includes("N'"), 'in-word apostrophes stay');
  assert.ok(!query('Rock & Roll').includes('&'), "query delimiters can't reach the URL");
  // The same helper both transports substitute — the comma rule can't return
  // zero results on one path and hits on the other.
  assert.equal(transformedQuery('Games, Gags, and Giggles 2', def),
    'Games%20Gags%20and%20Giggles%202');
});

test('readiness: a bare shell is still loading, not an empty result', () => {
  const spec = definition().search;
  assert.ok(spec);
  assert.ok(searchIsReady('<body>comprehensive search results</body>', spec));
  assert.ok(!searchIsReady('<html><head></head><body></body></html>', spec));
});

const serverRow = `
<table id="titleresult"><tbody><tr><td><a href="https://www.example.test/title.rme/id=0c3d4e5f">Sample Movie 9</a></td>\
<td>2001</td><td>Example Video</td><td></td></tr></tbody></table>
`;
const browserRow = `
<table id="titleresult" class="table display dataTable no-footer"><tbody><!-- RESULT ITEM END --> \
<tr class="odd"><td class="sorting_1"><a href="https://www.example.test/title.rme/id=0c3d4e5f">Sample Movie 9</a></td>\
<td>2001</td><td>Example Video</td><td></td>\
<td class="text-center"><a href="buymovie.rme/movieid=12345">X</a></td></tr></tbody></table>
`;

test('BOTH shapes of the same results page parse: server-sent and DataTables-decorated', () => {
  const def = definition();
  for (const [label, html] of [['server', serverRow], ['browser', browserRow]] as const) {
    const hits = parseSearch(html, def);
    assert.equal(hits.length, 1, `${label}: expected one hit, got ${hits.length}`);
    assert.equal(hits[0].title, 'Sample Movie 9', label);
    assert.equal(hits[0].year, 2001, `${label}: year`);
    assert.ok(hits[0].url.includes('title.rme'), `${label}: url`);
  }
  assert.equal(
    parseSearch('<body>comprehensive search results</body>', def).length, 0,
    'no table at all is a genuine miss, not a parse failure');
});

test('the year cell wins over a year inside the title ("Studio 2069")', () => {
  const embeddedYear = `
<table id="titleresult"><tbody><tr>\
<td class="sorting_1"><a href="https://www.example.test/title.rme/id=1">Studio 2069</a></td>\
<td>2004</td><td>Example Video</td></tr></tbody></table>
`;
  const hits = parseSearch(embeddedYear, definition());
  assert.equal(hits.length, 1);
  assert.equal(hits[0].year, 2004);
});

test('a movie page\'s scene breakdown carries the timing the Scene Ripper needs', () => {
  const movieHTML = `
<html><body><h1>Sample Movie 9</h1>
<span class="perf">Jane Doe</span><span class="perf">Mary Smith</span>
<table id="scenes"><tbody>
<tr><td>1</td><td>Jane Doe, Mary Smith, John Smith</td><td>Opening</td><td>17 min</td><td>180</td></tr>
</tbody></table></body></html>
`;
  const movie = parseMovie(movieHTML, 'https://www.example.test/title.rme/id=9', definition());
  assert.ok(movie);
  const scene = movie.scenes[0];
  assert.ok(scene, 'the movie page must parse a scene');
  assert.equal(scene.startsBefore, 180, 'scene start bound must survive');
  assert.equal(scene.minutes, 17, 'scene minutes must survive');
  assert.equal(scene.title, 'Opening', 'scene title must survive');
  assert.equal(scene.femalePerformer, 'Jane Doe');
  assert.ok(scene.performers?.includes('Mary Smith'), 'co-performer must not be dropped');
  assert.ok(scene.detail?.includes('John Smith'), 'detail keeps the row as written');
});

const personHTML = `
<html><body><h1>Jane</h1>
<img title="Photo of Jane" alt="Photo of Jane" src="https://www.example.test/graphics/headshots/jane_f_0001.jpg">
<p class="bioheading">
                    Performer
                    AKA</p><div class="biodata">
\t\tNo known aliases

</div>
<p class="bioheading">Birthday</p><p class="biodata"><a href="/calendar.asp?calmonth=11">November 23, 1979</a> (46 years old)</p>
<p class="bioheading">Gender</p><p class="biodata">Woman</p>
<p class="bioheading">Height</p><p class="biodata">No data</p>
<table id="personal"><tbody>
<tr class="odd"><td class="sorting_1"><a href="https://www.example.test/title.rme/id=0a1b2c3d">Sample Series 35: Opening Night</a></td><td>2000</td><td><a href="/distrib.rme/distrib=101/acme%2dvideo.htm">Acme Video</a></td><td><i>Sample</i></td><td class="text-center">&nbsp;</td><td class="text-center">&nbsp;</td></tr>
<tr class="even"><td class="sorting_1"><a href="https://www.example.test/title.rme/id=0b2c3d4e">Adventures of Sample Man 4</a></td><td>2006</td><td><a href="/distrib.rme/distrib=102/example.htm">Example Enterprises</a></td><td></td><td class="text-center">&nbsp;</td><td class="text-center">&nbsp;</td></tr>
</tbody></table></body></html>
`;
const pageURL = 'https://www.example.test/person.rme/id=1';

test('person page: div-vs-p biodata, pretty-printed labels, "No data" is absent', () => {
  const person = parsePerson(personHTML, pageURL, definition());
  assert.ok(person, 'no person parsed');
  assert.equal(person.name, 'Jane');
  assert.ok(person.headshot?.endsWith('jane_f_0001.jpg'));
  assert.equal(personFact(person, 'Performer AKA'), 'No known aliases',
    'a pretty-printed label and a div value are both real');
  assert.ok(person.facts.some(f => f.label === 'Gender' && f.value === 'Woman'));
  assert.equal(personFact(person, 'Height'), undefined, 'No data is not a value');
  assert.equal(person.credits.length, 2);
  const first = person.credits[0];
  assert.equal(first.title, 'Sample Series 35: Opening Night');
  assert.equal(first.year, 2000);
  assert.equal(first.distributor, 'Acme Video');
  assert.equal(first.notes, 'Sample');
  assert.ok(first.url?.includes('title.rme'));
  assert.equal(person.credits[1].notes, undefined, 'an empty notes cell is nil, not empty');
});

test('a relative link is resolved before it leaves the engine', () => {
  assert.equal(absolute('/person.rme/id=1', pageURL),
    'https://www.example.test/person.rme/id=1');
  assert.equal(absolute('https://www.example.test/person.rme/id=1', pageURL),
    'https://www.example.test/person.rme/id=1');
});

test('a page with no name is refused, not stored as a performer with no name', () => {
  assert.equal(parsePerson('<html><body>Just a moment…</body></html>',
    pageURL, definition()), null);
});

test('a saved page matches the definition whose hosts appear most, or nobody', () => {
  const def = definition();
  const other: ScraperDefinition = { name: 'Other', hosts: ['elsewhere.test'] };
  const sniffed = definitionForSavedPage(
    "<a href='https://www.example.test/x'>1</a>"
    + "<img src='https://cdn.example.test/y.jpg'> elsewhere.test",
    [other, def]);
  assert.equal(sniffed?.name, 'TestSite');
  assert.equal(definitionForSavedPage('<html>nothing familiar</html>', [other, def]),
    undefined, 'a page mentioning no known host must match nobody');
});

test('creditsDefinition derives from capability, never a name', () => {
  const def = definition();
  const noScenes: ScraperDefinition = {
    name: 'AAA First Alphabetically', hosts: ['a.test'], priority: 1,
    search: def.search, movie: { title: { xpath: '//h1' } },
  };
  assert.equal(creditsDefinition([noScenes, def])?.name, 'TestSite');
  assert.equal(creditsDefinition([noScenes]), undefined);
});

// ---------------------------------------------------------------------------
// StashScraperImport.selfTest

test('host extraction: Stash gives URL substrings, we want hosts', () => {
  assert.equal(hostFrom('adultdvdmarketplace.com/xcart/adult_dvd/dvd_view.php?adult_dvd_id='),
    'adultdvdmarketplace.com');
  assert.equal(hostFrom('https://www.adultempire.com/'), 'adultempire.com');
  assert.equal(hostFrom('streaming.iafd.com/'), 'streaming.iafd.com');
  assert.equal(hostFrom('not-a-host'), null);
});

test('the ADM community yml translates verbatim', () => {
  const adm = `
name: AdultDvdMarketPlace

groupByURL:
  - action: scrapeXPath
    url:
      - adultdvdmarketplace.com/dvd_view
    scraper: movieScraper

sceneByName:
  action: scrapeXPath
  queryURL: https://www.adultdvdmarketplace.com/xcart/adult_dvd/dvd_search.php?type=title&search={}
  scraper: sceneSearch

xPathScrapers:
  movieScraper:
    group:
      Name: //meta[@property="og:title"]/@content
      Director: //span[contains(text(),"Director")]/following-sibling::a/text()
      Date:
        selector: //span[contains(text(),"Released")]/following-sibling::text()
        postProcess:
          - parseDate: 01/2006
      Synopsis: //h3[contains(text(), "Description")]/following-sibling::p
      Studio:
        Name: //span[@itemprop="brand"]/text()
      FrontImage: //strong[contains(text(),"Large Front")]/parent::a/@href

driver:
  useCDP: true
  clicks:
    - xpath: //a[contains(text(), "ENTER")]
`;
  const { definition: parsed, reason } = stashDefinition(adm);
  assert.equal(reason, null);
  assert.ok(parsed, 'ADM yml did not translate');
  assert.equal(parsed.name, 'AdultDvdMarketPlace');
  assert.deepEqual(parsed.hosts, ['adultdvdmarketplace.com']);
  assert.ok(parsed.searchURL?.includes('{query}'), '{} becomes {query}');
  assert.ok(!parsed.searchURL?.includes('{}'));
  assert.equal(parsed.movie?.title?.xpath, '//meta[@property="og:title"]/@content');
  assert.equal(parsed.movie?.studio?.[0]?.xpath, '//span[@itemprop="brand"]/text()');
  assert.ok(parsed.movie?.fields?.['Description']);
  assert.ok(parsed.movie?.fields?.['Director']);
  assert.ok(parsed.movie?.fields?.['Front Cover']);
  // A date becomes a year, whatever Go layout the file asked for.
  assert.equal(parsed.movie?.year?.postProcess?.at(-1)?.with, '$1');
  // An age-gate click becomes a landing URL — the thing we already do.
  assert.equal(parsed.landingURL, 'https://adultdvdmarketplace.com');
});

test('nested selector + postProcess replace, $variable expansion, flow lists', () => {
  const withCommon = `
name: T
groupByURL:
  - action: scrapeXPath
    url: [example.com/video/]
    scraper: s
xPathScrapers:
  s:
    common:
      $root: //div[@id="main"]
    group:
      Name: $root//h1
      Tags:
        Name: $root//a[@class="tag"]
      Performers:
        Name: $root//a[@class="star"]
      Duration:
        selector: $root//span[@class="len"]
        postProcess:
          - replace:
            - regex: "^Runtime: "
              with: ""
`;
  const { definition: t, reason } = stashDefinition(withCommon);
  assert.equal(reason, null);
  assert.equal(t?.movie?.title?.xpath, '//div[@id="main"]//h1', '$root expanded');
  assert.equal(t?.movie?.cast?.rows, '//div[@id="main"]//a[@class="star"]');
  assert.ok(t?.movie?.fields?.['Category'], 'Tags become Category');
  assert.equal(t?.movie?.fields?.['Duration']?.postProcess?.[0]?.regex, '^Runtime: ');
  assert.deepEqual(t?.hosts, ['example.com'], 'flow sequence [a] reads as a list');
});

test('a scene-only scraper is refused with a reason, not half-loaded', () => {
  const sceneOnly = `
name: SceneSite
sceneByURL:
  - action: scrapeXPath
    url:
      - example.com/scene/
    scraper: s
xPathScrapers:
  s:
    scene:
      Title: //h1
`;
  const { definition: none, reason } = stashDefinition(sceneOnly);
  assert.equal(none, null);
  assert.ok(reason);
});

test('a script-backed scraper is refused — we run no code from a definition', () => {
  const scripted = `
name: Scripted
groupByURL:
  - action: scrapeScript
    url:
      - example.com/v/
    script: [python, x.py]
`;
  assert.equal(stashDefinition(scripted).definition, null);
});

test('an undecodable definition carries its reason', () => {
  const { definition: bad, reason } = decodeDefinition('not json', 'x.json');
  assert.equal(bad, null);
  assert.ok(reason);
});

// ---------------------------------------------------------------------------
// The REAL shipped definitions must decode with their capabilities carried.

const scrapersDir = fileURLToPath(new URL('../../../scrapers/', import.meta.url));

function real(file: string): ScraperDefinition {
  const { definition, reason } = decodeDefinition(
    readFileSync(scrapersDir + file, 'utf8'), file);
  assert.equal(reason, null, `${file}: ${reason}`);
  assert.ok(definition, `${file} must decode`);
  return definition;
}

test('scrapers/iafd.json decodes with search, person, scenes and browser', () => {
  const iafd = real('iafd.json');
  assert.equal(iafd.name, 'IAFD');
  assert.equal(iafd.priority, 30);
  assert.ok(iafd.search?.rows.includes('titleresult'));
  assert.ok(iafd.search?.queryTransforms?.length);
  assert.ok(iafd.person?.credits?.rows.includes('personal'));
  assert.ok(iafd.person?.facts?.absentMarkers?.includes('No data'));
  assert.ok(iafd.movie?.scenes?.rows.includes('sceneinfo'));
  assert.ok(iafd.movie?.cast?.femaleMarkers?.includes('gender=f'));
  assert.equal(iafd.browser?.productPath, 'title');
  assert.ok(isProductPage(iafd, 'https://www.iafd.com/title.rme/id=1'));
});

test('scrapers/adultdvdmarketplace.json decodes with artwork and browser gate', () => {
  const adm = real('adultdvdmarketplace.json');
  assert.equal(adm.name, 'Adult DVD Marketplace');
  assert.equal(effectiveSlug(adm), 'adm');
  assert.equal(adm.priority, 20);
  assert.equal(adm.movie?.artwork?.front?.length, 3);
  assert.ok(adm.browser?.gateURL?.includes('disclaimer'));
  assert.ok(isProductPage(adm, 'https://www.adultdvdmarketplace.com/dvd_view_1.html'));
  assert.ok(!isProductPage(adm, 'https://www.adultdvdmarketplace.com/xcart/adult_dvd/dvd_search.php'));
});

test('scrapers/AdultEmpire.yml decodes: cast from the scene scraper, custom keys carried', () => {
  const ae = real('AdultEmpire.yml');
  assert.equal(ae.name, 'AdultEmpire');
  assert.equal(ae.priority, 10);
  assert.ok(ae.hosts.includes('adultempire.com') && ae.hosts.includes('adultdvdempire.com'));
  assert.ok(ae.searchURL?.includes('{query}'));
  // Cast comes off the SCENE scraper — the single most important thing about
  // the translation, or the field this app most needs is silently dropped.
  assert.ok(ae.movie?.cast?.rows.includes('Starring'), ae.movie?.cast?.rows);
  assert.equal(ae.movie?.cast?.name, '.');
  assert.ok(ae.movie?.title?.xpath.includes('title-rating-section'));
  assert.ok(ae.movie?.fields?.['Features']);
  assert.ok(ae.movie?.fields?.['Category']);
  assert.ok(ae.movie?.fields?.['UPC']);
  // The custom (non-Stash) keys survive: display identity + browser behavior.
  assert.equal(ae.icon, 'film');
  assert.ok(ae.browser?.searchURL?.includes('/dvd/search'));
  assert.equal(ae.browser?.productPath, '^/\\d+/');
  assert.ok(isProductPage(ae, 'https://www.adultdvdempire.com/12345/some-movie.html'));
  assert.ok(!isProductPage(ae, 'https://www.adultdvdempire.com/dvd/search?q=x'));
  // No Scenes block by design — AE's start bound needs a live-page selector.
  assert.equal(ae.movie?.scenes, undefined);
});

test('the real IAFD definition parses the captured person page end to end', () => {
  const iafd = real('iafd.json');
  const person = parsePerson(personHTML.replaceAll('example.test', 'iafd.com'),
    'https://www.iafd.com/person.rme/id=1', iafd);
  assert.ok(person);
  assert.equal(person.name, 'Jane');
  assert.equal(personFact(person, 'Performer AKA'), 'No known aliases');
  assert.equal(person.credits.length, 2);
});

test('artworkURLs picks the first field that matches, resolved absolute', () => {
  const def: ScraperDefinition = {
    name: 'Art', hosts: ['art.test'],
    movie: {
      title: { xpath: '//h1' },
      artwork: {
        front: [
          { xpath: "//a[contains(@href,'nope')]/@href" },
          { xpath: "//a[contains(@href,'front')]/@href" },
        ],
        back: [{ xpath: "//a[contains(@href,'back')]/@href" }],
      },
    },
  };
  const html = '<h1>T</h1><a href="/img/front.jpg">f</a><a href="/img/back.jpg">b</a>';
  const art = artworkURLs(html, 'https://art.test/movie/1', def);
  assert.equal(art.front, 'https://art.test/img/front.jpg');
  assert.equal(art.back, 'https://art.test/img/back.jpg');
});
