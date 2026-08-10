// The contract suite must pass against its own fixtures — a spec that its
// examples fail is a spec nobody can implement.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { routes } from './fixtures.js';
import { check, contract } from './spec.js';

test('fixtures satisfy the contract', () => {
  const failures = check(routes);
  assert.deepEqual(failures, [], failures.map(f => `${f.route}: ${f.problem}`).join('\n'));
});

test('every contracted route has a fixture', () => {
  for (const route of Object.keys(contract)) {
    assert.ok(route in routes, `no fixture for ${route}`);
  }
});

test('the contract catches the drift it exists for', () => {
  // cast must stay strings
  const broken = JSON.parse(JSON.stringify(routes)) as Record<string, any>;
  broken['/library'].projects[0].cast = [{ name: 'Rin Adler' }];
  assert.ok(check(broken).some(f => f.problem.includes('array of strings')),
    'objectified cast must fail');
  // kinds must travel
  const noKinds = JSON.parse(JSON.stringify(routes)) as Record<string, any>;
  delete noKinds['/titles'].kinds;
  assert.ok(check(noKinds).some(f => f.route === '/titles'), 'missing kinds must fail');
  // scene-details must not grow hasDisc
  const withDisc = JSON.parse(JSON.stringify(routes)) as Record<string, any>;
  withDisc['/scene-details'].hasDisc = true;
  assert.ok(check(withDisc).some(f => f.problem.includes('hasDisc')), 'hasDisc must fail');
});
