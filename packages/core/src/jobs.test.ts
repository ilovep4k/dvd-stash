import { test } from 'node:test';
import assert from 'node:assert/strict';
import { JobQueue } from './jobs.js';
import { spawnRunner } from './exec.js';

// Cancel was a label once: it marked the job "cancelled" while the spawned
// makemkvcon kept reading the disc to the end, because nothing read the flag
// and nothing could reach the child. These pin the repaired chain.

test('cancel aborts the job signal', () => {
  const q = new JobQueue();
  const job = q.start('rip');
  const signal = q.signal(job.id)!;
  assert.equal(signal.aborted, false);
  q.cancel(job.id);
  assert.equal(signal.aborted, true);
  assert.equal(job.running, false);
  assert.equal(job.message, 'cancelled');
});

test('the killed child cannot overwrite "cancelled"', () => {
  const q = new JobQueue();
  const job = q.start('rip');
  q.cancel(job.id);
  // The aborted child exits non-zero; the pipeline's catch reports its error.
  q.finish(job.id, true, 'MakeMKV rip failed: exit 1');
  assert.equal(job.message, 'cancelled');
  // And its last buffered progress lines race the cancel too.
  q.update(job.id, 0.9, 'Lossless MKV rip — 90%');
  assert.equal(job.message, 'cancelled');
  assert.equal(job.progress, 0);
});

test('spawnRunner kills the real child on abort', async () => {
  const controller = new AbortController();
  const t0 = Date.now();
  const run = spawnRunner('sleep', ['30'], undefined, controller.signal);
  setTimeout(() => controller.abort(), 50);
  await assert.rejects(run);
  assert.ok(Date.now() - t0 < 5000, 'the child must die on abort, not run out');
});

test('a pre-aborted signal refuses to spawn the next stage', async () => {
  const controller = new AbortController();
  controller.abort();
  await assert.rejects(spawnRunner('sleep', ['30'], undefined, controller.signal));
});
