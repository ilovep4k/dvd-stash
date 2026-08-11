// The headless entry point: scan the roots, serve the contracts and the web
// page. Configuration is environment-first because the NAS/docker deployment
// has no Settings window:
//   STASH_LIBRARY   colon-separated library roots (required)
//   STASH_PORT      default 8790
//   STASH_TOKEN     optional shared token (empty = open; bind carefully)
//   STASH_READONLY  "1" refuses the mutating routes
import { Core } from './server.js';
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const roots = (process.env.STASH_LIBRARY ?? '').split(':').filter(Boolean);
if (!roots.length) {
  console.error('STASH_LIBRARY is required (colon-separated library roots)');
  process.exit(2);
}
// The preset ships with the core — the same file the Mac app imports.
const here = path.dirname(fileURLToPath(import.meta.url));
const presetJSON = await readFile(
  process.env.STASH_PRESET ?? path.join(here, '..', 'presets', 'UserPresets.json'),
  'utf8').catch(() => '');
const core = new Core({
  roots,
  token: process.env.STASH_TOKEN || undefined,
  remoteControl: process.env.STASH_READONLY !== '1',
  presetJSON,
  // The product ships EMPTY: definitions come from wherever the user points
  // this — the plugins repo checkout, an installed folder, a mounted volume.
  scrapers: (process.env.STASH_SCRAPERS ?? '').split(':').filter(Boolean),
  // The derived-data home — /config in docker. The Mac vault's contents
  // without the vault: privacy at rest is the host's, portability is
  // "copy the folder".
  dataDir: process.env.STASH_DATA || `${process.env.HOME ?? '.'}/.dvd-stash`,
});
await core.reload();
const port = Number(process.env.STASH_PORT ?? 8790);
// Bind every interface EXPLICITLY and say every address the server answers
// on — "localhost doesn't resolve" usually means the server never started,
// and a startup line that names the LAN URL is the difference between that
// being obvious and being a mystery. macOS's firewall will ask once to
// allow node incoming connections; LAN access needs that Allow.
const { networkInterfaces } = await import('node:os');
core.serve().listen(port, '0.0.0.0', () => {
  const suffix = process.env.STASH_TOKEN ? `?token=${process.env.STASH_TOKEN}` : '';
  const lan = Object.values(networkInterfaces()).flat()
    .filter(i => i && !i.internal && i.family === 'IPv4')
    .map(i => i!.address);
  console.log(`dvd-stash core listening:`);
  console.log(`  http://localhost:${port}/${suffix}`);
  for (const address of lan) console.log(`  http://${address}:${port}/${suffix}`);
});
