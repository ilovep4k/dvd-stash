import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { composeProject } from './library.js';

// The deck opens on artwork[0]. Directory order is alphabetical and "back"
// sorts before "front", which shipped every project with its back cover
// showing — the order is a decision, not whatever readdir returns.
test('front cover leads the artwork, whatever order the folder lists', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'stash-covers-'));
  await fs.writeFile(path.join(dir, 'cover-back.jpg'), 'b');
  await fs.writeFile(path.join(dir, 'cover-front.jpg'), 'f');

  const p = await composeProject(
    { folder: 'Demo', path: dir, collection: '', discs: [], added: 0, modified: 0 },
    { preferred: [] });

  assert.deepEqual(p.artwork, ['Demo/cover-front.jpg', 'Demo/cover-back.jpg']);
  assert.equal(p.cover, 'Demo/cover-front.jpg');

  await fs.rm(dir, { recursive: true, force: true });
});
