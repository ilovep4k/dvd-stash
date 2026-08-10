// One test per xpath form the scraper definitions actually use — the subset
// was enumerated from scrapers/*.json and *.yml, and anything outside it is
// allowed to throw (the engine reads a throw as "no nodes").

import test from 'node:test';
import assert from 'node:assert/strict';
import { parseHTML, textContent, serialize } from './html.js';
import { evaluate, stringValue } from './xpath.js';

const doc = parseHTML(`
<html><body>
<h1>Sample Movie 9 (2001)</h1>
<div id="main">
  <table id="titleresult">
    <tr><td><a href="https://x.test/title.rme/id=1">Alpha</a></td><td>2001</td></tr>
    <tr><td class="sorting_1"><a href="https://x.test/other/id=2">Beta</a></td><td>2002</td></tr>
  </table>
  <p class="bioheading">Performer
     AKA</p><div class="biodata">No known aliases</div>
  <p class="bioheading">Height</p><p class="biodata">No data</p>
  <li><span>Released:</span> Jan 2004</li>
  <li><span>Studio:</span> <a>Acme</a></li>
  <img src="/graphics/headshots/jane_f_0001.jpg">
  <a href="/covers/FRONT-1.JPG.jpg">front</a>
  <span itemprop="brand">BrandCo</span>
  <ul><li>one</li><li>two</li><li>three</li></ul>
  <small>Length</small> 2 hrs. 10 mins.
</div>
</body></html>`);

function texts(xpath: string): string[] {
  return evaluate(xpath, doc).map(n => stringValue(n).trim());
}

test('//tag', () => {
  assert.deepEqual(texts('//h1'), ['Sample Movie 9 (2001)']);
});

test("//tag[@attr='v'] with either quote style", () => {
  assert.equal(texts("//table[@id='titleresult']").length, 1);
  assert.equal(texts('//span[@itemprop="brand"]')[0], 'BrandCo');
});

test("[contains(@attr,'v')]", () => {
  assert.deepEqual(texts("//img[contains(@src,'/headshots/')]/@src"),
    ['/graphics/headshots/jane_f_0001.jpg']);
});

test("[contains(text(),'v')]", () => {
  assert.equal(texts("//small[contains(text(),'Length')]").length, 1);
  assert.equal(texts("//small[contains(text(),'Width')]").length, 0);
});

test('[self::p or self::div] settles the div-vs-p biodata trap', () => {
  const values = evaluate(
    "//p[@class='bioheading']", doc,
  ).map(label => {
    const v = evaluate(
      "./following-sibling::*[1][self::p or self::div][@class='biodata']", label);
    return v.length ? stringValue(v[0]).trim() : null;
  });
  assert.deepEqual(values, ['No known aliases', 'No data']);
});

test('/following-sibling::*[1] takes the FIRST sibling only', () => {
  // Height's first sibling is the p.biodata, not the li further on.
  assert.deepEqual(
    texts("//p[contains(text(),'Height')]/following-sibling::*[1]"), ['No data']);
});

test('following-sibling::text() reads trailing loose text', () => {
  const t = texts("//small[contains(text(),'Length')]/following-sibling::text()");
  assert.ok(t.some(v => v.includes('2 hrs.')), JSON.stringify(t));
});

test('./td[N] is positional among that row\'s cells', () => {
  const row = evaluate("//table[@id='titleresult']//tr", doc)[0];
  assert.equal(stringValue(evaluate('./td[2]', row)[0]).trim(), '2001');
  assert.equal(evaluate('./td[3]', row).length, 0);
});

test(".//a[...] under a row, and /@attr off it", () => {
  const rows = evaluate("//table[@id='titleresult']//tr", doc);
  assert.equal(rows.length, 2);
  assert.equal(stringValue(
    evaluate(".//a[contains(@href,'title.rme')]", rows[0])[0]).trim(), 'Alpha');
  assert.equal(evaluate(".//a[contains(@href,'title.rme')]", rows[1]).length, 0);
  assert.equal(stringValue(
    evaluate(".//a[contains(@href,'title.rme')]/@href", rows[0])[0]),
  'https://x.test/title.rme/id=1');
});

test('[not(.//a)] — the year cell is the one without a link', () => {
  const row = evaluate("//table[@id='titleresult']//tr", doc)[0];
  assert.deepEqual(evaluate('./td[not(.//a)]', row).map(n => stringValue(n).trim()),
    ['2001']);
});

test('nested element predicate: //li[span[contains(text(),"Released")]]', () => {
  const hits = texts('//li[span[contains(text(),"Released")]]');
  assert.equal(hits.length, 1);
  assert.ok(hits[0].includes('Jan 2004'));
});

test('predicate [tag] is bare existence', () => {
  assert.equal(texts('//li[span]').length, 2);
});

test('contains(translate(@href,...),...) — case-folding a URL', () => {
  assert.deepEqual(
    texts("//a[contains(translate(@href,'FRONT','front'),'front')][contains(@href,'.jpg')]/@href"),
    ['/covers/FRONT-1.JPG.jpg']);
});

test("or between contains(): [contains(@href,'zzz') or contains(@href,'covers')]", () => {
  assert.equal(texts("//a[contains(@href,'zzz') or contains(@href,'covers')]").length, 1);
});

test('/* child wildcard and /text() steps', () => {
  assert.equal(evaluate("//ul/*", doc).length, 3);
  assert.deepEqual(texts('//ul/li[2]/text()'), ['two']);
});

test('.. climbs to the parent', () => {
  assert.deepEqual(texts("//span[@itemprop='brand']/../@id"), ['main']);
});

test('sorting_1 decoration changes nothing — xpath works on the tree', () => {
  const decorated = evaluate("//td[@class='sorting_1']//a", doc);
  assert.equal(stringValue(decorated[0]).trim(), 'Beta');
});

test('document order and dedupe across // steps', () => {
  const all = evaluate('//li', doc);
  assert.equal(all.length, 5);
  const [a, b] = [all[0], all[1]];
  assert.ok(a.ord < b.ord);
});

test('string-value of an element is its descendant text', () => {
  const li = evaluate("//li[span[contains(text(),'Studio')]]", doc)[0];
  assert.equal(textContent(li as never).replace(/\s+/g, ' ').trim(), 'Studio: Acme');
});

test('serialize round-trips attributes for marker matching', () => {
  const img = evaluate("//img", doc)[0];
  assert.ok(serialize(img as never).includes('_f_'));
});

test('unsupported syntax throws (the engine treats it as no nodes)', () => {
  assert.throws(() => evaluate('//a | //b', doc));
});
