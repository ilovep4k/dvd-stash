// Ported from ScraperPluginManager.selfTest: every shape a person might
// paste resolves to the same contents-API call, and the blob sha matches
// git's own — or every installed plugin would read as an update forever.

import test from 'node:test';
import assert from 'node:assert/strict';
import {
  contentsAPI, blobSHA, installedState, validateInstall, listAvailable,
} from './plugins.js';

test('every pasteable shape resolves to the same API call', () => {
  assert.equal(contentsAPI('owner/repo'),
    'https://api.github.com/repos/owner/repo/contents/scrapers');
  assert.equal(contentsAPI('https://github.com/owner/repo'),
    'https://api.github.com/repos/owner/repo/contents/scrapers');
  assert.equal(contentsAPI('https://github.com/owner/repo/tree/main/scrapers'),
    'https://api.github.com/repos/owner/repo/contents/scrapers?ref=main');
  assert.equal(contentsAPI('https://github.com/owner/repo/tree/dev/plugins/defs'),
    'https://api.github.com/repos/owner/repo/contents/plugins/defs?ref=dev');
  assert.equal(contentsAPI('https://api.github.com/repos/o/r/contents/x'),
    'https://api.github.com/repos/o/r/contents/x', 'an API URL passes through');
  assert.equal(contentsAPI(''), null);
  assert.equal(contentsAPI('junk'), null);
});

test("git's own blob sha for \"hello\", pinned", () => {
  assert.equal(blobSHA('hello'), 'b6fc4c620b67d95f953a5c1c1230aaab5db5a1b0');
  assert.equal(blobSHA(new TextEncoder().encode('hello')),
    'b6fc4c620b67d95f953a5c1c1230aaab5db5a1b0');
});

test('installed state comes from the blob sha, no version bookkeeping', () => {
  const sha = blobSHA('{"name":"X","hosts":["x.test"]}');
  assert.equal(installedState(null, sha), 'notInstalled');
  assert.equal(installedState('{"name":"X","hosts":["x.test"]}', sha), 'installed');
  assert.equal(installedState('{"name":"X","hosts":["y.test"]}', sha), 'updateAvailable');
});

test('a refused definition never lands, and carries its reason', () => {
  assert.throws(() => validateInstall('not json', 'x.json'), /Refused to install/);
  const good = validateInstall('{"name":"X","hosts":["x.test"]}', 'x.json');
  assert.equal(good.name, 'X');
});

test('listAvailable decodes each plugin for display, behind an injectable fetch', async () => {
  const listing = [
    { name: 'iafd.json', sha: blobSHA('{"name":"IAFD","hosts":["iafd.com"],"summary":"scenes"}'), size: 10, type: 'file', download_url: 'https://raw.test/iafd.json' },
    { name: 'index.json', sha: 'x', size: 1, type: 'file', download_url: 'https://raw.test/index.json' },
    { name: 'readme.md', sha: 'x', size: 1, type: 'file', download_url: 'https://raw.test/readme.md' },
    { name: 'sub', sha: 'x', size: 1, type: 'dir', download_url: null },
  ];
  const fetchImpl = (async (url: string | URL | Request) => {
    const u = String(url);
    if (u.includes('api.github.com')) {
      return new Response(JSON.stringify(listing), { status: 200 });
    }
    return new Response('{"name":"IAFD","hosts":["iafd.com"],"summary":"scenes"}',
      { status: 200 });
  }) as typeof fetch;
  const plugins = await listAvailable('owner/repo', fetchImpl,
    file => file === 'iafd.json' ? '{"name":"IAFD","hosts":["iafd.com"],"summary":"scenes"}' : null);
  assert.equal(plugins.length, 1, 'index.json, non-plugin files and dirs are skipped');
  assert.equal(plugins[0].name, 'IAFD');
  assert.equal(plugins[0].summary, 'scenes');
  assert.equal(plugins[0].state, 'installed');
});
