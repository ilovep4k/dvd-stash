// Ported from SceneRename.selfTest — the real-library filenames are the spec.
import test from 'node:test';
import assert from 'node:assert/strict';
import { sceneNumber, newName } from './rename.js';

test("sceneNumber: the title's own series number must not win", () => {
  assert.equal(sceneNumber('Rolling Thunder 5 - Scene 1.mp4'), 1);
  assert.equal(sceneNumber('Rolling Thunder 5 - Scene 3 Jane.mp4'), 3);
  assert.equal(sceneNumber('Title - Sc_04, 29.97fps, 480p.mkv'), 4);
});

test('sceneNumber: files that name no scene claim nothing', () => {
  assert.equal(sceneNumber('Rolling Thunder 5 - Jane Doe - BTS.mp4'), null);
  assert.equal(sceneNumber('Meeting Jane QTGMC.mp4'), null);
});

test('newName: the library convention, empty parts dropping out', () => {
  assert.equal(
    newName('Rolling Thunder 5', 2007, 'Jane Doe', 3, '480', 'mp4'),
    'Rolling Thunder 5 (2007) - Jane Doe - Scene 3, 480p.mp4');
  // No year / no performer / no res still produces a legal name.
  assert.equal(newName('X', null, '', 1, '', 'mkv'), 'X - Scene 1.mkv');
});

test('newName: "/" and ":" are illegal in a filename', () => {
  assert.equal(newName('A/B: C', null, '', 2, '', 'mp4'), 'A-B - C - Scene 2.mp4');
});
