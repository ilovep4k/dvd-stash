// findTool is how a process with a bare PATH (docker, launchd) still finds
// makemkvcon inside MakeMKV.app — dead until spawnRunner wired it in, and
// pinned here so it can't quietly die again.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { promises as fs } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { findTool } from './exec.js';

test('findTool resolves an executable from an injected dir', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'stash-tools-'));
  try {
    const fake = path.join(dir, 'fakemkvcon');
    await fs.writeFile(fake, '#!/bin/sh\n', { mode: 0o755 });
    assert.equal(await findTool('fakemkvcon', [dir]), fake);
    // Not there → null, and the caller falls back to the bare name.
    assert.equal(await findTool('nosuchtool', [dir]), null);
    // Present but not executable is not a find — access(X_OK) is the test.
    await fs.writeFile(path.join(dir, 'notatool'), 'text', { mode: 0o644 });
    assert.equal(await findTool('notatool', [dir]), null);
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});
