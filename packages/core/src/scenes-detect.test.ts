// Ported from ChapterRipSession's DEBUG self-test — the measured discs ARE
// the spec, not invented shapes.
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  detectScenes, blackThreshold, suggestedBoundaries, blackLevel,
  type DetectChapter,
} from './scenes-detect.js';

function chs(names: string[]): DetectChapter[] {
  return names.map((name, i) => ({ index: i + 1, duration: 60, name }));
}

test('explicit Sc_NN markers win, position names ignored (Tides_Ahoy_6)', () => {
  const b = suggestedBoundaries(chs(
    ['Intro', 'Sc_01', '1-bj', '1-miss', 'Sc_02', '2-bj', 'Sc_03', '3-bj']));
  assert.deepEqual(b.sort((a, c) => a - c), [2, 5, 7]);
});

test('no explicit markers: boundary where the leading number changes', () => {
  const b = suggestedBoundaries(chs(['Intro', '1-bj', '1-cow', '2-bj', '2-pop', '3-bj']));
  assert.deepEqual(b.sort((a, c) => a - c), [4, 6]);
});

test('default "Chapter N" names suggest nothing', () => {
  assert.deepEqual(suggestedBoundaries(chs(['Chapter 1', 'Chapter 2'])), []);
});

test('name suggestions stand in when no black flags exist', () => {
  const r = detectScenes(chs(['Intro', 'Sc_01', 'Sc_02']));
  assert.deepEqual(r.starts, [2, 3]);
  assert.equal(r.ignoreFrom, null);
});

// Measured real disc (Dunes): 30 s black intro, 2:49 black opening, two
// sub-second transition cells, five 15-17 min scenes (scene 3 cuts in
// bright), short mid-action outros, 1:37 black credits. Black-ONLY rule:
// scene 3's bright hard cut (ch 9) is deliberately NOT detected — that is
// the manual-click case.
test('the Dunes disc: fade-in starts + credits ignore point', () => {
  const durations = [30.3, 169.4, 0.4, 4.3, 1072.9, 48.5, 950.7,
                     28.6, 928.2, 20.4, 1067.7, 44.2, 932.5, 42.0, 97.5];
  const yavg = [1.0, 1.0, 1.0, 1.0, 1.0, 71.0, 1.0, 99.8, 99.8, 62.8,
                1.0, 65.0, 1.0, 77.5, 1.2];
  const threshold = blackThreshold(yavg);
  const chapters: DetectChapter[] = durations.map((duration, i) => ({
    index: i + 1, duration, name: '', blackStart: yavg[i] <= threshold,
  }));
  const result = detectScenes(chapters);
  assert.deepEqual(result.starts, [2, 5, 7, 11, 13]);
  assert.equal(result.ignoreFrom, 15);
});

test("all-bright long chapters (the user's false-positive disc): nothing", () => {
  const threshold = blackThreshold([80, 80, 80, 80, 80, 80]);
  const chapters: DetectChapter[] = Array.from({ length: 6 }, (_, i) => ({
    index: i + 1, duration: 900, name: '', blackStart: 80 <= threshold,
  }));
  assert.deepEqual(detectScenes(chapters).starts, []);
});

// Per-disc black floor, from three real caches. A flat 26 threshold found
// NOTHING on the first two — their black frames read ~32 and ~53 — which is
// the "auto-detect does nothing" bug.
test('blackThreshold: the disc says where black is', () => {
  assert.equal(blackThreshold([32.4, 32.4, 32.4, 65.7, 77.6, 88.6, 114.5]), 32.4);
  assert.equal(blackThreshold([16, 31.9, 34.1, 43.3, 52.7, 53.2, 79.3, 103.9]), 53.2);
  assert.equal(blackThreshold([1.0, 1.0, 1.2, 62.8, 71.0, 99.8]), blackLevel);
  // No dark cluster at all → the floor, i.e. detect nothing.
  assert.equal(blackThreshold([80.0, 80.0, 80.0, 81.0]), blackLevel);
});
